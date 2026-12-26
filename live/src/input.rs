//! The lines of the sources: niri's `msg --json render-times`, the frame log of osu-framework
//! (OSU_FRAMEWORK_FRAME_LOG), the doctor's checks and our own samples of the clocks.
//!
//! A recording is these lines as they came, so each line tells by itself what it is.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

#[derive(Debug)]
pub enum Input {
    Niri(BTreeMap<String, NiriOutput>),
    /// osu! started a new log.
    OsuHeader,
    Osu(OsuLine),
    Clocks(Clocks),
    Doctor(Vec<Check>),
}

/// What niri reports about an output. See `OutputRenderTimes` in niri-ipc.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct NiriOutput {
    pub adaptive: bool,
    pub refresh_interval_us: Option<u64>,
    pub vrr: bool,
    pub vrr_fixed: bool,
    pub budget_us: Option<u64>,
    pub headroom_us: u64,
    /// How many refreshes niri missed since it started, although it had a frame for them.
    pub missed: Option<u64>,
    pub recent_frames: Vec<NiriFrame>,
    pub content_commits: u64,
    pub focused_window: Option<Window>,
    pub monotonic_us: u64,
    pub unix_us: u64,
}

#[derive(Debug, Clone, Copy, Deserialize)]
pub struct NiriFrame {
    pub number: u64,
    pub window_id: Option<u64>,
    pub ready_us: Option<u64>,
    pub started_us: u64,
    pub queued_us: u64,
    pub shown_us: u64,
    pub direct_scanout: bool,
}

#[derive(Debug, Clone, Deserialize)]
pub struct Window {
    pub id: u64,
    pub app_id: Option<String>,
}

/// About a second of osu!'s frames. All times are in nanoseconds of CLOCK_MONOTONIC.
#[derive(Debug, Clone, Deserialize)]
pub struct OsuLine {
    pub time: u64,
    #[serde(default)]
    pub made: u32,
    /// Frames which were never shown, as a newer one replaced them.
    #[serde(default)]
    pub discarded: u32,
    #[serde(default)]
    pub dropped: u32,
    pub frames: Vec<OsuFrame>,
    pub presses: Vec<Press>,
    /// The frames planned to be shown which never were. Older versions of osu! do not tell.
    pub late: Option<Vec<LateFrame>>,
    /// The first one is what the game did when the line started.
    #[serde(default)]
    pub states: Vec<GameState>,
    #[serde(default)]
    pub sounds: Vec<Sound>,
}

#[derive(Debug, Clone, Copy, Deserialize)]
pub struct LateFrame {
    pub update_end: Option<u64>,
    pub draw: Option<u64>,
    pub swap: Option<u64>,
    pub gpu: Option<u64>,
    /// When the draw thread was to start.
    pub planned: Option<u64>,
    /// When the GPU was to be finished.
    pub target: Option<u64>,
    /// When the frame was to be shown.
    pub vblank: Option<u64>,
}

/// What the game does, since a time.
/// A sample which osu! played for the first time. Both are durations.
#[derive(Debug, Clone, Deserialize)]
pub struct Sound {
    pub name: String,
    /// How long it is silent at its start.
    pub silence: u64,
    /// How long until it is loud.
    pub start: u64,
}

#[derive(Debug, Clone, Deserialize)]
pub struct GameState {
    pub since: u64,
    pub state: String,
}

#[derive(Debug, Clone, Copy, Deserialize)]
pub struct OsuFrame {
    pub update: Option<u64>,
    pub update_end: Option<u64>,
    pub draw: Option<u64>,
    pub swap: Option<u64>,
    pub gpu: Option<u64>,
    pub shown: Option<u64>,
}

#[derive(Debug, Clone, Copy, Deserialize)]
pub struct Press {
    pub arrived: Option<u64>,
    pub update: Option<u64>,
}

/// The clocks and what controls them, at one moment while the game plays.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Clocks {
    pub monotonic_us: u64,
    /// The clock of the CPUs which run osu!'s Update and Draw threads.
    pub cpu_mhz: Option<u32>,
    pub cpu_driver: Option<String>,
    pub governor: Option<String>,
    pub energy_preference: Option<String>,
    pub gpu_mhz: Option<u32>,
    /// Whether an AMD GPU slept at this moment (GFXOFF).
    pub gpu_asleep: Option<bool>,
    /// The PCI name of the GPU.
    pub gpu_device: Option<String>,
    /// The clock of the GPU's memory.
    pub gpu_memory_mhz: Option<u32>,
    /// In °C.
    pub cpu_temperature: Option<u32>,
    pub gpu_temperature: Option<u32>,
    /// None without a battery.
    pub on_battery: Option<bool>,
    /// amdgpu's power_dpm_force_performance_level.
    pub gpu_level: Option<String>,
    /// OSU_FRAMEWORK_KEY_DELAY of the game, in milliseconds.
    pub click_delay_ms: Option<f32>,
    pub sound: Option<SoundBuffer>,
}

/// The buffer of the sound card, from which it plays. Counts in samples per channel.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct SoundBuffer {
    pub card: u32,
    pub device: u32,
    /// Whether the sound server has the card, not osu!.
    pub shared: bool,
    pub rate: u32,
    pub period: u32,
    pub buffer: u32,
    /// The least that was left in it since the sample before.
    pub left: i64,
    /// How often the sound started again since then, normally because nothing was left. It can be more
    /// often, as this is only looked up some times per second.
    pub cuts: u32,
    /// Whether it did, in recordings from before they were counted.
    pub restarted: bool,
}

impl SoundBuffer {
    pub fn ms(&self, samples: i64) -> f32 {
        samples as f32 * 1000. / self.rate.max(1) as f32
    }

    pub fn ran_out(&self) -> bool {
        self.cut_outs() > 0
    }

    /// How often the sound cut out, at least.
    pub fn cut_outs(&self) -> u32 {
        self.cuts.max(u32::from(self.restarted || self.left <= 0))
    }
}

#[derive(Serialize, Deserialize)]
struct ClocksLine {
    clocks: Clocks,
}

impl Clocks {
    pub fn to_line(&self) -> String {
        let clocks = self.clone();
        serde_json::to_string(&ClocksLine { clocks }).unwrap_or_default()
    }
}

/// A check of `osu-perf-doctor --json`.
#[derive(Debug, Clone, Deserialize)]
pub struct Check {
    #[serde(default)]
    pub section: String,
    pub status: String,
    pub name: String,
    #[serde(default)]
    pub detail: String,
    #[serde(default)]
    pub hint: String,
}

/// Parses a line. Skips what comes before the JSON, such as the time from `ts`.
pub fn parse(line: &str) -> Result<Option<Input>, serde_json::Error> {
    let Some(start) = line.find(['{', '[']) else {
        return Ok(None);
    };
    let json = line[start..].trim_end();
    let input = if json.starts_with('[') {
        Input::Doctor(serde_json::from_str(json)?)
    } else if json.starts_with("{\"version\":") {
        Input::OsuHeader
    } else if json.starts_with("{\"time\":") {
        Input::Osu(serde_json::from_str(json)?)
    } else if json.starts_with("{\"clocks\":") {
        Input::Clocks(serde_json::from_str::<ClocksLine>(json)?.clocks)
    } else {
        Input::Niri(serde_json::from_str(json)?)
    };
    Ok(Some(input))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tells_the_lines_apart() {
        let niri = r#"Dec 23 21:11:07 {"DP-1":{"adaptive":true,"refresh_interval_us":5556,"unknown":[1],"recent_frames":[{"number":1,"window_id":2,"ready_us":null,"started_us":3,"queued_us":4,"shown_us":5,"delayed":true,"direct_scanout":false}],"focused_window":{"id":2,"app_id":"osu!"}}}"#;
        let Ok(Some(Input::Niri(outputs))) = parse(niri) else {
            panic!("not niri");
        };
        assert_eq!(outputs["DP-1"].recent_frames[0].shown_us, 5);

        let header = r#"{"version":1,"pid":7,"unit":"ns","monotonic":1,"unix":2}"#;
        assert!(matches!(parse(header), Ok(Some(Input::OsuHeader))));
        let osu = r#"{"time":9,"made":2,"discarded":1,"dropped":0,"frames":[{"update":1,"update_end":2,"draw":3,"swap":4,"gpu":null,"shown":5,"primary":null}],"presses":[{"arrived":1,"update":2}]}"#;
        assert!(matches!(parse(osu), Ok(Some(Input::Osu(line))) if line.frames[0].gpu.is_none()));

        let clocks = Clocks {
            gpu_mhz: Some(800),
            ..Clocks::default()
        };
        assert!(
            matches!(parse(&clocks.to_line()), Ok(Some(Input::Clocks(parsed))) if parsed == clocks)
        );
        let doctor =
            r#"[{"section":"System","status":"warn","name":"GPU clocks","detail":"x","hint":"y"}]"#;
        assert!(
            matches!(parse(doctor), Ok(Some(Input::Doctor(checks))) if checks[0].status == "warn")
        );

        assert!(matches!(parse(""), Ok(None)));
        assert!(parse("{\"time\":1").is_err());
    }
}
