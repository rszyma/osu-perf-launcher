"""The one screen of the launcher: its rows, and what the keys do. Each group of settings opens below its row,
one at a time, and so do the choices of a setting."""

import os
import re

import system
from build import Estimates
from common import (
    DIM, DOCTOR, DOT, GRAY, HOME, RESET, STATE, YELLOW, capitalized, output_of, read_line, tilde, write_line,
)  # fmt: skip
from menu import Row
from settings import DEFAULT_PERIOD_MS, PAGES, SETTINGS, about_text, page_settings, summary_line, summary_of_changes

CHANGED = f" {YELLOW}●{RESET}"
RAIL = f"\x1b[38;5;240m│{RESET} "  # the line along an open group
SELECTED = "◉ "
OTHER = f"{GRAY}○{RESET} "
ASKS = f"{GRAY}·{RESET} "  # the mark of a choice which asks for a value, in place of the radio button
PROFILE = "profile"
TYPED = "<typed>"


def choice(value):
    """The key of the row of a choice."""
    return f"choice:{value}"


def mark(value, current):
    return ASKS if value.startswith("<") else SELECTED if value == current else OTHER


class Screen:
    def __init__(self, terminal, profiles, picks):
        self.terminal, self.profiles, self.picks = terminal, profiles, picks
        self.estimates = Estimates()
        self.live_view = False
        self.at = "launch"  # the key of the row with the cursor
        self.status = ""  # shows once, below the title
        self.page = ""  # the open group
        self.open = ""  # the setting whose choices show below its row, or PROFILE
        self.open_choices = []
        self.typed = ""  # into the open list: a number, or the name of a profile
        self.naming = ""  # what the typed name is for: <new>, <copy>, a profile to rename, or nothing
        self.notes = {}  # what tells the profiles apart, while their list is open

    def run(self):
        """Shows the screen until the user picks Launch: fails on Ctrl+Q. The cursor starts on Launch, so Enter
        builds and starts osu with the remembered picks."""
        self.terminal.take()
        first = True
        while True:
            # Another setting can make the one with the open list unused.
            if self.open and self.open != PROFILE and not self.picks.applies(self.open):
                self.open = ""
            rows = self.rows()
            # The header keeps its height, so the rows do not move.
            header = ["osu-perf", self.status.replace("\n", "; ")]
            self.status = ""
            typing = ""
            if self.naming:
                typing = "[A-Za-z0-9._-]"
            elif self.open and self.open != PROFILE and SETTINGS[self.open].range:
                typing = "[0-9]"
            # Keys pressed before the first frame, such as Enter while nix still downloads the launcher, would
            # start osu before anyone sees the menu.
            if first:
                self.terminal.drop_keys()
                first = False
            action, self.at = self.terminal.menu(
                self.hint(typing), header, self.at, rows, typing=typing, poll=self.estimates.poll
            )
            if action == "quit":
                self.terminal.erase()
                return False
            if self.handle(action):
                self.terminal.erase()
                return True

    # --- the rows -----------------------------------------------------------------

    def hint(self, typing):
        if self.naming:
            hint = f"type a name • enter {'make it' if self.naming.startswith('<') else 'rename'} • esc cancel"
        elif self.open == PROFILE:
            hint = "↑↓ move • enter pick • r rename • del delete • esc close"
        elif self.open:
            hint = f"↑↓ move • enter pick{' • 0-9 type a number' if typing else ''} • esc close"
        elif self.page:
            hint = "↑↓ move • ←→ change • enter open • esc close"
        else:
            hint = "↑↓ move • enter open"
        return f"{hint}{' • u undo' if self.picks.changed() else ''} • ctrl+q quit"

    def rows(self):
        # Launch comes first, so that an open group does not move it.
        rows = [
            Row(f"{'Launch':<25} {self.estimates.for_launch(self.picks)}", "launch", "Starts osu."),
            Row("Launch with live view", "launch_live", "Starts osu, and shows here what makes it stutter."),
            Row("Doctor", "doctor", "Checks the settings of the system and a running osu."),
            Row(""),
        ]
        # The heading of the settings: they are the ones of the profile.
        label = f"{'Profile':<25} {self.profiles.current}"
        about = "Each profile keeps its own settings. Enter lists them, to switch, or to make or delete one."
        if self.picks.changed():
            label += f" {CHANGED}{GRAY} changed since last launch{RESET}"
            about += " u undoes all changes."
        rows.append(Row(label, PROFILE, about))
        if self.open == PROFILE:
            rows += self.profile_rows()
        else:
            self.notes = {}
        rows.append(Row(""))
        for page in PAGES:
            rows += self.page_rows(page)
        keys = os.environ.get("OSU_PERF_LAUNCHER_KEYS")
        if keys:
            rows += [Row(""), Row(f"{GRAY}{keys}{RESET}")]
        return rows

    def page_rows(self, page):
        settings = page_settings(page)
        changed = self.picks.changed([setting.id for setting in settings])
        title = f"{PAGES[page]}{CHANGED if changed else ''}" + " " * (26 - len(PAGES[page]) - (2 if changed else 0))
        key = f"page:{page}"
        if page == self.page:
            rows = [Row(f"{title}{GRAY}▾{RESET}", key, "Enter closes the group.")]
            for setting in settings:
                rows.append(self.setting_row(setting))
                if self.open == setting.id:
                    rows += self.choice_rows(setting)
            return rows
        line, about = title + summary_line(page, self.picks), "Enter shows the settings."
        for setting in settings:
            problem = self.warning(setting)
            # Only what is wrong: the open group also tells what works.
            if "⚠" not in problem:
                continue
            if setting.id == "pacing":
                # The line names several settings.
                problem = problem.replace("⚠ ", "⚠ frame pacing ")
            if setting.id in ("osu", "pacing"):
                line += f"  {problem}"
            else:
                # The text is long, and shows below while the cursor is here.
                line += f"  {YELLOW}⚠{RESET}"
                about += f"\n{problem}"
            break
        return [Row(line, key, about)]

    def warning(self, setting):
        return setting.warning(self.picks) if self.picks.applies(setting.id) else ""

    def setting_row(self, setting):
        picks, id = self.picks, setting.id
        title, text = f"{RAIL}{setting.row:<23} ", about_text(setting)
        unused = setting.unused_because(picks)
        # Rows which the other picks make unused stay, greyed out, so rows do not come and go. They have no value
        # to show.
        if unused:
            value = "—"
            if id == "periods" and picks.applies("period"):
                # osu asks for 10 ms, and BASS makes it at least two periods.
                value = f"{2 * DEFAULT_PERIOD_MS} ms · osu default"
            label = f"{title}{value}".replace(RESET, RESET + DIM)
            about = f"{capitalized(unused)}\n\n{GRAY}{text}\n\n{setting.explain(picks)}"
            return Row(f"{DIM}{label}{RESET}", id, about)

        value, extra = setting.label(picks[id], picks), ""
        if picks[id] == "unset":
            extra = "osu default"
        elif picks[id] == "locked":
            value = setting.place("locked")  # the usual source needs no name here
        elif hasattr(setting, "place") and not picks[id].startswith("ref:"):
            extra = setting.place(picks[id])
        elif id == "device" and picks[id] != "skip":
            extra = setting.fact(picks[id], picks) if "⚠" not in setting.fact(picks[id], picks) else ""
        label = f"{title}{picks.color(id)}{value}{RESET}"
        if extra:
            label += f"{DOT}{extra}{RESET}"
        if picks[id] != picks.saved[id]:
            label += CHANGED
        problem = self.warning(setting)
        if setting.warns_in_row:
            label += f"  {problem}" if problem else ""
            problem = setting.solution() if problem and id == "pacing" else ""
        elif "⚠" in problem:
            label += f"  {YELLOW}⚠{RESET}"
        about = f"{text}\n{problem}" if problem else text
        if picks.lock(id):
            about += f"\n\nfixed: {picks.lock(id)}"
        return Row(label, id, f"{about}\n\n{GRAY}{setting.explain(picks)}")

    def choice_rows(self, setting):
        picks, rows = self.picks, []
        names = [
            (f"{self.typed}▏" if self.typed else "other") if value == TYPED else setting.name(value, picks)
            for value in self.open_choices
        ]
        width = max(map(len, names))
        for value, name in zip(self.open_choices, names):
            if value == TYPED:
                fact = f"type a number, {setting.range.replace('..', ' to ')}"
                valid = setting.valid(self.typed)
                about = setting.label(self.typed, picks) if valid else ""
            else:
                fact, about = setting.fact(value, picks), setting.describe(value, picks)
            if setting.estimated and value != "path":
                estimate = self.estimates.text(picks.with_value(setting.id, value), only_osu=True)
                fact = DOT.join(filter(None, [fact, estimate]))
            label = f"{RAIL}{'':22}{mark(value, picks[setting.id])}{name:<{width}}  {GRAY}{fact}{RESET}"
            if setting.help:
                about += ("\n\n" if about else "") + GRAY + setting.help
            rows.append(Row(label, choice(value), about))
        return rows

    def profile_rows(self):
        current, names = self.profiles.current, self.profiles.names()
        # Not for each frame. A renamed profile has none yet.
        if not set(names) <= set(self.notes):
            self.notes = self.notes_of(names)
        rows = [(name, name, self.notes[name]) for name in names]
        rows.append(("<new>", "new…", "starts with the defaults"))
        rows.append(("<copy>", "copy…", f'starts with the settings of "{current}", as shown'))
        # The notes stay in one column while a name is typed.
        width = max(12, *(len(name) for key, name, _ in rows if key != self.naming))
        if self.naming:
            width = max(width, len(self.typed) + 1)
        result = []
        for key, name, note in rows:
            if key == self.naming:
                name = f"{self.typed}▏"
            about = ""
            if key == current:
                about = "The profile in use. r renames it."
            elif not key.startswith("<"):
                about = "Enter switches to it, r renames it, Del deletes it."
            label = f"{name:<{width}}  {GRAY}{note}{RESET}" if note else name
            result.append(Row(f"{'':24}{mark(key, current)}{label}", choice(key), about))
        return result

    def notes_of(self, names):
        """What differs from a new profile. What all profiles have in common is left out, as it does not tell
        them apart."""
        parts = {}
        for name in names:
            picks = self.picks if name == self.profiles.current else self.profiles.load(name, quiet=True)
            parts[name] = summary_of_changes(picks)
        common = set.intersection(*map(set, parts.values()))
        return {name: " · ".join(part for part in parts[name] if part not in common) for name in names}

    # --- the keys -----------------------------------------------------------------

    def handle(self, action):
        """Does what the key is for. Returns whether osu launches."""
        at = self.at
        if action == "esc":
            self.close()
        elif action == "refresh":
            pass
        elif action == "save":
            self.picks.remember()
            self.load()
            self.profiles.remember()
            self.status = f'saved the profile "{self.profiles.current}"'
        elif self.naming and action == "backspace" or self.open and action == "backspace":
            self.type(self.typed[:-1])
        elif len(action) == 1:
            self.type(self.typed[: 39 if self.naming else 5] + action)
        elif action == "undo":
            self.undo()
        elif at.startswith("launch"):
            return action == "enter" and self.launch()
        elif at == "doctor":
            if action == "enter":
                self.terminal.run([DOCTOR])
                self.terminal.run(["true"])
                self.pause("\nPress Enter to go back to the launcher.\n")
        elif at.startswith("page:"):
            page = at.removeprefix("page:")
            if page == self.page and action in ("enter", "left"):
                self.page = self.open = self.naming = ""
            elif action in ("enter", "right"):
                self.page, self.open, self.naming = page, "", ""
        elif at == PROFILE or self.open == PROFILE and at.startswith("choice:"):
            self.handle_profile(action)
        elif at.startswith("choice:"):
            if action == "left" or action == "enter" and self.pick(self.open, at.removeprefix("choice:")):
                self.close()
        # Greyed-out rows keep their value until they apply again; their text says why.
        elif self.picks.applies(at):
            if action == "enter" and self.open == at:
                self.open = ""
            elif action == "enter":
                self.open_list(at)
            elif action in ("left", "right"):
                self.step(at, action)
                # Held down on a slow computer, presses pile up: they all count before the next frame.
                while self.terminal.key_waits():
                    key = self.terminal.read_key()
                    if key != action:
                        self.terminal.next_key = key
                        break
                    self.step(at, action)
        return False

    def pause(self, text):
        self.terminal.write(text)
        while self.terminal.read_key() not in ("enter", "quit"):
            pass

    def launch(self):
        problems = self.picks.problems()
        self.live_view = self.at == "launch_live"
        self.status = "\n".join(problems)
        return not problems

    def close(self):
        """Closes the innermost thing which is open. With nothing open, goes to Launch."""
        if self.naming:
            self.at, self.naming = choice(self.naming), ""
        elif self.open:
            self.at, self.open = self.open, ""
        elif self.page:
            self.at, self.page = f"page:{self.page}", ""
        elif self.at != "launch":
            self.at = "launch"
        else:
            # Esc is easy to press once too often on the way back from a list.
            self.status = "Ctrl+Q quits"

    def type(self, text):
        self.typed = text
        self.at = choice(self.naming or TYPED)

    def undo(self):
        """Sets what the row stands for back to the values of the last launch: a setting, a group, or all."""
        target = self.open if self.at.startswith("choice:") else self.at
        if target.startswith("page:"):
            ids = [setting.id for setting in page_settings(target.removeprefix("page:"))]
        else:
            ids = [target] if target in SETTINGS else list(SETTINGS)
        if self.picks.changed(ids):
            self.picks.undo(ids)
        elif self.picks.changed():
            self.status = "nothing changed here: u on Profile undoes all changes"
        if self.at.startswith("choice:"):
            self.at, self.open = target, ""

    # Settings.

    def locked(self, id):
        if self.picks.lock(id):
            self.status = f"{SETTINGS[id].title}: {self.picks.lock(id)}"
        return bool(self.picks.lock(id))

    def open_list(self, id):
        """Shows the choices of the setting, with the cursor on the current one."""
        setting = SETTINGS[id]
        if setting.switches:
            self.step(id, "right")
        elif not self.locked(id):
            if id == "cardprofile":
                self.picks.card.__dict__.pop("profiles", None)  # PipeWire may have others by now
            self.open, self.typed, self.naming = id, "", ""
            self.open_choices = setting.choices(self.picks) + ([TYPED] if setting.range else [])
            self.at = choice(self.picks[id])
            if setting.estimated:
                for value in self.open_choices:
                    self.estimates.start(self.picks.with_value(id, value), only_osu=True)

    def step(self, id, direction):
        """Sets the setting to the one before or after its value, of the choices which ask for nothing."""
        if self.locked(id):
            return
        setting = SETTINGS[id]
        values = [value for value in setting.choices(self.picks) if not value.startswith("<")]
        index = 0
        if self.picks[id] in values:
            index = values.index(self.picks[id]) + (1 if direction == "right" else -1)
            # Numbers stop at the smallest and the largest one. The others go around.
            if setting.range and index not in range(len(values)):
                return
        self.status = self.picks.set(id, values[index % len(values)]) or self.status

    def pick(self, id, value):
        """Sets the setting to one of its choices, and asks for what it needs. Fails if the old value stays."""
        setting = SETTINGS[id]
        if value == TYPED:
            value = self.typed
            if not setting.valid(value):
                self.status = f"{setting.title}: type a number, {setting.range.replace('..', ' to ')}"
                return False
        elif value == "<cmd>":
            value = self.ask_command(setting)
        elif value == "<ref>":
            value = self.ask_ref(setting)
        elif value in ("<tree>", "<branch>"):
            value = self.ask_clone(setting, value)
        if not value:
            return False
        self.status = self.picks.set(id, value) or self.status
        return True

    def ask_command(self, setting):
        now = self.picks[setting.id]
        header = f"{setting.title}: osu's command goes after it, e.g. mangohud"
        typed = self.terminal.ask(header, "" if now == "none" else now.removeprefix("cmd:"))
        if typed is None:
            return ""
        if not setting.valid(f"cmd:{typed}"):
            self.status = f"{setting.title}: no command typed; pick none to start osu without one"
            return ""
        return f"cmd:{typed}"

    def ask_ref(self, setting):
        now = self.picks[setting.id]
        now = now.removeprefix("ref:") if now.startswith("ref:") else system.original_ref(setting.input)
        header = f"{setting.title}: a flake ref, e.g. github:owner/repo/branch or git+file:///path"
        typed = self.terminal.ask(header, now)
        if typed is None:
            return ""
        if not setting.valid(f"ref:{typed}"):
            self.status = f'"{typed}" is not a flake ref'
            return ""
        return f"ref:{typed}"

    def ask_clone(self, setting, kind):
        """A local clone, or a branch of one. The last typed path is the start value."""
        if not system.has_git():
            self.status = f"{setting.title}: needs git on your system"
            return ""
        file = f"{STATE}/{setting.file}-clone"
        path = self.terminal.ask(f"Path to the {setting.repository} clone", read_line(file) or f"{HOME}/")
        if path is None:
            return ""
        path = os.path.realpath(re.sub("^~", lambda _: HOME, path))
        if not output_of("git", "-C", path, "rev-parse", "--git-dir"):
            self.status = f"{tilde(path)} is not a git clone"
            return ""
        write_line(file, path)
        if kind == "<tree>":
            return f"tree:{path}"
        command = ["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/heads"]
        branches = output_of("git", "-C", path, *command).split()
        if not branches:
            self.status = f"{tilde(path)} has no branches"
            return ""
        # The cursor starts on the current branch, if it is of the same clone.
        at = self.picks[setting.id].removeprefix(f"branch:{path}@")
        action = ""
        while action != "enter":
            action, at = self.terminal.menu(
                "↑↓ move • enter pick • esc back",
                [f"Branch of {tilde(path)}, newest first"],
                at,
                [Row(branch, branch) for branch in branches],
            )
            if action in ("esc", "quit"):
                return ""
        return f"branch:{path}@{at}"

    # Profiles.

    def load(self):
        self.picks = self.profiles.load()

    def handle_profile(self, action):
        current = self.profiles.current
        name = self.at.removeprefix("choice:") if self.at != PROFILE else ""
        if action == "enter" and not name:
            self.at = PROFILE if self.open == PROFILE else choice(current)
            self.open, self.naming = "" if self.open == PROFILE else PROFILE, ""
        elif action in ("left", "right") and not name:
            names = self.profiles.names()
            if len(names) < 2:
                self.status = "there is only one profile: Enter makes more"
            else:
                self.switch(names[(names.index(current) + (1 if action == "right" else -1)) % len(names)])
        elif action == "rename" and not name.startswith("<"):
            self.open, self.naming = PROFILE, name or current
            self.type(self.naming)
        elif action == "left":
            self.at, self.open, self.naming = PROFILE, "", ""
        elif action == "enter" and self.pick_profile(name):
            self.at, self.open, self.naming = PROFILE, "", ""
        elif action == "del" and name == current:
            self.status = "the profile in use stays: switch to another one to delete it"
        elif action == "del" and name and not name.startswith("<"):
            if self.terminal.confirm(f'Delete the profile "{name}" and its settings?'):
                self.status = self.profiles.delete(name)
                self.at = choice(current)

    def switch(self, name):
        """Asks first if picks have changed, as only Launch and Ctrl+S save them."""
        question = f'Drop the changes of the profile "{self.profiles.current}"?'
        if self.picks.changed() and not self.terminal.confirm(question):
            return False
        self.profiles.use(name)
        self.load()
        return True

    def pick_profile(self, name):
        """Enter in the list: switches to the profile, or uses the typed name. Fails if the list stays open."""
        if name != self.naming:
            if not name.startswith("<"):
                return name == self.profiles.current or self.switch(name)
            self.naming, self.typed = name, ""
            return False
        typed = self.typed
        if typed == name:
            self.naming = ""
            return False
        if not self.profiles.NAME.fullmatch(typed):
            self.status = "a name starts with a letter or a digit, then also . _ -"
            return False
        if os.path.exists(self.profiles.path(typed)):
            self.status = f'there is a profile "{typed}" already'
            return False
        if name == "<new>":
            self.profiles.create(typed)
            if not self.switch(typed):
                os.rmdir(self.profiles.path(typed))
                return False
        elif name == "<copy>":
            # The picks as the screen shows them, the changed ones too.
            self.profiles.create(typed)
            self.profiles.use(typed)
            self.picks.directory = self.profiles.path(typed)
            self.picks.remember()
            self.load()
        else:
            # The changes on the screen stay, and so does the list, on the new name.
            self.profiles.rename(name, typed)
            self.picks.directory = self.profiles.path(self.profiles.current)
            self.status = f'renamed the profile "{name}" to "{typed}"'
            self.at, self.naming = choice(typed), ""
            return False
        return True
