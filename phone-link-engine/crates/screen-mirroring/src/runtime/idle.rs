//! The idle check: mirroring ends when the computer has been idle for its display-off time, for a
//! phone that runs the nearby check and only while `remote` is open.

use super::Inner;
use crate::errors::code;
use crate::machine::PhoneState;
use phonelink_core::edge::EdgeError;
use phonelink_core::sync::MutexExt;
use std::time::Duration;
use tracing::{debug, info, warn};

/// One check at a time; the next one is scheduled when it ends.
#[derive(Debug, Default)]
pub(super) struct IdleMonitor {
    /// Bumped by every request and every check's end: a scheduled check that is no longer the latest
    /// does not run.
    epoch: u64,
    /// A check runs.
    running: bool,
    /// A check was requested while one ran: another follows it at once.
    requested: bool,
}

/// What follows a check.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum IdleNext {
    /// The next check after this long.
    Wait(Duration),
    /// Another check at once.
    Again,
    /// No next check until one is requested.
    Stop,
    /// The computer is idle: close the connection and release with this code.
    Release(i32),
}

/// What follows a check that read `time_left` (as the OS edge answers it): `remote_open` and `nearby`
/// say whether `remote` is still open and the phone runs the nearby check, `requested` whether a check
/// was requested during this one, `phone` the phone state; `period` is the longest wait.
pub(super) fn next_check(
    time_left: &Result<Option<i64>, EdgeError>,
    remote_open: bool,
    nearby: bool,
    requested: bool,
    phone: PhoneState,
    period: Duration,
) -> IdleNext {
    let wait = match time_left {
        Ok(Some(ms)) if *ms > 0 => period.min(Duration::from_millis(ms.unsigned_abs())),
        Ok(None) => period,
        idle => {
            // A read failure goes on as idle, without the wait for a phone in error or unstable.
            let code = if idle.is_ok() { code::PC_IDLE } else { code::DISCONNECTED_UNKNOWN };
            let phone_waits =
                code == code::PC_IDLE && matches!(phone, PhoneState::Error | PhoneState::ConnectionUnstable);
            if !remote_open {
                return IdleNext::Stop;
            }
            if !requested && !phone_waits {
                return IdleNext::Release(code);
            }
            period
        }
    };

    if !(remote_open && nearby) {
        IdleNext::Stop
    } else if requested {
        IdleNext::Again
    } else {
        IdleNext::Wait(wait)
    }
}

impl Inner {
    /// A check is requested: `remote` opened or closed, the phone state changed, or the computer's
    /// power source, display-off setting or idle state changed. It runs at once while `remote` is open
    /// for a phone that runs the nearby check; otherwise the scheduled check is cancelled.
    pub(in super::super) fn request_idle_check(&self) {
        let nearby = self.values().is_ok_and(|v| v.nearby());
        let start = {
            let mut st = self.state.lock_or_panic();
            st.idle.epoch += 1;
            if st.idle.running {
                st.idle.requested = true;
                false
            } else if st.orchestrator.is_some() && nearby {
                st.idle.running = true;
                true
            } else {
                false
            }
        };

        if start {
            let me = self.weak.clone();
            self.spawn(async move {
                if let Some(me) = me.upgrade() {
                    me.idle_checks();
                }
            });
        }
    }

    /// Runs checks until one schedules the next, stops, or releases.
    fn idle_checks(&self) {
        loop {
            let (next, epoch) = self.idle_check();
            debug!(idle_next = ?next, "idle check done");
            match next {
                IdleNext::Again => continue,
                IdleNext::Wait(after) => self.schedule_idle_check(after, epoch),
                IdleNext::Stop => {}
                IdleNext::Release(code) => {
                    info!(code, "computer idle; mirroring connection closed");
                    self.links.close(code);
                }
            }
            return;
        }
    }

    /// One check, and the epoch it ended in; it ends the run unless another follows at once.
    fn idle_check(&self) -> (IdleNext, u64) {
        let nearby = self.values().is_ok_and(|v| v.nearby());
        {
            let mut st = self.state.lock_or_panic();
            st.idle.requested = false;
            if st.orchestrator.is_none() || !nearby {
                st.idle.running = false;
                return (IdleNext::Stop, st.idle.epoch);
            }
        }

        let time_left = self.presenter.idle_time_left();
        if let Err(e) = &time_left {
            warn!(error = %e, "idle time not read; mirroring ends as after idle, with 80");
        }

        let mut st = self.state.lock_or_panic();
        let remote_open = st.orchestrator.is_some();
        let next = next_check(&time_left, remote_open, nearby, st.idle.requested, st.phone, self.config.idle_check);
        st.idle.requested = false;
        st.idle.epoch += 1;
        st.idle.running = next == IdleNext::Again;
        (next, st.idle.epoch)
    }

    /// The next check after `after`, unless a request comes first (one that ended `epoch`).
    fn schedule_idle_check(&self, after: Duration, epoch: u64) {
        let me = self.weak.clone();
        self.spawn(async move {
            tokio::time::sleep(after).await;
            let Some(me) = me.upgrade() else { return };

            let due = {
                let mut st = me.state.lock_or_panic();
                let due = st.idle.epoch == epoch && !st.idle.running;
                if due {
                    st.idle.running = true;
                }
                due
            };
            if due {
                me.idle_checks();
            }
        });
    }
}
