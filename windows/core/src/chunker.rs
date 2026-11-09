use unicode_segmentation::UnicodeSegmentation;

use crate::text::utf16_len;

pub const TARGET_LENGTH: usize = 400;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Chunk {
    pub text: String,
    /// UTF-16 offset of the chunk within the full text.
    pub offset: usize,
}

/// Splits text into groups of whole sentences that never cross a line
/// break, so an edit re-checks only the chunk it touched.
pub fn chunks(text: &str) -> Vec<Chunk> {
    // (UTF-16 start, UTF-16 length, byte start, byte end)
    let mut ranges: Vec<(usize, usize, usize, usize)> = Vec::new();
    for (paragraph_start, paragraph) in paragraphs(text) {
        let mut pending: Option<(usize, usize, usize, usize)> = None;
        for (sentence_start, sentence) in paragraph.split_sentence_bound_indices() {
            let byte = paragraph_start + sentence_start;
            let unit = utf16_len(&text[..byte]);
            let length = utf16_len(sentence);
            let sentence = (unit, length, byte, byte + sentence.len());
            pending = Some(match pending {
                Some(current) if current.1 + length > TARGET_LENGTH => {
                    ranges.push(current);
                    sentence
                }
                Some(current) => (current.0, current.1 + length, current.2, sentence.3),
                None => sentence,
            });
        }
        ranges.extend(pending);
    }
    ranges
        .into_iter()
        .filter_map(|(unit, _, start, end)| {
            let chunk = &text[start..end];
            let trimmed = chunk.trim();
            if utf16_len(trimmed) < 3 {
                return None;
            }
            let leading = utf16_len(&chunk[..chunk.len() - chunk.trim_start().len()]);
            Some(Chunk { text: trimmed.to_owned(), offset: unit + leading })
        })
        .collect()
}

/// Paragraphs with their terminators, by byte offset.
fn paragraphs(text: &str) -> Vec<(usize, &str)> {
    let mut result = Vec::new();
    let mut start = 0;
    let mut characters = text.char_indices().peekable();
    while let Some((index, character)) = characters.next() {
        if matches!(character, '\n' | '\r' | '\u{2029}' | '\u{85}') {
            let mut end = index + character.len_utf8();
            if character == '\r' && characters.peek().map(|&(_, next)| next) == Some('\n') {
                characters.next();
                end += 1;
            }
            result.push((start, &text[start..end]));
            start = end;
        }
    }
    if start < text.len() {
        result.push((start, &text[start..]));
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::text::slice;

    #[test]
    fn chunks_sentences_without_crossing_lines() {
        let long = "This sentence is filler text. ".repeat(20);
        let text = format!("Teh cat sat. It was happy.\r\n\r\n{long}");
        let chunks = chunks(&text);
        assert_eq!(chunks[0], Chunk { text: "Teh cat sat. It was happy.".into(), offset: 0 });
        assert!(chunks[1..].iter().all(|c| utf16_len(&c.text) <= TARGET_LENGTH));
        assert!(chunks.len() >= 3);
        for chunk in &chunks {
            assert_eq!(slice(&text, chunk.offset, utf16_len(&chunk.text)), Some(chunk.text.as_str()));
        }
    }
}
