"""Facts about this computer and the flake of the launcher. Each is found out once."""

import glob
import json
import os
import re
import shutil
import socket
import struct
from fnmatch import fnmatchcase
from functools import cache

from common import FRAMEWORK_INI, LOCKED_VERSIONS, SELF_FLAKE, output_of, read_file


@cache
def path_osu():
    """The osu! in PATH, or None."""
    return shutil.which("osu!")


@cache
def path_kind():
    """What the osu! in PATH is, from the name of its nix store path: official (nixpkgs'
    osu-lazer-bin), patched (this launcher's build), unofficial (nixpkgs' osu-lazer, built from
    source), unknown, or missing."""
    if not path_osu():
        return "missing"
    real = os.path.realpath(path_osu())
    for pattern, kind in (
        ("/nix/store/*-osu-lazer-bin-*", "official"),
        ("/nix/store/*-osu-lazer-*-source/*", "patched"),
        ("/nix/store/*-osu-lazer-*", "unofficial"),
    ):
        if fnmatchcase(real, pattern):
            return kind
    return "unknown"


@cache
def no_gamemode():
    """Why gamemoderun cannot start osu; empty if it can. The gamemoderun of the system must match the
    gamemoded which it runs, so the launcher has none."""
    if "libgamemodeauto" in os.environ.get("LD_PRELOAD", ""):
        return "on already: the launcher runs under gamemoderun"
    if not shutil.which("gamemoderun"):
        return "needs gamemoderun in $PATH (on NixOS: programs.gamemode.enable)"
    return ""


@cache
def has_profile_tools():
    """The launcher does not bring these tools of PipeWire, as they are big. Most desktops have them."""
    return bool(shutil.which("pw-dump") and shutil.which("wpctl"))


@cache
def has_git():
    """Whoever has a clone of osu has git, so the launcher does not bring it."""
    return bool(shutil.which("git"))


@cache
def pacing_blocker():
    """The setting of osu! which turns off the frame pacing: "Vulkan", "VSync", or ""."""
    ini = dict(re.findall(r"^\s*(\w+)\s*=\s*(.*?)\s*$", read_file(FRAMEWORK_INI), re.MULTILINE))
    # These variables win over the setting.
    fixed = os.environ.get("OSU_GRAPHICS_RENDERER") or os.environ.get("OSU_GRAPHICS_SURFACE")
    if not fixed and ini.get("Renderer") in ("Vulkan", "Deferred_Vulkan"):
        return "Vulkan"
    return "VSync" if ini.get("FrameSync", "").startswith("VSync") else ""


# --- the compositor -----------------------------------------------------------


def wayland_globals():
    """The names of the interfaces which the compositor offers."""
    path = os.path.join(os.environ.get("XDG_RUNTIME_DIR", ""), os.environ["WAYLAND_DISPLAY"])
    names, data = [], b""
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(2)
        connection.connect(path)
        # wl_display (object 1): get_registry as object 2, then sync, whose answer is object 3.
        connection.sendall(struct.pack("=IIIIII", 1, 12 << 16 | 1, 2, 1, 12 << 16 | 0, 3))
        while True:
            while len(data) < 8 or len(data) < struct.unpack_from("=I", data, 4)[0] >> 16:
                received = connection.recv(65536)
                if not received:
                    raise OSError("the compositor closed the connection")
                data += received
            sender, word = struct.unpack_from("=II", data)
            size = word >> 16
            if sender == 1 or size < 8:
                raise OSError("the compositor reports an error")
            if sender == 3:
                return names
            # wl_registry.global: a number, the length of the name with its final zero, the name.
            length = struct.unpack_from("=I", data, 12)[0]
            names.append(data[16 : 16 + length - 1].decode())
            data = data[size:]


@cache
def reports_deadline():
    """Whether the compositor offers xx_presentation_deadline_v1, or None if that is unknown (no Wayland
    session, or no answer)."""
    if not os.environ.get("WAYLAND_DISPLAY"):
        return None
    try:
        return "xx_presentation_deadline_manager_v1" in wayland_globals()
    except (OSError, struct.error, UnicodeDecodeError):
        return None


# --- the flake ------------------------------------------------------------------


@cache
def lock_nodes():
    try:
        lock = json.loads(read_file(f"{SELF_FLAKE.removeprefix('path:')}/flake.lock"))
        return lock["nodes"], lock["nodes"][lock["root"]]["inputs"]
    except (ValueError, KeyError):
        return {}, {}


def original_ref(name):
    """The unlocked ref of a flake input of the launcher, e.g. github:rszyma/osu/perf-patches: where its
    latest version comes from. Empty if it is unknown."""
    nodes, inputs = lock_nodes()
    node = inputs.get(name)
    original = nodes.get(node, {}).get("original", {}) if isinstance(node, str) else {}
    if original.get("type") == "github":
        ref = f"/{original['ref']}" if original.get("ref") else ""
        return f"github:{original['owner']}/{original['repo']}{ref}"
    return original.get("url", "")


def locked_ref(name):
    """The locked commit of an input with its short rev, e.g. github:rszyma/osu/1a2b3c4 (nix itself needs
    the full rev)."""
    ref = original_ref(name) or name
    rev = lock_nodes()[0].get(name, {}).get("locked", {}).get("rev", "")[:7]
    if not rev:
        return f"{ref}, locked"
    repo = re.match(r"github:[^/]+/[^/]+", ref)
    return f"{repo[0]}/{rev}" if repo else f"{ref}?rev={rev}"


# --- the graphics driver ----------------------------------------------------------


def version(text):
    return tuple(int(part) for part in text.split("."))


@cache
def driver_versions():
    """The newest version of glibc and gcc which the system's Mesa was built with, from its search path
    for libraries."""
    found = {}
    lib = "/run/opengl-driver/lib"
    for path in [f"{lib}/libEGL_mesa.so.0", *glob.glob(f"{lib}/libgallium-*.so")]:
        try:
            with open(path, "rb") as file:
                data = file.read()
        except OSError:
            continue
        for name, number in re.findall(rb"/nix/store/[a-z0-9]{32}-(glibc|gcc)-([0-9]+(?:\.[0-9]+)+)", data):
            name, number = name.decode(), number.decode()
            if name not in found or version(number) > version(found[name]):
                found[name] = number
    return found


@cache
def needs_system_nixpkgs():
    """Why osu has to be built with the system's nixpkgs, or "" if the locked one works. On NixOS osu
    loads the system's Mesa from /run/opengl-driver, which needs a glibc and a libstdc++ at least as new
    as its own. With older ones, EGL fails."""
    # The flake registry has the system's nixpkgs when NixOS is built from a flake.
    if not re.search("^system flake:nixpkgs ", output_of("nix", "registry", "list"), re.MULTILINE):
        return ""
    reason = ""
    for package, locked in LOCKED_VERSIONS.items():
        driver = driver_versions().get(package)
        if not locked or not driver:
            reason = "cannot tell whether the graphics driver works with the locked one"
        elif version(locked) < version(driver):
            return f"the graphics driver needs {package} {driver}, the locked nixpkgs has {locked}"
    return reason


@cache
def lacks_driver():
    """Whether a build from Nix finds no graphics driver: it looks in /run/opengl-driver, which only NixOS
    has. It then needs the Mesa from Nix, which cannot use NVIDIA cards with NVIDIA's own driver."""
    if os.path.exists("/run/opengl-driver") or os.environ.get("__EGL_VENDOR_LIBRARY_FILENAMES"):
        return False
    drivers = {os.path.basename(os.path.realpath(path)) for path in glob.glob("/sys/class/drm/card*/device/driver")}
    return drivers != {"nvidia"}
