//! The stored state: the client id, and the configuration of the last accepted response with the
//! headers of its request and its `ETag`.

use serde::{Deserialize, Serialize};

use super::RemoteConfigError;
use crate::edge::SecureStore;
use crate::flags::{Flags, ServedConfig};

/// The client id the requests carry, as sent (`{…}`, lower-case).
pub const CLIENT_ID_KEY: &str = "remote-config/client-id";
/// The last accepted response ([`StoredResponse`] as JSON).
pub const RESPONSE_KEY: &str = "remote-config/response";

/// What an accepted response stored.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct StoredResponse {
    pub served: ServedConfig,
    /// The headers of the request this response answered, `If-None-Match` aside.
    pub request_headers: Vec<(String, String)>,
    pub etag: Option<String>,
}

/// Puts the stored configuration into `flags`, once per process.
pub fn load_stored(store: &dyn SecureStore, flags: &Flags) -> Result<(), RemoteConfigError> {
    flags.load_once(|| Ok(load_response(store)?.map(|r| r.served)))
}

pub(super) fn load_response(store: &dyn SecureStore) -> Result<Option<StoredResponse>, RemoteConfigError> {
    let Some(bytes) = store.load(RESPONSE_KEY.into())? else {
        return Ok(None);
    };
    serde_json::from_slice(&bytes)
        .map(Some)
        .map_err(|e| RemoteConfigError::Corrupt { key: RESPONSE_KEY, reason: e.to_string() })
}

pub(super) fn save_response(store: &dyn SecureStore, response: &StoredResponse) -> Result<(), RemoteConfigError> {
    let bytes = serde_json::to_vec(response)
        .map_err(|e| RemoteConfigError::Corrupt { key: RESPONSE_KEY, reason: e.to_string() })?;
    store.store(RESPONSE_KEY.into(), bytes)?;
    Ok(())
}

/// The stored client id, created at random and stored on first use.
pub(super) fn load_or_create_client_id(store: &dyn SecureStore) -> Result<String, RemoteConfigError> {
    if let Some(bytes) = store.load(CLIENT_ID_KEY.into())? {
        return String::from_utf8(bytes)
            .map_err(|e| RemoteConfigError::Corrupt { key: CLIENT_ID_KEY, reason: e.to_string() });
    }

    let id = format!("{{{}}}", uuid::Uuid::new_v4());
    store.store(CLIENT_ID_KEY.into(), id.clone().into_bytes())?;
    Ok(id)
}
