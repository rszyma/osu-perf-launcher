//! What happened while the game was played: matches the frames of niri and osu!, and finds the
//! stutter and its causes.

use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};

use crate::input::{
    Check, Clocks, Input, LateFrame, NiriFrame, NiriOutput, OsuFrame, OsuLine, SoundBuffer,
};
use crate::view::{plural, thousands};

/// The steps of a frame, from the start of its update to the screen.
pub const STEPS: usize = 7;
pub const UPDATES: usize = 0;
pub const DRAWS: usize = 2;
pub const GPU: usize = 3;
/// The first step of niri.
pub const NIRI: usize = 4;
pub const WAITS_FOR_NIRI: usize = 4;
pub const RENDERS: usize = 5;
pub const WAITS_FOR_SCREEN: usize = 6;

const SECOND: u64 = 1_000_000;
/// How many frames to keep with all their steps: about 90 minutes at 180 Hz.
const MAX_FRAMES: usize = 1_000_000;
/// How many frames after a stutter each second keeps for good.
const MAX_NOTABLE: usize = 8;
/// Stutter so soon after a break comes from what loads then.
const SETTLE: u64 = 2 * SECOND;
/// The shortest stutter which is a freeze.
const FREEZE: u64 = 50_000;
/// osu! always draws, so a gap is a freeze, but not when it is that long.
const LONGEST_FREEZE: u64 = 5 * SECOND;
/// Other apps draw nothing when nothing changes.
const LONGEST_FREEZE_OF_APPS: u64 = SECOND / 4;
/// Width of the bins of the latency histograms.
const BIN_US: u32 = 50;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Cause {
    Freeze,
    Gpu,
    Cpu,
    /// Without osu!'s log, the game was too slow.
    Game,
    Niri,
    Display,
    /// The frame was finished too late for its refresh, so a newer one replaced it.
    Missed,
    Unknown,
}

impl Cause {
    pub const ALL: [Self; 8] = [
        Self::Freeze,
        Self::Gpu,
        Self::Cpu,
        Self::Game,
        Self::Niri,
        Self::Display,
        Self::Missed,
        Self::Unknown,
    ];

    pub fn name(self) -> &'static str {
        match self {
            Self::Freeze => "Freeze",
            Self::Gpu => "GPU too slow",
            Self::Cpu => "CPU too slow",
            Self::Game => "Slow game",
            Self::Niri => "Niri too slow",
            Self::Display => "Display late",
            Self::Missed => "Just too late",
            Self::Unknown => "Unknown",
        }
    }
}

/// What made a frame finish later than planned.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LateReason {
    Gpu,
    Cpu,
    /// The draw thread had to wait for an update.
    Update,
    /// The draw thread woke up too late.
    Start,
    /// It was finished as planned, so the plan was too tight.
    Plan,
}

impl LateReason {
    pub const ALL: [Self; 5] = [Self::Gpu, Self::Cpu, Self::Update, Self::Start, Self::Plan];

    pub fn name(self) -> &'static str {
        match self {
            Self::Gpu => "the GPU took longer",
            Self::Cpu => "the CPU took longer",
            Self::Update => "late update",
            Self::Start => "late start",
            Self::Plan => "ready as planned",
        }
    }
}

/// The frame which missed its refresh, so that the frame before stayed.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Late {
    pub reason: LateReason,
    /// How much later than planned it was finished, in microseconds.
    pub by: u32,
}

/// A frame of the game which was shown.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Frame {
    /// When it was shown, in microseconds of the monotonic clock.
    pub shown: u64,
    /// The refresh of the output which showed it, in microseconds, and whether it has VRR.
    pub refresh_us: u32,
    vrr: bool,
    /// Since the frame of the game shown before it, in microseconds. 0 after a break.
    pub gap: u32,
    /// How many refreshes the frame before stayed longer than usual.
    pub lost: u16,
    /// For how many refreshes the frame before stayed.
    pub stay: u16,
    /// Why this frame came late, if the frame before stayed too long.
    pub cause: Option<Cause>,
    /// Whether the game got the focus just before.
    pub after_break: bool,
    pub direct_scanout: bool,
    /// Whether osu!'s steps are known.
    pub full: bool,
    /// Whether osu! made a frame around this one for a refresh which did not show it.
    missed: bool,
    /// That frame, if osu! tells about it.
    pub late: Option<Late>,
    /// Whether the game was in a map and had the focus. Always true if it does not tell.
    pub in_map: bool,
    /// How long before `shown` niri was done, in microseconds. The GPU can finish after that.
    left: u32,
    /// How long before `shown` each step started, in microseconds.
    starts: [u32; STEPS],
}

impl Frame {
    fn new(waiting: &Waiting, osu: Option<&OsuFrame>) -> Self {
        let Waiting { niri, ready, .. } = waiting;
        let us = |ns: Option<u64>| ns.map(|ns| ns / 1000);
        let known = osu.and_then(|osu| {
            let (update, swap) = (us(osu.update)?, us(osu.swap)?);
            let update_end = us(osu.update_end).unwrap_or(update);
            // The draw thread can start before the update frame which it draws is done.
            let draw = us(osu.draw).unwrap_or(swap).max(update_end);
            Some([
                update,
                update_end,
                draw,
                swap,
                us(osu.gpu).unwrap_or(*ready),
            ])
        });
        let first = known.unwrap_or([*ready; NIRI + 1]);

        let mut starts = [0; STEPS];
        let mut last = 0;
        let times = first.into_iter().chain([niri.started_us, niri.queued_us]);
        for (start, time) in starts.iter_mut().zip(times) {
            // niri plans the start of a redraw before it knows how late a frame comes.
            last = time.max(last).min(niri.shown_us);
            *start = (niri.shown_us - last) as u32;
        }
        Self {
            shown: niri.shown_us,
            refresh_us: waiting.refresh_us,
            vrr: waiting.vrr,
            gap: 0,
            lost: 0,
            stay: 1,
            cause: None,
            after_break: false,
            direct_scanout: niri.direct_scanout,
            full: known.is_some(),
            missed: false,
            late: None,
            in_map: true,
            left: niri.shown_us.saturating_sub(niri.queued_us) as u32,
            starts,
        }
    }

    /// How long each step took, in milliseconds.
    pub fn steps(&self) -> [f32; STEPS] {
        std::array::from_fn(|i| {
            let end = self.starts.get(i + 1).copied().unwrap_or(0);
            (self.starts[i] - end) as f32 / 1000.
        })
    }

    /// From the osu! update (or, if not `full`, from when the frame was ready) to the screen, in
    /// microseconds.
    pub fn latency_us(&self, full: bool) -> u32 {
        self.starts[if full { 0 } else { NIRI }]
    }

    pub fn latency(&self, full: bool) -> f32 {
        self.latency_us(full) as f32 / 1000.
    }

    /// In milliseconds.
    pub fn refresh(&self) -> f32 {
        self.refresh_us as f32 / 1000.
    }
}

/// A frame of the game from niri, which waits for its osu! frame.
#[derive(Debug, Clone, Copy)]
struct Waiting {
    niri: NiriFrame,
    ready: u64,
    refresh_us: u32,
    vrr: bool,
}

/// How often each latency came, in bins of `BIN_US`.
#[derive(Debug, Clone, Default)]
pub struct Histogram(BTreeMap<u32, u32>);

impl Histogram {
    fn add(&mut self, us: u32) {
        *self.0.entry(us / BIN_US).or_default() += 1;
    }

    pub fn merge(&mut self, other: &Self) {
        for (bin, count) in &other.0 {
            *self.0.entry(*bin).or_default() += count;
        }
    }

    pub fn count(&self) -> u32 {
        self.0.values().sum()
    }

    /// How much could go off all frames, in milliseconds, with at most `outliers` of them below the
    /// lowest one now.
    fn spare(&self, outliers: u32) -> f32 {
        let Some(lowest) = self.0.keys().next() else {
            return 0.;
        };
        let mut seen = 0;
        let end = self.0.iter().find_map(|(bin, count)| {
            seen += count;
            (seen > outliers).then_some(*bin)
        });
        (end.unwrap_or(*lowest) - lowest) as f32 * BIN_US as f32 / 1000.
    }

    /// The latency which this share of the frames does not exceed, in milliseconds.
    pub fn quantile(&self, share: f32) -> Option<f32> {
        let target = (self.count() as f32 * share).ceil().max(1.) as u32;
        let mut seen = 0;
        self.0.iter().find_map(|(bin, count)| {
            seen += count;
            (seen >= target).then(|| (*bin as f32 + 0.5) * BIN_US as f32 / 1000.)
        })
    }
}

/// How often each step took how long, and the steps of osu!, of niri and of both together.
#[derive(Debug, Default)]
pub struct Spread {
    pub steps: [Histogram; STEPS],
    pub osu: Histogram,
    pub niri: Histogram,
    pub total: Histogram,
    /// How long before the VBlank niri was done.
    left: Histogram,
}

impl Spread {
    fn add(&mut self, frame: &Frame) {
        let ends = frame.starts.iter().skip(1).chain([&0]);
        for (i, (start, end)) in frame.starts.iter().zip(ends).enumerate() {
            if frame.full || i >= NIRI {
                self.steps[i].add(start - end);
            }
        }
        self.left.add(frame.left);
        self.niri.add(frame.starts[NIRI]);
        if frame.full {
            self.osu.add(frame.starts[0] - frame.starts[NIRI]);
            self.total.add(frame.starts[0]);
        }
    }
}

/// The average steps of the frames which are neither fast nor slow.
#[derive(Debug, Clone, Copy, Default)]
pub struct Typical {
    sums: [f64; STEPS],
    count: u32,
}

impl Typical {
    fn of(frames: &[Frame], full: bool) -> Self {
        let mut frames: Vec<&Frame> = frames.iter().filter(|f| f.full || !full).collect();
        frames.sort_by_key(|frame| frame.latency_us(full));
        let quarter = frames.len() / 4;
        let mut typical = Self::default();
        for frame in &frames[quarter..frames.len() - quarter] {
            for (sum, step) in typical.sums.iter_mut().zip(frame.steps()) {
                *sum += f64::from(step);
            }
            typical.count += 1;
        }
        typical
    }

    fn merge(&mut self, other: &Self) {
        for (sum, other) in self.sums.iter_mut().zip(other.sums) {
            *sum += other;
        }
        self.count += other.count;
    }

    pub fn steps(&self) -> Option<[f32; STEPS]> {
        (self.count > 0).then(|| self.sums.map(|sum| (sum / f64::from(self.count)) as f32))
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub struct CauseSummary {
    pub count: u32,
    pub lost: u32,
    /// The frame which came after the longest stutter.
    pub longest: Option<Frame>,
    /// The frame whose slowest step of this cause took the longest.
    pub slowest: Option<(f32, Frame)>,
    /// The sum of these steps, to get their average.
    pub sum: f32,
    /// How many of the frames which missed their refresh were late for each reason.
    pub late: [u32; LateReason::ALL.len()],
    /// The most that one of them was later than planned, in microseconds.
    pub latest: u32,
}

/// The stutter in some frames.
#[derive(Debug, Clone, Default)]
pub struct Summary {
    pub frames: u32,
    pub refreshes: u64,
    /// How long these refreshes took, in microseconds.
    time: u64,
    /// The frames which the compositor drew itself, instead of direct scanout.
    pub composited: u32,
    pub count: u32,
    pub lost: u32,
    pub causes: [CauseSummary; Cause::ALL.len()],
    /// Refreshes lost right after a break, which are not in the numbers above.
    pub lost_after_break: u32,
}

impl Summary {
    pub fn add(&mut self, frame: &Frame) {
        self.frames += 1;
        self.refreshes += u64::from(frame.stay);
        self.time += u64::from(frame.stay) * u64::from(frame.refresh_us);
        self.composited += u32::from(!frame.direct_scanout);
        let Some(cause) = frame.cause else { return };
        if frame.after_break {
            self.lost_after_break += u32::from(frame.lost);
            return;
        }
        self.count += 1;
        self.lost += u32::from(frame.lost);

        let steps = frame.steps();
        let slow = match cause {
            Cause::Gpu => steps[GPU],
            Cause::Cpu => steps[UPDATES].max(steps[DRAWS]),
            Cause::Niri => steps[RENDERS],
            _ => frame.gap as f32 / 1000.,
        };
        let summary = &mut self.causes[cause as usize];
        summary.count += 1;
        summary.lost += u32::from(frame.lost);
        summary.sum += slow;
        if let Some(late) = frame.late {
            summary.late[late.reason as usize] += 1;
            summary.latest = summary.latest.max(late.by);
        }
        if summary
            .longest
            .is_none_or(|longest| longest.gap < frame.gap)
        {
            summary.longest = Some(*frame);
        }
        if summary.slowest.is_none_or(|(slowest, _)| slowest < slow) {
            summary.slowest = Some((slow, *frame));
        }
    }

    /// The causes, the one with the most lost refreshes first.
    pub fn sorted(&self) -> Vec<(Cause, CauseSummary)> {
        let mut causes: Vec<_> = Cause::ALL
            .into_iter()
            .map(|cause| (cause, self.causes[cause as usize]))
            .filter(|(_, summary)| summary.count > 0)
            .collect();
        causes.sort_by_key(|(_, summary)| std::cmp::Reverse(summary.lost));
        causes
    }
}

/// One second of play. The panel makes its candles of these.
#[derive(Debug, Clone)]
pub struct Second {
    /// The second of the monotonic clock.
    pub time: u64,
    pub latency: Histogram,
    /// From when the frame was ready, for apps without a log.
    pub ready_latency: Histogram,
    pub typical: Typical,
    pub ready_typical: Typical,
    /// The slowest frame, and the first frames after a stutter.
    pub slowest: Option<Frame>,
    pub notable: Vec<Frame>,
    /// For how many refreshes its frames stay when nothing is late.
    pub usual: u16,
    /// The frames without direct scanout.
    pub composited: u32,
    pub stutters: u32,
    /// The longest stay of a frame which stayed too long, in refreshes.
    pub longest_stay: u16,
    /// Whether all of its stutter came right after a break.
    pub only_after_break: bool,
    /// Lost refreshes by cause.
    pub lost: [u32; Cause::ALL.len()],
    /// The average of the slowest step of osu!, as a share of a refresh.
    pub load: Option<f32>,
    pub clocks: Option<Clocks>,
}

/// Wall clock of the monotonic clock.
#[derive(Debug, Clone, Copy, Default)]
pub struct WallClock {
    monotonic_us: u64,
    unix_us: u64,
}

impl WallClock {
    pub fn unix_us(&self, monotonic_us: u64) -> u64 {
        (self.unix_us + monotonic_us).saturating_sub(self.monotonic_us)
    }
}

/// Before the number of times the sound cut out: when it does all the time, some are missed.
pub fn at_least(cuts: u32) -> &'static str {
    if cuts < 10 { "" } else { "at least " }
}

/// The sound buffer in all samples.
#[derive(Debug, Clone, Default)]
pub struct SoundSummary {
    /// The newest sample.
    pub buffer: SoundBuffer,
    /// The least that was left, in milliseconds.
    pub left: f32,
    /// How often it ran out, at least.
    pub ran_out: u32,
}

/// The output which showed the newest frame of the game.
#[derive(Debug, Clone, Default)]
pub struct Output {
    pub name: String,
    pub refresh_us: u32,
    pub vrr: bool,
    pub adaptive: bool,
    pub budget_us: Option<u64>,
    pub headroom_us: u64,
}

impl Output {
    fn new(name: &str, niri: &NiriOutput) -> Self {
        Self {
            name: name.to_owned(),
            refresh_us: niri.refresh_interval_us.unwrap_or(16_667) as u32,
            vrr: niri.vrr && !niri.vrr_fixed,
            adaptive: niri.adaptive,
            budget_us: niri.budget_us,
            headroom_us: niri.headroom_us,
        }
    }

    pub fn refresh(&self) -> f32 {
        self.refresh_us as f32 / 1000.
    }
}

/// How many samples of the GPU's sleep to look at, and how many of them have to find it asleep. With
/// 60 frames per second or less, more than a third of them do. A few can also come from a pause.
const SLEEP_SAMPLES: usize = 30;
const MIN_ASLEEP: usize = 4;

/// How much more time to suggest for niri after misses, in milliseconds.
const MORE_TIME: f32 = 0.5;
/// Less than this is not worth a suggestion.
const LESS_TIME: f32 = 0.2;

/// Their warnings have nothing to do with frames.
const SOUND_CHECKS: [&str; 4] = ["Audio", "USB audio", "Sound", "Hit sounds"];

const HIT_SOUNDS: [&str; 4] = ["hitnormal", "hitclap", "hitwhistle", "hitfinish"];
/// In milliseconds. The ones of osu! are silent for up to 1.7 ms, and its hitnormals loud after 1.6 ms.
const SILENT_SOUND: f32 = 3.;
const SLOW_SOUND: f32 = 4.;

#[derive(Debug, Default)]
pub struct Session {
    /// The app to follow instead of osu!.
    only_app: Option<String>,
    /// Apps which had the focus and are not the game.
    pub other_apps: BTreeSet<String>,

    pub app: Option<String>,
    window: Option<u64>,
    /// Whether the game has the focus now.
    pub focused: bool,
    pub output: Output,
    pub wall: WallClock,

    /// Frames of niri which wait for their osu! frame.
    waiting: VecDeque<Waiting>,
    osu_frames: BTreeMap<u64, OsuFrame>,
    /// The lines of osu! with frames which missed their refresh: when they start and end.
    misses: VecDeque<(u64, u64)>,
    /// The frames which missed their refresh, if osu! tells which.
    late_frames: VecDeque<LateFrame>,
    /// Whether the game was in a map, since a time.
    in_map: VecDeque<(u64, bool)>,
    osu_until: u64,
    niri_until: u64,
    /// When another window had the focus, or frames are missing in the data.
    interruptions: VecDeque<u64>,
    commits: Option<(u64, u64)>,
    commit_rate: f32,
    /// The number of the last frame of each output.
    last_numbers: HashMap<String, u64>,

    last: Option<Frame>,
    break_ended: u64,
    clocks: VecDeque<Clocks>,
    /// The highest temperatures of the CPU and the GPU while the game had the focus, in °C.
    pub hottest: (Option<u32>, Option<u32>),
    /// Whether the GPU slept in the latest samples while the game had the focus.
    gpu_sleep: VecDeque<bool>,
    /// Whether the computer ran from its battery while the game had the focus.
    pub on_battery: bool,

    pub frames: VecDeque<Frame>,
    /// The seconds with frames in maps. They have only these frames.
    pub seconds: Vec<Second>,
    pub summary: Summary,
    /// The frames in menus, while a map loads or is paused, and without the focus. No other number
    /// counts them.
    pub outside: Summary,
    pub outside_seconds: Vec<Second>,
    pub typical: Typical,
    pub ready_typical: Typical,
    full_frames: u32,
    /// How many of the frames in maps each refresh rate showed, by the refresh in microseconds.
    pub rates: BTreeMap<u32, u32>,
    /// Without the frames right after a break or a start.
    pub spread: Spread,
    /// Waits of the button presses until their update, in microseconds.
    pub presses: Histogram,
    pub slowest_press: Option<f32>,
    made: (u64, u64),
    /// The refreshes which niri missed in maps, and its count of them so far for each output.
    niri_missed: u64,
    last_niri_missed: HashMap<String, u64>,
    /// Frames which niri showed, but which are not in its output.
    pub missing: u64,
    /// The hit sounds which osu! played, and in ms how long each is silent and until it is loud.
    pub hit_sounds: BTreeMap<String, (f32, f32)>,
    /// What the doctor found. `results` also has what the panel measured.
    pub checks: Vec<Check>,
    /// Whether niri sends the frames at all.
    pub niri_too_old: bool,
    /// The session before the game was started again.
    pub ended: Option<Box<Session>>,
}

impl Session {
    pub fn new(only_app: Option<String>) -> Self {
        Self {
            only_app,
            ..Self::default()
        }
    }

    pub fn is_osu(&self) -> bool {
        self.app.as_deref().is_some_and(is_osu)
    }

    /// The first and the last second with frames.
    pub fn span(&self) -> Option<(u64, u64)> {
        let first = [self.seconds.first(), self.outside_seconds.first()];
        let last = [self.seconds.last(), self.outside_seconds.last()];
        let first = first
            .into_iter()
            .flatten()
            .map(|second| second.time)
            .min()?;
        let last = last.into_iter().flatten().map(|second| second.time).max()?;
        Some((first, last))
    }

    /// Whether the latency starts at the osu! update, instead of when the frame was ready.
    pub fn full(&self) -> bool {
        self.full_frames * 2 > self.summary.frames
    }

    pub fn typical_steps(&self) -> Option<[f32; STEPS]> {
        if self.full() {
            self.typical.steps()
        } else {
            self.ready_typical.steps()
        }
    }

    pub fn typical_latency(&self) -> Option<f32> {
        self.typical_steps().map(|steps| steps.iter().sum())
    }

    /// How many frames osu! made per second, shown or not.
    pub fn made_per_second(&self) -> Option<f32> {
        let (frames, time) = self.made;
        (time > 0).then(|| frames as f32 * 1e6 / time as f32)
    }

    pub fn check(&self, name: &str) -> Option<&Check> {
        self.checks.iter().find(|check| check.name == name)
    }

    /// The checks of the doctor, with what the panel measured instead of the tips to check it by hand.
    pub fn results(&self) -> Vec<Check> {
        let mut results = self.checks.clone();
        if results.is_empty() {
            return results;
        }
        let measured = [
            self.check_scanout(),
            self.check_niri_time(),
            self.check_sound(),
            self.check_hit_sounds(),
        ];
        let measured: Vec<Check> = measured.into_iter().flatten().collect();
        results.retain(|check| {
            check.status != "tip" || measured.iter().all(|result| result.name != check.name)
        });
        let tips = results.iter().position(|check| check.status == "tip");
        let at = tips.unwrap_or(results.len());
        results.splice(at..at, measured);
        results
    }

    fn check_scanout(&self) -> Option<Check> {
        let (summary, place) = match (self.summary.frames, self.outside.frames) {
            (0, 0) => return None,
            (0, _) => (&self.outside, " outside of maps"),
            (_, 0) => (&self.summary, ""),
            _ => (&self.summary, " in maps"),
        };
        let (frames, composited) = (summary.frames, summary.composited);
        let of = format!("{}{place}", plural(frames, "frame"));
        let detail = match composited {
            0 => format!("direct scanout for all {of}"),
            _ => format!(
                "niri drew {} of {of} itself, the others were direct scanout",
                thousands(composited.into())
            ),
        };
        // A few are normal while the window opens or the focus changes.
        let bad = composited * 100 > frames;
        let hint = "something was over osu!, such as a notification, or osu! was not in fullscreen; the row \"composited\" of the chart shows when";
        Some(result("Compositor", bad, detail, hint))
    }

    /// The warnings about what can make frames late. With them, the time which niri needs says little
    /// about the time it needs once they are fixed.
    fn slow_settings(&self) -> Vec<String> {
        let checks = self.checks.iter().cloned().chain(self.check_scanout());
        let mut names: Vec<String> = checks
            .filter(|check| check.status == "warn" && !SOUND_CHECKS.contains(&&check.name[..]))
            .map(|check| check.name)
            .collect();
        if self.on_battery && !names.iter().any(|name| name == "Power") {
            names.push("Power".to_owned());
        }
        if self.gpu_sleeps() {
            names.push("GPU sleep".to_owned());
        }
        names
    }

    /// Whether niri starts early enough before the VBlank.
    fn check_niri_time(&self) -> Option<Check> {
        let budget = self.output.budget_us?;
        if self.summary.frames == 0 || !self.last_niri_missed.contains_key(&self.output.name) {
            return None;
        }
        let place = match self.outside.frames {
            0 => "",
            _ => " in maps",
        };
        let of = format!("{} refreshes{place}", thousands(self.summary.refreshes));
        let detail = match self.niri_missed {
            0 => format!("it missed none of {of}"),
            missed => format!("it missed {missed} of {of}, although it had a frame"),
        };
        // More time costs latency in each frame, so a few misses are not worth it.
        let minutes = self.summary.time as f32 / 60e6;
        let bad = self.niri_missed >= 3 && self.niri_missed as f32 > minutes;
        let (option, now) = match (self.output.adaptive, self.output.vrr) {
            (true, false) => ("max-render-time-headroom", self.output.headroom_us),
            (true, true) => ("max-render-time-headroom-vrr", self.output.headroom_us),
            (false, _) => ("max-render-time", budget),
        };
        let now = now as f32 / 1000.;
        let more = now + MORE_TIME;
        let first = self.slow_settings();
        let mut hint = format!(
            "to start {MORE_TIME} ms earlier, at the cost of as much latency, set {option} {more:.1} in the debug section of the niri config"
        );
        if !first.is_empty() {
            hint = format!(
                "this can come from the other warnings, so fix them first: {}",
                first.join(", ")
            );
        }
        let mut check = result("niri timing", bad, detail, &hint);

        // Without a miss, the least time that was ever left is known to be enough. With VRR, a late
        // frame delays the refresh, which is no miss.
        let less = (self.spread.left.spare(minutes as u32) * 10. + 0.01).floor() / 10.;
        let less = less.min(now);
        let known = self.niri_missed == 0 && !self.output.vrr && minutes >= 2.;
        if known && first.is_empty() && less >= LESS_TIME {
            check.status = "info".to_owned();
            check.detail += &format!(", so {less:.1} ms less time could be enough");
            check.hint = format!(
                "for that much less latency, try {option} {:.1} in the debug section of the niri config; this check warns if it is too low",
                now - less
            );
        }
        Some(check)
    }

    /// How the sound card played in maps, or outside of them if there was none.
    pub fn sound(&self) -> Option<SoundSummary> {
        let of = |seconds: &[Second]| {
            let samples = seconds
                .iter()
                .filter_map(|s| s.clocks.as_ref()?.sound.as_ref());
            let mut summary: Option<SoundSummary> = None;
            for sound in samples {
                let left = sound.ms(sound.left).max(0.);
                let summary = summary.get_or_insert_with(|| SoundSummary {
                    left,
                    ..SoundSummary::default()
                });
                summary.left = summary.left.min(left);
                summary.ran_out += sound.cut_outs();
                summary.buffer = sound.clone();
            }
            summary
        };
        of(&self.seconds).or_else(|| of(&self.outside_seconds))
    }

    fn check_sound(&self) -> Option<Check> {
        let sound = self.sound()?;
        let whose = if sound.buffer.shared {
            "the sound server's buffer"
        } else {
            "the buffer"
        };
        let size = sound.buffer.ms(sound.buffer.buffer.into());
        let in_maps = self.outside.frames > 0 && self.summary.frames > 0;
        let place = if in_maps { " during gameplay" } else { "" };
        let detail = match sound.ran_out {
            0 => format!(
                "it never ran out, at least {:.2} ms were left in {whose} of {size:.2} ms",
                sound.left
            ),
            n => format!(
                "the sound cut out {}{}{place}, which can crackle: {whose} of {size:.2} ms ran empty",
                at_least(n),
                plural(n, "time")
            ),
        };
        let hint = "pick a larger ALSA buffer or ALSA period size in the launcher; if that does not help, run osu-perf doctor --watch-sound while you play, it says why";
        Some(result("Sound", sound.ran_out > 0, detail, hint))
    }

    fn check_hit_sounds(&self) -> Option<Check> {
        if self.hit_sounds.is_empty() {
            return None;
        }
        // Whistles and finishes get loud slowly on purpose. They come on top of a hitnormal.
        let late: Vec<String> = self
            .hit_sounds
            .iter()
            .filter(|(name, (silence, start))| {
                *silence >= SILENT_SOUND || name.contains("hitnormal") && *start >= SLOW_SOUND
            })
            .map(|(name, (silence, start))| {
                format!("{name}: {silence:.1} ms of silence, loud after {start:.1} ms")
            })
            .collect();
        let count = plural(self.hit_sounds.len() as u32, "sound file");
        let detail = if late.is_empty() {
            format!(
                "no noticeable delay from your skin or map: checked {count} for silence before the hit"
            )
        } else {
            format!(
                "clicks can sound late: {} of {count} from your skin or map start with silence or too quietly\n{}",
                late.len(),
                late.join("\n")
            )
        };
        let hint = "use another skin, or cut the quiet start of these files in an audio editor; if only one map has it, the files are from the map";
        Some(result("Hit sounds", !late.is_empty(), detail, hint))
    }

    pub fn latest_clocks(&self) -> Option<&Clocks> {
        self.clocks.back()
    }

    /// Whether the GPU sleeps between the frames now, so that each one has to wake it.
    pub fn gpu_sleeps(&self) -> bool {
        self.gpu_sleep.iter().filter(|asleep| **asleep).count() >= MIN_ASLEEP
    }

    pub fn add(&mut self, input: Input) {
        match input {
            Input::Niri(outputs) => self.add_niri(&outputs),
            // So there will be frames, for which the first seconds have to wait.
            Input::OsuHeader => {
                self.osu_until = self.osu_until.max(1);
                self.hit_sounds.clear();
            }
            Input::Osu(line) => self.add_osu(line),
            Input::Clocks(clocks) => {
                if self.focused {
                    if let Some(asleep) = clocks.gpu_asleep {
                        self.gpu_sleep.push_back(asleep);
                        if self.gpu_sleep.len() > SLEEP_SAMPLES {
                            self.gpu_sleep.pop_front();
                        }
                    }
                    self.on_battery |= clocks.on_battery == Some(true);
                    self.hottest.0 = self.hottest.0.max(clocks.cpu_temperature);
                    self.hottest.1 = self.hottest.1.max(clocks.gpu_temperature);
                }
                self.clocks.push_back(clocks);
                if self.clocks.len() > 16 {
                    self.clocks.pop_front();
                }
            }
            Input::Doctor(checks) => self.checks = checks,
        }
        self.finish_seconds(false);
    }

    /// Uses also what still waits for more input.
    pub fn finish(&mut self) {
        self.finish_seconds(true);
    }

    fn add_niri(&mut self, outputs: &BTreeMap<String, NiriOutput>) {
        let Some(any) = outputs.values().next() else {
            return;
        };
        if any.monotonic_us == 0 {
            self.niri_too_old = true;
            return;
        }
        self.wall = WallClock {
            monotonic_us: any.monotonic_us,
            unix_us: any.unix_us,
        };
        if let Some(window) = &any.focused_window {
            let app = window.app_id.as_deref().unwrap_or_default();
            self.pick_window(window.id, app);
        }
        let focused = any.focused_window.as_ref().map(|window| window.id);
        self.focused = self.window.is_some() && focused == self.window;
        if !self.focused {
            self.interruptions.push_back(any.monotonic_us);
        }

        if let Some((time, commits)) = self.commits
            && any.monotonic_us > time
        {
            let new = any.content_commits.saturating_sub(commits);
            self.commit_rate = new as f32 * 1e6 / (any.monotonic_us - time) as f32;
        }
        self.commits = Some((any.monotonic_us, any.content_commits));

        // After a move, the frames of two outputs can be in one line.
        let mut shown = Vec::new();
        for (name, niri) in outputs {
            let output = Output::new(name, niri);
            let mut has_game = false;
            for frame in &niri.recent_frames {
                let last = self.last_numbers.get(name).copied();
                if self.window.is_none() || frame.window_id != self.window {
                    self.last_numbers.insert(name.clone(), frame.number);
                    if frame.window_id.is_some() {
                        self.interruptions.push_back(frame.shown_us);
                    }
                    continue;
                }
                has_game = true;
                if frame.shown_us <= self.niri_until {
                    continue;
                }
                if let Some(last) = last {
                    // It starts again at 1 when the output reconnects.
                    let missing = frame.number.saturating_sub(last + 1);
                    self.missing += missing;
                    if missing > 0 {
                        self.interruptions.push_back(frame.shown_us - 1);
                    }
                }
                self.last_numbers.insert(name.clone(), frame.number);
                shown.push((*frame, output.clone()));
            }
            if let Some(missed) = niri.missed {
                let before = self.last_niri_missed.insert(name.clone(), missed);
                if has_game && self.focused && self.is_in_map(any.monotonic_us) {
                    self.niri_missed += missed.saturating_sub(before.unwrap_or(missed));
                }
            }
        }
        shown.sort_by_key(|(frame, _)| frame.shown_us);
        for (frame, output) in shown {
            self.niri_until = frame.shown_us;
            // Their refreshes come at other times, so this gap says nothing.
            if !self.output.name.is_empty() && self.output.name != output.name {
                self.interruptions.push_back(frame.shown_us - 1);
            }
            // Without it, the frame shows nothing new of the game.
            if let Some(ready) = frame.ready_us {
                self.waiting.push_back(Waiting {
                    niri: frame,
                    ready,
                    refresh_us: output.refresh_us,
                    vrr: output.vrr,
                });
            }
            self.output = output;
        }
        self.niri_until = self.niri_until.max(if self.focused {
            0
        } else {
            // Nothing more comes of the game.
            any.monotonic_us
        });
        self.interruptions.make_contiguous().sort_unstable();
        while self.interruptions.len() > 8192 {
            self.interruptions.pop_front();
        }
    }

    /// Follows the window if it is the game.
    fn pick_window(&mut self, id: u64, app: &str) {
        if self.window == Some(id) {
            return;
        }
        let wanted = match &self.only_app {
            Some(only) => app.eq_ignore_ascii_case(only),
            None => is_osu(app),
        };
        if !wanted {
            if !self.other_apps.contains(app) {
                self.other_apps.insert(app.to_owned());
            }
            return;
        }
        if self.summary.frames + self.outside.frames > 0 || !self.waiting.is_empty() {
            self.finish_seconds(true);
            let mut old = std::mem::take(self);
            // The new game may not tell what it does.
            let ended = old.last.map_or(0, |last| last.shown);
            old.in_map.retain(|(since, _)| *since > ended);
            *self = Self {
                only_app: old.only_app.take(),
                wall: old.wall,
                osu_frames: std::mem::take(&mut old.osu_frames),
                osu_until: old.osu_until,
                misses: std::mem::take(&mut old.misses),
                late_frames: std::mem::take(&mut old.late_frames),
                in_map: std::mem::take(&mut old.in_map),
                niri_until: old.niri_until,
                interruptions: std::mem::take(&mut old.interruptions),
                last_numbers: std::mem::take(&mut old.last_numbers),
                commits: old.commits,
                clocks: std::mem::take(&mut old.clocks),
                hit_sounds: std::mem::take(&mut old.hit_sounds),
                checks: std::mem::take(&mut old.checks),
                ended: Some(Box::new(old)),
                ..Self::default()
            };
        }
        self.window = Some(id);
        self.app = Some(app.to_owned());
    }

    fn add_osu(&mut self, line: OsuLine) {
        let time = line.time / 1000;
        if time < self.osu_until {
            // The lines before are from before a reboot, which starts the clock again.
            self.osu_until = 1;
            self.osu_frames.clear();
            self.misses.clear();
            self.late_frames.clear();
            self.in_map.clear();
        }
        for state in &line.states {
            let since = state.since / 1000;
            if self.in_map.back().is_none_or(|(last, _)| *last < since) {
                let in_map = matches!(state.state.as_str(), "playing" | "replay");
                self.in_map.push_back((since, in_map));
            }
        }
        if self.osu_until > 1 && time > self.osu_until && self.focused && self.is_in_map(time) {
            self.made.0 += u64::from(line.made);
            self.made.1 += (time - self.osu_until).min(2 * SECOND);
        }
        // With backup frames, there are always some which are not shown.
        let refresh = u64::from(self.output.refresh_us);
        let length = time.saturating_sub(self.osu_until);
        let one_per_refresh = u64::from(line.made) * refresh <= length + length / 10 + refresh;
        if let Some(late) = line.late {
            self.late_frames.extend(late);
        } else if line.discarded > 0 && refresh > 0 && one_per_refresh {
            self.misses.push_back((self.osu_until, time));
        }
        self.osu_until = time;
        self.missing += u64::from(line.dropped);
        for frame in line.frames {
            if let Some(shown) = frame.shown {
                self.osu_frames.insert(shown / 1000, frame);
            }
        }
        for sound in line.sounds {
            let name = sound.name.rsplit('/').next().unwrap_or_default();
            if HIT_SOUNDS.iter().any(|hit| name.contains(hit)) {
                let ms = |ns: u64| ns as f32 / 1e6;
                let onset = (ms(sound.silence), ms(sound.start));
                self.hit_sounds.insert(name.to_owned(), onset);
            }
        }
        for press in line.presses {
            if let (Some(arrived), Some(update)) = (press.arrived, press.update)
                && self.is_in_map(update / 1000)
            {
                let wait = (update.saturating_sub(arrived) / 1000) as u32;
                self.presses.add(wait);
                let wait = wait as f32 / 1000.;
                self.slowest_press = Some(self.slowest_press.unwrap_or(0.).max(wait));
            }
        }
        // They can only wait for frames of niri from the last seconds.
        let old = time.saturating_sub(20 * SECOND);
        self.osu_frames = self.osu_frames.split_off(&old);
        while self.misses.front().is_some_and(|(_, end)| *end < old) {
            self.misses.pop_front();
        }
        let is_old = |late: &LateFrame| late.vblank.is_none_or(|vblank| vblank / 1000 < old);
        while self.late_frames.front().is_some_and(is_old) {
            self.late_frames.pop_front();
        }
        // The last one before then still tells about the time after it.
        while self.in_map.get(1).is_some_and(|(since, _)| *since < old) {
            self.in_map.pop_front();
        }
    }

    /// Whether the game was in a map at this time, or does not tell.
    fn is_in_map(&self, time: u64) -> bool {
        let next = self.in_map.partition_point(|(since, _)| *since <= time);
        match next.checked_sub(1) {
            Some(i) => self.in_map[i].1,
            None => self.in_map.is_empty(),
        }
    }

    /// The osu! frame shown at the time, which both know in the same clock.
    fn take_osu_frame(&mut self, shown: u64) -> Option<OsuFrame> {
        let near = shown.saturating_sub(1)..=shown + 1;
        let key = *self.osu_frames.range(near).next()?.0;
        self.osu_frames.remove(&key)
    }

    /// Whether osu! made a frame around this time which missed its refresh.
    fn has_miss(&self, shown: u64) -> bool {
        // osu! learns of it a bit later, so it can be in the next line.
        let mut misses = self.misses.iter();
        misses.any(|(start, end)| (start.saturating_sub(SECOND / 10)..=*end).contains(&shown))
    }

    /// The frame which was planned for a refresh between these two shown frames.
    fn find_late(&self, before: u64, frame: &Frame, normal: &[f32; STEPS]) -> Option<Late> {
        let half = u64::from(frame.refresh_us / 2);
        let missed = before + half..frame.shown.saturating_sub(half);
        let us = |ns: Option<u64>| ns.map(|ns| ns / 1000);
        let late = self
            .late_frames
            .iter()
            .find(|late| us(late.vblank).is_some_and(|vblank| missed.contains(&vblank)))?;

        let (draw, swap) = (us(late.draw)?, us(late.swap)?);
        let (planned, target) = (us(late.planned)?, us(late.target)?);
        let began = draw.max(us(late.update_end).unwrap_or(draw));
        let took = |from: u64, to: u64| to.saturating_sub(from) as f32;
        let ready = us(late.gpu);
        let by = ready.unwrap_or(swap).saturating_sub(target) as u32;
        if by == 0 && ready.is_some() {
            let reason = LateReason::Plan;
            return Some(Late { reason, by });
        }
        let (reason, _) = [
            (LateReason::Start, took(planned, draw)),
            (LateReason::Update, took(draw, began)),
            (LateReason::Cpu, took(began, swap) - normal[DRAWS] * 1000.),
            (
                LateReason::Gpu,
                ready.map_or(0., |ready| took(swap, ready) - normal[GPU] * 1000.),
            ),
        ]
        .into_iter()
        .max_by(|(_, a), (_, b)| a.total_cmp(b))?;
        Some(Late { reason, by })
    }

    fn was_interrupted(&self, from: u64, to: u64) -> bool {
        let i = self.interruptions.partition_point(|time| *time <= from);
        self.interruptions.get(i).is_some_and(|time| *time < to)
    }

    /// Whether frames shown until `time` can still get their osu! frame.
    fn osu_can_come(&self, time: u64) -> bool {
        // osu! writes a line each second, and keeps a frame back for a second at most.
        self.osu_until > 0
            && self.osu_until < time + 2 * SECOND
            && self.niri_until < time + 5 * SECOND
    }

    fn finish_seconds(&mut self, all: bool) {
        while let Some(first) = self.waiting.front() {
            let second = first.niri.shown_us / SECOND;
            let end = (second + 1) * SECOND;
            if !all && (self.niri_until < end || self.osu_can_come(end)) {
                return;
            }
            let count = self
                .waiting
                .iter()
                .take_while(|waiting| waiting.niri.shown_us < end)
                .count();
            let frames: Vec<_> = self.waiting.drain(..count).collect();
            let frames = frames
                .into_iter()
                .map(|waiting| {
                    let shown = waiting.niri.shown_us;
                    let osu = self.take_osu_frame(shown);
                    let missed = self.has_miss(shown);
                    // A new state starts in the update which reports it.
                    let update = osu.and_then(|osu| osu.update).map(|update| update / 1000);
                    // Without the focus, a map can go on, but osu! neither paces nor logs its frames.
                    let paced = self.in_map.is_empty() || osu.is_some();
                    let in_map = paced && self.is_in_map(update.unwrap_or(shown));
                    Frame {
                        missed,
                        in_map,
                        ..Frame::new(&waiting, osu.as_ref())
                    }
                })
                .collect();
            self.finish_second(second, frames);
        }
    }

    fn finish_second(&mut self, time: u64, mut frames: Vec<Frame>) {
        let longest_freeze = if self.is_osu() {
            LONGEST_FREEZE
        } else {
            LONGEST_FREEZE_OF_APPS
        };

        let mut last = self.last;
        for frame in &mut frames {
            let gap = last.map(|last| frame.shown - last.shown);
            match (gap, last) {
                (Some(gap), Some(last))
                    if gap < longest_freeze && !self.was_interrupted(last.shown, frame.shown) =>
                {
                    frame.gap = gap as u32;
                }
                _ => self.break_ended = frame.shown,
            }
            if frame.in_map && last.is_some_and(|last| !last.in_map) {
                self.break_ended = frame.shown;
            }
            frame.after_break = frame.shown < self.break_ended + SETTLE;
            last = Some(*frame);
        }

        // With VRR, the display follows the game, so its own rhythm is the refresh.
        let with_vrr = frames.iter().filter(|frame| frame.vrr && frame.gap > 0);
        let mut gaps: Vec<u32> = with_vrr.map(|frame| frame.gap).collect();
        gaps.sort_unstable();
        let rhythm = gaps.get(gaps.len() / 2).copied().unwrap_or(0);
        for frame in &mut frames {
            let mut unit = frame.refresh_us.max(1);
            if frame.vrr {
                unit = unit.max(rhythm);
            }
            frame.stay = ((frame.gap + unit / 2) / unit).clamp(1, u32::from(u16::MAX)) as u16;
        }
        // osu! wants a new frame for each refresh, so it is never at half the rate on purpose.
        let usual = if self.is_osu() {
            1
        } else {
            usual_stay(&frames, self.commit_rate)
        };

        let of_all = Typical::of(&frames, true);
        let ready_of_all = Typical::of(&frames, false);
        let normal = self
            .typical
            .steps()
            .or(of_all.steps())
            .or(ready_of_all.steps())
            .unwrap_or_default();

        let mut before = self.last;
        for frame in &mut frames {
            if frame.gap > 0 && frame.stay > usual {
                frame.lost = frame.stay - usual;
                let shown_before = before.map_or(0, |before| before.shown);
                frame.late = self.find_late(shown_before, frame, &normal);
                frame.cause = Some(self.find_cause(frame, &normal));
            }
            before = Some(*frame);
        }
        self.last = before;

        for frame in frames.iter_mut().filter(|frame| !frame.in_map) {
            frame.after_break = false;
        }
        self.frames.extend(&frames);
        let old = self.frames.len().saturating_sub(MAX_FRAMES);
        self.frames.drain(..old);

        let (frames, outside): (Vec<_>, Vec<_>) =
            frames.into_iter().partition(|frame| frame.in_map);
        if !outside.is_empty() {
            for frame in &outside {
                self.outside.add(frame);
            }
            let second = self.second_of(time, &outside, usual);
            self.outside_seconds.push(second);
        }
        if frames.is_empty() {
            return;
        }
        for frame in &frames {
            if !frame.after_break {
                self.spread.add(frame);
            }
            self.full_frames += u32::from(frame.full);
            *self.rates.entry(frame.refresh_us).or_default() += 1;
            self.summary.add(frame);
        }
        let second = self.second_of(time, &frames, usual);
        self.typical.merge(&second.typical);
        self.ready_typical.merge(&second.ready_typical);
        self.seconds.push(second);
    }

    /// Sums up the frames of a second.
    fn second_of(&self, time: u64, frames: &[Frame], usual: u16) -> Second {
        let mut second = Second {
            time,
            latency: Histogram::default(),
            ready_latency: Histogram::default(),
            typical: Typical::of(frames, true),
            ready_typical: Typical::of(frames, false),
            slowest: None,
            notable: Vec::new(),
            usual,
            composited: frames.iter().filter(|f| !f.direct_scanout).count() as u32,
            stutters: 0,
            longest_stay: 0,
            only_after_break: true,
            lost: Default::default(),
            load: None,
            clocks: self
                .clocks
                .iter()
                .find(|clocks| clocks.monotonic_us / SECOND == time)
                .cloned(),
        };
        let mut load = 0.;
        let mut full = 0;
        for frame in frames {
            if let Some(cause) = frame.cause {
                second.stutters += 1;
                second.longest_stay = second.longest_stay.max(frame.stay);
                second.only_after_break &= frame.after_break;
                second.lost[cause as usize] += u32::from(frame.lost);
                if second.notable.len() < MAX_NOTABLE {
                    second.notable.push(*frame);
                }
            }
            second.ready_latency.add(frame.latency_us(false));
            if frame.full {
                second.latency.add(frame.latency_us(true));
                let steps = frame.steps();
                load +=
                    steps[UPDATES].max(steps[DRAWS]).max(steps[GPU]) / frame.refresh().max(0.001);
                full += 1;
            }
            let slower = second.slowest.is_none_or(|slowest| {
                let latency = |frame: &Frame| (frame.full, frame.latency_us(frame.full));
                latency(&slowest) < latency(frame)
            });
            if slower {
                second.slowest = Some(*frame);
            }
        }
        if full > 0 {
            second.load = Some(load / full as f32);
        }
        second
    }

    /// Why the frame did not come in time for the VBlank before it.
    fn find_cause(&self, frame: &Frame, normal: &[f32; STEPS]) -> Cause {
        let refresh = frame.refresh_us;
        let steps = frame.steps();
        let long = u64::from(frame.gap) >= FREEZE && frame.stay >= 4;

        // niri takes what is ready when it starts, so many ms before the VBlank.
        let lead = ((normal[RENDERS] + normal[WAITS_FOR_SCREEN]) * 1000.) as u32;
        let ready = frame.starts[NIRI];
        if !frame.vrr && ready >= refresh + lead + refresh / 50 {
            let started = frame.starts[RENDERS];
            let queued = frame.starts[WAITS_FOR_SCREEN];
            return if started > refresh && queued > refresh {
                Cause::Display
            } else {
                Cause::Niri
            };
        }
        if long {
            return Cause::Freeze;
        }
        if !frame.full {
            return Cause::Game;
        }

        // What took nearly a refresh is too slow. Otherwise it is what took longer than normal.
        let refresh = refresh as f32 / 1000.;
        let cpu = steps[UPDATES].max(steps[DRAWS]);
        let cpu_extra = (steps[UPDATES] - normal[UPDATES]).max(steps[DRAWS] - normal[DRAWS]);
        let gpu_extra = steps[GPU] - normal[GPU];
        if cpu.max(steps[GPU]) > refresh * 0.9 {
            return if steps[GPU] >= cpu {
                Cause::Gpu
            } else {
                Cause::Cpu
            };
        }
        if cpu_extra.max(gpu_extra) > refresh * 0.1 {
            return if gpu_extra >= cpu_extra {
                Cause::Gpu
            } else {
                Cause::Cpu
            };
        }
        if frame.missed || frame.late.is_some() {
            return Cause::Missed;
        }
        Cause::Unknown
    }
}

fn result(name: &str, bad: bool, detail: String, hint: &str) -> Check {
    Check {
        section: "Measured while you played".to_owned(),
        status: if bad { "warn" } else { "ok" }.to_owned(),
        name: name.to_owned(),
        detail,
        hint: if bad { hint } else { "" }.to_owned(),
    }
}

fn is_osu(app: &str) -> bool {
    let app = app.to_ascii_lowercase();
    app.starts_with("osu!") || app == "osu" || app.starts_with("sh.ppy.osu")
}

/// For how many refreshes the frames stay when nothing is late.
///
/// A game at half the refresh rate is even when each frame stays for two refreshes. But if it
/// makes more frames than that, each of these refreshes shows an old frame although it should not.
fn usual_stay(frames: &[Frame], commit_rate: f32) -> u16 {
    let stays: Vec<(u16, u32)> = frames
        .iter()
        .filter(|frame| frame.gap > 0)
        .map(|frame| (frame.stay, frame.gap))
        .collect();
    let time: f32 = stays.iter().map(|(_, gap)| *gap as f32 / 1e6).sum();
    if stays.is_empty() || time <= 0. {
        return 1;
    }
    if commit_rate > stays.len() as f32 / time * 1.2 {
        return 1;
    }
    let share = |stay: u16| {
        let same = stays.iter().filter(|(other, _)| *other == stay).count();
        same as f32 / stays.len() as f32
    };
    let mode = (1..=8).max_by(|a, b| share(*a).total_cmp(&share(*b)));
    let mode = mode.unwrap_or(1);
    // Such as 24 fps at 60 Hz, which stays for 2 and 3 refreshes in turn.
    if mode > 1 && share(mode) + share(mode + 1) > 0.95 && share(mode + 1) > 0.35 {
        mode + 1
    } else if share(mode) > 0.5
        || mode > 1 && share(mode - 1) > 0.35 && share(mode) + share(mode - 1) > 0.95
    {
        mode
    } else {
        1
    }
}

#[cfg(test)]
#[path = "../examples/simulate.rs"]
mod simulate;

#[cfg(test)]
mod tests {
    use super::simulate::{Second as Story, Simulation, story};
    use super::*;
    use crate::{input, view};

    fn play(lines: &str) -> Session {
        let mut session = Session::default();
        for line in lines.lines() {
            session.add(input::parse(line).unwrap().unwrap());
        }
        session.finish();
        session
    }

    fn causes(session: &Session) -> Vec<(Cause, u32, u32)> {
        let causes = session.summary.sorted();
        causes
            .into_iter()
            .map(|(cause, summary)| (cause, summary.count, summary.lost))
            .collect()
    }

    #[test]
    fn finds_each_cause() {
        for refresh_us in [2778, 5556] {
            // The slow steps in the story are longer than each of these refreshes.
            let simulation = Simulation {
                refresh_us,
                ..Simulation::default()
            };
            for (second, cause) in [
                (Story::Freeze, Cause::Freeze),
                (Story::SlowGpu, Cause::Gpu),
                (Story::SlowCpu, Cause::Cpu),
                (Story::Niri, Cause::Niri),
                (Story::Display, Cause::Display),
                (Story::Missed, Cause::Missed),
            ] {
                let mut seconds = vec![Story::Good; 12];
                seconds[6] = second;
                let session = play(&simulation.run(&seconds));
                let found = causes(&session);
                assert_eq!(found.len(), 1, "{refresh_us} {cause:?}: {found:?}");
                assert_eq!(found[0].0, cause, "{refresh_us}");
                assert!(session.seconds[6].stutters > 0);
                // The last one can end in the next second.
                assert!(session.seconds[6].stutters + 1 >= session.summary.count);
                assert_eq!(session.missing, 0);
                assert!(session.full());
            }
        }
    }

    #[test]
    fn blames_the_settings_of_the_game_not_of_now() {
        let mut seconds = vec![Story::Good; 12];
        seconds[6] = Story::SlowCpu;
        let slow = "\"governor\":\"powersave\",\"energy_preference\":\"balance_power\"";
        let fast = "\"governor\":\"performance\",\"energy_preference\":\"performance\"";
        let recording = Simulation::default().run(&seconds);
        assert!(recording.contains(slow));
        let shown = |recording: &str, later: &str| {
            let mut session = play(recording);
            let clocks = recording
                .lines()
                .rfind(|line| line.contains(slow) || line.contains(fast));
            let clocks = clocks.unwrap().replace(slow, later).replace(fast, later);
            session.add(input::parse(&clocks).unwrap().unwrap());
            let view = view::View {
                session: &session,
                selection: None,
                zoomed: false,
                help: false,
                doctor: None,
                interactive: false,
                last_latency: None,
                width: 200,
                height: 100,
            };
            let lines = view.draw();
            let lines: Vec<_> = lines.iter().map(|line| line.render(200, false)).collect();
            lines.join("\n")
        };
        // gamemode sets the governor back when the game closes.
        let good = shown(&recording.replace(slow, fast), slow);
        assert!(!good.contains("clocks up slowly") && !good.contains("scaling_governor"));
        let bad = shown(&recording, fast);
        assert!(bad.contains("clocks up slowly") && bad.contains("scaling_governor"));

        // The clock can also drop with good settings, for example from heat.
        let mut second = 0;
        let mut dropped = String::new();
        for line in recording.replace(slow, fast).lines() {
            let clocks = line.starts_with("{\"clocks\"");
            second += u32::from(clocks);
            let slower = clocks && second == 7;
            let line = if slower {
                line.replace("5200", "2500")
            } else {
                line.to_owned()
            };
            dropped += &(line + "\n");
        }
        let dropped = shown(&dropped, slow);
        assert!(dropped.contains("it ran at 2,500 MHz"), "{dropped}");
        assert!(!dropped.contains("scaling_governor"));
    }

    /// The recording as an osu! writes it which tells neither late frames nor what it does.
    fn without_late_and_states(recording: &str) -> String {
        let mut old = String::new();
        for line in recording.lines() {
            let mut line = line.to_owned();
            if let Some(states) = line.find(",\"states\":") {
                line.replace_range(states.., "}");
                let late = line.find(",\"late\":").unwrap();
                line.replace_range(late..line.find(",\"presses\":").unwrap(), "");
            }
            old.push_str(&line);
            old.push('\n');
        }
        old
    }

    #[test]
    fn unshown_backup_frames_are_no_misses() {
        let mut seconds = vec![Story::Good; 12];
        seconds[6] = Story::Missed;
        let recording = without_late_and_states(&Simulation::default().run(&seconds));
        assert_eq!(causes(&play(&recording)), [(Cause::Missed, 1, 1)]);
        let session = play(&recording.replace("\"made\":1", "\"made\":2"));
        assert_eq!(causes(&session), [(Cause::Unknown, 1, 1)]);
    }

    #[test]
    fn tells_why_a_frame_missed_its_refresh() {
        let mut seconds = vec![Story::Good; 12];
        seconds[6] = Story::Missed;
        let recording = Simulation::default().run(&seconds);
        let missed = |recording: &str| {
            let session = play(recording);
            assert_eq!(causes(&session), [(Cause::Missed, 1, 1)]);
            let mut late = session.frames.iter().filter_map(|frame| frame.late);
            (late.next().unwrap(), late.next())
        };
        let (reason, by) = (LateReason::Gpu, 1000);
        assert_eq!(missed(&recording), (Late { reason, by }, None));

        // The same frame, but it started late, or was finished in time.
        let start = recording.find("\"late\":[{").unwrap();
        let field = |name: &str| {
            let start = start + recording[start..].find(name).unwrap() + name.len();
            let end = start + recording[start..].find([',', '}']).unwrap();
            let value: u64 = recording[start..end].parse().unwrap();
            (start..end, value)
        };
        let with = |name: &str, value: u64| {
            let mut changed = recording.clone();
            changed.replace_range(field(name).0, &value.to_string());
            changed
        };
        let planned = field("\"planned\":").1;
        let (late, _) = missed(&with("\"planned\":", planned - 3_000_000));
        assert_eq!(late.reason, LateReason::Start);
        let target = field("\"target\":").1;
        let (late, _) = missed(&with("\"target\":", target + 1_500_000));
        assert_eq!((late.reason, late.by), (LateReason::Plan, 0));
    }

    #[test]
    fn menus_count_apart() {
        let session = play(&Simulation::default().run(&story("menus")));
        // The last frame of the map is shown in the next second.
        assert_eq!(session.seconds.len(), 28);
        assert_eq!(session.seconds[27].ready_latency.count(), 1);
        assert_eq!(causes(&session), [(Cause::Missed, 2, 2)]);
        // Eight seconds with a freeze each.
        let freezes = session.outside.causes[Cause::Freeze as usize];
        assert_eq!((freezes.count, session.outside.count), (8, 8));
        assert!(session.typical.steps().is_some());

        // The chart has them in columns of their own. In a column with both, only the map counts.
        let candles = view::Candles::new(&session, 100);
        let outside = |candles: &view::Candles| {
            let outside = candles.list.iter().filter(|candle| candle.outside);
            outside.count()
        };
        assert_eq!((candles.list.len(), outside(&candles)), (35, 7));
        assert!(candles.frames(&session, 0, None).iter().all(|f| !f.in_map));
        let candles = view::Candles::new(&session, 20);
        assert_eq!((candles.seconds, outside(&candles)), (2, 3));
        assert!(candles.frames(&session, 2, None).iter().all(|f| f.in_map));
        assert_eq!(
            session.frames.iter().filter(|f| !f.in_map).count() as u32,
            session.outside.frames
        );

        // Autoplay goes on in the background.
        let mut played = vec![Story::Good; 10];
        played.extend([Story::Unfocused; 8]);
        played.extend([Story::Good; 10]);
        let session = play(&Simulation::default().run(&played));
        assert_eq!(session.summary.count, 0);
        assert!(session.seconds.len() <= 21);
        assert!(session.outside_seconds.len() >= 8 && session.outside.count > 0);

        assert_eq!(session.summary.composited, 0);
        let session = play(&Simulation::default().run(&[Story::Good, Story::Niri, Story::Menu]));
        assert_eq!(
            (session.summary.composited, session.outside.composited),
            (1, 0)
        );
        assert_eq!(session.seconds[1].composited, 1);

        let session = play(&Simulation::default().run(&[Story::Menu; 6]));
        assert_eq!((session.summary.frames, session.seconds.len()), (0, 0));
        assert_eq!(session.outside_seconds.len(), 6);
        assert!(session.outside.frames > 900);
        assert_eq!(session.presses.count(), 0);
    }

    #[test]
    fn finds_the_time_which_was_never_needed() {
        let mut left = Histogram::default();
        assert_eq!(left.spare(2), 0.);
        for (us, count) in [(700, 1), (900, 1), (1200, 1), (1650, 5000)] {
            for _ in 0..count {
                left.add(us);
            }
        }
        let spare = |outliers| (left.spare(outliers) * 100.).round();
        assert_eq!(
            (spare(0), spare(1), spare(2), spare(3)),
            (0., 20., 50., 95.)
        );
        // All frames are the same, so nothing is known about less time.
        let mut same = Histogram::default();
        (0..5000).for_each(|_| same.add(1650));
        assert_eq!(same.spare(3), 0.);
    }

    #[test]
    fn measures_instead_of_tips() {
        let recording = Simulation::default().run(&story("smooth"));
        let results = |recording: &str| {
            let results = play(recording).results().into_iter();
            let results = results.filter(|check| check.section != "System");
            results
                .map(|check| (check.name, check.status, check.detail))
                .collect::<Vec<_>>()
        };
        let good = results(&recording);
        let statuses: Vec<_> = good
            .iter()
            .map(|(name, status, _)| (&name[..], &status[..]))
            .collect();
        assert_eq!(
            statuses,
            [
                ("Compositor", "ok"),
                ("Sound", "ok"),
                ("Hit sounds", "ok"),
                ("Display", "tip")
            ]
        );

        // niri's count goes up by one in each of its lines.
        let missing = |every: usize| {
            let mut count = 0;
            let lines = recording.lines().map(|line| {
                count += usize::from(line.contains("\"headroom_us\""));
                let missed = format!("\"missed\":{},\"headroom_us\"", 7 + count / every);
                line.replace("\"headroom_us\"", &missed) + "\n"
            });
            results(&lines.collect::<String>())
        };
        let (name, status, detail) = &missing(usize::MAX)[1];
        assert_eq!((&name[..], &status[..]), ("niri timing", "ok"));
        assert!(detail.starts_with("it missed none"));
        assert_eq!(missing(1)[1].1, "warn");

        // The simulated doctor warns about the CPU clocks, which has to be fixed first.
        let mut session = play(&recording);
        session.niri_missed = 100;
        let hint = |session: &Session| session.check_niri_time().unwrap().hint;
        session
            .last_niri_missed
            .insert(session.output.name.clone(), 100);
        assert!(hint(&session).ends_with("first: CPU clocks"));
        session.checks[0].name = "USB audio".to_owned();
        assert!(hint(&session).contains("max-render-time-headroom 1.3"));

        // Two minutes with one frame which had less time left than the others.
        session.niri_missed = 0;
        session.summary.time = 121_000_000;
        session.spread.left = Histogram::default();
        session.spread.left.add(700);
        (0..5000).for_each(|_| session.spread.left.add(1200));
        assert!(hint(&session).contains("max-render-time-headroom 0.3"));
        session.on_battery = true;
        assert_eq!(hint(&session), "");

        let late = recording.replace("\"start\":180000", "\"start\":12000000");
        let (_, status, detail) = &results(&late)[2];
        assert_eq!(status, "warn");
        assert!(detail.contains("soft-hitnormal") && !detail.contains("soft-hitwhistle"));

        let composited = recording.replace("\"direct_scanout\":true", "\"direct_scanout\":false");
        assert_eq!(results(&composited)[0].1, "warn");

        let sound = play(&recording).sound().unwrap();
        assert_eq!(((sound.left * 100.).round(), sound.ran_out), (85., 0));
        // It ran out two times.
        let crackles = recording.replacen("\"restarted\":false", "\"restarted\":true", 3);
        let crackles = crackles.replacen("\"restarted\":true", "\"restarted\":false", 1);
        assert_eq!(play(&crackles).sound().unwrap().ran_out, 2);
        let crackles = recording.replace("\"restarted\":false", "\"cuts\":15");
        let (_, status, detail) = &results(&crackles)[1];
        assert_eq!(status, "warn");
        assert!(detail.contains("cut out at least "), "{detail}");
        assert_eq!(results(&crackles)[1].1, "warn");

        // osu! does not measure them without its log.
        let simulation = Simulation {
            log: false,
            ..Simulation::default()
        };
        assert_eq!(results(&simulation.run(&story("smooth")))[2].1, "tip");
    }

    #[test]
    fn a_smooth_session_has_no_stutter() {
        for refresh_us in [2778, 4167, 5556, 6944, 16667] {
            let simulation = Simulation {
                refresh_us,
                ..Simulation::default()
            };
            let session = play(&simulation.run(&story("smooth")));
            assert_eq!(session.summary.lost, 0);
            assert_eq!(session.seconds.len(), 60);
            // As simulated: 1.95 ms of osu!, and 0.7 + 1.12 ms until the VBlank.
            let latency = session.typical_latency().unwrap();
            assert!((3.7..3.9).contains(&latency), "{latency}");
        }
    }

    #[test]
    fn tells_when_the_gpu_sleeps_between_frames() {
        let mut session = play(&Simulation::default().run(&story("smooth")));
        let mut sample = |asleep: Option<bool>, times: usize| {
            for _ in 0..times {
                session.add(Input::Clocks(Clocks {
                    gpu_asleep: asleep,
                    ..Clocks::default()
                }));
            }
            session.gpu_sleeps()
        };
        assert!(!sample(None, 40));
        assert!(!sample(Some(false), 40));
        // Such as while a map loads.
        assert!(!sample(Some(true), 2));
        assert!(!sample(Some(false), 10));
        assert!(sample(Some(true), 3));
        // After the user turned it off.
        assert!(!sample(Some(false), 30));
    }

    #[test]
    fn a_constant_problem_is_not_the_usual() {
        let session = play(&Simulation::default().run(&story("overloaded")));
        let found = causes(&session);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].0, Cause::Gpu);
        let share = session.summary.lost as f32 / session.summary.refreshes as f32;
        assert!(share > 0.45, "{share}");
    }

    #[test]
    fn half_the_rate_is_even_for_a_limited_game() {
        let simulation = Simulation {
            app: "game",
            half_rate: true,
            log: false,
            ..Simulation::default()
        };
        let mut session = Session::new(Some("game".to_owned()));
        for line in simulation.run(&story("smooth")).lines() {
            session.add(input::parse(line).unwrap().unwrap());
        }
        session.finish();
        assert_eq!(session.summary.lost, 0);
        assert_eq!(session.seconds[5].usual, 2);
    }

    #[test]
    fn without_the_log_the_game_is_slow() {
        let simulation = Simulation {
            log: false,
            ..Simulation::default()
        };
        let session =
            play(&simulation.run(&[Story::Good, Story::Good, Story::Good, Story::SlowGpu]));
        assert!(!session.full());
        assert_eq!(causes(&session)[0].0, Cause::Game);
    }

    #[test]
    fn breaks_are_no_stutter() {
        let mut seconds = vec![Story::Good; 10];
        seconds[4] = Story::Away;
        seconds[5] = Story::Away;
        // Right after the break, so it is counted apart.
        seconds[6] = Story::Freeze;
        let session = play(&Simulation::default().run(&seconds));
        assert_eq!(session.summary.lost, 0);
        assert_eq!(session.summary.lost_after_break, 23);
        assert_eq!(session.seconds.len(), 8);
        assert_eq!(session.missing, 0);
    }

    #[test]
    fn counts_missing_frames() {
        let recording = Simulation::default().run(&story("smooth"));
        // Loses a line of niri, which is not a freeze.
        let mut niri_lines = 0;
        let lines: Vec<&str> = recording
            .lines()
            .filter(|line| {
                niri_lines += u32::from(line.starts_with("{\"HDMI"));
                !(line.starts_with("{\"HDMI") && niri_lines == 20)
            })
            .collect();
        let session = play(&lines.join("\n"));
        assert_eq!(session.missing, 180);
        assert_eq!(session.summary.lost, 0);
    }

    #[test]
    fn old_seconds_keep_their_notable_frames() {
        let mut seconds = vec![Story::Good; 10];
        seconds[4] = Story::SlowGpu;
        let mut session = play(&Simulation::default().run(&seconds));
        let first = session.seconds[0].time;
        let frames = |session: &Session, from: u64| view::frames_of(session, first + from, 2);
        assert_eq!(frames(&session, 0).len(), 359);

        // As when the session gets too long, up to the middle of second 6.
        session.frames.drain(..1100);
        assert_eq!(frames(&session, 0).len(), 2);
        let late = frames(&session, 4);
        assert!((MAX_NOTABLE..=MAX_NOTABLE + 2).contains(&late.len()));
        assert!(late.iter().any(|frame| frame.lost > 0));
        assert_eq!(frames(&session, 8).len(), 360);
    }

    #[test]
    fn a_log_from_before_a_reboot_hides_nothing() {
        let recording = Simulation::default().run(&story("smooth"));
        let old = r#"{"time":9000000000000000,"made":0,"discarded":0,"dropped":0,"frames":[],"late":[],"presses":[],"states":[{"since":9000000000000000,"state":"menu"}],"sounds":[]}"#;
        let session = play(&format!("{old}\n{recording}"));
        assert_eq!(session.seconds.len(), play(&recording).seconds.len());
        assert!(!session.seconds.is_empty());
    }

    /// Twelve good seconds of a game which goes from one output to the other and back.
    fn play_on_two_outputs(names: [&str; 2], refreshes: [u64; 2]) -> (Session, usize) {
        const START: u64 = 1000 * SECOND;
        let first = START + 4 * SECOND + SECOND / 2;
        let second = START + 8 * SECOND + SECOND / 2;
        // Which output shows the game at this time.
        let at = |time: u64| usize::from((first..second).contains(&time));
        let runs = refreshes.map(|refresh_us| {
            let simulation = Simulation {
                refresh_us,
                ..Simulation::default()
            };
            let recording = simulation.run(&[Story::Good; 12]);
            let lines = recording.lines().map(|line| input::parse(line).unwrap());
            lines.map(Option::unwrap).collect::<Vec<_>>()
        });
        let [a, b] = runs;
        let mut shown = 0;
        let mut session = Session::default();
        for (a, b) in a.into_iter().zip(b) {
            session.add(match (a, b) {
                (Input::Niri(a), Input::Niri(b)) => {
                    let outputs = [a, b].into_iter().enumerate().map(|(i, mut outputs)| {
                        let (_, mut output) = outputs.pop_first().unwrap();
                        output.recent_frames.retain(|frame| at(frame.shown_us) == i);
                        // niri counts the frames of each output.
                        for frame in output.recent_frames.iter_mut() {
                            if i == 0 && frame.shown_us >= second {
                                frame.number -= (second - first) / refreshes[0];
                            }
                        }
                        shown += output.recent_frames.len();
                        (names[i].to_owned(), output)
                    });
                    Input::Niri(outputs.collect())
                }
                (Input::Osu(mut a), Input::Osu(b)) => {
                    let on = |frame: &OsuFrame| at(frame.shown.unwrap() / 1000);
                    a.frames.retain(|frame| on(frame) == 0);
                    a.frames
                        .extend(b.frames.iter().filter(|frame| on(frame) == 1));
                    Input::Osu(a)
                }
                (a, _) => a,
            });
        }
        session.finish();
        (session, shown)
    }

    #[test]
    fn follows_the_game_to_another_output() {
        for names in [["DP-1", "DP-2"], ["DP-2", "DP-1"]] {
            for refreshes in [[5556, 16667], [16667, 5556], [6944, 6060]] {
                let (session, shown) = play_on_two_outputs(names, refreshes);
                let about = format!("{names:?} {refreshes:?}");
                assert_eq!(session.summary.frames as usize, shown, "{about}");
                assert_eq!(session.output.name, names[0], "{about}");
                let lost = (session.summary.lost, session.summary.lost_after_break);
                assert_eq!(lost, (0, 0), "{about}");
                assert!(session.missing <= 1, "{about}: {}", session.missing);
                let rates: Vec<u64> = session.rates.keys().map(|rate| (*rate).into()).collect();
                let mut both = refreshes.to_vec();
                both.sort_unstable();
                assert_eq!(rates, both, "{about}");
            }
        }
    }

    #[test]
    fn the_other_output_changes_nothing() {
        let recording = Simulation::default().run(&story("mixed"));
        let alone = play(&recording);
        let mut session = Session::default();
        for line in recording.lines() {
            let mut line = input::parse(line).unwrap().unwrap();
            if let Input::Niri(outputs) = &mut line {
                let mut other = outputs["HDMI-A-2"].clone();
                other.refresh_interval_us = Some(16_667);
                for frame in &mut other.recent_frames {
                    (frame.window_id, frame.ready_us) = (None, None);
                }
                outputs.insert("DP-1".to_owned(), other.clone());
                outputs.insert("HDMI-A-3".to_owned(), other);
            }
            session.add(line);
        }
        session.finish();
        assert_eq!(session.output.name, "HDMI-A-2");
        assert_eq!(session.summary.frames, alone.summary.frames);
        assert_eq!(causes(&session), causes(&alone));
        assert_eq!((session.missing, session.rates.len()), (0, 1));
    }

    #[test]
    fn a_new_window_starts_again() {
        let first = Simulation::default().run(&story("smooth"));
        let second = first.replace("\"window_id\":1,", "\"window_id\":9,");
        let second = second.replace("{\"id\":1,", "{\"id\":9,");
        // Three minutes later, without a log.
        let mut session = Session::default();
        for line in first.lines() {
            session.add(input::parse(line).unwrap().unwrap());
        }
        for line in second.lines() {
            let Some(mut later) = input::parse(line).unwrap() else {
                continue;
            };
            if matches!(later, Input::Osu(_) | Input::OsuHeader) {
                continue;
            }
            if let Input::Niri(outputs) = &mut later {
                for output in outputs.values_mut() {
                    output.monotonic_us += 180 * SECOND;
                    for frame in &mut output.recent_frames {
                        frame.shown_us += 180 * SECOND;
                        frame.started_us += 180 * SECOND;
                        frame.queued_us += 180 * SECOND;
                        frame.ready_us = frame.ready_us.map(|ready| ready + 180 * SECOND);
                    }
                }
            }
            session.add(later);
        }
        session.finish();
        assert_eq!((session.seconds.len(), session.outside.frames), (60, 0));
        let ended = session.ended.unwrap();
        assert_eq!(ended.seconds.len(), 60);
        assert!(ended.full());
    }
}
