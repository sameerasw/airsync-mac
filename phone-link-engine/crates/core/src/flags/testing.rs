//! Serving flag values in tests.

use serde_json::{Map, Value};

use super::{Allocations, Flags, ServedConfig, ServedParameters, YOUR_PHONE_CONFIG};

/// A configuration that serves `values` (flag name → JSON value) and nothing else.
pub fn your_phone<'a>(values: impl IntoIterator<Item = (&'a str, Value)>) -> ServedConfig {
    let parameters: Map<String, Value> = values.into_iter().map(|(k, v)| (k.to_string(), v)).collect();
    ServedConfig {
        configs: vec![ServedParameters { id: YOUR_PHONE_CONFIG.to_string(), parameters }],
        flighting_version: Some(1),
        impression_id: Some("impression".into()),
        allocations: Allocations::AssignmentContext(String::new()),
    }
}

/// Serves `values` to `flags` as a newly accepted configuration.
pub fn serve<'a>(flags: &Flags, values: impl IntoIterator<Item = (&'a str, Value)>) {
    flags.replace(your_phone(values));
}

/// Flags that serve `values`.
pub fn served<'a>(values: impl IntoIterator<Item = (&'a str, Value)>) -> Flags {
    let flags = Flags::default();
    serve(&flags, values);
    flags
}
