//! One record per minute of what the ring measured: effort, motion, gait and heart rate.
//!
//! Everything that needs to know "what was the wearer doing at 18:04" reads this, so the
//! workout detector, step estimate, stress and Health export cannot disagree about time.
//! A field is `None` when the ring reported nothing for that minute, and a minute with no
//! data at all has no record: gaps stay gaps.
//!
//! Units and limits:
//! * `met` is the ring's own per-minute effort (`activity_information`), dated forward from
//!   the event stamp as `build_summary` and the activity runner do. The direction is
//!   inherited, not independently confirmed.
//! * `gait` counts gait records (`0x7e`), each describing three 10-second windows. What
//!   their columns mean is undocumented, so only their number is used.
//! * `hr` uses quality-gated estimates only, for the reasons given in `hourly_hr`.

use std::collections::BTreeMap;

use serde_json::Value;

use crate::ring_time::RingClock;

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Minute {
    pub met: Option<f64>,
    /// Seconds of motion, 0..=60.
    pub motion_s: Option<f64>,
    pub gait: u8,
    pub hr: Option<f64>,
}

/// Minutes since the Unix epoch (UTC) to what was measured then.
pub type Timeline = BTreeMap<i64, Minute>;

pub fn build(events: &[(i64, u8, String, i64)], clock: &RingClock) -> Timeline {
    let mut out = Timeline::new();
    let mut hr: BTreeMap<i64, (f64, u32)> = BTreeMap::new();
    for (ds, tag, body, captured) in events {
        let name = oura_protocol::events::event_name(*tag);
        if !matches!(
            name,
            "activity_information"
                | "motion_event"
                | "real_step_event_feature_1"
                | "green_ibi_quality_event"
        ) {
            continue;
        }
        let at = clock.resolve(*ds, *captured);
        if !at.source.is_dated() {
            continue;
        }
        let minute = (at.unix / 60.0).floor() as i64;
        if name == "real_step_event_feature_1" {
            let m = out.entry(minute).or_default();
            m.gait = m.gait.saturating_add(1);
            continue;
        }
        let Ok(v) = serde_json::from_str::<Value>(body) else {
            continue;
        };
        match name {
            "activity_information" => {
                for (i, met) in v["met"].as_array().into_iter().flatten().enumerate() {
                    if let Some(met) = met.as_f64() {
                        out.entry(minute + i as i64).or_default().met = Some(met);
                    }
                }
            }
            "motion_event" => {
                if let Some(s) = v["motion_seconds"].as_f64() {
                    let m = out.entry(minute).or_default();
                    m.motion_s = Some((m.motion_s.unwrap_or(0.0) + s).min(60.0));
                }
            }
            _ => {
                for bpm in v["hr_bpm"].as_array().into_iter().flatten() {
                    if let Some(bpm) = bpm.as_f64().filter(|b| (30.0..=240.0).contains(b)) {
                        let e = hr.entry(minute).or_default();
                        e.0 += bpm;
                        e.1 += 1;
                    }
                }
            }
        }
    }
    for (minute, (sum, n)) in hr {
        out.entry(minute).or_default().hr = Some(sum / n as f64);
    }
    out
}

/// Estimated steps in a minute, or `None` when the ring gave no gait evidence.
///
/// Effort alone is not walking: a swim or a ride reaches the same MET. Cadence bands are
/// the usual adult walking and running ranges, so this is an estimate until calibrated.
/// A gait record covers 30 seconds, so a minute with one is credited half a minute.
pub fn estimated_steps(m: &Minute) -> Option<f64> {
    if m.gait == 0 {
        return None;
    }
    let met = m.met?;
    let share = f64::from(m.gait.min(2)) / 2.0;
    Some(share * if met >= 7.0 {
        155.0
    } else if met >= 3.0 {
        110.0
    } else if met >= 2.0 {
        80.0
    } else {
        0.0
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const T0: i64 = 1_790_000_040; // on a minute boundary

    fn ev(ds: i64, tag: u8, v: Value) -> (i64, u8, String, i64) {
        (ds, tag, v.to_string(), T0 + 7200)
    }

    #[test]
    fn joins_streams_by_minute_and_leaves_gaps() {
        assert_eq!(T0 % 60, 0);
        let events = vec![
            ev(0, 0x42, json!({ "unix_time": T0 })),
            ev(600, 0x50, json!({ "state": 0, "met": [1.5, 4.0] })),
            ev(1200, 0x47, json!({ "motion_seconds": 20 })),
            ev(1500, 0x47, json!({ "motion_seconds": 25 })),
            ev(1500, 0x7e, json!({ "fields": [] })),
            ev(1500, 0x80, json!({ "hr_bpm": [100, 110, 500] })),
            ev(6000, 0x47, json!({ "motion_seconds": 1 })),
        ];
        let t = build(&events, &RingClock::from_events(&events));
        let m = T0 / 60;
        assert_eq!(t.len(), 3);
        assert_eq!(t[&(m + 1)].met, Some(1.5));
        assert_eq!(
            t[&(m + 2)],
            Minute { met: Some(4.0), motion_s: Some(45.0), gait: 1, hr: Some(105.0) }
        );
        assert!(!t.contains_key(&(m + 5)));
    }

    #[test]
    fn replayed_effort_is_not_counted_twice() {
        let events = vec![
            ev(0, 0x42, json!({ "unix_time": T0 })),
            ev(600, 0x50, json!({ "met": [3.0] })),
            ev(601, 0x50, json!({ "met": [3.0] })),
        ];
        let t = build(&events, &RingClock::from_events(&events));
        assert_eq!(t.values().filter_map(|m| m.met).sum::<f64>(), 3.0);
    }

    #[test]
    fn effort_without_gait_is_not_steps() {
        let swim = Minute { met: Some(8.0), motion_s: Some(60.0), ..Default::default() };
        assert_eq!(estimated_steps(&swim), None);
        assert_eq!(estimated_steps(&Minute { gait: 2, ..swim }), Some(155.0));
        assert_eq!(estimated_steps(&Minute { gait: 5, ..swim }), Some(155.0));
    }

    #[test]
    fn one_gait_record_is_half_a_minute_of_walking() {
        let walk = Minute { met: Some(3.5), gait: 1, ..Default::default() };
        assert_eq!(estimated_steps(&walk), Some(55.0));
        assert_eq!(estimated_steps(&Minute { gait: 2, ..walk }), Some(110.0));
    }
}
