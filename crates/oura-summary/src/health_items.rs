//! What may be written to Apple Health, as a flat list of items with lasting ids.
//!
//! The client pairs each id with a version number, so writing the same item twice is a
//! no-op and a changed value replaces the old one. Ids therefore come from *when* a thing
//! happened, never from its value or its position in a list.
//!
//! Sleep segments are the one case where a re-analysis can make an old item meaningless
//! (two segments become one). They carry a `group`; when a group is present its list is
//! complete, and the client removes that group's other items. Nothing else is ever removed
//! because it is absent: the ring forgets, and Health must not.
//!
//! Deliberately not exported: skin temperature (no matching writable Health type), and
//! RMSSD under the SDNN type.

use serde_json::{json, Value};

use crate::ring_time::RingClock;
use crate::timeline::{estimated_steps, Timeline};

const BLOCK: i64 = 15;
const DAY: i64 = 1440;
/// Still waking minutes needed before a day has a resting heart rate.
const MIN_RESTING_MINUTES: usize = 20;

fn item(id: String, kind: &str, start: i64, end: i64, value: f64, source: &str) -> Value {
    json!({ "id": id, "type": kind, "start": start, "end": end, "value": value, "source": source })
}

fn round(v: f64, places: i32) -> f64 {
    let k = 10f64.powi(places);
    (v * k).round() / k
}

pub struct Context<'a> {
    pub events: &'a [(i64, u8, String, i64)],
    pub clock: &'a RingClock,
    pub timeline: &'a Timeline,
    /// `build_summary`'s output, for the night and workout figures.
    pub summary: &'a Value,
    pub weight_kg: f64,
    pub height_m: f64,
    pub bmr_kcal_day: f64,
    pub tz: f64,
}

/// `{ "items": [...], "groups": [...], "remove": [...] }` for everything ending after `since` (unix
/// seconds). `remove` lists workouts the wearer dismissed.
pub fn build(c: &Context, since: i64) -> Value {
    let mut items = Vec::new();
    let mut groups = Vec::new();
    let mut remove = Vec::new();
    let nights: Vec<&Value> = c.summary["nights"].as_array().into_iter().flatten().collect();
    let asleep: Vec<(i64, i64)> = nights
        .iter()
        .filter_map(|n| Some((n["start_unix"].as_i64()? / 60, n["end_unix"].as_i64()? / 60)))
        .collect();

    // A workout carries its own energy, so those minutes leave the 15-minute blocks:
    // Health adds up everything one app writes.
    let settled: Vec<(i64, i64)> = c.summary["workouts"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|w| matches!(w["status"].as_str(), Some("saved" | "confirmed")))
        .filter_map(|w| Some((w["start_unix"].as_i64()? / 60, w["end_unix"].as_i64()? / 60)))
        .collect();

    minutes(c, since, &asleep, &settled, &mut items);
    overnight_averages(c, since, &mut items);

    for n in &nights {
        let (Some(start), Some(end)) = (n["start_unix"].as_i64(), n["end_unix"].as_i64()) else {
            continue;
        };
        // An undated or download-time night could land on the wrong day in Health.
        if end < since || !matches!(n["clock_source"].as_str(), Some("anchor" | "projected")) {
            continue;
        }
        // Keyed by the UTC day of the midpoint: unchanged by travel or a trimmed edge.
        // A second sleep that day adds its own hour so it cannot overwrite the first.
        let mid = (start + end) / 2;
        let longest = nights
            .iter()
            .filter_map(|o| Some((o["start_unix"].as_i64()?, o["end_unix"].as_i64()?)))
            .filter(|(s, e)| ((s + e) / 2).div_euclid(86_400) == mid.div_euclid(86_400))
            .max_by_key(|(s, e)| e - s)
            == Some((start, end));
        let key = if longest {
            format!("{}", mid.div_euclid(86_400))
        } else {
            format!("{}.{}", mid.div_euclid(86_400), mid.rem_euclid(86_400) / 3600)
        };
        if let Some(v) = n["breath_rate"].as_f64() {
            items.push(item(format!("resp.{key}"), "respiratory_rate", start, end, v, "measured"));
        }
        if let Some(v) = n["spo2_mean"].as_f64().filter(|v| (70.0..=100.0).contains(v)) {
            items.push(item(format!("spo2.{key}"), "oxygen_saturation", start, end, v / 100.0, "estimated"));
        }
        // Until build 14 one night could also be written as a second copy under an hour of
        // its own. Naming those hours lets the client clear what it wrote there; a real
        // second sleep is in `items`, which always wins over a removal.
        for hour in start.div_euclid(3600)..=end.div_euclid(3600) {
            let copy = format!("{}.{}", hour.div_euclid(24), hour.rem_euclid(24));
            if copy != key {
                groups.push(json!(format!("sleep.{copy}")));
                remove.push(json!(format!("resp.{copy}")));
                remove.push(json!(format!("spo2.{copy}")));
            }
        }
        let group = format!("sleep.{key}");
        let segments = sleep_segments(n, start, end, &group);
        if !segments.is_empty() {
            groups.push(json!(group));
            items.extend(segments);
        }
    }

    for w in c.summary["workouts"].as_array().into_iter().flatten() {
        let (Some(id), Some(start), Some(end)) =
            (w["id"].as_str(), w["start_unix"].as_i64(), w["end_unix"].as_i64())
        else {
            continue;
        };
        match w["status"].as_str() {
            Some("dismissed") => remove.push(json!(format!("workout.{id}"))),
            Some("saved" | "confirmed") if end >= since => {
                let mut i = item(
                    format!("workout.{id}"),
                    "workout",
                    start,
                    end,
                    w["active_kcal"].as_f64().unwrap_or(0.0),
                    "estimated",
                );
                i["kind"] = w["kind"].clone();
                items.push(i);
            }
            _ => {}
        }
    }
    json!({ "items": items, "groups": groups, "remove": remove })
}

/// Per-minute heart rate, the daily resting rate, and 15-minute activity blocks.
fn minutes(c: &Context, since: i64, asleep: &[(i64, i64)], settled: &[(i64, i64)], items: &mut Vec<Value>) {
    let from = since.div_euclid(60).div_euclid(BLOCK) * BLOCK;
    let Some((&last, _)) = c.timeline.iter().next_back() else {
        return;
    };
    for (m, x) in c.timeline.range(from..) {
        if let Some(hr) = x.hr {
            items.push(item(format!("hr.{m}"), "heart_rate", m * 60, m * 60, round(hr, 0), "measured"));
        }
    }

    // Health's resting rate describes sitting quietly awake, not the overnight minimum, so
    // it comes from still waking minutes. The overnight figure stays inside the app.
    let offset = (c.tz * 60.0).round() as i64;
    let first_day = (from + offset).div_euclid(DAY);
    for day in first_day..=(last + offset).div_euclid(DAY) {
        let start = day * DAY - offset;
        // Wait for the day to finish so the value does not drift all afternoon.
        if last < start + DAY {
            break;
        }
        let mut still: Vec<f64> = c
            .timeline
            .range(start..start + DAY)
            .filter(|(m, x)| {
                x.gait == 0
                    && x.met.is_some_and(|v| v < 1.5)
                    && !asleep.iter().any(|(s, e)| (*s..*e).contains(m))
            })
            .filter_map(|(_, x)| x.hr)
            .collect();
        if still.len() >= MIN_RESTING_MINUTES {
            still.sort_by(f64::total_cmp);
            let v = still[still.len() / 10];
            items.push(item(format!("rhr.{day}"), "resting_heart_rate", start * 60, (start + DAY) * 60, round(v, 0), "estimated"));
        }
    }

    let mut block = from;
    while block + BLOCK <= last + 1 {
        let (mut active, mut steps, mut run, mut worn) = (0.0, 0.0, 0.0, 0);
        for (m, x) in c.timeline.range(block..block + BLOCK) {
            let Some(met) = x.met else { continue };
            worn += 1;
            if !settled.iter().any(|(s, e)| (*s..*e).contains(m)) {
                active += (met - 1.0).max(0.0) * c.weight_kg / 60.0;
            }
            let s = estimated_steps(x).unwrap_or(0.0);
            if met >= 7.0 {
                run += s;
            } else {
                steps += s;
            }
        }
        let (s, e) = (block * 60, (block + BLOCK) * 60);
        // Usual stride-to-height ratios for walking and running.
        let metres = (steps * 0.414 + run * 0.65) * c.height_m;
        for (kind, v, places) in [
            ("steps", steps + run, 0),
            ("distance", metres, 0),
            ("active_energy", active, 1),
            ("basal_energy", c.bmr_kcal_day * worn as f64 / DAY as f64, 1),
        ] {
            if round(v, places) > 0.0 {
                items.push(item(format!("{kind}.{block}"), kind, s, e, round(v, places), "estimated"));
            }
        }
        block += BLOCK;
    }
}

/// The ring's own overnight averages: heart rate and RMSSD, usually every five minutes.
fn overnight_averages(c: &Context, since: i64, items: &mut Vec<Value>) {
    let mut seen = std::collections::HashSet::new();
    for (ds, tag, body, captured) in c.events {
        if oura_protocol::events::event_name(*tag) != "hrv_event" || !c.clock.resolve(*ds, *captured).source.is_dated() {
            continue;
        }
        let Ok(v) = serde_json::from_str::<Value>(body) else { continue };
        let step = crate::hrv_step_ds(&v);
        for (field, id, kind, range) in [
            ("hr_bpm", "hr5", "heart_rate", 30.0..=240.0),
            ("rmssd_ms", "rmssd", "hrv_rmssd", 1.0..=300.0),
        ] {
            let Some(values) = v[field].as_array() else { continue };
            for (at, value) in crate::packed_series(*ds, values, step) {
                let end = c.clock.unix_s(at, *captured).round() as i64;
                let key = (id, end.div_euclid(60));
                if end >= since && range.contains(&value) && seen.insert(key) {
                    items.push(item(format!("{id}.{}", key.1), kind, end - step / 10, end, round(value, 0), "measured"));
                }
            }
        }
    }
}

/// Runs of equal stage. Unknown epochs are skipped, never written as awake or asleep.
fn sleep_segments(n: &Value, start: i64, end: i64, group: &str) -> Vec<Value> {
    let stages: Vec<i64> = n["stages_full"].as_array().into_iter().flatten().filter_map(Value::as_i64).collect();
    if stages.is_empty() {
        return Vec::new();
    }
    let source = if n["staging_source"] == "ring" { "measured" } else { "estimated" };
    let at = |i: usize| start + ((end - start) as f64 * i as f64 / stages.len() as f64).round() as i64;
    let mut out = Vec::new();
    let mut i = 0;
    while i < stages.len() {
        let mut j = i + 1;
        while j < stages.len() && stages[j] == stages[i] {
            j += 1;
        }
        let kind = match stages[i] {
            1 => "sleep_deep",
            2 => "sleep_core",
            3 => "sleep_rem",
            4 => "sleep_awake",
            _ => "",
        };
        if !kind.is_empty() {
            let mut s = item(format!("{group}.{}", at(i)), kind, at(i), at(j), 0.0, source);
            s["group"] = json!(group);
            out.push(s);
        }
        i = j;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::timeline::Minute;

    const T0: i64 = 1_790_035_200; // a UTC midnight

    fn run(t: &Timeline, events: &[(i64, u8, String, i64)], summary: &Value, since: i64) -> Value {
        build(
            &Context {
                events,
                clock: &RingClock::from_events(events),
                timeline: t,
                summary,
                weight_kg: 60.0,
                height_m: 1.7,
                bmr_kcal_day: 1440.0,
                tz: 0.0,
            },
            since,
        )
    }
    fn of<'a>(v: &'a Value, kind: &str) -> Vec<&'a Value> {
        v["items"].as_array().unwrap().iter().filter(|i| i["type"] == kind).collect()
    }

    #[test]
    fn activity_is_in_short_blocks_and_only_gait_makes_steps() {
        assert_eq!(T0 % 86_400, 0);
        let m0 = T0 / 60;
        let mut t = Timeline::new();
        for m in 0..30 {
            t.insert(m0 + m, Minute { met: Some(4.0), gait: 2 * (m < 15) as u8, ..Default::default() });
        }
        let v = run(&t, &[], &json!({}), T0);
        assert_eq!(of(&v, "steps").len(), 1);
        assert_eq!(of(&v, "steps")[0]["value"], 1650.0);
        let energy = of(&v, "active_energy");
        assert_eq!(energy.len(), 2);
        assert_eq!(energy[0]["value"], 45.0);
        assert_eq!(energy[0]["end"].as_i64().unwrap() - energy[0]["start"].as_i64().unwrap(), 900);
        assert_eq!(of(&v, "basal_energy")[0]["value"], 15.0);
        assert!(of(&v, "resting_heart_rate").is_empty());
    }

    #[test]
    fn sleep_is_a_complete_group_with_unknown_time_left_out() {
        let night = json!({
            "start_unix": T0, "end_unix": T0 + 300, "clock_source": "anchor", "staging_source": "ring",
            "stages_full": [4, 2, 2, 0, 0, 1, 1, 3, 3, 3], "breath_rate": 14.5, "spo2_mean": 97.0, "skin_temp": 34.9
        });
        let v = run(&Timeline::new(), &[], &json!({ "nights": [night.clone()] }), 0);
        let day = T0 / 86_400;
        assert_eq!(v["groups"], json!([format!("sleep.{day}.0"), format!("sleep.{day}")]), "and any old copy is cleared");
        assert_eq!(v["remove"], json!([format!("resp.{day}.0"), format!("spo2.{day}.0")]));
        assert_eq!(of(&v, "sleep_awake").len(), 1);
        assert_eq!(of(&v, "sleep_core")[0]["end"], T0 + 90);
        assert_eq!(of(&v, "sleep_deep")[0]["start"], T0 + 150);
        assert_eq!(of(&v, "oxygen_saturation")[0]["value"], 0.97);
        assert!(!v.to_string().contains("temp"), "skin temperature has no matching Health type");
        // download-time dating is not good enough for Health
        let mut loose = night;
        loose["clock_source"] = json!("download_time");
        assert!(run(&Timeline::new(), &[], &json!({ "nights": [loose] }), 0)["items"].as_array().unwrap().is_empty());
    }

    #[test]
    fn ids_do_not_depend_on_values_and_replays_do_not_repeat() {
        let ev = |ds: i64, v: Value| (ds, 0x5d, v.to_string(), T0 + 90_000);
        let mut events = vec![(0, 0x42, json!({ "unix_time": T0 }).to_string(), T0 + 90_000)];
        events.push(ev(6000, json!({ "interval_min": 5, "hr_bpm": [50, 52], "rmssd_ms": [40, 0] })));
        events.push(ev(6001, json!({ "interval_min": 5, "hr_bpm": [50, 52], "rmssd_ms": [40, 0] })));
        let v = run(&Timeline::new(), &events, &json!({}), 0);
        assert_eq!(of(&v, "heart_rate").len(), 2);
        let hrv = of(&v, "hrv_rmssd");
        assert_eq!(hrv.len(), 1, "a zero reading is missing data");
        assert_eq!((hrv[0]["start"].as_i64(), hrv[0]["end"].as_i64()), (Some(T0), Some(T0 + 300)));
    }

    #[test]
    fn only_settled_workouts_are_written_and_dismissed_ones_removed() {
        let w = |id: &str, status: &str| {
            json!({ "id": id, "status": status, "kind": "running", "start_unix": T0, "end_unix": T0 + 1800, "active_kcal": 200.0 })
        };
        let s = json!({ "workouts": [w("a", "saved"), w("b", "review"), w("c", "dismissed"), w("d", "confirmed")] });
        let v = run(&Timeline::new(), &[], &s, 0);
        let ids: Vec<&str> = of(&v, "workout").iter().map(|i| i["id"].as_str().unwrap()).collect();
        assert_eq!(ids, ["workout.a", "workout.d"]);
        assert_eq!(v["remove"], json!(["workout.c"]));
    }

    #[test]
    fn workout_energy_is_not_counted_twice() {
        let m0 = T0 / 60;
        let mut t = Timeline::new();
        for m in 0..30 {
            t.insert(m0 + m, Minute { met: Some(5.0), ..Default::default() });
        }
        let w = json!({ "id": "a", "status": "saved", "kind": "cycling", "start_unix": T0, "end_unix": T0 + 900, "active_kcal": 60.0 });
        let v = run(&t, &[], &json!({ "workouts": [w] }), T0);
        let blocks: f64 = of(&v, "active_energy").iter().map(|i| i["value"].as_f64().unwrap()).sum();
        assert_eq!(blocks + of(&v, "workout")[0]["value"].as_f64().unwrap(), 120.0);
    }

    #[test]
    fn resting_rate_uses_quiet_waking_minutes_of_a_finished_day() {
        let m0 = T0 / 60;
        let mut t = Timeline::new();
        for m in 0..DAY + 1 {
            let night = m < 420;
            let hr = if night { 45.0 } else if m < 600 { 62.0 } else { 80.0 };
            t.insert(m0 + m, Minute { met: Some(1.2), hr: Some(hr), ..Default::default() });
        }
        let s = json!({ "nights": [{ "start_unix": T0, "end_unix": T0 + 420 * 60 }] });
        let v = run(&t, &[], &s, T0);
        let r = of(&v, "resting_heart_rate");
        assert_eq!(r.len(), 1);
        assert_eq!(r[0]["value"], 62.0, "sleep must not set the waking resting rate");
    }
}
