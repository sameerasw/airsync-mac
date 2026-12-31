//! The fetch of Phone Link's remote flags from Microsoft's experimentation service (TAS), and the
//! configuration it stores.
//!
//! One fetch is a `GET` whose headers identify Phone Link and this computer; a transport error, a
//! status of 500 or more, `408` or `404` is retried after each of the configured delays, and the whole
//! fetch is cancelled after the configured timeout. A `2xx` response whose body is a JSON object
//! replaces the stored configuration as a whole and then the [`Flags`](crate::flags::Flags); anything
//! else keeps it. The stored state (the configuration, the headers of the request it answered, its
//! `ETag`, and the client id the requests carry) lives in the engine's store under `remote-config/`
//! and survives sign-out; nothing expires it. The engine fetches at each start and then at the
//! configured interval while it runs.

mod fetch;
mod response;
mod stored;

pub use fetch::{FetchOutcome, RefreshTask, RemoteConfig};
pub use stored::{CLIENT_ID_KEY, RESPONSE_KEY, load_stored};

use crate::edge::EdgeError;

/// Why a fetch, or the load of the stored configuration, failed.
#[derive(Debug, thiserror::Error)]
pub enum RemoteConfigError {
    #[error("remote configuration store: {0}")]
    Store(#[from] EdgeError),
    /// A stored value that does not decode as it was written.
    #[error("stored remote configuration {key} is corrupt: {reason}")]
    Corrupt { key: &'static str, reason: String },
    /// The HTTP client could not be built.
    #[error("remote configuration client: {0}")]
    Client(#[source] reqwest::Error),
    /// The request failed on the network, after its retries.
    #[error("remote configuration request failed: {0}")]
    Transport(#[source] reqwest::Error),
    /// The fetch, retries included, ran out of time.
    #[error("remote configuration fetch timed out")]
    TimedOut,
    /// A `2xx` body that is not a configuration.
    #[error("remote configuration response is not a configuration: {0}")]
    InvalidBody(String),
}

#[cfg(test)]
mod tests;
