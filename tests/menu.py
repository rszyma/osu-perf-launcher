"""Tests the menu of the launcher with key presses in a virtual terminal.

nix, the sound cards and osu! are stand-ins. Run it with `nix flake check`, or one test with
`python3 tests/menu.py <osu-perf>/bin/osu-perf NAME`. -v prints what it saw.
"""

import fcntl
import multiprocessing
import json
import os
import pty
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import traceback

import pyte

KEYS = {
    "up": "\x1b[A", "down": "\x1b[B", "right": "\x1b[C", "left": "\x1b[D",
    "enter": "\r", "esc": "\x1b", "backspace": "\x7f", "quit": "\x11", "save": "\x13",
}  # fmt: skip
FRAME_END = b"\x1b[?2026l"
PINK = "ff87d7"
BLUE = "87d7ff"

ONE_DOWNLOAD = "this path will be fetched (271.7 MiB download, 900.0 MiB unpacked):\n  /nix/store/x-osu"
BUILDS = "these %d derivations will be built:\n"
OSU_BUILD = "  /nix/store/x-osu-lazer-2026.1223.1-source.drv\n"
SMALL_BUILD = "  /nix/store/x-wrapper.drv\n"
TWO_DOWNLOADS = (
    "these 2 paths will be fetched (1.4 GiB download, 3.0 GiB unpacked):\n  /nix/store/x-a\n  /nix/store/x-b"
)
CARDS = """ 8 [DX1            ]: USB-Audio - DX1
                      Topping DX1 at usb-0000:00:14.0-1, high speed
 9 [Fake           ]: HDA-Intel - Fake Audio
                      Fake Audio at 0x6000 irq 1
"""
PCMS = """09-00: ALC257 Analog : ALC257 Analog : playback 1 : capture 1
09-01: Mic : Mic : capture 1
08-00: USB Audio : USB Audio : playback 1
"""
# The helper for the sound card: "take" holds it.
CARD_TOOL = """case "$1" in
  rates) %s ;;
  take) echo "$$" >"$HOME/holder"; %s ;;
esac"""
RATES = "echo 44100 96000"
BUSY = "echo Device or resource busy >&2; exit 1"
TAKE = "echo taken; exec sleep 60"


class Launcher:
    def __init__(self, osu="source", rows=50, picks=None, nix="", card=RATES, take=TAKE, env=None, ini=None):
        self.rows, self.nix, self.card, self.env, self.osu = rows, nix, card, env or {}, osu
        self.take = take
        self.home = tempfile.mkdtemp(prefix="osu-perf-test-")
        self.picks = self.home + "/.local/state/osu-perf-launcher/profiles/default/"
        os.makedirs(self.picks)
        for name, value in (picks or {}).items():
            with open(self.picks + name, "w") as f:
                f.write(value + "\n")
        if ini:
            os.makedirs(self.home + "/.local/share/osu")
            with open(self.home + "/.local/share/osu/framework.ini", "w") as f:
                f.write(ini)
        self.start()

    def script(self, name, text):
        os.makedirs(self.home + "/bin", exist_ok=True)
        path = f"{self.home}/bin/{name}"
        with open(path, "w") as f:
            f.write(f"#!{shutil.which('bash')}\n{text}\n")
        os.chmod(path, 0o755)

    def start(self):
        self.script("nix", f"cat >&2 <<'END'\n{self.nix}\nEND")
        self.script("osu-perf-card", CARD_TOOL % (self.card, self.take))
        for tool in ("pw-dump", "wpctl"):
            if not os.path.exists(f"{self.home}/bin/{tool}"):
                self.script(tool, "")
        os.makedirs(self.home + "/asound", exist_ok=True)
        for name, text in (("cards", CARDS), ("pcm", PCMS)):
            with open(f"{self.home}/asound/{name}", "w") as f:
                f.write(text)
        self.script("gamemoderun", 'exec "$@"')
        self.script("osu!", "env | grep ^ALSAFORCE_; echo OSU RAN")
        # A copy of the launcher which sees the stand-ins. It puts its own programs first in PATH.
        with open(LAUNCHER) as f:
            text = f.read()
        source = re.search(r"-I (/nix/store/\S+)", text)[1]
        code = self.home + "/launcher"
        os.makedirs(code, exist_ok=True)
        for name in os.listdir(source):
            if not name.endswith(".py"):
                continue
            with open(f"{source}/{name}") as f:
                module = f.read().replace("/sys/class/sound/", f"{self.home}/sound/")
            with open(f"{code}/{name}", "w") as f:
                f.write(module.replace("/proc/asound/", f"{self.home}/asound/"))
        text = text.replace(source, code).replace('export PATH="', f'export PATH="{self.home}/bin:', 1)
        text = re.sub("^export CARD_TOOL=.*", f"export CARD_TOOL={self.home}/bin/osu-perf-card", text, flags=re.M)
        prog = self.home + "/osu-perf"
        with open(prog, "w") as f:
            f.write(text)
        os.chmod(prog, 0o755)
        self.screen = pyte.Screen(130, self.rows)
        self.stream = pyte.ByteStream(self.screen)
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            env = {
                "HOME": self.home, "PATH": os.environ["PATH"], "TERM": "xterm-256color",
                "LANG": "C.UTF-8", "WAYLAND_DISPLAY": "none",
                "OSU_PERF_LAUNCHER_DEFAULT_OSU": self.osu, **self.env,
            }  # fmt: skip
            time.sleep(0.1)  # until the terminal has its size
            os.chdir(self.home)
            os.execve(prog, [prog], env)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", self.rows, 130, 0, 0))
        self.wait(lambda: "Launch" in self.text() and "checking" not in self.text())

    def read(self, timeout):
        """Reads until there is a whole frame and then a short silence."""
        end, seen = time.time() + timeout, b""
        while (left := end - time.time()) > 0:
            quiet = 0.06 if FRAME_END in seen else left
            if not select.select([self.fd], [], [], min(quiet, left))[0]:
                return
            try:
                data = os.read(self.fd, 65536)
            except OSError:  # the launcher is gone
                return
            seen += data
            self.stream.feed(data)

    def wait(self, condition):
        end = time.time() + 20
        while not condition():
            assert time.time() < end, "waited too long"
            self.read(0.2)

    def press(self, *keys):
        for key in keys:
            os.write(self.fd, KEYS.get(key, key).encode())
            self.read(5)
            assert f"{self.home}/launcher/" not in self.text(), "an error of the launcher"

    def quit(self):
        os.write(self.fd, KEYS["quit"].encode())
        os.waitpid(self.pid, 0)
        os.close(self.fd)

    def launch(self):
        self.go("Launch ", "up")
        self.press("enter")

    def text(self):
        return "\n".join(line.rstrip() for line in self.screen.display)

    def row(self):
        """The number of the row with the cursor."""
        return next(i for i, line in enumerate(self.screen.display) if "›" in line)

    def line(self):
        return self.screen.display[self.row()].rstrip()

    def go(self, name, key="down"):
        for _ in range(60):
            if name in self.line():
                return
            self.press(key)
        raise AssertionError(f"no row {name}")

    def open(self, group, setting):
        self.go(group)
        self.press("enter")
        self.go(setting)

    def saved(self, name):
        try:
            with open(self.picks + name) as f:
                return f.read().strip()
        except FileNotFoundError:
            return None


def launch_saves_and_quit_does_not():
    m = Launcher(osu="path")
    m.open("Graphics", "Display protocol")
    before = m.line()
    m.press("right")
    after = m.line()
    assert before != after and "●" in after
    m.quit()
    assert m.saved("display-protocol") is None
    m.start()
    m.open("Graphics", "Display protocol")
    assert m.line() == before
    m.press("right")
    m.launch()
    m.wait(lambda: "OSU RAN" in m.text())
    m.start()
    m.open("Graphics", "Display protocol")
    assert "●" not in m.text() and m.line() == after.replace(" ●", "")


def ctrl_s_saves():
    m = Launcher(osu="path")
    m.open("Graphics", "Display protocol")
    m.press("right")
    after = m.line()
    assert "●" in after and "ctrl+s" not in m.text().lower()
    m.press("save")
    assert 'saved the profile "default"' in m.screen.display[1]
    assert "●" not in m.text() and m.line() == after.replace(" ●", "")
    assert m.saved("display-protocol") == "x11"
    # An open list stays open.
    m.go("Profile", "up")
    m.press("enter", "save")
    assert "◉ default" in m.line() and 'saved the profile "default"' in m.screen.display[1]
    m.quit()
    m.start()
    m.open("Graphics", "Display protocol")
    assert m.line() == after.replace(" ●", "")


def layout():
    for rows in (50, 24):
        m = Launcher(rows=rows)
        assert m.line().startswith("› Launch")
        for group in ("osu!", "Graphics", "Sound", "Frames and input", "Extras"):
            m.go(group)
            m.press("enter")
            assert "osu-perf" in m.screen.display[0], "the first line is gone"
            settings = [line for line in m.screen.display if "│" in line]
            assert settings and all(line[27] == " " != line[28] for line in settings), "one column"
            m.press("esc")
            assert "│" not in m.text() and group in m.line()


def only_the_name_is_highlighted():
    m = Launcher()
    m.go("Frames and input")
    m.press("enter")
    for _ in range(18):
        m.press("down")
        line, cells = m.line(), m.screen.buffer[m.row()]
        name = re.match(r"[› │]*(\S+(?: \S+)*)", line).span(1)
        pink = [x for x in range(1, len(line)) if line[x] != " " and cells[x].fg == PINK]
        assert pink and name[0] == pink[0] and pink[-1] < name[1], line


def no_gray_values(group):
    """Checks all values of the settings of a group which left and right reach: gray is not used."""
    m = Launcher(picks={"soundcard": "Fake 0", "period": "64", "mesa-fix": "on", "click-delay": "0"})
    m.go(group)
    m.press("enter")
    for name in [line[2:24] for line in m.screen.display if "│" in line]:
        m.go(name)
        seen = []
        while (line := m.line()) not in seen:
            seen.append(line)
            color = m.screen.buffer[m.row()][28].fg
            assert line[28] != "—" and color in ("default", BLUE), f"{color}: {line}"
            m.press("right")
        m.press("u")
        m.go(name, "up")
        if "-v" in sys.argv:
            print("\n".join(seen))


def no_gray_values_osu():
    no_gray_values("osu! ")


def no_gray_values_graphics():
    no_gray_values("Graphics")


def no_gray_values_sound():
    no_gray_values("Sound")


def no_gray_values_input():
    no_gray_values("Frames and input")


def no_gray_values_extras():
    no_gray_values("Extras")


def no_gray_summaries():
    m = Launcher(picks={"frame-pacing": "0", "click-delay": "0"})
    for group in ("Graphics", "Sound", "Frames and input", "Extras"):
        m.go(group)
        assert m.screen.buffer[m.row()][28].fg in ("default", BLUE), m.line()


def blue_differs_from_a_new_profile():
    m = Launcher()

    def color():
        return m.screen.buffer[m.row()][28].fg

    for group in ("Profile", "osu! ", "Graphics", "Sound", "Frames and input", "Extras"):
        m.go(group)
        line = m.screen.buffer[m.row()]
        assert BLUE not in {line[x].fg for x in range(100)}, m.line()
    m.open("Frames and input", "Key delay")
    assert color() == "default"
    m.press("right")
    assert color() == BLUE
    m.press("left")
    assert color() == "default"
    m.go("Frame pacing", "up")
    m.press("enter")
    assert "off" in m.line() and color() == BLUE, "a default which is turned off"
    m.press("esc")
    assert "no frame pacing" in m.line() and color() == BLUE, m.line()


def summary_names_the_mesa_fixes_which_are_off():
    for picks, text in (
        ({}, ""),
        ({"mesa-stutter-fix": "0"}, " · no stutter fix"),
        ({"mesa-stutter-fix": "0", "mesa-scanout-fix": "0"}, " · no stutter fix · no direct scanout fix"),
    ):
        m = Launcher(picks={"mesa-fix": "on", **picks})
        m.go("Graphics")
        line = m.line()
        assert re.search(rf"Wayland · patched Mesa{text}( +⚠.*)?$", line), line
        blue = [m.screen.buffer[m.row()][line.index(x)].fg for x in ("Wayland", "patched", *(["no "] if text else []))]
        assert blue == ["default", BLUE, BLUE][: len(blue)], blue


def summary_has_the_buffer_of_the_card():
    for picks, text, color in (
        ({}, "as set in osu", "default"),
        ({"soundcard": "Fake 0"}, "Fake,0 · 5.80 ms buffer", "default"),
        ({"soundcard": "Fake 0", "period": "64"}, "Fake,0 · 2.90 ms buffer", BLUE),
        ({"soundcard": "Fake 0", "period": "unset"}, "Fake,0 · 20 ms buffer", "default"),
    ):
        m = Launcher(picks=picks)
        m.go("Sound")
        line = m.line()
        assert re.search(rf"Sound +{text}( +⚠.*)?$", line), line
        assert m.screen.buffer[m.row()][line.index(text) + len(text) - 1].fg == color, line


def settings_of_osu_which_turn_off_the_pacing():
    for ini, env, text, what in (
        ("Renderer = Automatic\nFrameSync = Limit2x\n", {}, "", ""),
        ("Renderer = OpenGL\nFrameSync = Unlimited\n", {}, "", ""),
        ("VolumeUniversal = 1\nRenderer = Deferred_Vulkan\n", {}, "Vulkan", "Pick Automatic or OpenGL in osu!"),
        ("Renderer = Vulkan\n", {"OSU_GRAPHICS_RENDERER": "gl"}, "", ""),
        ("FrameSync = VSync", {}, "in-game VSync", "Pick another frame limiter in osu!"),
        ("FrameSync = VSyncVRR\r\n", {}, "in-game VSync", "Pick another frame limiter in osu!"),
    ):
        m = Launcher(ini=ini, env=env)
        m.go("Frames and input")
        assert ("⚠ frame pacing doesn't work with " + text in m.line()) if text else "doesn't work" not in m.text(), (
            ini,
            m.line(),
        )
        m.open("Frames and input", "Frame pacing")
        assert m.line().rstrip().endswith("on  ⚠ doesn't work with " + text if text else "on"), (ini, m.line())
        assert what in " ".join(m.text().split()), ini
        m.press("enter")
        assert "doesn't work" not in m.text(), "it is off here too"


def card_profiles_are_named_by_their_outputs():
    names = {
        "a": ("Play HiFi quality Music (Headphones, Mic1, Mic2)", "Headphones"),
        "b": ("Play HiFi quality Music (HDMI1, HDMI2, Speaker, Headset Mic)", "HDMI1, HDMI2, Speaker"),
        "c": ("Analog Stereo Duplex", "Analog Stereo Duplex"),
        "d": ("Digital Stereo (HDMI) Output", "Digital Stereo (HDMI) Output"),
        "e": ("Record (Mic1)", "Record (Mic1)"),
        "f": ("Play HiFi quality Music (Line)", "Play HiFi quality Music (Line)"),
        "g": ("Voice Call (Line, Mic1)", "Voice Call (Line, Mic1)"),
    }
    dump = [{"type": "PipeWire:Interface:Device", "info": {"props": {"alsa.card": 9}, "params": {
        "Profile": [{"index": 0}],
        "EnumProfile": [{"index": i, "name": n, "description": d, "available": "yes"} for i, (n, (d, _)) in enumerate(names.items())],
    }}}]  # fmt: skip

    class PipeWire(Launcher):
        def start(self):
            self.script("pw-dump", f"cat <<'END'\n{json.dumps(dump)}\nEND")
            super().start()

    m = PipeWire(picks={"soundcard": "Fake 0", "card-profile": "name:a"})
    m.open("Sound", "Card profile")
    for full, short in names.values():
        assert re.search(rf"Card profile +{re.escape(short)}( ●)?$", m.line()), m.line()
        m.press("enter")
        assert f"› ◉ {short}" in m.line() and "now: Headphones" in m.text(), m.line()
        assert ("Its whole name: " + full in m.text()) == (full != short), full
        m.press("esc", "esc")
        assert f"Fake,0 · {short} · 5.80 ms buffer" in m.line(), m.line()
        m.open("Sound", "Card profile")
        m.press("right")


def the_card_is_held_while_osu_runs():
    for take, warning in (
        (TAKE, ""),
        ("echo jackd does not give the card away >&2; exit 1", "could not reserve Fake,0: jackd does not"),
    ):
        m = Launcher(osu="path", picks={"soundcard": "Fake 0"}, take=take)
        m.script("osu!", 'kill -0 "$(cat "$HOME/holder")" 2>/dev/null && echo CARD HELD; echo OSU RAN')
        m.launch()
        m.wait(lambda: "OSU RAN" in m.text())
        assert ("CARD HELD" in m.text()) == (not warning), m.text()
        assert warning in m.text(), m.text()
        os.waitpid(m.pid, 0)
        with open(m.home + "/holder") as f:
            holder = int(f.read())
        time.sleep(0.2)
        assert not os.path.exists(f"/proc/{holder}"), "the card goes back"


def the_card_profile_needs_the_tools_of_pipewire():
    class NoPipeWire(Launcher):
        def script(self, name, text):
            if name not in ("pw-dump", "wpctl"):
                super().script(name, text)

    m = NoPipeWire(picks={"soundcard": "Fake 0", "card-profile": "name:a"})
    m.open("Sound", "Card profile")
    assert "Needs pw-dump and wpctl" in m.text(), m.text()


def choices_which_ask_have_a_dot():
    m = Launcher()
    for group, name, asks in (
        ("Frames and input", "Update rate", ["other"]),
        ("osu! ", "osu source", ["local branch…", "local files…", "flake ref…"]),
        ("Extras", "Command prefix", ["command…"]),
    ):
        m.open(group, name)
        m.press("enter")
        assert re.findall(r"^  │ +· (\S+(?: \S+)*)", m.text(), re.M) == asks, name
        m.go(asks[0])
        assert "› · " + asks[0] in m.line()
        m.press("esc", "esc")
    m.go("Profile", "up")
    m.press("enter")
    assert "· new…" in m.text() and "· copy…" in m.text()


def list_of_choices():
    m = Launcher()
    m.open("Frames and input", "Key delay")
    before = m.line()
    m.press("enter")
    assert "◉ off" in m.line() and re.search("◉ off.*○ 0.25 ms.*○ 0.5 ms", m.text(), re.S)
    m.press("esc")
    assert m.line() == before and "○" not in m.text() and "│" in m.text()
    m.press("enter", "down")
    assert "› ○ 0.25 ms" in m.line(), "the cursor is next to the choice"
    m.press("enter")
    assert " 0.25 ms ●" in m.line() and "○" not in m.text()
    m.press("u")
    assert m.line() == before
    m.press("enter", "1", "5", "backspace", "7", "enter")
    assert "17 ms ●" in m.line()
    m.press("enter", "9", "9", "enter")
    assert "type a number, 0 to 20 ms" in m.screen.display[1] and "99" in m.line()


def only_the_picked_osu_is_explained():
    m = Launcher()
    m.open("osu! ", "│ osu  ")
    assert re.search(r"patched osu! +⚠ unofficial: scores are not submitted, no pp$", m.line())
    assert m.text().count("not submitted") == 1
    names = {
        "patched osu!": "with the latency patches",
        "lazer-tracking": "ppy's official build, packaged in https://github.com/",
        "system osu!": "installed on this computer",
    }
    for name, text in names.items():
        for _ in range(3):
            if name in m.line():
                break
            m.press("right")
        assert [n for n, t in names.items() if t in m.text()] == [name], name
    m.press("enter")
    for name, text in names.items():
        m.go(("◉ " if name == "system osu!" else "○ ") + name)
        assert [n for n, t in names.items() if t in m.text()] == [name], name


def list_of_an_unused_setting_closes():
    m = Launcher()
    m.open("osu! ", "osu source")
    m.press("enter")
    m.go("│ osu  ", "up")
    m.press("right")
    assert "—" in m.text() and "○" not in m.text()
    assert "enter open" in m.text() and "enter pick" not in m.text()


def system_osu_is_missing():
    class NoOsu(Launcher):
        def script(self, name, text):
            if name != "osu!":
                super().script(name, text)

    m = NoOsu(osu="path")
    m.go("osu!")
    assert re.search(r"osu! +system osu! +⚠ not found in \$PATH$", m.line()), m.line()
    m.open("osu! ", "│ osu  ")
    assert re.search(r"osu +system osu! +⚠ not found in \$PATH$", m.line()), m.line()
    m.press("enter")
    assert re.search(r"◉ system osu! +⚠ not found in \$PATH$", m.line()), m.line()


def sources():
    m = Launcher()
    clone = m.home + "/osu"
    git = ["git", "-C", clone, "-c", "user.name=t", "-c", "user.email=t"]
    subprocess.run(["git", "init", "-q", "-b", "my-branch", clone], check=True)
    subprocess.run([*git, "commit", "-q", "--allow-empty", "-m", "t"], check=True)
    m.open("osu! ", "osu source")
    assert re.search(r"osu source +github:\S+/osu/[0-9a-f]{7}$", m.line())
    m.press("enter")
    assert re.search(r"› ◉ bundled +github:\S+/osu/[0-9a-f]{7}$", m.line())
    assert re.search(r"○ newest +github:\S+/osu/\S+", m.text())
    for name, value in (("local files…", "local files · ~/osu ●"), ("local branch…", "branch my-branch · ~/osu ●")):
        m.go(name)
        os.write(m.fd, b"\r")
        m.wait(lambda: "Path to the osu clone" in m.text())
        os.write(m.fd, b"\x15" + clone.encode() + b"\r")
        if "branch" in name:
            m.wait(lambda: "Branch of" in m.text())
            m.press("enter")
        m.wait(lambda: value in m.text())
        m.press("enter")
        assert "◉ " + value.split(" ·")[0] in m.line()
    m.press("esc", "esc")
    assert "patched osu! · osu: branch my-branch" in m.line()


def local_clones_need_git():
    m = Launcher(env={"PATH": "/nonexistent"})
    m.open("osu! ", "osu source")
    m.press("enter")
    for name in ("local branch…", "local files…"):
        assert re.search(f"{name} +needs git on your system", m.text()), name
        m.go(name)
        m.press("enter")
        assert "osu source: needs git on your system" in m.text()


def compositor(home, interfaces):
    """A Wayland compositor which only tells its interfaces, to one client."""
    server = socket.socket(socket.AF_UNIX)
    server.bind(home + "/wayland-9")
    server.listen()

    def serve():
        client = server.accept()[0]
        client.recv(24, socket.MSG_WAITALL)
        data = b""
        for number, name in enumerate(interfaces):
            text = name.encode() + b"\0"
            text = struct.pack("=I", len(text)) + text.ljust((len(text) + 3) // 4 * 4, b"\0")
            data += struct.pack("=III", 2, (16 + len(text)) << 16, number) + text + struct.pack("=I", 1)
        data += struct.pack("=III", 3, 12 << 16, 0)
        # In pieces, as a socket can give them.
        for i in range(0, len(data), 7):
            client.sendall(data[i : i + 7])

    threading.Thread(target=serve, daemon=True).start()


def deadline_of_the_compositor():
    deadline = "xx_presentation_deadline_manager_v1"
    for interfaces, text in (
        (["wl_compositor", deadline, "wl_shm"], "✔ the compositor reports its deadline"),
        (["wl_compositor", "wl_shm"], "⚠ the compositor does not report its deadline"),
        (None, ""),
    ):
        with tempfile.TemporaryDirectory() as runtime:
            if interfaces:
                compositor(runtime, interfaces)
            m = Launcher(env={"XDG_RUNTIME_DIR": runtime, "WAYLAND_DISPLAY": "wayland-9"})
            m.open("Frames and input", "Compositor deadline")
            assert text in m.text(), text
            assert text or "report its deadline" not in m.text()


def key_delay_warns():
    m = Launcher()
    m.open("Frames and input", "Key delay")
    assert "⚠" not in m.line()
    m.press("enter")
    assert re.search("◉ off +lowest latency$", m.line())
    assert re.search("○ 0.25 ms +mimics stable at about 2000 fps$", m.text(), re.M)
    assert re.search("○ 0.5 ms +mimics stable at about 1000 fps$", m.text(), re.M)
    m.press("down", "down", "enter")
    assert re.search("0.5 ms ● +⚠ adds latency on purpose, to mimic stable$", m.line()), m.line()
    assert "some players may prefer it" in " ".join(m.text().split())
    m.press("esc")
    assert re.search("0.5 ms key delay +⚠$", m.line()) and "to mimic stable" in m.text(), m.line()


def late_cursor():
    m = Launcher()
    m.open("Frames and input", "Late cursor")
    assert " off" in m.line() and "newest mouse position" in " ".join(m.text().split())
    m.press("enter")
    assert "on ●" in m.line()
    m.press("esc")
    assert "late cursor" in m.line()
    m = Launcher(osu="path")
    m.open("Frames and input", "Late cursor")
    assert "Late cursor             —" in m.line() and "Only for the patched osu" in m.text()


def undo():
    m = Launcher(picks={"soundcard": "Fake 0", "period": "64"})
    m.open("Frames and input", "Fresh input")
    m.press("right")
    m.go("Key delay")
    m.press("right", "u")
    assert " off" in m.line() and "●" not in m.line(), "undoes the setting"
    assert re.search(r"Fresh input +off ●", m.text()), "and only this one"
    m.press("u")
    assert "nothing changed here" in m.screen.display[1]
    # In the list too.
    m.press("right", "enter", "u")
    assert re.search(r"Key delay +off$", m.line()) and "○" not in m.text()
    m.press("esc")
    m.open("Sound", "Sample rate")
    m.press("right", "right")
    assert re.search(r"Period size +1.33 ms \(128 frames\) ●", m.text())
    m.press("u")
    assert re.search(r"Period size +1.45 ms \(64 frames\)$", m.text(), re.M), "the period too"
    m.go("Volume", "up")
    m.press("right", "esc", "u")
    assert "Sound" in m.line() and "●" not in m.line(), "undoes the group"
    assert "Frames and input ●" in m.text()
    m.go("Profile", "up")
    assert "u undoes all changes" in " ".join(m.text().split())
    m.press("u")
    assert "●" not in m.text()


def left_and_right():
    m = Launcher()
    m.open("Frames and input", "Fresh input")
    m.press("enter")
    assert "off ●" in m.line(), "Enter switches what is on or off"
    m.go("Key delay")
    for _ in range(8):
        m.press("left")
    assert re.search(r"Key delay +off$", m.line()), "stops at the smallest"
    # Presses which arrive together all count, also another key after them.
    os.write(m.fd, (KEYS["right"] * 2 + KEYS["up"]).encode())
    m.wait(lambda: "Update rate" in m.line())
    assert re.search(r"Key delay +0.5 ms", m.text())


def sound_needs_a_device():
    m = Launcher(osu="path", picks={"rate": "96000", "period": "64"})
    m.go("Sound")
    m.press("enter")
    for name in ("Card profile", "Volume", "Sample rate", "Period size", "Buffer"):
        m.go(name)
        before = m.line()
        m.press("enter", "right")
        assert m.line() == before and "—" in before and "Only with an ALSA device" in m.text()
    m.launch()
    m.wait(lambda: "OSU RAN" in m.text())
    assert "ALSAFORCE_" not in m.text() and m.saved("period") == "64"
    # The variables work without one.
    m = Launcher(osu="path", env={"ALSAFORCE_PERIOD": "128"})
    m.launch()
    m.wait(lambda: "OSU RAN" in m.text())
    assert "ALSAFORCE_PERIOD=128" in m.text()


def sound_with_a_device():
    m = Launcher(picks={"soundcard": "Fake 0"})
    m.open("Sound", "ALSA device")
    assert "Fake,0 · Fake Audio: ALC257 Analog" in m.line()
    m.press("enter")
    assert "○ DX1,0" in m.text() and "○ as set in osu" in m.text()
    m.press("esc")
    m.go("Sample rate")
    m.press("enter")
    assert re.search(r"◉ 44100 Hz +osu default · ✔ supported", m.text())
    assert re.search(r"○ 192000 Hz +⚠ not supported", m.text())
    m.press("esc")
    m.go("Buffer")
    assert re.search(r"Buffer +5.80 ms \(2 periods\)$", m.line()), m.line()
    m.go("Period size", "up")
    assert re.search(r"Period size +2.90 ms \(128 frames\)$", m.line()), m.line()
    m.press("right", "right")
    assert "10 ms · osu default" in m.line(), m.line()
    m.go("Buffer")
    assert "20 ms · osu default" in m.line()
    m.go("Period size", "up")
    m.press("left")
    assert "5.80 ms (256 frames) ●" in m.line()
    m.press("enter")
    lengths = [float(x) for x in re.findall(r"[○◉] ([\d.]+) ms", m.text())]
    assert len(lengths) == 7 and lengths == sorted(lengths), lengths
    m.press("1", "2", "8")
    assert "2.90 ms (128 frames)" in m.text(), "tells the length of what is typed"
    m.press("enter")
    m.go("Buffer")
    assert "5.80 ms (2 periods)" in m.line()


def usb_1_speed_warns():
    for speed, warns in (("12", True), ("480", False), (None, False)):

        class Usb(Launcher):
            def start(self):
                os.makedirs(self.home + "/sound/card8/device")
                if speed:
                    with open(self.home + "/sound/card8/speed", "w") as f:
                        f.write(speed + "\n")
                super().start()

        m = Usb(picks={"soundcard": "DX1 0"})
        m.open("Sound", "ALSA device")
        assert "DX1,0" in m.line() and ("at USB 1 speed" in m.text()) == warns, (speed, m.text())
        assert "too short" not in m.text(), "the default period is long enough"
        m.go("Period size")
        m.press("left", "left")
        assert "(32 frames)" in m.line(), m.line()
        assert ("at least 45 frames" in m.text()) == warns, (speed, m.text())


def period_of_a_picked_card():
    for picks, env in (
        ({}, "ALSAFORCE_PERIOD=128 ALSAFORCE_BUFFER=256"),
        # About as long at a higher rate.
        ({"rate": "48000"}, "ALSAFORCE_PERIOD=128 ALSAFORCE_BUFFER=256"),
        ({"rate": "96000"}, "ALSAFORCE_PERIOD=256 ALSAFORCE_BUFFER=512"),
        ({"period": "64"}, "ALSAFORCE_PERIOD=64 ALSAFORCE_BUFFER=128"),
        # The osu default stays when somebody picked it.
        ({"period": "unset"}, ""),
        ({"soundcard": "skip"}, ""),
    ):
        m = Launcher(osu="path", picks={"soundcard": "Fake 0", **picks})
        m.launch()
        m.wait(lambda: "OSU RAN" in m.text())
        for x in env.split() or ():
            assert re.search(rf"{x}\b", m.text()), (picks, x, m.text())
        assert env or not re.search("ALSAFORCE_(PERIOD|BUFFER)", m.text()), (picks, m.text())


def sample_rate_of_the_card():
    picks = {"soundcard": "Fake 0", "rate": "48000"}
    # A busy card does not tell its rates.
    for card in (RATES, BUSY):
        m = Launcher(osu="path", picks=picks, card=card)
        m.launch()
        m.wait(lambda: "OSU RAN" in m.text())
        assert "ALSAFORCE_RATE=48000" in m.text()
    m = Launcher(osu="path", picks={**picks, "rate": "192000"})
    m.launch()
    assert "does not play 192000 Hz (it plays 44100-96000 Hz)" in m.text()


def profiles():
    m = Launcher(osu="path", picks={"display-protocol": "x11"})
    m.go("Profile")
    m.press("right")
    assert "only one profile" in m.screen.display[1]
    m.press("enter")
    assert "◉ default" in m.line() and "Launch" in m.text(), "the list opens in the menu"
    # Letters which are keys elsewhere are part of the name.
    m.go("copy…")
    m.press("enter", *"hjklu", "backspace", "2", "enter")
    assert re.search(r"Profile +hjkl2$", m.line()) and "○" not in m.text()
    copy = m.picks.replace("/default/", "/hjkl2/")
    with open(copy + "display-protocol") as f:
        assert f.read() == "x11\n"
    m.press("enter")
    m.go("new…")
    m.press("enter", *"default", "enter")
    assert 'there is a profile "default" already' in m.text() and "default▏" in m.line()
    m.press("esc")
    assert "new…" in m.line() and "◉ hjkl2" in m.text()
    # Typed fast, as with a paste.
    os.write(m.fd, b"\rzero")
    m.wait(lambda: "zero▏" in m.line())
    m.press("enter")
    assert re.search(r"Profile +zero$", m.line())
    assert re.search(r"Graphics +Wayland", m.text()), "a new one has the defaults"
    # Left and right switch in the order of the names, and each has its own settings.
    m.press("left")
    assert "hjkl2" in m.line() and re.search(r"Graphics +X11", m.text())
    m.press("right", "right")
    assert re.search(r"Profile +default$", m.line())
    # Changes are not dropped without a question.
    m.open("Graphics", "Display protocol")
    m.press("right", "esc")
    m.go("Profile", "up")
    assert "● changed since last launch" in m.line()
    m.press("right", "n")
    m.wait(lambda: "changed since last launch" in m.text())
    assert re.search(r"Profile +default ", m.line())
    m.press("u", "enter")
    m.go("zero")
    os.write(m.fd, b"\x1b[3~")
    m.wait(lambda: "Delete the profile" in m.text())
    m.press("y")
    m.wait(lambda: 'deleted the profile "zero"' in m.text())
    assert not os.path.exists(m.picks.replace("/default/", "/zero/"))
    m.press("esc")
    assert re.search(r"Profile +default$", m.line())


def notes_of_the_profiles():
    m = Launcher(picks={"mesa-fix": "on"})
    folder = os.path.dirname(os.path.dirname(m.picks))
    for name, picks in (
        ("empty", {}),
        ("giga", {"soundcard": "Fake 0", "period": "64", "click-delay": "2", "update-rate": "2000", "gamemode": "1"}),
        ("release", {"osu": "release", "click-delay": "5", "display-protocol": "x11", "volume": "loud"}),
    ):
        os.makedirs(f"{folder}/{name}")
        for file, value in picks.items():
            with open(f"{folder}/{name}/{file}", "w") as f:
                f.write(value + "\n")
    m.go("Profile")
    m.press("enter")
    column = m.line().index("patched Mesa")
    for name, note in (
        ("◉ default", "patched Mesa"), ("○ empty", ""), ("○ giga", "Fake,0 · 2.90 ms buffer · 2000 Hz updates · 2 ms key delay · gamemode"),
        ("○ release", "lazer-tracking · X11"),
    ):  # fmt: skip
        m.go(name, "up" if name == "◉ default" else "down")
        line = m.line().rstrip()
        assert re.search(rf"{name}( +{note})?$", line) and line[column:] == note, line
    assert re.search(r"Profile +default$", m.text(), re.M)
    # The settings in use did not change by reading the others.
    assert re.search(r"Graphics +Wayland · patched Mesa", m.text()) and "●" not in m.text()
    m.go("○ giga", "up")
    m.press("enter", "enter")
    assert re.search(r"○ default +patched Mesa$", m.text(), re.M) and re.search("◉ giga +Fake,0", m.line())


def notes_leave_out_what_all_profiles_have():
    m = Launcher(picks={"mesa-fix": "on", "gamemode": "1", "click-delay": "0.25"})
    m.go("Profile")
    m.press("enter")
    assert re.search("◉ default$", m.line()), "nothing to tell it apart from"
    m.go("copy…")
    m.press("enter", *"two", "enter")
    m.open("Frames and input", "Key delay")
    m.press("right", "esc")
    m.go("Profile", "up")
    m.press("enter")
    assert re.search("◉ two +0.5 ms key delay$", m.line()), m.line()
    assert re.search("○ default +0.25 ms key delay$", m.text(), re.M)
    m.press("r", "x", "enter")
    assert re.search("◉ twox +0.5 ms key delay$", m.line()), m.line()


def rename_a_profile():
    m = Launcher(picks={"display-protocol": "x11"})
    folder = os.path.dirname(os.path.dirname(m.picks))
    m.open("Graphics", "Display protocol")
    m.press("r")
    assert "▏" not in m.text(), "only for profiles"
    m.press("right", "esc")
    # The one in use, with a change which is not saved.
    m.go("Profile", "up")
    m.press("r")
    assert "◉ default▏" in m.line() and "enter rename" in m.text()
    m.press("esc")
    assert "◉ default" in m.line() and "▏" not in m.text()
    m.press("r", *["backspace"] * 7, *"hr", "enter")
    assert "◉ hr" in m.line() and 'renamed the profile "default" to "hr"' in m.screen.display[1]
    assert re.search(r"Profile +hr +● changed", m.text()) and re.search(r"Graphics ● +Wayland", m.text())
    assert os.listdir(folder) == ["hr"]
    with open(folder + "/hr/display-protocol") as f:
        assert f.read() == "x11\n"
    # Another one: the one in use stays.
    m.go("copy…")
    m.press("enter", *"two", "enter", "enter")
    m.go("○ hr", "up")
    m.press("r", "backspace", "backspace", *"two", "enter")
    assert 'there is a profile "two" already' in m.text() and "two▏" in m.line()
    m.press(*["backspace"] * 3, "enter")
    assert "a name starts with" in m.text()
    m.press(*"one", "enter")
    assert "○ one" in m.line() and re.search(r"Profile +two$", m.text(), re.M)
    assert sorted(os.listdir(folder)) == ["one", "two"]
    # The profile of the last launch, while another one is in use.
    last = os.path.dirname(folder) + "/last-profile"
    with open(last, "w") as f:
        f.write("one\n")
    m.press("r", "backspace", "backspace", "backspace", *"only", "enter")
    with open(last) as f:
        assert f.read() == "only\n"
    m.press("r", *["backspace"] * 4, *"one", "enter")
    # The same name changes nothing, and new… has no name yet.
    m.press("r", "enter")
    assert "○ one" in m.line() and "renamed" not in m.text()
    m.go("new…")
    m.press("r")
    assert "▏" not in m.text()


def what_is_left_to_build():
    for nix, text in (
        ("", "✔ ready"),
        (ONE_DOWNLOAD, "↓ download 271.7 MiB"),
        (TWO_DOWNLOADS, "↓ download 1.4 GiB"),
        (BUILDS % 2 + OSU_BUILD + SMALL_BUILD, r"build osu \(1-2 min\)"),
        (BUILDS % 2 + SMALL_BUILD * 2, "a short build"),
    ):
        m = Launcher(nix=nix)
        assert re.search(f"Launch +{text}$", m.text(), re.M), text
        # Also after the help was drawn.
        m.go("Sound")
        m.press("enter", "esc")
        assert re.search(f"Launch +{text}$", m.text(), re.M), text


def each_osu_tells_what_is_left_to_build():
    # Also the ones which are not picked.
    for osu in ("path", "release", "source"):
        m = Launcher(osu=osu, nix=ONE_DOWNLOAD)
        m.open("osu! ", "│ osu ")
        m.press("enter")
        m.wait(lambda m=m: "checking" not in m.text())
        for name in ("lazer-tracking", "patched osu!"):
            assert re.search(f"[○◉] {name} .*↓ download 271.7 MiB", m.text()), (osu, name)


def esc_goes_back_to_launch():
    m = Launcher()
    m.open("Sound", "ALSA device")
    m.press("enter", "esc")
    assert "ALSA device" in m.line()
    m.press("esc")
    assert "› Sound" in m.line()
    m.press("esc")
    assert "› Launch  " in m.line() and "Ctrl+Q quits" not in m.text()
    m.press("esc")
    assert "› Launch  " in m.line() and "Ctrl+Q quits" in m.text()
    m.go("Launch with live view")
    m.press("esc")
    assert "› Launch  " in m.line()


TESTS = [
    launch_saves_and_quit_does_not, ctrl_s_saves, layout, only_the_name_is_highlighted,
    no_gray_values_osu, no_gray_values_graphics, no_gray_values_sound, no_gray_values_input,
    no_gray_values_extras, no_gray_summaries,
    blue_differs_from_a_new_profile, choices_which_ask_have_a_dot, list_of_choices,
    summary_names_the_mesa_fixes_which_are_off, summary_has_the_buffer_of_the_card, card_profiles_are_named_by_their_outputs,
    settings_of_osu_which_turn_off_the_pacing,
    sources, local_clones_need_git, deadline_of_the_compositor, each_osu_tells_what_is_left_to_build, undo, key_delay_warns, late_cursor,
    list_of_an_unused_setting_closes,
    only_the_picked_osu_is_explained, system_osu_is_missing,
    left_and_right, esc_goes_back_to_launch, sound_needs_a_device, sound_with_a_device, usb_1_speed_warns, period_of_a_picked_card, sample_rate_of_the_card,
    profiles, notes_of_the_profiles, notes_leave_out_what_all_profiles_have,
    rename_a_profile, what_is_left_to_build, the_card_is_held_while_osu_runs, the_card_profile_needs_the_tools_of_pipewire,
]  # fmt: skip


def run(name):
    """Runs a test -> its error, or nothing."""
    started = []
    start = Launcher.start

    def keep(self):
        started.append(self)
        start(self)

    Launcher.start = keep
    try:
        globals()[name]()
    except Exception:
        screen = started[-1].text().rstrip() if started else ""
        return f"{traceback.format_exc()}\nThe screen:\n{screen}\n"
    finally:
        for m in started:
            try:
                os.kill(m.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            shutil.rmtree(m.home, ignore_errors=True)
    return ""


if __name__ == "__main__":
    LAUNCHER = sys.argv[1]
    names = [name for name in sys.argv[2:] if name != "-v"] or [test.__name__ for test in TESTS]
    with multiprocessing.get_context("fork").Pool(min(len(names), os.cpu_count() or 1)) as pool:
        errors = pool.map(run, names, chunksize=1)
    for name, error in zip(names, errors):
        print(f"{'FAIL' if error else 'ok  '} {name}\n{error}", end="" if error else "")
    sys.exit(any(errors))
