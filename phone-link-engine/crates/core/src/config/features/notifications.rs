//! The options and timers of the `notifications` feature, at their defaults.

use std::time::Duration;

/// Every timer and limit of notifications, at its default; its options are remote flags.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NotificationsConfig {
    /// Queued actions and replies older than this are dropped unsent.
    pub queue_expiry: Duration,
    /// The duplicate check remembers both hashes this long.
    pub dedupe_window: Duration,
    /// Only items whose event time is within this window alert.
    pub banner_recency: Duration,
    /// Mute-all lasts this long (a local-only setting).
    pub mute_all_duration: Duration,
}

impl Default for NotificationsConfig {
    fn default() -> Self {
        Self {
            queue_expiry: Duration::from_secs(10 * 60),
            dedupe_window: Duration::from_secs(20),
            banner_recency: Duration::from_secs(5 * 60),
            mute_all_duration: Duration::from_secs(24 * 3600),
        }
    }
}
