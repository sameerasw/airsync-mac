use super::*;

fn response(caps: &[ProtoPlatformCapabilities], channel: i32, nano: i32) -> Vec<u8> {
    ProtoPlatformSessionValidationResponse {
        platform_capabilities: caps.iter().map(|c| *c as i32).collect(),
        persistent_messaging_channel_version: channel,
        nano_transport_preference_version: nano,
    }
    .encode_to_vec()
}

#[test]
fn the_request_lists_session_validation_persistent_channel_and_nano_preference() {
    assert_eq!(request_message().payload, vec![0x0A, 0x03, 0x01, 0x02, 0x03]);
}

#[test]
fn acceptance_rules() {
    use ProtoPlatformCapabilities::*;
    let accepted = |capabilities: Vec<ProtoPlatformCapabilities>, nano| {
        ValidationOutcome::Validated(AcceptedCapabilities { capabilities, nano_transport_preference_version: nano })
    };

    // The phone's answer as observed: every capability recorded.
    assert_eq!(
        accept_response(&response(&[SessionValidation, PersistentMessageChannel, NanoTransportPreference], 14, 3)),
        accepted(vec![SessionValidation, PersistentMessageChannel, NanoTransportPreference], 3)
    );

    // The reconnect wake whenever listed; the persistent channel only from version 14.
    assert_eq!(
        accept_response(&response(
            &[SessionValidation, SessionReconnectWake, PersistentMessageChannel, NanoTransportPreference],
            13,
            4
        )),
        accepted(vec![SessionValidation, SessionReconnectWake, NanoTransportPreference], 4)
    );
    assert_eq!(
        accept_response(&response(&[SessionValidation, NanoTransportPreference], 14, 3)),
        accepted(vec![SessionValidation, NanoTransportPreference], 3)
    );

    // The checks in order: session validation, then the Nano transport preference and its version.
    assert_eq!(
        accept_response(&response(&[PersistentMessageChannel, NanoTransportPreference], 14, 3)),
        ValidationOutcome::NotSupported
    );
    assert_eq!(
        accept_response(&response(&[SessionValidation, PersistentMessageChannel], 14, 3)),
        ValidationOutcome::NanoTransportPreferenceNotSupported
    );
    assert_eq!(
        accept_response(&response(&[SessionValidation, NanoTransportPreference], 14, 2)),
        ValidationOutcome::NanoTransportPreferenceVersionTooLow
    );
    assert_eq!(accept_response(&[]), ValidationOutcome::NotSupported);
    assert_eq!(accept_response(&[0xFF]), ValidationOutcome::NotSupported);
}

#[test]
fn failure_mapping() {
    let status = |s: PlatformRequestStatus| map_response(PlatformResponse { status: s, message: None });
    assert_eq!(status(PlatformRequestStatus::NoResponse), ValidationOutcome::NotSupported);
    assert_eq!(status(PlatformRequestStatus::RemoteVersionTooLow), ValidationOutcome::NotSupported);
    assert_eq!(status(PlatformRequestStatus::RemoteNotSubscribedToRoute), ValidationOutcome::NotSupported);
    assert_eq!(status(PlatformRequestStatus::Success), ValidationOutcome::NotSupported, "null payload");

    for same in [
        PlatformRequestStatus::RemoteAllSyncDisabled,
        PlatformRequestStatus::RemoteMeteredSyncDisabled,
        PlatformRequestStatus::Canceled,
        PlatformRequestStatus::ResponseTimedOut,
        PlatformRequestStatus::RequestSendFailed(DcgSendStatus::PartnerNotConnected),
        PlatformRequestStatus::RequestSendFailed(DcgSendStatus::LostTrustWithPartner),
    ] {
        assert_eq!(status(same.clone()), ValidationOutcome::Failed(same));
    }
}

#[test]
fn recoverable_failures_are_sent_again() {
    use PlatformRequestStatus as S;
    for recoverable in [
        ValidationOutcome::NotConnected,
        ValidationOutcome::Failed(S::RemoteAllSyncDisabled),
        ValidationOutcome::Failed(S::RemoteMeteredSyncDisabled),
        ValidationOutcome::Failed(S::Canceled),
        ValidationOutcome::Failed(S::RequestSendFailed(DcgSendStatus::PartnerNotConnected)),
    ] {
        assert!(is_recoverable(&recoverable), "{recoverable:?}");
    }
    for kept in [
        ValidationOutcome::NotSupported,
        ValidationOutcome::NanoTransportPreferenceNotSupported,
        ValidationOutcome::NanoTransportPreferenceVersionTooLow,
        ValidationOutcome::Failed(S::ResponseTimedOut),
        ValidationOutcome::Failed(S::RequestSendFailed(DcgSendStatus::LostTrustWithPartner)),
    ] {
        assert!(!is_recoverable(&kept), "{kept:?}");
    }
}
