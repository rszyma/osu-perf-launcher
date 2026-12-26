//! Threads which send the lines of each source.

use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::thread;
use std::time::Duration;

use crate::Event;
use crate::input::{Clocks, SoundBuffer};

/// Starts `niri msg`, which prints a line per second. Its errors come as lines too.
///
/// When niri runs as another user, only that user can open its socket, so sudo asks for a password.
pub fn start_niri() -> io::Result<Child> {
    let mut command = if std::env::var_os("NIRI_SOCKET").is_some() {
        let mut command = Command::new("sh");
        command.args(["-c", "exec niri msg --json render-times 2>&1"]);
        command
    } else {
        let user = other_niri().ok_or_else(|| {
            io::Error::new(io::ErrorKind::NotFound, "no niri runs on this computer")
        })?;
        eprintln!(
            "niri runs as another user (uid {user}). sudo can ask for your password, to read its frames."
        );
        let script = r#"for NIRI_SOCKET in "/run/user/$1"/niri.*.sock; do
            export NIRI_SOCKET
            exec "$2" msg --json render-times 2>&1
        done"#;
        let mut command = Command::new("sudo");
        command.args(["-u", &format!("#{user}"), "sh", "-c", script, "sh"]);
        command.arg(user.to_string()).arg(find_niri());
        command
    };
    command.stdin(Stdio::null()).stdout(Stdio::piped()).spawn()
}

/// The user of a running niri.
fn other_niri() -> Option<u32> {
    let mut processes = fs::read_dir("/proc").ok()?.flatten();
    processes.find_map(|entry| {
        let is_niri = read(&entry.path().join("comm")).as_deref() == Some("niri");
        is_niri
            .then(|| entry.metadata().ok())?
            .map(|data| data.uid())
    })
}

/// sudo can have another PATH.
fn find_niri() -> PathBuf {
    let path = std::env::var_os("PATH").unwrap_or_default();
    std::env::split_paths(&path)
        .map(|dir| dir.join("niri"))
        .find(|niri| niri.is_file())
        .unwrap_or_else(|| "niri".into())
}

/// Sends the lines of niri, or of a recording.
pub fn read_lines(source: impl Read + Send + 'static, events: Sender<Event>) {
    thread::spawn(move || {
        for line in BufReader::new(source).split(b'\n') {
            let Ok(line) = line else { break };
            let line = String::from_utf8_lossy(&line).into_owned();
            if events.send(Event::Line(line)).is_err() {
                return;
            }
        }
        let _ = events.send(Event::End);
    });
}

/// Follows osu!'s frame log, also when osu! starts again and truncates it.
pub fn follow_osu(path: PathBuf, events: Sender<Event>) {
    thread::spawn(move || {
        let mut position = None;
        loop {
            if let Ok(lines) = read_new(&path, &mut position) {
                for line in lines {
                    if events.send(Event::Line(line)).is_err() {
                        return;
                    }
                }
            }
            thread::sleep(Duration::from_secs(1));
        }
    });
}

/// The complete lines after `position`. The first time, only the ones of the last seconds.
fn read_new(path: &Path, position: &mut Option<u64>) -> io::Result<Vec<String>> {
    const RECENT: u64 = 200_000;
    let mut file = File::open(path)?;
    let len = file.metadata()?.len();
    let mut in_line = false;
    let start = match *position {
        Some(position) if position <= len => position,
        Some(_) => 0,
        None => {
            in_line = len > RECENT;
            len.saturating_sub(RECENT)
        }
    };
    file.seek(SeekFrom::Start(start))?;
    let mut reader = BufReader::new(file);
    let mut position_now = start;
    let mut lines = Vec::new();
    loop {
        let mut line = Vec::new();
        let read = reader.read_until(b'\n', &mut line)?;
        if line.last() != Some(&b'\n') {
            break;
        }
        position_now += read as u64;
        if !std::mem::take(&mut in_line) {
            lines.push(String::from_utf8_lossy(&line).trim_end().to_owned());
        }
    }
    *position = Some(position_now);
    Ok(lines)
}

/// Samples the clocks about once per second while the game has the focus. The time shifts by a few
/// milliseconds, so that the samples do not all come at the same time after a frame.
pub fn sample_clocks(focused: Arc<AtomicBool>, events: Sender<Event>) {
    thread::spawn(move || {
        let gpu = find_gpu();
        let mut pid = None;
        let mut sound = SoundProbe::default();
        for shift in (0..8).cycle() {
            for _ in 0..20 {
                thread::sleep(Duration::from_millis(50));
                sound.watch();
            }
            thread::sleep(Duration::from_millis(3 * shift));
            if !focused.load(Ordering::Relaxed) {
                sound = SoundProbe::default();
                continue;
            }
            pid = pid.filter(|pid| is_osu(*pid)).or_else(find_osu);
            let clocks = Clocks {
                sound: sound.sample(Path::new("/proc/asound"), |card, device, thread| {
                    pid.is_some_and(|pid| plays_on(pid, card, device, thread))
                }),
                ..read_clocks(pid, gpu.as_deref())
            };
            let line = clocks.to_line();
            if events.send(Event::Line(line)).is_err() {
                return;
            }
        }
    });
}

/// Runs the checks of the doctor. They take a while, so not while the game has the focus.
/// `Event::Checked` comes after their result, also if there is none.
pub fn run_doctor(events: Sender<Event>) {
    let Some(doctor) = std::env::var_os("OSU_PERF_DOCTOR") else {
        let _ = events.send(Event::Checked);
        return;
    };
    thread::spawn(move || {
        let output = Command::new(doctor)
            .arg("--json")
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output();
        if let Ok(output) = output {
            let line = String::from_utf8_lossy(&output.stdout).trim().to_owned();
            let _ = events.send(Event::Line(line));
        }
        let _ = events.send(Event::Checked);
    });
}

fn read_clocks(pid: Option<u32>, gpu: Option<&Path>) -> Clocks {
    let cpus = pid.map(game_cpus).unwrap_or_default();
    let cpufreq = |cpu: u32, file: &str| {
        read(Path::new(&format!(
            "/sys/devices/system/cpu/cpu{cpu}/cpufreq/{file}"
        )))
    };
    let mhz: Vec<u32> = cpus
        .iter()
        .filter_map(|cpu| cpufreq(*cpu, "scaling_cur_freq")?.parse::<u32>().ok())
        .map(|khz| khz / 1000)
        .collect();
    let any = cpus.first().copied().unwrap_or(0);
    let gpu_mhz = gpu.and_then(gpu_mhz);
    let gpu_level = gpu.and_then(|gpu| read(&gpu.join("device/power_dpm_force_performance_level")));
    Clocks {
        monotonic_us: monotonic_us(),
        cpu_mhz: (!mhz.is_empty()).then(|| mhz.iter().sum::<u32>() / mhz.len() as u32),
        cpu_driver: cpufreq(any, "scaling_driver"),
        governor: cpufreq(any, "scaling_governor"),
        energy_preference: cpufreq(any, "energy_performance_preference"),
        gpu_mhz: gpu_mhz.filter(|mhz| *mhz > 0),
        gpu_asleep: gpu_mhz.filter(|_| gpu_level.is_some()).map(|mhz| mhz == 0),
        gpu_device: gpu.and_then(pci_name),
        gpu_memory_mhz: gpu.and_then(gpu_memory_mhz),
        cpu_temperature: cpu_temperature(Path::new("/sys/class/hwmon")),
        on_battery: on_battery(Path::new("/sys/class/power_supply")),
        gpu_temperature: gpu.and_then(|gpu| temperature_in(&gpu.join("device/hwmon"), |_| true)),
        gpu_level,
        click_delay_ms: pid.and_then(click_delay),
        sound: None,
    }
}

/// Follows the sound card which plays.
#[derive(Default)]
struct SoundProbe {
    playing: Option<Playing>,
    /// How often the sound started again since the last sample.
    cuts: u32,
    /// The least that was left since then.
    left: Option<i64>,
}

/// A device which plays, or is about to.
struct Playing {
    sound: SoundBuffer,
    status: PathBuf,
    /// When the sound started, or when it stopped if it does not run.
    started: String,
    state: String,
}

impl SoundProbe {
    /// None the first time, as the kernel tells the least that was left since the last time someone
    /// asked. `is_game` gets a card, a device and the thread which opened it.
    fn sample(
        &mut self,
        root: &Path,
        is_game: impl Fn(u32, u32, u32) -> bool,
    ) -> Option<SoundBuffer> {
        self.watch();
        let mut playing = playing_devices(root, is_game);
        // After the sound cut out, osu! prepares the card before it plays again. When the sound server
        // prepares one, it has nothing to play.
        let same = |now: &Playing| {
            let last = self.playing.as_ref();
            last.is_some_and(|last| last.status == now.status)
        };
        playing.retain(|now| now.state != "PREPARED" || same(now) && !now.sound.shared);
        // Without an own card, osu! plays through the sound server.
        playing.sort_by_key(|now| (now.sound.shared, now.sound.card, now.sound.device));
        let Some(mut now) = playing.into_iter().next() else {
            *self = SoundProbe::default();
            return None;
        };
        if !same(&now) {
            *self = SoundProbe {
                playing: Some(now),
                ..SoundProbe::default()
            };
            return None;
        }
        if let Some(last) = &self.playing {
            now.started.clone_from(&last.started);
        }
        let mut sound = now.sound.clone();
        sound.cuts = std::mem::take(&mut self.cuts);
        sound.left = self.left.take().unwrap_or(sound.buffer.into());
        self.playing = Some(now);
        Some(sound)
    }

    /// Counts when the sound started again. It can cut out many times per second, so this runs more
    /// often than the samples.
    fn watch(&mut self) {
        let Some(playing) = &mut self.playing else {
            return;
        };
        let Some(status) = read(&playing.status) else {
            return;
        };
        // After a cut, the time is first the one of the stop. The cut counts when it plays again.
        if field(&status, "state").as_deref() != Some("RUNNING") {
            return;
        }
        if let Some(started) = field(&status, "trigger_time")
            && started != playing.started
        {
            self.cuts += 1;
            playing.started = started;
        }
        if let Some(free) = field(&status, "avail_max").and_then(|free| free.parse::<i64>().ok()) {
            let left = i64::from(playing.sound.buffer) - free;
            self.left = Some(self.left.map_or(left, |least| least.min(left)));
        }
    }
}

fn field(text: &str, name: &str) -> Option<String> {
    text.lines().find_map(|line| {
        let (field, value) = line.split_once(':')?;
        (field.trim() == name).then(|| value.trim().to_owned())
    })
}

fn playing_devices(root: &Path, is_game: impl Fn(u32, u32, u32) -> bool) -> Vec<Playing> {
    // There are also links to the cards, with their names.
    let numbered = |dir: &Path, before: &str, after: &str| -> Vec<(u32, PathBuf)> {
        let entries = fs::read_dir(dir).into_iter().flatten().flatten();
        entries
            .filter_map(|entry| {
                let name = entry.file_name().into_string().ok()?;
                let number = name.strip_prefix(before)?.strip_suffix(after)?;
                Some((number.parse().ok()?, entry.path()))
            })
            .collect()
    };
    let number = |text: &str, name: &str| -> Option<u32> {
        field(text, name)?.split(' ').next()?.parse().ok()
    };
    let mut playing = Vec::new();
    for (card, path) in numbered(root, "card", "") {
        for (device, path) in numbered(&path, "pcm", "p") {
            for (_, path) in numbered(&path, "sub", "") {
                let device = || {
                    let status = read(&path.join("status"))?;
                    let params = read(&path.join("hw_params"))?;
                    let state = field(&status, "state")?;
                    if !matches!(&state[..], "RUNNING" | "XRUN" | "PREPARED") {
                        return None;
                    }
                    let thread = number(&status, "owner_pid").unwrap_or(0);
                    let sound = SoundBuffer {
                        card,
                        device,
                        shared: !is_game(card, device, thread),
                        rate: number(&params, "rate")?,
                        period: number(&params, "period_size")?,
                        buffer: number(&params, "buffer_size")?,
                        ..SoundBuffer::default()
                    };
                    Some(Playing {
                        sound,
                        status: path.join("status"),
                        started: field(&status, "trigger_time")?,
                        state,
                    })
                };
                playing.extend(device());
            }
        }
    }
    playing
}

/// Whether the process has this sound card open.
fn plays_on(pid: u32, card: u32, device: u32, thread: u32) -> bool {
    if Path::new(&format!("/proc/{pid}/task/{thread}")).exists() {
        return true;
    }
    let file = PathBuf::from(format!("/dev/snd/pcmC{card}D{device}p"));
    let files = fs::read_dir(format!("/proc/{pid}/fd"))
        .into_iter()
        .flatten();
    files
        .flatten()
        .any(|entry| fs::read_link(entry.path()).is_ok_and(|link| link == file))
}

/// Whether the computer runs from its battery, if it has one.
fn on_battery(supplies: &Path) -> Option<bool> {
    let mut found = None;
    for supply in fs::read_dir(supplies).ok()?.flatten() {
        let file = |name: &str| read(&supply.path().join(name));
        // The batteries of mice and headsets have the scope "Device".
        if file("type").as_deref() == Some("Battery") && file("scope").as_deref() != Some("Device")
        {
            let discharging = file("status").as_deref() == Some("Discharging");
            found = Some(found == Some(true) || discharging);
        }
    }
    found
}

fn cpu_temperature(monitors: &Path) -> Option<u32> {
    let is_cpu = |name: &str| matches!(name, "k10temp" | "zenpower" | "coretemp");
    temperature_in(monitors, is_cpu)
}

/// The first temperature, which is the one of the whole chip, of the first such monitor, in °C.
fn temperature_in(monitors: &Path, wanted: impl Fn(&str) -> bool) -> Option<u32> {
    let monitors = fs::read_dir(monitors).ok()?.flatten();
    monitors
        .filter(|monitor| read(&monitor.path().join("name")).is_some_and(|name| wanted(&name)))
        .find_map(|monitor| {
            read(&monitor.path().join("temp1_input"))?
                .parse::<u32>()
                .ok()
        })
        .map(|millidegrees| millidegrees / 1000)
}

fn monotonic_us() -> u64 {
    let mut time = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: clock_gettime only writes the struct.
    unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut time) };
    time.tv_sec as u64 * 1_000_000 + time.tv_nsec as u64 / 1000
}

fn read(path: &Path) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    Some(text.trim().to_owned())
}

fn is_osu(pid: u32) -> bool {
    read(Path::new(&format!("/proc/{pid}/comm"))).as_deref() == Some("osu!")
}

pub fn osu_runs() -> bool {
    find_osu().is_some()
}

fn find_osu() -> Option<u32> {
    let processes = fs::read_dir("/proc").ok()?.flatten();
    processes
        .filter_map(|entry| entry.file_name().to_str()?.parse().ok())
        .find(|pid| is_osu(*pid))
}

/// The CPUs which ran the Update and Draw threads last.
fn game_cpus(pid: u32) -> Vec<u32> {
    let Ok(tasks) = fs::read_dir(format!("/proc/{pid}/task")) else {
        return Vec::new();
    };
    tasks
        .flatten()
        .filter_map(|task| {
            let name = read(&task.path().join("comm"))?;
            if !name.starts_with("Update (") && !name.starts_with("Draw (") {
                return None;
            }
            let stat = read(&task.path().join("stat"))?;
            // The name, in parentheses, can have spaces. The state, field 3, comes after it, and
            // the CPU is field 39.
            let (_, fields) = stat.rsplit_once(") ")?;
            fields.split(' ').nth(36)?.parse().ok()
        })
        .collect()
}

fn click_delay(pid: u32) -> Option<f32> {
    let environment = fs::read(format!("/proc/{pid}/environ")).ok()?;
    environment.split(|byte| *byte == 0).find_map(|variable| {
        let variable = std::str::from_utf8(variable).ok()?;
        let delay = variable.strip_prefix("OSU_FRAMEWORK_KEY_DELAY=")?;
        delay.parse().ok()
    })
}

/// The card with a monitor whose clock can be read.
fn find_gpu() -> Option<PathBuf> {
    let entries: Vec<_> = fs::read_dir("/sys/class/drm").ok()?.flatten().collect();
    let cards = entries.iter().filter_map(|entry| {
        let name = entry.file_name().into_string().ok()?;
        let (card, _) = name.split_once('-')?;
        let enabled = read(&entry.path().join("enabled"))? == "enabled";
        enabled.then(|| Path::new("/sys/class/drm").join(card))
    });
    let cards: Vec<_> = cards.collect();
    let with_clock = cards.iter().find(|card| gpu_mhz(card).is_some());
    with_clock.or(cards.first()).cloned()
}

fn pci_name(card: &Path) -> Option<String> {
    let device = fs::canonicalize(card.join("device")).ok()?;
    Some(device.file_name()?.to_str()?.to_owned())
}

/// 0 while the GPU sleeps.
fn gpu_mhz(card: &Path) -> Option<u32> {
    // i915 and xe, in MHz.
    for file in [
        "gt/gt0/rps_act_freq_mhz",
        "gt_act_freq_mhz",
        "device/tile0/gt0/freq0/act_freq",
    ] {
        if let Some(mhz) = read(&card.join(file)) {
            return mhz.parse().ok();
        }
    }
    // amdgpu, in Hz.
    let monitors = fs::read_dir(card.join("device/hwmon")).ok()?.flatten();
    let mut clocks = monitors.filter_map(|monitor| read(&monitor.path().join("freq1_input")));
    let hz: u64 = clocks.next()?.parse().ok()?;
    Some((hz / 1_000_000) as u32)
}

/// amdgpu only.
fn gpu_memory_mhz(card: &Path) -> Option<u32> {
    current_level(&read(&card.join("device/pp_dpm_mclk"))?)
}

/// The clock of the level marked with a star, such as in "1: 1333Mhz *". A clock between the levels
/// has its own line, without a number.
fn current_level(levels: &str) -> Option<u32> {
    let current = levels
        .lines()
        .find_map(|line| line.trim().strip_suffix('*'))?;
    let clock = current.split_whitespace().last()?;
    let mhz = clock
        .to_ascii_lowercase()
        .strip_suffix("mhz")?
        .parse()
        .ok()?;
    (mhz > 0).then_some(mhz)
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use super::*;

    #[test]
    fn reads_the_temperature_of_the_cpu() {
        let root = std::env::temp_dir().join(format!("osu-perf-hwmon-{}", std::process::id()));
        for (monitor, name, value) in [("hwmon0", "nvme", "30850"), ("hwmon1", "k10temp", "93625")]
        {
            fs::create_dir_all(root.join(monitor)).unwrap();
            fs::write(root.join(monitor).join("name"), format!("{name}\n")).unwrap();
            fs::write(root.join(monitor).join("temp1_input"), format!("{value}\n")).unwrap();
        }
        assert_eq!(cpu_temperature(&root), Some(93));
        assert_eq!(cpu_temperature(&root.join("missing")), None);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn tells_the_battery_of_the_computer_from_others() {
        let root = std::env::temp_dir().join(format!("osu-perf-power-{}", std::process::id()));
        let supply = |name: &str, files: &[(&str, &str)]| {
            fs::create_dir_all(root.join(name)).unwrap();
            for (file, value) in files {
                fs::write(root.join(name).join(file), format!("{value}\n")).unwrap();
            }
        };
        let mouse = [
            ("type", "Battery"),
            ("scope", "Device"),
            ("status", "Discharging"),
        ];
        supply("hidpp_battery_0", &mouse);
        assert_eq!(on_battery(&root), None);
        supply("BAT0", &[("type", "Battery"), ("status", "Charging")]);
        assert_eq!(on_battery(&root), Some(false));
        supply("BAT0", &[("status", "Discharging")]);
        assert_eq!(on_battery(&root), Some(true));
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn follows_the_sound_card() {
        let root = std::env::temp_dir().join(format!("osu-perf-sound-{}", std::process::id()));
        let play = |place: &str, state: &str, thread: u32, started: &str, free: u32| {
            let sub = root.join(place).join("sub0");
            fs::create_dir_all(&sub).unwrap();
            let params = "access: MMAP_INTERLEAVED\nformat: S32_LE\nsubformat: STD\nchannels: 2\nrate: 44100 (44100/1)\nperiod_size: 64\nbuffer_size: 128\n";
            fs::write(sub.join("hw_params"), params).unwrap();
            let status = format!(
                "state: {state}\nowner_pid   : {thread}\ntrigger_time: {started}\ntstamp      : 0.000000000\ndelay       : 90\navail       : 40\navail_max   : {free}\n-----\nhw_ptr      : 1\nappl_ptr    : 2\n"
            );
            fs::write(sub.join("status"), status).unwrap();
        };
        let mut probe = SoundProbe::default();
        let probe = std::cell::RefCell::new(&mut probe);
        let sample = || probe.borrow_mut().sample(&root, |_, _, thread| thread == 7);
        assert_eq!(sample(), None);

        fs::create_dir_all(root.join("card1/pcm3p/sub0")).unwrap();
        fs::write(root.join("card1/pcm3p/sub0/hw_params"), "closed\n").unwrap();
        fs::write(root.join("card1/pcm3p/sub0/status"), "closed\n").unwrap();
        play("card0/pcm0p", "RUNNING", 3, "5.1", 100);
        play("card1/pcm0p", "RUNNING", 7, "9.5", 128);
        play("card1/pcm0c", "RUNNING", 7, "1.5", 10);
        // The first time, it is not known since when.
        assert_eq!(sample(), None);
        play("card1/pcm0p", "RUNNING", 7, "9.5", 88);
        let sound = sample().unwrap();
        assert_eq!((sound.card, sound.device, sound.shared), (1, 0, false));
        assert_eq!((sound.rate, sound.period, sound.buffer), (44100, 64, 128));
        assert_eq!((sound.left, sound.ran_out()), (40, false));
        play("card1/pcm0p", "RUNNING", 7, "9.9", 88);
        assert!(sample().unwrap().ran_out());
        assert!(!sample().unwrap().ran_out());

        // It cuts out again, and a sample is from before it plays again.
        for state in ["XRUN", "PREPARED"] {
            play("card1/pcm0p", state, 7, "10.1", 128);
            assert!(!sample().unwrap().ran_out());
        }
        play("card1/pcm0p", "RUNNING", 7, "10.2", 88);
        assert_eq!(sample().unwrap().cut_outs(), 1);
        assert!(!sample().unwrap().ran_out());

        // Several times between two samples.
        for started in ["11.1", "11.2", "11.2", "11.3"] {
            play("card1/pcm0p", "RUNNING", 7, started, 128);
            probe.borrow_mut().watch();
        }
        play("card1/pcm0p", "RUNNING", 7, "11.3", 88);
        let sound = sample().unwrap();
        assert_eq!((sound.cut_outs(), sound.left), (3, 0));
        assert_eq!(sample().unwrap().cut_outs(), 0);

        // Now the sound server plays, on another card.
        play("card1/pcm0p", "SETUP", 7, "10.2", 0);
        assert_eq!(sample(), None);
        assert!(sample().unwrap().shared);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn reads_the_current_level_of_a_clock() {
        assert_eq!(current_level("0: 400Mhz \n1: 1333Mhz *"), Some(1333));
        assert_eq!(
            current_level("0: 400Mhz \n1: 1333Mhz \n   1067Mhz *"),
            Some(1067)
        );
        assert_eq!(current_level("0: 400Mhz \n1: 1333Mhz"), None);
        assert_eq!(current_level(""), None);
    }

    #[test]
    fn follows_a_log_which_starts_again() {
        let path = std::env::temp_dir().join(format!("osu-perf-live-{}", std::process::id()));
        let mut position = None;
        assert!(read_new(&path, &mut position).is_err());

        let mut file = File::create(&path).unwrap();
        write!(file, "one\ntwo\nthr").unwrap();
        assert_eq!(read_new(&path, &mut position).unwrap(), ["one", "two"]);
        assert!(read_new(&path, &mut position).unwrap().is_empty());
        writeln!(file, "ee").unwrap();
        assert_eq!(read_new(&path, &mut position).unwrap(), ["three"]);

        // osu! truncates it.
        fs::write(&path, "new\n").unwrap();
        assert_eq!(read_new(&path, &mut position).unwrap(), ["new"]);

        // Of a long log, only the end counts, from the start of a line.
        fs::write(&path, format!("{}\nlast\n", "x".repeat(300_000))).unwrap();
        assert_eq!(read_new(&path, &mut None).unwrap(), ["last"]);
        fs::remove_file(&path).unwrap();
    }
}
