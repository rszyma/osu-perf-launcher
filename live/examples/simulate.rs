//! Prints a recording of a made-up session, to try the panel without a game:
//! `cargo run --example simulate -- mixed | cargo run`

use std::fmt::Write;

/// What happens in a second.
#[derive(Clone, Copy, PartialEq)]
pub enum Second {
    Good,
    /// Another window has the focus.
    Away,
    /// Another window has the focus, but the game is still on the screen, in a map with autoplay. It
    /// draws fewer frames and does not log them.
    Unfocused,
    SlowGpu,
    SlowCpu,
    Freeze,
    /// The display shows one frame a refresh late.
    Display,
    /// One frame misses its refresh by a bit, so a newer one replaces it.
    Missed,
    /// niri renders too long once.
    Niri,
    /// Not in a map, with a freeze.
    Menu,
    /// The GPU takes longer than a refresh for each frame.
    Overloaded,
}

pub struct Simulation {
    pub refresh_us: u64,
    /// Whether osu! writes its log.
    pub log: bool,
    pub app: &'static str,
    /// Whether the app draws only each second refresh.
    pub half_rate: bool,
}

impl Default for Simulation {
    fn default() -> Self {
        Self {
            refresh_us: 5556,
            log: true,
            app: "osu!",
            half_rate: false,
        }
    }
}

struct Random(u64);

impl Random {
    /// A number from 0 to `max`.
    fn up_to(&mut self, max: u64) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0 % (max + 1)
    }
}

impl Simulation {
    /// The lines of the recording.
    pub fn run(&self, seconds: &[Second]) -> String {
        const START: u64 = 1_000_000_000;
        const BUDGET: u64 = 1120;
        let refresh = self.refresh_us;
        let mut random = Random(0x9e37_79b9_7f4a_7c15);
        let mut out = String::new();
        if self.log {
            out.push_str("{\"version\":1,\"pid\":7,\"unit\":\"ns\",\"monotonic\":1,\"unix\":1}\n");
        }

        let mut number = 0;
        let mut commits = 0;
        let mut vblank = START;
        // The time until which the GPU and the update thread are busy.
        let mut busy = 0;
        for (i, second) in seconds.iter().enumerate() {
            let end = START + (i as u64 + 1) * 1_000_000;
            let mut niri = String::new();
            let mut osu = String::new();
            let mut presses = String::new();
            let mut late = String::new();
            let mut in_second = 0;
            while vblank + refresh < end {
                vblank += refresh;
                in_second += 1;
                let start = vblank - BUDGET;
                let queued = start + 100 + random.up_to(20);
                if *second == Second::Away {
                    if in_second % 30 == 0 {
                        frame(
                            &mut niri,
                            &mut number,
                            2,
                            Some(start - 500),
                            start,
                            queued,
                            vblank,
                        );
                    }
                    continue;
                }
                let unfocused = *second == Second::Unfocused;
                if (self.half_rate || unfocused) && in_second % 2 == 0 {
                    continue;
                }
                let freezes = matches!(second, Second::Freeze | Second::Menu);
                if freezes && (60..83).contains(&in_second) {
                    continue;
                }
                if *second == Second::Missed && in_second == 90 {
                    // The GPU took 1 ms longer.
                    let (target, swap) = (start - 700, start - 2300);
                    let _ = write!(
                        late,
                        "{{\"update\":{0},\"update_end\":{1},\"draw\":{0},\"swap\":{2},\"gpu\":{3},\"planned\":{0},\"target\":{4},\"vblank\":{5}}}",
                        (target - 1950) * 1000,
                        (target - 1840) * 1000,
                        swap * 1000,
                        (swap + 2600) * 1000,
                        target * 1000,
                        vblank * 1000,
                    );
                    continue;
                }

                let (mut update, mut draw, mut gpu) = (
                    100 + random.up_to(30),
                    130 + random.up_to(40),
                    1500 + random.up_to(200),
                );
                match second {
                    Second::SlowGpu if in_second % 12 == 0 => gpu = 6000 + random.up_to(500),
                    Second::SlowCpu if in_second % 40 == 0 => update = 4200,
                    Second::Overloaded => gpu = 6900 + random.up_to(900),
                    _ => {}
                }
                draw += update / 50;
                // The pacer starts the frame so that it is normally ready a bit before niri.
                let planned = start - 700 - 1950;
                let started = planned.max(busy);
                let swap = started + update + 20 + draw;
                let ready = swap + gpu;
                busy = if *second == Second::Overloaded {
                    ready - 300
                } else {
                    0
                };
                commits += 1;
                let (mut start, mut queued, mut shown) = (start, queued, vblank);
                while ready > start {
                    start += refresh;
                    queued += refresh;
                    shown += refresh;
                }
                match second {
                    Second::Niri if in_second == 90 => {
                        // Rendered too long, so it shows at the next VBlank.
                        queued = start + 3400;
                        shown += refresh;
                    }
                    Second::Display if in_second == 90 => shown += refresh,
                    _ => {}
                }
                if shown > vblank {
                    // The old frame stays, so the next refresh is this frame's.
                    in_second += (shown - vblank) / refresh;
                    vblank = shown;
                }
                frame(&mut niri, &mut number, 1, Some(ready), start, queued, shown);
                if unfocused {
                    continue;
                }
                let _ = write!(
                    osu,
                    "{{\"update\":{},\"update_end\":{},\"draw\":{},\"swap\":{},\"gpu\":{},\"shown\":{},\"primary\":true}},",
                    started * 1000,
                    (started + update) * 1000,
                    (started + 10) * 1000,
                    swap * 1000,
                    ready * 1000,
                    shown * 1000,
                );
                if in_second % 45 == 0 {
                    let arrived = started - 1000 - random.up_to(250);
                    let _ = write!(
                        presses,
                        "{{\"arrived\":{},\"update\":{}}},",
                        arrived * 1000,
                        started * 1000
                    );
                }
            }

            let away = *second == Second::Away;
            let focused = !away && *second != Second::Unfocused;
            let (window, app) = if focused { (1, self.app) } else { (2, "foot") };
            let _ = writeln!(
                out,
                "{{\"HDMI-A-2\":{{\"adaptive\":true,\"refresh_interval_us\":{refresh},\"vrr\":false,\"vrr_fixed\":false,\"budget_us\":{BUDGET},\"headroom_us\":800,\"recent_frames\":[{}],\"content_commits\":{commits},\"focused_window\":{{\"id\":{window},\"app_id\":\"{app}\"}},\"monotonic_us\":{end},\"unix_us\":{}}}}}",
                niri.trim_end_matches(','),
                1_798_000_000_000_000 + end,
            );
            if !away {
                let gpu = if *second == Second::SlowGpu {
                    800
                } else {
                    2700
                };
                let temperature = if *second == Second::SlowCpu { 94 } else { 72 };
                let _ = writeln!(
                    out,
                    "{{\"clocks\":{{\"monotonic_us\":{},\"cpu_mhz\":5200,\"cpu_driver\":\"amd-pstate-epp\",\"governor\":\"powersave\",\"energy_preference\":\"balance_power\",\"gpu_mhz\":{gpu},\"gpu_memory_mhz\":2400,\"cpu_temperature\":{temperature},\"gpu_temperature\":61,\"gpu_level\":\"auto\",\"click_delay_ms\":1.0,\"sound\":{{\"card\":1,\"device\":0,\"shared\":false,\"rate\":48000,\"period\":64,\"buffer\":128,\"left\":41,\"restarted\":false}}}}}}",
                    end - 400_000
                );
            }
            if self.log && !away {
                let missed = *second == Second::Missed;
                let state = if *second == Second::Menu {
                    "menu"
                } else {
                    "playing"
                };
                let made = in_second * if missed { 1 } else { 2 };
                let discarded = u32::from(missed);
                // In nanoseconds, like the times.
                let sounds = if i == 0 {
                    "{\"name\":\"Gameplay/soft-hitnormal\",\"silence\":0,\"start\":180000},{\"name\":\"Gameplay/soft-hitwhistle\",\"silence\":900000,\"start\":9500000}"
                } else {
                    ""
                };
                let _ = writeln!(
                    out,
                    "{{\"time\":{},\"made\":{made},\"discarded\":{discarded},\"dropped\":0,\"frames\":[{}],\"late\":[{late}],\"presses\":[{}],\"states\":[{{\"since\":{},\"state\":\"{state}\"}}],\"sounds\":[{sounds}]}}",
                    (end + 300_000) * 1000,
                    osu.trim_end_matches(','),
                    presses.trim_end_matches(','),
                    (end - 1_000_000) * 1000,
                );
            }
        }
        out.push_str("[{\"section\":\"System\",\"status\":\"warn\",\"name\":\"CPU clocks\",\"detail\":\"\",\"hint\":\"while osu runs: echo performance | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor\"},{\"section\":\"System\",\"status\":\"info\",\"name\":\"GPU clocks\",\"detail\":\"\",\"hint\":\"while osu runs: echo high | sudo tee /sys/class/drm/card1/device/power_dpm_force_performance_level\"},{\"section\":\"Not checked here\",\"status\":\"tip\",\"name\":\"Compositor\",\"detail\":\"\",\"hint\":\"\"},{\"section\":\"Not checked here\",\"status\":\"tip\",\"name\":\"Hit sounds\",\"detail\":\"\",\"hint\":\"\"},{\"section\":\"Not checked here\",\"status\":\"tip\",\"name\":\"Display\",\"detail\":\"\",\"hint\":\"\"}]\n");
        out
    }
}

fn frame(
    out: &mut String,
    number: &mut u64,
    window: u64,
    ready: Option<u64>,
    started: u64,
    queued: u64,
    shown: u64,
) {
    *number += 1;
    // A long render draws the screen, instead of only passing on the buffer.
    let direct = queued < started + 1000;
    let ready = ready.map_or("null".to_owned(), |ready| ready.to_string());
    let _ = write!(
        out,
        "{{\"number\":{number},\"window_id\":{window},\"ready_us\":{ready},\"started_us\":{started},\"queued_us\":{queued},\"shown_us\":{shown},\"delayed\":true,\"direct_scanout\":{direct}}},"
    );
}

/// A session with this story.
pub fn story(name: &str) -> Vec<Second> {
    use Second::*;
    let good = |n: usize| vec![Good; n];
    match name {
        "smooth" => good(60),
        "overloaded" => vec![Overloaded; 60],
        // More than two hours, longer than the panel keeps each frame.
        "long" => story("mixed").repeat(60),
        "menus" => [
            vec![Menu; 5],
            good(20),
            vec![Missed; 2],
            good(5),
            vec![Menu; 3],
        ]
        .concat(),
        "autoplay" => [good(20), vec![Unfocused; 10], good(20)].concat(),
        "freeze" => [good(20), vec![Freeze], good(20)].concat(),
        _ => [
            good(40),
            vec![Away; 12],
            good(15),
            vec![SlowGpu; 6],
            good(10),
            vec![Niri],
            good(12),
            vec![SlowCpu; 2],
            good(8),
            vec![Freeze],
            good(9),
            vec![Display],
            good(14),
            vec![Away; 3],
        ]
        .concat(),
    }
}

#[allow(dead_code)]
fn main() {
    let name = std::env::args().nth(1).unwrap_or_default();
    print!("{}", Simulation::default().run(&story(&name)));
}
