//! Decisions, kept apart from Apple and the phone so they can be tested.

use serde::{Deserialize, Serialize};
use std::time::UNIX_EPOCH;

const HOUR: u64 = 3600;
const DAY: u64 = 24 * HOUR;

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct State {
    pub build: Option<u64>,
    pub package_id: Option<String>,
    pub udid: Option<String>,
    pub expires: Option<u64>,
    pub last_success: Option<u64>,
    /// Only runs nobody started count as proof that the schedule works.
    pub last_scheduled: Option<u64>,
    /// A newer package is waiting to be installed.
    pub changed: bool,
    pub failures: u32,
}

#[derive(Debug, Clone)]
pub struct Installed {
    pub bundle: String,
    pub build: Option<u64>,
}

#[derive(Debug, Clone)]
pub struct Signed {
    pub bundle: String,
    pub build: u64,
    pub verified: bool,
    pub health: bool,
    pub expires: u64,
}

pub struct Profile {
    pub entitlements: plist::Dictionary,
    pub expires: u64,
}

/// Renews with four days left, so several days of an unreachable phone do no harm.
pub fn due(s: &State, now: u64) -> bool {
    s.changed || s.expires.is_none_or(|e| e < now + 4 * DAY)
}
pub fn urgent(s: &State, now: u64) -> bool {
    s.expires.is_none_or(|e| e < now + 36 * HOUR)
}
/// One failure is usually a sleeping phone. Speak up when it repeats or time is short.
pub fn worth_telling(s: &State, now: u64) -> bool {
    s.failures == 3 || s.failures % 8 == 0 || urgent(s, now)
}

/// Free signing adds the team to the app ID, so match the original ID plus one part.
pub fn same_app(installed: &str, package: &str) -> bool {
    installed == package
        || installed.strip_prefix(package).and_then(|r| r.strip_prefix('.')).is_some_and(|r| !r.is_empty() && !r.contains('.'))
}

/// The last gate before anything reaches the phone.
pub fn check(new: &Signed, current: Option<&Installed>, now: u64) -> Result<(), String> {
    if !new.verified {
        return Err("The new signature is not valid. Nothing was installed.".into());
    }
    if !new.health {
        return Err("Apple Health permission is missing from the new signature. Nothing was installed.".into());
    }
    if new.expires < now + 5 * DAY {
        return Err("The new signature would expire too soon. Nothing was installed.".into());
    }
    let Some(current) = current else {
        return Err("Ringfolio is not on this iPhone. Install it once with iloader first.".into());
    };
    if current.bundle != new.bundle {
        return Err("The app ID changed, so this would become a second app without your data. Nothing was installed.".into());
    }
    if current.build.is_some_and(|b| b > new.build) {
        return Err("The iPhone has a newer version. Run “ringfolio-resign use” with that package. Nothing was installed.".into());
    }
    Ok(())
}

/// Apple's profile is a signed wrapper around a plain property list.
pub fn profile(data: &[u8]) -> Option<Profile> {
    let find = |needle: &[u8], from: usize| data[from..].windows(needle.len()).position(|w| w == needle).map(|i| i + from);
    let start = find(b"<?xml", 0)?;
    let end = find(b"</plist>", start)? + b"</plist>".len();
    let p: plist::Dictionary = plist::from_bytes(&data[start..end]).ok()?;
    let expires: std::time::SystemTime = p.get("ExpirationDate")?.as_date()?.into();
    Some(Profile {
        entitlements: p.get("Entitlements")?.as_dictionary()?.clone(),
        expires: expires.duration_since(UNIX_EPOCH).ok()?.as_secs(),
    })
}

/// Apple reports this in milliseconds in some replies and seconds in others.
pub fn seconds(t: u64) -> u64 {
    if t > 100_000_000_000 { t / 1000 } else { t }
}
fn span(s: u64) -> String {
    match s {
        s if s >= 2 * DAY => format!("{} days", s / DAY),
        s if s >= 2 * HOUR => format!("{} hours", s / HOUR),
        s => format!("{} minutes", s / 60),
    }
}
pub fn until(t: u64, now: u64) -> String {
    if t <= now { "no longer (expired)".into() } else { format!("for {}", span(t - now)) }
}
pub fn ago(t: u64, now: u64) -> String {
    format!("{} ago", span(now.saturating_sub(t)))
}
pub fn login_note(expiry: u64, now: u64) -> String {
    let e = seconds(expiry);
    if e <= now { "expired, sign in again".into() } else { format!("valid for {}", span(e - now)) }
}

#[cfg(test)]
mod tests {
    use super::*;
    const NOW: u64 = 1_800_000_000;

    fn signed() -> Signed {
        Signed { bundle: "io.x.app.TEAM".into(), build: 2, verified: true, health: true, expires: NOW + 7 * DAY }
    }
    fn on_phone(bundle: &str, build: u64) -> Installed {
        Installed { bundle: bundle.into(), build: Some(build) }
    }

    #[test]
    fn a_good_signature_goes_over_the_same_or_an_older_build() {
        assert!(check(&signed(), Some(&on_phone("io.x.app.TEAM", 2)), NOW).is_ok());
        assert!(check(&signed(), Some(&on_phone("io.x.app.TEAM", 1)), NOW).is_ok());
    }

    #[test]
    fn nothing_that_could_cost_data_or_health_is_installed() {
        let phone = on_phone("io.x.app.TEAM", 2);
        assert!(check(&Signed { health: false, ..signed() }, Some(&phone), NOW).unwrap_err().contains("Health"));
        assert!(check(&Signed { verified: false, ..signed() }, Some(&phone), NOW).is_err());
        assert!(check(&Signed { expires: NOW + DAY, ..signed() }, Some(&phone), NOW).is_err());
        assert!(check(&signed(), Some(&on_phone("io.x.app.OTHER", 2)), NOW).unwrap_err().contains("app ID"));
        assert!(check(&signed(), Some(&on_phone("io.x.app.TEAM", 3)), NOW).unwrap_err().contains("newer"));
        assert!(check(&signed(), None, NOW).is_err());
    }

    #[test]
    fn renews_with_days_to_spare() {
        let s = |left: u64| State { expires: Some(NOW + left), ..Default::default() };
        assert!(!due(&s(6 * DAY), NOW));
        assert!(due(&s(3 * DAY), NOW));
        assert!(due(&State::default(), NOW));
        assert!(due(&State { changed: true, ..s(6 * DAY) }, NOW));
        assert!(!urgent(&s(3 * DAY), NOW));
        assert!(urgent(&s(DAY), NOW));
    }

    #[test]
    fn one_missed_try_stays_quiet() {
        let s = |failures| State { failures, expires: Some(NOW + 3 * DAY), ..Default::default() };
        assert!(!worth_telling(&s(1), NOW));
        assert!(worth_telling(&s(3), NOW));
        assert!(worth_telling(&State { expires: Some(NOW + HOUR), ..s(1) }, NOW));
    }

    #[test]
    fn finds_the_app_whatever_team_signed_it() {
        assert!(same_app("io.x.app.TEAM", "io.x.app"));
        assert!(same_app("io.x.app", "io.x.app"));
        assert!(!same_app("io.x.apple", "io.x.app"));
        assert!(!same_app("io.x.app.TEAM.widget", "io.x.app"));
    }

    #[test]
    fn reads_the_profile_inside_its_wrapper() {
        let xml = r#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>ExpirationDate</key><date>2027-01-15T08:00:00Z</date><key>Entitlements</key><dict><key>com.apple.developer.healthkit</key><true/></dict></dict></plist>"#;
        let mut data = vec![0x30, 0x82, 0xff];
        data.extend(xml.as_bytes());
        data.extend([0, 0xa0]);
        let p = profile(&data).unwrap();
        assert_eq!(p.expires, 1_800_000_000);
        assert_eq!(p.entitlements.get("com.apple.developer.healthkit").and_then(|v| v.as_boolean()), Some(true));
        assert!(profile(b"nonsense").is_none());
    }

    #[test]
    fn understands_both_of_apples_time_units() {
        assert_eq!(seconds(1_800_000_000_000), 1_800_000_000);
        assert_eq!(seconds(1_800_000_000), 1_800_000_000);
        assert!(login_note(NOW - 1, NOW).contains("expired"));
    }
}
