//! Five-minute admission metrics of one label, published as numbers and the dispatcher's own commit
//! (no repository or job names) to `<dir>/2vcpu.json`, which selected jobs see read-only.
//!
//! The file is `{"version":1,"samples":[...]}`. A sample is published once, 30 s after its interval
//! ends, and never changes afterwards; an interval the dispatcher did not see whole is left out.
//! `revision` is the commit of the process that recorded the sample, or null; samples of earlier
//! processes keep theirs, and samples from before the field existed have none.

use crate::pool::Refusal;
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

const PERIOD: u64 = 300_000;
const GRACE: u64 = 30_000;
const KEEP: usize = 288;
/// Longer gaps between observations are not attributed to anything.
const MAX_GAP: u64 = 30_000;
const BLOCKS: [&str; 9] = [
    "blockFloorMs",
    "blockBudgetMs",
    "blockLimitMs",
    "blockCpuMs",
    "blockMemoryMs",
    "blockIoMs",
    "blockHeadMs",
    "blockJitMs",
    "blockOtherMs",
];

pub fn block(refusal: &Refusal) -> &'static str {
    match refusal {
        Refusal::Floor => "blockFloorMs",
        Refusal::Budget | Refusal::Slice => "blockBudgetMs",
        Refusal::Cpu
        | Refusal::KindLimit
        | Refusal::BranchCap
        | Refusal::BranchShare
        | Refusal::RepoShare => "blockLimitMs",
        Refusal::Pressure("cpu") => "blockCpuMs",
        Refusal::Pressure("io") => "blockIoMs",
        Refusal::Pressure(_) => "blockMemoryMs",
        Refusal::MemoryUnknown => "blockOtherMs",
    }
}

/// What the dispatcher sees at one moment.
#[derive(Clone, Debug, Default)]
pub struct Observation {
    pub queued: u64,
    pub oldest_ms: Option<u64>,
    pub starting: u64,
    pub running: u64,
    pub blocks: BTreeSet<&'static str>,
    /// Highest value per interval: reservedMiB, usedMiB, ...
    pub gauges: BTreeMap<&'static str, u64>,
    pub oom_kills: Option<u64>,
}

/// One job that started, in Unix milliseconds.
#[derive(Clone, Copy, Debug)]
pub struct Start {
    pub started: u64,
    pub created: Option<u64>,
    pub received: Option<u64>,
    pub launched: u64,
}

#[derive(Clone, Debug, Default)]
struct Window {
    time: u64,
    last: Observation,
    peak: u64,
    waits: Vec<u64>,
    dispatch: Vec<u64>,
    startups: Vec<u64>,
    admission: u64,
    blocked: BTreeMap<&'static str, u64>,
    gauges: BTreeMap<&'static str, u64>,
    oom_kills: u64,
    started: u64,
}

fn percentile(values: &mut [u64], q: f64) -> Value {
    values.sort_unstable();
    match (q * values.len() as f64).ceil() as usize {
        0 => Value::Null,
        rank => json!(values[rank - 1]),
    }
}

impl Window {
    fn sample(mut self, revision: Option<&str>) -> Value {
        let mut s = Map::new();
        s.insert("time".into(), json!(self.time));
        s.insert("revision".into(), json!(revision));
        s.insert("queued".into(), json!(self.last.queued));
        s.insert("oldestMs".into(), json!(self.last.oldest_ms));
        s.insert("starting".into(), json!(self.last.starting));
        s.insert("running".into(), json!(self.last.running));
        s.insert("peak".into(), json!(self.peak));
        s.insert("started".into(), json!(self.started));
        s.insert("waitCount".into(), json!(self.waits.len()));
        s.insert("waitP50Ms".into(), percentile(&mut self.waits, 0.5));
        s.insert("waitP95Ms".into(), percentile(&mut self.waits, 0.95));
        s.insert("startupCount".into(), json!(self.startups.len()));
        s.insert("startupP95Ms".into(), percentile(&mut self.startups, 0.95));
        s.insert("dispatchCount".into(), json!(self.dispatch.len()));
        s.insert("dispatchP50Ms".into(), percentile(&mut self.dispatch, 0.5));
        s.insert("dispatchP95Ms".into(), percentile(&mut self.dispatch, 0.95));
        s.insert("admissionMs".into(), json!(self.admission));
        for name in BLOCKS {
            let value = self.blocked.get(name).copied().unwrap_or(0);
            s.insert(name.into(), json!(value));
        }
        for (name, value) in &self.gauges {
            s.insert((*name).into(), json!(value));
        }
        s.insert("oomKills".into(), json!(self.oom_kills));
        Value::Object(s)
    }
}

pub struct Metrics {
    path: PathBuf,
    revision: Option<String>,
    samples: Vec<Value>,
    /// First interval seen whole; everything before it belongs to an earlier process.
    from: u64,
    open: Vec<Window>,
    previous: Option<(u64, Observation)>,
}

impl Metrics {
    /// Continues the samples already published at `path`.
    pub fn new(path: &Path, now: u64, revision: Option<String>) -> Metrics {
        let samples = std::fs::read_to_string(path)
            .ok()
            .and_then(|text| serde_json::from_str::<Value>(&text).ok())
            .and_then(|v| v.get("samples")?.as_array().cloned())
            .unwrap_or_default();
        Metrics {
            path: path.into(),
            revision,
            samples,
            from: now - now % PERIOD + PERIOD,
            open: Vec::new(),
            previous: None,
        }
    }

    pub fn start(&mut self, start: Start) {
        let time = start.started - start.started % PERIOD;
        let Some(w) = self.open.iter_mut().find(|w| w.time == time) else {
            return;
        };
        // GitHub truncates to seconds, so a start may precede what caused it by up to 999 ms.
        let since =
            |from: u64| (from <= start.started + 999).then(|| start.started.saturating_sub(from));
        w.started += 1;
        w.waits.extend(start.created.and_then(since));
        w.dispatch.extend(start.received.and_then(since));
        w.startups.extend(since(start.launched));
    }

    /// Records the state at `now` and publishes intervals that are complete. Returns whether the
    /// file changed.
    pub fn observe(&mut self, now: u64, seen: Observation) -> std::io::Result<bool> {
        let time = now - now % PERIOD;
        if time >= self.from && !self.open.iter().any(|w| w.time == time) {
            self.open.push(Window {
                time,
                ..Window::default()
            });
        }
        if let Some((at, before)) = &self.previous {
            if now >= *at && now - at <= MAX_GAP {
                for w in &mut self.open {
                    let ms = now.min(w.time + PERIOD).saturating_sub((*at).max(w.time));
                    w.admission += ms;
                    for name in &before.blocks {
                        *w.blocked.entry(name).or_default() += ms;
                    }
                }
            }
        }
        if let Some(w) = self.open.iter_mut().find(|w| w.time == time) {
            w.peak = w.peak.max(seen.running);
            for (name, value) in &seen.gauges {
                let entry = w.gauges.entry(name).or_default();
                *entry = (*entry).max(*value);
            }
            let before = self.previous.as_ref().and_then(|(_, p)| p.oom_kills);
            if let (Some(a), Some(b)) = (before, seen.oom_kills) {
                w.oom_kills += b.saturating_sub(a);
            }
            w.last = seen.clone();
        }
        self.previous = Some((now, seen));
        let (done, open): (Vec<Window>, Vec<Window>) = std::mem::take(&mut self.open)
            .into_iter()
            .partition(|w| now > w.time + PERIOD + GRACE);
        self.open = open;
        if done.is_empty() {
            return Ok(false);
        }
        let revision = self.revision.as_deref();
        self.samples
            .extend(done.into_iter().map(|w| w.sample(revision)));
        let oldest = time.saturating_sub(KEEP as u64 * PERIOD);
        self.samples
            .retain(|s| s["time"].as_u64().is_some_and(|t| t >= oldest));
        let excess = self.samples.len().saturating_sub(KEEP);
        self.samples.drain(..excess);
        self.publish()?;
        Ok(true)
    }

    fn publish(&self) -> std::io::Result<()> {
        let tmp = self.path.with_extension("json.new");
        std::fs::write(
            &tmp,
            json!({"version": 1, "samples": self.samples}).to_string(),
        )?;
        std::fs::rename(tmp, &self.path)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn publishes_whole_intervals_once_and_keeps_earlier_samples() {
        let dir = std::env::temp_dir().join(format!("metrics-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("2vcpu.json");
        let t0 = 1_000 * PERIOD;
        std::fs::write(
            &path,
            json!({"version":1,"samples":[{"time": t0 - PERIOD}]}).to_string(),
        )
        .unwrap();
        let mut m = Metrics::new(&path, t0 + 100_000, None);
        let seen = |running, blocked: bool| Observation {
            queued: 2,
            oldest_ms: Some(5),
            running,
            blocks: blocked.then_some("blockIoMs").into_iter().collect(),
            ..Observation::default()
        };
        let mut published = 0;
        let mut now = t0 + 100_000;
        while now <= t0 + 2 * PERIOD + 40_000 {
            if now == t0 + PERIOD + 50_000 {
                m.start(Start {
                    started: now,
                    created: Some(now - 9_000),
                    received: Some(now - 4_000),
                    launched: now + 500,
                });
            }
            let first_half = now < t0 + PERIOD + 150_000;
            published += u64::from(m.observe(now, seen(3, first_half)).unwrap());
            now += 10_000;
        }
        assert_eq!(published, 1);
        let file: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        let samples = file["samples"].as_array().unwrap();
        // The interval in which this process started is incomplete and left out.
        let times: Vec<u64> = samples
            .iter()
            .map(|s| s["time"].as_u64().unwrap())
            .collect();
        assert_eq!(times, vec![t0 - PERIOD, t0 + PERIOD]);
        let s = &samples[1];
        assert_eq!(s["admissionMs"], 300_000);
        assert_eq!(s["blockIoMs"], 150_000);
        assert_eq!(
            (&s["started"], &s["peak"], &s["waitP50Ms"]),
            (&json!(1), &json!(3), &json!(9_000))
        );
        assert_eq!(
            (&s["dispatchP95Ms"], &s["startupP95Ms"]),
            (&json!(4_000), &json!(0))
        );
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn each_sample_names_the_revision_that_recorded_it() {
        let dir = std::env::temp_dir().join(format!("metrics-revision-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("2vcpu.json");
        let t0 = 1_000 * PERIOD;
        let old = json!({"time": t0 - PERIOD, "queued": 1});
        std::fs::write(&path, json!({"version": 1, "samples": [old]}).to_string()).unwrap();
        // One process with a known commit, then one without: each publishes one interval.
        let commit = "0123456789abcdef0123456789abcdef01234567";
        for (from, revision) in [(t0, Some(commit)), (t0 + 2 * PERIOD, None)] {
            let mut m = Metrics::new(&path, from + 1_000, revision.map(String::from));
            for now in [from + PERIOD, from + 2 * PERIOD + GRACE + 1] {
                m.observe(now, Observation::default()).unwrap();
            }
        }
        let file: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(file["version"], 1);
        let samples = file["samples"].as_array().unwrap();
        assert_eq!(samples.len(), 3);
        // A sample without the field stays as it was.
        assert_eq!(samples[0], old);
        assert_eq!(samples[1].get("revision"), Some(&json!(commit)));
        assert_eq!(samples[2].get("revision"), Some(&Value::Null));
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
