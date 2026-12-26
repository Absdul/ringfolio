//! Daytime physiological stress, estimated from heart rate while the wearer is still.
//!
//! Heart rate rises with movement, so minutes with effort, gait or much motion, and the
//! minutes just after them, are masked. What is left is compared with the wearer's own
//! still daytime heart rate from earlier days. It cannot tell worry from caffeine, heat or
//! illness, so it is an estimate of arousal, not of mood.

use serde_json::{json, Value};

use crate::sleep_score::causal_baseline;
use crate::timeline::{Minute, Timeline};

const DAY: i64 = 1440;
const BIN: i64 = 15;
const COOL_DOWN_MIN: i64 = 10;
const MIN_BASELINE_BINS: usize = 24;
const MIN_RESILIENCE_DAYS: usize = 14;

fn moving(m: &Minute) -> bool {
    m.gait > 0 || m.met.is_some_and(|v| v >= 2.0) || m.motion_s.is_some_and(|s| s >= 25.0)
}

/// Mean still heart rate per 15 minutes, for bins with at least two usable minutes.
fn still_bins(t: &Timeline, from: i64, to: i64, asleep: &[(i64, i64)]) -> Vec<(i64, f64)> {
    let mut bins: std::collections::BTreeMap<i64, Vec<f64>> = Default::default();
    for (&m, x) in t.range(from..to) {
        let Some(hr) = x.hr else { continue };
        if asleep.iter().any(|(s, e)| (*s..*e).contains(&m))
            || t.range(m - COOL_DOWN_MIN..=m).any(|(_, p)| moving(p))
        {
            continue;
        }
        bins.entry(m.div_euclid(BIN) * BIN).or_default().push(hr);
    }
    bins.into_iter()
        .filter(|(_, v)| v.len() >= 2)
        .map(|(b, v)| (b, v.iter().sum::<f64>() / v.len() as f64))
        .collect()
}

/// `day_start` is the local midnight, in minutes since the epoch.
pub fn day(t: &Timeline, day_start: i64, asleep: &[(i64, i64)]) -> Value {
    let history: Vec<f64> = still_bins(t, day_start - 14 * DAY, day_start, asleep).into_iter().map(|b| b.1).collect();
    if history.len() < MIN_BASELINE_BINS {
        return json!({ "status": "learning", "source": "estimated", "bins": [] });
    }
    let (mean, sd) = causal_baseline(&history).expect("checked length");
    let sd = sd.max(3.0);
    let bins: Vec<(i64, &str)> = still_bins(t, day_start, day_start + DAY, asleep)
        .into_iter()
        .map(|(b, hr)| {
            let z = (hr - mean) / sd;
            (b, if z >= 1.0 { "stressed" } else if z <= -0.75 { "restored" } else { "steady" })
        })
        .collect();
    let minutes = |k: &str| bins.iter().filter(|b| b.1 == k).count() as i64 * BIN;
    json!({
        "status": if bins.is_empty() { "no_data" } else { "ready" },
        "source": "estimated",
        "baseline_hr": mean.round(),
        "stressed_min": minutes("stressed"),
        "restored_min": minutes("restored"),
        "measured_min": bins.len() as i64 * BIN,
        "bins": bins.iter().map(|(b, k)| json!({ "unix": b * 60, "level": k })).collect::<Vec<_>>(),
    })
}

/// Multi-week balance of recovery against strain. Needs two weeks of measured days.
pub fn resilience(days: &[Value]) -> Value {
    let used: Vec<(f64, f64)> = days
        .iter()
        .filter(|d| d["measured_min"].as_i64().unwrap_or(0) >= 60)
        .map(|d| {
            let n = d["measured_min"].as_f64().unwrap_or(1.0);
            (d["restored_min"].as_f64().unwrap_or(0.0) / n, d["stressed_min"].as_f64().unwrap_or(0.0) / n)
        })
        .collect();
    if used.len() < MIN_RESILIENCE_DAYS {
        return json!({ "status": "learning", "days": used.len(), "days_needed": MIN_RESILIENCE_DAYS, "source": "estimated" });
    }
    let balance = used.iter().map(|(r, s)| r - s).sum::<f64>() / used.len() as f64;
    let level = match balance {
        b if b >= 0.15 => "strong",
        b if b >= -0.05 => "solid",
        b if b >= -0.2 => "adequate",
        _ => "limited",
    };
    json!({ "status": "ready", "level": level, "balance": (balance * 100.0).round() / 100.0, "days": used.len(), "source": "estimated" })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fill(t: &mut Timeline, from: i64, n: i64, hr: f64, met: f64) {
        for m in from..from + n {
            t.insert(m, Minute { hr: Some(hr), met: Some(met), ..Default::default() });
        }
    }

    #[test]
    fn raised_heart_rate_counts_only_while_still() {
        let mut t = Timeline::new();
        for d in 0..3 {
            fill(&mut t, d * DAY + 600, 240, 65.0, 1.2);
        }
        let today = 3 * DAY;
        fill(&mut t, today + 600, 60, 82.0, 1.2); // still and raised
        fill(&mut t, today + 720, 60, 130.0, 6.0); // exercising
        fill(&mut t, today + 780, 10, 110.0, 1.2); // recovering from it
        let v = day(&t, today, &[]);
        assert_eq!(v["stressed_min"], 60);
        assert_eq!(v["measured_min"], 60);
    }

    #[test]
    fn needs_history_first() {
        let mut t = Timeline::new();
        fill(&mut t, 600, 120, 80.0, 1.0);
        assert_eq!(day(&t, 0, &[])["status"], "learning");
        assert_eq!(resilience(&[])["status"], "learning");
    }
}
