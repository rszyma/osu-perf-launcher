//! `osu-perf doctor --live`: shows the way of each frame of a game to the screen, and what makes
//! it stutter.

mod input;
mod session;
mod sources;
mod text;
mod view;

use std::fs::{self, File};
use std::io::{self, IsTerminal, Write};
use std::path::PathBuf;
use std::process::{Child, ExitCode};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread;
use std::time::{Duration, Instant};

use crossterm::cursor::{Hide, MoveTo, Show};
use crossterm::event::{self, KeyCode, KeyEvent, KeyEventKind, KeyModifiers};
use crossterm::terminal::{
    BeginSynchronizedUpdate, Clear, ClearType, EndSynchronizedUpdate, EnterAlternateScreen,
    LeaveAlternateScreen,
};
use crossterm::{execute, queue, terminal};
use session::{Frame, Session};
use view::{Candles, DoctorPage, Selection, View};

const USAGE: &str = "\
usage: osu-perf doctor --live [FILE] [--record FILE] [--osu-log FILE] [--app APP_ID] [--print]

Shows how the frames of osu! get to the screen while you play, and what makes it stutter.
Start it, play, then come back to this window: it records while the game has the focus.

  FILE            show a recording instead
  --record FILE   also write what it reads to FILE, to look at it again or to send it
  --osu-log FILE  osu!'s frame log (default: $OSU_FRAMEWORK_FRAME_LOG, or the launcher's)
  --app APP_ID    another game instead of osu!
  --print         print the panel once at the end, without keys
  --ready FILE    write to FILE when the panel starts, for scripts

It asks niri for its frames. When niri runs as another user, it does that with sudo.
The output of `niri msg --json render-times` can also come through a pipe.";

pub enum Event {
    Line(String),
    /// The doctor is done.
    Checked,
    /// niri or the recording ended.
    End,
    Key(KeyEvent),
    Resize,
}

#[derive(Default)]
struct Args {
    file: Option<PathBuf>,
    record: Option<PathBuf>,
    osu_log: Option<PathBuf>,
    app: Option<String>,
    print: bool,
    ready: Option<PathBuf>,
}

fn parse_args() -> Result<Option<Args>, String> {
    let mut args = Args::default();
    let mut rest = std::env::args().skip(1);
    while let Some(arg) = rest.next() {
        let mut value = || rest.next().ok_or(format!("{arg} needs a value"));
        match arg.as_str() {
            "-h" | "--help" => return Ok(None),
            "--record" => args.record = Some(value()?.into()),
            "--osu-log" => args.osu_log = Some(value()?.into()),
            "--app" => args.app = Some(value()?),
            "--print" => args.print = true,
            "--ready" => args.ready = Some(value()?.into()),
            option if option.starts_with('-') && option != "-" => {
                return Err(format!("unknown option {option}"));
            }
            _ if args.file.is_none() => args.file = Some(arg.into()),
            _ => return Err(format!("only one FILE, not also {arg}")),
        }
    }
    Ok(Some(args))
}

fn main() -> ExitCode {
    let args = match parse_args() {
        Ok(Some(args)) => args,
        Ok(None) => {
            println!("{USAGE}");
            return ExitCode::SUCCESS;
        }
        Err(error) => {
            eprintln!("osu-perf-live: {error}\n\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    match run(args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("osu-perf-live: {error}");
            ExitCode::FAILURE
        }
    }
}

fn default_osu_log() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("OSU_FRAMEWORK_FRAME_LOG") {
        return Some(path.into());
    }
    Some(user_dir("XDG_CACHE_HOME", ".cache")?.join("osu-perf/frames.jsonl"))
}

fn user_dir(variable: &str, in_home: &str) -> Option<PathBuf> {
    match std::env::var_os(variable).filter(|dir| !dir.is_empty()) {
        Some(dir) => Some(dir.into()),
        None => Some(PathBuf::from(std::env::var_os("HOME")?).join(in_home)),
    }
}

fn run(args: Args) -> Result<(), String> {
    let file = args.file.filter(|file| file.as_os_str() != "-");
    let live = file.is_none();
    let interactive = !args.print && io::stdout().is_terminal();
    let (events, received) = mpsc::channel();

    let mut niri = Niri(None);
    if let Some(path) = &file {
        let recording = File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
        sources::read_lines(recording, events.clone());
    } else if !io::stdin().is_terminal() {
        sources::read_lines(io::stdin(), events.clone());
    } else {
        let mut child = sources::start_niri().map_err(|e| format!("cannot run niri: {e}"))?;
        let output = child.stdout.take().expect("stdout is a pipe");
        niri.0 = Some(child);
        sources::read_lines(output, events.clone());
    }

    let focused = Arc::new(AtomicBool::new(false));
    if live {
        if let Some(path) = args.osu_log.or_else(default_osu_log) {
            sources::follow_osu(path, events.clone());
        }
        sources::sample_clocks(focused.clone(), events.clone());
    } else if let Some(path) = args.osu_log {
        let log = File::open(&path).map_err(|e| format!("{}: {e}", path.display()))?;
        for line in io::read_to_string(log).unwrap_or_default().lines() {
            let _ = events.send(Event::Line(line.to_owned()));
        }
    }
    let record = match &args.record {
        Some(path) => Some(File::create(path).map_err(|e| format!("{}: {e}", path.display()))?),
        None => None,
    };

    // The launcher asks for it, and waits for osu! after the panel.
    let from_launcher = args.ready.is_some();
    let session = Session::new(args.app);
    let mut app = App {
        last_latency: LastLatency::load(),
        session,
        selection: None,
        zoomed: false,
        help: false,
        doctor: None,
        live,
        checking: false,
        check: false,
        size: (0, 0),
    };
    let mut state = Loop {
        live,
        interactive,
        focused,
        record,
        checked: false,
        bad_lines: 0,
        last_bad: String::new(),
        ready: args.ready,
        screen: None,
    };
    let result = state.run(&mut app, &events, &received);
    drop(state.screen.take());
    drop(niri);
    result.map_err(|e| e.to_string())?;

    app.session.finish();
    app.selection = None;
    app.help = false;
    app.doctor = None;
    if from_launcher && interactive && sources::osu_runs() {
        app.last_latency.update(&app.session, live);
        eprintln!(
            "osu-perf: the live view is closed, but osu! still runs.\n\
             osu-perf: this window waits until you quit osu!, to give the sound card back.\n\
             osu-perf: to open it again: osu-perf doctor --live, in another terminal"
        );
        return Ok(());
    }
    let (width, height) = if interactive {
        terminal::size().unwrap_or((160, 60))
    } else {
        (160, u16::MAX)
    };
    app.size = (width.into(), height.into());
    let frames = app.session.summary.frames + app.session.outside.frames;
    if frames == 0 && state.bad_lines > 0 {
        let lines = view::plural(state.bad_lines, "line");
        return Err(format!(
            "could not read {lines}, the last: {}",
            state.last_bad
        ));
    }
    let colors = io::stdout().is_terminal() && std::env::var_os("NO_COLOR").is_none();
    let mut out = String::new();
    for line in app.view(false).draw() {
        out.push_str(&line.render(app.size.0, colors));
        out.push('\n');
    }
    let _ = io::stdout().write_all(out.as_bytes());
    app.last_latency.update(&app.session, live);
    Ok(())
}

/// Stops `niri msg` at the end.
struct Niri(Option<Child>);

impl Drop for Niri {
    fn drop(&mut self) {
        if let Some(child) = &mut self.0 {
            // sudo runs as root. Its niri stops at its next line, as nobody reads it.
            if child.kill().is_ok() {
                let _ = child.wait();
            }
        }
    }
}

/// The alternate screen, which ends also when the panel panics.
struct Screen;

impl Screen {
    fn new(events: mpsc::Sender<Event>) -> io::Result<Self> {
        terminal::enable_raw_mode()?;
        let screen = Self;
        execute!(io::stdout(), EnterAlternateScreen, Hide)?;
        thread::spawn(move || {
            loop {
                let event = match event::read() {
                    Ok(event::Event::Key(key)) if key.kind != KeyEventKind::Release => {
                        Event::Key(key)
                    }
                    Ok(event::Event::Resize(..)) => Event::Resize,
                    Ok(_) => continue,
                    Err(_) => return,
                };
                if events.send(event).is_err() {
                    return;
                }
            }
        });
        Ok(screen)
    }
}

impl Drop for Screen {
    fn drop(&mut self) {
        let _ = execute!(io::stdout(), Show, LeaveAlternateScreen);
        let _ = terminal::disable_raw_mode();
    }
}

struct Loop {
    live: bool,
    interactive: bool,
    focused: Arc<AtomicBool>,
    record: Option<File>,
    /// Whether the doctor ran since the game started.
    checked: bool,
    bad_lines: u32,
    /// Such as an error of niri.
    last_bad: String,
    ready: Option<PathBuf>,
    screen: Option<Screen>,
}

impl Loop {
    fn run(
        &mut self,
        app: &mut App,
        events: &mpsc::Sender<Event>,
        received: &mpsc::Receiver<Event>,
    ) -> io::Result<()> {
        const REDRAW: Duration = Duration::from_secs(1);
        let mut drawn: Option<Instant> = None;
        let mut dirty = false;
        let mut queued = None;
        loop {
            // Without news, there is nothing to draw, so nothing wakes up.
            let wait = match drawn {
                Some(drawn) if dirty => REDRAW.saturating_sub(drawn.elapsed()),
                _ if dirty => Duration::ZERO,
                _ => Duration::from_secs(3600),
            };
            let mut now = false;
            let event = match queued.take() {
                Some(event) => Ok(event),
                None => received.recv_timeout(wait),
            };
            match event {
                Ok(Event::Line(line)) => {
                    let good = self.add_line(app, &line, events);
                    dirty |= good;
                    // sudo asks for the password in this terminal until niri's first line.
                    if good && self.interactive && self.screen.is_none() {
                        self.screen = Some(Screen::new(events.clone())?);
                        if let Some(ready) = self.ready.take() {
                            fs::write(ready, "ready\n")?;
                        }
                    }
                    // Take all there is before drawing.
                    if drawn.is_some_and(|drawn| drawn.elapsed() < REDRAW) || !self.interactive {
                        continue;
                    }
                }
                Ok(Event::End) => {
                    app.session.finish();
                    if !self.interactive || self.screen.is_none() {
                        return Ok(());
                    }
                    now = true;
                }
                Ok(Event::Key(key)) => {
                    // A plain key would be too easy to press by accident while osu! runs.
                    let quit = matches!(key.code, KeyCode::Char('q' | 'c'))
                        && key.modifiers.contains(KeyModifiers::CONTROL);
                    if quit {
                        return Ok(());
                    }
                    app.press(key.code);
                    if std::mem::take(&mut app.check) {
                        app.run_doctor(events);
                    }
                    // While a key is held, only the last of the waiting presses needs to be drawn.
                    queued = received.try_recv().ok();
                    dirty = true;
                    now = !matches!(queued, Some(Event::Key(_)));
                }
                Ok(Event::Resize) => now = true,
                Ok(Event::Checked) => {
                    app.checking = false;
                    now = app.doctor.is_some();
                }
                Err(RecvTimeoutError::Timeout) => now = dirty,
                Err(RecvTimeoutError::Disconnected) => return Ok(()),
            }
            if self.interactive && self.screen.is_some() && (now || drawn.is_none()) {
                app.draw()?;
                drawn = Some(Instant::now());
                dirty = false;
            }
        }
    }

    /// Returns whether the line came from a source.
    fn add_line(&mut self, app: &mut App, line: &str, events: &mpsc::Sender<Event>) -> bool {
        if let Some(record) = &mut self.record {
            let _ = writeln!(record, "{line}");
        }
        match input::parse(line) {
            Ok(Some(input)) => app.session.add(input),
            Ok(None) if line.trim().is_empty() => return false,
            Ok(None) | Err(_) => {
                self.bad_lines += 1;
                self.last_bad = line.chars().filter(|c| !c.is_control()).take(200).collect();
                return false;
            }
        }
        let focused = app.session.focused;
        let was_focused = self.focused.swap(focused, Ordering::Relaxed);
        let ended = app.session.ended.take();
        if ended.is_some() || (focused && !was_focused) {
            app.selection = None;
            app.zoomed = false;
            app.doctor = None;
        }
        if let Some(ended) = ended {
            app.last_latency.update(&ended, self.live);
            self.checked = false;
        }
        if self.live && !focused && !self.checked && app.session.summary.frames > 0 {
            self.checked = true;
            app.run_doctor(events);
        }
        true
    }
}

struct App {
    session: Session,
    selection: Option<Selection>,
    zoomed: bool,
    help: bool,
    /// The first line of the doctor's page, if it is open.
    doctor: Option<usize>,
    /// Whether the checks tell about now, unlike in a recording.
    live: bool,
    /// Whether the doctor runs.
    checking: bool,
    /// Whether it has to run again.
    check: bool,
    last_latency: LastLatency,
    size: (usize, usize),
}

impl App {
    fn view(&self, interactive: bool) -> View<'_> {
        View {
            session: &self.session,
            selection: self.selection,
            zoomed: self.zoomed,
            help: self.help,
            doctor: self.doctor.map(|first| DoctorPage {
                first,
                live: self.live,
                checking: self.checking,
            }),
            interactive,
            last_latency: self.last_latency.of(&self.session),
            width: self.size.0,
            height: self.size.1,
        }
    }

    fn draw(&mut self) -> io::Result<()> {
        let (width, height) = terminal::size()?;
        self.size = (width.into(), height.into());
        let colors = std::env::var_os("NO_COLOR").is_none();
        let mut out = io::stdout().lock();
        queue!(out, BeginSynchronizedUpdate, MoveTo(0, 0))?;
        let lines = self.view(true).draw();
        for (row, line) in lines.iter().take(self.size.1).enumerate() {
            // Not after the line: the cursor can still be on its last cell.
            queue!(out, MoveTo(0, row as u16), Clear(ClearType::UntilNewLine))?;
            write!(out, "{}", line.render(self.size.0, colors))?;
        }
        if lines.len() < self.size.1 {
            queue!(
                out,
                MoveTo(0, lines.len() as u16),
                Clear(ClearType::FromCursorDown)
            )?;
        }
        queue!(out, EndSynchronizedUpdate)?;
        out.flush()
    }

    fn run_doctor(&mut self, events: &mpsc::Sender<Event>) {
        if !std::mem::replace(&mut self.checking, true) {
            sources::run_doctor(events.clone());
        }
    }

    /// Scrolls or closes the doctor's page.
    fn press_in_doctor(&mut self, first: usize, key: KeyCode) {
        let page = self.size.1.saturating_sub(view::DOCTOR_FRAME).max(1);
        let last = self.view(true).doctor_lines().len().saturating_sub(page);
        let first = match key {
            KeyCode::Esc | KeyCode::Char('d') => {
                self.doctor = None;
                return;
            }
            KeyCode::Char('r') => {
                self.check = self.live;
                first
            }
            KeyCode::Up | KeyCode::Char('k') => first.min(last).saturating_sub(1),
            KeyCode::Down | KeyCode::Char('j') => first + 1,
            KeyCode::PageUp => first.min(last).saturating_sub(page),
            KeyCode::PageDown | KeyCode::Char(' ') => first + page,
            KeyCode::Home => 0,
            KeyCode::End => last,
            _ => first,
        };
        self.doctor = Some(first.min(last));
    }

    fn press(&mut self, key: KeyCode) {
        if self.help {
            self.help = false;
            return;
        }
        if let Some(first) = self.doctor {
            return self.press_in_doctor(first, key);
        }
        match key {
            KeyCode::Char('d') => {
                self.doctor = Some(0);
                self.check = self.live;
            }
            KeyCode::Char('?') => self.help = true,
            KeyCode::Left | KeyCode::Char('h') => self.step(-1),
            KeyCode::Right | KeyCode::Char('l') => self.step(1),
            KeyCode::Up | KeyCode::Char('k') if !self.zoomed => self.rank(1),
            KeyCode::Down | KeyCode::Char('j') if !self.zoomed => self.rank(-1),
            KeyCode::Char('n') => self.next_stutter(true),
            KeyCode::Char('N') => self.next_stutter(false),
            KeyCode::Enter => {
                if self.selection.is_none() {
                    self.step(-1);
                }
                let shown = self.selection.map(|selection| selection.frame);
                if let Some(frame) = shown.filter(|f| self.frame_index(f.shown).is_some()) {
                    self.select(frame);
                    self.zoomed = true;
                }
            }
            KeyCode::Esc if self.zoomed => self.zoomed = false,
            KeyCode::Esc => self.selection = None,
            _ => {}
        }
    }

    /// Selects the candle before or after, or the frame when zoomed in.
    fn step(&mut self, by: isize) {
        if self.zoomed {
            let index = self.selection.and_then(|s| self.frame_index(s.frame.shown));
            let next = index.and_then(|index| index.checked_add_signed(by));
            if let Some(frame) = next.and_then(|next| self.session.frames.get(next)) {
                self.select(*frame);
            }
            return;
        }
        let candles = Candles::new(&self.session, view::candle_columns(self.size.0));
        if candles.list.is_empty() {
            return;
        }
        let selected = self.selection.and_then(|s| candles.column(s.second));
        let mut column = match selected {
            Some(column) => column.checked_add_signed(by),
            // After a map, the game is in a menu.
            None => {
                let in_map = candles.list.iter().rposition(|candle| !candle.outside);
                in_map.or(Some(candles.list.len() - 1))
            }
        };
        // Breaks have nothing to look at.
        while let Some(i) = column.filter(|i| *i < candles.list.len()) {
            if !candles.is_empty(i) {
                let frames = candles.frames(&self.session, i, None);
                let full = self.session.full();
                let frame = frames
                    .iter()
                    .max_by_key(|f| (f.lost, f.full == full, f.latency_us(full)))
                    .copied();
                if let Some(frame) = frame {
                    self.select(frame);
                }
                return;
            }
            column = i.checked_add_signed(by);
        }
    }

    /// Selects a slower (-1) or faster (1) frame of the same candle. After its slowest frame comes
    /// the fastest of the next candle, so the numbers of the frames go on.
    fn rank(&mut self, by: isize) {
        let Some(selection) = self.selection else {
            return self.step(-1);
        };
        let candles = Candles::new(&self.session, view::candle_columns(self.size.0));
        let Some(mut column) = candles.column(selection.second) else {
            return;
        };
        let shown = selection.frame.shown;
        let ranked = |column: usize| candles.ranked_frames(&self.session, column, shown);
        let frames = ranked(column);
        let index = frames.iter().position(|frame| frame.shown == shown);
        let next = index.and_then(|index| index.checked_add_signed(by));
        let mut next = next.and_then(|next| frames.get(next)).copied();
        while next.is_none() {
            // Breaks have no frames.
            column = match column.checked_add_signed(-by) {
                Some(column) if column < candles.list.len() => column,
                _ => return,
            };
            let frames = ranked(column);
            next = if by < 0 {
                frames.last()
            } else {
                frames.first()
            }
            .copied();
        }
        if let Some(frame) = next {
            self.select(frame);
        }
    }

    fn next_stutter(&mut self, forward: bool) {
        let mut stutters: Vec<Frame> = self
            .session
            .seconds
            .iter()
            .flat_map(|second| &second.notable)
            .copied()
            .collect();
        if !forward {
            stutters.reverse();
        }
        let selected = self.selection.map(|selection| selection.frame.shown);
        let next = stutters.iter().find(|frame| match selected {
            None => true,
            Some(shown) if forward => frame.shown > shown,
            Some(shown) => frame.shown < shown,
        });
        if let Some(frame) = next {
            self.select(*frame);
            self.zoomed &= self.frame_index(frame.shown).is_some();
        }
    }

    fn select(&mut self, frame: Frame) {
        self.selection = Some(Selection {
            second: frame.shown / 1_000_000,
            frame,
        });
    }

    fn frame_index(&self, shown: u64) -> Option<usize> {
        self.session
            .frames
            .binary_search_by_key(&shown, |frame| frame.shown)
            .ok()
    }
}

/// The typical latency of the session before, at the same refresh rate.
struct LastLatency(Option<(u32, f32)>);

impl LastLatency {
    fn path() -> Option<PathBuf> {
        let state = user_dir("XDG_STATE_HOME", ".local/state")?;
        Some(state.join("osu-perf-launcher/live-latency"))
    }

    fn load() -> Self {
        let text = Self::path().and_then(|path| fs::read_to_string(path).ok());
        Self(text.and_then(|text| {
            let (refresh, latency) = text.trim().split_once(' ')?;
            Some((refresh.parse().ok()?, latency.parse().ok()?))
        }))
    }

    fn of(&self, session: &Session) -> Option<f32> {
        let (refresh, latency) = self.0?;
        let same = refresh.abs_diff(session.output.refresh_us) < 50;
        (same && session.rates.len() == 1 && session.is_osu() && session.full()).then_some(latency)
    }

    /// Compares the next session with this one, if it was long enough to mean something.
    fn update(&mut self, session: &Session, save: bool) {
        let long = session.seconds.len() >= 30;
        let Some(latency) = session.typical_latency() else {
            return;
        };
        if !long || session.rates.len() != 1 || !session.is_osu() || !session.full() {
            return;
        }
        self.0 = Some((session.output.refresh_us, latency));
        if let Some(path) = Self::path().filter(|_| save) {
            let _ = path.parent().map(fs::create_dir_all);
            let text = format!("{} {latency:.3}\n", session.output.refresh_us);
            let _ = fs::write(path, text);
        }
    }
}
