//! Phone Link's remote flags: what a served configuration holds, and how a reader evaluates a flag
//! against it.
//!
//! A flag has a name, a type, a change time and, at its reader, a default (the compiled default).
//! A read looks the name up in the parameters of the served configuration whose `Id` is
//! [`YOUR_PHONE_CONFIG`]: no configuration or no such name gives the default, a value converts to the
//! flag's type (an integer flag also takes a floating-point value or a number in a string), a value
//! that does not convert gives the default, and a bounded reader clamps the result. A flag that
//! changes on read sees the configuration as it is now; one that changes at app start sees a copy
//! taken at the first such read of the process.
//!
//! The configuration is fetched and stored by `remote_config`; this module only holds it.

mod definition;
mod handle;
mod served;
#[cfg(any(test, feature = "test-support"))]
pub mod testing;

pub use definition::{BoolFlag, ChangeTime, DoubleFlag, IntFlag, StringFlag};
pub use handle::Flags;
pub use served::{Allocations, ServedConfig, ServedParameters};

/// The `Id` of the configuration Phone Link's flags are read from.
pub const YOUR_PHONE_CONFIG: &str = "YourPhone";

#[cfg(test)]
mod tests;
