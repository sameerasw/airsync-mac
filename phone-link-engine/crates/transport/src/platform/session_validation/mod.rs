//! `/SessionValidation`, its sequence, and the per-partner context source.
//!
//! The PC is the requester only (the route has no PC subscriber, so the router rejects an inbound one).
//! Validation runs once per partner connect, is shared by concurrent callers, is cached per partner on
//! success, and is never retried inside the handshake; it never tears down the session.
//!
//! A context source exists for a partner from a successful validation, or from
//! [`SessionValidator::context_source`], which creates (and caches) one without validation whenever
//! validation does not succeed — "not connected" included. While a source exists, its partner's
//! `/Context/Message/{partnerId}` route is registered ([`super::context_message`]); it is removed with
//! the source when the partner connects anew or disconnects.
//!
//! Each validation — the first one of a partner without a source, and the capability refresh of a source
//! without capabilities — is kept with its outcome until the partner connects anew or disconnects:
//! callers share it and get its outcome back without a new request, except after a recoverable failure
//! ([`is_recoverable`]), which the next caller sends again.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, Weak};

use futures_util::future::{BoxFuture, FutureExt, Shared};
use prost::Message;
use tokio::sync::broadcast;
use tokio::sync::broadcast::error::RecvError;
use tokio_util::sync::CancellationToken;
use tracing::{debug, error, info, warn};

use super::context_message::{ContextHandle, ContextHub, ContextMessageRoute, partner_route};
use super::router::Router;
use super::session::PartnerSessions;
use super::{priority, route};
use phonelink_core::config::EngineConfig;
use phonelink_core::seams::{
    PartnerSessionControl, PlatformMessenger, PlatformRequest, PlatformRequestStatus, PlatformResponse, SessionEvent,
};
use phonelink_core::sync::MutexExt;
use phonelink_core::types::{
    DcgClient, DcgSendStatus, HeaderMap, MessageType, SendOptions, TraceContext, TransportMessage, header,
};
use phonelink_proto::platform_sdk::v1::{
    ProtoPlatformCapabilities, ProtoPlatformSessionValidationRequest, ProtoPlatformSessionValidationResponse,
};

/// The capabilities every request lists, in this order.
pub const LOCAL_CAPABILITIES: [ProtoPlatformCapabilities; 3] = [
    ProtoPlatformCapabilities::SessionValidation,
    ProtoPlatformCapabilities::PersistentMessageChannel,
    ProtoPlatformCapabilities::NanoTransportPreference,
];

/// `nano_transport_preference_version` must be at least this.
pub const MIN_NANO_TRANSPORT_PREFERENCE_VERSION: i32 = 3;

/// `PERSISTENT_MESSAGE_CHANNEL` is recorded only with a `persistent_messaging_channel_version` of at
/// least this.
pub const MIN_PERSISTENT_MESSAGING_CHANNEL_VERSION: i32 = 14;

/// The partner capabilities a validation accepted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AcceptedCapabilities {
    /// `SESSION_VALIDATION`, then `SESSION_RECONNECT_WAKE` when the phone listed it,
    /// `PERSISTENT_MESSAGE_CHANNEL` when it listed it with a version of at least
    /// [`MIN_PERSISTENT_MESSAGING_CHANNEL_VERSION`], and `NANO_TRANSPORT_PREFERENCE`.
    pub capabilities: Vec<ProtoPlatformCapabilities>,
    /// The accepted `nano_transport_preference_version` (at least
    /// [`MIN_NANO_TRANSPORT_PREFERENCE_VERSION`]).
    pub nano_transport_preference_version: i32,
}

impl AcceptedCapabilities {
    pub fn has(&self, capability: ProtoPlatformCapabilities) -> bool {
        self.capabilities.contains(&capability)
    }
}

/// A partner's context source: what MSAEP needs to publish to and accept publications from it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContextSource {
    pub partner: DcgClient,
    /// `None` when the source was created without validation (validation did not succeed — the
    /// partner not connected included).
    pub capabilities: Option<AcceptedCapabilities>,
}

/// The result of one `/SessionValidation`: the gate check before sending, and the response mapping.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ValidationOutcome {
    Validated(AcceptedCapabilities),
    /// "Validation not supported": `NoResponse` / `RemoteVersionTooLow` / `RemoteNotSubscribedToRoute`,
    /// an empty or unparsable payload, or a response without `SESSION_VALIDATION`.
    NotSupported,
    /// The partner's connection is not connected; nothing was sent.
    NotConnected,
    /// The response lacks `NANO_TRANSPORT_PREFERENCE` (hard failure).
    NanoTransportPreferenceNotSupported,
    /// The phone's `nano_transport_preference_version` is below 3 (hard failure).
    NanoTransportPreferenceVersionTooLow,
    /// The other request statuses, same-named (`RemoteAllSyncDisabled`, `RemoteMeteredSyncDisabled`,
    /// `Canceled`, `ResponseTimedOut`, …), and a failed send with its cause
    /// (`RequestSendFailed(DcgSendStatus)`).
    Failed(PlatformRequestStatus),
}

/// The request message: Platform, `_route: /SessionValidation`, `ms-content-type:
/// application/x-binary`, body `ProtoPlatformSessionValidationRequest` listing [`LOCAL_CAPABILITIES`].
pub fn request_message() -> TransportMessage {
    let body = ProtoPlatformSessionValidationRequest {
        platform_capabilities: LOCAL_CAPABILITIES.into_iter().map(|c| c as i32).collect(),
    }
    .encode_to_vec();

    let headers = HeaderMap::from_pairs([
        (header::ROUTE, route::SESSION_VALIDATION),
        (header::MS_CONTENT_TYPE, header::CONTENT_TYPE_BINARY),
    ])
    .expect("distinct header keys");
    TransportMessage::new(MessageType::Platform, headers, body)
}

/// The acceptance rules of the response table, checked in order: the first that fails decides.
pub fn accept_response(payload: &[u8]) -> ValidationOutcome {
    if payload.is_empty() {
        return ValidationOutcome::NotSupported;
    }
    let Ok(response) = ProtoPlatformSessionValidationResponse::decode(payload) else {
        return ValidationOutcome::NotSupported;
    };

    let has = |c: ProtoPlatformCapabilities| response.platform_capabilities.contains(&(c as i32));
    if !has(ProtoPlatformCapabilities::SessionValidation) {
        return ValidationOutcome::NotSupported;
    }

    let mut capabilities = vec![ProtoPlatformCapabilities::SessionValidation];
    if has(ProtoPlatformCapabilities::SessionReconnectWake) {
        capabilities.push(ProtoPlatformCapabilities::SessionReconnectWake);
    }
    if has(ProtoPlatformCapabilities::PersistentMessageChannel)
        && response.persistent_messaging_channel_version >= MIN_PERSISTENT_MESSAGING_CHANNEL_VERSION
    {
        capabilities.push(ProtoPlatformCapabilities::PersistentMessageChannel);
    }

    if !has(ProtoPlatformCapabilities::NanoTransportPreference) {
        return ValidationOutcome::NanoTransportPreferenceNotSupported;
    }
    if response.nano_transport_preference_version < MIN_NANO_TRANSPORT_PREFERENCE_VERSION {
        return ValidationOutcome::NanoTransportPreferenceVersionTooLow;
    }

    capabilities.push(ProtoPlatformCapabilities::NanoTransportPreference);
    ValidationOutcome::Validated(AcceptedCapabilities {
        capabilities,
        nano_transport_preference_version: response.nano_transport_preference_version,
    })
}

/// The failure mapping of a `/SessionValidation` response.
pub fn map_response(response: PlatformResponse) -> ValidationOutcome {
    match response.status {
        PlatformRequestStatus::Success => match response.message {
            Some(message) => accept_response(&message.payload),
            None => ValidationOutcome::NotSupported,
        },
        PlatformRequestStatus::NoResponse
        | PlatformRequestStatus::RemoteVersionTooLow
        | PlatformRequestStatus::RemoteNotSubscribedToRoute => ValidationOutcome::NotSupported,
        other => ValidationOutcome::Failed(other),
    }
}

/// A validation callers share: one request, every caller gets its outcome.
type SharedValidation = Shared<BoxFuture<'static, ValidationOutcome>>;

#[derive(Default)]
struct PartnerValidation {
    /// Bumped on every connect and disconnect: a validation started before it does not cache.
    generation: u64,
    /// The partner's context source, validated or not.
    cached: Option<ContextSource>,
    /// The validation of the partner while it has no source, kept with its outcome (unless
    /// [`is_recoverable`]).
    initial: Option<SharedValidation>,
    /// The capability refresh of `cached`, kept with its outcome until the source goes (unless
    /// [`is_recoverable`]).
    refresh: Option<SharedValidation>,
    /// The `/Context/Message/{partnerId}` route registered for `cached`.
    route: Option<String>,
}

/// Whether a validation that ended with `outcome` is dropped rather than kept.
///
/// A dropped validation is sent again by the next caller: the partner was not connected
/// (`NotConnected`, or a send that failed `PartnerNotConnected`), the phone rejected it
/// `AllSyncDisabled` or `MeteredSyncDisabled`, or it was cancelled (which includes a validation task
/// that failed). Any other outcome is kept.
pub fn is_recoverable(outcome: &ValidationOutcome) -> bool {
    matches!(
        outcome,
        ValidationOutcome::NotConnected
            | ValidationOutcome::Failed(
                PlatformRequestStatus::RemoteAllSyncDisabled
                    | PlatformRequestStatus::RemoteMeteredSyncDisabled
                    | PlatformRequestStatus::Canceled
                    | PlatformRequestStatus::RequestSendFailed(DcgSendStatus::PartnerNotConnected)
            )
    )
}

/// The `/SessionValidation` requester and the per-partner context-source cache.
pub struct SessionValidator {
    me: Weak<SessionValidator>,
    config: Arc<EngineConfig>,
    router: Arc<Router>,
    sessions: Arc<PartnerSessions>,
    state: Mutex<HashMap<DcgClient, PartnerValidation>>,
    hub: Arc<ContextHub>,
    /// The session events, each once the validator has acted on it.
    followed: broadcast::Sender<SessionEvent>,
}

impl SessionValidator {
    /// `own` is the PC's enrolled identity: the route its context messages go to.
    pub fn new(
        config: Arc<EngineConfig>,
        router: Arc<Router>,
        sessions: Arc<PartnerSessions>,
        own: DcgClient,
    ) -> Arc<Self> {
        let hub = ContextHub::new(own, Arc::downgrade(&router), config.platform.request_timeout);

        Arc::new_cyclic(|me| SessionValidator {
            me: me.clone(),
            config,
            router,
            sessions,
            state: Mutex::default(),
            hub,
            followed: broadcast::channel(64).0,
        })
    }

    /// The session events, each sent once the validator has acted on it: after a `Connected`, the
    /// partner's validation of that connection has started, so a caller of [`Self::validate`] shares
    /// it. A receiver that lags misses events, as on the sessions' own stream.
    pub fn followed_events(&self) -> broadcast::Receiver<SessionEvent> {
        self.followed.subscribe()
    }

    /// The partner's context handle: its context source (created as [`Self::context_source`] does)
    /// and the messages exchanged on it. `None` only when the source was dropped meanwhile.
    pub async fn context_handle(&self, partner: &DcgClient) -> Option<ContextHandle> {
        self.context_source(partner).await;
        self.hub.handle(partner)
    }

    /// The partner's context handle while its context source exists, without creating one.
    pub fn current_handle(&self, partner: &DcgClient) -> Option<ContextHandle> {
        self.hub.handle(partner)
    }

    /// Validates `partner`: not connected ⇒ `NotConnected`; cached with capabilities ⇒ the cached
    /// result; cached without ⇒ the source's capability refresh; no source ⇒ the partner's validation.
    /// Either validation is sent once and its outcome kept, unless [`is_recoverable`]: a kept one
    /// (in flight or done) is shared, a recoverable one is sent again.
    pub async fn validate(&self, partner: &DcgClient) -> ValidationOutcome {
        if !self.sessions.is_connected(partner) {
            return ValidationOutcome::NotConnected;
        }

        let shared = {
            let mut state = self.state.lock_or_panic();
            let entry = state.entry(partner.clone()).or_default();
            let slot = match &entry.cached {
                Some(ContextSource { capabilities: Some(accepted), .. }) => {
                    return ValidationOutcome::Validated(accepted.clone());
                }
                Some(_) => &mut entry.refresh,
                None => &mut entry.initial,
            };

            match slot {
                Some(shared) if !shared.peek().is_some_and(is_recoverable) => shared.clone(),
                _ => {
                    let Some(me) = self.me.upgrade() else {
                        return ValidationOutcome::NotSupported;
                    };
                    let shared = spawn_validation(me, partner.clone(), entry.generation);
                    *slot = Some(shared.clone());
                    shared
                }
            }
        };

        shared.await
    }

    /// The partner's context source: the result of [`SessionValidator::validate`] when it succeeds (a
    /// cached validated source, or a cached source without capabilities validated again); otherwise —
    /// a validation that did not succeed for any reason, "not connected" included — the cached source,
    /// else one created without validation and cached, which registers the partner's
    /// `/Context/Message/{partnerId}`.
    pub async fn context_source(&self, partner: &DcgClient) -> ContextSource {
        match self.validate(partner).await {
            ValidationOutcome::Validated(accepted) => {
                return ContextSource { partner: partner.clone(), capabilities: Some(accepted) };
            }
            other => {
                debug!(partner = %partner, outcome = ?other, "validation did not succeed; context source without validation")
            }
        }

        let mut state = self.state.lock_or_panic();
        let entry = state.entry(partner.clone()).or_default();
        if let Some(cached) = &entry.cached {
            return cached.clone();
        }

        let source = ContextSource { partner: partner.clone(), capabilities: None };
        entry.cached = Some(source.clone());
        self.register_route_locked(partner, entry);
        source
    }

    /// Registers `/Context/Message/{partnerId}` for the partner's new context source (once).
    fn register_route_locked(&self, partner: &DcgClient, entry: &mut PartnerValidation) {
        if entry.route.is_some() {
            return;
        }

        let route = partner_route(partner);
        let handler = Arc::new(ContextMessageRoute::new(
            partner.clone(),
            Arc::downgrade(&self.router),
            Arc::downgrade(&self.hub),
        ));

        match self.router.register_route(&route, handler) {
            Ok(()) => {
                entry.route = Some(route);
                self.hub.created(partner);
            }
            // Another partner's source holds the route: two partners whose ids differ only by environment.
            Err(e) => error!(partner = %partner, error = %e, "context-source route not registered"),
        }
    }

    /// The cached (validated) context source of `partner`.
    pub fn cached(&self, partner: &DcgClient) -> Option<ContextSource> {
        self.state.lock_or_panic().get(partner).and_then(|e| e.cached.clone())
    }

    /// Trigger point "once per partner connect": forget what an earlier connection validated and
    /// validate anew.
    pub fn on_partner_connected(&self, partner: &DcgClient) {
        self.forget(partner);

        let Some(me) = self.me.upgrade() else {
            return;
        };

        let partner = partner.clone();
        tokio::spawn(async move {
            me.validate(&partner).await;
        });
    }

    pub fn on_partner_disconnected(&self, partner: &DcgClient) {
        self.forget(partner);
    }

    /// Removes the partner's context source and its `/Context/Message/{partnerId}` route.
    fn forget(&self, partner: &DcgClient) {
        let mut state = self.state.lock_or_panic();
        let entry = state.entry(partner.clone()).or_default();
        entry.generation += 1;
        entry.cached = None;
        entry.initial = None;
        entry.refresh = None;

        if let Some(route) = entry.route.take() {
            self.router.unregister_route(&route);
        }
        self.hub.dropped(partner);
    }

    async fn run(self: Arc<Self>, partner: DcgClient, generation: u64) -> ValidationOutcome {
        let request = PlatformRequest {
            target: partner.clone(),
            message: request_message(),
            priority: priority::SESSION_CONTROL,
            options: SendOptions::NONE,
            timeout: self.config.platform.request_timeout,
            trace: TraceContext::new_root(Vec::new()),
            cancel: CancellationToken::new(),
        };

        let outcome = map_response(self.router.request(request).await);

        {
            let mut state = self.state.lock_or_panic();
            let entry = state.entry(partner.clone()).or_default();
            if entry.generation == generation {
                if let ValidationOutcome::Validated(accepted) = &outcome {
                    entry.cached =
                        Some(ContextSource { partner: partner.clone(), capabilities: Some(accepted.clone()) });
                    self.register_route_locked(&partner, entry);
                    if accepted.has(ProtoPlatformCapabilities::NanoTransportPreference) {
                        self.hub.record_nano_transport_preference(&partner);
                    }
                }
            }
        }

        match &outcome {
            ValidationOutcome::Validated(_) | ValidationOutcome::NotSupported => {
                info!(partner = %partner, ?outcome, "/SessionValidation finished")
            }
            _ => warn!(partner = %partner, ?outcome, "/SessionValidation failed; the session continues"),
        }
        outcome
    }

    /// Follows the sessions' events: validate on every connect, forget on every disconnect.
    pub(crate) fn spawn_session_listener(self: &Arc<Self>) {
        let weak = Arc::downgrade(self);
        let mut events = self.sessions.subscribe();

        tokio::spawn(async move {
            loop {
                let event = events.recv().await;
                let Some(validator) = weak.upgrade() else {
                    return;
                };

                match event {
                    Ok(event) => {
                        match &event {
                            SessionEvent::Connected(partner) => validator.on_partner_connected(partner),
                            SessionEvent::Disconnected { partner, .. } => validator.on_partner_disconnected(partner),
                        }
                        let _ = validator.followed.send(event);
                    }
                    Err(RecvError::Lagged(missed)) => {
                        warn!(missed, "session events lagged; every cached context source is forgotten");
                        let partners: Vec<DcgClient> = validator.state.lock_or_panic().keys().cloned().collect();
                        for partner in partners {
                            validator.forget(&partner);
                        }
                    }
                    Err(RecvError::Closed) => return,
                }
            }
        });
    }
}

/// Starts one `/SessionValidation` of `partner` as a task callers can share.
fn spawn_validation(validator: Arc<SessionValidator>, partner: DcgClient, generation: u64) -> SharedValidation {
    let task = tokio::spawn(async move { validator.run(partner, generation).await });
    let joined: BoxFuture<'static, ValidationOutcome> = async move {
        task.await.unwrap_or_else(|e| {
            error!(error = %e, "/SessionValidation task failed");
            ValidationOutcome::Failed(PlatformRequestStatus::Canceled)
        })
    }
    .boxed();
    joined.shared()
}

#[cfg(test)]
mod tests;
