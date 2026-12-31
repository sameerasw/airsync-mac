use super::*;
use crate::cloud_relay::{NoRelay, RelayServers, RelayServersError};
use phonelink_core::flags::testing::served;

struct Fixed(RelayServers);

#[async_trait]
impl RelaySource for Fixed {
    async fn relay_servers(&self, _only_stun: bool) -> Result<RelayServers, RelayServersError> {
        Ok(self.0.clone())
    }
}

#[tokio::test]
async fn without_a_served_configuration_the_mirroring_race_is_ip_and_ice() {
    let phone = PhoneRemoting { flags: 0x1EFFF, contract_version: 3.99 };
    let a = mirroring_attempts(&Flags::default(), phone, &NoRelay).await;
    let t: Vec<i32> = a.iter().map(|a| a.transport).collect();
    assert_eq!(t, vec![0, 1]);
    assert!(a[0].first && !a[1].first && a.iter().all(|a| a.multiple_connections));

    let old = PhoneRemoting { flags: 0, contract_version: 3.99 };
    let a = mirroring_attempts(&Flags::default(), old, &NoRelay).await;
    assert_eq!((a.len(), a[0].multiple_connections), (1, false));
}

#[tokio::test]
async fn the_served_stun_server_adds_ice_stun_and_the_attempt_bits_filter_the_race() {
    let phone = PhoneRemoting { flags: 0x1EFFF, contract_version: 3.99 };

    let flags = served([("RemotingStunServer", json!("stun.a:3478, stun.b"))]);
    let a = mirroring_attempts(&flags, phone, &NoRelay).await;
    assert_eq!(a.iter().map(|a| a.transport).collect::<Vec<_>>(), vec![0, 1, 2]);
    assert_eq!(a[2].servers.stun_url, "stun.a:3478");

    let flags = served([("RemotingStunServer", json!("stun.a:3478")), ("CE_AppsConnection", json!(4 | 1))]);
    let a = mirroring_attempts(&flags, phone, &NoRelay).await;
    assert_eq!(a.iter().map(|a| a.transport).collect::<Vec<_>>(), vec![0, 2]);

    // From a STUN-only relay fetch instead of the served server.
    let relay = Fixed(RelayServers {
        stun_urls: vec!["relay-stun".into()],
        turn_urls: vec![],
        turn_username: String::new(),
        turn_credential: String::new(),
        turn_expire_time: None,
    });
    let flags = served([("RemotingStunServer", json!("stun.a")), ("AAOWC43", json!(3400))]);
    let a = mirroring_attempts(&flags, phone, &relay).await;
    assert_eq!(a[2].servers.stun_url, "relay-stun");
}

#[tokio::test]
async fn the_served_turn_experiment_adds_ice_stun_and_turn_and_ignores_the_attempt_bits() {
    let phone = PhoneRemoting { flags: 0x1EFFF, contract_version: 3.99 };
    let relay = Fixed(RelayServers {
        stun_urls: vec!["s1".into()],
        turn_urls: vec!["t1".into()],
        turn_username: "u".into(),
        turn_credential: "c".into(),
        turn_expire_time: None,
    });

    // As served to a retail PC: Ip, Ice, IceStun and IceStunAndTurn.
    let flags = served([
        ("AAOWC63", json!(3600)),
        ("RemotingStunServer", json!("stun.azure.com")),
        ("CE_AppsConnection", json!(1)),
    ]);
    let a = mirroring_attempts(&flags, phone, &relay).await;
    assert_eq!(a.iter().map(|a| a.transport).collect::<Vec<_>>(), vec![0, 1, 2, 3]);
    assert_eq!(a[2].servers.stun_url, "stun.azure.com");
    assert_eq!((a[3].servers.stun_url.as_str(), a[3].servers.turn_url.as_str()), ("s1", "t1"));

    // Any other value is off.
    let flags = served([("AAOWC63", json!(3601))]);
    assert_eq!(mirroring_attempts(&flags, phone, &relay).await.len(), 2);
}

#[tokio::test]
async fn device_attempts_need_stun_and_turn() {
    assert_eq!(device_attempts(&NoRelay).await.len(), 2);

    let relay = Fixed(RelayServers {
        stun_urls: vec!["s1".into(), "s2".into()],
        turn_urls: vec!["t1".into(), "t2".into()],
        turn_username: "u".into(),
        turn_credential: "c".into(),
        turn_expire_time: None,
    });

    let a = device_attempts(&relay).await;
    assert_eq!(a.iter().map(|a| a.transport).collect::<Vec<_>>(), vec![0, 1, 2, 3]);
    assert_eq!(a[2].servers.turn_url, "", "IceStun drops TURN");
    assert_eq!((a[3].servers.stun_url.as_str(), a[3].servers.turn_url.as_str()), ("s1 s2", "t1 t2"));
}

#[tokio::test]
async fn both_paths_pass_the_turn_url_unchanged() {
    let relay = Fixed(RelayServers {
        stun_urls: vec!["s1".into()],
        turn_urls: vec![" t1".into()],
        turn_username: "u".into(),
        turn_credential: "c".into(),
        turn_expire_time: None,
    });

    let device = device_attempts(&relay).await;
    let turn = device.iter().find(|a| a.transport == device_transport::ICE_TURN).expect("an IceTurn attempt");
    assert_eq!(turn.servers.turn_url, " t1");

    let flags = served([("AAOWC63", json!(3600))]);
    let phone = PhoneRemoting { flags: remoting::ICE_ENABLED, contract_version: 3.99 };
    let mirroring = mirroring_attempts(&flags, phone, &relay).await;
    let turn = mirroring
        .iter()
        .find(|a| a.transport == mirroring_transport::ICE_STUN_AND_TURN)
        .expect("an IceStunAndTurn attempt");
    assert_eq!(turn.servers.turn_url, " t1");
}

#[test]
fn context_offer_wrapper_keys() {
    let attempt = Attempt { first: true, ..Attempt::new(1, ConnectionType::IceSrtp, IceServers::default()) };
    let wrapper: Value = serde_json::from_str(&ContextExchange::wrapper(&attempt, Map::new())).unwrap();

    assert_eq!(wrapper["connectiontype"], 1);
    assert_eq!(wrapper["multipleconnections"], true);
    assert_eq!(wrapper["connectionid"], attempt.connection_id.as_str());
}
