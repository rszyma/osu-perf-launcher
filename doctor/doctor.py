#!/usr/bin/env python3
# Checks the system for settings which affect latency in osu, and a running osu (the first process
# named "osu!", or PID) for what it got. It only reads.
#
# With --json it prints the same checks as one line, a JSON array of
# {"section", "status": "ok"|"info"|"warn"|"tip", "name", "detail", "hint"}.
#
# With --live it builds and runs the live panel, which gets ARGS, and the path of the doctor in
# $OSU_PERF_DOCTOR.
#
# With --watch it traces the compositor's page flips with bpftrace (as root) until Ctrl-C:
# flips that missed their refresh, took more than US microseconds in the kernel (default 500),
# did a FULL update or moved buffers, or came after new client buffers. --all prints every flip.
# Each display counts apart.
#
# With --watch-sound it traces the sound card and the thread of osu which feeds it, also as root,
# and says why the sound cut out.
#
# This file also runs without Nix, as it needs only Python: `python3 doctor.py`. Then it has no --live
# and --watch. The Nix package sets $OSU_PERF_FLAKE and $OSU_PERF_DOCTOR for these.
#
# How it is built: `Facts` reads the system, and each function with @check turns facts into results.
# To add a check, write such a function. They run in the order of this file.

from __future__ import annotations

import glob
import json
import os
import platform
import re
import resource
import shutil
import signal
import stat
import subprocess
import sys
from collections import Counter
from dataclasses import asdict, dataclass
from functools import cached_property

ROOT = ""  # the tests put a made-up /proc and /sys here
CPU = "/sys/devices/system/cpu"
USAGE = """\
usage: osu-perf-doctor [--json] [--pid PID]
       osu-perf-doctor --live [ARGS...]
       osu-perf-doctor --watch [--slow US] [--all]
       osu-perf-doctor --watch-sound"""
REAL_TIME = (1, 2, 6)  # SCHED_FIFO, SCHED_RR and SCHED_DEADLINE


# --- reading files ------------------------------------------------------------


def read_or_none(path):
    try:
        with open(ROOT + path, "rb") as file:
            # Names of devices and threads can hold bytes which are not UTF-8, for example when the
            # kernel cuts a name to 15 bytes. They are printed as "?".
            return file.read().decode(errors="surrogateescape")
    except OSError:
        return None


def read(path):
    return (read_or_none(path) or "").rstrip("\n")


def read_all(pattern):
    """The different contents of the files, sorted."""
    return sorted({text for path in paths(pattern) if (text := read(path))})


def paths(pattern):
    return [path[len(ROOT) :] for path in sorted(glob.glob(glob.escape(ROOT) + pattern))]


def exists(path):
    return os.path.exists(ROOT + path)


def readable(path):
    return os.access(ROOT + path, os.R_OK)


def real_path(path):
    return os.path.realpath(ROOT + path)[len(ROOT) :]


def find(pattern, text):
    """The first group of the first match, or ""."""
    match = re.search(pattern, text, re.MULTILINE)
    return match[1] if match else ""


def stat_fields(path):
    """The fields after "(comm)", which can hold spaces: the first one is the state, field 3."""
    return read(path).rpartition(") ")[2].split()


def count_of(count, one, many):
    return f"{count} {one if count == 1 else many}"


# --- facts --------------------------------------------------------------------


class UsbDevice:
    def __init__(self, path):
        self.port = os.path.basename(path)
        self.speed = read(f"{path}/speed")
        self.label = read(f"{path}/product").lstrip()
        if not self.label:
            self.label = f"{read(f'{path}/idVendor')}:{read(f'{path}/idProduct')}"
        # Full or low speed.
        self.slow = self.speed in ("12", "1.5")
        # Devices at full or low speed (12 or 1.5 Mbit/s) behind a high speed (USB 2.0) hub go
        # through its transaction translator: the host starts each transfer in one 125 µs microframe
        # and collects the data 2-3 microframes later. The hub passes high speed devices straight
        # through.
        hub, dot, _ = self.port.rpartition(".")
        self.delayed = bool(dot) and self.slow and read(f"/sys/bus/usb/devices/{hub}/speed") == "480"

    @property
    def where(self):
        if "." not in self.port:
            return f"port {self.port}, no hub"
        if self.delayed:
            return f"port {self.port}, behind a USB 2.0 hub, which delays it"
        return f"port {self.port}, behind a hub, which passes it straight through"

    @property
    def packets(self):
        """How a sound card gets its audio."""
        return "1 ms packets" if self.slow else "125 µs packets"

    @classmethod
    def of_sound_card(cls, card):
        path = real_path(f"/sys/class/sound/{card}/device/..")
        return cls(path) if exists(f"{path}/speed") else None


@dataclass
class Thread:
    name: str
    nice: int
    policy: int
    priority: int
    slice_ns: int | None
    cpus: str

    @property
    def sched(self):
        return {
            0: f"nice {self.nice}",
            1: f"FIFO {self.priority}",
            2: f"RR {self.priority}",
            3: f"batch, nice {self.nice}",
            5: f"idle, nice {self.nice}",
            6: "deadline",
        }.get(self.policy, f"policy {self.policy}")

    def __str__(self):
        # The slice is a setting of the normal scheduler; real-time threads do not use it.
        if self.policy in REAL_TIME:
            return f"{self.sched} (real-time)"
        if self.slice_ns is None:
            return f"{self.sched}, slice unknown"
        return f"{self.sched}, slice {self.slice_ns / 1e6:.2f} ms"


def gamemode_user_ini():
    return f"{os.environ.get('XDG_CONFIG_HOME') or os.path.expanduser('~/.config')}/gamemode.ini"


class Gamemode:
    """The config of gamemode, as gamemode reads it."""

    def __init__(self, program):
        self.user_ini = gamemode_user_ini()
        # Later files override earlier ones: the package's, the system's, the user's, and the one in
        # the directory of gamemoded, which is the home directory under systemd.
        files = ["/etc/gamemode.ini", self.user_ini, os.path.expanduser("~/gamemode.ini")]
        if program:
            package = os.path.dirname(os.path.dirname(os.path.realpath(program)))
            files.insert(0, f"{package}/share/gamemode/gamemode.ini")
        ini = {}
        for file in files:
            ini.update(self.parse(read(file)))

        self.renice = ini.get("general.renice") or "0"
        self.governor = ini.get("general.desiredgov") or "performance"
        self.igpu_governor = ini.get("general.igpu_desiredgov") or "powersave"
        self.igpu_threshold = ini.get("general.igpu_power_threshold") or "0.3"
        self.pin_cores = ini.get("cpu.pin_cores", "")
        self.park_cores = ini.get("cpu.park_cores", "")
        if self.park_cores.lower() in ("no", "false", "0"):
            self.park_cores = ""
        # Pinning is the default, unless parking (taking the other cores offline) is on.
        pin = self.pin_cores.lower() or ("no" if self.park_cores else "yes")
        self.pins = pin not in ("no", "false", "0")
        self.pins_auto = pin in ("yes", "true", "1")
        if not self.pin_cores:
            self.pin_cores = "no (park_cores replaces it)" if self.park_cores else "yes (default)"
        if self.pins:
            self.park_cores = ""

    @staticmethod
    def parse(text):
        """{"section.key": value}, read as gamemode does (with inih): a comment starts with ; or #,
        or with " ;" after a value, and an indented line is another value of the key before it."""
        # gamemode ignores numbers which it cannot parse.
        numbers = {
            "general.renice": r"[+-]?[0-9]+",
            "general.igpu_power_threshold": r"[+-]?([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?",
        }
        ini, section, name = {}, "", ""
        for line in text.split("\n"):
            indented = line[:1] in (" ", "\t")
            line = line.strip(" \t\r")
            if not line or line[0] in ";#":
                continue
            if indented and name:
                value = line
            elif line[0] == "[":
                if "]" in line:
                    section, name = line[1 : line.index("]")], ""
                continue
            elif match := re.search("[=:]", line):
                name = line[: match.start()].rstrip(" \t")
                value = line[match.end() :].lstrip(" \t")
            else:
                continue
            key = f"{section}.{name}"
            value = re.sub(r"[ \t]+;.*", "", value)
            if key not in numbers or re.fullmatch(numbers[key], value):
                ini[key] = value
        return ini


class Facts:
    """What the checks look at. Each fact is read when a check first asks for it."""

    def __init__(self, pid=None):
        if pid is None:
            pid = next((pid for pid, name in self.processes if name == "osu!"), "")
        self.pid = pid if pid and exists(f"/proc/{pid}") else ""

    # The system.

    @cached_property
    def processes(self):
        """(pid, name) of each process. A name has at most 15 characters."""
        return [(path.split("/")[2], read(path)) for path in paths("/proc/[0-9]*/comm")]

    @cached_property
    def cmdline(self):
        return read("/proc/cmdline").split()

    @cached_property
    def kernel_config(self):
        """The kernel's build options, if it has /proc/config.gz. Not every Python has gzip."""
        try:
            command = ["gzip", "-cd", f"{ROOT}/proc/config.gz"]
            output = subprocess.run(command, check=False, capture_output=True).stdout
        except OSError:
            return {}
        lines = output.decode(errors="replace").splitlines()
        return dict(line.split("=", 1) for line in lines if line.startswith("CONFIG_") and "=" in line)

    @cached_property
    def preemption(self):
        """The preemption model, or "" if it is unknown."""
        # Only root can read the current mode; it is in parentheses, e.g. "none voluntary (full) lazy".
        mode = find(r"\(([a-z]*)\)", read("/sys/kernel/debug/sched/preempt"))
        for word in self.cmdline:
            if not mode and word.startswith("preempt="):
                mode = word[len("preempt=") :]
        if mode:
            return mode
        built_in = {name for name, value in self.kernel_config.items() if value == "y"}
        if "CONFIG_PREEMPT_RT" in built_in:
            return "rt"
        if "CONFIG_PREEMPT" in built_in:
            return "full"
        for mode in ("lazy", "voluntary", "none"):
            if f"CONFIG_PREEMPT_{mode.upper()}" in built_in:
                return mode
        return ""

    @cached_property
    def cpu_drivers(self):
        return read_all(f"{CPU}/cpufreq/policy*/scaling_driver")

    @cached_property
    def cpu_governors(self):
        return read_all(f"{CPU}/cpufreq/policy*/scaling_governor")

    @cached_property
    def cpu_preferences(self):
        # Not every driver has these.
        return read_all(f"{CPU}/cpufreq/policy*/energy_performance_preference")

    @cached_property
    def cpu_picks_clock(self):
        """intel_pstate and amd-pstate-epp pick the clock themselves under "powersave", by the energy
        preference; other drivers run at the lowest clock."""
        return self.cpu_drivers in (["intel_pstate"], ["amd-pstate-epp"])

    @cached_property
    def cpu_slow(self):
        """Whether the CPU does not run at its full clock: "lowest", "slow", "idle", or "" if it does."""
        if "powersave" in self.cpu_governors and not self.cpu_picks_clock:
            return "lowest"
        if {"power", "balance_power"} & set(self.cpu_preferences):
            return "slow"
        if self.cpu_governors in ([], ["performance"]) or self.cpu_picks_clock:
            return ""
        return "idle"

    @cached_property
    def l3_sizes(self):
        return read_all(f"{CPU}/cpu[0-9]*/cache/index3/size")

    @cached_property
    def online_cpus(self):
        return cpu_list(read(f"{CPU}/online"))

    @cached_property
    def gamemoderun(self):
        return shutil.which("gamemoderun")

    @cached_property
    def gamemode(self):
        """Its config, or None if it is not installed."""
        if self.gamemoderun or self.under_gamemode:
            return Gamemode(self.gamemoderun)
        return None

    # The running osu.

    @cached_property
    def under_gamemode(self):
        """Whether osu runs under gamemoderun, or None if it does not run or is another user's."""
        maps = read_or_none(f"/proc/{self.pid}/maps") if self.pid else None
        return None if maps is None else "libgamemodeauto" in maps

    @cached_property
    def environ(self):
        environ = {}
        for item in (read_or_none(f"/proc/{self.pid}/environ") or "").split("\0"):
            name, equals, value = item.partition("=")
            if equals:
                environ.setdefault(name, value)
        return environ

    @cached_property
    def threads(self):
        """(role, thread) of each thread of osu. The role is Input, Update, Draw, Audio, BASS or ""."""
        # osu-framework runs the Input thread on the main thread, which keeps the process name. The
        # others start with their names, cut to 15 bytes: "Update (GameThread)". BASS's threads take
        # the name of the Audio thread, which creates them after it starts.
        threads, roles = [], set()
        for tid in sorted((path.split("/")[-1] for path in paths(f"/proc/{self.pid}/task/*")), key=int):
            task = f"/proc/{self.pid}/task/{tid}"
            fields = stat_fields(f"{task}/stat")
            if len(fields) < 39:
                continue  # it ended
            slice_ns = find(r"^se\.slice\s*:\s*(\d+)", read(f"{task}/sched"))
            thread = Thread(
                name=read(f"{task}/comm"),
                nice=int(fields[16]),
                priority=int(fields[37]),
                policy=int(fields[38]),
                slice_ns=int(slice_ns) if slice_ns else None,
                cpus=find(r"^Cpus_allowed_list:\s*(.*)", read(f"{task}/status")),
            )
            role = find(r"^(Update|Draw|Audio) \(", thread.name)
            if tid == self.pid:
                role = "Input"
            elif role == "Audio" and role in roles:
                role = "BASS"
            roles.add(role)
            threads.append((role, thread))
        return threads


def cpu_list(text):
    """The numbers in a list such as "0-7,16"."""
    cpus = set()
    for part in filter(None, text.split(",")):
        first, _, last = part.partition("-")
        cpus.update(range(int(first), int(last or first) + 1))
    return cpus


# --- results ------------------------------------------------------------------


@dataclass
class Result:
    status: str
    detail: str  # this and the hint can have more lines
    hint: str = ""
    name: str = ""  # of the check, if empty


def ok(detail):
    return Result("ok", detail)


def info(detail, hint=""):
    return Result("info", detail, hint)


def warn(detail, hint=""):
    return Result("warn", detail, hint)


CHECKS = {"system": [], "osu": []}


def check(section, name):
    """Adds a check, a function which gets the facts and gives a Result, a list of them, or None."""

    def add(function):
        CHECKS[section].append((name, function))
        return function

    return add


def run_checks(section, facts):
    for name, function in CHECKS[section]:
        results = function(facts) or []
        for result in results if isinstance(results, list) else [results]:
            result.name = name
            yield result


# --- the system ---------------------------------------------------------------


@check("system", "Kernel")
def kernel(facts):
    release = read("/proc/sys/kernel/osrelease")
    version = re.match(r"(\d+)\.(\d+)", release)
    if version and (int(version[1]), int(version[2])) >= (6, 12):
        return ok(f"{release}: threads can ask for a shorter scheduler slice (the patched osu-framework does)")
    return warn(
        f"{release}: before 6.12 the scheduler ignores the shorter slice which osu's game threads ask for,\n"
        "so a busy CPU can keep a woken osu thread waiting for a default slice of about 3 ms",
        "use Linux 6.12 or later",
    )


# How soon a woken thread can take the CPU from a task in the kernel.
@check("system", "Preemption")
def preemption(facts):
    mode, config = facts.preemption, facts.kernel_config
    hz = config.get("CONFIG_HZ")
    tick = f"a tick ({1000 // int(hz)} ms at CONFIG_HZ={hz})" if hz else "a tick"
    if config.get("CONFIG_PREEMPT_DYNAMIC") == "y":
        fix = "boot with preempt=full"
    else:
        fix = "use a kernel built with CONFIG_PREEMPT=y, or with CONFIG_PREEMPT_DYNAMIC=y and boot with preempt=full"
    if mode in ("full", "rt"):
        return ok(f"{mode}: a woken thread preempts kernel code at once")
    if mode == "lazy":
        return info(f"lazy: on a busy CPU, a woken osu thread can wait up to {tick} for the running task", fix)
    if mode == "voluntary":
        return info(
            "voluntary: a woken osu thread waits while another task runs kernel code, until that code yields", fix
        )
    if not mode:
        return info("unknown: the kernel has no /proc/config.gz")
    return warn(f"{mode}: a woken osu thread waits until another task leaves the kernel", fix)


@check("system", "Clock source")
def clock_source(facts):
    source = read("/sys/devices/system/clocksource/clocksource0/current_clocksource")
    if not source:
        return info("unknown")
    if source in ("tsc", "kvm-clock", "arch_sys_counter", "hyperv_clocksource_tsc_page"):
        return ok(f"{source}: reading the time needs no system call")
    return warn(
        f"{source}: each clock read is a system call of about a microsecond, and osu reads it many times per frame",
        'look for "clocksource" in `journalctl -k`: the kernel switches away from tsc when it finds it unstable',
    )


@check("system", "Timers")
def timers(facts):
    if not facts.kernel_config:
        return None
    if facts.kernel_config.get("CONFIG_HIGH_RES_TIMERS") == "y" and "highres=off" not in facts.cmdline:
        return ok("high resolution: sleeps end on time instead of on the next tick")
    return warn(
        "low resolution: sleeps end on the next tick",
        "use a kernel with CONFIG_HIGH_RES_TIMERS=y, and do not boot with highres=off",
    )


# Timer slack lets the kernel end a sleep later, to wake the CPU less often. osu inherits it, and its
# frame pacing and frame limiter sleep until a deadline.
@check("system", "Timer slack")
def timer_slack(facts):
    slack = int(read("/proc/self/timerslack_ns") or 50000)
    if slack <= 1000:
        return ok(f"{slack} ns: sleeps end on time")
    us = slack // 1000
    return info(
        f"{us} µs (inherited by osu): its frame pacing and frame limiter can wake up to {us} µs after their deadline",
        "threads with a real-time policy get no slack",
    )


# Without osu, it is right to clock down, and Gamemode only changes it while osu runs.
def clocks_down(facts, detail, hint):
    if facts.pid:
        return warn(detail, hint)
    return info(f"{detail}. Check again while osu runs: Gamemode can change it", hint)


@check("system", "CPU clocks")
def cpu_clocks(facts):
    if not exists(f"{CPU}/cpufreq"):
        return None
    detail = f"{'/'.join(facts.cpu_drivers)} with the {'/'.join(facts.cpu_governors)} governor"
    if facts.cpu_preferences:
        detail += f", energy preference {'/'.join(facts.cpu_preferences)}"
    hint = f"while osu runs: echo performance | sudo tee {CPU}/cpu*/cpufreq/scaling_governor"
    if facts.cpu_slow == "lowest":
        return warn(f"{detail}: the CPU stays at its lowest clock", hint)
    if facts.cpu_slow == "slow":
        return warn(f"{detail}: the CPU clocks up slowly, so short bursts of work take longer", hint)
    if facts.cpu_slow == "idle":
        return clocks_down(facts, f"{detail}: the CPU clocks down while idle and up under load", hint)
    if facts.cpu_governors == ["performance"]:
        return ok(detail)
    if facts.cpu_picks_clock:
        return info(f"{detail}: the CPU picks its clock itself", hint)
    return None


# amdgpu's power level. With frame pacing the GPU idles between frames and clocks down, so each frame
# takes longer on it. Do not recommend profile_peak: it also turns off clock gating, and an idle laptop
# used 13 W with it instead of 4 W.
@check("system", "GPU clocks")
def gpu_clocks(facts):
    results = []
    for path in filter(readable, paths("/sys/class/drm/card*/device/power_dpm_force_performance_level")):
        card, level = path.split("/")[4], read(path)
        if level != "auto":
            results.append(ok(f"{card}: {level}"))
            continue
        detail = (
            f"{card}: auto. With frame pacing the GPU idles between frames and can clock down,\n"
            "so each frame takes longer on it"
        )
        hint = f"while osu runs: echo high | sudo tee {path}\nafterwards: echo auto | sudo tee {path}"
        results.append(clocks_down(facts, detail, hint))
    return results


@check("system", "Power")
def power(facts):
    for supply in paths("/sys/class/power_supply/*"):
        # The batteries of mice and headsets have the scope "Device".
        if read(f"{supply}/type") != "Battery" or read(f"{supply}/scope") == "Device":
            continue
        if read(f"{supply}/status") == "Discharging":
            return warn(
                "on battery: many laptops then limit the CPU and the GPU, so frames take longer", "plug in the charger"
            )
        return ok("plugged in")
    return None


# Near its limit, a chip clocks down. The first sensor of these drivers is the whole chip.
@check("system", "Temperatures")
def temperatures(facts):
    chips = {
        **dict.fromkeys(("k10temp", "zenpower", "coretemp"), "CPU"),
        **dict.fromkeys(("amdgpu", "xe", "i915", "nouveau"), "GPU"),
    }
    heat, hot = [], []
    for path in paths("/sys/class/hwmon/hwmon*"):
        chip, value = chips.get(read(f"{path}/name")), read(f"{path}/temp1_input")
        if not chip or not value:
            continue
        heat.append(f"{chip} {int(value) // 1000} °C")
        if int(value) >= int(read(f"{path}/temp1_crit") or 95000) - 5000:
            hot.append(chip)
    detail = ", ".join(heat)
    if hot:
        return warn(
            f"{detail}: the {' and the '.join(hot)} can clock down from the heat, so frames take longer",
            "check the fans, and that nothing blocks the air",
        )
    if heat and not facts.pid:
        return ok(f"{detail} now. Check again after some maps, when it is warm")
    return ok(detail) if heat else None


@check("system", "Gamemode")
def gamemode_config(facts):
    gamemode = facts.gamemode
    if not gamemode:
        return info("not installed. It is optional: it can raise the CPU clocks while osu runs")
    # Without gamemode, its settings do not apply to osu.
    if facts.under_gamemode is False:
        return None

    status = {"ok"}
    detail = f"renice={gamemode.renice}, desiredgov={gamemode.governor}, pin_cores={gamemode.pin_cores}"
    if gamemode.park_cores:
        detail += f", park_cores={gamemode.park_cores}"
    notes, ini = [], ""

    # gamemode compares the energy use of the "uncore" domain (the integrated GPU) with "core".
    domains = {
        read(f"{path}/name"): path for path in paths("/sys/class/powercap/intel-rapl/intel-rapl:0/intel-rapl:0:*")
    }
    if "uncore" in domains:
        governor, threshold = gamemode.igpu_governor, gamemode.igpu_threshold
        detail += f", igpu_desiredgov={governor}, igpu_power_threshold={threshold}"
        # gamemode's code turns a negative threshold, its documented way to turn the rule off, into 1.
        # Only 10000 and more turn it off.
        limit = "1" if float(threshold) < 0 else threshold
        if float(limit) >= 10000 or governor == gamemode.governor:
            pass
        elif not all(readable(f"{domains[name]}/energy_uj") for name in ("uncore", "core") if name in domains):
            notes.append("igpu_desiredgov: has no effect, as only root can read the energy use here")
        else:
            ini += f"\n[general]\nigpu_desiredgov={gamemode.governor}"
            notes.append(
                f"igpu_desiredgov: gamemode switches the CPU to {governor} when the integrated GPU uses "
                f"more than {limit} times the energy of the CPU cores"
            )
            if threshold.startswith("-"):
                notes.append("igpu_power_threshold: a negative value does not turn this off, but 10000 does")
            status.add("info")
            if governor == "powersave" and facts.cpu_drivers and facts.cpu_drivers != ["intel_pstate"]:
                status.add("warn")
                notes.append(f"with {'/'.join(facts.cpu_drivers)}, powersave is the lowest clock")

    # When all cores are the same, gamemode lets osu use all of them, so there is nothing to tell.
    if gamemode.pins_auto:
        clocks = [int(clock) for clock in read_all(f"{CPU}/cpu[0-9]*/cpufreq/cpuinfo_max_freq")]
        mixed = clocks and min(clocks) * 1.1 < max(clocks)
        note = ""
        if exists("/sys/devices/cpu_core/cpus") or len(facts.l3_sizes) > 1 or mixed:
            status.add("info")
            note = (
                "pin_cores: this CPU has different kinds of cores, and gamemode lets osu use only those "
                "which it takes for the best"
            )
        elif not clocks:
            # gamemode issue 582.
            status.add("warn")
            note = (
                "pin_cores: gamemode picks the cores which osu may use by their clocks. This system does not report\n"
                "the clocks, so gamemode can pin osu to a few random cores"
            )
        if note:
            notes.insert(0, note)
            ini += "\n[cpu]\npin_cores=no"

    hints = [f"add to {gamemode.user_ini}:{ini}"] if ini else []
    if not re.fullmatch(r"\+?0*([1-9]|1[0-9]|20)", gamemode.renice):
        status.add("info")
        notes.append("renice: osu keeps the nice value of the other programs")
        hints.insert(
            0, "renice=10 in the [general] section gives osu nice -10, so other programs take less CPU from it"
        )
    worst = next(level for level in ("warn", "info", "ok") if level in status)
    return Result(worst, "\n".join([detail, *notes]), "\n".join(hints))


# osu-framework asks for no real-time priority and no nice value, so the limits matter only to tools
# which change them for osu.
@check("system", "Priority limits")
def priority_limits(facts):
    def limit(which, unlimited):
        value = resource.getrlimit(which)[0]
        return unlimited if value == resource.RLIM_INFINITY else value

    priority = limit(resource.RLIMIT_RTPRIO, 99)
    priority = f"real-time priority up to {priority}" if priority else "no real-time priority"
    # RLIMIT_NICE n allows a nice value down to 20 - n.
    nice = limit(resource.RLIMIT_NICE, 40)
    nice = f"nice down to {20 - nice}" if nice > 20 else "no negative nice"
    rtkit = "runs" if any(name == "rtkit-daemon" for _, name in facts.processes) else "does not run"
    return info(
        f"osu's own threads may use {priority} and {nice}; rtkit {rtkit}.\n"
        "osu-framework asks for neither, so these matter only to tools which do it for osu"
    )


# Tools which tint the screen in the evening. Reported to stop direct scanout on some systems. niri
# tints in the display hardware, which should not stop it. Nix wraps some as .NAME-wrapped.
@check("system", "Night light")
def night_light(facts):
    for _, name in facts.processes:
        tint = find(r"^(gammastep|redshift|wlsunset|hyprsunset|sunsetr)$", name)
        tint = tint or find(r"^\.(gammastep|redshift)-wrap", name)
        if tint:
            # These two set the gamma of the screen again every 5 s, also when the color stays the same.
            # The others set it only when it changes. Redshift goes on while it is paused.
            if tint in ("gammastep", "redshift"):
                # On NixOS, gamemode runs its scripts without pkill in $PATH.
                pkill = shutil.which("pkill") or "pkill"
                hint = "on Wayland, switch to wlsunset, which sets them only when they change\n"
                if tint == "gammastep":
                    hint += "or pause it while you play: pkill -USR1 gammastep (the same command turns it on again)\n"
                    script = f"start={pkill} -USR1 gammastep\nend={pkill} -USR1 gammastep"
                else:
                    hint += "or stop it while you play: pkill redshift (start it again afterwards)\n"
                    script = f"start={pkill} redshift"
                hint += f"Gamemode can do that when osu starts. Add to {gamemode_user_ini()}:\n[custom]\n{script}"
                return warn(
                    f"{tint} runs. It sets the colors of the screen again every 5 seconds, which makes osu stutter "
                    "on some systems.\nIt can also stop direct scanout, so the compositor draws each frame of osu again",
                    hint,
                )
            return info(
                f"{tint} runs. On some systems, it stops direct scanout, so the compositor draws each frame of osu again",
                f"if `osu-perf doctor --live` shows no direct scanout, stop {tint} while you play",
            )
    return None


# The scheduling policy of niri's main thread, which starts each frame and handles the input.
@check("system", "niri priority")
def niri_priority(facts):
    pids = [
        pid
        for pid, name in facts.processes
        # Not its clients, such as "niri msg".
        if name in ("niri", ".niri-wrapped") and read(f"/proc/{pid}/cmdline").split("\0")[1:2] != ["msg"]
    ]
    if not pids:
        return None
    # With more than one niri, the one of this terminal: its socket is niri.DISPLAY.PID.sock.
    own = find(r"\.(\d+)\.sock$", os.environ.get("NIRI_SOCKET", ""))
    pid = own if own in pids else pids[0]
    fields = stat_fields(f"/proc/{pid}/stat")
    if len(fields) < 39:
        return None
    if int(fields[38]) in REAL_TIME:
        return ok("real-time: other programs do not delay its frames when the CPU is busy")
    return info(
        "normal: on a busy CPU, other programs can delay its frames",
        f"to try real-time priority until niri restarts: sudo chrt -R -r -p 5 {pid} (how much it helps is not measured)",
    )


def sdl_driver(environ):
    """The variable which picks SDL's video driver, and the driver."""
    # SDL3 reads SDL_VIDEO_DRIVER, and the SDL2 name SDL_VIDEODRIVER only when the first one is unset.
    # Of a list such as "x11,wayland", the first driver which starts wins.
    name = "SDL_VIDEO_DRIVER" if "SDL_VIDEO_DRIVER" in environ else "SDL_VIDEODRIVER"
    return name, environ.get(name, "").split(",")[0]


@check("system", "Session")
def session(facts):
    variable, driver = sdl_driver(os.environ)
    if os.environ.get("WAYLAND_DISPLAY"):
        if driver != "x11":
            return ok("Wayland: frame pacing can work")
        return warn(
            f"Wayland, but {variable} asks for X11: frame pacing works only on Wayland", f"unset {variable} for osu"
        )
    if os.environ.get("SSH_CONNECTION"):
        return info("not known over SSH: run this in a terminal on the desktop to check it")
    return info("not Wayland: frame pacing works only on Wayland")


# Looks for the socket, as pw-dump would bring all of PipeWire and ffmpeg (640 MiB).
@check("system", "PipeWire")
def pipewire(facts):
    env = os.environ.get
    directory = env("PIPEWIRE_RUNTIME_DIR") or env("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    try:
        runs = stat.S_ISSOCK(os.stat(f"{directory}/pipewire-0").st_mode)
    except OSError:
        runs = False
    if runs:
        return ok("runs: the launcher can take a card from it while osu plays")
    return info("not running: the launcher only checks that the card is free")


def is_played_with(device):
    """Whether the input device types letters (Z) or moves a pointer (X and Y). Headphone adapters and
    headsets have one too, for their volume buttons."""

    def has_bits(kind, mask):
        # The last word has the lowest 64 bits.
        word = find(r"([0-9a-f]+)$", read(f"{device}/capabilities/{kind}"))
        return int(word or "0", 16) & mask == mask

    return has_bits("key", 1 << 44) or has_bits("rel", 3) or has_bits("abs", 3)


# Keyboards, mice and keypads.
@check("system", "USB input")
def usb_input(facts):
    devices = [
        UsbDevice(path)
        for path in paths("/sys/bus/usb/devices/[0-9]*-*")
        if ":" not in path and any(map(is_played_with, paths(f"{path}/{os.path.basename(path)}:*/*/input/input*")))
    ]
    if not devices:
        return None
    lines = []
    for device in devices:
        polls = {"1.5": "polls at 100 Hz at most", "12": "polls at 1 kHz at most"}.get(
            device.speed, "can poll at up to 8 kHz"
        )
        mark = "!" if device.delayed else "✓"
        lines.append(f"{mark} {device.label}: {device.speed} Mbit/s ({polls}), {device.where}")
        if device.delayed:
            lines.append("    each key press or click arrives about 0.1-0.4 ms later (estimated)")
    slow = [device.label for device in devices if device.delayed]
    if slow:
        title = f"{len(slow)} of {len(devices)} keyboards, mice and keypads behind a USB 2.0 hub"
        return info(
            "\n".join([title, *lines]),
            f"if you play with {', '.join(slow)}, plug it into a port without a hub (lsusb -t: right under a root_hub)",
        )
    title = count_of(
        len(devices),
        "keyboard, mouse or keypad, not delayed by a hub",
        "keyboards, mice and keypads, none delayed by a hub",
    )
    return ok("\n".join([title, *lines]))


# At high speed (480 Mbit/s) USB sound cards get audio in 125 µs packets, at full speed in 1 ms packets,
# which adds up to about a millisecond.
@check("system", "USB audio")
def usb_audio(facts):
    cards = [UsbDevice.of_sound_card(os.path.basename(path)) for path in paths("/sys/class/sound/card[0-9]*")]
    cards = [card for card in cards if card]
    if not cards:
        return None
    lines = []
    for card in cards:
        mark = "!" if card.slow else "✓"
        lines.append(f"{mark} {card.label}: {card.speed} Mbit/s ({card.packets}), {card.where}")
        if card.slow:
            lines.append("    its sound comes about a millisecond later than at 480 Mbit/s (estimated)")
    slow = [card.label for card in cards if card.slow]
    if slow:
        title = count_of(len(cards), "sound card, at full speed", f"sound cards, {len(slow)} at full speed")
        return warn(
            "\n".join([title, *lines]),
            f"plug {', '.join(slow)} into another port, without the hub or dock (it should show 480 Mbit/s). "
            "If it stays at 12, the card itself supports only USB 1 speed",
        )
    title = count_of(len(cards), "sound card, at high speed", "sound cards, all at high speed")
    return ok("\n".join([title, *lines]))


# --- a running osu ------------------------------------------------------------


@check("osu", "Variables")
def variables(facts):
    if not facts.environ:
        return info("cannot read them (another user's process?)")
    ours = re.compile(
        "OSU_FRAMEWORK_(MAXIMUM_FPS|KEY_DELAY|LATE_CURSOR|FRAME_PACING|FRAME_PACING_MAX_SLOTS"
        "|FRAME_PACING_DEADLINE|FRAME_PACING_WAKE_UPDATE|FRAME_LOG|GPU_FENCE)"
        "|ALSAFORCE_(RATE|PERIOD|BUFFER)|SDL_VIDEO_?DRIVER"
    )
    detail = " ".join(f"{name}={value}" for name, value in facts.environ.items() if ours.fullmatch(name))
    detail = detail.replace(f"={os.path.expanduser('~')}/", "=~/") or "none of the launcher's"
    if facts.environ.get("WAYLAND_DISPLAY") and sdl_driver(facts.environ)[1] != "x11":
        return ok(detail)
    return warn(f"{detail}\nnot on Wayland: frame pacing is off")


# The patched osu-framework asks for a 0.5 ms slice for the game threads and BASS's threads.
@check("osu", "Game threads")
def game_threads(facts):
    game = {role: thread for role, thread in facts.threads if role not in ("", "BASS")}
    bass = [thread for role, thread in facts.threads if role == "BASS"]
    nices = {role: thread.nice if thread.policy == 0 else 0 for role, thread in game.items()}
    main_nice = nices.get("Input", 0)

    lines = [f"{role:<6}  {thread}" for role, thread in game.items()]
    for text, count in Counter(map(str, bass)).items():
        lines.append(f"BASS    {text}" if count == 1 else f"BASS    {count}× {text}")
    # Threads which tools made real-time, or reniced apart from the main and Update threads.
    others = [
        f"{thread.name}: {thread.sched}"
        for role, thread in facts.threads
        if not role and (thread.policy != 0 or thread.nice not in (main_nice, nices.get("Update", 0)))
    ]
    if others:
        lines.append(f"others  {', '.join(others)}")
    missing = [role for role in ("Update", "Draw", "Audio") if role not in game]
    if len(missing) == 3:
        lines.append("only the main thread (osu still starting, or single-threaded mode)")
        return info("\n".join(lines))
    if missing:
        lines.append(f"not found: {' '.join(missing)}")

    hints = []
    sliced = [(role, thread) for role, thread in facts.threads if role and thread.policy == 0 and thread.slice_ns]
    default_slice = [role for role, thread in sliced if thread.slice_ns > 500000]
    if default_slice and len(default_slice) == len(sliced):
        # No thread asked for a slice: a build without the patch, such as the official osu.
        hints.append(
            "this osu build keeps the default slice; the launcher's source build asks for 0.5 ms, "
            "so a busy CPU keeps its game threads waiting less"
        )
    elif default_slice:
        hints.append(
            f"{' '.join(dict.fromkeys(default_slice))} kept the default slice: a busy CPU can keep them waiting longer.\n"
            "The patched osu-framework asks for 0.5 ms on Linux 6.12 and later"
        )
    # The main thread (Input) starts the others, which inherit its nice value.
    if "Input" in game and game["Input"].policy == 0:
        lost = [role for role, thread in game.items() if thread.policy == 0 and thread.nice > main_nice]
        if lost:
            hints.append(f"{' '.join(lost)} did not get the main thread's nice {main_nice} (from gamemode's renice)")
    return info("\n".join(lines), "\n".join(hints)) if hints else ok("\n".join(lines))


# The CPUs which the threads may use.
@check("osu", "CPU cores")
def cpu_cores(facts):
    allowed = {
        role: thread.cpus for role, thread in facts.threads if role in ("Input", "Update", "Draw") and thread.cpus
    }
    if not allowed:
        return info("cannot read which ones osu may use")
    total = len(facts.online_cpus)
    # The list can also have CPUs which are not online.
    counts = {role: len(cpu_list(cpus) & facts.online_cpus) for role, cpus in allowed.items()}
    fewest = min(counts.values())
    if fewest == total:
        return ok(f"osu may use all {total} CPUs")
    if len(set(allowed.values())) == 1:
        detail = f"osu may use only {fewest} of {total} CPUs: {allowed.popitem()[1]}"
    else:
        lines = [f"{role:<6}  {counts[role]} of {total} CPUs: {cpus}" for role, cpus in allowed.items()]
        detail = "\n".join(["osu may not use all CPUs", *lines])
    if facts.under_gamemode and facts.gamemode.pins:
        hint = f"gamemode's pin_cores does this. Add to {facts.gamemode.user_ini}:\n[cpu]\npin_cores=no"
    else:
        hint = "something limits it: taskset, a cgroup, or the command prefix in the launcher"
    # Hybrid CPUs have fast and slow cores, and some X3D CPUs have more L3 cache on one half.
    mixed = exists("/sys/devices/cpu_atom") or len(facts.l3_sizes) > 1
    if mixed and fewest >= 8:
        return info(f"{detail}\nthis CPU has different kinds of cores, so this can be on purpose", hint)
    return warn(f"{detail}\nosu's threads and other programs share these, so a thread can wait for a free one", hint)


# The playback devices which osu has open, and the parameters the cards got.
@check("osu", "Audio")
def audio(facts):
    results = []
    for path in paths(f"/proc/{facts.pid}/fd/*"):
        try:
            device = re.fullmatch(r"/dev/snd/pcmC([0-9]+)D([0-9]+)p", os.readlink(ROOT + path))
        except OSError:
            continue
        if device:
            results.append(audio_device(facts, device[1], device[2]))
    return results or info(
        "no ALSA playback device open: osu plays through the sound server, which adds its own buffer",
        "pick the card in the launcher, which gives it to osu alone",
    )


def audio_device(facts, card, device):
    name = f"card {card}, device {device}"
    params = read(f"/proc/asound/card{card}/pcm{device}p/sub0/hw_params")
    got = {
        "RATE": find(r"^rate: (\d+)", params),
        "PERIOD": find(r"^period_size: (\d+)", params),
        "BUFFER": find(r"^buffer_size: (\d+)", params),
    }
    if not all(got.values()):
        return info(f"{name}: open, but not playing")
    rate, period, buffer = got.values()

    def ms(frames):
        return f"{int(frames) * 1000 / int(rate):.2f} ms"

    lines = [
        f"{name}, exclusive",
        f"{rate} Hz, period {period} frames ({ms(period)}), buffer {buffer} frames ({ms(buffer)})",
    ]
    usb = UsbDevice.of_sound_card(f"card{card}")
    if usb:
        lines.append(f"{usb.label}, USB {usb.speed} Mbit/s ({usb.packets}), {usb.where}")
    wanted = {name: facts.environ.get(f"ALSAFORCE_{name}") for name in got}
    differs = [
        f"ALSAFORCE_{name}={wanted[name]}, the card got {value}"
        for name, value in got.items()
        if wanted[name] and wanted[name] != value
    ]
    if differs:
        lines.append("; ".join(differs))
    if usb and usb.slow:
        lines.append(
            "at 12 Mbit/s the card gets audio in 1 ms packets instead of 125 µs ones, "
            "which adds up to about a millisecond (estimated)"
        )
        return warn(
            "\n".join(lines),
            "plug it into another port, without the hub or dock (lsusb -t should show it at 480M). "
            "If it stays at 12M, the card itself supports only USB 1 speed",
        )
    if differs:
        return warn("\n".join(lines), "the driver rounded the values to ones it supports: pick those in the launcher")
    return ok("\n".join(lines))


@check("osu", "Gamemode")
def gamemode_runs(facts):
    if facts.under_gamemode is None:
        return info("cannot tell if osu runs under gamemoderun (another user's process?)")
    if facts.under_gamemode:
        return ok("osu runs under gamemoderun")
    if not facts.gamemode:
        return None  # reported above
    if facts.cpu_slow and facts.gamemode.governor == "performance":
        return info(
            "osu runs without it. It sets the performance governor while osu runs, see CPU clocks",
            "turn on Gamemode in the launcher, under Extras",
        )
    return info("osu runs without it")


# --- what this cannot see, with hints for checking it by hand -------------------

TIPS = [
    (
        "Keyboard, keypad, mouse",
        "their own settings: polling rate, and the actuation point of analog keys",
        "set them in the device's own app; a shallow actuation point sends the press before the key bottoms out",
    ),
    (
        "After the sound card",
        "wired headphones add nothing; speakers with built-in processing a few ms; Bluetooth tens of ms",
        "",
    ),
    ("Display", "response time and overdrive", "set them in the monitor's menu"),
    (
        "The whole chain",
        "from key press to sound, the real delay",
        "record the key's click and the hit sound with a phone held close to both; the gap between them is the delay",
    ),
]
LIVE_TIPS = [
    (
        "Compositor",
        "whether osu is shown directly (direct scanout), without the compositor drawing it first",
        "`osu-perf doctor --live` counts it for each frame on niri",
    ),
    (
        "Hit sounds",
        "if the sound files of the skin or map start with silence, each click sounds late",
        "`osu-perf doctor --live` checks the files which osu plays (with Frame log on)",
    ),
]


# --- the programs which come with Nix -------------------------------------------

FLAKE = os.environ.get("OSU_PERF_FLAKE", "")
# The live view shows only the frames of the patched osu, which is built for x86_64.
HAS_LIVE = bool(FLAKE) and platform.machine() == "x86_64"


def fail(*lines):
    print(*lines, sep="\n", file=sys.stderr)
    sys.exit(1)


def usage():
    print(USAGE, file=sys.stderr)
    sys.exit(2)


def build(attribute, name):
    """The path of a package of the flake. Only what needs it pays for the download."""
    command = ["nix", "build", "--no-link", "--print-out-paths", f"{FLAKE}#{attribute}^out"]
    try:
        return subprocess.run(command, stdout=subprocess.PIPE, check=True, text=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        fail(f"osu-perf-doctor: cannot get {name}")


def live(args):
    if not HAS_LIVE:
        fail("osu-perf-doctor: no live view here, as the patched osu! is only built for x86_64")
    print(
        "getting the live view: the first time, this downloads the Rust compiler and takes some minutes",
        file=sys.stderr,
    )
    program = f"{build('live', 'the live view')}/bin/osu-perf-live"
    os.execv(program, [program, *args])


def run_bpftrace(args, given, bpftrace_args):
    """Runs bpftrace as root, with what BPFTRACE_ARGS gives. GIVEN is its path, if sudo started this."""
    bpftrace = given
    if not bpftrace:
        # It comes with all of LLVM and clang. Built before sudo, as the user.
        print("getting bpftrace: the first time, this downloads up to 1.7 GiB", file=sys.stderr)
        bpftrace = build("bpftrace", "bpftrace")
    if os.getuid() != 0:
        print(f"{args[0]} traces the kernel with bpftrace, which needs root: running it with sudo", file=sys.stderr)
        command = ["sudo", "--", os.environ["OSU_PERF_DOCTOR"], *args, "--bpftrace", bpftrace]
        try:
            os.execvp("sudo", command)
        except OSError as error:
            fail(f"osu-perf-doctor: cannot run sudo: {error.strerror}")
    program = f"{bpftrace}/bin/bpftrace"
    os.execv(program, [program, "--no-warnings", "-B", "line", *bpftrace_args()])


def script(name):
    """The path of a bpftrace script, which is next to this file."""
    return os.path.join(os.path.dirname(os.path.realpath(__file__)), name)


def display_names():
    """The names of the displays, such as DP-1, by card and CRTC index, as lines for bpftrace."""
    lines = []
    for path in paths("/sys/kernel/debug/dri/[0-9]*/state"):
        card = path.split("/")[5]
        if not exists(f"/sys/class/drm/card{card}"):
            continue
        crtcs, connector = {}, ""
        for line in read(path).split("\n"):
            key, _, value = line.partition(":") if line.startswith(("crtc[", "connector[")) else line.partition("=")
            value = value.strip()
            if key.startswith("crtc["):
                crtcs[value] = len(crtcs)
            elif key == "\tcrtc" and connector and value in crtcs:
                lines.append(f'\t@name[(int64){int(card) * 64 + crtcs[value]}] = "{connector}";')
            if not line.startswith("\t"):
                connector = value if key.startswith("connector[") else ""
    return lines


def watch(args):
    slow_us, every, given = "500", "0", ""
    options = iter(args[1:])
    for option in options:
        if option == "--all":
            every = "1"
        elif option == "--slow":
            slow_us = next(options, "")
            if not re.fullmatch("[0-9]+", slow_us):
                usage()
        elif option == "--bpftrace":  # from the call with sudo
            given = next(options, "")
        else:
            usage()

    def bpftrace_args():
        amdgpu = exists("/sys/module/amdgpu")
        parts = []
        for name in ["watch.bt", "watch-amdgpu.bt"] if amdgpu else ["watch.bt"]:
            with open(script(name)) as file:
                parts.append(file.read())
        # The type of an empty map would be unknown.
        parts += ["BEGIN\n{", '\t@name[(int64)-1] = "";', *display_names(), "}"]
        return ["-e", "\n".join(parts), str(int(slow_us) * 1000), every, "1" if amdgpu else "0"]

    run_bpftrace(args, given, bpftrace_args)


def watch_sound(args):
    if len(args) != 1 and (len(args) != 3 or args[1] != "--bpftrace"):
        usage()

    def bpftrace_args():
        if not exists("/sys/module/snd_pcm"):
            fail("no sound card: the kernel module snd_pcm is not loaded")
        return [script("watch-sound.bt")]

    run_bpftrace(args[:1], args[2] if len(args) == 3 else "", bpftrace_args)


# --- printing -------------------------------------------------------------------


def all_results(facts):
    """(section, results) of everything."""
    yield "System", run_checks("system", facts)
    if facts.pid:
        yield f"osu (pid {facts.pid})", run_checks("osu", facts)
    else:
        not_running = info("start osu and run this again to check what it got")
        not_running.name = "Not running"
        yield "osu", [not_running]
    tips = TIPS
    if HAS_LIVE:
        tips = [LIVE_TIPS[0], TIPS[0], LIVE_TIPS[1], *TIPS[1:]]
    yield "Not checked here", [Result("tip", detail, hint, name) for name, detail, hint in tips]


def print_json(facts):
    items = [{"section": section, **asdict(result)} for section, results in all_results(facts) for result in results]
    print(json.dumps(items, ensure_ascii=False, separators=(",", ":")))


def print_text(facts):
    color = sys.stdout.isatty() and not os.environ.get("NO_COLOR")
    codes = {"bold": 1, "tip": 2, "ok": 32, "✓": 32, "warn": 33, "!": 33, "info": 36}

    def paint(style, text):
        return f"\x1b[{codes[style]}m{text}\x1b[0m" if color else text

    for section, results in all_results(facts):
        print(f"\n{paint('bold', section)}")
        for result in results:
            first, *more = result.detail.split("\n")
            print(f"  {paint(result.status, f'{result.status:<4}')}  {paint('bold', result.name)}: {first}")
            for line in more:
                if line.startswith(("✓ ", "! ")):
                    line = paint(line[0], line[0]) + line[1:]
                print(f"        {line}")
            for i, line in enumerate(result.hint.split("\n") if result.hint else []):
                print(f"        {paint('tip', ('  ' if i else '→ ') + line)}")
        sys.stdout.flush()


def main(args):
    # End quietly on Ctrl-C and in `| head`. Programs started from here inherit an ignored SIGPIPE.
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    if signal.getsignal(signal.SIGINT) is signal.default_int_handler:
        signal.signal(signal.SIGINT, signal.SIG_DFL)
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

    if args and args[0] in ("--live", "--watch", "--watch-sound"):
        if not FLAKE:
            fail(
                f"{args[0]} needs programs which come with Nix (https://nixos.org/download/). With Nix, run:",
                f"  nix run github:rszyma/osu-perf-launcher#doctor -- {' '.join(args)}",
            )
        if args[0] == "--live":
            live(args[1:])
        elif args[0] == "--watch":
            watch(args)
        else:
            watch_sound(args)

    pid, as_json = None, False
    options = iter(args)
    for option in options:
        if option == "--json":
            as_json = True
        elif option == "--pid":
            pid = next(options, "")
            if not re.fullmatch("[0-9]+", pid):
                usage()
        else:
            usage()
    (print_json if as_json else print_text)(Facts(pid))


if __name__ == "__main__":
    main(sys.argv[1:])
