//! Activity for one day: energy against a goal, the week's moderate and vigorous minutes
//! against the WHO 2020 adult guideline (150–300 min moderate or 75–150 min vigorous),
//! and how many waking hours included movement. An independent score, not Oura's.

use serde_json::{json, Value};

use crate::readiness::combine;
use crate::sleep_score::curve;
use crate::timeline::Timeline;

const DAY: i64 = 1440;
pub const DEFAULT_GOAL_KCAL: f64 = 400.0;

/// `day_start` is the local midnight, in minutes since the epoch.
pub fn score(t: &Timeline, day_start: i64, weight_kg: f64, goal_kcal: f64) -> Value {
    let mets = |from: i64, to: i64| t.range(from..to).filter_map(|(m, x)| x.met.map(|v| (*m, v)));
    let measured = mets(day_start, day_start + DAY).count();
    if measured == 0 {
        return json!({ "score": null, "status": "no_data", "source": "estimated" });
    }
    let kcal: f64 = mets(day_start, day_start + DAY).map(|(_, v)| (v - 1.0).max(0.0) * weight_kg / 60.0).sum();
    // Vigorous minutes count double, as in the guideline.
    let week: f64 = mets(day_start - 6 * DAY, day_start + DAY)
        .map(|(_, v)| if v >= 6.0 { 2.0 } else if v >= 3.0 { 1.0 } else { 0.0 })
        .sum();
    let week_days = (0..7)
        .filter(|d| mets(day_start - d * DAY, day_start - d * DAY + DAY).next().is_some())
        .count();
    let hours: Vec<bool> = (0..24)
        .filter_map(|h| {
            let from = day_start + h * 60;
            let n = mets(from, from + 60).count();
            (n >= 30).then(|| mets(from, from + 60).filter(|(_, v)| *v >= 1.5).count() >= 3)
        })
        .collect();
    let moved = hours.iter().filter(|h| **h).count();

    let mut parts = vec![(
        "goal",
        curve(kcal / goal_kcal.max(1.0), &[(0.0, 0.0), (0.5, 55.0), (1.0, 100.0)]),
        0.5,
        json!({ "value": kcal.round(), "goal": goal_kcal }),
    )];
    // A part week would look like a lazy one, so wait for enough days and scale up.
    if week_days >= 4 {
        let scaled = week * 7.0 / week_days as f64;
        parts.push((
            "weekly_minutes",
            curve(scaled, &[(0.0, 10.0), (75.0, 60.0), (150.0, 95.0), (200.0, 100.0)]),
            0.35,
            json!({ "value": week, "days": week_days, "guideline": 150 }),
        ));
    }
    if hours.len() >= 8 {
        parts.push((
            "hourly_movement",
            curve(moved as f64 / hours.len() as f64, &[(0.1, 10.0), (0.4, 80.0), (0.55, 100.0)]),
            0.15,
            json!({ "value": moved, "hours": hours.len() }),
        ));
    }
    combine(parts, json!({ "active_kcal": kcal.round(), "goal_kcal": goal_kcal, "measured_min": measured }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::timeline::Minute;

    fn day(t: &mut Timeline, start: i64, active: i64) {
        for m in 0..DAY {
            let met = if (600..600 + active).contains(&m) { 5.0 } else { 1.2 };
            t.insert(start + m, Minute { met: Some(met), ..Default::default() });
        }
    }

    #[test]
    fn an_active_day_beats_an_idle_one() {
        let (mut idle, mut busy) = (Timeline::new(), Timeline::new());
        for d in 0..7 {
            day(&mut idle, d * DAY, 0);
            day(&mut busy, d * DAY, 60);
        }
        let s = |t: &Timeline| score(t, 6 * DAY, 75.0, 400.0)["score"].as_f64().unwrap();
        assert!(s(&busy) > 85.0 && s(&idle) < 60.0, "{} {}", s(&busy), s(&idle));
    }

    #[test]
    fn a_day_without_data_has_no_score_and_a_new_user_is_not_judged_on_a_week() {
        let mut t = Timeline::new();
        assert_eq!(score(&t, 0, 75.0, 400.0)["score"], Value::Null);
        day(&mut t, 0, 60);
        let v = score(&t, 0, 75.0, 400.0);
        assert!(v["components"].as_array().unwrap().iter().all(|c| c["key"] != "weekly_minutes"));
    }
}
