"""The settings of the launcher, each with its texts, its values, and when it applies.

Values are text, as in the remembered files: "unset" leaves osu's own value. To add a setting, write a
class: it shows on its page in the order of this file."""

import inspect
import os
import re

import sound
import system
from common import DOT, FRAME_LOG, GRAY, RESET, capitalized, die, good, have_terminal, milliseconds, tilde, warn

# osu's own sample rate and period (in ms), and osu-framework's update rate. They stay when the variables
# are not set.
DEFAULT_RATE = 44100
DEFAULT_PERIOD_MS = 10
DEFAULT_UPDATE_RATE = 1000

PAGES = {"game": "osu!", "graphics": "Graphics", "sound": "Sound", "input": "Frames and input", "extras": "Extras"}
SETTINGS = {}  # by id
NOT_SUBMITTED = "unofficial: scores are not submitted, no pp"


# --- when a setting applies ---------------------------------------------------


class Need:
    """A condition on the other picks, and the text of the greyed-out row while it is not met."""

    def __init__(self, text, met):
        self.text, self.met = text, met


def reads_framework_settings(picks):
    """Whether the picked osu reads the settings of the patched osu-framework."""
    return picks["osu"] == "source" or (picks["osu"] == "path" and system.path_kind() == "patched")


SOURCE_BUILD = Need("only for the patched osu", lambda picks: picks["osu"] == "source")
PATCHED_OSU = Need("only for the patched osu", reads_framework_settings)
WAYLAND = Need("only on Wayland", lambda picks: picks["video"] != "x11")
PATCHED_MESA = Need("only with a patched Mesa", lambda picks: picks["mesa"] != "off")
PACING = Need("only with frame pacing on", lambda picks: picks["pacing"] != "0")
DEVICE = Need("only with an ALSA device picked", lambda picks: picks["device"] != "skip")
PROFILE_TOOLS = Need("needs pw-dump and wpctl on your system", lambda picks: system.has_profile_tools())
# The variables also work without a device: alsaforce uses them for the one which osu opens.
RATE_USED = Need(DEVICE.text, lambda picks: DEVICE.met(picks) or picks.lock("rate"))
PERIOD_USED = Need(DEVICE.text, lambda picks: DEVICE.met(picks) or picks.lock("period"))
PERIOD_SET = Need("only with a period size set", lambda picks: picks["period"] != "unset")


# --- kinds of settings --------------------------------------------------------


class Setting:
    id = ""
    page = ""
    title = ""
    row = ""  # the title in the row, where a setting which only applies with the row above shows as part of it
    what = ""  # in messages
    file = ""  # of the remembered pick
    env = ""  # the variable which fixes the setting
    about = ""  # what it is for. Stays the same whatever the value: the list describes each choice.
    help = ""  # the long explanation
    default = "unset"
    needs = ()
    values = ()
    range = ""  # of the numbers which can be typed in. Others fail in the driver or crackle loudly.
    switches = False  # Enter picks the other value, instead of opening the list
    estimated = False  # the list shows what each choice has to build
    warns_in_row = False  # the warning is short enough for the row
    old_values = {"default": "unset"}  # their names in earlier versions

    def __init_subclass__(cls):
        cls.help = inspect.cleandoc(cls.help)
        if cls.id:
            cls.row = cls.row or cls.title
            SETTINGS[cls.id] = cls()

    def unused_because(self, picks):
        """Why it does not apply with the other picks, or ""."""
        return next((need.text for need in self.needs if not need.met(picks)), "")

    def valid(self, value):
        return value in self.values

    def first_value(self):
        """The value in a new profile."""
        return self.default

    def from_env(self, value):
        if not self.valid(value):
            die(f"{self.env}={value} is not a {self.what} in {self.range or '1|0'}")
        return value

    def from_file(self, value):
        return self.old_values.get(value, value)

    def to_file(self, value):
        return value

    def choices(self, picks):
        """What the list shows, best first. Values in <> ask for more."""
        return list(self.values)

    def label(self, value, picks):
        """How the screen shows the value."""
        return value or "-"

    def name(self, value, picks):
        """The value in the list."""
        return self.label(value, picks)

    def fact(self, value, picks):
        """A few words about the value, next to it in the list. Empty if its name says it all."""
        return ""

    def describe(self, value, picks):
        """What else to know about the value, below the list."""
        return ""

    def explain(self, picks):
        """The long explanation."""
        return self.help

    def warning(self, picks):
        """A problem with the picked value, or a good sign."""
        return ""


class Switch(Setting):
    values = ("1", "0")
    switches = True

    def label(self, value, picks):
        return {"1": "on", "0": "off"}.get(value, "-")


class Number(Setting):
    pattern = r"[1-9][0-9]*"
    unit = ""
    usual = ()
    own = None  # osu's own value, which "unset" means. Only usual values which are better show.

    @property
    def range(self):
        low, high = self.limits
        return f"{low}..{high} {self.unit}".rstrip()

    def valid(self, value):
        if self.own and value == "unset":
            return True
        low, high = self.limits
        return bool(re.fullmatch(self.pattern, value)) and low <= float(value) <= high

    def own_value(self, picks):
        return self.own

    def choices(self, picks):
        own = self.own_value(picks)
        values = {float(value): value for value in self.usual if not own or self.better(int(value), own)}
        if self.valid(picks[self.id]) and picks[self.id] != "unset":
            values[float(picks[self.id])] = picks[self.id]
        if own:
            values[float(own)] = "unset"
        return [values[number] for number in sorted(values)]

    def better(self, value, own):
        return value > own


# --- osu! -----------------------------------------------------------------------


class Osu(Setting):
    id, page, title, what, file = "osu", "game", "osu", "osu build", "osu"
    about = "which osu! to run"
    values = ("path", "release", "source")
    estimated = True
    warns_in_row = True
    old_values = {}

    def first_value(self):
        value = os.environ.get("OSU_PERF_LAUNCHER_DEFAULT_OSU") or "path"
        if not self.valid(value):
            die(f"OSU_PERF_LAUNCHER_DEFAULT_OSU={value} is not path, release or source")
        return value

    def label(self, value, picks):
        return {"source": "patched osu!", "release": "lazer-tracking", "path": "system osu!"}[value]

    def fact(self, value, picks):
        if value == "release":
            return "official, newest release"
        if value == "path":
            known = {
                "missing": warn("not found in $PATH"),
                "official": "official",
                "unknown": "a build of unknown origin",
            }
            if system.path_kind() in known:
                return known[system.path_kind()]
        return warn("scores are not submitted")

    def describe(self, value, picks):
        if value == "source":
            return (
                "osu! and osu-framework with the latency patches, built on this computer from the two sources below. "
                "That takes 1-2 minutes after a change."
            )
        if value == "release":
            source = system.original_ref("lazer-tracking") or "the lazer-tracking flake on GitHub"
            source = re.sub(r"^github:([^/]+/[^/?]+).*", r"https://github.com/\1", source)
            return (
                f"ppy's official build, packaged in {source}. It is the newest release, and scores are submitted.\n\n"
                "It does not have the latency patches, so frame pacing, the update rate and the key delay do not apply."
            )
        if system.path_kind() == "missing":
            return "The osu! which is installed on this computer. None was found in $PATH."
        return f"The osu! which is installed on this computer, without a build: {system.path_osu()}"

    def explain(self, picks):
        return self.describe(picks["osu"], picks)

    def warning(self, picks):
        kind = system.path_kind() if picks["osu"] == "path" else picks["osu"]
        if kind == "missing":
            return warn("not found in $PATH")
        return warn(NOT_SUBMITTED) if kind in ("source", "patched", "unofficial") else ""


class Source(Setting):
    page = "game"
    default = "locked"
    needs = (SOURCE_BUILD,)
    input = ""  # of the flake
    repository = ""

    def valid(self, value):
        ref = r"ref:[a-z][a-z0-9+]*:[^\s]*[^\s.,]"
        return value in ("locked", "github") or bool(re.fullmatch(rf"branch:/.+@[^@]+|tree:/.*|{ref}", value))

    def clone(self, value):
        """The path of the local clone in the value, or ""."""
        kind, _, rest = value.partition(":")
        return {"tree": rest, "branch": rest.rpartition("@")[0]}.get(kind, "")

    def place(self, value):
        """Where the source is, as a flake ref or the path of a clone."""
        if value == "locked":
            return system.locked_ref(self.input)
        if value == "github":
            return system.original_ref(self.input) or self.input
        return tilde(self.clone(value)) or value.partition(":")[2]

    def choices(self, picks):
        own = [picks[self.id]] if ":" in picks[self.id] else []
        return ["locked", "github", *own, "<branch>", "<tree>", "<ref>"]

    def label(self, value, picks):
        kind, _, rest = value.partition(":")
        names = {"locked": "bundled", "github": "newest", "tree": "local files", "ref": rest}
        return names.get(kind) or f"branch {rest.rpartition('@')[2]}"

    def name(self, value, picks):
        names = {"<branch>": "local branch…", "<tree>": "local files…", "<ref>": "flake ref…"}
        return names.get(value) or self.label(value, picks)

    def fact(self, value, picks):
        if value in ("<branch>", "<tree>") and not system.has_git():
            return "needs git on your system"
        facts = {
            "<branch>": "of a git clone on this computer",
            "<tree>": "of a git clone on this computer, with uncommitted changes",
            "<ref>": "for example github:owner/repo/branch",
        }
        if value.startswith("ref:"):
            return ""
        return facts.get(value) or self.place(value)

    def describe(self, value, picks):
        return {
            "locked": "The version which comes with this launcher. It changes when the launcher is updated.",
            "github": "The newest commit of the branch on GitHub. It may be untested, and can need a build at each start.",
            "branch": "A branch of a git clone on this computer. Only what is committed gets built.",
            "tree": (
                "The files of a git clone on this computer, with uncommitted changes. "
                "Files which git does not track are left out."
            ),
            "ref": "Any other place which nix can fetch from.",
        }[value.strip("<>").partition(":")[0]]

    def explain(self, picks):
        return self.describe(picks[self.id], picks)

    def overrides(self, value):
        """The options of nix which build this source."""
        kind, _, rest = value.partition(":")
        if kind == "locked":
            return []
        if kind == "github":
            return newest(self.input)
        clone = self.clone(value)
        refs = {
            "branch": f"git+file://{clone}?ref={rest.rpartition('@')[2]}",
            "tree": f"git+file://{clone}",
            "ref": rest,
        }
        return ["--override-input", self.input, refs[kind]]


def newest(name):
    """The options of nix which take the newest version of a flake input, not the one in flake.lock."""
    ref = system.original_ref(name)
    if not ref:
        die(f"cannot find where {name} comes from in the launcher's flake.lock")
    # Fetch the branch's newest commit, not one cached in the last hour.
    return ["--override-input", name, ref, "--option", "tarball-ttl", "0"]


class OsuSource(Source):
    id, title, what, file = "osu_src", "osu source", "osu source", "osu-source"
    about = "where the code of the patched osu comes from"
    input, repository = "osu-with-patches", "osu"


class FrameworkSource(Source):
    id, title, what, file = "fw_src", "Framework source", "framework source", "framework-source"
    about = "where the code of the patched osu-framework comes from"
    input, repository = "osu-framework-with-patches", "osu-framework"


# --- graphics -------------------------------------------------------------------


class Video(Setting):
    id, page, title, what = "video", "graphics", "Display protocol", "display protocol"
    file, env = "display-protocol", "SDL_VIDEO_DRIVER"
    about = "whether osu runs natively on Wayland, or on X11 through Xwayland"
    help = """
        Without this setting the release lets its SDL pick, which can be X11 even on Wayland. X11 is mainly to compare, and a fallback when Wayland breaks.
        The patched Mesa and the frame pacing apply only on Wayland: on X11, osu uses GLX with the system's Mesa.
    """
    values = ("wayland", "x11")
    switches = True
    old_values = {"unset": "wayland"}

    def first_value(self):
        # Wayland in a Wayland session, also for the release, whose SDL would pick X11 on some Wayland
        # desktops.
        return "wayland" if os.environ.get("WAYLAND_DISPLAY") else "x11"

    def from_env(self, value):
        if not self.valid(value):
            die(f"{self.env}={value} is not wayland or x11")
        return value

    def label(self, value, picks):
        return {"wayland": "Wayland", "x11": "X11"}[value]


class Mesa(Setting):
    id, page, title, what, file = "mesa", "graphics", "Patched Mesa", "patched Mesa", "mesa-fix"
    about = "osu's own Mesa with the fixes below; the rest of the desktop keeps the system's Mesa"
    help = """
        Building it takes 5-20 minutes.
        It comes from a pinned nixpkgs, so it rebuilds rarely, and its version can be older than the system's Mesa. That does no harm:
        it brings its own libraries, and the kernel and the compositor interfaces are stable. To measure a fix, compare it with both fixes off
        (stock Mesa of the same version), not with this row off (the system's Mesa).
    """
    default = "off"
    values = ("off", "on")
    needs = (WAYLAND,)
    switches = True
    old_values = {"pinned": "on", "system": "on"}


class MesaTrim(Switch):
    id, page, title, row = "mesa_trim", "graphics", "Mesa stutter fix", "  Stutter fix"
    what, file = "Mesa stutter fix", "mesa-stutter-fix"
    about = "apply patch to fix microstutters on AMD GPUs with direct scanout"
    help = """
        Mesa frees spare buffers after 20 frames, and each new buffer costs a copy
        on its first direct scanout, which can make the compositor miss a vblank. With the fix, spare buffers stay until unused for 60 s.
    """
    default = "1"
    needs = (WAYLAND, PATCHED_MESA)


class MesaScanout(Switch):
    id, page, title, row = "mesa_scanout", "graphics", "Mesa direct scanout fix", "  Direct scanout fix"
    what, file = "Mesa direct scanout fix", "mesa-scanout-fix"
    about = "apply patch to fix broken direct scanout on Wayland (specific to some Ryzen 7000/9000 iGPUs)"
    help = """
        It helps with compositors with linux-dmabuf v6 (e.g. niri), whose hints Mesa ignores, and with AMD iGPUs without
        displayable DCC.
        Without it, the compositor can composite each frame of fullscreen osu on Wayland.
    """
    default = "1"
    needs = (WAYLAND, PATCHED_MESA)


# --- sound ----------------------------------------------------------------------


class AlsaDevice(Setting):
    id, page, title, what = "device", "sound", "ALSA device", "audio device"
    file, env = "soundcard", "OSU_PERF_LAUNCHER_CARD"
    about = "the sound card osu plays on directly, without PipeWire in between, for lower audio latency"
    help = """
        A picked card is set as osu's output device before it starts, and PipeWire lets go of the card while osu runs.
        Nothing else can play on it until the game closes.
        The rows below need a picked card.
    """
    default = "skip"

    def valid(self, value):
        # A remembered card which is not plugged in stays: the menu shows it.
        return bool(value)

    def from_env(self, value):
        return value if value == "skip" or "," in value else f"{value},0"

    def from_file(self, value):
        return value.replace(" ", ",", 1)

    def to_file(self, value):
        return value.replace(",", " ", 1)

    def choices(self, picks):
        return list(dict.fromkeys(["skip", *sound.DEVICE_NAMES, picks["device"]]))

    def label(self, value, picks):
        return "as set in osu" if value == "skip" else value

    def fact(self, value, picks):
        return "" if value == "skip" else sound.DEVICE_NAMES.get(value) or warn("not plugged in")

    def describe(self, value, picks):
        return "osu's output device setting stays as it is." if value == "skip" else ""

    def warning(self, picks):
        if picks["device"] == "skip":
            return ""
        if picks["device"] not in sound.DEVICE_NAMES:
            return warn("not plugged in")
        if picks.card.usb_1:
            return warn("at USB 1 speed, sound comes about 1 ms later: try another USB port, without a hub")
        return ""


class CardProfile(Setting):
    id, page, title, row = "cardprofile", "sound", "Card profile", "  Card profile"
    what, file, env = "card profile", "card-profile", "OSU_PERF_LAUNCHER_CARD_PROFILE"
    about = "which outputs of the card are on; the wrong one can mute osu"
    help = """
        The same profiles as in pwvucontrol or pavucontrol. A profile picks the outputs of the card, such as its headphone jack, and sets
        its switches and volumes. osu plays on the card directly, but these stay as the profile left them, so a wrong one can also mute osu.
        A profile picked here is turned on before osu takes the card, and comes back when the game closes, also if another one was on before.
        At current, the card keeps the profile which it has when osu starts.
    """
    default = "current"
    needs = (DEVICE, PROFILE_TOOLS)

    def valid(self, value):
        return value == "current" or bool(re.fullmatch("name:.+", value))

    def choices(self, picks):
        names = [f"name:{name}" for name in picks.card.profiles[0]]
        return list(dict.fromkeys(["current", *names, picks[self.id]]))

    def label(self, value, picks):
        return value if value == "current" else picks.card.profile_name(value.removeprefix("name:"))

    def problem(self, value, picks):
        profiles = picks.card.profiles[0]
        # Without PipeWire, no profiles are known.
        if value == "current" or not profiles:
            return ""
        profile = profiles.get(value.removeprefix("name:"))
        if not profile:
            return warn("this card has no such profile")
        return warn("nothing is plugged in for this profile") if profile.available == "no" else ""

    def fact(self, value, picks):
        now = picks.card.profiles[1]
        if value == "current":
            return f"now: {picks.card.profile_name(now)}" if now else ""
        return self.problem(value, picks) or ("on now" if value == f"name:{now}" else "")

    def describe(self, value, picks):
        # pavucontrol and pwvucontrol show the whole name.
        profile = picks.card.profiles[0].get(value.removeprefix("name:"))
        shown = not profile or self.label(value, picks) == profile.description
        return "" if shown else f"Its whole name: {profile.description}"

    def warning(self, picks):
        return self.problem(picks[self.id], picks)


class Volume(Number):
    id, page, title, row, what = "volume", "sound", "Volume", "  Volume", "volume"
    file, env = "volume", "OSU_PERF_LAUNCHER_VOLUME"
    about = "how loud the card plays while osu runs"
    help = """
        The volume keys of the desktop do not reach osu: they work through PipeWire, which lets go of the card while osu runs.
        At the desktop volume, the card stays at the volume it had before osu started. A percentage sets the card's own volume
        controls to the same loudness as that percentage on the desktop (PipeWire's scale: 50% is -18 dB). Outputs which are muted,
        such as the speakers while headphones are plugged in, stay muted. PipeWire sets the desktop volume again when the game closes.
        Cards with a volume knob of their own, such as many USB DACs, often have no volume control for the system: there it does nothing.
    """
    default = "desktop"
    limits, unit = (1, 100), "%"
    usual = ("10", "20", "30", "40", "50", "60", "70", "80", "90", "100")
    needs = (DEVICE,)

    def valid(self, value):
        return value == "desktop" or super().valid(value)

    def choices(self, picks):
        numbers = {*self.usual, picks[self.id]} - {"desktop"}
        return ["desktop", *sorted(numbers, key=int)]

    def label(self, value, picks):
        return "desktop volume" if value == "desktop" else f"{value}%"

    def fact(self, value, picks):
        return "as before osu starts" if value == "desktop" else f"{sound.volume_db(value)} dB"

    def describe(self, value, picks):
        if value == "desktop":
            return "The card keeps the volume which the desktop had before osu starts."
        return f"As loud as {value}% on the desktop."


class CardSize(Number):
    """The sizes which alsaforce forces. Only their variables get here without a device."""

    def warning(self, picks):
        if picks[self.id] == "unset":
            return ""
        if picks["device"] == "skip":
            # Through PipeWire they only size osu's connection to it, and PipeWire's quantum and buffer add
            # their latency on top.
            return warn("pick a card as the ALSA device: with osu's Default output, PipeWire adds its own latency")
        return self.card_warning(picks)

    def card_warning(self, picks):
        return ""


class Rate(CardSize):
    id, page, title, row = "rate", "sound", "ALSA sample rate", "  Sample rate"
    what, file, env = "sample rate", "rate", "ALSAFORCE_RATE"
    about = "higher rarely lowers audio latency, and on many cards only adds CPU load and crackles"
    help = """
        Most audio latency comes from the period and buffer rows. The rate changes latency only inside the card: its converters
        delay sound by a fixed number of samples, which a higher rate makes shorter, by half a millisecond at most. Many cards run at one
        rate inside and convert the others, so there a higher rate gains nothing.
        A higher rate costs more: osu mixes more samples and a USB card moves more data, so a short period starts to crackle sooner, and
        a longer period to stop it adds more latency than the rate can save.
        A period of the same number of frames is shorter at a higher rate. That is only a shorter period, which the period row gives at any rate.
        A rate the card does not support falls back to another one, which can be worse
        (`osu-perf doctor` shows the rate the card got while osu runs). If unsure, keep 44100 Hz.
    """
    limits, unit = (8000, 384000), "Hz"
    usual = ("192000", "96000", "48000")
    own = DEFAULT_RATE
    needs = (RATE_USED,)

    def label(self, value, picks):
        return f"{DEFAULT_RATE if value == 'unset' else value} Hz"

    def fact(self, value, picks):
        rate = DEFAULT_RATE if value == "unset" else value
        supported = {True: good("supported"), False: warn("not supported by the card"), None: ""}[
            picks.card.plays(rate)
        ]
        return " · ".join(filter(None, ["osu default" if value == "unset" else "", supported]))

    def describe(self, value, picks):
        rate = DEFAULT_RATE if value == "unset" else value
        return f"The card supports {picks.card.rates_text}." if picks.card.plays(rate) is False else ""

    def card_warning(self, picks):
        if picks.card.plays(picks["rate"]) is not False:
            return ""
        return warn(f"the card does not support this sample rate (it supports {picks.card.rates_text})")


class Period(CardSize):
    id, page, title, row = "period", "sound", "ALSA period size", "  Period size"
    what, file, env = "period size", "period", "ALSAFORCE_PERIOD"
    about = "smaller plays hit sounds sooner; too small can crackle"
    help = """
        The game writes audio once per period. Shorter periods give it less time to write the next one.
        The latency comes from the buffer (the row below), a whole number of periods.
        At the osu default, osu keeps its own period and a buffer of 20 ms, and the buffer row does not apply.
    """
    # For a picked card, in frames at osu's sample rate. With osu's own, the buffer stays at 20 ms, and
    # exclusive ALSA gains little.
    default = "128"
    limits, unit = (8, 8192), "frames"
    usual = ("8", "16", "32", "64", "128", "256", "512", "1024")
    own = True  # depends on the sample rate
    needs = (PERIOD_USED,)

    def own_value(self, picks):
        return picks.rate * DEFAULT_PERIOD_MS // 1000

    def better(self, value, own):
        return value < own

    def label(self, value, picks):
        if value == "unset":
            return f"{DEFAULT_PERIOD_MS} ms"
        return f"{milliseconds(int(value), picks.rate)} ({value} frames)"

    def name(self, value, picks):
        # The number of frames is in the next column.
        return self.label(value, picks).partition(" (")[0]

    def fact(self, value, picks):
        return "osu default" if value == "unset" else f"{value} frames"

    def card_warning(self, picks):
        # snd-usb-audio rounds shorter ones up, as the card gets one packet per ms.
        if picks.card.usb_1 and int(picks["period"]) * 1000 < picks.rate:
            least = (picks.rate + 999) // 1000
            return warn(f"too short for USB 1 speed: the card uses 1 ms or more, at least {least} frames")
        return ""


class Periods(CardSize):
    id, page, title, row = "periods", "sound", "ALSA buffer", "  Buffer"
    what, file = "buffer size in periods", "periods"
    about = "fewer plays hit sounds sooner; too few can crackle"
    help = """
        The buffer, in periods of the period size above. osu keeps it nearly full, so hit sounds wait about its length.
        Crackles can come only under CPU load, and as rarely as once a minute or two: play a few full maps before you keep a setting. Almost all cards need at least 2: with 1 there is nothing to play while
        the game writes.
    """
    default = "2"  # most cards need at least 2
    limits, unit = (2, 16), "periods"
    usual = ("2", "3", "4")
    needs = (PERIOD_USED, PERIOD_SET)

    def label(self, value, picks):
        frames = int(value) * Period.own_value(SETTINGS["period"], picks)
        if picks["period"] != "unset":
            frames = int(value) * int(picks["period"])
        return f"{milliseconds(frames, picks.rate)} ({value} periods)"

    def name(self, value, picks):
        return self.label(value, picks).partition(" (")[0]

    def fact(self, value, picks):
        return f"{value} periods"


# --- frames and input -------------------------------------------------------------


class Pacing(Switch):
    id, page, title, what = "pacing", "input", "Frame pacing", "frame pacing"
    file, env = "frame-pacing", "OSU_FRAMEWORK_FRAME_PACING"
    about = "a better VSync: input latency comparable to 1000+ FPS, and even frames"
    help = """
        With it enabled, osu measures how long frames take to render,
        and based on this, times each next frame to finish just before the compositor needs it.

        Advantages:
        - Virtually same or better latency as uncapped FPS: Shown frames are about as new as at a very high frame rate, while saving CPU and GPU.
        - More even frames (on average); a simple test to tell the difference, is to circle the cursor very fast and check for any uneven spaces between cursor appearances.

        Caveats:
        - Works only on Wayland with OpenGL and without in-game VSync; other setups (e.g. X11 or Vulkan) draw as if it were off.
        - Requires patched osu, so no pp or multiplayer.
        - A frame can be late when the system wakes osu late for it: mostly when the CPU is busy, or with kernel preemption other than full.
          Then a slightly older frame shows instead (a whole refresh older with 1 frame per refresh). `osu-perf doctor` checks the settings for this.
          The patched osu asks for a short scheduler slice, which makes this rarer on Linux 6.12 or later; older kernels ignore it.
          Real-time priority would make it rarer too, but osu does not ask for it, so a realtime group or rtkit alone changes nothing.
    """
    needs = (PATCHED_OSU, WAYLAND)
    warns_in_row = True

    def first_value(self):
        # Unset, the patched osu-framework turns it on.
        return "1" if have_terminal() else ""

    def warning(self, picks):
        # osu-framework paces only with OpenGL and without vertical sync.
        blocker = system.pacing_blocker() if picks["pacing"] == "1" else ""
        return {"Vulkan": warn("doesn't work with Vulkan"), "VSync": warn("doesn't work with in-game VSync")}.get(
            blocker, ""
        )

    def solution(self):
        """What to do about the warning, for below the list."""
        return {
            "Vulkan": "osu! is set to Vulkan. Pick Automatic or OpenGL in osu!: Settings > Graphics > Renderer.",
            "VSync": "osu! is set to VSync. Pick another frame limiter in osu!: Settings > Graphics > Frame limiter.",
        }.get(system.pacing_blocker(), "")


class Slots(Number):
    id, page, title, row = "slots", "input", "Frames per refresh", "  Frames per refresh"
    what, file, env = "frames per refresh", "pacing-slots", "OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS"
    about = "more give fewer frame drops, for more CPU and GPU time"
    help = """
        Frame limiter for the frame pacer.

        This sets a limit of FPS as a multiple of monitor Hz.
        Increasing this number will increase maximum FPS limit the game will generate.
        However, very important thing to understand, that you have to unlearn from both stable and lazer,
        is that, with Frame Pacer enabled, generating FPS above monitor Hz does NOT impact your latency AT ALL.

        The only thing more FPS will do is:
        - Generate more CPU/GPU load and waste electricity;
        - Reduce frame drops (if there are any at all).

        So it's recommended to start with 1, and only increase if you're experiencing any frame drops or unevenness.
        Raise it until they disappear.

        Note on VRR:
        If both your monitor and compositor support VRR, you should enable it, and then set this option to 1 and forget about it.
        That's because the types of frame delays/drops that the values >1 intend to fix just don't happen with VRR on.
    """
    default = "1"  # not unset: osu-framework's own default draws as many as the frame limiter allows
    limits = (1, 8)
    usual = ("1", "2", "3", "4", "5", "6", "7", "8")
    needs = (PATCHED_OSU, WAYLAND, PACING)
    old_values = {"unset": "", "default": ""}

    def fact(self, value, picks):
        return "recommended" if value == "1" else f"up to {value}× the monitor's Hz"

    def describe(self, value, picks):
        return "" if value == "1" else "Only useful if frames drop."


class Fresh(Switch):
    id, page, title, row = "fresh", "input", "Fresh input", "  Fresh input"
    what, file, env = "fresh input", "pacing-fresh-input", "OSU_FRAMEWORK_FRAME_PACING_WAKE_UPDATE"
    about = "lower and more even input latency, by up to one game update"
    help = """
        Runs a game update right before each shown frame is drawn, so that the frame has the newest input.

        Without it, updates run on their own timer, and a frame takes the newest one, which is up to one update old
        (up to 1 ms at an update rate of 1000 Hz). That age also changes from frame to frame.

        The cursor, the hit objects and the judgement all use the same update, so they stay in step.
        It costs at most one more update per refresh. It helps less with a higher update rate.

        To compare, look for "update age" in osu's performance log: it shows how old the updates of the shown frames were,
        with this on and off. It needs osu's multi-threaded mode.
    """
    default = "1"
    needs = (PATCHED_OSU, WAYLAND, PACING)


class Deadline(Switch):
    id, page, title, row = "deadline", "input", "Compositor deadline", "  Compositor deadline"
    what, file, env = "compositor deadline", "pacing-deadline", "OSU_FRAMEWORK_FRAME_PACING_DEADLINE"
    about = "fewer late frames, with a compositor that tells its deadline (so far only a patched niri)"
    help = """
        Lets the frame pacer use the deadline which the compositor reports for each frame:
        how long before the refresh a frame must be ready to be shown at it.

        Without it, the pacer finds the deadline itself from frames which came too late, and each of those shows
        a slightly older frame (a whole refresh older with 1 frame per refresh). With it, it needs no late frames
        to find the deadline, or to follow it when the compositor changes it.

        Only niri with the xx_presentation_deadline_v1 patch reports its deadline so far: an experimental protocol,
        until the content_update_deadline event (wayland-protocols merge request 454) is part of Wayland.
        Other compositors ignore it, and the pacer works as with it off.
    """
    default = "1"  # compositors without the protocol ignore it: the pacer then works as with it off
    needs = (PATCHED_OSU, WAYLAND, PACING)

    def warning(self, picks):
        if picks["deadline"] != "1" or system.reports_deadline() is None:
            return ""
        if system.reports_deadline():
            return good("the compositor reports its deadline")
        return warn("the compositor does not report its deadline: frame pacing works as with this off")


class LateCursor(Switch):
    id, page, title, what = "latecursor", "input", "Late cursor", "late cursor"
    file, env = "late-cursor", "OSU_FRAMEWORK_LATE_CURSOR"
    about = "draws the cursor at the newest mouse position; experimental"
    help = """
        osu reads the mouse at the start of a game update, and draws the cursor later, on another thread.
        With this on, it reads the mouse again just before it draws the cursor, and draws the cursor there.
        The slower the updates and the drawing, the more it helps.

        Only the picture of the cursor changes: hits, sliders and replays use the same positions as before.

        Caveats:
        - The cursor can be slightly ahead of its trail and of the rest of the frame.
        - Only for a mouse: with osu's own tablet driver, or a tablet which the system reports as a pen, nothing changes.
        - Needs osu and osu-framework sources with OSU_FRAMEWORK_LATE_CURSOR; others ignore it.
    """
    default = "0"  # new, and not tried on enough computers yet
    needs = (PATCHED_OSU,)


class UpdateRate(Number):
    id, page, title, what = "update", "input", "Update rate", "update rate"
    file, env = "update-rate", "OSU_FRAMEWORK_MAXIMUM_FPS"
    about = "higher lowers input latency, for more CPU and GPU time"
    help = """
        Input waits less for the next frame then.
        With a frame limiter of Unlimited, or a limit at or above this rate, each frame is also drawn right away.
        Only the patched build reads it.
    """
    limits, unit = (60, 10000), "Hz"
    usual = ("2000", "1500")
    own = DEFAULT_UPDATE_RATE
    needs = (PATCHED_OSU,)

    def label(self, value, picks):
        return f"{DEFAULT_UPDATE_RATE if value == 'unset' else value} Hz"

    def fact(self, value, picks):
        # Input arrives at a random time, so it waits half a frame on average for the next one.
        rate = DEFAULT_UPDATE_RATE if value == "unset" else int(value)
        wait = f"input waits {milliseconds(1, rate * 2)} on average"
        return f"{wait} · osu default" if value == "unset" else wait


class KeyDelay(Number):
    id, page, title, what = "keydelay", "input", "Key delay", "key delay"
    file, env = "click-delay", "OSU_FRAMEWORK_KEY_DELAY"
    about = "mimics the timing of stable, which registers key presses slightly late; some players may prefer it"
    help = """
        Stable reads the keys and the cursor together, once per frame. So it judges a click where the cursor is slightly after the key press,
        and a click slightly too early, while the cursor still moves to the circle, can hit. Lazer judges it where the cursor was at the press.

        In stable, the delay is half a frame on average: 0.5 ms at 1000 fps, 0.25 ms at 2000 fps.

        Caveats:
        - It is the same as a slower keyboard: hits and hit sounds come later by the same time.
        - A click slightly too late, when the cursor already leaves the circle, misses more easily.
        - Mouse buttons are not delayed.
        - Needs an osu-framework source with OSU_FRAMEWORK_KEY_DELAY; others ignore it.
    """
    default = "0"  # it only adds latency, for the feel of stable
    limits, unit = (0, 20), "ms"
    pattern = r"(0|[1-9][0-9]?)(\.[0-9]?[1-9])?"
    usual = ("0", "0.25", "0.5")
    needs = (PATCHED_OSU,)
    warns_in_row = True

    def label(self, value, picks):
        return "off" if value == "0" else f"{value} ms"

    def fact(self, value, picks):
        return {
            "0": "lowest latency",
            "0.25": "mimics stable at about 2000 fps",
            "0.5": "mimics stable at about 1000 fps",
        }.get(value, "")

    def warning(self, picks):
        return "" if picks[self.id] == "0" else warn("adds latency on purpose, to mimic stable")


# --- extras -----------------------------------------------------------------------


class Gamemode(Switch):
    id, page, title, what = "gamemode", "extras", "Gamemode", "gamemode"
    file, env = "gamemode", "OSU_PERF_LAUNCHER_GAMEMODE"
    about = "runs osu with gamemode, which applies its performance settings while osu runs"
    help = """
        Its config tells which settings, for example the CPU governor.
        Its renice and ioprio settings also apply to osu.

        It is off by default, because gamemode's default config can pin osu to a few CPU cores.
        `osu-perf doctor` shows the config, and which cores osu got.
    """
    default = "0"  # its default config can pin osu to a few cores (pin_cores)

    def unused_because(self, picks):
        return system.no_gamemode()


class FrameLog(Switch):
    id, page, title, what = "framelog", "extras", "Frame log", "frame log"
    file, env = "frame-log", "OSU_FRAMEWORK_FRAME_LOG"
    about = "only for `osu-perf doctor --live` in another terminal; Launch with live view has it on"
    help = f"""
        osu writes down when each frame was updated, drawn and shown, in {tilde(FRAME_LOG)}.
        "Launch with live view" always turns it on. You need it here only to run "osu-perf doctor --live" yourself.
        `osu-perf doctor --live` reads it while you play. With it off, the live panel cannot tell the parts of osu apart.

        The file grows by about 100 MB per hour at 180 Hz. osu empties it at each start, so only the last session stays.
        Needs an osu-framework source with OSU_FRAMEWORK_FRAME_LOG; others ignore it.
    """
    default = "0"  # it writes about 100 MB per hour at 180 Hz
    needs = (PATCHED_OSU, WAYLAND, PACING)

    def from_env(self, value):
        return "1"  # the variable is the path of the log


class Prefix(Setting):
    id, page, title, what = "prefix", "extras", "Command prefix", "command prefix"
    file, env = "command-prefix", "OSU_PERF_LAUNCHER_PREFIX"
    about = "a command to start osu with, e.g. mangohud or taskset"
    help = """
        For example taskset -c 2-5, or env VAR=value.
        osu's command goes after it as its arguments, as with %command% in Steam's launch options:

        COMMAND gamemoderun alsaforce -- osu! ARGS (gamemoderun only with the Gamemode row on).

        bash reads it, so quotes, $VARIABLES and VAR=value before the command work.
        The command must start osu itself, and stay until osu exits: the sound card goes back to PipeWire once it exits.
        Ctrl+C and the signals of the launcher go to it, not to osu.
    """
    default = "none"
    old_values = {}

    def valid(self, value):
        return value == "none" or bool(re.fullmatch(r"cmd:.*\S.*", value))

    def from_env(self, value):
        if not self.valid(f"cmd:{value}"):
            die(f"{self.env} has no command")
        return f"cmd:{value}"

    def choices(self, picks):
        return list(dict.fromkeys(["none", picks[self.id], "<cmd>"]))

    def label(self, value, picks):
        return value.removeprefix("cmd:")

    def name(self, value, picks):
        return "command…" if value == "<cmd>" else self.label(value, picks)

    def fact(self, value, picks):
        return "for example mangohud" if value == "<cmd>" else ""

    def describe(self, value, picks):
        return f"Starts osu as: {self.label(value, picks)} … osu!" if value.startswith("cmd:") else ""


# --- what the screen shows of a page ------------------------------------------------


def page_settings(page):
    return [setting for setting in SETTINGS.values() if setting.page == page]


class Part:
    """A part of the summary of a page, about a setting if it has one."""

    def __init__(self, text, id=None, color=RESET):
        self.text, self.id, self.color = text, id, color


def summary(page, picks):
    """The picks on the page. What has its usual value shows only where the line is empty without it."""
    parts = []

    def label(id):
        return SETTINGS[id].label(picks[id], picks)

    def add(id, usual=None, text=""):
        if picks.applies(id) and picks[id] != usual:
            parts.append(Part(text or label(id), id))

    if page == "game":
        add("osu")
        add("osu_src", "locked", f"osu: {label('osu_src')}")
        add("fw_src", "locked", f"Framework: {label('fw_src')}")
    elif page == "graphics":
        add("video")
        add("mesa", "off", "patched Mesa")
        if picks.applies("mesa") and picks["mesa"] == "off":
            parts.append(Part("system Mesa"))
        add("mesa_trim", "1", "no stutter fix")
        add("mesa_scanout", "1", "no direct scanout fix")
    elif page == "sound":
        add("device")
        add("cardprofile", "current")
        add("volume", "desktop")
        add("rate", "unset")
        fixed = os.environ.get("ALSAFORCE_BUFFER")
        if picks.applies("periods"):
            frames = int(fixed or int(picks["period"]) * int(picks["periods"]))
            add("period", text=f"{milliseconds(frames, picks.rate)} buffer")
        elif picks.applies("period") and not fixed:
            parts.append(Part(f"{2 * DEFAULT_PERIOD_MS} ms buffer"))
    elif page == "input":
        if not picks.applies("update"):
            return [Part(SETTINGS["update"].unused_because(picks), color=GRAY)]
        if not picks.applies("pacing"):
            parts.append(Part("no frame pacing"))
        add("pacing", text="no frame pacing" if picks["pacing"] == "0" else "frame pacing")
        add("slots", "1", f"{picks['slots']} frames per refresh")
        add("fresh", "1", "no fresh input")
        add("deadline", "1", "no compositor deadline")
        add("latecursor", "0", "late cursor")
        add("update", "unset", f"{label('update')} updates")
        add("keydelay", "0", f"{label('keydelay')} key delay")
    elif page == "extras":
        add("gamemode", "0", "gamemode")
        add("framelog", "0", "frame log")
        add("prefix", "none")
        if not parts:
            parts.append(Part("none on"))
    return parts


def summary_line(page, picks):
    return DOT.join(
        f"{picks.color(part.id) if part.id else part.color}{part.text}{RESET}" for part in summary(page, picks)
    )


def summary_of_changes(picks):
    """What differs from a new profile."""
    parts = [part for page in PAGES for part in summary(page, picks)]
    return [part.text for part in parts if part.id and picks[part.id] != picks.default[part.id]]


def about_text(setting):
    return setting.about if setting.about.startswith("osu") else capitalized(setting.about)
