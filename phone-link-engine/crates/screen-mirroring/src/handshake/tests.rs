use super::*;
use phonelink_core::flags::testing::served;

#[test]
fn handshake_values() {
    // Not served, one host, two hosts.
    assert!(NanoHandshake::diagnostics_from(&Flags::default()).is_none());
    let one = served([("RemotingNetworkDiagnosticsServers", json!("a"))]);
    assert!(NanoHandshake::diagnostics_from(&one).is_none());
    let two = served([("RemotingNetworkDiagnosticsServers", json!("a, b"))]);
    assert_eq!(NanoHandshake::diagnostics_from(&two).as_deref(), Some("a,b"));

    let (a, b) = (next_sequence_number(), next_sequence_number());
    assert!(b > a && a > phonelink_core::time::UNIX_EPOCH_FILETIME);

    assert_eq!(answer_contract_version(&json!({"contractVersion":{"versionMax":9}})), 6);
    assert_eq!(answer_contract_version(&json!({})), 0);
}
