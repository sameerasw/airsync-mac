//! One fetch of the configuration, and the refresh that repeats it while the engine runs.

use std::sync::Arc;
use std::time::Duration;

use reqwest::StatusCode;
use tokio::task::JoinHandle;
use tracing::{info, warn};

use super::RemoteConfigError;
use super::response::{self, Body};
use super::stored::{StoredResponse, load_or_create_client_id, load_response, save_response};
use crate::config::{EngineConfig, RemoteConfigConfig};
use crate::constants::PROFILE_PL;
use crate::constants::remote_config as tas;
use crate::edge::{Edges, SecureStore};
use crate::flags::{BoolFlag, Flags};
use crate::identification::ClientIdentification;

/// Fetches from the self-hosted service instead of the default one.
const SELF_HOSTED: BoolFlag = BoolFlag::on_read("SelfHostedTas", false);

/// How a fetch that did not fail ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FetchOutcome {
    /// The configuration was replaced.
    Replaced,
    /// A `2xx` whose body is JSON `null`: the stored configuration stays.
    Null,
    /// Any other status, `304` included: the stored configuration stays.
    Kept { status: u16 },
}

/// The fetch of Phone Link's configuration into the engine's store and [`Flags`].
#[derive(Clone)]
pub struct RemoteConfig {
    config: Arc<EngineConfig>,
    store: Arc<dyn SecureStore>,
    flags: Flags,
    http: reqwest::Client,
}

/// The running refresh; dropping it stops the refresh.
pub struct RefreshTask(JoinHandle<()>);

impl Drop for RefreshTask {
    fn drop(&mut self) {
        self.0.abort();
    }
}

impl RemoteConfig {
    /// A fetch with `config`'s endpoints and timers into `edges`' store (unprefixed) and flags.
    pub fn new(config: Arc<EngineConfig>, edges: &Edges) -> Result<Self, RemoteConfigError> {
        let http = crate::net::http_client(config.remote_config.fetch_timeout).map_err(RemoteConfigError::Client)?;
        Ok(Self { config, store: edges.store.clone(), flags: edges.flags.clone(), http })
    }

    fn timers(&self) -> &RemoteConfigConfig {
        &self.config.remote_config
    }

    /// Fetches once at the start, then every refresh interval, until the returned task is dropped.
    /// Must run inside a tokio runtime.
    pub fn spawn_refresh(self) -> RefreshTask {
        RefreshTask(tokio::spawn(async move {
            loop {
                match self.fetch().await {
                    Ok(outcome) => info!(?outcome, "remote configuration fetched"),
                    Err(error) => warn!(%error, "remote configuration not fetched; the stored one stays"),
                }
                tokio::time::sleep(self.timers().refresh_interval).await;
            }
        }))
    }

    /// One fetch, its retries included, ended by the fetch timeout.
    pub async fn fetch(&self) -> Result<FetchOutcome, RemoteConfigError> {
        tokio::time::timeout(self.timers().fetch_timeout, self.fetch_with_retries())
            .await
            .map_err(|_| RemoteConfigError::TimedOut)?
    }

    async fn fetch_with_retries(&self) -> Result<FetchOutcome, RemoteConfigError> {
        let headers = self.request_headers()?;
        let stored = load_response(&*self.store)?;
        let etag = stored.as_ref().filter(|s| s.request_headers == headers).and_then(|s| s.etag.clone());
        let url =
            if self.flags.bool(&SELF_HOSTED) { &self.timers().self_hosted_endpoint } else { &self.timers().endpoint };

        let mut delays = self.timers().retry_delays.iter();
        let response = loop {
            let mut request = self.http.get(url.as_str());
            for (name, value) in &headers {
                request = request.header(name.as_str(), value.as_str());
            }
            if let Some(etag) = &etag {
                request = request.header(tas::IF_NONE_MATCH, etag.as_str());
            }

            let result = match request.send().await {
                Ok(response) => {
                    let status = response.status();
                    let etag =
                        response.headers().get(reqwest::header::ETAG).and_then(|v| v.to_str().ok()).map(str::to_string);
                    response.bytes().await.map(|body| (status, etag, body))
                }
                Err(e) => Err(e),
            };

            let retry = match &result {
                Ok((status, ..)) => is_retried(*status),
                Err(_) => true,
            };
            match delays.next() {
                Some(delay) if retry => {
                    match &result {
                        Ok((status, ..)) => warn!(
                            status = status.as_u16(),
                            delay_ms = millis(*delay),
                            "remote configuration request retried"
                        ),
                        Err(error) => warn!(%error, delay_ms = millis(*delay), "remote configuration request retried"),
                    }
                    tokio::time::sleep(*delay).await;
                }
                _ => break result.map_err(RemoteConfigError::Transport)?,
            }
        };

        let (status, response_etag, body) = response;
        if !status.is_success() {
            return Ok(FetchOutcome::Kept { status: status.as_u16() });
        }

        let served = match response::parse(&body).map_err(RemoteConfigError::InvalidBody)? {
            Body::Null => return Ok(FetchOutcome::Null),
            Body::Config(served) => served,
        };

        let etag = response_etag.or_else(|| stored.and_then(|s| s.etag));
        save_response(&*self.store, &StoredResponse { served: served.clone(), request_headers: headers, etag })?;
        self.flags.replace(served);
        Ok(FetchOutcome::Replaced)
    }

    /// The request's headers, `If-None-Match` aside, in the order they are sent.
    fn request_headers(&self) -> Result<Vec<(String, String)>, RemoteConfigError> {
        let client_id = load_or_create_client_id(&*self.store)?;
        let device_id = ClientIdentification::load_or_create(&self.config, &*self.store)?.logical_device_id;

        Ok([
            (tas::CACHE_CONTROL, tas::CACHE_CONTROL_VALUE),
            (tas::CALLER_ID, tas::CALLER_ID_VALUE),
            (tas::EVOKE_RING, ""),
            (tas::RING, self.config.identity.ring_name.as_str()),
            (tas::TELEMETRY_LEVEL, tas::TELEMETRY_LEVEL_VALUE),
            (tas::OS_VERSION, tas::OS_VERSION_VALUE),
            (tas::APP_VERSION, PROFILE_PL.package_version),
            (tas::PLATFORM, tas::PLATFORM_VALUE),
            (tas::CAN_TAILOR, tas::CAN_TAILOR_VALUE),
            (tas::CLIENT_ID, client_id.as_str()),
            (tas::PUBLISHER_DEVICE_ID, device_id.as_str()),
        ]
        .into_iter()
        .map(|(name, value)| (name.to_string(), value.to_string()))
        .collect())
    }
}

/// A transport error is retried, and so are these statuses.
fn is_retried(status: StatusCode) -> bool {
    status.as_u16() >= 500 || status == StatusCode::REQUEST_TIMEOUT || status == StatusCode::NOT_FOUND
}

fn millis(d: Duration) -> u64 {
    u64::try_from(d.as_millis()).unwrap_or(u64::MAX)
}
