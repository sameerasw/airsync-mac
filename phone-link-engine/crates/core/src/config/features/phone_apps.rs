//! The options and timers of the `phone_apps` feature, at their defaults.

use std::time::Duration;

/// The timers and limits of the phone apps, at their defaults; their options are remote flags.
#[derive(Debug, Clone, PartialEq)]
pub struct PhoneAppsConfig {
    /// The "syncing" state shows for at most this long (`2` min).
    pub syncing_indicator_max: Duration,
    /// The recent list shows at most this many entries (`3`).
    pub recent_apps_max: usize,
}

impl Default for PhoneAppsConfig {
    fn default() -> Self {
        Self { syncing_indicator_max: Duration::from_secs(120), recent_apps_max: 3 }
    }
}
