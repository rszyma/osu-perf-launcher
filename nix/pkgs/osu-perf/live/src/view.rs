//! Draws the panel.

use crate::input::{Check, Clocks};
use crate::session::{
    Cause, CauseSummary, DRAWS, Frame, GPU, Histogram, LateReason, NIRI, RENDERS, STEPS, Second,
    Session, Summary, UPDATES, WAITS_FOR_NIRI, WAITS_FOR_SCREEN,
};
use crate::text::{self, BLOCK, BOLD, Color, DIM, Line, PLAIN, Style, color};

/// Where the charts start.
const LEFT: usize = 14;
/// The labels to the right of the strips.
const LABELS: usize = 57;
const ROWS: usize = 8;
const WATERFALL: usize = 24;
/// Where the waterfall starts.
const WATERFALL_LEFT: usize = 51;
/// How many columns the steps of all frames have at most.
const SUMMARY: usize = 50;
/// How many columns the zoomed chart has.
const ZOOM_COLUMNS: usize = 60;

const STEP_NAMES: [&str; STEPS] = [
    "updates",
    "waits to draw",
    "CPU prepares",
    "GPU draws",
    "frame waits",
    "renders",
    "waits for screen",
];
const IS_WORK: [bool; STEPS] = [true, false, true, true, false, true, false];

const CPU_TIP: &str =
    "echo performance | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor";
const GPU_TIP: &str =
    "echo high | sudo tee /sys/class/drm/card*/device/power_dpm_force_performance_level";
const WATCH_TIP: &str = "to see what the kernel did: osu-perf doctor --watch";

#[derive(Debug, Clone, Copy)]
pub struct Selection {
    /// A second of the selected candle.
    pub second: u64,
    pub frame: Frame,
}

/// The doctor's results, in place of the panel.
#[derive(Debug, Clone, Copy)]
pub struct DoctorPage {
    /// The first line shown of `View::doctor_lines`.
    pub first: usize,
    pub live: bool,
    pub checking: bool,
}

/// The lines around the results: the title, the keys and an empty line for each.
pub const DOCTOR_FRAME: usize = 4;

pub struct View<'a> {
    pub session: &'a Session,
    pub selection: Option<Selection>,
    pub zoomed: bool,
    pub help: bool,
    pub doctor: Option<DoctorPage>,
    /// Whether there are keys to press.
    pub interactive: bool,
    /// The typical latency when the user played the last time, in milliseconds.
    pub last_latency: Option<f32>,
    pub width: usize,
    pub height: usize,
}

/// Some seconds in one column.
#[derive(Default)]
pub struct Candle {
    pub first: u64,
    /// Whether it has no frame of a map, only what came before or after.
    pub outside: bool,
    latency: Histogram,
    frames: u32,
    composited: u32,
    /// Seconds in which the sound buffer ran out.
    no_sound: u32,
    stutters: u32,
    longest_stay: u16,
    only_after_break: bool,
    lost: [u32; Cause::ALL.len()],
    load: Option<f32>,
}

/// The seconds of a session in columns.
pub struct Candles {
    pub list: Vec<Candle>,
    pub seconds: u64,
}

impl Candles {
    pub fn new(session: &Session, columns: usize) -> Self {
        const SECONDS: [u64; 16] = [
            1, 2, 3, 5, 10, 15, 20, 30, 60, 120, 180, 300, 600, 900, 1800, 3600,
        ];
        let Some((first, last)) = session.span() else {
            return Self {
                list: Vec::new(),
                seconds: 1,
            };
        };
        let span = last - first + 1;
        let fits = |seconds: &u64| span.div_ceil(*seconds) <= columns as u64;
        let seconds = SECONDS.into_iter().find(fits);
        let seconds = seconds.unwrap_or(span.div_ceil(columns as u64));

        let mut list: Vec<Candle> = (0..span.div_ceil(seconds))
            .map(|i| Candle {
                first: first + i * seconds,
                outside: true,
                only_after_break: true,
                ..Candle::default()
            })
            .collect();
        let full = session.full();
        for second in &session.seconds {
            let candle = &mut list[((second.time - first) / seconds) as usize];
            candle.outside = false;
            candle.add(second, full);
        }
        for second in &session.outside_seconds {
            let candle = &mut list[((second.time - first) / seconds) as usize];
            if candle.outside {
                candle.add(second, full);
            }
        }
        Self { list, seconds }
    }

    /// The column of a second.
    pub fn column(&self, second: u64) -> Option<usize> {
        let first = self.list.first()?.first;
        let column = (second.checked_sub(first)? / self.seconds) as usize;
        (column < self.list.len()).then_some(column)
    }

    pub fn is_empty(&self, column: usize) -> bool {
        self.list[column].frames == 0
    }

    /// The frames of a column which it counts, and the one shown at `selected`.
    pub fn frames(&self, session: &Session, column: usize, selected: Option<u64>) -> Vec<Frame> {
        let candle = &self.list[column];
        let mut frames = frames_of(session, candle.first, self.seconds);
        frames.retain(|f| f.in_map != candle.outside || Some(f.shown) == selected);
        frames
    }

    /// The same frames, the slowest first.
    pub fn ranked_frames(&self, session: &Session, column: usize, selected: u64) -> Vec<Frame> {
        let full = session.full();
        let mut frames = self.frames(session, column, Some(selected));
        frames.retain(|frame| frame.full == full || frame.shown == selected);
        frames.sort_by_key(|frame| std::cmp::Reverse((frame.latency_us(full), frame.shown)));
        frames
    }
}

impl Candle {
    fn add(&mut self, second: &Second, full: bool) {
        let latency = if full {
            &second.latency
        } else {
            &second.ready_latency
        };
        self.latency.merge(latency);
        self.frames += second.ready_latency.count();
        self.composited += second.composited;
        let sound = second
            .clocks
            .as_ref()
            .and_then(|clocks| clocks.sound.as_ref());
        self.no_sound += u32::from(sound.is_some_and(|sound| sound.ran_out()));
        self.stutters += second.stutters;
        self.longest_stay = self.longest_stay.max(second.longest_stay);
        self.only_after_break &= second.only_after_break;
        for (lost, more) in self.lost.iter_mut().zip(second.lost) {
            *lost += more;
        }
        if let Some(load) = second.load {
            self.load = Some(self.load.unwrap_or(0.).max(load));
        }
    }

    fn cause(&self) -> Option<Cause> {
        Cause::ALL
            .into_iter()
            .filter(|cause| self.lost[*cause as usize] > 0)
            .max_by_key(|cause| self.lost[*cause as usize])
    }
}

/// How many columns the candles can use.
pub fn candle_columns(width: usize) -> usize {
    if width >= LEFT + 40 + LABELS {
        (width - LEFT - LABELS).min(90)
    } else {
        width.saturating_sub(LEFT + 2).clamp(20, 90)
    }
}

/// A part of the panel. In a small terminal, the parts with the lowest priority go first.
struct Part {
    priority: u8,
    /// How many of its lines are still useful alone.
    least: usize,
    lines: Vec<Line>,
}

impl View<'_> {
    pub fn draw(&self) -> Vec<Line> {
        let session = self.session;
        if self.help {
            return help();
        }
        if let Some(page) = self.doctor {
            return self.doctor_page(page);
        }
        let part = |priority, lines: Vec<Line>| Part {
            priority,
            least: lines.len(),
            lines,
        };
        let mut parts = vec![part(9, self.header())];
        if session.summary.frames == 0 {
            parts.push(part(9, self.waiting()));
        } else if let (true, Some(selection)) = (self.zoomed, self.selection) {
            parts.push(part(8, [self.path(), self.zoom(&selection)].concat()));
            parts.push(part(7, self.steps(&selection)));
        } else {
            let candles = Candles::new(session, candle_columns(self.width));
            parts.push(part(8, [self.path(), self.chart(&candles)].concat()));
            // The steps belong to the selection. Without one, the causes say more.
            let steps = if self.selection.is_some() { 7 } else { 5 };
            // The largest cause and its tip come first.
            parts.push(Part {
                least: 3,
                ..part(6, self.stutter(&candles))
            });
            parts.push(part(
                steps,
                match &self.selection {
                    Some(selection) => self.steps(selection),
                    None => self.all_steps(),
                },
            ));
            if self.selection.is_none() {
                parts.push(part(4, self.presses()));
                parts.push(part(3, self.settings()));
            }
        }
        if self.interactive {
            parts.push(part(9, vec![self.keys()]));
        }

        parts.retain(|part| !part.lines.is_empty());
        let height = |parts: &[Part]| {
            let lines: usize = parts.iter().map(|part| part.lines.len()).sum();
            lines + parts.len() - 1
        };
        while height(&parts) > self.height {
            let Some(least) = (0..parts.len()).min_by_key(|i| parts[*i].priority) else {
                break;
            };
            if parts[least].priority >= 8 {
                break;
            }
            let over = height(&parts) - self.height;
            let part = &mut parts[least];
            if part.lines.len() >= part.least + over {
                part.lines.truncate(part.lines.len() - over);
                break;
            }
            parts.remove(least);
        }
        let mut lines = Vec::new();
        for (i, part) in parts.into_iter().enumerate() {
            if i > 0 {
                lines.push(Line::new());
            }
            lines.extend(part.lines);
        }
        lines
    }

    fn doctor_page(&self, page: DoctorPage) -> Vec<Line> {
        let checks = self.session.results();
        let mut title = Line::styled("  Doctor", BOLD);
        let state = match (page.live, page.checking) {
            (true, true) => "   checking...",
            (true, false) => "",
            (false, _) => "   as it was in the recording",
        };
        title.push(state, DIM);
        if !checks.is_empty() {
            let warnings = checks.iter().filter(|check| check.status == "warn");
            match warnings.count() as u32 {
                0 => title.push("   no warnings", color(Color::Good)),
                n => title.push(format!("   {}", plural(n, "warning")), color(Color::Warn)),
            }
        }

        let mut results = self.doctor_lines();
        let count = results.len();
        let height = self.height.saturating_sub(DOCTOR_FRAME).max(1);
        let first = page.first.min(count.saturating_sub(height));
        results.drain(..first);
        results.truncate(height);

        let mut keys = "  Esc back to the panel".to_owned();
        if page.live {
            keys.push_str("   r check again");
        }
        if count > height {
            let last = first + results.len();
            keys.push_str(&format!("   ↑↓ scroll, {}-{last} of {count}", first + 1));
        }
        keys.push_str("   Ctrl+Q quit");
        [
            vec![title, Line::new()],
            results,
            vec![Line::new(), Line::styled(keys, DIM)],
        ]
        .concat()
    }

    /// The checks as `osu-perf doctor` prints them, but wrapped at the width.
    pub fn doctor_lines(&self) -> Vec<Line> {
        const INDENT: usize = 8;
        let checks = self.session.results();
        if checks.is_empty() {
            let text = match self.doctor {
                Some(page) if page.checking => "  Checking...",
                Some(page) if !page.live => "  The recording has no checks.",
                _ => "  The doctor did not run. Try it in another terminal: osu-perf doctor",
            };
            return vec![Line::plain(text)];
        }
        let columns = self.width.saturating_sub(INDENT);
        let mut lines = Vec::new();
        let mut section = "";
        for check in &checks {
            if check.section != section {
                if !lines.is_empty() {
                    lines.push(Line::new());
                }
                section = &check.section;
                lines.push(Line::styled(format!("  {section}"), BOLD));
            }
            let is_warning = check.status == "warn";
            let status = match check.status.as_str() {
                "ok" => color(Color::Good),
                "info" => color(Color::Osu),
                "warn" => color(Color::Warn),
                _ => DIM,
            };
            let text = format!("{}: {}", check.name, check.detail);
            for (i, text) in text::wrap(&text, columns).into_iter().enumerate() {
                if i > 0 {
                    lines.push(Line::plain(format!("{:INDENT$}{text}", "")));
                    continue;
                }
                let line = Line::plain("  ").with(format!("{:<6}", check.status), status);
                // A long name can be wrapped itself.
                lines.push(match text.strip_prefix(check.name.as_str()) {
                    Some(rest) => line.with(check.name.as_str(), BOLD).with(rest, PLAIN),
                    None => line.with(text, PLAIN),
                });
            }
            let (mark, style) = if is_warning {
                ("💡 ", color(Color::Tip))
            } else {
                ("→ ", DIM)
            };
            let hint = text::wrap(&check.hint, columns.saturating_sub(text::width(mark)));
            for (i, text) in hint.into_iter().enumerate() {
                let mark = if i == 0 { mark } else { "" };
                let mut line = Line::plain(format!("{:INDENT$}", ""));
                line.push(mark, style);
                line.pad_to(INDENT + if is_warning { 3 } else { 2 });
                line.push(text, style);
                lines.push(line);
            }
        }
        lines
    }

    fn header(&self) -> Vec<Line> {
        let session = self.session;
        let output = &session.output;
        let app = match session.app.as_deref() {
            None => "osu-perf doctor --live",
            Some(app) => app,
        };
        let mut line = Line::plain(app);
        if let Some((first, last)) = session.span() {
            let from = self.clock(first * 1_000_000);
            let to = self.clock((last + 1) * 1_000_000);
            line.push(format!("   {from} to {to}"), PLAIN);
            let vrr = if output.vrr { "VRR" } else { "no VRR" };
            let hz = 1000. / output.refresh();
            let right = format!("{}, {hz:.0} Hz, {vrr}", output.name);
            line.push("  ", PLAIN);
            line.pad_to(self.width.min(104).saturating_sub(right.len()));
            line.push(right, PLAIN);
        }
        let mut lines = vec![line, Line::new()];
        if session.summary.frames == 0 {
            lines.pop();
            return lines;
        }
        lines.push(self.headline());

        if let Some(latency) = session.typical_latency() {
            let place = self.in_gameplay();
            let mut line = Line::plain(format!("Typical latency{place}: "));
            let mut style = PLAIN;
            if let Some(last) = self.last_latency {
                let more = latency - last;
                if more <= -0.1 {
                    style = color(Color::Good);
                } else if more >= 0.1 {
                    style = color(self.severity(more).unwrap_or(Color::Warn));
                }
            }
            line.push(format!("{latency:.2} ms"), style);
            line.push(".", PLAIN);
            if let Some(last) = self.last_latency {
                let text = format!(" In the session before: {last:.2} ms.");
                line.push(text, PLAIN);
            }
            lines.push(line);
        }
        if session.rates.len() > 1 {
            let rates = session.rates.iter().map(|(refresh, frames)| {
                let hz = 1e6 / (*refresh).max(1) as f32;
                format!("{hz:.0} Hz ({})", plural(*frames, "frame"))
            });
            let rates: Vec<_> = rates.collect();
            let text = format!("The numbers mix refresh rates: {}.", rates.join(", "));
            lines.push(Line::styled(text, color(Color::Warn)));
        }
        if session.missing > 0 {
            let text = format!("{} frames are missing in the data.", session.missing);
            lines.push(Line::styled(text, color(Color::Warn)));
        }
        lines
    }

    /// What the numbers are about, if the log tells menus and gameplay apart.
    fn in_gameplay(&self) -> &'static str {
        match self.session.outside.frames {
            0 => "",
            _ => " during gameplay",
        }
    }

    fn headline(&self) -> Line {
        let summary = &self.session.summary;
        let share = summary.lost as f32 / summary.refreshes.max(1) as f32;
        let late = |second: &&Second| second.stutters > 0 && !second.only_after_break;
        let late = self.session.seconds.iter().filter(late).count();
        let seconds = self.session.seconds.len();
        let freeze = &summary.causes[Cause::Freeze as usize];

        let (word, style, text) = if summary.lost == 0 {
            let text = if summary.lost_after_break > 0 {
                "The only stutter was right after a break or a start."
            } else {
                "No frame came late."
            };
            let mut text = text.to_owned();
            // Only a slow game is that even, if it is not limited to this rate.
            let usual = self.session.seconds.iter().map(|second| second.usual).max();
            if let Some(usual @ 2..) = usual {
                let fps = 1000. / self.session.output.refresh() / f32::from(usual);
                text = format!("Each frame stays for {usual} refreshes, steady at {fps:.0} fps.");
            }
            ("SMOOTH", Color::Good, text)
        } else if share < 0.01 {
            let text = match (freeze.count, freeze.longest) {
                (1, Some(frame)) => {
                    let (gap, at) = (frame.gap / 1000, self.clock(frame.shown));
                    format!("One freeze of {gap} ms at {at}.")
                }
                (count @ 2.., Some(frame)) => {
                    let (gap, at) = (frame.gap / 1000, self.clock(frame.shown));
                    format!("{count} freezes, the longest {gap} ms at {at}.")
                }
                _ => format!("{} came late.", plural(summary.count, "frame")),
            };
            ("MOSTLY SMOOTH", Color::Warn, text)
        } else {
            let main = summary.sorted().first().map(|(cause, _)| *cause);
            let main = match main {
                Some(Cause::Freeze) => "freezes",
                Some(Cause::Game) => "the game is too slow",
                Some(Cause::Missed) => "frames came just too late",
                Some(Cause::Unknown) | None => "unknown",
                Some(cause) => cause.name(),
            };
            if late * 2 > seconds {
                let share = share * 100.;
                let text = format!("{share:.0} of 100 refreshes are lost. Main cause: {main}.");
                ("STUTTER ALL THE TIME", Color::Worst, text)
            } else {
                let text = format!("In {late} of {seconds} seconds. Main cause: {main}.");
                ("STUTTER", Color::Worst, text)
            }
        };
        let style = Style {
            color: Some(style),
            bold: true,
            block: false,
        };
        Line::styled(word, style).with(format!("{}   {text}", self.in_gameplay()), PLAIN)
    }

    fn waiting(&self) -> Vec<Line> {
        if self.session.niri_too_old {
            return vec![
                Line::plain("This niri does not send its frames. The panel needs a niri whose"),
                Line::plain("`niri msg --json render-times` has \"recent_frames\"."),
            ];
        }
        if self.session.outside.frames > 0 {
            let text = if self.interactive {
                "Waiting for a map. Play one, then come back to this window."
            } else {
                "No map was played."
            };
            return [Some(Line::plain(text)), self.outside()]
                .into_iter()
                .flatten()
                .collect();
        }
        let mut lines = vec![Line::plain(if self.interactive {
            "Waiting for the game. Play for a while, then come back to this window."
        } else {
            "No frames of the game."
        })];
        if !self.session.other_apps.is_empty() {
            let apps: Vec<&str> = self.session.other_apps.iter().map(String::as_str).collect();
            let text = format!(
                "Other apps so far: {}. To watch one: --app NAME",
                apps.join(", ")
            );
            lines.push(Line::styled(text, DIM));
        }
        lines
    }

    /// Where the user is: the whole session, one of its columns, or the frames in it.
    fn path(&self) -> Vec<Line> {
        if !self.interactive {
            return Vec::new();
        }
        let mut names = ["Whole session", "One column", "Single frames"].map(str::to_owned);
        let mut current = 0;
        if let Some(selection) = self.selection {
            current = if self.zoomed { 2 } else { 1 };
            let candles = Candles::new(self.session, candle_columns(self.width));
            if let Some(column) = candles.column(selection.second) {
                let first = candles.list[column].first;
                let from = self.clock(first * 1_000_000);
                let to = self.clock((first + candles.seconds) * 1_000_000);
                names[1] = format!("{from} to {to}");
            }
        }
        let mut line = Line::plain(" ");
        for (i, name) in names.into_iter().enumerate() {
            if i > 0 {
                line.push(" › ", DIM);
            }
            let style = match i {
                _ if i == current => BLOCK,
                _ if i < current => PLAIN,
                _ => DIM,
            };
            line.push(format!(" {name} "), style);
        }
        if current > 0 {
            line.push("     ", PLAIN);
            line.push(" Esc ", BLOCK);
            line.push(" back", PLAIN);
        }
        vec![line, Line::new()]
    }

    fn chart(&self, candles: &Candles) -> Vec<Line> {
        let session = self.session;
        let refresh = session.output.refresh();
        let from = if session.full() {
            "  Latency, from the osu! update to the screen"
        } else {
            "  Latency, from when a frame is ready to the screen"
        };
        let mut title = Line::styled(from, BOLD);
        if candles.list.iter().any(|c| c.outside && c.frames > 0) {
            title.push(
                "   gray: menus, loading, pauses, other windows; not counted",
                DIM,
            );
        }
        let mut lines = vec![title];
        let seconds = plural(candles.seconds as u32, "second");
        let frames = candles.list.iter().map(|candle| candle.frames).max();
        let frames = thousands(frames.unwrap_or(0).into());
        lines.push(Line::styled(
            format!(
                "  one column is {seconds}, up to {frames} frames combined   ┃ half of the frames   │ fastest to slowest   ▲ off the chart"
            ),
            DIM,
        ));

        let mut cursor = Line::new();
        let selected = self.selection.and_then(|s| candles.column(s.second));
        if let Some(column) = selected {
            let first = candles.list[column].first;
            let from = self.clock(first * 1_000_000);
            let to = self.clock((first + candles.seconds) * 1_000_000);
            cursor.pad_to(LEFT + column);
            let frames = plural(candles.list[column].frames, "frame");
            cursor.push(format!("▼ {from} to {to}, {frames} combined"), BOLD);
        }
        lines.push(cursor);

        let mut refreshes = 1;
        while session.typical_latency().unwrap_or(0.) > 1.2 * refresh * refreshes as f32 {
            refreshes *= 2;
        }
        let top = 2. * refresh * refreshes as f32;
        let columns: Vec<_> = candles.list.iter().map(|c| c.cells(top)).collect();
        let colors: Vec<_> = candles.list.iter().map(|c| c.bar_style()).collect();
        for row in (0..ROWS).rev() {
            let mut line = axis(row, top);
            for (i, (cells, style)) in columns.iter().zip(&colors).enumerate() {
                match cells[row] {
                    ' ' if selected == Some(i) => line.push("┊", BOLD),
                    ' ' if row == ROWS / 2 - 1 => line.push("┄", DIM),
                    cell => line.push(cell, *style),
                }
            }
            if row == ROWS / 2 - 1 {
                let text = match refreshes {
                    1 => "  one refresh".to_owned(),
                    n => format!("  {n} refreshes"),
                };
                line.push(text, DIM);
            }
            lines.push(line);
        }
        let count = candles.list.len();
        lines.push(Line::styled(
            format!("{:>LEFT$}{}", "┼", "─".repeat(count)),
            DIM,
        ));

        let strip = |name: &str, label: &str, cell: &dyn Fn(&Candle) -> (char, Style)| {
            let mut line = Line::plain(format!("{name:>12} │"));
            for candle in &candles.list {
                let (cell, style) = if candle.frames == 0 {
                    (' ', PLAIN)
                } else {
                    cell(candle)
                };
                let style = if candle.outside { DIM } else { style };
                line.push(cell, style);
            }
            if LEFT + candles.list.len() + LABELS <= self.width {
                line.push(format!("  {label}"), DIM);
            }
            line
        };
        lines.push(strip(
            "stutter",
            "longest time a frame stayed, in refreshes, + is over 9",
            &|candle| {
                let cell = match candle.longest_stay {
                    0 => return ('·', DIM),
                    stay @ 1..=9 => (b'0' + stay as u8) as char,
                    _ => '+',
                };
                (cell, candle.stutter_style())
            },
        ));
        lines.push(strip("", "how often", &|candle| {
            if candle.stutters == 0 {
                return (' ', PLAIN);
            }
            let share = candle.stutters as f32 / candle.frames as f32;
            let limits = [0.01, 0.05, 0.1, 0.2, 0.3, 0.5, 0.9];
            let level = limits.iter().filter(|limit| share >= **limit).count();
            let style = if candle.only_after_break { DIM } else { PLAIN };
            (bar(level), style)
        }));
        lines.push(strip("cause", "first letter of a line below", &|candle| {
            let letter = candle.cause().and_then(|cause| cause.name().chars().next());
            let style = if candle.only_after_break { DIM } else { PLAIN };
            (letter.unwrap_or(' '), style)
        }));
        lines.push(strip(
            "composited",
            "how many frames niri drew itself, · is all direct scanout",
            &|candle| match candle.composited {
                0 => ('·', DIM),
                frames => (
                    bar((frames * 8 / candle.frames) as usize),
                    color(Color::Warn),
                ),
            },
        ));
        if candles.list.iter().any(|candle| candle.no_sound > 0) {
            lines.push(strip(
                "no sound",
                "x: the sound card ran out of sound",
                &|candle| match candle.no_sound {
                    0 => ('·', DIM),
                    _ => ('x', color(Color::Worst)),
                },
            ));
        }
        if candles.list.iter().any(|candle| candle.load.is_some()) {
            lines.push(strip(
                "osu! load",
                "CPU or GPU, full is a whole refresh",
                &|candle| {
                    let Some(load) = candle.load else {
                        return (' ', PLAIN);
                    };
                    let level = ((load * 8.) as usize).min(7);
                    let severity = match level {
                        0..=3 => Color::Good,
                        4 | 5 => Color::Warn,
                        6 => Color::Bad,
                        _ => Color::Worst,
                    };
                    (bar(level), color(severity))
                },
            ));
        }
        lines.push(self.time_axis(candles));
        lines
    }

    fn time_axis(&self, candles: &Candles) -> Line {
        let mut line = Line::new();
        line.pad_to(LEFT);
        let mut last_minute = None;
        for (i, candle) in candles.list.iter().enumerate() {
            let time = self.clock((candle.first + candles.seconds - 1) * 1_000_000);
            let minute = time[..5].to_owned();
            let text = if i == 0 {
                self.clock(candle.first * 1_000_000)
            } else {
                minute.clone()
            };
            let new = last_minute.as_ref() != Some(&minute);
            let gap = if i == 0 { 0 } else { 2 };
            if new && LEFT + i >= line.width() + gap {
                line.pad_to(LEFT + i);
                line.push(text, DIM);
            }
            last_minute = Some(minute);
        }
        line
    }

    fn stutter(&self, candles: &Candles) -> Vec<Line> {
        let of_candle;
        let mut lines = Vec::new();
        let selected = self.selection.and_then(|s| candles.column(s.second));
        let summary = if let Some(column) = selected {
            let candle = &candles.list[column];
            of_candle = self.summary_of(candles, column);
            let text = format!(
                "{} combined, {}",
                plural(candle.frames, "frame"),
                match candle.stutters {
                    0 => "no stutter".to_owned(),
                    n => format!("{n} came late"),
                }
            );
            let mut line = Line::styled("  This column", BOLD).with(format!("   {text}"), PLAIN);
            if candle.outside {
                line.push(", outside of maps: not counted", DIM);
            }
            lines.push(line);
            &of_candle
        } else {
            let summary = &self.session.summary;
            let refreshes = thousands(summary.refreshes);
            let mut text = if summary.lost == 0 {
                format!("none in {refreshes} refreshes")
            } else if self.session.output.vrr {
                let frames = thousands(u64::from(summary.frames));
                format!("{} of {frames} frames came late", summary.count)
            } else {
                let lost = thousands(u64::from(summary.lost));
                format!("the screen repeated a frame {lost} times in {refreshes} refreshes")
            };
            if summary.lost_after_break > 0 {
                let more = summary.lost_after_break;
                text.push_str(&format!(", and {more} right after a break or a start"));
            }
            lines.push(Line::styled("  Stutter", BOLD).with(format!("   {text}"), PLAIN));
            &self.session.summary
        };

        let causes = summary.sorted();
        let mut tip_shown = false;
        for (i, (cause, of_cause)) in causes.iter().enumerate() {
            let last = i + 1 == causes.len();
            let share = of_cause.lost as f32 * 100. / summary.lost.max(1) as f32;
            let (text, tip) = self.explain(*cause, of_cause);
            let mut line = Line::plain(if last { "  └─ " } else { "  ├─ " });
            line.push(format!("{share:>3.0}%  "), PLAIN);
            line.push(format!("{:<15}", cause.name()), BOLD);
            line.push(text, PLAIN);
            lines.push(line);
            if let Some(tip) = tip.filter(|_| !tip_shown) {
                tip_shown = true;
                let mut line = Line::plain(if last { "   " } else { "  │" });
                line.pad_to(12);
                line.push(format!("💡 {tip}"), color(Color::Tip));
                lines.push(line);
            }
        }
        if selected.is_none() {
            lines.extend(self.outside());
        }
        lines
    }

    /// What happened outside of maps, which no other number contains.
    fn outside(&self) -> Option<Line> {
        let outside = &self.session.outside;
        if outside.frames == 0 {
            return None;
        }
        let freezes = &outside.causes[Cause::Freeze as usize];
        let mut text = match freezes.longest {
            Some(longest) => {
                let (gap, at) = (longest.gap / 1000, self.clock(longest.shown));
                let freezes = plural(freezes.count, "freeze");
                format!("{freezes}, the longest {gap} ms at {at}")
            }
            None => "no freezes".to_owned(),
        };
        text.push_str(" (not counted anywhere else)");
        Some(Line::styled("  Outside of maps", BOLD).with(format!("   {text}"), PLAIN))
    }

    /// The stutter in some seconds. The stutter after a break counts here.
    fn summary_of(&self, candles: &Candles, column: usize) -> Summary {
        let mut summary = Summary::default();
        for mut frame in candles.frames(self.session, column, None) {
            frame.after_break = false;
            summary.add(&frame);
        }
        summary
    }

    /// What happened, and what the user can do.
    fn explain(&self, cause: Cause, summary: &CauseSummary) -> (String, Option<String>) {
        let refresh = self.session.output.refresh();
        let normal = self.session.typical_steps().unwrap_or_default();
        let Some(longest) = summary.longest else {
            return (String::new(), None);
        };
        let slowest = summary.slowest.map_or(0., |(slowest, _)| slowest);
        let average = summary.sum / summary.count.max(1) as f32;
        let gap = longest.gap as f32 / 1000.;
        match cause {
            Cause::Freeze => {
                let at = self.clock(longest.shown);
                let mut text = if summary.count == 1 {
                    format!("no new frame for {gap:.0} ms at {at}")
                } else {
                    format!("{} times, the longest {gap:.0} ms at {at}", summary.count)
                };
                text.push_str(&format!(", {}", freeze_reason(&longest)));
                (text, None)
            }
            Cause::Gpu => {
                let text = if average > refresh * 0.9 {
                    format!("frames took {average:.2} ms, a refresh is {refresh:.2}")
                } else {
                    let usual = normal[GPU];
                    format!("up to {slowest:.2} ms for a frame, usually {usual:.2}")
                };
                match self.gpu_reason() {
                    Some(reason) => (format!("{text}: {reason}"), Some(self.gpu_tip())),
                    None => (text, None),
                }
            }
            Cause::Cpu => {
                let steps = summary.slowest.map(|(_, frame)| frame.steps());
                let steps = steps.unwrap_or_default();
                let (what, usual) = if steps[UPDATES] > steps[DRAWS] {
                    ("update", normal[UPDATES])
                } else {
                    ("draw", normal[DRAWS])
                };
                let text = format!("up to {slowest:.2} ms to {what} a frame, usually {usual:.2}");
                match self.cpu_reason() {
                    Some(reason) => (format!("{text}: {reason}"), Some(self.cpu_tip())),
                    None => (text, Some(WATCH_TIP.to_owned())),
                }
            }
            Cause::Game => (format!("no new frame in time, for up to {gap:.0} ms"), None),
            Cause::Niri => {
                let usual = normal[RENDERS];
                let text = if slowest > usual * 1.5 + 0.1 {
                    format!("it rendered for up to {slowest:.2} ms, usually {usual:.2}")
                } else {
                    let frames = plural(summary.count, "frame");
                    format!("{frames} ready in time, but niri showed them later")
                };
                (text, None)
            }
            Cause::Display => {
                let frames = plural(summary.count, "frame");
                let text = format!("{frames} shown late although niri was in time");
                let tip = if self.interactive {
                    format!("press d to check the settings · {WATCH_TIP}")
                } else {
                    WATCH_TIP.to_owned()
                };
                (text, Some(tip))
            }
            Cause::Missed => {
                let frames = plural(summary.count, "frame");
                let mut reasons: Vec<_> = LateReason::ALL
                    .into_iter()
                    .map(|reason| (summary.late[reason as usize], reason.name()))
                    .filter(|(count, _)| *count > 0)
                    .collect();
                reasons.sort_by_key(|(count, _)| std::cmp::Reverse(*count));
                if reasons.is_empty() {
                    let text = format!("{frames} missed the refresh, although no step was slow");
                    return (text, None);
                }
                let latest = summary.latest as f32 / 1000.;
                let reasons: Vec<_> = reasons
                    .into_iter()
                    .map(|(count, name)| format!("{name} ({count})"))
                    .collect();
                let reasons = reasons.join(", ");
                let text = format!("{frames}, up to {latest:.2} ms later than planned: {reasons}");
                (text, None)
            }
            Cause::Unknown => {
                let frames = plural(summary.count, "frame");
                (format!("{frames} came late, no step was slow"), None)
            }
        }
    }

    /// The clock in the seconds with stutter of this cause, and in the others.
    fn clock_change(
        &self,
        cause: Cause,
        clock: impl Fn(&Second) -> Option<u32>,
    ) -> Option<(u32, u32)> {
        let average = |late: bool| {
            let seconds = self.session.seconds.iter();
            let clocks: Vec<u32> = seconds
                .filter(|second| (second.lost[cause as usize] > 0) == late)
                .filter_map(&clock)
                .collect();
            let sum: u64 = clocks.iter().map(|mhz| u64::from(*mhz)).sum();
            (!clocks.is_empty()).then(|| (sum / clocks.len() as u64) as u32)
        };
        let (late, good) = (average(true)?, average(false)?);
        (late as f32 <= good as f32 * 0.85).then_some((late, good))
    }

    fn gpu_reason(&self) -> Option<String> {
        let clock = |second: &Second| second.clocks.as_ref()?.gpu_mhz;
        if let Some((late, good)) = self.clock_change(Cause::Gpu, clock) {
            let (late, good) = (thousands(late.into()), thousands(good.into()));
            let hot = hot(self.session.hottest.1);
            return Some(format!(
                "it ran at {late} MHz, at {good} MHz otherwise{hot}"
            ));
        }
        self.gpu_suspect(self.clocks_during(Cause::Gpu))
            .map(|_| "probably its power level, auto lets it clock down".to_owned())
    }

    fn cpu_reason(&self) -> Option<String> {
        let clock = |second: &Second| second.clocks.as_ref()?.cpu_mhz;
        if let Some((late, good)) = self.clock_change(Cause::Cpu, clock) {
            let (late, good) = (thousands(late.into()), thousands(good.into()));
            let hot = hot(self.session.hottest.0);
            return Some(format!(
                "it ran at {late} MHz, at {good} MHz otherwise{hot}"
            ));
        }
        self.cpu_suspect(self.clocks_during(Cause::Cpu))
            .map(|suspect| format!("probably {suspect}"))
    }

    /// The clocks and settings when frames were late from this cause. The ones of now can differ:
    /// gamemode sets the governor back when the game closes.
    fn clocks_during(&self, cause: Cause) -> Option<&Clocks> {
        let seconds = self.session.seconds.iter().rev();
        seconds
            .filter(|second| second.lost[cause as usize] > 0)
            .find_map(|second| second.clocks.as_ref())
    }

    /// The setting which can make the GPU slow.
    fn gpu_suspect(&self, clocks: Option<&Clocks>) -> Option<&'static str> {
        let level = clocks?.gpu_level.as_deref()?;
        (level == "auto").then_some("the auto power level: the GPU clocks down")
    }

    /// The setting which can make the CPU slow.
    fn cpu_suspect(&self, clocks: Option<&Clocks>) -> Option<String> {
        let clocks = clocks?;
        let governor = clocks.governor.as_deref()?;
        let driver = clocks.cpu_driver.as_deref().unwrap_or_default();
        // These drivers pick the clock by the energy preference.
        let by_preference = matches!(driver, "intel_pstate" | "amd-pstate-epp");
        match (governor, clocks.energy_preference.as_deref()) {
            ("performance", _) => None,
            (_, Some(preference @ ("power" | "balance_power"))) => Some(format!(
                "the {preference} setting: the CPU clocks up slowly"
            )),
            ("powersave", _) if by_preference => None,
            ("powersave", _) => {
                Some("the powersave governor: the CPU keeps its lowest clock".to_owned())
            }
            _ => Some(format!("the {governor} governor: the CPU clocks up slowly")),
        }
    }

    /// How to change the setting which made the GPU slow. If the settings were good, how to look further.
    fn gpu_tip(&self) -> String {
        if self.gpu_suspect(self.clocks_during(Cause::Gpu)).is_none() {
            return WATCH_TIP.to_owned();
        }
        self.tip_of("GPU clocks", GPU_TIP)
    }

    fn cpu_tip(&self) -> String {
        if self.cpu_suspect(self.clocks_during(Cause::Cpu)).is_none() {
            return WATCH_TIP.to_owned();
        }
        self.tip_of("CPU clocks", CPU_TIP)
    }

    /// The doctor knows the exact file, for example.
    fn tip_of(&self, check: &str, otherwise: &str) -> String {
        let hint = self.session.check(check).map(|check| check.hint.as_str());
        let command = hint
            .and_then(|hint| hint.lines().find(|line| line.contains("sudo tee")))
            .map(|line| line.trim_start_matches("while osu runs:").trim());
        format!("while osu! runs: {}", command.unwrap_or(otherwise))
    }

    /// The steps of all frames, one after the other, and how much longer each one can take.
    fn all_steps(&self) -> Vec<Line> {
        let session = self.session;
        let spread = &session.spread;
        let Some(typical) = session.typical_steps() else {
            return Vec::new();
        };
        let full = session.full();
        // A typical time is an average, and few frames can be slower than it.
        let slow = |histogram: &Histogram, typical: f32| {
            let slow = histogram.quantile(0.99).unwrap_or(typical);
            slow.max(typical)
        };
        let first = if full { 0 } else { NIRI };
        let sum = |range: std::ops::Range<usize>| typical[range].iter().sum::<f32>();
        let total = sum(first..STEPS);

        let mut rows = Vec::new();
        if full {
            rows.push(("", "update to screen", total, &spread.total, None));
            rows.push(("├─ ", "osu!", sum(0..NIRI), &spread.osu, None));
        } else {
            rows.push(("", "ready to screen", total, &spread.niri, None));
        }
        for i in first..STEPS {
            if full && i == NIRI {
                rows.push(("└─ ", "niri", sum(NIRI..STEPS), &spread.niri, None));
            }
            let last = i == STEPS - 1 || i == NIRI - 1;
            let prefix = match (full, i < NIRI, last) {
                (false, _, false) => "├─ ",
                (false, _, true) => "└─ ",
                (true, true, false) => "│  ├─ ",
                (true, true, true) => "│  └─ ",
                (true, false, false) => "   ├─ ",
                (true, false, true) => "   └─ ",
            };
            rows.push((prefix, STEP_NAMES[i], typical[i], &spread.steps[i], Some(i)));
        }

        let columns = self.width.saturating_sub(WATERFALL_LEFT + 2);
        let columns = columns.clamp(WATERFALL, SUMMARY);
        let start = |step: Option<usize>| step.map_or(0., |i| sum(first..i));
        let ends = rows
            .iter()
            .filter(|(prefix, .., step)| prefix.is_empty() || step.is_some())
            .map(|(_, _, typical, spread, step)| start(*step) + slow(spread, *typical));
        // So that a few freezes do not make everything else tiny.
        let end = ends.fold(total, f32::max).min(total * 2.5).max(0.01);
        let column = |ms: f32| (ms / end * columns as f32).round() as usize;

        // The names of the columns are between the legend and the bars, which look alike.
        let mut lines = vec![
            Line::styled("  Steps of all frames, ms", BOLD)
                .with("   █ work   ░ waiting   ━ longer in the slowest 1 %", DIM),
            Line::styled(
                format!("  {:<24}{:>10}{:>12}", "", "typical", "slowest 1 %"),
                DIM,
            ),
        ];
        for (prefix, name, typical, spread, step) in rows {
            let slow = slow(spread, typical);
            let mut line = self.step_line(prefix, name, typical, Some(slow));
            let (cell, style) = match step {
                None if prefix.is_empty() => ("█", PLAIN),
                None => {
                    lines.push(line);
                    continue;
                }
                Some(i) if !IS_WORK[i] => ("░", DIM),
                Some(i) if i < NIRI => ("█", color(Color::Osu)),
                Some(_) => ("█", color(Color::Niri)),
            };
            let start = start(step);
            let from = column(start).min(columns - 1);
            let to = column(start + typical).clamp(from + 1, columns);
            line.pad_to(WATERFALL_LEFT + from);
            line.push(cell.repeat(to - from), style);
            let longest = column(start + slow);
            line.push("━".repeat(longest.min(columns).saturating_sub(to)), style);
            if longest > columns {
                line.push("▶", style);
            }
            lines.push(line);
        }
        lines
    }

    /// The steps of the selected frame.
    fn steps(&self, selection: &Selection) -> Vec<Line> {
        let session = self.session;
        let full = session.full();
        let frame = selection.frame;
        let Some(typical) = session.typical_steps() else {
            return Vec::new();
        };
        let steps = frame.steps();
        let known = full && frame.full;
        let which = if full && !frame.full {
            "osu!'s steps of this frame are missing".to_owned()
        } else {
            let mut text = self.rank(selection).unwrap_or_default();
            text.push_str(&format!("at {}", self.clock_millis(frame.shown)));
            if frame.lost > 0 {
                text.push_str(", after a stutter");
            }
            if !frame.in_map {
                text.push_str(", outside of maps");
            }
            text
        };

        let notes = self.notes(&frame, &typical);
        let notes_fit = notes
            .iter()
            .flatten()
            .all(|note| WATERFALL_LEFT + WATERFALL + 4 + note.chars().count() <= self.width);

        let mut lines = vec![
            Line::styled("  Steps of a frame, ms", BOLD)
                .with(format!("   {which}   █ work   ░ waiting"), DIM),
            Line::styled(
                format!("  {:<24}{:>10}{:>12}", "", "typical", "this frame"),
                DIM,
            ),
        ];
        let sum = |steps: &[f32], from: usize| steps[from..].iter().sum::<f32>();
        let first = if full { 0 } else { NIRI };
        let shown_total = known
            .then(|| sum(&steps, 0))
            .or((!full).then(|| sum(&steps, NIRI)));
        let root = if full {
            "update to screen"
        } else {
            "ready to screen"
        };
        lines.push(self.step_line("", root, sum(&typical, first), shown_total));

        let mut below = Vec::new();
        let total = sum(&steps, if known { 0 } else { NIRI }).max(0.01);
        let mut start = 0.;
        let mut column = 0;
        for i in first..STEPS {
            if full && (i == 0 || i == NIRI) {
                let end = if i == 0 { NIRI } else { STEPS };
                let (prefix, name) = if i == 0 {
                    ("├─ ", "osu!")
                } else {
                    ("└─ ", "niri")
                };
                let typical: f32 = typical[i..end].iter().sum();
                let this = steps[i..end].iter().sum();
                let this = (known || i == NIRI).then_some(this);
                lines.push(self.step_line(prefix, name, typical, this));
            }
            let last = i == STEPS - 1 || i == NIRI - 1;
            let branch = if last { "└─ " } else { "├─ " };
            let prefix = match (full, i < NIRI) {
                (false, _) => branch.to_owned(),
                (true, true) => format!("│  {branch}"),
                (true, false) => format!("   {branch}"),
            };
            let this = (known || i >= NIRI).then_some(steps[i]);
            let mut line = self.step_line(&prefix, STEP_NAMES[i], typical[i], this);
            if this.is_some() {
                let scale = WATERFALL as f32 / total;
                let from = ((start * scale).round() as usize).max(column);
                start += steps[i];
                // Each step gets at least one cell, also when that moves the ones after it.
                let left = STEPS - 1 - i;
                let from = from.min(WATERFALL - 1 - left);
                column = ((start * scale).round() as usize)
                    .max(from + 1)
                    .min(WATERFALL - left);
                line.pad_to(WATERFALL_LEFT + from);
                let (cell, style) = match (IS_WORK[i], i < NIRI) {
                    (false, _) => ("░", DIM),
                    (true, true) => ("█", color(Color::Osu)),
                    (true, false) => ("█", color(Color::Niri)),
                };
                line.push(cell.repeat(column - from), style);
            }
            if let Some(note) = &notes[i] {
                if notes_fit {
                    line.pad_to(WATERFALL_LEFT + WATERFALL + 2);
                    line.push(format!("← {note}"), DIM);
                } else {
                    below.push(Line::plain(format!("  {}: ", STEP_NAMES[i])).with(note, DIM));
                }
            }
            lines.push(line);
        }
        lines.extend(below);

        if frame.gap > 0 {
            let refresh = frame.refresh();
            lines.push(Line::new());
            let gap = frame.gap as f32 / 1000.;
            let mut line = self.step_line("", "since the frame before", refresh, Some(gap));
            if frame.cause == Some(Cause::Freeze) {
                let note = freeze_reason(&frame);
                line.push(format!("   ← {note}"), DIM);
            }
            lines.push(line);
        }
        lines
    }

    /// Which frame of its candle it is, by its latency. A bare number would look like its place in time.
    fn rank(&self, selection: &Selection) -> Option<String> {
        if self.zoomed {
            return None;
        }
        let candles = Candles::new(self.session, candle_columns(self.width));
        let column = candles.column(selection.second)?;
        let candle = &candles.list[column];
        let shown = selection.frame.shown;
        let frames = candles.ranked_frames(self.session, column, shown);
        let index = frames.iter().position(|frame| frame.shown == shown)?;
        let rank = match index {
            0 => "slowest".to_owned(),
            _ if index + 1 == frames.len() => "fastest".to_owned(),
            _ => format!("{} slowest", ordinal(index as u64 + 1)),
        };
        let count = thousands(frames.len() as u64);
        // Of old candles, only a few frames are left.
        let kept = if keeps_all(self.session, candle.first) {
            ""
        } else {
            "kept "
        };
        Some(format!("{rank} of {count} {kept}frames, "))
    }

    fn step_line(&self, prefix: &str, name: &str, typical: f32, this: Option<f32>) -> Line {
        let name = format!("{prefix}{name}");
        let style = if prefix.is_empty() { BOLD } else { PLAIN };
        let mut line = Line::styled(format!("  {name:<24}"), style);
        line.push(format!("{typical:>10.2}"), PLAIN);
        match this {
            Some(this) => {
                let style = self.severity(this - typical).map_or(PLAIN, color);
                line.push(format!("{this:>12.2}"), style);
            }
            None => line.push(format!("{:>12}", "?"), DIM),
        }
        line
    }

    /// Why a step was slow in this frame.
    fn notes(&self, frame: &Frame, typical: &[f32; STEPS]) -> [Option<String>; STEPS] {
        let refresh = frame.refresh();
        let steps = frame.steps();
        let slow = |i: usize| steps[i] - typical[i] > refresh * 0.05;
        let second = frame.shown / 1_000_000;
        let seconds = if frame.in_map {
            &self.session.seconds
        } else {
            &self.session.outside_seconds
        };
        let clocks = seconds
            .binary_search_by_key(&second, |second| second.time)
            .ok()
            .and_then(|i| seconds[i].clocks.as_ref());
        // Measured in this second, and lower than in the others.
        let slow_clock = |clock: fn(&Second) -> Option<u32>, now: Option<u32>| {
            let all: Vec<u32> = self.session.seconds.iter().filter_map(clock).collect();
            let sum: u64 = all.iter().map(|mhz| u64::from(*mhz)).sum();
            let usual = sum.checked_div(all.len() as u64)?;
            let now = u64::from(now?);
            (now as f32 <= usual as f32 * 0.85).then(|| (thousands(now), thousands(usual)))
        };

        let mut notes = [const { None }; STEPS];
        if frame.full && slow(GPU) {
            let now = clocks.and_then(|clocks| clocks.gpu_mhz);
            notes[GPU] = match slow_clock(|s| s.clocks.as_ref()?.gpu_mhz, now) {
                Some((now, usual)) => {
                    Some(format!("the GPU ran at {now} MHz, usually at {usual} MHz"))
                }
                None => self.gpu_suspect(clocks).map(|s| format!("probably {s}")),
            };
        }
        for step in [UPDATES, DRAWS] {
            if !frame.full || !slow(step) {
                continue;
            }
            let now = clocks.and_then(|clocks| clocks.cpu_mhz);
            notes[step] = match slow_clock(|s| s.clocks.as_ref()?.cpu_mhz, now) {
                Some((now, usual)) => {
                    Some(format!("the CPU ran at {now} MHz, usually at {usual} MHz"))
                }
                None => self.cpu_suspect(clocks).map(|s| format!("probably {s}")),
            };
        }
        let waited = steps[WAITS_FOR_NIRI];
        if frame.lost > 0 && waited < refresh && waited > refresh * 0.5 && slow(WAITS_FOR_NIRI) {
            let late = refresh - waited;
            notes[WAITS_FOR_NIRI] = Some(format!(
                "{late:.2} ms too late for niri, waited for the next refresh"
            ));
        }
        if slow(RENDERS) && !frame.direct_scanout {
            notes[RENDERS] = Some("niri drew the screen itself, no direct scanout".to_owned());
        }
        if steps[WAITS_FOR_SCREEN] > refresh && slow(WAITS_FOR_SCREEN) {
            notes[WAITS_FOR_SCREEN] =
                Some("the display showed it late, although niri was in time".to_owned());
        }
        notes
    }

    fn zoom(&self, selection: &Selection) -> Vec<Line> {
        let session = self.session;
        let full = session.full();
        let refresh = selection.frame.refresh();
        let columns = self.width.saturating_sub(LEFT + 14).clamp(20, ZOOM_COLUMNS);
        let center = columns * 7 / 10;
        let selected = selection.frame.shown as i64;
        let unit = i64::from(selection.frame.refresh_us.max(1));

        let mut cells: Vec<Option<Frame>> = vec![None; columns];
        // The refreshes which had to show the frame before them again.
        let mut late = vec![false; columns];
        let mut filled = 0;
        let from = (selected - (center as i64 + 1) * unit).max(0) as u64;
        let start = session.frames.partition_point(|frame| frame.shown < from);
        for frame in session.frames.range(start..) {
            let distance = frame.shown as i64 - selected;
            let column = (distance as f64 / unit as f64).round() as i64 + center as i64;
            // Without a gap, there is a break before the frame, and nothing is known about it.
            let known = if frame.gap > 0 { filled } else { column };
            for i in known.max(0)..column.min(columns as i64) {
                late[i as usize] = true;
            }
            filled = column + 1;
            if column >= columns as i64 {
                break;
            }
            if column >= 0 {
                cells[column as usize] = Some(*frame);
            }
        }

        let what = if full {
            "  Latency of each frame, from the osu! update to the screen"
        } else {
            "  Latency of each frame, from when it is ready to the screen"
        };
        let mut lines = vec![Line::styled(what, BOLD)];
        lines.push(Line::styled(
            format!(
                "  one column is one refresh, {refresh:.2} ms, with one frame   ┊ the frame below"
            ),
            DIM,
        ));
        let mut cursor = Line::new();
        cursor.pad_to(LEFT + center);
        let at = self.clock_millis(selection.frame.shown);
        cursor.push(format!("▼ {at}"), BOLD);
        lines.push(cursor);

        let mut refreshes = 1;
        while session.typical_latency().unwrap_or(0.) > 1.2 * refresh * refreshes as f32 {
            refreshes *= 2;
        }
        let top = 2. * refresh * refreshes as f32;
        for row in (0..ROWS).rev() {
            let mut line = axis(row, top);
            for (i, frame) in cells.iter().enumerate() {
                let halves = frame.map_or(0, |frame| {
                    let height = frame.latency(full) / top * (ROWS * 2) as f32;
                    (height.round() as usize).max(1)
                });
                let cell = match halves {
                    n if n > ROWS * 2 && row == ROWS - 1 => "▲",
                    n if n >= row * 2 + 2 => "┃",
                    n if n > row * 2 => "╻",
                    _ if i == center => "┊",
                    _ if row == ROWS / 2 - 1 => {
                        line.push("┄", DIM);
                        continue;
                    }
                    _ => " ",
                };
                let mut style = PLAIN;
                if let Some(frame) = frame.filter(|frame| frame.lost > 0) {
                    style = color(stay_color(frame.stay));
                }
                if frame.is_some_and(|frame| !frame.in_map) {
                    style = DIM;
                }
                style.bold = i == center;
                line.push(cell, style);
            }
            if row == ROWS / 2 - 1 {
                let text = match refreshes {
                    1 => "  one refresh".to_owned(),
                    n => format!("  {n} refreshes"),
                };
                line.push(text, DIM);
            }
            lines.push(line);
        }
        // Marks at round times, which move with the frames.
        let wall = session.wall.unix_us(selection.frame.shown) as i64;
        let steps = [10, 20, 50, 100, 200, 500, 1000, 2000].map(|ms| ms * 1000);
        // Far enough apart for their times.
        let step = steps.into_iter().find(|step| *step >= 15 * unit);
        let step = step.unwrap_or(5_000_000);
        let first = (wall - center as i64 * unit).div_euclid(step) + 1;
        let marks: Vec<(usize, u64)> = (first..)
            .map(|i| i * step - wall)
            .map(|from| ((from as f64 / unit as f64).round() as i64, selected + from))
            .map(|(column, time)| ((column + center as i64) as usize, time as u64))
            .take_while(|(column, _)| *column < columns)
            .collect();
        let mut line = Line::styled(format!("{:>LEFT$}", "┼"), DIM);
        for i in 0..columns {
            let mark = marks.iter().any(|(column, _)| *column == i);
            line.push(if mark { "┬" } else { "─" }, DIM);
        }
        lines.push(line);
        let mut line = Line::plain(format!("{:>12} │", "new frame"));
        for (frame, late) in cells.iter().zip(&late) {
            match (frame, late) {
                (Some(_), _) => line.push("█", PLAIN),
                (None, true) => line.push("·", DIM),
                (None, false) => line.push(" ", PLAIN),
            }
        }
        let label = "  · no new frame of the game";
        if line.width() + label.len() <= self.width {
            line.push(label, DIM);
        }
        lines.push(line);
        let mut line = Line::plain(format!("{:>12} │", "composited"));
        for frame in &cells {
            match frame {
                Some(frame) if !frame.direct_scanout => line.push("█", color(Color::Warn)),
                Some(_) => line.push("·", DIM),
                None => line.push(" ", PLAIN),
            }
        }
        let label = "  · direct scanout";
        if line.width() + label.len() <= self.width {
            line.push(label, DIM);
        }
        lines.push(line);

        let mut line = Line::new();
        for (column, time) in marks {
            line.pad_to(LEFT + column);
            line.push(self.clock_millis(time), DIM);
        }
        lines.push(line);
        lines
    }

    fn presses(&self) -> Vec<Line> {
        let presses = &self.session.presses;
        if !self.session.is_osu() {
            return Vec::new();
        }
        let (Some(typical), Some(slowest)) = (presses.quantile(0.5), self.session.slowest_press)
        else {
            return Vec::new();
        };
        let count = thousands(presses.count().into());
        let head = format!("  {:<24}", format!("Key presses, {count}, in ms"));
        let mut lines = vec![
            Line::styled(head, BOLD).with(format!("{:>10}{:>12}", "typical", "slowest"), DIM),
            self.step_line("", "press to update", typical, Some(slowest)),
        ];
        let clocks = self.session.latest_clocks();
        let delay = clocks.and_then(|clocks| clocks.click_delay_ms);
        // Mouse buttons have no delay, so presses can also be faster than it.
        if let Some(delay) = delay.filter(|delay| *delay > 0. && *delay <= typical) {
            lines.push(self.step_line("├─ ", "Click delay", delay, Some(delay)));
            let rest = self.step_line(
                "└─ ",
                "waits for update",
                typical - delay,
                Some((slowest - delay).max(0.)),
            );
            lines.push(rest);
        }
        lines
    }

    fn settings(&self) -> Vec<Line> {
        let session = self.session;
        let output = &session.output;
        let mut items: Vec<(&str, String, bool)> = Vec::new();
        if session.is_osu() {
            let mut parts = Vec::new();
            if let Some(made) = session.made_per_second() {
                parts.push(format!("makes {made:.0} frames per second"));
            }
            let clocks = session.latest_clocks();
            if let Some(delay) = clocks.and_then(|clocks| clocks.click_delay_ms) {
                parts.push(format!("Click delay {delay:.2} ms"));
            }
            if session.full() {
                if !parts.is_empty() {
                    items.push(("osu!", parts.join(", "), false));
                }
            } else {
                let text = "turn on Frame log in osu-perf to see the steps of osu!";
                items.push(("osu!", text.to_owned(), true));
            }
        }
        let mode = if output.adaptive { "adaptive" } else { "fixed" };
        let headroom = output.headroom_us as f32 / 1000.;
        let start = match output.budget_us {
            Some(us) => format!("starts {:.2} ms before the VBlank", us as f32 / 1000.),
            None => "starts right after the VBlank".to_owned(),
        };
        let scanout = match session.summary.composited {
            0 => "all frames direct scanout".to_owned(),
            drawn => format!("{} composited", plural(drawn, "frame")),
        };
        items.push((
            "niri",
            format!("{mode}, headroom {headroom:.2} ms, {start}, {scanout}"),
            false,
        ));
        let now = session.latest_clocks();
        let temperatures = [
            (
                "CPU",
                now.and_then(|now| now.cpu_temperature),
                session.hottest.0,
            ),
            (
                "GPU",
                now.and_then(|now| now.gpu_temperature),
                session.hottest.1,
            ),
        ];
        let parts: Vec<String> = temperatures
            .into_iter()
            .filter_map(|(name, now, hottest)| {
                let (now, hottest) = (now?, hottest?);
                Some(format!("{name} {now} °C, up to {hottest}"))
            })
            .collect();
        if let Some(sound) = session.sound() {
            let buffer = &sound.buffer;
            let mut text = format!(
                "card {}, {} Hz, buffer {:.2} ms, ",
                buffer.card,
                thousands(buffer.rate.into()),
                buffer.ms(buffer.buffer.into())
            );
            if buffer.shared {
                text.insert_str(0, "sound server, ");
            }
            text += &match sound.ran_out {
                0 => format!("at least {:.2} ms left", sound.left),
                n => format!("cut out {}, which can crackle", plural(n, "time")),
            };
            items.push(("sound", text, sound.ran_out > 0));
        }
        if session.on_battery {
            let text = "on battery, so the CPU and the GPU can be slower";
            items.push(("power", text.to_owned(), true));
        }
        if let Some(now) = now.and_then(|now| now.gpu_memory_mhz) {
            let clocks = session.seconds.iter().filter_map(|s| s.clocks.as_ref());
            let lowest = clocks.filter_map(|clocks| clocks.gpu_memory_mhz).min();
            let mut text = format!("GPU memory {} MHz", thousands(now.into()));
            if let Some(lowest) = lowest.filter(|lowest| *lowest < now) {
                text += &format!(", lowest {}", thousands(lowest.into()));
            }
            items.push(("clocks", text, false));
        }
        if session.gpu_sleeps() {
            let mut text = "the GPU sleeps between frames, so each one takes longer".to_owned();
            if let Some(device) = now.and_then(|now| now.gpu_device.as_deref()) {
                text += ". To keep it awake until a reboot:\n";
                // The file takes a binary number: 0 forbids the sleep.
                text += &format!(
                    r"printf '\0\0\0\0' | sudo tee /sys/kernel/debug/dri/{device}/amdgpu_gfxoff"
                );
            }
            items.push(("sleep", text, true));
        }
        if !parts.is_empty() {
            let is_hot = [session.hottest.0, session.hottest.1]
                .iter()
                .any(|hottest| !hot(*hottest).is_empty());
            let text = if is_hot {
                format!("{}: so hot, they can clock down", parts.join(", "))
            } else {
                parts.join(", ")
            };
            items.push(("heat", text, is_hot));
        }
        let checks = session.results();
        if !checks.is_empty() {
            let warned = |check: &&Check| check.status == "warn" && !check.hint.is_empty();
            match checks.iter().filter(warned).count() as u32 {
                0 => items.push(("doctor", "no warnings".to_owned(), false)),
                n => {
                    let see = if self.interactive {
                        "press d"
                    } else {
                        "see osu-perf doctor"
                    };
                    let text = format!("{}, {see}", plural(n, "tip"));
                    items.push(("doctor", text, true));
                }
            }
        }
        let mut lines = vec![Line::styled("  Settings", BOLD)];
        let count = items.len();
        for (i, (name, text, tip)) in items.into_iter().enumerate() {
            let branch = if i + 1 == count { "└─" } else { "├─" };
            let below = if i + 1 == count { " " } else { "│" };
            for (row, text) in text.lines().enumerate() {
                let start = if row == 0 {
                    format!("  {branch} {name:<9}")
                } else {
                    format!("  {below}{:14}", "")
                };
                let mut line = Line::plain(start);
                match (tip, row) {
                    (true, 0) => line.push(format!("💡 {text}"), color(Color::Tip)),
                    (true, _) => line.push(text, color(Color::Tip)),
                    (false, _) => line.push(text, PLAIN),
                }
                lines.push(line);
            }
        }
        lines
    }

    fn keys(&self) -> Line {
        let text = if self.session.summary.frames == 0 {
            "  d doctor   Ctrl+Q quit"
        } else if self.zoomed {
            "  ←→ frame   n next stutter   Esc back to the column   d doctor   ? all keys   Ctrl+Q quit"
        } else if self.selection.is_some() {
            "  ←→ column   ↑↓ frame in it   n next stutter   Enter frames   Esc back to the whole session   d doctor   ? keys   Ctrl+Q quit"
        } else {
            "  ←→ pick a column   n next stutter   Enter frames   d doctor   ? keys   Ctrl+Q quit"
        };
        Line::styled(text, DIM)
    }

    /// The color for this many milliseconds more than normal.
    fn severity(&self, more: f32) -> Option<Color> {
        match more / self.session.output.refresh().max(0.001) {
            share if share < 0.05 => None,
            share if share < 0.2 => Some(Color::Warn),
            share if share < 0.5 => Some(Color::Bad),
            _ => Some(Color::Worst),
        }
    }

    fn clock_millis(&self, monotonic_us: u64) -> String {
        let millis = self.session.wall.unix_us(monotonic_us) / 1000 % 1000;
        format!("{}.{millis:03}", self.clock(monotonic_us))
    }

    /// The local time of a moment of the monotonic clock.
    fn clock(&self, monotonic_us: u64) -> String {
        let unix = (self.session.wall.unix_us(monotonic_us) / 1_000_000) as libc::time_t;
        // SAFETY: localtime_r fills the struct, for which all zeros are valid too.
        let time = unsafe {
            let mut time = std::mem::zeroed();
            libc::localtime_r(&unix, &mut time);
            time
        };
        format!("{:02}:{:02}:{:02}", time.tm_hour, time.tm_min, time.tm_sec)
    }
}

impl Candle {
    /// The cells from the bottom to the top.
    fn cells(&self, top: f32) -> [char; ROWS] {
        const HALVES: usize = ROWS * 2;
        let mut cells = [' '; ROWS];
        let quantiles = [0., 0.25, 0.75, 1.].map(|share| self.latency.quantile(share));
        let [Some(min), Some(low), Some(high), Some(max)] = quantiles else {
            return cells;
        };
        let half = |ms: f32| (ms / top * HALVES as f32).round() as usize;
        let (min, low, high, max) = (half(min), half(low), half(high), half(max));
        let high = high.max(low + 1);
        let weight = |i: usize| match i {
            i if (low..high).contains(&i) => 2,
            i if (min..max).contains(&i) => 1,
            _ => 0,
        };
        for (row, cell) in cells.iter_mut().enumerate() {
            *cell = match (weight(row * 2 + 1), weight(row * 2)) {
                (1, 1) => '│',
                (2, 2) => '┃',
                (1, 2) => '╽',
                (2, 1) => '╿',
                (0, 1) => '╷',
                (1, 0) => '╵',
                (0, 2) => '╻',
                (2, 0) => '╹',
                _ => ' ',
            };
        }
        if max > HALVES {
            cells[ROWS - 1] = '▲';
        }
        cells
    }

    /// Gray only means that it is outside of maps.
    fn bar_style(&self) -> Style {
        match self.stutter_style() {
            _ if self.outside => DIM,
            DIM => PLAIN,
            style => style,
        }
    }

    fn stutter_style(&self) -> Style {
        match self.longest_stay {
            0 => PLAIN,
            _ if self.only_after_break => DIM,
            stay => color(stay_color(stay)),
        }
    }
}

/// Whether the session still has each frame since this second.
fn keeps_all(session: &Session, first: u64) -> bool {
    let (Some(oldest), Some((start, _))) = (session.frames.front(), session.span()) else {
        return false;
    };
    oldest.shown / 1_000_000 <= first.max(start)
}

/// All frames of these seconds, or the ones which were kept.
pub fn frames_of(session: &Session, first: u64, seconds: u64) -> Vec<Frame> {
    let (from, to) = (first * 1_000_000, (first + seconds) * 1_000_000);
    if keeps_all(session, first) {
        let start = session.frames.partition_point(|frame| frame.shown < from);
        let frames = session.frames.range(start..);
        return frames.take_while(|f| f.shown < to).copied().collect();
    }
    let mut frames: Vec<Frame> = [&session.seconds, &session.outside_seconds]
        .into_iter()
        .flat_map(|list| &list[list.partition_point(|s| s.time < first)..])
        .filter(|second| second.time < first + seconds)
        .flat_map(|second| second.notable.iter().chain(&second.slowest))
        .copied()
        .collect();
    frames.sort_by_key(|frame| frame.shown);
    frames.dedup();
    frames
}

/// 1st, 2nd, 3rd, 4th, 11th, 21st, …
fn ordinal(n: u64) -> String {
    let suffix = match (n % 10, n % 100) {
        (_, 11..=13) => "th",
        (1, _) => "st",
        (2, _) => "nd",
        (3, _) => "rd",
        _ => "th",
    };
    format!("{}{suffix}", thousands(n))
}

/// Chips clock down near their limit, which is about 95 to 105 °C.
fn hot(temperature: Option<u32>) -> String {
    let hot = temperature.filter(|temperature| *temperature >= 90);
    hot.map_or(String::new(), |hot| format!(", and got {hot} °C hot"))
}

fn freeze_reason(frame: &Frame) -> String {
    let steps = frame.steps();
    let gap = frame.gap as f32 / 1000.;
    if frame.full {
        let slow = [
            (UPDATES, "an update took"),
            (DRAWS, "drawing took"),
            (GPU, "the GPU took"),
        ];
        for (step, text) in slow {
            if steps[step] > gap * 0.5 {
                return format!("{text} {:.0} ms", steps[step]);
            }
        }
        return "reason unknown: no step was slow".to_owned();
    }
    "reason unknown".to_owned()
}

fn stay_color(stay: u16) -> Color {
    match stay {
        0..=2 => Color::Warn,
        3..=5 => Color::Bad,
        _ => Color::Worst,
    }
}

fn axis(row: usize, top: f32) -> Line {
    let label = match row {
        _ if row == ROWS - 1 => format!("{top:.1} ms"),
        _ if row == ROWS / 2 - 1 => format!("{:.1} ms", top / 2.),
        0 => "0".to_owned(),
        _ => return Line::styled(format!("{:>LEFT$}", "│"), DIM),
    };
    Line::styled(format!("{label:>12} ┤"), DIM)
}

fn bar(level: usize) -> char {
    ['▁', '▂', '▃', '▄', '▅', '▆', '▇', '█'][level.min(7)]
}

pub fn plural(count: u32, thing: &str) -> String {
    let count_text = thousands(count.into());
    if count == 1 {
        format!("{count_text} {thing}")
    } else {
        format!("{count_text} {thing}s")
    }
}

pub fn thousands(number: u64) -> String {
    let digits = number.to_string();
    let mut out = String::new();
    for (i, digit) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(digit);
    }
    out
}

fn help() -> Vec<Line> {
    let keys = [
        (
            "← →",
            "pick the column before or after; in single frames, the frame before or after",
        ),
        (
            "↑ ↓",
            "a faster or slower frame, then on to the previous or next column",
        ),
        ("n N", "the next or previous stutter"),
        ("Enter", "single frames: one column is one refresh"),
        (
            "Esc",
            "go back: from single frames to the column, then to the whole session",
        ),
        (
            "d",
            "check the settings of the system and of osu!, as osu-perf doctor does",
        ),
        ("?", "these keys"),
        ("Ctrl+Q", "quit"),
    ];
    let mut lines = vec![Line::styled("  Keys", BOLD)];
    for (key, text) in keys {
        lines.push(Line::plain(format!("  {key:<8}{text}")));
    }
    lines.push(Line::new());
    lines.push(Line::plain(
        "  The panel records while the game has the focus.",
    ));
    lines.push(Line::plain(
        "  A selection ends when you go back to the game.",
    ));
    lines
}
