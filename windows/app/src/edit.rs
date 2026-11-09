//! Classic Win32 edit controls (Notepad and many dialogs) through their
//! window messages, for when UI Automation offers no text pattern. Edit
//! controls index text in UTF-16 units with "\r\n" line breaks, the same as
//! the text they return.

use grammar_core::suggestion::Rect;
use windows::Win32::Foundation::{HWND, LPARAM, POINT, RECT, SIZE, WPARAM};
use windows::Win32::Graphics::Gdi::{
    ClientToScreen, GetDC, GetTextExtentPoint32W, GetTextMetricsW, ReleaseDC, SelectObject, HFONT, HGDIOBJ, TEXTMETRICW,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetClientRect, SendMessageTimeoutW, SMTO_ABORTIFHUNG, WM_GETFONT, WM_GETTEXT, WM_GETTEXTLENGTH, WM_SETTEXT,
};

const EM_GETSEL: u32 = 0x00B0;
const EM_SETSEL: u32 = 0x00B1;
const EM_POSFROMCHAR: u32 = 0x00D6;

pub struct EditControl {
    window: HWND,
}

impl EditControl {
    pub fn new(window: HWND) -> Self {
        EditControl { window }
    }

    fn send(&self, message: u32, wparam: usize, lparam: isize) -> Option<usize> {
        let mut result = 0usize;
        let sent = unsafe {
            SendMessageTimeoutW(
                self.window,
                message,
                WPARAM(wparam),
                LPARAM(lparam),
                SMTO_ABORTIFHUNG,
                1_000,
                Some(&mut result),
            )
        };
        (sent.0 != 0).then_some(result)
    }

    /// At most `limit` + 1 units, so longer text is seen as too long.
    pub fn text(&self, limit: usize) -> Option<String> {
        let length = self.send(WM_GETTEXTLENGTH, 0, 0)?.min(limit + 1);
        let mut buffer = vec![0u16; length + 1];
        let copied = self.send(WM_GETTEXT, buffer.len(), buffer.as_mut_ptr() as isize)?;
        Some(String::from_utf16_lossy(&buffer[..copied.min(length)]))
    }

    /// The selection as (start, end), from the packed reply that works across
    /// processes.
    pub fn selection(&self) -> Option<(i64, i64)> {
        let packed = self.send(EM_GETSEL, 0, 0)?;
        Some(((packed & 0xFFFF) as i64, ((packed >> 16) & 0xFFFF) as i64))
    }

    pub fn select(&self, start: i64, end: i64) -> bool {
        self.send(EM_SETSEL, start as usize, end as isize).is_some() && self.selection() == Some((start, end))
    }

    pub fn set_text(&self, text: &str) -> bool {
        let wide: Vec<u16> = text.encode_utf16().chain(Some(0)).collect();
        self.send(WM_SETTEXT, 0, wide.as_ptr() as isize) == Some(1)
    }

    fn position(&self, index: i64) -> Option<(i32, i32)> {
        let packed = self.send(EM_POSFROMCHAR, index as usize, 0)?;
        if packed == usize::MAX || packed as u32 == u32::MAX {
            return None;
        }
        Some(((packed & 0xFFFF) as u16 as i16 as i32, ((packed >> 16) & 0xFFFF) as u16 as i16 as i32))
    }

    /// Screen bounds of `text[start..start+length]` on its first line.
    pub fn bounds(&self, text: &str, start: i64, length: i64) -> Option<Rect> {
        let units: Vec<u16> = text.encode_utf16().collect();
        let (begin, end) = (usize::try_from(start).ok()?, usize::try_from(start + length).ok()?);
        let line_end = units[begin..end.min(units.len())]
            .iter()
            .position(|&u| u == '\r' as u16 || u == '\n' as u16)
            .map_or(end, |offset| begin + offset);
        let (x, y) = self.position(start)?;
        unsafe {
            let font = HFONT(self.send(WM_GETFONT, 0, 0).unwrap_or(0) as *mut _);
            let dc = GetDC(Some(self.window));
            let previous = (!font.is_invalid()).then(|| SelectObject(dc, HGDIOBJ(font.0)));
            let mut metrics = TEXTMETRICW::default();
            let _ = GetTextMetricsW(dc, &mut metrics);
            let mut size = SIZE::default();
            let _ = GetTextExtentPoint32W(dc, &units[begin..line_end.max(begin)], &mut size);
            if let Some(previous) = previous {
                SelectObject(dc, previous);
            }
            ReleaseDC(Some(self.window), dc);

            let mut client = RECT::default();
            let _ = GetClientRect(self.window, &mut client);
            if y < client.top || y >= client.bottom || x >= client.right || x + size.cx <= client.left {
                return None;
            }
            let mut origin = POINT { x, y };
            let _ = ClientToScreen(self.window, &mut origin);
            Some(Rect {
                x: origin.x as f64,
                y: origin.y as f64,
                width: size.cx.max(1) as f64,
                height: metrics.tmHeight.max(1) as f64,
            })
        }
    }
}
