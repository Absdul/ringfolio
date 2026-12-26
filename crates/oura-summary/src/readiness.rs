//! Readiness: how last night and recent load compare with the wearer's own normal.
//!
//! This is an independent score, not Oura's. The inputs are the usual recovery markers
//! (overnight HRV, resting heart rate, skin temperature, sleep and prior load); the
//! weights and curves are our own judgement and have not been validated against outcomes.
//! Each component is returned with its input so the number can be explained. Missing
//! inputs drop out, and without a personal HRV or heart-rate baseline there is no score.

use serde_json::{json, Value};

use crate::sleep_score::{causal_baseline, curve};

#[derive(Default, Clone, Debug)]
pub struct Input {
    pub hrv: Option<f64>,
    pub hrv_history: Vec<f64>,
    pub rhr: Option<f64>,
    pub rhr_history: Vec<f64>,
    pub skin_temp: Option<f64>,
    pub skin_temp_history: Vec<f64>,
    pub sleep_score: Option<f64>,
    pub sleep_debt_min: Option<f64>,
    /// Yesterday's active energy, and the days before it.
    pub active_kcal: Option<f64>,
    pub active_kcal_history: Vec<f64>,
}

pub fn score(i: &Input) -> Value {
    let z = |value: Option<f64>, history: &[f64], min_sd: f64| {
        let (mean, sd) = causal_baseline(history)?;
        Some((value?, mean, (value? - mean) / sd.max(min_sd)))
    };
    let mut parts: Vec<(&str, f64, f64, Value)> = Vec::new();
    let mut personal = false;
    // Floors on the spread keep a few identical nights from making 1 ms look dramatic.
    if let Some((v, base, z)) = z(i.hrv, &i.hrv_history, 5.0) {
        personal = true;
        let s = curve(z, &[(-2.5, 20.0), (-1.0, 65.0), (0.0, 88.0), (1.0, 100.0)]);
        parts.push(("hrv", s, 0.30, json!({ "value": v, "baseline": base })));
    }
    if let Some((v, base, z)) = z(i.rhr, &i.rhr_history, 2.0) {
        personal = true;
        let s = curve(z, &[(-1.0, 100.0), (0.0, 88.0), (1.0, 65.0), (2.5, 20.0)]);
        parts.push(("resting_hr", s, 0.25, json!({ "value": v, "baseline": base })));
    }
    if let Some(s) = i.sleep_score {
        parts.push(("sleep", s, 0.20, json!({ "value": s })));
    }
    if let Some(debt) = i.sleep_debt_min {
        let s = curve(debt, &[(0.0, 100.0), (120.0, 85.0), (300.0, 60.0), (600.0, 20.0)]);
        parts.push(("sleep_balance", s, 0.10, json!({ "value": debt })));
    }
    if let Some((v, base, z)) = z(i.skin_temp, &i.skin_temp_history, 0.2) {
        let s = curve(z.abs(), &[(0.5, 100.0), (1.5, 80.0), (3.0, 30.0)]);
        parts.push(("skin_temp", s, 0.10, json!({ "value": v, "baseline": base })));
    }
    if let Some((v, base, z)) = z(i.active_kcal, &i.active_kcal_history, 80.0) {
        let s = curve(z, &[(0.5, 100.0), (1.5, 75.0), (3.0, 45.0)]);
        parts.push(("yesterday_load", s, 0.05, json!({ "value": v, "baseline": base })));
    }
    let nights = i.hrv_history.len().max(i.rhr_history.len());
    if !personal {
        return json!({ "score": null, "status": "learning", "nights": nights,
                       "nights_needed": crate::sleep_score::MIN_BASELINE_NIGHTS, "source": "estimated" });
    }
    combine(parts, json!({ "nights": nights }))
}

/// Weighted mean over whatever components exist.
pub(crate) fn combine(parts: Vec<(&str, f64, f64, Value)>, extra: Value) -> Value {
    let weight: f64 = parts.iter().map(|p| p.2).sum();
    let total: f64 = parts.iter().map(|p| p.1 * p.2).sum();
    let mut out = extra;
    out["score"] = if weight > 0.0 { json!((total / weight).round()) } else { Value::Null };
    out["status"] = json!("ready");
    out["source"] = json!("estimated");
    out["components"] = Value::Array(
        parts
            .into_iter()
            .map(|(key, score, w, detail)| {
                json!({ "key": key, "score": score.round(), "weight": (w / weight * 100.0).round() / 100.0, "detail": detail })
            })
            .collect(),
    );
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn usual() -> Input {
        Input {
            hrv: Some(50.0),
            hrv_history: vec![48.0, 52.0, 50.0, 50.0],
            rhr: Some(52.0),
            rhr_history: vec![51.0, 53.0, 52.0],
            sleep_score: Some(85.0),
            ..Default::default()
        }
    }

    #[test]
    fn a_strained_night_scores_below_a_usual_one() {
        let normal = score(&usual())["score"].as_f64().unwrap();
        let strained = score(&Input { hrv: Some(35.0), rhr: Some(60.0), ..usual() })["score"].as_f64().unwrap();
        assert!((80.0..95.0).contains(&normal), "{normal}");
        assert!(strained < normal - 25.0, "{strained}");
    }

    #[test]
    fn no_score_without_a_personal_baseline() {
        let v = score(&Input { hrv_history: vec![50.0], rhr_history: vec![], ..usual() });
        assert_eq!(v["score"], Value::Null);
        assert_eq!(v["status"], "learning");
    }

    #[test]
    fn missing_inputs_drop_out_instead_of_counting_as_zero() {
        let v = score(&Input { sleep_score: None, rhr: None, ..usual() });
        assert_eq!(v["components"].as_array().unwrap().len(), 1);
        assert!(v["score"].as_f64().unwrap() > 80.0);
    }
}
