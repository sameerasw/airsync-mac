use serde_json::json;

use super::response::{Body, parse};
use crate::flags::{Allocations, ServedConfig, ServedParameters};

fn served(allocations: Allocations) -> ServedConfig {
    ServedConfig {
        configs: vec![ServedParameters {
            id: "YourPhone".into(),
            parameters: [("AAOWC63".to_string(), json!(3600))].into_iter().collect(),
        }],
        flighting_version: Some(36_143_458),
        impression_id: Some("A2F6".into()),
        allocations,
    }
}

#[test]
fn a_body_parses_to_a_configuration_null_or_an_error() {
    let config = r#"{"Configs":[{"Id":"YourPhone","Parameters":{"AAOWC63":3600}}],"FlightingVersion":36143458,"ImpressionId":"A2F6","AssignmentContext":"a:1;b:2;","Flights":{},"ParameterGroups":[]}"#;
    let by_features = r#"{"Configs":[{"Id":"YourPhone","Parameters":{"AAOWC63":3600}}],"FlightingVersion":36143458,"ImpressionId":"A2F6","Features":["x","y"]}"#;

    let cases: Vec<(&str, Result<Body, &str>)> = vec![
        (config, Ok(Body::Config(served(Allocations::AssignmentContext("a:1;b:2;".into()))))),
        (by_features, Ok(Body::Config(served(Allocations::Features(vec!["x".into(), "y".into()]))))),
        ("null", Ok(Body::Null)),
        ("", Err("not JSON")),
        ("{", Err("not JSON")),
        ("[]", Err("not an object")),
        (r#"{"AssignmentContext":""}"#, Err("no Configs")),
        (r#"{"Configs":{},"AssignmentContext":""}"#, Err("Configs is not an array")),
        (r#"{"Configs":[{"Id":"YourPhone"}],"AssignmentContext":""}"#, Err("a config has no Parameters object")),
        (r#"{"Configs":[{"Parameters":{}}],"AssignmentContext":""}"#, Err("a config has no string Id")),
        (r#"{"Configs":[]}"#, Err("neither AssignmentContext nor Features")),
        (r#"{"Configs":[],"Features":[1]}"#, Err("a Features entry is not a string")),
        (r#"{"Configs":[],"AssignmentContext":"","FlightingVersion":"1"}"#, Err("FlightingVersion is not an integer")),
    ];

    for (body, expected) in cases {
        let got = parse(body.as_bytes());
        match (&got, &expected) {
            (Ok(g), Ok(e)) => assert_eq!(g, e, "body {body}"),
            (Err(g), Err(e)) => assert!(g.starts_with(e), "body {body}: error {g:?}, expected {e:?}"),
            _ => panic!("body {body}: got {got:?}, expected {expected:?}"),
        }
    }
}

#[test]
fn a_configuration_without_the_optional_fields_parses() {
    let got = parse(br#"{"Configs":[],"AssignmentContext":""}"#).unwrap();
    assert_eq!(
        got,
        Body::Config(ServedConfig {
            configs: vec![],
            flighting_version: None,
            impression_id: None,
            allocations: Allocations::AssignmentContext(String::new()),
        })
    );
}
