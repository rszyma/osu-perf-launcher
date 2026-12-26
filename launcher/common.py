"""What all parts of the launcher use: paths, messages, and colors."""

import os
import shutil
import subprocess
import sys

# The package sets these. They are not for osu, so they leave the environment.
ALSAFORCE = os.environ.pop("ALSAFORCE", "")
BASH_PROGRAM = os.environ.pop("BASH_PROGRAM", "bash")
CARD_TOOL = os.environ.pop("CARD_TOOL", "")
DOCTOR = os.environ.pop("DOCTOR", "")
SELF_FLAKE = os.environ.pop("SELF_FLAKE", "")
LOCKED_VERSIONS = {"glibc": os.environ.pop("LOCKED_GLIBC", ""), "gcc": os.environ.pop("LOCKED_GCC", "")}

HOME = os.path.expanduser("~")


def xdg(variable, default):
    return os.environ.get(variable) or f"{HOME}/{default}"


# The directory keeps the launcher's old name, so earlier picks stay.
STATE = xdg("XDG_STATE_HOME", ".local/state") + "/osu-perf-launcher"
# osu-framework keeps its settings, the audio device among them, here.
FRAMEWORK_INI = xdg("XDG_DATA_HOME", ".local/share") + "/osu/framework.ini"
# The frame log of the Frame log row. osu empties it at each start.
CACHE = xdg("XDG_CACHE_HOME", ".cache") + "/osu-perf"
FRAME_LOG = f"{CACHE}/frames.jsonl"
LAST_SESSION = f"{CACHE}/last-session.jsonl"

RESET = "\x1b[0m"
DIM = "\x1b[2m"
GRAY = "\x1b[38;5;247m"  # for explanations in the rows of a menu
BLUE = "\x1b[38;5;117m"
YELLOW = "\x1b[33m"
GREEN = "\x1b[32m"
DOT = f" {GRAY}· "


def warn(text):
    return f"{YELLOW}⚠ {text}{RESET}"


def good(text):
    return f"{GREEN}✔{RESET} {text}"


def info(text):
    print(f"osu-perf: {text}", file=sys.stderr, flush=True)


def die(text):
    info(text)
    sys.exit(1)


def tilde(path):
    """A path with ~ for the home directory."""
    return "~" + path[len(HOME) :] if path.startswith(HOME + "/") else path


def have_terminal():
    return os.isatty(0) and os.isatty(2)


def notify(*args):
    """A desktop notification, for starts without a terminal."""
    if shutil.which("notify-send"):
        subprocess.run(["notify-send", "-a", "osu-perf", *args], check=False)


def read_file(path):
    try:
        with open(path, encoding="utf-8", errors="surrogateescape", newline="") as file:
            return file.read()
    except OSError:
        return ""


def read_line(path):
    """The first line, without spaces around it. Empty if there is none."""
    return read_file(path).partition("\n")[0].strip()


def write_line(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", errors="surrogateescape") as file:
        file.write(text + "\n")


def output_of(*command, timeout=None):
    """What the command prints, or "" if it fails."""
    try:
        done = subprocess.run(
            command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=timeout
        )
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return done.stdout.decode(errors="replace") if done.returncode == 0 else ""


def capitalized(text):
    return text[:1].upper() + text[1:]


def milliseconds(frames, rate):
    """The length in ms, e.g. "1.33 ms"."""
    hundredths = (frames * 100000 + rate // 2) // rate
    return f"{hundredths // 100}.{hundredths % 100:02d} ms"
