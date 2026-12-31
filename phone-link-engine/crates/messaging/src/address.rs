//! The normalised form of an address: its E.164 form, taken with the region its SIM or the phone gives.

use phonelink_features::shared::phone_number;

use super::parse::SubscriptionRow;

/// The region an address is normalised with.
///
/// The subscription's `countryIsos` entry when non-empty, else the phone's country.
pub(super) fn normalization_region<'a>(
    subscription: Option<&'a SubscriptionRow>,
    phone_country: Option<&'a str>,
) -> Option<&'a str> {
    match subscription {
        Some(s) if !s.country_iso.is_empty() => Some(s.country_iso.as_str()),
        _ => phone_country,
    }
}

/// The E.164 form of `address` with `region`; an address that does not parse is kept unchanged.
pub(super) fn normalize(address: &str, region: Option<&str>) -> String {
    phone_number::to_e164(address, region).unwrap_or_else(|| address.to_string())
}
