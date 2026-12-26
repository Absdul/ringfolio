//! Finds workouts in the per-minute [`Timeline`] and keeps their identity stable.
//!
//! Two questions are kept apart on purpose. *When* did a workout happen is answered from
//! sustained effort and is fairly reliable. *What* was it is answered by rules that only
//! commit where the ring has direct evidence; everything else stays "Workout" with a
//! suggestion, and waits for the wearer.
//!
//! Only walks and runs with clear gait evidence save themselves. Thresholds are starting
//! points from general MET bands, not fitted to ring data; they are to be tuned against
//! recorded sessions.
//!
//! Re-running detection after a late sync can move a workout's edges, so identity lives in
//! a [`Registry`]: a detection that mostly overlaps a known workout *is* that workout.

use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde_json::{json, Value};

use crate::timeline::{estimated_steps, Minute, Timeline};

const ENTER_MET: f64 = 3.0;
const STAY_MET: f64 = 2.0;
/// Rest between sets, traffic lights, a drink: still the same session.
const MAX_REST_MIN: i64 = 5;
const MIN_WORKOUT_MIN: i64 = 10;
/// Share of the session that must be real effort once rests are bridged.
const MIN_ACTIVE_SHARE: f64 = 0.5;
const SAME_WORKOUT_OVERLAP: f64 = 0.5;
pub const AUTO_SAVE_CONFIDENCE: f64 = 0.8;

#[derive(Clone, Debug, PartialEq)]
pub struct Detected {
    /// Minutes since the epoch; `end` is exclusive.
    pub start: i64,
    pub end: i64,
    pub kind: &'static str,
    /// Best guess when `kind` is the generic "workout".
    pub suggestion: Option<&'static str>,
    pub confidence: f64,
    pub mean_met: f64,
    pub peak_met: f64,
    pub hr_mean: Option<f64>,
    pub hr_max: Option<f64>,
    pub steps: Option<f64>,
}

impl Detected {
    pub fn intensity(&self) -> &'static str {
        match self.mean_met {
            m if m >= 6.0 => "vigorous",
            m if m >= 3.0 => "moderate",
            _ => "light",
        }
    }
}

/// `asleep` holds `[start, end)` minute ranges in which nothing can be a workout.
pub fn detect(t: &Timeline, asleep: &[(i64, i64)]) -> Vec<Detected> {
    let met = |m: i64| {
        t.get(&m)
            .and_then(|x| x.met)
            .filter(|_| !asleep.iter().any(|(s, e)| (*s..*e).contains(&m)))
    };
    let mut spans: Vec<(i64, i64)> = Vec::new();
    for (&m, _) in t.iter() {
        if !met(m).is_some_and(|v| v >= ENTER_MET) {
            continue;
        }
        match spans.last_mut() {
            Some((_, end)) if m < *end => {}
            // Bridge a rest only when the ring was there to see it; missing data is a gap.
            Some((_, end)) if m - *end <= MAX_REST_MIN && (*end..m).all(|g| met(g).is_some()) => {
                *end = m + 1
            }
            _ => spans.push((m, m + 1)),
        }
    }
    spans
        .into_iter()
        .filter_map(|(mut start, mut end)| {
            // Warm-up and cool-down sit just under the entry level.
            while met(start - 1).is_some_and(|v| v >= STAY_MET) {
                start -= 1;
            }
            while met(end).is_some_and(|v| v >= STAY_MET) {
                end += 1;
            }
            describe(t, start, end)
        })
        .fold(Vec::new(), |mut out: Vec<Detected>, d| {
            // Extending two neighbours into the same lull can make them touch.
            match out.last() {
                Some(prev) if d.start < prev.end => {
                    let start = prev.start;
                    out.pop();
                    out.extend(describe(t, start, d.end));
                }
                _ => out.push(d),
            }
            out
        })
}

fn describe(t: &Timeline, start: i64, end: i64) -> Option<Detected> {
    let minutes: Vec<&Minute> = t.range(start..end).map(|(_, m)| m).collect();
    let mets: Vec<f64> = minutes.iter().filter_map(|m| m.met).collect();
    let n = mets.len() as f64;
    let active = mets.iter().filter(|m| **m >= ENTER_MET).count() as f64 / n.max(1.0);
    if end - start < MIN_WORKOUT_MIN || mets.is_empty() || active < MIN_ACTIVE_SHARE {
        return None;
    }
    let mean = mets.iter().sum::<f64>() / n;
    let sd = (mets.iter().map(|m| (m - mean).powi(2)).sum::<f64>() / n).sqrt();
    let gait = minutes.iter().filter(|m| m.gait > 0).count() as f64 / minutes.len() as f64;
    // Without any gait record the sensor may simply be off, which is not evidence
    // of a sport that has no steps.
    let gait_known = t
        .range(start - 1440..end + 1440)
        .any(|(_, m)| m.gait > 0);

    let (kind, suggestion, confidence) = if gait >= 0.6 && mean >= 7.0 {
        ("running", None, 0.6 + 0.4 * gait.min(active))
    } else if gait >= 0.6 && mean < 5.5 {
        ("walking", None, 0.6 + 0.4 * gait.min(active))
    } else if gait >= 0.6 {
        // A brisk uphill walk and a slow jog overlap here.
        ("workout", Some("running"), 0.6)
    } else if gait_known && gait <= 0.2 && mean >= 4.0 && sd / mean <= 0.25 {
        ("workout", Some("cycling"), 0.5)
    } else if gait_known && gait <= 0.3 && sd / mean > 0.3 {
        ("workout", Some("strength"), 0.4)
    } else {
        ("workout", None, 0.4)
    };
    let hrs: Vec<f64> = minutes.iter().filter_map(|m| m.hr).collect();
    let steps: Vec<f64> = minutes.iter().filter_map(|m| estimated_steps(m)).collect();
    Some(Detected {
        start,
        end,
        kind,
        suggestion,
        confidence,
        mean_met: mean,
        peak_met: mets.iter().cloned().fold(0.0, f64::max),
        hr_mean: (!hrs.is_empty()).then(|| hrs.iter().sum::<f64>() / hrs.len() as f64),
        hr_max: hrs.iter().cloned().reduce(f64::max),
        steps: (!steps.is_empty()).then(|| steps.iter().sum()),
    })
}

// ── identity and the wearer's corrections ────────────────────────────────────

/// Workouts already known, stored as `workouts.json` beside the database. It holds the
/// wearer's decisions, which cannot be recomputed, so backups must include it.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct Registry(Vec<Entry>);

#[derive(Debug, Clone, PartialEq)]
struct Entry {
    id: String,
    start: i64,
    end: i64,
    /// "confirmed", "dismissed", or empty while undecided.
    decision: String,
    kind: Option<String>,
    edited: Option<(i64, i64)>,
}

pub fn registry_path(db: &Path) -> PathBuf {
    db.parent().unwrap_or(Path::new(".")).join("workouts.json")
}

impl Registry {
    pub fn load(db: &Path) -> Result<Self> {
        let path = registry_path(db);
        match std::fs::read(&path) {
            Ok(bytes) => {
                let v: Value = serde_json::from_slice(&bytes).context("workouts.json is damaged")?;
                Ok(Registry(
                    v["workouts"].as_array().into_iter().flatten().filter_map(Entry::from_json).collect(),
                ))
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self::default()),
            Err(e) => Err(e).context("reading workouts.json"),
        }
    }

    pub fn save(&self, db: &Path) -> Result<()> {
        let path = registry_path(db);
        let v = json!({ "version": 1, "workouts": self.0.iter().map(Entry::to_json).collect::<Vec<_>>() });
        // Replace in one step: a crash mid-write must not lose the wearer's corrections.
        let tmp = path.with_extension("json.tmp");
        std::fs::write(&tmp, serde_json::to_vec_pretty(&v)?).context("writing workouts.json")?;
        std::fs::rename(&tmp, &path).context("replacing workouts.json")
    }

    /// Give every detection its lasting id, adding entries for new ones.
    pub fn reconcile<'a>(&mut self, found: &'a [Detected]) -> Vec<(String, &'a Detected)> {
        let mut taken = std::collections::HashSet::new();
        found
            .iter()
            .map(|d| {
                let best = self
                    .0
                    .iter()
                    .enumerate()
                    .filter(|(i, _)| !taken.contains(i))
                    .map(|(i, e)| {
                        let e_span = e.edited.unwrap_or((e.start, e.end));
                        let o = overlap((d.start, d.end), (e.start, e.end))
                            .max(overlap((d.start, d.end), e_span));
                        (i, o)
                    })
                    .filter(|(_, o)| *o >= SAME_WORKOUT_OVERLAP)
                    .max_by(|a, b| a.1.total_cmp(&b.1))
                    .map(|(i, _)| i);
                let i = best.unwrap_or_else(|| {
                    let mut id = format!("w{}", d.start);
                    while self.0.iter().any(|e| e.id == id) {
                        id.push('b');
                    }
                    self.0.push(Entry {
                        id,
                        start: d.start,
                        end: d.end,
                        decision: String::new(),
                        kind: None,
                        edited: None,
                    });
                    self.0.len() - 1
                });
                taken.insert(i);
                self.0[i].start = d.start;
                self.0[i].end = d.end;
                (self.0[i].id.clone(), d)
            })
            .collect()
    }

    /// Record the wearer's decision. `minutes` replaces the detected start and end.
    pub fn decide(
        &mut self,
        id: &str,
        decision: &str,
        kind: Option<&str>,
        minutes: Option<(i64, i64)>,
    ) -> Result<()> {
        anyhow::ensure!(matches!(decision, "confirmed" | "dismissed"), "unknown decision {decision}");
        anyhow::ensure!(minutes.map_or(true, |(s, e)| s < e), "a workout must end after it starts");
        let e = self
            .0
            .iter_mut()
            .find(|e| e.id == id)
            .with_context(|| format!("no workout {id}"))?;
        e.decision = decision.into();
        if let Some(k) = kind {
            e.kind = Some(k.into());
        }
        if minutes.is_some() {
            e.edited = minutes;
        }
        Ok(())
    }

    fn get(&self, id: &str) -> Option<&Entry> {
        self.0.iter().find(|e| e.id == id)
    }
}

impl Entry {
    fn from_json(v: &Value) -> Option<Self> {
        Some(Entry {
            id: v["id"].as_str()?.into(),
            start: v["start"].as_i64()?,
            end: v["end"].as_i64()?,
            decision: v["decision"].as_str().unwrap_or_default().into(),
            kind: v["kind"].as_str().map(Into::into),
            edited: v["edited_start"].as_i64().zip(v["edited_end"].as_i64()),
        })
    }
    fn to_json(&self) -> Value {
        json!({ "id": self.id, "start": self.start, "end": self.end, "decision": self.decision,
                "kind": self.kind, "edited_start": self.edited.map(|e| e.0), "edited_end": self.edited.map(|e| e.1) })
    }
}

/// Shared time as a fraction of the shorter span, so a trimmed edge still matches.
fn overlap(a: (i64, i64), b: (i64, i64)) -> f64 {
    let shared = (a.1.min(b.1) - a.0.max(b.0)).max(0) as f64;
    shared / (a.1 - a.0).min(b.1 - b.0).max(1) as f64
}

/// What clients render. A confirmed workout stays listed even if a later pass no longer
/// detects it: the wearer said it happened.
pub fn to_json(t: &Timeline, found: &[Detected], reg: &mut Registry, weight_kg: f64) -> Value {
    let named = reg.reconcile(found);
    let mut rows: Vec<(i64, Value)> = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for (id, d) in &named {
        seen.insert(id.clone());
        let e = reg.get(id).expect("just reconciled");
        // An edited span needs its own totals.
        let shown = e
            .edited
            .and_then(|(s, end)| describe_edited(t, s, end, d))
            .unwrap_or_else(|| (*d).clone());
        rows.push((shown.start, row(id, &shown, e, t, weight_kg)));
    }
    for e in reg.0.iter().filter(|e| e.decision == "confirmed" && !seen.contains(&e.id)) {
        let (start, end) = e.edited.unwrap_or((e.start, e.end));
        let blank = Detected {
            start,
            end,
            kind: "workout",
            suggestion: None,
            confidence: 1.0,
            mean_met: 0.0,
            peak_met: 0.0,
            hr_mean: None,
            hr_max: None,
            steps: None,
        };
        let shown = describe_edited(t, start, end, &blank).unwrap_or(blank);
        rows.push((start, row(&e.id, &shown, e, t, weight_kg)));
    }
    rows.sort_by_key(|(start, _)| -*start);
    Value::Array(rows.into_iter().map(|(_, r)| r).collect())
}

fn describe_edited(t: &Timeline, start: i64, end: i64, base: &Detected) -> Option<Detected> {
    let minutes: Vec<&Minute> = t.range(start..end).map(|(_, m)| m).collect();
    let mets: Vec<f64> = minutes.iter().filter_map(|m| m.met).collect();
    if mets.is_empty() {
        return Some(Detected { start, end, ..base.clone() });
    }
    let hrs: Vec<f64> = minutes.iter().filter_map(|m| m.hr).collect();
    let steps: Vec<f64> = minutes.iter().filter_map(|m| estimated_steps(m)).collect();
    Some(Detected {
        start,
        end,
        mean_met: mets.iter().sum::<f64>() / mets.len() as f64,
        peak_met: mets.iter().cloned().fold(0.0, f64::max),
        hr_mean: (!hrs.is_empty()).then(|| hrs.iter().sum::<f64>() / hrs.len() as f64),
        hr_max: hrs.iter().cloned().reduce(f64::max),
        steps: (!steps.is_empty()).then(|| steps.iter().sum()),
        ..base.clone()
    })
}

fn row(id: &str, d: &Detected, e: &Entry, t: &Timeline, weight_kg: f64) -> Value {
    let status = match e.decision.as_str() {
        "" if d.confidence >= AUTO_SAVE_CONFIDENCE => "saved",
        "" => "review",
        other => other,
    };
    let mets: Vec<f64> = t.range(d.start..d.end).filter_map(|(_, m)| m.met).collect();
    let kcal = (!mets.is_empty())
        .then(|| mets.iter().map(|m| (m - 1.0).max(0.0) * weight_kg / 60.0).sum::<f64>().round());
    json!({
        "id": id,
        "status": status,
        "kind": e.kind.as_deref().unwrap_or(d.kind),
        "suggestion": d.suggestion,
        "confidence": (d.confidence * 100.0).round() / 100.0,
        "start_unix": d.start * 60,
        "end_unix": d.end * 60,
        "duration_min": d.end - d.start,
        "intensity": (!mets.is_empty()).then(|| d.intensity()),
        "mean_met": (d.mean_met * 10.0).round() / 10.0,
        "active_kcal": kcal,
        "hr_mean": d.hr_mean.map(f64::round),
        "hr_max": d.hr_max.map(f64::round),
        "steps": d.steps.map(f64::round),
        "source": "estimated",
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const D: i64 = 29_833_000;

    /// Builds minutes from `(count, met, gait)` runs. A negative MET leaves a gap.
    fn day(runs: &[(i64, f64, u8)]) -> Timeline {
        let mut t = Timeline::new();
        let mut m = D;
        for &(n, met, gait) in runs {
            for _ in 0..n {
                if met >= 0.0 {
                    t.insert(m, Minute { met: Some(met), gait, ..Default::default() });
                }
                m += 1;
            }
        }
        t
    }

    #[test]
    fn finds_a_run_with_its_edges_and_saves_it() {
        let t = day(&[(60, 1.2, 0), (3, 2.5, 2), (30, 9.0, 2), (4, 2.2, 2), (60, 1.2, 0)]);
        let w = detect(&t, &[]);
        assert_eq!(w.len(), 1);
        assert_eq!((w[0].start - D, w[0].end - D), (60, 97));
        assert_eq!(w[0].kind, "running");
        assert!(w[0].confidence >= AUTO_SAVE_CONFIDENCE);
        assert_eq!(w[0].intensity(), "vigorous");
    }

    #[test]
    fn rests_between_sets_do_not_split_a_session() {
        let mut runs = vec![(30, 1.2, 1)];
        for _ in 0..8 {
            runs.extend([(4, 5.0, 0), (3, 1.4, 0)]);
        }
        runs.push((60, 1.2, 1));
        let w = detect(&day(&runs), &[]);
        assert_eq!(w.len(), 1);
        assert_eq!((w[0].kind, w[0].suggestion), ("workout", Some("strength")));
        assert!(w[0].confidence < AUTO_SAVE_CONFIDENCE, "a guess must wait for the wearer");
    }

    #[test]
    fn steady_effort_without_gait_is_never_called_a_walk() {
        let w = detect(&day(&[(30, 1.5, 1), (45, 6.5, 0), (30, 1.2, 1)]), &[]);
        assert_eq!((w[0].kind, w[0].suggestion), ("workout", Some("cycling")));
        assert_eq!(w[0].steps, None);
        // with the gait sensor off there is no evidence either way
        let w = detect(&day(&[(30, 1.5, 0), (45, 6.5, 0), (30, 1.2, 0)]), &[]);
        assert_eq!(w[0].suggestion, None);
    }

    #[test]
    fn ignores_short_bursts_chores_and_sleep() {
        assert!(detect(&day(&[(30, 1.2, 0), (6, 6.0, 2), (30, 1.2, 0)]), &[]).is_empty());
        let mut chores = Vec::new();
        for _ in 0..10 {
            chores.extend([(1, 3.2, 1), (4, 1.6, 0)]);
        }
        assert!(detect(&day(&chores), &[]).is_empty());
        let t = day(&[(40, 5.0, 2)]);
        assert!(detect(&t, &[(D, D + 40)]).is_empty());
    }

    #[test]
    fn missing_data_is_not_bridged() {
        let w = detect(&day(&[(20, 4.0, 2), (4, -1.0, 0), (20, 4.0, 2)]), &[]);
        assert_eq!(w.len(), 2);
    }

    #[test]
    fn identity_and_corrections_survive_moved_edges() {
        let mut reg = Registry::default();
        let first = detect(&day(&[(20, 6.0, 2), (30, 1.2, 0)]), &[]);
        let id = reg.reconcile(&first)[0].0.clone();
        reg.decide(&id, "confirmed", Some("hiking"), None).unwrap();
        // a later sync brings the rest of the workout
        let t = day(&[(35, 6.0, 2), (30, 1.2, 0)]);
        let rows = to_json(&t, &detect(&t, &[]), &mut reg, 70.0);
        assert_eq!(rows.as_array().unwrap().len(), 1);
        assert_eq!(rows[0]["id"], id);
        assert_eq!(rows[0]["duration_min"], 35);
        assert_eq!(rows[0]["kind"], "hiking");
        assert_eq!(rows[0]["status"], "confirmed");
    }

    #[test]
    fn confirmed_workouts_remain_and_dismissed_ones_stay_dismissed() {
        let t = day(&[(20, 4.0, 2), (60, 1.2, 0), (20, 6.0, 2)]);
        let found = detect(&t, &[]);
        let mut reg = Registry::default();
        let ids: Vec<String> = reg.reconcile(&found).into_iter().map(|x| x.0).collect();
        reg.decide(&ids[0], "confirmed", None, Some((D + 2, D + 18))).unwrap();
        reg.decide(&ids[1], "dismissed", None, None).unwrap();
        let rows = to_json(&t, &found, &mut reg, 70.0);
        assert_eq!(rows[0]["status"], "dismissed");
        assert_eq!(rows[1]["duration_min"], 16);
        let rows = to_json(&Timeline::new(), &[], &mut reg, 70.0);
        assert_eq!(rows.as_array().unwrap().len(), 1);
        assert_eq!(rows[0]["active_kcal"], Value::Null, "no data means no invented energy");
        assert!(reg.decide("nope", "confirmed", None, None).is_err());
    }

    #[test]
    fn registry_round_trips_and_refuses_a_damaged_file() {
        let dir = std::env::temp_dir().join(format!("ringfolio-reg-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("oura.db");
        let mut reg = Registry::default();
        let found = detect(&day(&[(20, 4.0, 2)]), &[]);
        let id = reg.reconcile(&found)[0].0.clone();
        reg.decide(&id, "confirmed", Some("walking"), Some((D, D + 15))).unwrap();
        reg.save(&db).unwrap();
        assert_eq!(Registry::load(&db).unwrap(), reg);
        // treating damage as "empty" would overwrite the corrections on the next save
        std::fs::write(registry_path(&db), b"{").unwrap();
        assert!(Registry::load(&db).is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
