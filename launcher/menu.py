"""A list on the terminal which is moved through with keys, like gum choose, but which also tells left,
right and Del apart (gum has no such keys)."""

import os
import re
import select
import subprocess
import sys
import termios
from dataclasses import dataclass

from common import DIM, GRAY, RESET, have_terminal

PURPLE = "\x1b[38;5;99m"
PINK = "\x1b[38;5;212m"
HEADING = None  # the key of rows which the cursor skips

# What the terminal sends after Esc.
SEQUENCES = {
    "[A": "up", "OA": "up", "[B": "down", "OB": "down", "[C": "right", "OC": "right", "[D": "left", "OD": "left",
    "[H": "home", "OH": "home", "[F": "end", "OF": "end", "[3": "del", "[5": "pgup", "[6": "pgdn",
}  # fmt: skip
KEYS = {"\x11": "quit", "\x13": "save", "\r": "enter", "\n": "enter", "\x7f": "backspace", "\b": "backspace"}
LETTERS = {"k": "up", "j": "down", "h": "left", "l": "right", "u": "undo", "r": "rename"}


@dataclass
class Row:
    label: str
    key: str | None = HEADING
    about: str = ""  # shows below the list while the cursor is on the row


class Terminal:
    def __init__(self):
        self.lines = 0  # of the menu which is on the screen
        self.next_key = ""
        self.before = termios.tcgetattr(0) if have_terminal() else None

    def write(self, text):
        sys.stderr.write(text)
        sys.stderr.flush()

    # Settings of the terminal.

    def take(self):
        """Gives single keys to the menu, also Ctrl+Q and Ctrl+S, which the terminal else keeps for itself."""
        mode = termios.tcgetattr(0)
        mode[0] &= ~termios.IXON
        mode[3] &= ~(termios.ICANON | termios.ECHO)
        termios.tcsetattr(0, termios.TCSADRAIN, mode)

    def give_back(self):
        if self.before:
            termios.tcsetattr(0, termios.TCSADRAIN, self.before)
            self.write("\x1b[?7h\x1b[?25h")  # the cursor and line wrapping, which the menu turns off

    def erase(self):
        """Clears the menu, for other output."""
        self.write((f"\x1b[{self.lines}F\x1b[J" if self.lines else "") + "\x1b[?7h\x1b[?25h")
        self.lines = 0

    def run(self, command, **options):
        """Runs a program in place of the menu."""
        self.erase()
        self.give_back()
        try:
            return subprocess.run(command, check=False, **options)
        finally:
            self.take()

    def confirm(self, question):
        return self.run(["gum", "confirm", question, "--default=false"]).returncode == 0

    def ask(self, header, value):
        """The text which is typed in, or None on Esc."""
        done = self.run(["gum", "input", f"--header={header}", f"--value={value}"], stdout=subprocess.PIPE)
        return done.stdout.decode(errors="replace").removesuffix("\n") if done.returncode == 0 else None

    # Keys.

    def read_byte(self, timeout=None):
        """One character, "" after the timeout, or None when the terminal is gone."""
        if not select.select([0], [], [], timeout)[0]:
            return ""
        try:
            return os.read(0, 1).decode("latin-1") or None
        except OSError:
            return None

    def key_waits(self):
        return bool(select.select([0], [], [], 0)[0])

    def drop_keys(self):
        while self.read_byte(0.05):
            pass

    def read_key(self, timeout=None):
        """The name of the next key, its character, or "" after the timeout."""
        if self.next_key:
            key, self.next_key = self.next_key, ""
            return key
        byte = self.read_byte(timeout)
        if byte is None:
            return "quit"
        if byte != "\x1b":
            return KEYS.get(byte, byte)
        sequence = self.read_byte(0.05) or ""
        if not sequence:
            return "esc"
        sequence += self.read_byte(0.05) or ""
        if sequence in ("[3", "[5", "[6"):
            self.read_byte(0.05)
        return SEQUENCES.get(sequence, "unknown")

    # The menu.

    def menu(self, hint, header, at, rows, typing="", poll=None):
        """Shows the rows, with the cursor on the one with the key AT, until a key does something. Returns what
        and the key of the row: enter, left, right, del, undo, rename, save, esc, quit, or the character for
        keys which match TYPING, and "backspace". With POLL, a function called while no key is pressed, also
        "refresh" once it returns true."""
        columns, height = os.get_terminal_size(2)
        columns, height = columns or 80, height or 24
        cursor = next((i for i, row in enumerate(rows) if row.key == at), 0)
        has_about = any(row.about for row in rows)
        # At least two lines, between empty ones, stay for the text about the row.
        space = max(height - len(header) - 2 - (4 if has_about else 0), 3)
        top, step = 0, 1
        while True:
            while rows[cursor].key is HEADING:
                cursor = (cursor + step) % len(rows)
            top = min(top, cursor)
            # Two rows after the cursor stay in view.
            low = min(cursor + 2, len(rows) - 1) if space >= 8 else cursor
            top = max(top, low - space + 1)
            # A heading above the first row shows when the list is at its top.
            if top == 1 and rows[0].key is HEADING:
                top = 0
            lines = [f"{PURPLE}{line}{RESET}" for line in header]
            for i, row in enumerate(rows[top : top + space], top):
                lines.append(highlighted(row.label) if i == cursor else f"  {row.label}")
            if rows[cursor].about:
                about = wrap(rows[cursor].about, 100 if columns > 104 else columns - 4)
                left = height - len(lines) - 4
                if len(about) > left:
                    about = [*about[: max(left - 1, 0)], f"{RESET}{DIM}… a taller window shows the rest"]
                lines += ["", *(f"  {line}" for line in about)]
                lines[-1] += RESET
            if has_about:
                lines.append("")
            lines.append(f"{DIM}{hint}{RESET}")
            self.draw(lines)

            key = self.read_key(0.2 if poll else None)
            while not key:
                if poll():
                    return "refresh", rows[cursor].key
                key = self.read_key(0.2)
            if typing and (key == "backspace" or re.fullmatch(typing, key)):
                return key, rows[cursor].key
            key = LETTERS.get(key, key)
            if key == "up":
                cursor, step = (cursor - 1) % len(rows), -1
            elif key == "down":
                cursor, step = (cursor + 1) % len(rows), 1
            elif key in ("home", "pgup"):
                cursor, step = 0, 1
            elif key in ("end", "pgdn"):
                cursor, step = len(rows) - 1, -1
            elif key in ("enter", "left", "right", "del", "esc", "quit", "save", "undo", "rename"):
                return key, rows[cursor].key

    def draw(self, lines):
        """Draws a frame over the old one in one go (synchronized output), so it does not flicker. Long lines
        are cut, not wrapped, so each row takes one line."""
        back = f"\x1b[{self.lines}F" if self.lines else ""
        frame = "".join(f"\x1b[2K{line}\n" for line in lines)
        self.write(f"\x1b[?25l\x1b[?7l\x1b[?2026h{back}{frame}\x1b[J\x1b[?2026l")
        self.lines = len(lines)


def highlighted(label):
    """The row with the cursor. Only the first column gets the highlight. Two spaces end it."""
    lead, name, rest = re.fullmatch(r"((?:\x1b\[[0-9;]*m|│| )*)([^ ]*(?: [^ ]+)*)(.*)", label).groups()
    lead = lead.removesuffix(GRAY)
    if lead.endswith("      "):
        # In a list far to the right, the mark is next to the choice.
        start = f"  {lead[:-2]}{PINK}› "
    else:
        start = f"{PINK}›{RESET} {lead}"
    # A row which is not used stays dim.
    dim = DIM if label.startswith(DIM) else ""
    return f"{start}{PINK}{name.replace(RESET, RESET + PINK)}{RESET}{dim}{rest}{RESET}"


def wrap(text, width):
    """The lines of the text, wrapped at words. The lines of a paragraph are joined first. Warnings and list
    items ("- ") start a new line."""

    def plain(text):
        return re.sub(r"\x1b\[[0-9;]*m", "", text)

    lines, out, indent = [], "", ""
    for line in text.split("\n"):
        shown = plain(line)
        if not shown or shown.startswith(("- ", "⚠", "✔", "● ")) or out.endswith(RESET):
            if out:
                lines.append(out)
            if not shown:
                lines.append(line)
            out, indent = "", "  " if shown.startswith("- ") else ""
        for word in line.split():
            if not out:
                out = word
            elif len(plain(out)) + 1 + len(plain(word)) > width:
                lines.append(out)
                out = indent + word
            else:
                out += f" {word}"
    return [*lines, out] if out else lines
