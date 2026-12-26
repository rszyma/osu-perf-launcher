"""Usage: osu-perf [--profile NAME] [--hold] [OSU ARGS...]
       osu-perf doctor [ARGS...]

Shows on one screen how to build osu and its latency settings, builds osu with the system's nix from the flake of
this package, and runs it. The runtime part: points osu at the picked ALSA playback device, takes its card from
PipeWire, and runs osu with alsaforce, which forces the sample rate, period and buffer on the device. The card goes
back to PipeWire when the game exits.

These variables fix their setting:
  OSU_PERF_LAUNCHER_CARD=ID[,DEV]  (e.g. DX1 or DX1,0; skip to not set one)
  OSU_PERF_LAUNCHER_CARD_PROFILE=current|name:NAME (PipeWire's profile of the card)
  OSU_PERF_LAUNCHER_VOLUME=1..100|desktop (the card's volume while osu runs)
  ALSAFORCE_RATE=HZ                (e.g. 192000)
  ALSAFORCE_PERIOD=FRAMES          (e.g. 64)
  ALSAFORCE_BUFFER=FRAMES          (e.g. 128; else the picked periods × period)
  OSU_FRAMEWORK_MAXIMUM_FPS=HZ     (e.g. 2000)
  OSU_FRAMEWORK_KEY_DELAY=0..20    (in ms, e.g. 0.5; 0 registers keys at once)
  OSU_FRAMEWORK_LATE_CURSOR=1|0    (1: draws the cursor at the newest mouse position)
  OSU_FRAMEWORK_FRAME_PACING=1|0
  OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS=1..8
  OSU_FRAMEWORK_FRAME_PACING_DEADLINE=1|0
  OSU_FRAMEWORK_FRAME_LOG=FILE     (osu writes the times of its frames to it)
  OSU_PERF_LAUNCHER_GAMEMODE=1|0   (1: start osu with gamemoderun)
  OSU_PERF_LAUNCHER_PREFIX=COMMAND (e.g. mangohud; osu's command goes after it)
The flake output "tty" sets these:
  OSU_PERF_LAUNCHER_DEFAULT_OSU=path|release|source (until one is remembered)
  OSU_PERF_LAUNCHER_KEYS=TEXT      (the keys of the compositor, shown below the menu)

Without a terminal, the remembered picks are used: osu gets built with them (the log goes to the state directory),
and the audio device must be remembered (or set) and plugged in."""

import glob
import os
import signal
import subprocess
import sys
import tempfile
import time
import traceback

from build import MESA_FILE, build, mesa_fixes
from common import (
    ALSAFORCE, BASH_PROGRAM, CACHE, DOCTOR, FRAME_LOG, LAST_SESSION, die, have_terminal, info, read_file, tilde,
)  # fmt: skip
from menu import Terminal
from picks import Profiles
from screen import Screen
from settings import SETTINGS
from sound import HeldCard, set_osu_device

HELP = """\
usage: osu-perf [--profile NAME] [OSU ARGS...]
                pick the build and settings, then build and run osu;
                each profile keeps its own picks (a new name starts with the defaults)
       --hold   after a failure, wait for Enter before closing the terminal
       osu-perf doctor [--json] [--pid PID]
                check the system and a running osu for latency settings
       osu-perf doctor --live [ARGS...]
                show the latency and stutters of a running osu while you play
       osu-perf doctor --watch [--slow US] [--all]
                trace page flips during play: misses, slow kernel commits and their causes
       osu-perf doctor --watch-sound
                trace the sound card during play: why the sound cut out"""


def parse_args(args):
    """The options of the launcher, and the arguments for osu."""
    profile, hold = "", False
    while args:
        if args[0] == "--profile":
            if len(args) < 2:
                die("--profile needs a name")
            profile, args = args[1], args[2:]
        elif args[0].startswith("--profile="):
            profile, args = args[0].partition("=")[2], args[1:]
        elif args[0] == "--hold":
            hold, args = True, args[1:]
        else:
            break
    return profile, hold, args


def osu_environment(picks, built, live_view):
    """The variables of osu for the picks."""
    env = dict(os.environ)
    for id, setting in SETTINGS.items():
        # The other ones are for the launcher.
        if not setting.env.startswith(("ALSAFORCE", "OSU_FRAMEWORK", "SDL")) or picks.lock(id):
            continue
        env.pop(setting.env, None)
        if id != "framelog" and picks.applies(id) and picks[id] not in ("", "unset"):
            env[setting.env] = picks[id]
    # The variable is a path, not the row's 1 or 0. The live view needs it for the steps of osu.
    if not picks.lock("framelog") and picks.applies("framelog") and (picks["framelog"] == "1" or live_view):
        try:
            os.makedirs(CACHE, exist_ok=True)
            env["OSU_FRAMEWORK_FRAME_LOG"] = FRAME_LOG
        except OSError:
            info(f"no frame log: cannot create {tilde(CACHE)}")
    # The buffer: whole periods of the period which alsaforce forces.
    if env.get("ALSAFORCE_PERIOD") and not picks.lock("periods"):
        env["ALSAFORCE_BUFFER"] = str(int(picks["periods"]) * int(env["ALSAFORCE_PERIOD"]))

    if built.driver:
        env["__EGL_VENDOR_LIBRARY_FILENAMES"] = f"{built.driver}/{MESA_FILE}"
        env["LIBGL_DRIVERS_PATH"] = f"{built.driver}/lib/dri"
        env["GBM_BACKENDS_PATH"] = f"{built.driver}/lib/gbm"
        # The Vulkan renderer of osu.
        env["VK_DRIVER_FILES"] = ":".join(sorted(glob.glob(f"{built.driver}/share/vulkan/icd.d/*.json")))
        # On X11, osu uses GLX, which has no variable for the path of its driver.
        if picks["video"] == "x11":
            env["LD_LIBRARY_PATH"] = ":".join(filter(None, [f"{built.driver}/lib", env.get("LD_LIBRARY_PATH")]))
        info("using Mesa from Nix, as there is no /run/opengl-driver")
    if built.mesa:
        env["__EGL_VENDOR_LIBRARY_FILENAMES"] = f"{built.mesa}/{MESA_FILE}"
        info(f"using the patched Mesa (fixes: {mesa_fixes(picks)})")
    return env


def prepare_sound(picks, env, card):
    period, buffer = (env.get(f"ALSAFORCE_{name}") for name in ("PERIOD", "BUFFER"))
    if picks["device"] == "skip":
        used = [
            f"{env['ALSAFORCE_RATE']} Hz" if env.get("ALSAFORCE_RATE") else "",
            f"period {period} frames" if period else "",
            f"buffer {buffer} frames" if buffer else "",
        ]
        used = ", ".join(filter(None, used))
        info(f"playing on the audio device selected in osu{' with ' + used if used else ''}")
        return
    name = card.find(picks["device"])
    set_osu_device(name)
    if picks.applies("cardprofile") and picks["cardprofile"] != "current":
        card.set_profile(picks["cardprofile"].removeprefix("name:"))
    card.take()
    if picks["volume"] != "desktop":
        card.set_volume(picks["volume"])
    period, buffer = (f"{frames} frames" if frames else "of osu" for frames in (period, buffer))
    info(
        f"playing on {card.key} ({name}) at {picks.rate} Hz, period {period}, buffer {buffer}; "
        "nothing else can use it until the game closes"
    )


def tell_settings(env):
    def tell(name, text, values=None, default=""):
        value = env.get(name, default)
        if value and (values is None or value in values):
            info(text.format(value))

    tell("OSU_FRAMEWORK_MAXIMUM_FPS", "updating at up to {} Hz")
    if env.get("OSU_FRAMEWORK_KEY_DELAY", "0") != "0":
        tell("OSU_FRAMEWORK_KEY_DELAY", "registering key presses {} ms late, like stable")
    tell("OSU_FRAMEWORK_FRAME_PACING", "frame pacing off", "0")
    tell("OSU_FRAMEWORK_FRAME_PACING_MAX_SLOTS", "at most {} frames per refresh")
    tell("OSU_FRAMEWORK_LATE_CURSOR", "the cursor is drawn at the newest mouse position", "1")
    tell("OSU_FRAMEWORK_FRAME_PACING_WAKE_UPDATE", "a game update runs right before each shown frame", "1")
    tell("OSU_FRAMEWORK_FRAME_PACING_DEADLINE", "frame pacing uses the compositor's deadline if it reports one", "1")
    if env.get("OSU_FRAMEWORK_FRAME_LOG"):
        info(f"osu writes its frame log to {tilde(env['OSU_FRAMEWORK_FRAME_LOG'])}")


def osu_command(picks, osu, args):
    command = [ALSAFORCE, "--", osu, *args]
    if picks.applies("gamemode") and picks["gamemode"] == "1":
        info("starting osu with gamemoderun")
        command = ["gamemoderun", *command]
    if picks["prefix"] != "none":
        prefix = picks["prefix"].removeprefix("cmd:")
        info(f"starting osu with the command prefix: {prefix}")
        command = [BASH_PROGRAM, "-c", f'{prefix} "$@"', "osu-perf-prefix", *command]
    return command


def start_live_view():
    """Starts the live view in this terminal, and waits until it is ready. Returns None if it is not."""
    record = []
    try:
        os.makedirs(CACHE, exist_ok=True)
        open(LAST_SESSION, "a").close()
        record = ["--record", LAST_SESSION]
    except OSError:
        pass
    with tempfile.NamedTemporaryFile() as ready:
        live = subprocess.Popen([DOCTOR, "--live", *record, "--ready", ready.name])
        while live.poll() is None and os.path.getsize(ready.name) == 0:
            time.sleep(0.1)
        if os.path.getsize(ready.name) > 0:
            return live
    info("starting osu without the live view")
    return None


def run_osu(command, env, card, live_view):
    # The live view takes over this terminal, so osu's output goes to a file. It starts before osu, which would hide
    # the prompt for sudo's password.
    live = start_live_view() if live_view else None
    log, output = f"{CACHE}/osu-output.log", {}
    if live:
        file = open(log, "wb")
        output = {"stdin": subprocess.DEVNULL, "stdout": file, "stderr": file}
    osu = subprocess.Popen(command, env=env, **output)
    # Signals go on to the game, and the card goes back only when the game is gone.
    for received, sent in (
        (signal.SIGINT, signal.SIGINT),
        (signal.SIGTERM, signal.SIGTERM),
        (signal.SIGHUP, signal.SIGTERM),
    ):
        signal.signal(received, lambda *_, sent=sent: osu.send_signal(sent))
    status = osu.wait()
    status = 128 - status if status < 0 else status
    if live:
        # The card is free while the user still looks at the panel.
        card.give_back()
        live.wait()
        info(
            f"the session is in {tilde(LAST_SESSION)} until the next one. To see it again: osu-perf doctor --live FILE"
        )
        if status != 0:
            info(f"the end of osu's output, from {tilde(log)}:")
            print("\n".join(read_file(log).rstrip().split("\n")[-15:]), file=sys.stderr)
    return status


def launch(profile, args, terminal, card):
    """Everything from the screen to the end of osu. Returns the exit status."""
    profiles = Profiles(profile)
    picks, live_view = profiles.load(), False
    if have_terminal():
        screen = Screen(terminal, profiles, picks)
        try:
            launches = screen.run()
        finally:
            screen.estimates.stop()
            terminal.give_back()
        if not launches:
            info("nothing picked")
            return None
        picks, live_view = screen.picks, screen.live_view
        picks.remember()
    elif picks.problems():
        die("\n".join(picks.problems()))
    profiles.remember()

    built = build(picks)
    env = osu_environment(picks, built, live_view)
    prepare_sound(picks, env, card)
    tell_settings(env)
    return run_osu(osu_command(picks, built.osu, args), env, card, live_view)


def main(args):
    if args[:1] == ["doctor"]:
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)  # Python ignores it, and the doctor would inherit that
        os.execv(DOCTOR, [DOCTOR, *args[1:]])
    if args[:1] in (["-h"], ["--help"]):
        print(HELP)
        return 0
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8", errors="surrogateescape")
    # They end the launcher like an error does, so that the card and the terminal go back.
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda number, _: sys.exit(128 + number))

    profile, hold, args = parse_args(args)
    terminal, card = Terminal(), HeldCard()
    status = 1
    try:
        status = launch(profile, args, terminal, card)
        if status is None:  # Ctrl+Q closes at once, also with --hold
            hold, status = False, 1
    except SystemExit as error:
        status = error.code
    except Exception:
        traceback.print_exc()
    finally:
        card.give_back()
    # A failure stays readable until Enter.
    if hold and status != 0 and have_terminal():
        info(f"stopped with status {status}. Press Enter to close.")
        sys.stdin.readline()
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
