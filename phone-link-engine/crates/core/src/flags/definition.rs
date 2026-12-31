//! A flag as its reader declares it: name, change time, default and bounds.

/// When a flag sees a newly served value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChangeTime {
    /// At its next read.
    OnRead,
    /// At the next app start: every read in this process sees the configuration of the first such read.
    OnAppStart,
}

/// A Boolean flag.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BoolFlag {
    pub name: &'static str,
    pub change: ChangeTime,
    pub default: bool,
}

impl BoolFlag {
    pub const fn on_read(name: &'static str, default: bool) -> Self {
        Self { name, change: ChangeTime::OnRead, default }
    }
}

/// An Int64 flag; a bounded reader clamps the value to `bounds`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IntFlag {
    pub name: &'static str,
    pub change: ChangeTime,
    pub default: i64,
    /// `(min, max)`, both included.
    pub bounds: Option<(i64, i64)>,
}

impl IntFlag {
    pub const fn on_read(name: &'static str, default: i64) -> Self {
        Self { name, change: ChangeTime::OnRead, default, bounds: None }
    }

    pub const fn on_app_start(name: &'static str, default: i64) -> Self {
        Self { name, change: ChangeTime::OnAppStart, default, bounds: None }
    }

    /// This flag read with bounds `min..=max`.
    pub const fn bounded(self, min: i64, max: i64) -> Self {
        assert!(min <= max, "a flag's bounds are ordered");
        Self { bounds: Some((min, max)), ..self }
    }
}

/// A Double flag; a bounded reader clamps the value to `bounds`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DoubleFlag {
    pub name: &'static str,
    pub change: ChangeTime,
    pub default: f64,
    /// `(min, max)`, both included.
    pub bounds: Option<(f64, f64)>,
}

impl DoubleFlag {
    pub const fn on_read(name: &'static str, default: f64) -> Self {
        Self { name, change: ChangeTime::OnRead, default, bounds: None }
    }

    /// This flag read with bounds `min..=max`.
    pub const fn bounded(self, min: f64, max: f64) -> Self {
        assert!(min <= max, "a flag's bounds are ordered");
        Self { bounds: Some((min, max)), ..self }
    }
}

/// A String flag.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StringFlag {
    pub name: &'static str,
    pub change: ChangeTime,
    pub default: &'static str,
}

impl StringFlag {
    pub const fn on_read(name: &'static str, default: &'static str) -> Self {
        Self { name, change: ChangeTime::OnRead, default }
    }
}
