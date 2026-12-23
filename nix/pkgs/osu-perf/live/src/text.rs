//! Lines of styled text.

use std::fmt::Write;

/// Each color has a contrast of at least 4.5 on a #242424 background.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Color {
    Good,
    Warn,
    Bad,
    Worst,
    Osu,
    Niri,
    Dim,
    Tip,
}

impl Color {
    fn rgb(self) -> (u8, u8, u8) {
        match self {
            Self::Good => (0x6c, 0xc0, 0x70),
            Self::Warn => (0xe5, 0xd2, 0x7a),
            Self::Bad => (0xf0, 0xa0, 0x50),
            Self::Worst => (0xff, 0x6b, 0x60),
            Self::Osu => (0x6f, 0xb3, 0xe8),
            Self::Niri => (0xc8, 0x95, 0xd8),
            Self::Dim => (0x9a, 0x9a, 0x9a),
            Self::Tip => (0x4e, 0xc9, 0xb0),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Style {
    pub color: Option<Color>,
    pub bold: bool,
    /// A solid block, such as a tab. The text has a space at both ends, for the brackets which it
    /// gets without colors.
    pub block: bool,
}

pub const PLAIN: Style = Style {
    color: None,
    bold: false,
    block: false,
};
pub const BOLD: Style = Style {
    color: None,
    bold: true,
    block: false,
};
pub const BLOCK: Style = Style {
    color: None,
    bold: true,
    block: true,
};
pub const DIM: Style = color(Color::Dim);

pub const fn color(color: Color) -> Style {
    Style {
        color: Some(color),
        bold: false,
        block: false,
    }
}

#[derive(Debug, Clone, Default)]
pub struct Line(Vec<(Style, String)>);

impl Line {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn styled(text: impl Into<String>, style: Style) -> Self {
        Self::new().with(text, style)
    }

    pub fn plain(text: impl Into<String>) -> Self {
        Self::styled(text, PLAIN)
    }

    pub fn push(&mut self, text: impl Into<String>, style: Style) {
        let text = text.into();
        match self.0.last_mut() {
            Some((last, line)) if *last == style => line.push_str(&text),
            _ => self.0.push((style, text)),
        }
    }

    pub fn with(mut self, text: impl Into<String>, style: Style) -> Self {
        self.push(text, style);
        self
    }

    /// Adds spaces up to this column.
    pub fn pad_to(&mut self, column: usize) {
        let width = self.width();
        self.push(" ".repeat(column.saturating_sub(width)), PLAIN);
    }

    pub fn width(&self) -> usize {
        self.0.iter().map(|(_, text)| width(text)).sum()
    }

    /// The line as text for a terminal, without what does not fit in `columns`.
    pub fn render(&self, columns: usize, colors: bool) -> String {
        let mut out = String::new();
        let mut left = columns;
        for (style, text) in &self.0 {
            let mut fitting = String::new();
            for c in text.chars() {
                let width = char_width(c);
                if width > left {
                    left = 0;
                    break;
                }
                left -= width;
                fitting.push(c);
            }
            if !colors && style.block {
                let inner = fitting.trim();
                fitting = format!("[{inner}]");
            }
            if !colors || *style == PLAIN || fitting.trim().is_empty() {
                out.push_str(&fitting);
                continue;
            }
            out.push_str("\x1b[0");
            if style.bold {
                out.push_str(";1");
            }
            if style.block {
                out.push_str(";7");
            }
            if let Some(color) = style.color {
                let (r, g, b) = color.rgb();
                let _ = write!(out, ";38;2;{r};{g};{b}");
            }
            let _ = write!(out, "m{fitting}\x1b[0m");
        }
        out.truncate(out.trim_end().len());
        out
    }
}

pub fn width(text: &str) -> usize {
    text.chars().map(char_width).sum()
}

/// The lines of a text, broken at spaces to fit in `columns`. Longer words are cut.
pub fn wrap(text: &str, columns: usize) -> Vec<String> {
    let columns = columns.max(1);
    let mut lines = Vec::new();
    for paragraph in text.lines() {
        let mut line = String::new();
        for word in paragraph.split(' ') {
            if !line.is_empty() && width(&line) + 1 + width(word) > columns {
                lines.push(std::mem::take(&mut line));
            } else if !line.is_empty() {
                line.push(' ');
            }
            for c in word.chars() {
                if !line.is_empty() && width(&line) + char_width(c) > columns {
                    lines.push(std::mem::take(&mut line));
                }
                line.push(c);
            }
        }
        lines.push(line);
    }
    lines
}

fn char_width(c: char) -> usize {
    // The only wide character of the panel. App names can have others, but they are rare.
    if c == '💡' { 2 } else { 1 }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wraps_at_spaces() {
        assert_eq!(wrap("one two three", 8), ["one two", "three"]);
        assert_eq!(wrap("one\ntwo", 80), ["one", "two"]);
        assert_eq!(wrap("a /sys/devices b", 6), ["a", "/sys/d", "evices", "b"]);
        assert!(wrap("", 8).is_empty());
    }

    #[test]
    fn cuts_lines_at_the_width() {
        let line = Line::plain("ab").with("💡cd", color(Color::Tip));
        assert_eq!(line.width(), 6);
        assert_eq!(line.render(3, false), "ab");
        assert_eq!(line.render(5, false), "ab💡c");
        let tab = Line::styled(" ab ", BLOCK);
        assert_eq!(tab.render(9, false), "[ab]");
        assert_eq!(tab.render(9, true), "\x1b[0;1;7m ab \x1b[0m");
        assert_eq!(line.render(9, true), "ab\x1b[0;38;2;78;201;176m💡cd\x1b[0m");
    }
}
