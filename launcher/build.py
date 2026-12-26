"""Building osu! and Mesa with the system's nix, and what a build has to do first."""

import glob
import os
import re
import shutil
import subprocess
import tempfile
from dataclasses import dataclass

import system
from common import GREEN, RESET, SELF_FLAKE, STATE, YELLOW, die, have_terminal, info, notify, read_file
from settings import SETTINGS, newest

MESA_FILE = "share/glvnd/egl_vendor.d/50_mesa.json"


def mesa_fixes(picks):
    """The fixes picked for the patched Mesa, as in the names of its flake outputs."""
    fixes = [fix for fix, id in (("trim", "mesa_trim"), ("scanout", "mesa_scanout")) if picks[id] == "1"]
    return "-".join(fixes) or "none"


def patches_mesa(picks):
    return picks.applies("mesa") and picks["mesa"] != "off"


def needs_driver(picks):
    """Whether osu needs Mesa from Nix. An installed osu uses the driver of its system."""
    return picks["osu"] != "path" and system.lacks_driver()


def build_args(picks):
    """The flake outputs to build, first osu! and then Mesa, and the options for nix."""
    outputs, options = [], []
    # The locked nixpkgs changes rarely, so osu is not rebuilt after each update of the system.
    if system.needs_system_nixpkgs():
        options += ["--override-input", "nixpkgs", "nixpkgs"]
    if picks["osu"] == "source":
        outputs.append("osu-source")
        for id in ("osu_src", "fw_src"):
            options += SETTINGS[id].overrides(picks[id])
    elif picks["osu"] == "release":
        outputs.append("osu-release")
        options += newest("lazer-tracking")
    if patches_mesa(picks):
        outputs.append(f"mesa-fix-{mesa_fixes(picks)}")
    elif needs_driver(picks):
        outputs.append("mesa")
    if outputs and not shutil.which("nix"):
        die("nix not found: osu-perf builds osu with the system's nix")
    return outputs, options


def installables(outputs):
    return [f"{SELF_FLAKE}#{output}^out" for output in outputs]


# --- estimates ------------------------------------------------------------------


class Estimates:
    """What a build needs, from a dry run of nix. The dry runs go on in the background, so that the screen stays
    usable: one per combination of build picks, whose result is kept."""

    BUILD_IDS = ("osu", "osu_src", "fw_src", "mesa", "mesa_trim", "mesa_scanout")

    def __init__(self):
        self.results = {}
        self.running = {}  # key: (process, file of its log)
        self.launch_key = None

    def key(self, picks, only_osu):
        return only_osu, *(picks[id] if picks.applies(id) else None for id in self.BUILD_IDS)

    def start(self, picks, only_osu=False):
        """Starts the check, unless it is known or running."""
        key = self.key(picks, only_osu)
        if key in self.results or key in self.running:
            return
        outputs, options = build_args(picks)
        if only_osu:
            outputs = [output for output in outputs if output.startswith("osu-")]
        if not outputs:
            self.results[key] = "nothing to build"
            return
        log = tempfile.TemporaryFile()
        command = ["nix", "build", "--dry-run", *installables(outputs), *options]
        process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=log)
        self.running[key] = process, log

    def stop(self, *keys):
        for key in keys or list(self.running):
            if key in self.running:
                process, _ = self.running.pop(key)
                process.terminate()
                process.wait()

    def poll(self):
        """Keeps the results of the checks which are done. Returns whether there are any."""
        done = [key for key, (process, _) in self.running.items() if process.poll() is not None]
        for key in done:
            process, log = self.running.pop(key)
            log.seek(0)
            text = log.read().decode(errors="replace")
            self.results[key] = parse_estimate(text) if process.returncode == 0 else estimate_error(text)
        return bool(done)

    def text(self, picks, only_osu=False):
        """The estimate with signs: a green check for what is built, a yellow arrow for a download. Empty if
        there is none."""
        key = self.key(picks, only_osu)
        if key in self.running:
            return "checking…"
        text = self.results.get(key, "")
        if text in ("built already", "nothing to build"):
            return f"{GREEN}✔{RESET} ready"
        return f"{YELLOW}↓{RESET} {text}" if text.startswith("download") else text

    def for_launch(self, picks):
        """What Launch has to do first."""
        # A change of the build picks stops the check of the picks before.
        key = self.key(picks, False)
        if self.launch_key not in (None, key):
            self.stop(self.launch_key)
        self.launch_key = key
        self.start(picks)
        return "checking if osu has to be built…" if key in self.running else self.text(picks)


def parse_estimate(log):
    """The estimate from the log of a dry run. Nix knows download sizes, but not the sizes of what it builds:
    those get rough build times instead."""
    builds = re.search(r"^th(?:is|ese \d+) derivations? will be built:\n((?:  .*\n?)*)", log, re.MULTILINE)
    names, others = [], False
    for name in re.findall(r"^  /nix/store/[^-]*-(.*)\.drv$", builds[1] if builds else "", re.MULTILINE):
        if name.startswith("mesa-"):
            names.append("Mesa (5-20 min)")
        elif re.fullmatch("osu-lazer-.*-source", name):
            names.append("osu (1-2 min)")
        else:
            others = True  # wrappers and the like: seconds
    fetch = re.search(r"^th(?:is|ese \d+) paths? will be fetched \((.*?) download", log, re.MULTILINE)
    todo = [f"download {fetch[1]}"] if fetch else []
    if names:
        todo.append(f"build {', '.join(names)}")
    elif others:
        todo.append("a short build")
    return "; ".join(todo) or "built already"


def estimate_error(log):
    lines = log.strip().split("\n")
    line = next((line for line in lines if line.startswith("error:")), lines[-1])
    return f"not checked: {line.removeprefix('error: ')}"


# --- the build --------------------------------------------------------------------


@dataclass
class Build:
    osu: str  # the program
    mesa: str = ""  # the patched Mesa
    driver: str = ""  # Mesa from Nix, for systems where osu finds no other one


def build(picks):
    """Builds the picked osu (and Mesa). The state directory keeps a GC root of the newest build of each kind
    (osu-source, osu-release, and each Mesa: mesa-fix-trim, …), so a garbage collection keeps them all, and
    switching between them does not rebuild."""
    outputs, options = build_args(picks)
    installed = system.path_osu() if picks["osu"] == "path" else ""
    if installed is None:
        die("no osu! in $PATH")
    if not outputs:
        return Build(installed)

    os.makedirs(STATE, exist_ok=True)
    command = ["nix", "build", "--print-out-paths", "--no-link", *installables(outputs), *options]
    if system.needs_system_nixpkgs():
        info(f"with the system's nixpkgs: {system.needs_system_nixpkgs()}")
    info(f"building: {' '.join(command)}")
    # One path per output, in their order.
    built = dict(zip(outputs, run_build(command).split()))
    keep_builds(built)
    osu, mesa = installed, ""
    for output, path in built.items():
        if output.startswith("osu-"):
            osu = f"{path}/bin/osu!"
            if not os.access(osu, os.X_OK):
                die(f"the build has no bin/osu!: {path}")
        else:
            mesa = path
    if patches_mesa(picks) and not os.access(f"{mesa}/{MESA_FILE}", os.R_OK):
        die(f"the patched Mesa has no {mesa}/{MESA_FILE}")
    return Build(osu, mesa if patches_mesa(picks) else "", mesa if needs_driver(picks) else "")


def run_build(command):
    if have_terminal():
        done = subprocess.run(command, stdout=subprocess.PIPE, text=True, check=False)
        if done.returncode != 0:
            die("the build failed")
        return done.stdout
    # Without a terminal the build is invisible: tell when it takes a while, and when it fails.
    log_path = f"{STATE}/build.log"
    with open(log_path, "wb") as log:
        process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=log, text=True)
        try:
            out = process.communicate(timeout=3)[0]
        except subprocess.TimeoutExpired:
            notify("Building osu…", f"The log is in {log_path}")
            out = process.communicate()[0]
    if process.returncode != 0:
        notify("-u", "critical", "osu build failed", "\n".join(read_file(log_path).split("\n")[-6:]))
        die(f"the build failed; see {log_path}")
    return out


def keep_builds(built):
    """Makes the outputs GC roots in $STATE/gc-roots, named after them."""
    roots = f"{STATE}/gc-roots"
    os.makedirs(roots, exist_ok=True)
    # The roots of earlier versions: before there was one per kind, and with an option for the nixpkgs of Mesa.
    old = [f"{STATE}/gc-root", f"{STATE}/gc-root-1"]
    for path in old + glob.glob(f"{roots}/mesa-fix-pinned*") + glob.glob(f"{roots}/mesa-fix-system*"):
        if os.path.islink(path):
            os.unlink(path)
    for output, path in built.items():
        command = ["nix", "build", "--out-link", f"{roots}/{output}", path]
        if subprocess.run(command, stderr=subprocess.DEVNULL, check=False).returncode != 0:
            info(f"warning: cannot keep {output} from garbage collection")
