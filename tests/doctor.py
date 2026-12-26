"""Tests the checks of the doctor on made-up systems.

Run it with `nix flake check`, or alone with `python3 tests/doctor.py nix/pkgs/osu-perf/doctor.py`.
"""

import gzip
import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest import mock

CPU = "/sys/devices/system/cpu"
USB = "/sys/bus/usb/devices"
PID = "/proc/1000"


def stat(pid, name, nice=0, priority=0, policy=0):
    """/proc/PID/stat. Fields 19, 40 and 41 are the nice value, the priority and the policy."""
    fields = ["0"] * 52
    fields[0:3] = [str(pid), f"({name})", "S"]
    fields[18], fields[39], fields[40] = str(nice), str(priority), str(policy)
    return " ".join(fields)


def process(pid, name, **kwargs):
    return {f"/proc/{pid}/comm": name, f"/proc/{pid}/stat": stat(pid, name, **kwargs)}


def thread(tid, name, slice_ns=500000, cpus="0-3", **kwargs):
    task = f"{PID}/task/{tid}"
    return {
        f"{task}/comm": name,
        f"{task}/stat": stat(tid, name, **kwargs),
        f"{task}/sched": f"se.slice                       :        {slice_ns}\n",
        f"{task}/status": f"Name:\t{name}\nCpus_allowed:\tf\nCpus_allowed_list:\t{cpus}\n",
    }


def usb(port, speed, name):
    return {f"{USB}/{port}/speed": speed, f"{USB}/{port}/product": name}


def keyboard(port):
    return {f"{USB}/{port}/{port}:1.0/0003:1.2/input/input5/capabilities/key": "1 0 1000120000000007 ff9f387ad9415fff"}


def sound_card(port, number=1):
    return {
        f"{USB}/{port}/{port}:1.0/x": "",
        f"/sys/class/sound/card{number}/device": ("link", f"{USB}/{port}/{port}:1.0"),
    }


def cpufreq(driver, governor, preference=None):
    files = {f"{CPU}/cpufreq/policy0/scaling_driver": driver, f"{CPU}/cpufreq/policy0/scaling_governor": governor}
    if preference:
        files[f"{CPU}/cpufreq/policy0/energy_performance_preference"] = preference
    return files


def kernel_config(text):
    return {"/proc/config.gz": gzip.compress(text.encode())}


def config(*lines):
    return {"/home/player/.config/gamemode.ini": "\n".join(lines)}


GAMEMODE = {"BIN/gamemoderun": "#!/bin/sh\n"}
SYSTEM = {
    "/proc/sys/kernel/osrelease": "6.18.3",
    "/proc/cmdline": "quiet",
    "/proc/self/timerslack_ns": "50000",
    f"{CPU}/online": "0-3",
    "/sys/devices/system/clocksource/clocksource0/current_clocksource": "tsc",
    **{f"{CPU}/cpu{n}/cache/index3/size": "32768K" for n in range(4)},
    **{f"{CPU}/cpu{n}/cpufreq/cpuinfo_max_freq": "5000000" for n in range(4)},
    **kernel_config("CONFIG_HZ=1000\nCONFIG_PREEMPT=y\nCONFIG_PREEMPT_DYNAMIC=y\nCONFIG_HIGH_RES_TIMERS=y\n"),
}
OSU = {
    **SYSTEM,
    **process(1000, "osu!"),
    f"{PID}/maps": "7f00 r-xp /lib/libc.so.6\n",
    f"{PID}/environ": "HOME=/x\0WAYLAND_DISPLAY=wayland-1\0OSU_FRAMEWORK_MAXIMUM_FPS=450\0"
    "ALSAFORCE_RATE=48000\0ALSAFORCE_PERIOD=48\0ALSAFORCE_BUFFER=96\0",
    **thread(1000, "osu!"),
    **thread(1003, "Update (GameThr"),
    **thread(1004, "Draw (GameThrea"),
    **thread(1005, "Audio (GameThre"),
    **thread(1006, "Audio (GameThre"),
    **thread(1007, "Audio (GameThre"),
    **thread(1008, ".NET Finalizer", slice_ns=2800000),
}
PLAYING = {
    f"{PID}/fd/7": ("link", "/dev/snd/pcmC1D0p"),
    f"{PID}/fd/8": ("link", "/dev/null"),
    "/proc/asound/card1/pcm0p/sub0/hw_params": "access: MMAP_INTERLEAVED\nformat: S32_LE\n"
    "rate: 48000 (48000/1)\nperiod_size: 48\nbuffer_size: 96\n",
}
UNCORE = {
    "/sys/class/powercap/intel-rapl/intel-rapl:0/intel-rapl:0:0/name": "core",
    "/sys/class/powercap/intel-rapl/intel-rapl:0/intel-rapl:0:0/energy_uj": "1",
    "/sys/class/powercap/intel-rapl/intel-rapl:0/intel-rapl:0:1/name": "uncore",
    "/sys/class/powercap/intel-rapl/intel-rapl:0/intel-rapl:0:1/energy_uj": "1",
}


def write(directory, files):
    """Writes {path: text, bytes or ("link", target)}. BIN is a folder next to the made-up /."""
    for path, content in files.items():
        full = f"{directory}/{path}" if path.startswith("BIN") else f"{directory}/root{path}"
        os.makedirs(os.path.dirname(full), exist_ok=True)
        if isinstance(content, tuple):
            target = content[1]
            os.symlink(target if target.startswith("/dev") else f"{directory}/root{target}", full)
            continue
        with open(full, "wb") as file:
            file.write(content if isinstance(content, bytes) else content.encode())
        os.chmod(full, 0o755)


class DoctorTest(unittest.TestCase):
    def results(self, files, env=None):
        """{name: result} of a system with these files. "osu NAME" is a check of the running osu."""
        with tempfile.TemporaryDirectory() as directory:
            directory = os.path.realpath(directory)
            os.makedirs(f"{directory}/root")
            write(directory, files)
            environ = {"HOME": "/home/player", "PATH": f"{directory}/BIN:{os.environ['PATH']}", **(env or {})}
            output = io.StringIO()
            with (
                mock.patch.dict(os.environ, environ, clear=True),
                mock.patch.object(doctor, "ROOT", f"{directory}/root"),
                redirect_stdout(output),
            ):
                doctor.print_json(doctor.Facts())
            items = json.loads(output.getvalue())
        return {("osu " if item["section"].startswith("osu (") else "") + item["name"]: item for item in items}

    def check(self, files, name, status, *texts, env=None):
        """The check gives this status, and its texts have these parts."""
        results = self.results(files, env)
        self.assertIn(name, results)
        result = results[name]
        self.assertEqual(result["status"], status, result)
        for text in texts:
            self.assertIn(text, f"{result['detail']}\n{result['hint']}")
        return result

    def test_good_system(self):
        results = self.results({**OSU, **PLAYING, **cpufreq("amd-pstate-epp", "performance", "performance")})
        self.assertEqual({name for name, result in results.items() if result["status"] == "warn"}, set())
        for name in ("Kernel", "Preemption", "Clock source", "Timers", "CPU clocks", "osu Game threads", "osu Audio"):
            self.assertEqual(results[name]["status"], "ok", results[name])

    def test_empty_system(self):
        self.check({}, "Not running", "info")

    def test_old_kernel(self):
        self.check({**SYSTEM, "/proc/sys/kernel/osrelease": "6.8.0-45-generic"}, "Kernel", "warn", "before 6.12")
        self.check({**SYSTEM, "/proc/sys/kernel/osrelease": "7.0-rc1"}, "Kernel", "ok")

    def test_preemption(self):
        lazy = kernel_config("CONFIG_HZ=250\nCONFIG_PREEMPT_LAZY=y\n")
        self.check({**SYSTEM, **lazy}, "Preemption", "info", "4 ms at CONFIG_HZ=250", "use a kernel built with")
        self.check({**SYSTEM, "/proc/cmdline": "quiet preempt=none"}, "Preemption", "warn", "boot with preempt=full")
        self.check({**SYSTEM, "/sys/kernel/debug/sched/preempt": "none (voluntary) full"}, "Preemption", "info")
        self.check({}, "Preemption", "info", "no /proc/config.gz")

    def test_slow_timers(self):
        self.check({**SYSTEM, "/proc/cmdline": "highres=off"}, "Timers", "warn")
        self.check({**SYSTEM, "/proc/self/timerslack_ns": "1000"}, "Timer slack", "ok")

    def test_hpet(self):
        files = {"/sys/devices/system/clocksource/clocksource0/current_clocksource": "hpet"}
        self.check({**SYSTEM, **files}, "Clock source", "warn", "hpet: each clock read")

    def test_cpu_clocks(self):
        self.check({**SYSTEM, **cpufreq("acpi-cpufreq", "powersave")}, "CPU clocks", "warn", "lowest clock")
        self.check({**SYSTEM, **cpufreq("intel_pstate", "powersave", "balance_power")}, "CPU clocks", "warn", "slowly")
        self.check({**SYSTEM, **cpufreq("intel_pstate", "powersave", "performance")}, "CPU clocks", "info", "itself")
        self.check({**SYSTEM, **cpufreq("acpi-cpufreq", "schedutil")}, "CPU clocks", "info", "Check again while osu")
        self.check({**OSU, **cpufreq("acpi-cpufreq", "schedutil")}, "CPU clocks", "warn", "clocks down while idle")

    def test_gpu_clocks(self):
        path = "/sys/class/drm/card1/device/power_dpm_force_performance_level"
        self.check({**SYSTEM, path: "auto"}, "GPU clocks", "info", f"echo high | sudo tee {path}")
        self.check({**OSU, path: "auto"}, "GPU clocks", "warn")
        self.check({**OSU, path: "high"}, "GPU clocks", "ok", "card1: high")

    def test_battery(self):
        mouse = {"/sys/class/power_supply/a/type": "Battery", "/sys/class/power_supply/a/scope": "Device"}
        laptop = {"/sys/class/power_supply/b/type": "Battery", "/sys/class/power_supply/b/status": "Discharging"}
        self.assertNotIn("Power", self.results({**SYSTEM, **mouse, "/sys/class/power_supply/a/status": "Discharging"}))
        self.check({**SYSTEM, **mouse, **laptop}, "Power", "warn", "on battery")

    def test_heat(self):
        chips = {
            "/sys/class/hwmon/hwmon1/name": "k10temp",
            "/sys/class/hwmon/hwmon1/temp1_input": "91500",
            "/sys/class/hwmon/hwmon2/name": "amdgpu",
            "/sys/class/hwmon/hwmon2/temp1_input": "60000",
        }
        self.check({**SYSTEM, **chips}, "Temperatures", "warn", "CPU 91 °C, GPU 60 °C: the CPU can clock down")
        self.check(
            {**SYSTEM, **chips, "/sys/class/hwmon/hwmon1/temp1_crit": "105000"}, "Temperatures", "ok", "Check again"
        )

    def test_gamemode(self):
        self.check(SYSTEM, "Gamemode", "info", "not installed")
        self.check(
            {**SYSTEM, **GAMEMODE, **config("[general]", "renice = 10 ; higher")}, "Gamemode", "ok", "renice=10,"
        )
        self.check({**SYSTEM, **GAMEMODE, **config("[general]", "renice=high")}, "Gamemode", "info", "renice=0")

    def test_gamemode_mixed_cores(self):
        cache = {f"{CPU}/cpu0/cache/index3/size": "98304K"}
        self.check({**SYSTEM, **GAMEMODE, **cache}, "Gamemode", "info", "different kinds of cores", "pin_cores=no")
        off = config("[general]", "renice=10", "[cpu]", "pin_cores=no")
        self.check({**SYSTEM, **GAMEMODE, **cache, **off}, "Gamemode", "ok", "pin_cores=no")
        parked = config("[general]", "renice=10", "[cpu]", "park_cores=yes")
        self.check({**SYSTEM, **GAMEMODE, **cache, **parked}, "Gamemode", "ok", "no (park_cores replaces it)")

    def test_gamemode_integrated_gpu(self):
        files = {**SYSTEM, **GAMEMODE, **UNCORE, **cpufreq("acpi-cpufreq", "schedutil")}
        self.check(files, "Gamemode", "warn", "more than 0.3 times", "powersave is the lowest clock")
        negative = config("[general]", "igpu_power_threshold=-1")
        self.check({**files, **negative}, "Gamemode", "warn", "more than 1 times", "10000 does")
        off = config("[general]", "renice=10", "igpu_power_threshold=10000")
        self.check({**files, **off}, "Gamemode", "ok")

    def test_osu_and_gamemode(self):
        self.check({**OSU, **GAMEMODE}, "osu Gamemode", "info", "osu runs without it")
        slow = cpufreq("acpi-cpufreq", "schedutil")
        self.check({**OSU, **GAMEMODE, **slow}, "osu Gamemode", "info", "turn on Gamemode")
        self.check({**OSU, f"{PID}/maps": "/lib/libgamemodeauto.so.0"}, "osu Gamemode", "ok")

    def test_programs(self):
        self.check(
            {**SYSTEM, **process(50, ".gammastep-wrap")},
            "Night light",
            "warn",
            "every 5 seconds",
            "switch to wlsunset",
            "/home/player/.config/gamemode.ini:\n[custom]\nstart=",
            "pkill -USR1 gammastep\nend=",
        )
        self.check({**SYSTEM, **process(50, "redshift")}, "Night light", "warn", "play: pkill redshift", "[custom]")
        self.check({**SYSTEM, **process(50, "wlsunset")}, "Night light", "info", "wlsunset runs")
        self.check({**SYSTEM, **process(50, "rtkit-daemon")}, "Priority limits", "info", "rtkit runs")

    def test_niri(self):
        client = {**process(40, "niri"), "/proc/40/cmdline": "niri\0msg\0event-stream\0"}
        niri = {**process(60, "niri"), "/proc/60/cmdline": "/bin/niri\0--session\0"}
        nested = {**process(70, ".niri-wrapped", policy=2, priority=5), "/proc/70/cmdline": "niri\0"}
        self.assertNotIn("niri priority", self.results({**SYSTEM, **client}))
        self.check({**SYSTEM, **client, **niri, **nested}, "niri priority", "info", "-p 5 60 ")
        env = {"NIRI_SOCKET": "/run/user/1000/niri.wayland-1.70.sock"}
        self.check({**SYSTEM, **client, **niri, **nested}, "niri priority", "ok", env=env)

    def test_session(self):
        self.check(SYSTEM, "Session", "ok", env={"WAYLAND_DISPLAY": "wayland-1"})
        env = {"WAYLAND_DISPLAY": "wayland-1", "SDL_VIDEODRIVER": "x11,wayland"}
        self.check(SYSTEM, "Session", "warn", "unset SDL_VIDEODRIVER", env=env)
        self.check(SYSTEM, "Session", "ok", env={**env, "SDL_VIDEO_DRIVER": "wayland"})
        self.check(SYSTEM, "Session", "info", "SSH", env={"SSH_CONNECTION": "x"})

    def test_usb_input(self):
        files = {**SYSTEM, **usb("1-2", "480", "Hub"), **usb("1-2.1", "12", " Keyboard"), **keyboard("1-2.1")}
        self.check(files, "USB input", "info", "1 of 1 keyboards", "! Keyboard: 12 Mbit/s (polls at 1 kHz", "delays it")
        self.check({**files, f"{USB}/1-2/speed": "12"}, "USB input", "ok", "passes it straight through")
        mouse = {**usb("1-3", "480", "Mouse"), **keyboard("1-3")}
        self.check({**SYSTEM, **mouse}, "USB input", "ok", "1 keyboard, mouse or keypad", "port 1-3, no hub")
        buttons = {f"{USB}/1-3/1-3:1.0/0003:1.2/input/input5/capabilities/key": "3000000000000 0"}
        self.assertNotIn("USB input", self.results({**SYSTEM, **usb("1-3", "480", "Headset"), **buttons}))

    def test_usb_audio(self):
        files = {**SYSTEM, **usb("1-4", "12", "DAC"), **sound_card("1-4")}
        self.check(files, "USB audio", "warn", "1 sound card, at full speed", "! DAC: 12 Mbit/s (1 ms packets)")
        self.check({**files, f"{USB}/1-4/speed": "480"}, "USB audio", "ok", "✓ DAC: 480 Mbit/s")

    def test_variables(self):
        result = self.check(OSU, "osu Variables", "ok", "OSU_FRAMEWORK_MAXIMUM_FPS=450 ALSAFORCE_RATE=48000")
        self.assertNotIn("WAYLAND_DISPLAY", result["detail"])
        x11 = {f"{PID}/environ": "WAYLAND_DISPLAY=wayland-1\0SDL_VIDEODRIVER=x11\0"}
        self.check({**OSU, **x11}, "osu Variables", "warn", "not on Wayland")
        self.check({**OSU, f"{PID}/environ": ""}, "osu Variables", "info", "another user")

    def test_threads(self):
        result = self.check(OSU, "osu Game threads", "ok", "BASS    2× nice 0, slice 0.50 ms")
        self.assertNotIn("Finalizer", result["detail"])
        update = thread(1003, "Update (GameThr", slice_ns=2800000)
        self.check({**OSU, **update}, "osu Game threads", "info", "Update kept the default slice")
        stock = {}
        for tid, name in enumerate(["osu!", "Update (GameThr", "Draw (GameThrea", "Audio (GameThre"], 1000):
            stock.update(thread(tid if tid == 1000 else tid + 2, name, slice_ns=2800000))
        bass = {
            **thread(1006, "Audio (GameThre", slice_ns=2800000),
            **thread(1007, "Audio (GameThre", slice_ns=2800000),
        }
        self.check({**OSU, **stock, **bass}, "osu Game threads", "info", "this osu build keeps the default slice")

    def test_thread_priorities(self):
        self.check(
            {**OSU, **thread(1000, "osu!", nice=-10)}, "osu Game threads", "info", "Update Draw Audio did not get"
        )
        files = {**OSU, **thread(1003, "Update (GameThr", policy=1, priority=5), **thread(1009, "x y) z", nice=5)}
        self.check(files, "osu Game threads", "ok", "Update  FIFO 5 (real-time)", "others  x y) z: nice 5")

    def test_single_threaded(self):
        files = {
            path: text
            for path, text in OSU.items()
            if not path.startswith(tuple(f"{PID}/task/100{n}" for n in "34567"))
        }
        self.check(files, "osu Game threads", "info", "only the main thread")

    def test_cpu_cores(self):
        self.check(OSU, "osu CPU cores", "ok", "all 4 CPUs")
        self.check({**OSU, **thread(1004, "Draw (GameThrea", cpus="1,3-9")}, "osu CPU cores", "warn", "Draw    2 of 4")
        pinned = {}
        for tid, name in ((1000, "osu!"), (1003, "Update (GameThr"), (1004, "Draw (GameThrea")):
            pinned.update(thread(tid, name, cpus="0-7"))
        x3d = {f"{CPU}/online": "0-15", f"{CPU}/cpu0/cache/index3/size": "98304K"}
        gamemode = {f"{PID}/maps": "/lib/libgamemodeauto.so.0"}
        files = {**OSU, **pinned, **x3d, **gamemode}
        self.check(files, "osu CPU cores", "info", "only 8 of 16 CPUs: 0-7", "on purpose", "gamemode's pin_cores")

    def test_audio(self):
        self.check(OSU, "osu Audio", "info", "sound server")
        self.check({**OSU, **PLAYING}, "osu Audio", "ok", "period 48 frames (1.00 ms), buffer 96 frames (2.00 ms)")
        closed = {"/proc/asound/card1/pcm0p/sub0/hw_params": "closed\n"}
        self.check({**OSU, **PLAYING, **closed}, "osu Audio", "info", "not playing")
        asked = {f"{PID}/environ": "ALSAFORCE_PERIOD=32\0"}
        self.check({**OSU, **PLAYING, **asked}, "osu Audio", "warn", "ALSAFORCE_PERIOD=32, the card got 48")
        dac = {**usb("1-4", "12", "DAC"), **sound_card("1-4")}
        self.check({**OSU, **PLAYING, **dac}, "osu Audio", "warn", "DAC, USB 12 Mbit/s", "at 12 Mbit/s the card gets")

    def test_display_names(self):
        state = (
            "plane[35]: plane-1\n\tcrtc=crtc-1\n"
            "crtc[60]: crtc-0\n\tenable=0\ncrtc[63]: crtc-1\n\tenable=1\n"
            "connector[90]: DP-1\n\tcrtc=crtc-1\nconnector[95]: HDMI-A-1\n\tcrtc=(null)\n"
        )
        with tempfile.TemporaryDirectory() as directory:
            # Card 128 is the render node of card 1, with the same state.
            files = {f"/sys/kernel/debug/dri/{card}/state": state for card in (1, 128)}
            write(directory, {**files, "/sys/class/drm/card1/dev": "226:1"})
            with mock.patch.object(doctor, "ROOT", f"{directory}/root"):
                self.assertEqual(doctor.display_names(), ['\t@name[(int64)65] = "DP-1";'])

    def test_name_cut_in_a_letter(self):
        name = "Größenwahn".encode()[:3]
        files = {**OSU, **thread(1009, "x", nice=5), f"{PID}/task/1009/comm": name}
        with tempfile.TemporaryFile("w+", encoding="utf-8", errors="replace") as file:
            print(self.check(files, "osu Game threads", "ok")["detail"], file=file)
            file.seek(0)
            self.assertIn("Gr?: nice 5", file.read())


if __name__ == "__main__":
    spec = importlib.util.spec_from_file_location("doctor", sys.argv.pop(1))
    doctor = sys.modules["doctor"] = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(doctor)
    unittest.main()
