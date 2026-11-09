use crate::suggestion::{Envelope, Suggestion};

/// The edits in a model's `{"edits":[...]}` reply, tolerating a code fence
/// and a reply cut off by the token limit after its last complete edit.
pub fn parse(output: &str) -> Result<Vec<Suggestion>, serde_json::Error> {
    let mut value = output.trim();
    if let Some(rest) = value.strip_prefix("```") {
        value = rest.strip_prefix("json").unwrap_or(rest).trim_start();
        value = value.strip_suffix("```").unwrap_or(value).trim_end();
    }
    match serde_json::from_str::<Envelope>(value) {
        Ok(envelope) => Ok(envelope.edits),
        Err(error) => match truncated_edits_prefix(value) {
            Some(repaired) => Ok(serde_json::from_str::<Envelope>(&repaired)?.edits),
            None => Err(error),
        },
    }
}

/// Closes `{"edits":[...` after its last complete edit object.
pub fn truncated_edits_prefix(text: &str) -> Option<String> {
    let mut depth = 0i32;
    let mut in_string = false;
    let mut escaped = false;
    let mut last_edit_end = None;
    for (index, character) in text.char_indices() {
        if in_string {
            if escaped {
                escaped = false;
            } else if character == '\\' {
                escaped = true;
            } else if character == '"' {
                in_string = false;
            }
        } else if character == '"' {
            in_string = true;
        } else if character == '{' || character == '[' {
            depth += 1;
        } else if character == '}' || character == ']' {
            depth -= 1;
            if character == '}' && depth == 2 {
                last_edit_end = Some(index);
            }
        }
    }
    last_edit_end.map(|end| format!("{}]}}", &text[..=end]))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::suggestion::Category;

    #[test]
    fn parses_fenced_json() {
        let edits = parse(
            "```json\n{\"edits\":[{\"start\":0,\"length\":3,\"source\":\"Teh\",\"replacement\":\"The\",\"category\":\"spelling\",\"confidence\":0.99,\"rationale\":\"Misspelling\"}]}\n```",
        )
        .unwrap();
        assert_eq!(edits.len(), 1);
        assert_eq!(edits[0].category, Category::Spelling);
    }

    #[test]
    fn missing_offsets_are_minus_one() {
        let edits = parse(r#"{"edits":[{"source":"She go","replacement":"She goes","category":"grammar","confidence":0.95}]}"#).unwrap();
        assert_eq!((edits[0].start, edits[0].length), (-1, -1));
    }

    #[test]
    fn keeps_complete_edits_from_a_truncated_response() {
        let edits = parse(
            r#"{"edits":[{"source":"a}","replacement":"b","category":"grammar","confidence":0.95},{"source":"c","replacement":"d","category":"spelling","confidence":0.95},{"source":"e","replac"#,
        )
        .unwrap();
        assert_eq!(edits.iter().map(|e| e.source.as_str()).collect::<Vec<_>>(), ["a}", "c"]);
        assert!(parse(r#"{"edits":[{"source":"e","rep"#).is_err());
        assert!(parse(r#"{"edits":[]}"#).unwrap().is_empty());
    }
}
