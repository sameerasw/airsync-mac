//! The options and timers of the `messaging` feature, at their defaults.

use std::time::Duration;

/// Every timer and limit of messaging, at its default; its options are remote flags.
#[derive(Debug, Clone, PartialEq)]
pub struct MessagingConfig {
    /// The mark-as-read delay after a selection or focus trigger.
    pub mark_as_read_delay: Duration,
    /// New-message notifications only for messages at most this old.
    pub notification_recency: Duration,
    /// How long the messages UI shows its syncing state at most while not up to date.
    pub syncing_display_limit: Duration,
}

impl Default for MessagingConfig {
    fn default() -> Self {
        Self {
            mark_as_read_delay: Duration::from_millis(500),
            notification_recency: Duration::from_secs(5 * 60),
            syncing_display_limit: Duration::from_secs(2 * 60),
        }
    }
}
