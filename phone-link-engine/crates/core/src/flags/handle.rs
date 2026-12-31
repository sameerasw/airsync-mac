//! [`Flags`]: the served configuration of this process and the reads of every flag.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, OnceLock, RwLock};

use serde_json::Value;
use tokio::sync::watch;
use tracing::error;

use super::definition::{BoolFlag, ChangeTime, DoubleFlag, IntFlag, StringFlag};
use super::served::ServedConfig;
use crate::sync::{MutexExt, RwLockExt};

/// The served configuration of this process, which every flag reader evaluates against.
///
/// A cheap `Clone` over one shared state: every layer of the engine holds the same one. Until a
/// configuration is stored every flag reads its default.
#[derive(Clone)]
pub struct Flags {
    shared: Arc<Shared>,
}

struct Shared {
    /// The configuration now.
    live: RwLock<Option<Arc<ServedConfig>>>,
    /// The configuration of the first read of an app-start flag in this process.
    session: OnceLock<Option<Arc<ServedConfig>>>,
    /// The stored configuration was loaded (once per process).
    loaded: Mutex<bool>,
    /// Bumped by every replacement of the configuration.
    changes: watch::Sender<u64>,
    /// The flags whose served value had another type, logged once per configuration.
    mistyped: Mutex<HashSet<&'static str>>,
}

impl Default for Flags {
    fn default() -> Self {
        Self {
            shared: Arc::new(Shared {
                live: RwLock::new(None),
                session: OnceLock::new(),
                loaded: Mutex::new(false),
                changes: watch::channel(0).0,
                mistyped: Mutex::new(HashSet::new()),
            }),
        }
    }
}

impl std::fmt::Debug for Flags {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Flags").field("served", &self.shared.live.read_or_recover().is_some()).finish()
    }
}

impl Flags {
    /// Puts the stored configuration in place with `load`, the first time only: a later call keeps
    /// the configuration, which every replacement wrote to the store first.
    pub fn load_once<E>(&self, load: impl FnOnce() -> Result<Option<ServedConfig>, E>) -> Result<(), E> {
        let mut loaded = self.shared.loaded.lock_or_panic();
        if *loaded {
            return Ok(());
        }

        if let Some(served) = load()? {
            *self.shared.live.write_or_panic() = Some(Arc::new(served));
        }
        *loaded = true;
        Ok(())
    }

    /// Replaces the configuration with a newly accepted one: flags that change on read see it from
    /// their next read on, and the subscribers hear of it.
    pub fn replace(&self, served: ServedConfig) {
        *self.shared.live.write_or_panic() = Some(Arc::new(served));
        self.shared.mistyped.lock_or_recover().clear();
        self.shared.changes.send_modify(|n| *n += 1);
    }

    /// The configuration now, `None` before one is stored.
    pub fn served(&self) -> Option<Arc<ServedConfig>> {
        self.shared.live.read_or_recover().clone()
    }

    /// Changes each time the configuration is replaced.
    pub fn subscribe(&self) -> watch::Receiver<u64> {
        self.shared.changes.subscribe()
    }

    pub fn bool(&self, flag: &BoolFlag) -> bool {
        match self.value(flag.name, flag.change) {
            None => flag.default,
            Some(Value::Bool(b)) => b,
            Some(other) => self.mistyped(flag.name, &other, flag.default),
        }
    }

    pub fn int(&self, flag: &IntFlag) -> i64 {
        let value = match self.value(flag.name, flag.change) {
            None => flag.default,
            Some(v) => match as_int(&v) {
                Some(n) => n,
                None => self.mistyped(flag.name, &v, flag.default),
            },
        };
        match flag.bounds {
            Some((min, max)) => value.clamp(min, max),
            None => value,
        }
    }

    pub fn double(&self, flag: &DoubleFlag) -> f64 {
        let value = match self.value(flag.name, flag.change) {
            None => flag.default,
            Some(v) => match as_double(&v) {
                Some(n) => n,
                None => self.mistyped(flag.name, &v, flag.default),
            },
        };
        match flag.bounds {
            Some((min, max)) => value.clamp(min, max),
            None => value,
        }
    }

    pub fn string(&self, flag: &StringFlag) -> String {
        match self.value(flag.name, flag.change) {
            None => flag.default.to_string(),
            Some(Value::String(s)) => s,
            Some(other) => self.mistyped(flag.name, &other, flag.default.to_string()),
        }
    }

    /// The served value of `name` in the view `change` reads.
    fn value(&self, name: &str, change: ChangeTime) -> Option<Value> {
        let view = match change {
            ChangeTime::OnRead => self.served(),
            ChangeTime::OnAppStart => self.shared.session.get_or_init(|| self.served()).clone(),
        };
        view?.parameter(name).cloned()
    }

    /// The default of a flag whose served value has another type; logged once per configuration.
    fn mistyped<T>(&self, name: &'static str, value: &Value, default: T) -> T {
        if self.shared.mistyped.lock_or_recover().insert(name) {
            error!(
                feature = name,
                value_type = json_type(value),
                "served flag value has another type; the default is used"
            );
        }
        default
    }
}

/// An Int64 read: an integer, else a floating-point value cut toward zero, else a string holding
/// either.
fn as_int(value: &Value) -> Option<i64> {
    match value {
        Value::Number(n) => n.as_i64().or_else(|| n.as_f64().and_then(double_to_int)),
        Value::String(s) => {
            let s = s.trim();
            s.parse::<i64>().ok().or_else(|| s.parse::<f64>().ok().and_then(double_to_int))
        }
        _ => None,
    }
}

/// A Double read: a number, else a string holding one.
fn as_double(value: &Value) -> Option<f64> {
    match value {
        Value::Number(n) => n.as_f64(),
        Value::String(s) => s.trim().parse::<f64>().ok().filter(|d| d.is_finite()),
        _ => None,
    }
}

#[expect(clippy::cast_possible_truncation, reason = "a served floating-point value read as an integer")]
fn double_to_int(d: f64) -> Option<i64> {
    d.is_finite().then_some(d.trunc() as i64)
}

fn json_type(value: &Value) -> &'static str {
    match value {
        Value::Null => "null",
        Value::Bool(_) => "boolean",
        Value::Number(_) => "number",
        Value::String(_) => "string",
        Value::Array(_) => "array",
        Value::Object(_) => "object",
    }
}
