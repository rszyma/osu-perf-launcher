"""The sound cards: what they can do, and taking one from the sound server while osu runs."""

import glob
import json
import math
import os
import re
import select
import subprocess
import tempfile
import time
from collections import namedtuple
from functools import cached_property

from common import CARD_TOOL, FRAMEWORK_INI, die, info, output_of, read_file, read_line

# key: "<card id>,<device>". index: the number of the card. name: how BASS, and so osu, names it.
Device = namedtuple("Device", "key index name")


def list_devices():
    """The playback devices. BASS names one "<card name>: <pcm name>". They come from these lines:
    /proc/asound/cards:  3 [DX1            ]: USB-Audio - DX1
    /proc/asound/pcm:   03-00: USB Audio : USB Audio : playback 1"""
    cards = {
        int(index): (card, name.partition(" - ")[2] or name)
        for index, card, name in re.findall(
            r"^ *(\d+) \[(\S+) *\]: (.*)$", read_file("/proc/asound/cards"), re.MULTILINE
        )
    }
    devices = []
    for index, device, names in re.findall(
        r"^(\d+)-(\d+): (.*) : playback \d+", read_file("/proc/asound/pcm"), re.MULTILINE
    ):
        if int(index) in cards:
            card, card_name = cards[int(index)]
            name = names.partition(" : ")[2] or names
            devices.append(Device(f"{card},{int(device)}", int(index), f"{card_name}: {name}"))
    return devices


# The devices at the start of the launcher.
DEVICE_NAMES = {device.key: device.name for device in list_devices()}


def volume_db(percent):
    """The level in dB on PipeWire's volume scale (cubic), e.g. "-18.1"."""
    return f"{60 * math.log10(int(percent) / 100):.1f}"


def outputs_of(description):
    """ "Headphones" for "Play HiFi quality Music (Headphones, Mic1, Mic2)", as ALSA's UCM names the
    profiles of a card. Other names stay."""
    match = re.search(r".* \((.*)\)$", description)
    outputs = [part.strip() for part in match[1].split(",") if "mic" not in part.lower()] if match else []
    return ", ".join(outputs) or description


Profile = namedtuple("Profile", "index description available")


class Card:
    """The card of a picked device. It can be unplugged: then nothing is known about it."""

    def __init__(self, key):
        self.key = key

    @cached_property
    def index(self):
        return next((device.index for device in list_devices() if device.key == self.key), None)

    @cached_property
    def usb_1(self):
        """Whether it is a USB card at 12 Mbit/s."""
        return self.index is not None and read_line(f"/sys/class/sound/card{self.index}/device/../speed") == "12"

    @cached_property
    def rates(self):
        """The sample rates it plays: a list of all, a range, or None if that is unknown. USB cards list
        theirs in /proc (also while PipeWire uses the card); others tell them when opened, which fails
        while the card is busy."""
        if self.index is None:
            return None
        device = self.key.rpartition(",")[2]
        stream = read_file(f"/proc/asound/card{self.index}/stream{device}")
        if stream:
            playback = stream.partition("Playback:")[2].partition("Capture:")[0]
            span = re.search(r"Rates: (\d+) - (\d+) \(continuous\)", playback)
            if span:
                return range(int(span[1]), int(span[2]) + 1)
            lists = re.findall(r"Rates: (.*)", playback)
            return [int(rate) for line in lists for rate in re.findall(r"\d+", line)] or None
        answer = output_of(CARD_TOOL, "rates", str(self.index), device).split()
        if len(answer) != 2:
            return None
        low, high = map(int, answer)
        return [low] if low == high else range(low, high + 1)

    def plays(self, rate):
        """Whether it plays this sample rate, or None if that is unknown."""
        return None if self.rates is None else int(rate) in self.rates

    @property
    def rates_text(self):
        if isinstance(self.rates, range):
            return f"{self.rates[0]}-{self.rates[-1]} Hz"
        return ", ".join(map(str, self.rates)) + " Hz"

    # The profiles which PipeWire has for the card.

    def pipewire(self):
        """What PipeWire tells about the card, or None."""
        try:
            objects = json.loads(output_of("pw-dump", timeout=3) or "[]")
        except ValueError:
            return None
        for item in objects:
            props = item.get("info", {}).get("props", {}) if item.get("info") else {}
            if item.get("type") == "PipeWire:Interface:Device" and str(props.get("alsa.card")) == str(self.index):
                return item
        return None

    @cached_property
    def profiles(self):
        """{name: Profile}, without "off", in PipeWire's order, and the name of the one which is on."""
        if self.index is None:
            return {}, ""
        item = self.pipewire()
        params = item["info"].get("params", {}) if item else {}
        profiles = {
            entry["name"]: Profile(
                entry["index"], entry.get("description") or entry["name"], entry.get("available", "unknown")
            )
            for entry in params.get("EnumProfile", [])
        }
        on = current_profile(item)
        now = next((name for name, profile in profiles.items() if profile.index == on), "")
        profiles.pop("off", None)
        return profiles, now

    def profile_name(self, name):
        """The outputs of the profile, or its whole name if another one has the same."""
        profiles = self.profiles[0]
        whole = profiles[name].description if name in profiles else name
        short = outputs_of(whole)
        same = [
            other for other, profile in profiles.items() if other != name and outputs_of(profile.description) == short
        ]
        return whole if same else short


def current_profile(item):
    """The number of the profile which is on, from what PipeWire tells about the card."""
    current = item["info"].get("params", {}).get("Profile") if item else None
    return current[0].get("index") if current else None


# --- osu's setting ----------------------------------------------------------------


def set_osu_device(name):
    """Points osu at the device. osu reads the file on start and writes it on exit. A symlinked file gets
    edited at its target, so the symlink stays."""
    path = os.path.realpath(FRAMEWORK_INI)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    text = read_file(path)
    line = f"AudioDevice = {name}"
    text, found = re.subn(r"^[ \t]*AudioDevice[ \t]*=.*$", lambda _: line, text, flags=re.MULTILINE)
    if text and not text.endswith("\n"):
        text += "\n"
    if not found:
        text += line + "\n"
    mode = os.stat(path).st_mode & 0o7777 if os.path.exists(path) else 0o644
    file, temporary = tempfile.mkstemp(prefix=os.path.basename(path) + ".", dir=os.path.dirname(path))
    try:
        with open(file, "w", encoding="utf-8", errors="surrogateescape", newline="") as out:
            out.write(text)
        os.chmod(temporary, mode)
        os.replace(temporary, path)
    except BaseException:
        os.unlink(temporary)
        raise


# --- taking the card from the sound server ------------------------------------------


def programs_with(path):
    """The programs which have the file open, as far as this user can see them."""
    programs = {}
    for link in glob.glob("/proc/[0-9]*/fd/*"):
        try:
            if os.readlink(link) == path:
                pid = link.split("/")[2]
                programs[pid] = read_line(f"/proc/{pid}/comm")
        except OSError:
            pass
    return programs


class HeldCard:
    """The card, taken for osu. $CARD_TOOL reserves it over D-Bus: PipeWire (or PulseAudio) closes it, and
    desktop audio keeps going on the other cards. It gets the card back when the tool ends. PipeWire
    leaves the mixer of the card as it was. Where the card cannot be reserved, only the busy check runs."""

    def __init__(self):
        self.key, self.index, self.holder = "", None, None

    def find(self, key):
        """Finds the device, and gives its name in osu. Warns when an earlier device has the same name:
        osu picks the first one."""
        devices = list_devices()
        position = next((i for i, device in enumerate(devices) if device.key == key), None)
        if position is None:
            die(f"no playback device {key}")
        self.key, self.index, name = devices[position]
        if name in [device.name for device in devices[:position]]:
            info(f'warning: an earlier device has the same name "{name}"; osu plays on that one')
        return name

    def set_profile(self, name):
        """Turns on a profile. WirePlumber remembers it, so it also comes back after the game."""
        card = Card(self.key)
        item = card.pipewire()
        if not item:
            info(f"warning: PipeWire does not have {self.key}, so its profile stays")
            return
        want = next(
            (p["index"] for p in item["info"].get("params", {}).get("EnumProfile", []) if p["name"] == name), None
        )
        if want is None:
            info(f'warning: {self.key} has no profile "{name}"; it keeps the one it has')
            return
        if current_profile(item) == want:
            return
        subprocess.run(["wpctl", "set-profile", str(item["id"]), str(want)], check=False)
        for _ in range(20):
            if current_profile(card.pipewire()) == want:
                # WirePlumber then picks the output, which sets its switches and volume.
                time.sleep(0.3)
                info(f"profile of {self.key}: {card.profile_name(name)}")
                return
            time.sleep(0.1)
        info(f'warning: could not turn on the profile "{name}" of {self.key}')

    def take(self):
        self.holder = subprocess.Popen(
            [CARD_TOOL, "take", str(self.index)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        # It answers with "taken", or with what went wrong.
        answer = ""
        if select.select([self.holder.stdout], [], [], 10)[0]:
            answer = self.holder.stdout.readline().decode(errors="replace").strip()
        self.holder.stdout.close()
        if answer != "taken":
            self.give_back()
            info(f"warning: could not reserve {self.key}: {answer or 'no answer'}")

        # The sound server closes the device after it gave the card away, and once it opened it again for
        # a moment, so it has to stay free for a bit.
        path = f"/dev/snd/pcmC{self.index}D{self.key.rpartition(',')[2]}p"
        free = 0
        for _ in range(30):
            programs = programs_with(path)
            free = 0 if programs else free + 1
            if free == 3:
                return
            time.sleep(0.1)
        programs = ", ".join(f"{name} ({pid})" for pid, name in programs.items())
        die(f"{self.key} is in use by {programs or 'another program'}: close it and try again")

    def set_volume(self, percent):
        """Sets the card to this volume on PipeWire's scale, as the desktop's volume keys do not reach it
        while osu runs. The playback controls which are on (or have no switch) go to 0 dB, and Master takes
        the level, or the first of them if there is no Master. Muted controls stay muted."""
        level = volume_db(percent)
        done = subprocess.run(
            [CARD_TOOL, "volume", str(self.index), level], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False
        )
        if done.returncode == 0:
            info(f"volume of {self.key}: {percent}% ({level} dB)")
        else:
            info(f"warning: could not set the volume of {self.key}: {done.stdout.decode(errors='replace').strip()}")

    def give_back(self):
        if self.holder:
            self.holder.terminate()
            try:
                self.holder.wait(2)
            except subprocess.TimeoutExpired:
                self.holder.kill()
            self.holder = None
