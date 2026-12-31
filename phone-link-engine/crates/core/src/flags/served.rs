//! The configurations of one accepted response, as stored and as the flags read them.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use super::YOUR_PHONE_CONFIG;

/// One served configuration: its `Id` and its `Parameters`, each value as the JSON it arrived as.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ServedParameters {
    pub id: String,
    pub parameters: Map<String, Value>,
}

/// The allocations of a response: its `AssignmentContext`, else its `Features`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum Allocations {
    AssignmentContext(String),
    Features(Vec<String>),
}

/// What an accepted response stored; no flag reads the version, the impression id or the
/// allocations.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ServedConfig {
    pub configs: Vec<ServedParameters>,
    pub flighting_version: Option<i64>,
    pub impression_id: Option<String>,
    pub allocations: Allocations,
}

impl ServedConfig {
    /// The value served for flag `name`: a parameter of the configuration whose `Id` is `YourPhone`,
    /// names compared case-sensitively.
    pub fn parameter(&self, name: &str) -> Option<&Value> {
        self.configs.iter().find(|c| c.id == YOUR_PHONE_CONFIG)?.parameters.get(name)
    }
}
