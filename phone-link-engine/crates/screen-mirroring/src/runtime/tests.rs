use super::idle::{IdleNext, next_check};
use super::windows::disconnecting_change;
use crate::machine::{Details, PhoneState, SessionCommand as C};
use crate::wire::DisconnectingReason as R;
use phonelink_core::edge::EdgeError;
use std::time::Duration;

#[test]
fn disconnecting_changes_the_window_by_its_reason() {
    let closed = || Details::Closed { reason: None };
    let error = |code| Some((C::PhoneStateError, Details::Error { code }));
    let cases = [
        // (reason, the phone reports all its features disabled) → the window's change; `None` closes it
        (R::CloseAll, false, None),
        (R::CloseWindow, false, None),
        (R::AppIsMovedToAnotherDisplay, false, None),
        (R::Heat, false, Some((C::DeviceOverheat, closed()))),
        (R::Heat, true, Some((C::DeviceOverheat, closed()))),
        (R::MaxApps, false, Some((C::PeerConnectionClosedSuspended, closed()))),
        (R::PowerSavingMode, false, Some((C::PowerSavingMode, closed()))),
        (R::ScreenMirrorServiceStop, false, error(81)),
        (R::ScreenMirrorWorkflowStop, false, error(81)),
        (R::ScreenMirrorServiceStop, true, error(813)),
        (R::ScreenMirrorWorkflowStop, true, error(813)),
        (R::AppIsClosed, true, Some((C::PeerConnectionClosed, closed()))),
        (R::Unknown, false, Some((C::PeerConnectionClosed, closed()))),
        (R::ClosedByBack, false, Some((C::PeerConnectionClosed, closed()))),
    ];

    for (reason, all_features_disabled, expected) in cases {
        assert_eq!(
            disconnecting_change(reason, all_features_disabled),
            expected,
            "{reason:?} with all features disabled: {all_features_disabled}"
        );
    }
}

#[test]
fn an_idle_check_waits_checks_again_stops_or_releases() {
    let failed = || Err(EdgeError::Unexpected { message: "no idle time".into() });
    let secs = Duration::from_secs;
    let (connected, error, unstable) = (PhoneState::Connected, PhoneState::Error, PhoneState::ConnectionUnstable);
    type TimeLeft = Result<Option<i64>, EdgeError>;
    let cases: [(TimeLeft, bool, bool, bool, PhoneState, IdleNext); 17] = [
        // (time left, remote open, nearby phone, requested meanwhile, phone state) → what follows
        (Ok(Some(4_000)), true, true, false, connected, IdleNext::Wait(secs(4))),
        (Ok(Some(25_000)), true, true, false, connected, IdleNext::Wait(secs(10))),
        (Ok(None), true, true, false, connected, IdleNext::Wait(secs(10))),
        (Ok(Some(4_000)), true, true, true, connected, IdleNext::Again),
        (Ok(Some(4_000)), false, true, false, connected, IdleNext::Stop),
        (Ok(Some(4_000)), true, false, false, connected, IdleNext::Stop),
        (Ok(Some(0)), true, true, false, connected, IdleNext::Release(89)),
        (Ok(Some(-60_000)), true, true, false, connected, IdleNext::Release(89)),
        (Ok(Some(0)), false, true, false, connected, IdleNext::Stop),
        (Ok(Some(0)), true, true, true, connected, IdleNext::Again),
        (Ok(Some(0)), true, true, false, error, IdleNext::Wait(secs(10))),
        (Ok(Some(0)), true, true, false, unstable, IdleNext::Wait(secs(10))),
        (Ok(Some(0)), true, false, false, error, IdleNext::Stop),
        (failed(), true, true, false, connected, IdleNext::Release(80)),
        (failed(), true, true, false, error, IdleNext::Release(80)),
        (failed(), true, true, true, unstable, IdleNext::Again),
        (failed(), false, true, false, connected, IdleNext::Stop),
    ];

    for (time_left, remote_open, nearby, requested, phone, expected) in cases {
        assert_eq!(
            next_check(&time_left, remote_open, nearby, requested, phone, secs(10)),
            expected,
            "{time_left:?}, remote open {remote_open}, nearby {nearby}, requested {requested}, {phone:?}"
        );
    }
}
