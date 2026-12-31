use serde_json::{Value, json};

use super::testing::{serve, served, your_phone};
use super::{BoolFlag, DoubleFlag, Flags, IntFlag, ServedParameters, StringFlag};

const B: BoolFlag = BoolFlag::on_read("B", true);
const I: IntFlag = IntFlag::on_read("I", 7);
const D: DoubleFlag = DoubleFlag::on_read("D", 1.5);
const S: StringFlag = StringFlag::on_read("S", "default");

#[test]
fn every_flag_reads_its_default_before_a_configuration_is_stored() {
    let flags = Flags::default();
    assert!(flags.bool(&B));
    assert_eq!(flags.int(&I), 7);
    assert!((flags.double(&D) - 1.5).abs() < f64::EPSILON);
    assert_eq!(flags.string(&S), "default");
}

#[test]
fn a_served_value_of_the_flags_type_is_read() {
    let flags = served([("B", json!(false)), ("I", json!(3600)), ("D", json!(2.25)), ("S", json!("stun.azure.com"))]);
    assert!(!flags.bool(&B));
    assert_eq!(flags.int(&I), 3600);
    assert!((flags.double(&D) - 2.25).abs() < f64::EPSILON);
    assert_eq!(flags.string(&S), "stun.azure.com");
}

#[test]
fn names_are_compared_case_sensitively_and_only_in_the_your_phone_config() {
    let flags = served([("b", json!(false))]);
    assert!(flags.bool(&B), "`b` is not `B`");

    let mut other = your_phone([]);
    other.configs.insert(
        0,
        ServedParameters { id: "Other".into(), parameters: [("B".to_string(), json!(false))].into_iter().collect() },
    );
    flags.replace(other);
    assert!(flags.bool(&B), "another config's parameter is not read");
}

/// (served value, Int64 read, Double read) — `None` reads the default (`7` / `1.5`).
fn numeric_conversions() -> Vec<(Value, i64, f64)> {
    vec![
        (json!(5), 5, 5.0),
        (json!(-3), -3, -3.0),
        (json!(2.9), 2, 2.9),
        (json!(-2.9), -2, -2.9),
        (json!("42"), 42, 42.0),
        (json!(" 12 "), 12, 12.0),
        (json!("3.75"), 3, 3.75),
        (json!(u64::MAX), i64::MAX, 1.844_674_407_370_955_2e19),
        (json!("abc"), 7, 1.5),
        (json!(true), 7, 1.5),
        (json!(null), 7, 1.5),
        (json!([1]), 7, 1.5),
        (json!({"a": 1}), 7, 1.5),
    ]
}

#[test]
fn numeric_flags_take_the_other_numeric_type_or_a_number_in_a_string_and_else_the_default() {
    for (value, int, double) in numeric_conversions() {
        let flags = served([("I", value.clone()), ("D", value.clone())]);
        assert_eq!(flags.int(&I), int, "Int64 read of {value}");
        assert!((flags.double(&D) - double).abs() < 1e-9, "Double read of {value}: {}", flags.double(&D));
    }
}

#[test]
fn a_boolean_or_string_flag_served_another_type_reads_its_default() {
    for value in [json!(1), json!("true"), json!(null), json!([true])] {
        let flags = served([("B", value.clone())]);
        assert!(flags.bool(&B), "Boolean read of {value}");
    }
    for value in [json!(1), json!(true), json!(null), json!({"s": "x"})] {
        let flags = served([("S", value.clone())]);
        assert_eq!(flags.string(&S), "default", "String read of {value}");
    }
}

#[test]
fn a_bounded_reader_clamps_the_value() {
    let bounded = I.bounded(1, 10);
    let flags = served([("I", json!(50))]);
    assert_eq!(flags.int(&bounded), 10);
    serve(&flags, [("I", json!(-5))]);
    assert_eq!(flags.int(&bounded), 1);

    let bounded = D.bounded(0.0, 1.0);
    serve(&flags, [("D", json!(3.5))]);
    assert!((flags.double(&bounded) - 1.0).abs() < f64::EPSILON);
}

#[test]
fn an_on_read_flag_sees_each_new_configuration_and_an_app_start_flag_keeps_the_first() {
    let at_start = IntFlag::on_app_start("I", 7);
    let flags = served([("I", json!(1))]);
    assert_eq!(flags.int(&at_start), 1);

    serve(&flags, [("I", json!(2))]);
    assert_eq!(flags.int(&I), 2, "on read: the new value");
    assert_eq!(flags.int(&at_start), 1, "at app start: the value of the first read");
}

#[test]
fn an_app_start_flag_first_read_before_any_configuration_keeps_its_default() {
    let at_start = IntFlag::on_app_start("I", 7);
    let flags = Flags::default();
    assert_eq!(flags.int(&at_start), 7);

    serve(&flags, [("I", json!(1))]);
    assert_eq!(flags.int(&at_start), 7);
}

#[test]
fn the_stored_configuration_is_loaded_once() {
    let flags = Flags::default();
    flags.load_once::<()>(|| Ok(Some(your_phone([("I", json!(1))])))).unwrap();
    flags.load_once::<()>(|| Ok(Some(your_phone([("I", json!(2))])))).unwrap();
    assert_eq!(flags.int(&I), 1);

    let failing = Flags::default();
    assert_eq!(failing.load_once(|| Err("corrupt")), Err("corrupt"));
    failing.load_once::<()>(|| Ok(Some(your_phone([("I", json!(3))])))).unwrap();
    assert_eq!(failing.int(&I), 3, "a failed load is retried");
}

#[tokio::test(start_paused = true)]
async fn a_replacement_is_announced_to_subscribers() {
    let flags = Flags::default();
    let mut changes = flags.subscribe();
    let clone = flags.clone();

    clone.replace(your_phone([("B", json!(false))]));
    changes.changed().await.unwrap();
    assert!(!flags.bool(&B), "every clone reads the same configuration");
}
