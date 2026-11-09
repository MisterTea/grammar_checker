//! The focused field through UI Automation. Every object here stays on the
//! coordinator thread.

use std::cell::RefCell;

use grammar_core::coordinator::{Desktop, Field};
use grammar_core::engine::MAX_TEXT_LENGTH;
use grammar_core::suggestion::Rect;
use grammar_core::text::{slice, utf16_len};
use windows::core::{Interface, Result, BSTR};
use windows::Win32::System::Com::{CoCreateInstance, CLSCTX_INPROC_SERVER, SAFEARRAY};
use windows::Win32::System::Ole::{SafeArrayAccessData, SafeArrayDestroy, SafeArrayGetUBound, SafeArrayUnaccessData};
use windows::Win32::System::Variant::{VARIANT, VT_BOOL};
use windows::Win32::UI::Accessibility::{
    CUIAutomation, CUIAutomation8, IUIAutomation, IUIAutomation2, IUIAutomationElement, IUIAutomationTextPattern,
    IUIAutomationTextPattern2, IUIAutomationTextRange, IUIAutomationValuePattern, TextPatternRangeEndpoint_End,
    TextPatternRangeEndpoint_Start, TextUnit_Character, UIA_DocumentControlTypeId, UIA_EditControlTypeId,
    UIA_IsReadOnlyAttributeId, UIA_TextPattern2Id, UIA_TextPatternId, UIA_ValuePatternId,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYBD_EVENT_FLAGS, KEYEVENTF_KEYUP, KEYEVENTF_UNICODE,
    VIRTUAL_KEY, VK_BACK,
};

use crate::edit::EditControl;
use crate::system::{self, ensure_com};

pub struct UiaDesktop {
    automation: IUIAutomation,
    own_process: u32,
    last_reason: RefCell<String>,
}

impl UiaDesktop {
    pub fn new() -> Result<Self> {
        ensure_com();
        let automation: IUIAutomation = unsafe {
            CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER)
                .or_else(|_| CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER))?
        };
        // An unresponsive application must not stall checking.
        if let Ok(automation2) = automation.cast::<IUIAutomation2>() {
            unsafe {
                let _ = automation2.SetConnectionTimeout(2_000);
                let _ = automation2.SetTransactionTimeout(2_000);
            }
        }
        Ok(UiaDesktop { automation, own_process: std::process::id(), last_reason: RefCell::new(String::new()) })
    }
}

impl Desktop for UiaDesktop {
    type Field = UiaField;

    fn foreground_app(&self) -> Option<String> {
        system::foreground_app().filter(|app| app.process_id != self.own_process).map(|app| app.exe)
    }

    fn focused_field(&self) -> Option<UiaField> {
        let element = match unsafe { self.automation.GetFocusedElement() } {
            Ok(element) => element,
            Err(error) => {
                self.explain(format!("focused element skipped: none ({error})"));
                return None;
            }
        };
        match UiaField::new(&element, self.own_process) {
            Ok(field) => {
                self.explain(format!("focused field: {}", describe(&element)));
                Some(field)
            }
            Err(reason) => {
                self.explain(format!("focused element skipped: {reason} ({})", describe(&element)));
                None
            }
        }
    }
}

impl UiaDesktop {
    /// Logs what the focused element is, once per change.
    fn explain(&self, message: String) {
        let mut last = self.last_reason.borrow_mut();
        if *last != message {
            log::info!("{message}");
            *last = message;
        }
    }
}

fn describe(element: &IUIAutomationElement) -> String {
    unsafe {
        format!(
            "control {}, class {:?}, framework {:?}",
            element.CurrentControlType().map(|c| c.0).unwrap_or(0),
            element.CurrentClassName().map(|s| s.to_string()).unwrap_or_default(),
            element.CurrentFrameworkId().map(|s| s.to_string()).unwrap_or_default(),
        )
    }
}

pub struct UiaField {
    element: IUIAutomationElement,
    text: Option<IUIAutomationTextPattern>,
    /// Classic edit controls without a text pattern.
    edit: Option<EditControl>,
    value: Option<IUIAutomationValuePattern>,
    key: String,
    /// The text most recently read, which positions ranges without another
    /// cross-process read per underline.
    last_text: RefCell<Option<String>>,
}

impl UiaField {
    fn new(element: &IUIAutomationElement, own_process: u32) -> std::result::Result<Self, &'static str> {
        unsafe {
            let process = element.CurrentProcessId().map_err(|_| "no process")? as u32;
            let control = element.CurrentControlType().map_err(|_| "no control type")?;
            if process == own_process {
                return Err("GrammarChecker's own window");
            }
            if control != UIA_EditControlTypeId && control != UIA_DocumentControlTypeId {
                return Err("not an edit or document control");
            }
            if element.CurrentIsPassword().map(|b| b.as_bool()).unwrap_or(false) {
                return Err("password field");
            }
            if !element.CurrentIsEnabled().map(|b| b.as_bool()).unwrap_or(true) {
                return Err("disabled");
            }
            let text: Option<IUIAutomationTextPattern> = element.GetCurrentPatternAs(UIA_TextPatternId).ok();
            let edit = match &text {
                Some(_) => None,
                None => {
                    let window = element.CurrentNativeWindowHandle().unwrap_or_default();
                    let class = element.CurrentClassName().map(|s| s.to_string()).unwrap_or_default();
                    if window.is_invalid() || !class.eq_ignore_ascii_case("Edit") {
                        return Err("no text pattern");
                    }
                    Some(EditControl::new(window))
                }
            };
            let value: Option<IUIAutomationValuePattern> = element.GetCurrentPatternAs(UIA_ValuePatternId).ok();
            // Controls that don't report the attribute are treated as editable.
            let read_only = match (&value, &text) {
                (Some(value), _) => value.CurrentIsReadOnly().map(|b| b.as_bool()).unwrap_or(false),
                (None, Some(text)) => text
                    .DocumentRange()
                    .and_then(|range| range.GetAttributeValue(UIA_IsReadOnlyAttributeId))
                    .ok()
                    .and_then(|value| is_true(&value))
                    .unwrap_or(false),
                (None, None) => false,
            };
            if read_only {
                return Err("read-only");
            }
            let runtime = element.GetRuntimeId().map_err(|_| "no runtime id")?;
            let key = format!("{process}:{:?}", take_array::<i32>(runtime));
            Ok(UiaField { element: element.clone(), text, edit, value, key, last_text: RefCell::new(None) })
        }
    }

    fn document(&self) -> Option<IUIAutomationTextRange> {
        unsafe { self.text.as_ref()?.DocumentRange() }.ok()
    }

    /// The range of a UTF-16 span of the last text read. Character counts in
    /// UI Automation may differ from UTF-16 (line breaks, emoji), so a range
    /// that does not hold the expected text is found by searching instead.
    fn range(&self, start: i64, length: i64) -> Option<IUIAutomationTextRange> {
        let text = self.last_text.borrow().clone().or_else(|| self.text())?;
        let (start, length) = (usize::try_from(start).ok()?, usize::try_from(length).ok()?);
        let expected = slice(&text, start, length)?.to_owned();
        let document = self.document()?;
        unsafe {
            let range = document.Clone().ok()?;
            range.MoveEndpointByRange(TextPatternRangeEndpoint_End, &document, TextPatternRangeEndpoint_Start).ok()?;
            if start > 0 {
                range.Move(TextUnit_Character, start as i32).ok()?;
            }
            if length > 0 {
                range.MoveEndpointByUnit(TextPatternRangeEndpoint_End, TextUnit_Character, length as i32).ok()?;
            }
            if range_text(&range) == expected {
                return Some(range);
            }
            if expected.is_empty() {
                return None;
            }
            // The occurrence of `expected` that begins at `start`.
            let prefix = slice(&text, 0, start)?;
            let mut occurrence = 0;
            let mut from = 0;
            while let Some(found) = prefix.get(from..).and_then(|rest| rest.find(&expected)) {
                occurrence += 1;
                from += found + expected.len().max(1);
            }
            let needle = BSTR::from(expected.as_str());
            let mut found = document.FindText(&needle, false, false).ok()?;
            for _ in 0..occurrence {
                let rest = document.Clone().ok()?;
                rest.MoveEndpointByRange(TextPatternRangeEndpoint_Start, &found, TextPatternRangeEndpoint_End).ok()?;
                found = rest.FindText(&needle, false, false).ok()?;
            }
            (range_text(&found) == expected).then_some(found)
        }
    }

    fn element_bounds(&self) -> Option<Rect> {
        let rect = unsafe { self.element.CurrentBoundingRectangle() }.ok()?;
        Some(Rect {
            x: rect.left as f64,
            y: rect.top as f64,
            width: (rect.right - rect.left) as f64,
            height: (rect.bottom - rect.top) as f64,
        })
    }

    fn selection_text(&self) -> Option<String> {
        unsafe {
            let selection = self.text.as_ref()?.GetSelection().ok()?;
            if selection.Length().ok()? < 1 {
                return None;
            }
            Some(range_text(&selection.GetElement(0).ok()?))
        }
    }

    fn offset_of(&self, range: &IUIAutomationTextRange) -> Option<i64> {
        let document = self.document()?;
        unsafe {
            document.MoveEndpointByRange(TextPatternRangeEndpoint_End, range, TextPatternRangeEndpoint_Start).ok()?;
        }
        Some(utf16_len(&range_text(&document)) as i64)
    }
}

impl Field for UiaField {
    fn key(&self) -> String {
        self.key.clone()
    }

    fn text(&self) -> Option<String> {
        let text = match &self.edit {
            Some(edit) => edit.text(MAX_TEXT_LENGTH)?,
            None => self
                .document()
                .and_then(|document| unsafe { document.GetText(MAX_TEXT_LENGTH as i32 + 1) }.ok())
                .map(|text| text.to_string())
                .filter(|text| !text.is_empty())
                .or_else(|| {
                    self.value.as_ref().and_then(|value| unsafe { value.CurrentValue() }.ok()).map(|v| v.to_string())
                })?,
        };
        *self.last_text.borrow_mut() = Some(text.clone());
        Some(text)
    }

    fn caret(&self) -> Option<i64> {
        if let Some(edit) = &self.edit {
            return edit.selection().map(|(_, end)| end);
        }
        unsafe {
            if let Ok(pattern) = self.element.GetCurrentPatternAs::<IUIAutomationTextPattern2>(UIA_TextPattern2Id) {
                let mut active = Default::default();
                if let Ok(caret) = pattern.GetCaretRange(&mut active) {
                    return self.offset_of(&caret);
                }
            }
            let selection = self.text.as_ref()?.GetSelection().ok()?;
            if selection.Length().ok()? < 1 {
                return None;
            }
            self.offset_of(&selection.GetElement(0).ok()?)
        }
    }

    fn bounds(&self, start: i64, length: i64) -> Option<Rect> {
        if let Some(edit) = &self.edit {
            let text = self.last_text.borrow().clone().or_else(|| self.text())?;
            return edit.bounds(&text, start, length);
        }
        let range = self.range(start, length)?;
        let values = take_array::<f64>(unsafe { range.GetBoundingRectangles() }.ok()?);
        let mut rects = values
            .as_chunks::<4>()
            .0
            .iter()
            .map(|v| Rect { x: v[0], y: v[1], width: v[2], height: v[3] })
            .filter(|r| r.width > 0.0 && r.height > 0.0);
        let first = rects.next()?;
        // Only the first line of a span that wraps.
        let line = rects.filter(|r| (r.y - first.y).abs() < first.height / 2.0).fold(first, |a, b| {
            let (left, right) = (a.x.min(b.x), (a.x + a.width).max(b.x + b.width));
            Rect { x: left, width: right - left, ..a }
        });
        // Text scrolled out of the field is not shown.
        match self.element_bounds() {
            Some(field) if !field.intersects(&line) => None,
            _ => Some(line),
        }
    }

    fn select_and_type(&self, start: i64, length: i64, replacement: &str) -> bool {
        if let Some(edit) = &self.edit {
            return edit.select(start, start + length) && type_text(replacement);
        }
        let Some(range) = self.range(start, length) else { return false };
        let expected = range_text(&range);
        if unsafe { range.Select() }.is_err() || self.selection_text().as_deref() != Some(expected.as_str()) {
            return false;
        }
        type_text(replacement)
    }

    fn set_text(&self, text: &str) -> bool {
        if let Some(value) = &self.value {
            return unsafe { value.SetValue(&BSTR::from(text)) }.is_ok();
        }
        self.edit.as_ref().is_some_and(|edit| edit.set_text(text))
    }

    fn set_caret(&self, offset: i64) {
        if let Some(edit) = &self.edit {
            edit.select(offset, offset);
        } else if let Some(range) = self.range(offset, 0) {
            let _ = unsafe { range.Select() };
        }
    }
}

fn range_text(range: &IUIAutomationTextRange) -> String {
    unsafe { range.GetText(-1) }.map(|text| text.to_string()).unwrap_or_default()
}

/// Types `text` into the foreground window, replacing its selection. An
/// empty replacement deletes the selection.
fn type_text(text: &str) -> bool {
    let key = |vk: VIRTUAL_KEY, scan: u16, flags: KEYBD_EVENT_FLAGS| INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: vk, wScan: scan, dwFlags: flags, time: 0, dwExtraInfo: 0 } },
    };
    let inputs: Vec<INPUT> = if text.is_empty() {
        vec![key(VK_BACK, 0, KEYBD_EVENT_FLAGS(0)), key(VK_BACK, 0, KEYEVENTF_KEYUP)]
    } else {
        text.encode_utf16()
            .flat_map(|unit| {
                [
                    key(VIRTUAL_KEY(0), unit, KEYEVENTF_UNICODE),
                    key(VIRTUAL_KEY(0), unit, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP),
                ]
            })
            .collect()
    };
    let sent = unsafe { SendInput(&inputs, std::mem::size_of::<INPUT>() as i32) };
    sent as usize == inputs.len()
}

/// A boolean text attribute; `None` when mixed or unsupported.
fn is_true(value: &VARIANT) -> Option<bool> {
    unsafe {
        let inner = &value.Anonymous.Anonymous;
        (inner.vt == VT_BOOL).then(|| inner.Anonymous.boolVal.as_bool())
    }
}

/// Copies and destroys a one-dimensional SAFEARRAY.
fn take_array<T: Copy>(array: *mut SAFEARRAY) -> Vec<T> {
    if array.is_null() {
        return Vec::new();
    }
    unsafe {
        let mut result = Vec::new();
        if let Ok(upper) = SafeArrayGetUBound(array, 1) {
            let mut data: *mut std::ffi::c_void = std::ptr::null_mut();
            if SafeArrayAccessData(array, &mut data).is_ok() {
                let count = (upper + 1).max(0) as usize;
                result.extend_from_slice(std::slice::from_raw_parts(data as *const T, count));
                let _ = SafeArrayUnaccessData(array);
            }
        }
        let _ = SafeArrayDestroy(array);
        result
    }
}
