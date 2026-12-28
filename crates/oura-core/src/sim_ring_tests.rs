//! A pretend ring that speaks enough of the protocol to run the real sync code, and
//! misbehaves the way real links do. All data here is made up.

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak};

use super::*;

const KEY: &str = "0123456789abcdef0123456789abcdef";
const PER_BATCH: usize = 20;

/// `(tag, ring deciseconds, body)`
type Event = (u8, u32, Vec<u8>);

#[derive(Default)]
struct SimRing {
    events: Mutex<Vec<Event>>,
    session: OnceLock<Weak<RingSession>>,
    /// Drop the link partway through this batch (1 = first), once.
    drop_in_batch: AtomicUsize,
    batches: AtomicUsize,
    /// Answer an empty range with the last few events again, as some firmware does.
    replays_tail: AtomicBool,
    requests: Mutex<Vec<Vec<u8>>>,
    /// `None` accepts any key. Otherwise the key this ring holds, or none after a reset.
    lock: Mutex<Option<Option<[u8; 16]>>>,
    /// Install the key, then drop the link before answering.
    loses_key_reply: AtomicBool,
    /// Modes of the optional sensors this ring has; one it refuses to switch.
    sensors: Mutex<std::collections::BTreeMap<u8, u8>>,
    refuses: Mutex<Option<u8>>,
    signed_in: AtomicBool,
    /// Beat intervals to stream once live heart rate is subscribed to.
    pulse: Vec<u16>,
}

struct Link(Arc<SimRing>);

impl BleWriter for Link {
    fn write(&self, request: Vec<u8>) {
        self.0.requests.lock().unwrap().push(request.clone());
        let Some(session) = self.0.session.get().and_then(Weak::upgrade) else { return };
        for frame in self.0.reply(&request, &session) {
            session.push_frame(frame);
        }
    }
}

fn packet(tag: u8, payload: &[u8]) -> Vec<u8> {
    let mut p = vec![tag, payload.len() as u8];
    p.extend_from_slice(payload);
    p
}

impl SimRing {
    fn reply(&self, r: &[u8], session: &RingSession) -> Vec<Vec<u8>> {
        let lock = *self.lock.lock().unwrap();
        match r {
            [0x24, 16, key @ ..] if lock == Some(None) => {
                *self.lock.lock().unwrap() = Some(Some(key.try_into().unwrap()));
                if self.loses_key_reply.swap(false, Ordering::SeqCst) {
                    session.cancel("ring disconnected".into());
                    return vec![];
                }
                vec![packet(0x25, &[0])]
            }
            [0x24, ..] if lock.is_some() => vec![packet(0x25, &[1])],
            [0x2f, _, 0x2d, proof @ ..] if lock.is_some() => {
                let verdict = match lock.unwrap() {
                    None => 2,
                    Some(k) if oura_protocol::auth::encrypt_nonce(&k, &[7; 15])[..] == *proof => 0,
                    Some(_) => 1,
                };
                self.signed_in.store(verdict == 0, Ordering::SeqCst);
                vec![packet(0x2f, &[0x2e, verdict])]
            }
            // What the real Ring 5 does: a second sign-in on one link is never answered.
            [0x2f, _, 0x2b, ..] if self.signed_in.load(Ordering::SeqCst) => {
                session.cancel("ring disconnected".into());
                vec![]
            }
            [0x2f, _, 0x2b, ..] => vec![packet(0x2f, &[&[0x2c][..], &[7; 15]].concat())],
            [0x2f, _, 0x2d, ..] => {
                self.signed_in.store(true, Ordering::SeqCst);
                vec![packet(0x2f, &[0x2e, 0])]
            }
            [0x2f, _, 0x41, ..] => vec![packet(0x2f, &[0x00, 0x41])], // use the plain fetch
            [0x2f, _, 0x20, id] => match self.sensors.lock().unwrap().get(id) {
                Some(mode) => vec![packet(0x2f, &[0x21, *id, *mode, 0, 0, 0])],
                None => vec![],
            },
            [0x2f, _, 0x26, 2, 2] => {
                let beat = |ms: &u16| packet(0x2f, &[0x28, 2, 0, 0, 0, 0, *ms as u8, (*ms >> 8) as u8 | 0x10, 0, 0]);
                std::iter::once(packet(0x2f, &[0x27, 2, 0])).chain(self.pulse.iter().map(beat)).collect()
            }
            [0x2f, _, 0x22, id, mode] => {
                let refused = *self.refuses.lock().unwrap() == Some(*id);
                if !refused {
                    self.sensors.lock().unwrap().insert(*id, *mode);
                }
                vec![packet(0x2f, &[0x23, *id, refused as u8])]
            }
            [0x0c, ..] => vec![packet(0x0d, &[81, 0, 0])],
            [0x2f, _, sub, ..] => vec![packet(0x2f, &[sub + 1, 0, 0])],
            [0x18, 0x03, 0x08, ..] => vec![packet(0x19, b"\0SIM0001")],
            [0x18, 0x03, 0x18, ..] => vec![packet(0x19, b"\0BLB_03")],
            [0x10, _, a, b, c, d, ..] => self.batch(u32::from_le_bytes([*a, *b, *c, *d]), session),
            [tag, ..] => vec![packet(tag + 1, &[0, 0, 0])],
            [] => vec![],
        }
    }

    fn batch(&self, from: u32, session: &RingSession) -> Vec<Vec<u8>> {
        let n = self.batches.fetch_add(1, Ordering::SeqCst) + 1;
        let events = self.events.lock().unwrap();
        let mut pending: Vec<&Event> = events.iter().filter(|e| e.1 >= from).collect();
        pending.sort_by_key(|e| e.1);
        let left = pending.len().saturating_sub(PER_BATCH);
        pending.truncate(PER_BATCH);
        if pending.is_empty() && self.replays_tail.load(Ordering::SeqCst) {
            pending = events.iter().rev().take(3).collect();
        }
        let mut frames: Vec<Vec<u8>> = pending
            .iter()
            .map(|(tag, ds, body)| packet(*tag, &[&ds.to_le_bytes()[..], body].concat()))
            .collect();
        if self.drop_in_batch.compare_exchange(n, 0, Ordering::SeqCst, Ordering::SeqCst).is_ok() {
            frames.truncate(frames.len() / 2);
            for f in frames {
                session.push_frame(f);
            }
            session.cancel("ring disconnected".into()); // what the app does on link loss
            return vec![];
        }
        let mut end = vec![frames.len() as u8, 0];
        end.extend_from_slice(&(left as u32 * 20).to_le_bytes());
        frames.push(packet(0x11, &end));
        frames
    }
}

struct Quiet;
impl SyncProgressListener for Quiet {
    fn on_progress(&self, _: String, _: u64, _: u32) {}
}

struct Rig {
    ring: Arc<SimRing>,
    dir: std::path::PathBuf,
}

impl Rig {
    fn new(name: &str, events: Vec<Event>) -> Self {
        let dir = std::env::temp_dir().join(format!("ringfolio-sim-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Rig { ring: Arc::new(SimRing { events: Mutex::new(events), ..Default::default() }), dir }
    }
    fn db(&self) -> String {
        self.dir.join("oura.db").to_string_lossy().into()
    }
    /// One connection: a new session over the same ring and database.
    async fn sync(&mut self) -> Result<SyncReport, SyncError> {
        let old = &self.ring;
        let ring = Arc::new(SimRing {
            events: Mutex::new(old.events.lock().unwrap().clone()),
            drop_in_batch: AtomicUsize::new(old.drop_in_batch.swap(0, Ordering::SeqCst)),
            replays_tail: AtomicBool::new(old.replays_tail.load(Ordering::SeqCst)),
            ..Default::default()
        });
        let session = RingSession::new(Box::new(Link(ring.clone())));
        let _ = ring.session.set(Arc::downgrade(&session));
        self.ring = ring;
        session.sync(self.db(), KEY.into(), None, Box::new(Quiet)).await
    }
    /// Ring events stored, without the phone's own clock marks.
    fn stored(&self) -> Vec<(u32, u8)> {
        let conn = rusqlite::Connection::open(self.db()).unwrap();
        let mut q = conn.prepare("SELECT ring_timestamp, tag FROM events ORDER BY id").unwrap();
        let rows = q.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
        rows.map(|r| r.unwrap()).collect()
    }
}

impl Drop for Rig {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn motion(from: u32, n: u32) -> Vec<Event> {
    (0..n).map(|i| (0x47, from + i * 300, vec![(i % 32) as u8, 1, 2, 3])).collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn a_dropped_link_resumes_without_loss_or_repeats() {
    let mut rig = Rig::new("drop", motion(1000, 95));
    rig.ring.drop_in_batch.store(3, Ordering::SeqCst);
    let cut = rig.sync().await;
    assert!(matches!(cut, Err(SyncError::Interrupted { .. })), "{:?}", cut.err());
    assert_eq!(rig.stored().len(), 2 * PER_BATCH, "only whole batches are kept");
    assert!(rig.sync().await.is_ok());
    let expected: Vec<(u32, u8)> = motion(1000, 95).iter().map(|e| (e.1, e.0)).collect();
    assert_eq!(rig.stored(), expected);
}

#[tokio::test(flavor = "multi_thread")]
async fn repeated_data_and_repeated_syncs_store_nothing_twice() {
    let mut rig = Rig::new("repeat", motion(1000, 30));
    rig.ring.replays_tail.store(true, Ordering::SeqCst);
    assert_eq!(rig.sync().await.unwrap().inserted, 30);
    assert_eq!(rig.sync().await.unwrap().inserted, 0);
    rig.ring.events.lock().unwrap().extend(motion(100_000, 5));
    assert_eq!(rig.sync().await.unwrap().inserted, 5);
    assert_eq!(rig.stored().len(), 35);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_restarted_ring_clock_loses_nothing() {
    let mut rig = Rig::new("reboot", motion(500_000, 10));
    rig.sync().await.unwrap();
    // The ring restarted: its counter begins again below the saved position.
    *rig.ring.events.lock().unwrap() = motion(50, 12);
    rig.sync().await.unwrap();
    assert_eq!(rig.stored().len(), 22);
}

#[tokio::test(flavor = "multi_thread")]
async fn syncing_never_sends_a_reset_or_replaces_the_key() {
    let mut rig = Rig::new("safe", motion(1000, 5));
    rig.sync().await.unwrap();
    let sent = rig.ring.requests.lock().unwrap().clone();
    assert!(!sent.is_empty());
    let new_key = oura_link_set_key_tag();
    assert!(sent.iter().all(|r| r[0] != 0x1a && r[0] != new_key), "{sent:02x?}");
}

fn oura_link_set_key_tag() -> u8 {
    oura_protocol::protocol::req_set_auth_key(&[0; 16])[0]
}

#[tokio::test(flavor = "multi_thread")]
async fn a_backup_restores_every_record_and_position() {
    let mut rig = Rig::new("backup", motion(1000, 25));
    rig.sync().await.unwrap();
    let copy = rig.dir.join("copy.db");
    backup_database(rig.db(), copy.to_string_lossy().into()).unwrap();
    let before = rig.stored();
    for ext in ["", "-wal", "-shm"] {
        let _ = std::fs::remove_file(format!("{}{ext}", rig.db()));
    }
    std::fs::rename(&copy, rig.db()).unwrap();
    assert_eq!(rig.stored(), before);
    assert_eq!(rig.sync().await.unwrap().inserted, 0, "the restored copy knows where it stopped");
}

// ── pairing ──

/// One connection to a ring that checks keys.
fn connect(ring: &Arc<SimRing>) -> (Arc<SimRing>, Arc<RingSession>) {
    let next = Arc::new(SimRing {
        lock: Mutex::new(*ring.lock.lock().unwrap()),
        loses_key_reply: AtomicBool::new(ring.loses_key_reply.load(Ordering::SeqCst)),
        ..Default::default()
    });
    let session = RingSession::new(Box::new(Link(next.clone())));
    let _ = next.session.set(Arc::downgrade(&session));
    (next, session)
}
fn ring_holding(key: Option<[u8; 16]>) -> Arc<SimRing> {
    Arc::new(SimRing { lock: Mutex::new(Some(key)), ..Default::default() })
}
fn tags(ring: &SimRing) -> Vec<u8> {
    ring.requests.lock().unwrap().iter().map(|r| r[0]).collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn pairing_a_reset_ring_installs_exactly_the_saved_key() {
    let (ring, session) = connect(&ring_holding(None));
    let report = session.pair_saved_key(KEY.into(), false).await.unwrap();
    assert_eq!((report.serial.as_str(), report.key_hex.as_str()), ("SIM0001", KEY));
    assert_eq!(*ring.lock.lock().unwrap(), Some(parse_key(KEY)));
    // Nothing but the serial is asked before the key: some rings allow only one chance.
    assert_eq!(tags(&ring)[..2], [0x18, 0x24]);
    assert!(!tags(&ring).contains(&0x1a), "pairing never resets");
    // The key still opens the ring on a new connection, and a different one does not.
    let (_, again) = connect(&ring);
    assert!(again.status(KEY.into()).await.is_ok());
    let (_, wrong) = connect(&ring);
    assert!(wrong.status("f".repeat(32)).await.is_err());
}

#[tokio::test(flavor = "multi_thread")]
async fn a_lost_reply_while_pairing_does_not_lose_the_ring() {
    let start = ring_holding(None);
    start.loses_key_reply.store(true, Ordering::SeqCst);
    let (ring, session) = connect(&start);
    assert!(session.pair_saved_key(KEY.into(), false).await.is_err());
    assert_eq!(*ring.lock.lock().unwrap(), Some(parse_key(KEY)), "the ring took the key anyway");
    let (ring, session) = connect(&ring);
    let report = session.pair_saved_key(KEY.into(), true).await.unwrap();
    assert_eq!(report.serial, "SIM0001");
    assert!(!tags(&ring).contains(&0x24), "it is recognised, not installed again");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_retry_still_installs_the_key_if_the_ring_never_got_it() {
    let (ring, session) = connect(&ring_holding(None));
    session.pair_saved_key(KEY.into(), true).await.unwrap();
    assert_eq!(*ring.lock.lock().unwrap(), Some(parse_key(KEY)));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_ring_that_belongs_to_another_app_is_left_alone() {
    let theirs = Some([9; 16]);
    for retry in [false, true] {
        let (ring, session) = connect(&ring_holding(theirs));
        let error = session.pair_saved_key(KEY.into(), retry).await.err().unwrap().to_string();
        assert!(error.contains("set_auth_key status"), "{error}");
        assert_eq!(*ring.lock.lock().unwrap(), Some(theirs));
        assert!(!tags(&ring).contains(&0x1a));
    }
}

// ── sensors and coverage ──

#[tokio::test(flavor = "multi_thread")]
async fn a_sync_switches_sensors_on_without_signing_in_twice() {
    let rig = Rig::new("sensors", vec![]);
    let ring = Arc::new(SimRing {
        events: Mutex::new(motion(1000, 30)),
        sensors: Mutex::new([(2, 3), (3, 0), (4, 0), (0x0b, 0), (0x0d, 1)].into()), // 8 never answers
        refuses: Mutex::new(Some(3)),
        ..Default::default()
    });
    let session = RingSession::new(Box::new(Link(ring.clone())));
    let _ = ring.session.set(Arc::downgrade(&session));
    let plan = SensorPlan { unwanted: vec![0x0d] };
    let report = session.sync(rig.db(), KEY.into(), Some(plan), Box::new(Quiet)).await.unwrap();
    assert_eq!(report.inserted, 30, "the history still arrives in full");
    let status = report.ring.unwrap();
    assert_eq!(status.battery_pct, Some(81));
    let mode = |id| status.features.iter().find(|f| f.id == id).unwrap().mode;
    assert_eq!((mode(4), mode(0x0b), mode(0x0d)), (Some(1), Some(1), Some(0)));
    assert_eq!((mode(3), mode(2), mode(8)), (Some(0), Some(3), None), "refused, live, silent");
    let requests = ring.requests.lock().unwrap();
    let writes: Vec<u8> = requests.iter().filter(|r| r[0] == 0x2f && r[2] == 0x22).map(|r| r[3]).collect();
    assert_eq!(writes, [0x0b, 3, 4, 0x0d], "real steps goes first");
    assert_eq!(requests.iter().filter(|r| r[0] == 0x2f && r[2] == 0x2b).count(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn coverage_finds_the_gap_and_reveals_no_values() {
    let mut events = motion(1000, 10); // every 30 s
    events.extend(motion(1000 + 9 * 300 + 36_000, 10)); // after an hour without data
    let mut rig = Rig::new("coverage", events);
    rig.sync().await.unwrap();
    let v: serde_json::Value = serde_json::from_str(&coverage_json(rig.db(), 0)).unwrap();
    let t = v["types"].as_array().unwrap().iter().find(|t| t["count"] == 20).expect("motion");
    assert_eq!(t["typical_s"], 30);
    assert_eq!(t["longest_gap_s"], 3600);
    let mut keys: Vec<_> = t.as_object().unwrap().keys().map(String::as_str).collect();
    keys.sort();
    assert_eq!(keys, ["count", "first", "gap_start", "last", "longest_gap_s", "name", "typical_s"]);
    assert!(coverage_json("/nowhere/x.db".into(), 0).contains("error"));
}

// ── measuring the pulse ──

#[derive(Default)]
struct Beats(Arc<AtomicUsize>);
impl HeartRateListener for Beats {
    fn on_beat(&self, _: u16, _: u16) {
        self.0.fetch_add(1, Ordering::SeqCst);
    }
}

async fn measure(pulse: Vec<u16>, stop_at_once: bool) -> (Option<PulseReport>, usize, Arc<SimRing>) {
    let ring = Arc::new(SimRing { pulse, ..Default::default() });
    let session = RingSession::new(Box::new(Link(ring.clone())));
    let _ = ring.session.set(Arc::downgrade(&session));
    let heard = Arc::new(AtomicUsize::new(0));
    if stop_at_once {
        session.finish_pulse();
    }
    let report = session.measure_pulse(KEY.into(), 1, 1, Box::new(Beats(heard.clone()))).await.unwrap();
    (report, heard.load(Ordering::SeqCst), ring)
}

/// Whatever happened, the ring must be left measuring by itself, not in its live mode.
fn left_tidy(ring: &SimRing) -> bool {
    let requests = ring.requests.lock().unwrap();
    ring.sensors.lock().unwrap().get(&2) == Some(&1) && requests.last().unwrap()[2..] == [0x26, 2, 0]
}

#[tokio::test(flavor = "multi_thread")]
async fn measuring_the_pulse_ignores_a_missed_beat_and_leaves_the_ring_tidy() {
    let mut pulse = vec![1000; 20];
    pulse[7] = 1990; // one beat missed
    let (report, heard, ring) = measure(pulse, false).await;
    let report = report.unwrap();
    assert_eq!((report.bpm, report.beats), (60, 19));
    assert_eq!(heard, 20);
    assert!(left_tidy(&ring));
}

#[tokio::test(flavor = "multi_thread")]
async fn no_number_is_given_without_a_steady_pulse() {
    let noise = vec![400, 1900, 700, 1500, 450, 1200, 1990, 600, 900, 1700, 380, 1400, 820, 1950];
    for (pulse, stop) in [(vec![], false), (noise, false), (vec![1000; 5], false), (vec![], true)] {
        let (report, _, ring) = measure(pulse, stop).await;
        assert!(report.is_none());
        assert!(left_tidy(&ring));
    }
}
