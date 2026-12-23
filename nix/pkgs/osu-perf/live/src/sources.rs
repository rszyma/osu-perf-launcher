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
use crate::input::Clocks;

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

/// Samples the clocks once per second while the game has the focus.
pub fn sample_clocks(focused: Arc<AtomicBool>, events: Sender<Event>) {
    thread::spawn(move || {
        let gpu = find_gpu();
        let mut pid = None;
        loop {
            thread::sleep(Duration::from_secs(1));
            if !focused.load(Ordering::Relaxed) {
                continue;
            }
            pid = pid.filter(|pid| is_osu(*pid)).or_else(find_osu);
            let line = read_clocks(pid, gpu.as_deref()).to_line();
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
    Clocks {
        monotonic_us: monotonic_us(),
        cpu_mhz: (!mhz.is_empty()).then(|| mhz.iter().sum::<u32>() / mhz.len() as u32),
        cpu_driver: cpufreq(any, "scaling_driver"),
        governor: cpufreq(any, "scaling_governor"),
        energy_preference: cpufreq(any, "energy_performance_preference"),
        gpu_mhz: gpu.and_then(gpu_mhz),
        gpu_memory_mhz: gpu.and_then(gpu_memory_mhz),
        cpu_temperature: cpu_temperature(Path::new("/sys/class/hwmon")),
        on_battery: on_battery(Path::new("/sys/class/power_supply")),
        gpu_temperature: gpu.and_then(|gpu| temperature_in(&gpu.join("device/hwmon"), |_| true)),
        gpu_level: gpu.and_then(|gpu| read(&gpu.join("device/power_dpm_force_performance_level"))),
        click_delay_ms: pid.and_then(click_delay),
    }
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
    // It is 0 while the GPU sleeps between two frames.
    (hz > 0).then_some((hz / 1_000_000) as u32)
}

/// amdgpu only.
fn gpu_memory_mhz(card: &Path) -> Option<u32> {
    // In Hz. Only discrete GPUs have it.
    let mut monitors = fs::read_dir(card.join("device/hwmon")).ok()?.flatten();
    if let Some(hz) = monitors.find_map(|monitor| read(&monitor.path().join("freq2_input"))) {
        let mhz = hz.parse::<u64>().ok()? / 1_000_000;
        return (mhz > 0).then_some(mhz as u32);
    }
    // pp_dpm_mclk marks the current level only if the clock matches it exactly.
    memory_clock_in(&fs::read(card.join("device/gpu_metrics")).ok()?)
}

/// current_uclk of the kernel's struct gpu_metrics_v2_1 to v2_4, which integrated GPUs have.
fn memory_clock_in(metrics: &[u8]) -> Option<u32> {
    let (format, content) = (*metrics.get(2)?, *metrics.get(3)?);
    if format != 2 || !(1..=4).contains(&content) {
        return None;
    }
    let mhz = u16::from_ne_bytes(metrics.get(80..82)?.try_into().ok()?);
    // The kernel fills what it does not know with ones.
    (mhz != 0 && mhz != u16::MAX).then_some(mhz.into())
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
    fn reads_the_memory_clock_from_the_metrics() {
        let mut metrics = vec![0xff; 128];
        metrics[..4].copy_from_slice(&[128, 0, 2, 2]);
        assert_eq!(memory_clock_in(&metrics), None);
        metrics[80..82].copy_from_slice(&1333u16.to_ne_bytes());
        assert_eq!(memory_clock_in(&metrics), Some(1333));
        assert_eq!(memory_clock_in(&metrics[..81]), None);
        // Discrete GPUs have another layout.
        metrics[2] = 1;
        assert_eq!(memory_clock_in(&metrics), None);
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
