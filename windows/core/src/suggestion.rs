use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Category {
    Spelling,
    Grammar,
    Punctuation,
    Style,
}

impl Category {
    pub fn is_correction(self) -> bool {
        self != Category::Style
    }

    pub fn title(self) -> &'static str {
        match self {
            Category::Spelling => "Spelling",
            Category::Grammar => "Grammar",
            Category::Punctuation => "Punctuation",
            Category::Style => "Style",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Suggestion {
    /// UTF-16 offset, or -1 when the model omitted it and the edit must be
    /// located by its unique source text.
    #[serde(default = "missing_start")]
    pub start: i64,
    #[serde(default = "missing_start")]
    pub length: i64,
    pub source: String,
    pub replacement: String,
    pub category: Category,
    pub confidence: f64,
    #[serde(default)]
    pub rationale: String,
}

fn missing_start() -> i64 {
    -1
}

impl Suggestion {
    pub fn new(
        start: usize,
        source: &str,
        replacement: &str,
        category: Category,
        confidence: f64,
        rationale: &str,
    ) -> Self {
        Suggestion {
            start: start as i64,
            length: crate::text::utf16_len(source) as i64,
            source: source.to_owned(),
            replacement: replacement.to_owned(),
            category,
            confidence,
            rationale: rationale.to_owned(),
        }
    }

    pub fn id(&self) -> String {
        format!(
            "{}:{}:{}:{}:{:?}",
            self.start, self.length, self.source, self.replacement, self.category
        )
    }

    pub fn end(&self) -> i64 {
        self.start + self.length
    }

    pub fn shifted(&self, offset: i64) -> Suggestion {
        Suggestion { start: self.start + offset, ..self.clone() }
    }
}

#[derive(Deserialize)]
pub(crate) struct Envelope {
    pub edits: Vec<Suggestion>,
}

/// Screen rectangle in physical pixels.
#[derive(Clone, Copy, Debug, PartialEq, Default, Serialize)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub fn contains(&self, x: f64, y: f64) -> bool {
        x >= self.x && x <= self.x + self.width && y >= self.y && y <= self.y + self.height
    }

    pub fn intersects(&self, other: &Rect) -> bool {
        self.x < other.x + other.width
            && other.x < self.x + self.width
            && self.y < other.y + other.height
            && other.y < self.y + self.height
    }
}
