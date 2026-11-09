//! UTF-16 offsets, the unit every suggestion and UI Automation range uses.

pub fn utf16_len(text: &str) -> usize {
    text.encode_utf16().count()
}

/// The byte index of UTF-16 offset `offset`, if it falls on a character boundary.
pub fn byte_index(text: &str, offset: usize) -> Option<usize> {
    let mut units = 0;
    for (index, character) in text.char_indices() {
        if units == offset {
            return Some(index);
        }
        if units > offset {
            return None;
        }
        units += character.len_utf16();
    }
    (units == offset).then_some(text.len())
}

/// The text in UTF-16 range `start..start + length`.
pub fn slice(text: &str, start: usize, length: usize) -> Option<&str> {
    let begin = byte_index(text, start)?;
    let end = byte_index(text, start + length)?;
    text.get(begin..end)
}

/// `text` with UTF-16 range `start..start + length` replaced.
pub fn replaced(text: &str, start: usize, length: usize, replacement: &str) -> Option<String> {
    let begin = byte_index(text, start)?;
    let end = byte_index(text, start + length)?;
    Some(format!("{}{}{}", &text[..begin], replacement, &text[end..]))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn offsets_count_utf16_units() {
        let text = "🙂 She go";
        assert_eq!(utf16_len(text), 9);
        assert_eq!(slice(text, 3, 3), Some("She"));
        assert_eq!(slice(text, 1, 1), None, "inside a surrogate pair");
        assert_eq!(replaced(text, 7, 2, "goes").as_deref(), Some("🙂 She goes"));
    }
}
