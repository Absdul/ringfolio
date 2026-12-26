//! Sleep stages for nights the ring did not stage itself, using open_oura's bundled
//! classifier. Its published agreement figure comes from one wearer, so results are
//! labelled `"bundled"` and shown as estimates.

use oura_analysis::ported::sleepstaging::{events as inputs, pipeline};
use serde_json::{json, Value};

use crate::ring_time::RingClock;
use crate::Demographics;

const EPOCH_MS: i64 = 30_000;

/// Hypnogram in the shape `build_summary` reads, or `None` when the night lacks the
/// heartbeat, motion or temperature data the classifier needs.
pub fn stage_night(
    events: &[(i64, u8, String, i64)],
    clock: &RingClock,
    [start_ds, end_ds, captured]: [i64; 3],
    demo: &Demographics,
) -> Option<Value> {
    // The adapter scans everything it is given; hand it one night plus the clock marks.
    let night: Vec<_> = events
        .iter()
        .filter(|(ds, tag, _, _)| {
            matches!(*tag, 0x42 | 0x76) || (start_ds - 600..=end_ds + 600).contains(ds)
        })
        .cloned()
        .collect();
    let scalars = inputs::profile_scalars(demo.age, demo.height_m, demo.weight_kg, demo.sex);
    let i = inputs::collect(&night, &|ds, cu| clock.unix_s(ds, cu), start_ds, end_ds, captured, scalars).ok()?;
    let out = pipeline::stage_night_default(
        &pipeline::Inputs {
            acm_values: &i.acm.iter().map(|x| x.1).collect::<Vec<_>>(),
            acm_timestamps: &i.acm.iter().map(|x| x.0).collect::<Vec<_>>(),
            ibi_values: &i.beats.iter().map(|b| [b.1, b.2, b.3]).collect::<Vec<_>>(),
            ibi_timestamps: &i.beats.iter().map(|b| b.0).collect::<Vec<_>>(),
            temp_values: &i.temp.iter().map(|x| x.1).collect::<Vec<_>>(),
            temp_timestamps: &i.temp.iter().map(|x| x.0).collect::<Vec<_>>(),
            scalars: i.scalars,
            bedtime: [i.start_ms, i.end_ms],
        },
        true,
        true,
    )
    .ok()?;
    let labels: Vec<(i64, i64)> = out
        .timestamps_ms
        .iter()
        .zip(out.stages.col(0))
        .map(|(ts, label)| (*ts, label as i64))
        .collect();
    hypnogram(&labels, i.start_ms, ((end_ds - start_ds) / 300).max(1) as usize, start_ds, captured)
}

/// Lay labels on the night's 30-second grid. Epochs without a label stay 0 (unknown).
fn hypnogram(labels: &[(i64, i64)], start_ms: i64, cells: usize, start_ds: i64, captured: i64) -> Option<Value> {
    let mut stages = vec![0i64; cells];
    for (ts, label) in labels {
        let cell = (ts - start_ms).div_euclid(EPOCH_MS);
        if (0..cells as i64).contains(&cell) && (1..=4).contains(label) {
            stages[cell as usize] = *label;
        }
    }
    let known = stages.iter().filter(|c| **c != 0).count();
    if known == 0 {
        return None;
    }
    // Midpoint alignment can leave one unlabelled cell at either edge; the neighbour's
    // label is the honest reading of half an epoch. Longer gaps stay unknown.
    if cells > 2 {
        if stages[0] == 0 {
            stages[0] = stages[1];
        }
        if stages[cells - 1] == 0 {
            stages[cells - 1] = stages[cells - 2];
        }
    }
    let pct = |code: i64| {
        let n = stages.iter().filter(|c| **c == code).count();
        (n as f64 / cells as f64 * 1000.0).round() / 10.0
    };
    let complete = stages.iter().all(|c| *c != 0);
    Some(json!({
        "start_ds": start_ds, "captured_unix": captured, "stages": stages, "source": "bundled",
        "deep_pct": pct(1), "light_pct": pct(2), "rem_pct": pct(3), "wake_pct": pct(4),
        "efficiency_pct": complete.then(|| ((pct(1) + pct(2) + pct(3)) * 10.0).round() / 10.0),
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn labels_land_on_the_grid_and_gaps_stay_unknown() {
        let labels: Vec<(i64, i64)> =
            [(1, 4), (2, 2), (3, 1), (6, 3), (7, 2)].map(|(i, l)| (i * EPOCH_MS + 5, l)).to_vec();
        let h = hypnogram(&labels, 0, 9, 0, 0).unwrap();
        assert_eq!(h["stages"], json!([4, 4, 2, 1, 0, 0, 3, 2, 2]));
        assert_eq!(h["efficiency_pct"], Value::Null, "an incomplete night has no efficiency");
        assert!(hypnogram(&[], 0, 9, 0, 0).is_none());
    }

    #[test]
    fn a_night_without_heartbeats_is_not_staged() {
        let events = vec![(0, 0x42, json!({ "unix_time": 1_790_000_000 }).to_string(), 1_790_050_000)];
        let clock = RingClock::from_events(&events);
        assert!(stage_night(&events, &clock, [600, 288_600, 1_790_050_000], &Demographics::default()).is_none());
    }
}
