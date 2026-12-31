//! The body of a `2xx` response: a configuration, JSON `null`, or something that is not one.

use serde_json::{Map, Value};

use crate::flags::{Allocations, ServedConfig, ServedParameters};

/// What a `2xx` body holds.
#[derive(Debug, Clone, PartialEq)]
pub(super) enum Body {
    Config(ServedConfig),
    /// JSON `null`: nothing to store.
    Null,
}

/// Parses a `2xx` body; `Err` says why it is not a configuration.
pub(super) fn parse(body: &[u8]) -> Result<Body, String> {
    let value: Value = serde_json::from_slice(body).map_err(|e| format!("not JSON: {e}"))?;
    let object = match value {
        Value::Null => return Ok(Body::Null),
        Value::Object(o) => o,
        _ => return Err("not an object".into()),
    };

    let configs = match object.get("Configs") {
        Some(Value::Array(configs)) => configs.iter().map(config).collect::<Result<Vec<_>, _>>()?,
        Some(_) => return Err("Configs is not an array".into()),
        None => return Err("no Configs".into()),
    };

    let flighting_version = match object.get("FlightingVersion") {
        None | Some(Value::Null) => None,
        Some(Value::Number(n)) => Some(n.as_i64().ok_or("FlightingVersion is not an integer")?),
        Some(_) => return Err("FlightingVersion is not an integer".into()),
    };

    let impression_id = match object.get("ImpressionId") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.clone()),
        Some(_) => return Err("ImpressionId is not a string".into()),
    };

    Ok(Body::Config(ServedConfig { configs, flighting_version, impression_id, allocations: allocations(&object)? }))
}

fn config(value: &Value) -> Result<ServedParameters, String> {
    let Value::Object(config) = value else {
        return Err("a config is not an object".into());
    };
    let Some(Value::String(id)) = config.get("Id") else {
        return Err("a config has no string Id".into());
    };
    let Some(Value::Object(parameters)) = config.get("Parameters") else {
        return Err("a config has no Parameters object".into());
    };
    Ok(ServedParameters { id: id.clone(), parameters: parameters.clone() })
}

/// `AssignmentContext`, else `Features`; a response with neither is not a configuration.
fn allocations(object: &Map<String, Value>) -> Result<Allocations, String> {
    match (object.get("AssignmentContext"), object.get("Features")) {
        (Some(Value::String(context)), _) => Ok(Allocations::AssignmentContext(context.clone())),
        (Some(_), _) => Err("AssignmentContext is not a string".into()),
        (None, Some(Value::Array(features))) => features
            .iter()
            .map(|f| f.as_str().map(str::to_string).ok_or_else(|| "a Features entry is not a string".to_string()))
            .collect::<Result<Vec<_>, _>>()
            .map(Allocations::Features),
        (None, Some(_)) => Err("Features is not an array".into()),
        (None, None) => Err("neither AssignmentContext nor Features".into()),
    }
}
