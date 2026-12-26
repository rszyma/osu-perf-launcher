"""The picked values of the settings, and the profiles which keep them."""

import copy
import os
import re
from functools import cached_property

import sound
from common import BLUE, RESET, STATE, die, have_terminal, info, read_line, tilde, write_line
from settings import DEFAULT_RATE, SETTINGS


class Picks:
    """The values of a profile: from the variables, the remembered files, or the defaults."""

    def __init__(self, directory, quiet=False):
        self.directory, self.quiet = directory, quiet
        self.values, self.origins = {}, {}  # an origin is "env", "remembered" or "default"
        self.default = {id: setting.first_value() for id, setting in SETTINGS.items()}
        for setting in SETTINGS.values():
            self.load(setting)
        self.load_period()
        self.saved = dict(self.values)  # to show what changed since
        self.saved_origins = dict(self.origins)

    def __getitem__(self, id):
        return self.values[id]

    # Loading and saving.

    def load(self, setting):
        id = setting.id
        value = os.environ.get(setting.env) if setting.env else ""
        if value:
            self.values[id], self.origins[id] = setting.from_env(value), "env"
            return
        value = setting.from_file(read_line(f"{self.directory}/{setting.file}"))
        if value and setting.valid(value):
            self.values[id], self.origins[id] = value, "remembered"
            return
        if value and not self.quiet:
            info(f'ignoring the remembered {setting.what} "{value}": not valid')
        # So that the launcher never falls back to the card the desktop plays on.
        if id == "device" and not have_terminal():
            die("no remembered audio device: start osu-perf once from a terminal, or set OSU_PERF_LAUNCHER_CARD")
        self.values[id], self.origins[id] = self.default[id], "default"

    def load_period(self):
        """The default of the period depends on the sample rate, and the one of the buffer on the period."""
        fixed = os.environ.get("ALSAFORCE_BUFFER")
        if fixed and not re.fullmatch("[1-9][0-9]{1,4}", fixed):
            die(f"ALSAFORCE_BUFFER={fixed} is not a buffer size in frames")
        if self.origins["period"] == "default":
            period, rate = int(self["period"]), self.rate
            # About as long at a higher sample rate, as 128 frames at 192000 Hz are only 0.67 ms.
            while rate * 2 > DEFAULT_RATE * 3:
                period, rate = period * 2, rate // 2
            # If only the buffer was asked for, it can be shorter than two of the default periods.
            self.values["period"] = self.default["period"] = "unset" if fixed else str(period)
        # Earlier versions kept a buffer size in frames: it becomes whole periods.
        buffer = read_line(f"{self.directory}/buffer")
        if (
            self.origins["periods"] == "default"
            and self["period"] != "unset"
            and re.fullmatch("[1-9][0-9]{0,4}", buffer)
        ):
            self.values["periods"] = str(min(max(int(buffer) // int(self["period"]), 2), 16))
            self.origins["periods"] = "remembered"

    def remember(self):
        """Writes the picks which differ from the remembered ones. Untouched defaults stay unwritten, except
        the device, which a launch without a terminal needs."""
        for id, setting in SETTINGS.items():
            if not self[id] or not self.applies(id) or self.lock(id):
                continue
            if self.origins[id] == "default" and id != "device":
                continue
            path, text = f"{self.directory}/{setting.file}", setting.to_file(self[id])
            if text != read_line(path):
                write_line(path, text)

    # What the values mean together.

    @property
    def rate(self):
        """The sample rate which osu uses."""
        return DEFAULT_RATE if self["rate"] == "unset" or not self.applies("rate") else int(self["rate"])

    @property
    def card(self):
        """What is known about the picked card. Asked again for another device."""
        if self.known_card.key != self["device"]:
            self.known_card = sound.Card(self["device"])
        return self.known_card

    @cached_property
    def known_card(self):
        return sound.Card(self["device"])

    def applies(self, id):
        return not SETTINGS[id].unused_because(self)

    def lock(self, id):
        """Why the setting cannot be changed, or ""."""
        if self.origins[id] == "env":
            return f"set by {SETTINGS[id].env}"
        # The variable fixes the buffer in frames, so the buffer row only shows it.
        if id == "periods" and os.environ.get("ALSAFORCE_BUFFER"):
            return f"set by ALSAFORCE_BUFFER={os.environ['ALSAFORCE_BUFFER']} frames"
        return ""

    def color(self, id):
        """Blue for what differs from a new profile. The default has the color of the text. Not gray: that is
        for what is not used."""
        return RESET if self[id] == self.default[id] else BLUE

    def problems(self):
        """What keeps the launch from going ahead."""
        problems, device = [], self["device"]
        if device != "skip" and device not in sound.DEVICE_NAMES:
            problems.append(f"no playback device {device}; pick another one")
        if self["rate"] != "unset" and self.card.plays(self["rate"]) is False:
            name = sound.DEVICE_NAMES.get(device, device)
            problems.append(
                f"{name} does not play {self['rate']} Hz (it plays {self.card.rates_text}); pick another rate"
            )
        if SETTINGS["osu"].warning(self).find("not found") >= 0:
            problems.append("no osu! in $PATH; pick another osu")
        for id in ("osu_src", "fw_src"):
            clone = SETTINGS[id].clone(self[id])
            if self.applies(id) and clone and not os.path.isdir(clone):
                problems.append(f"{SETTINGS[id].title}: {tilde(clone)} does not exist")
        return problems

    # Changes.

    def set(self, id, value):
        """Sets a pick, and returns what else changed with it, or "". A new sample rate scales a picked period
        size, so that its length in ms stays about the same."""
        old = self[id]
        self.values[id], self.origins[id] = value, "remembered"
        if id != "rate" or value == old or self["period"] == "unset" or self.lock("period"):
            return ""
        new_rate, old_rate = (DEFAULT_RATE if rate == "unset" else int(rate) for rate in (value, old))
        before = int(self["period"])
        period = (before * new_rate + old_rate // 2) // old_rate
        # A power of two, as the menu lists, stays one: the nearest to the scaled size, so 256 frames stay 256
        # from 44.1 to 48 kHz and become 512 at 96 kHz. Typed sizes scale exactly.
        if before & (before - 1) == 0:
            power = 1 << (period.bit_length() - 1)
            # Nearest on a log scale: 2p is nearer if period > p * sqrt(2).
            period = power if period * period <= 2 * power * power else 2 * power
        period = min(max(period, 8), 8192)
        if period == before:
            return ""
        self.values["period"], self.origins["period"] = str(period), "remembered"
        shown = SETTINGS["period"].label(str(period), self).partition(" (")[0]
        return f"{SETTINGS['period'].title}: {before} → {period} frames, {shown} at {new_rate} Hz"

    def changed(self, ids=SETTINGS):
        """Whether a pick differs from the remembered one."""
        return any(self[id] != self.saved[id] for id in ids)

    def undo(self, ids):
        """Sets these back to the remembered values."""
        # Alone, the rate takes the period along, as when it is changed.
        if list(ids) == ["rate"]:
            self.set("rate", self.saved["rate"])
        for id in ids:
            if self.changed([id]):
                self.values[id], self.origins[id] = self.saved[id], self.saved_origins[id]

    def with_value(self, id, value):
        """A copy with another value."""
        other = copy.copy(self)
        other.values = {**self.values, id: value}
        return other


class Profiles:
    """Each profile keeps its own picks in its directory, like the profiles of a browser. The clone paths
    typed in, the GC roots and the build log are shared."""

    DIRECTORY = f"{STATE}/profiles"
    LAST = f"{STATE}/last-profile"
    NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,39}")

    def __init__(self, asked):
        """Picks the profile ASKED for with --profile, else the one launched last, else "default"."""
        # Like Firefox -P, the flag is for this start only: the next one does not open this profile.
        self.only_now = bool(asked)
        self.move_old_picks()
        if asked and not self.NAME.fullmatch(asked):
            die(f'"{asked}" is not a profile name: letters, digits, ".", "_" and "-", up to 40')
        last = read_line(self.LAST)
        self.current = asked or (last if last in self.names() else "default")
        if not os.path.isdir(self.path(self.current)):
            os.makedirs(self.path(self.current))
            info(f'new profile "{self.current}": it starts with the defaults')

    def move_old_picks(self):
        """Moves the picks of versions without profiles to "default"."""
        if os.path.isdir(self.DIRECTORY):
            return
        os.makedirs(self.path("default"))
        files = [setting.file for setting in SETTINGS.values() if os.path.exists(f"{STATE}/{setting.file}")]
        for file in files:
            os.rename(f"{STATE}/{file}", f"{self.path('default')}/{file}")
        if files:
            info('moved the remembered picks to the profile "default"')

    def path(self, name):
        return f"{self.DIRECTORY}/{name}"

    def names(self):
        return sorted(
            name for name in os.listdir(self.DIRECTORY) if os.path.isdir(self.path(name)) and not name.startswith(".")
        )

    def load(self, name=None, quiet=False):
        return Picks(self.path(name or self.current), quiet)

    def use(self, name):
        self.current, self.only_now = name, False
        self.remember()

    def remember(self):
        """Makes the next start open this profile."""
        if not self.only_now:
            write_line(self.LAST, self.current)

    def create(self, name):
        os.makedirs(self.path(name))

    def rename(self, name, new):
        os.rename(self.path(name), self.path(new))
        # The next start uses the profile of the last launch, which can be another one with --profile.
        if read_line(self.LAST) == name:
            write_line(self.LAST, new)
        if name == self.current:
            self.use(new)

    def delete(self, name):
        """Deletes only the files of its picks, so a directory with other files stays. Returns what to say."""
        for file in [*(setting.file for setting in SETTINGS.values()), ".last-used"]:  # the last of earlier versions
            try:
                os.unlink(f"{self.path(name)}/{file}")
            except FileNotFoundError:
                pass
        try:
            os.rmdir(self.path(name))
        except OSError:
            return f"{tilde(self.path(name))} has other files: delete it by hand"
        return f'deleted the profile "{name}"'
