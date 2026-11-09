//! Underlines and the suggestion card, on the UI thread. Neither window ever
//! activates, so the target application keeps keyboard focus; the pointer is
//! watched with a low-level hook that never consumes events, so clicks still
//! place the caret in the field.

use std::sync::atomic::{AtomicIsize, Ordering};
use std::time::{Duration, Instant};

use std::sync::Arc;

use grammar_core::state::{self, StateFile};
use grammar_core::suggestion::{Rect, Suggestion};
use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::{COLORREF, HWND, LPARAM, LRESULT, POINT, RECT, SIZE, WPARAM};
use windows::Win32::Graphics::Dwm::{DwmSetWindowAttribute, DWMWA_WINDOW_CORNER_PREFERENCE, DWMWCP_ROUND};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};
use windows::Win32::UI::WindowsAndMessaging::*;

/// Posted to the app window by the mouse hook: pointer position in lparam.
pub const WM_APP_POINTER_MOVED: u32 = WM_APP + 10;
pub const WM_APP_POINTER_DOWN: u32 = WM_APP + 11;

const HOVER_TIMER: usize = 1;
const HOVER_CLOSE_TIMER: usize = 2;
const HOVER_DELAY_MS: u32 = 1_000;
const HOVER_CLOSE_DELAY: Duration = Duration::from_millis(600);

const RED: u32 = 0xD93025;
const YELLOW: u32 = 0xF2B600;
const ORANGE: u32 = 0xE37400;
const ACCENT: u32 = 0x0067C0;

static NOTIFY_WINDOW: AtomicIsize = AtomicIsize::new(0);

pub enum CardAction {
    Accept(String),
    Dismiss(String),
    Settings,
}

struct Hotspot {
    suggestion: Suggestion,
    /// The word and its underline.
    frame: Rect,
    underline: Rect,
}

pub struct Overlay {
    owner: HWND,
    underline_window: HWND,
    card_window: HWND,
    hotspots: Vec<Hotspot>,
    drawn: Vec<(String, (i64, i64, i64, i64))>,
    hook: Option<HHOOK>,
    hovered: Option<String>,
    card: Option<Card>,
    pointer_left_card: Option<Instant>,
    /// Receives the card's button frames during system tests.
    state_file: Option<Arc<StateFile>>,
}

struct Card {
    suggestion: Suggestion,
    by_hover: bool,
    scale: f64,
    size: (i32, i32),
    accept: RECT,
    dismiss: RECT,
    gear: RECT,
    pressed: Option<u8>,
}

fn color(rgb: u32) -> COLORREF {
    COLORREF(((rgb & 0xFF) << 16) | (rgb & 0xFF00) | ((rgb >> 16) & 0xFF))
}

fn scale_at(x: i32, y: i32) -> f64 {
    unsafe {
        let monitor = MonitorFromPoint(POINT { x, y }, MONITOR_DEFAULTTONEAREST);
        let (mut dpi_x, mut dpi_y) = (96u32, 96u32);
        let _ = GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dpi_x, &mut dpi_y);
        dpi_x as f64 / 96.0
    }
}

fn work_area(rect: &RECT) -> RECT {
    unsafe {
        let monitor = MonitorFromRect(rect, MONITOR_DEFAULTTONEAREST);
        let mut info = MONITORINFO { cbSize: std::mem::size_of::<MONITORINFO>() as u32, ..Default::default() };
        let _ = GetMonitorInfoW(monitor, &mut info);
        info.rcWork
    }
}

impl Overlay {
    pub fn new(owner: HWND, state_file: Option<Arc<StateFile>>) -> Self {
        NOTIFY_WINDOW.store(owner.0 as isize, Ordering::SeqCst);
        unsafe {
            let instance = GetModuleHandleW(None).unwrap_or_default().into();
            let underline_class = WNDCLASSW {
                lpfnWndProc: Some(default_procedure),
                hInstance: instance,
                lpszClassName: w!("GrammarCheckerUnderlines"),
                ..Default::default()
            };
            RegisterClassW(&underline_class);
            let card_class = WNDCLASSW {
                style: CS_DROPSHADOW,
                lpfnWndProc: Some(card_procedure),
                hInstance: instance,
                hCursor: LoadCursorW(None, IDC_ARROW).unwrap_or_default(),
                lpszClassName: w!("GrammarCheckerCard"),
                ..Default::default()
            };
            RegisterClassW(&card_class);
            let underline_window = CreateWindowExW(
                WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
                w!("GrammarCheckerUnderlines"),
                w!("GrammarChecker underlines"),
                WS_POPUP,
                0,
                0,
                1,
                1,
                None,
                None,
                Some(instance),
                None,
            )
            .unwrap_or_default();
            let card_window = CreateWindowExW(
                WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
                w!("GrammarCheckerCard"),
                w!("GrammarChecker suggestion"),
                WS_POPUP,
                0,
                0,
                1,
                1,
                None,
                None,
                Some(instance),
                None,
            )
            .unwrap_or_default();
            let round = DWMWCP_ROUND;
            let _ = DwmSetWindowAttribute(
                card_window,
                DWMWA_WINDOW_CORNER_PREFERENCE,
                &round as *const _ as *const _,
                std::mem::size_of_val(&round) as u32,
            );
            Overlay {
                owner,
                underline_window,
                card_window,
                hotspots: Vec::new(),
                drawn: Vec::new(),
                hook: None,
                hovered: None,
                card: None,
                pointer_left_card: None,
                state_file,
            }
        }
    }

    /// Draws the underlines. The coordinator repeats unchanged updates to
    /// follow scrolling, so an open card stays while its suggestion does.
    pub fn show(&mut self, suggestions: Vec<(Suggestion, Rect)>) {
        let drawn: Vec<_> = suggestions
            .iter()
            .map(|(s, r)| (s.id(), (r.x as i64, r.y as i64, r.width as i64, r.height as i64)))
            .collect();
        if drawn == self.drawn {
            return;
        }
        self.drawn = drawn;
        self.hotspots = suggestions
            .into_iter()
            .map(|(suggestion, word)| {
                let scale = scale_at(word.x as i32, word.y as i32);
                let underline = Rect {
                    x: word.x,
                    y: word.y + word.height - scale.round(),
                    width: word.width.max(4.0),
                    height: (2.0 * scale).round().max(2.0),
                };
                let bottom = (underline.y + underline.height).max(word.y + word.height);
                let frame = Rect { x: word.x, y: word.y, width: underline.width, height: bottom - word.y };
                Hotspot { suggestion, frame, underline }
            })
            .collect();
        self.draw_underlines();
        if let Some(card) = &mut self.card {
            // Edits earlier in the text move the suggestion without changing it.
            let same = |s: &Suggestion| {
                s.source == card.suggestion.source
                    && s.replacement == card.suggestion.replacement
                    && s.category == card.suggestion.category
            };
            match self.hotspots.iter().find(|h| same(&h.suggestion)) {
                Some(hotspot) => card.suggestion = hotspot.suggestion.clone(),
                None => self.close_card(),
            }
        }
        if self.hotspots.is_empty() {
            self.remove_hook();
        } else {
            self.install_hook();
        }
    }

    pub fn clear(&mut self) {
        self.show(Vec::new());
        self.close_card();
    }

    fn draw_underlines(&self) {
        unsafe {
            if self.hotspots.is_empty() {
                let _ = ShowWindow(self.underline_window, SW_HIDE);
                return;
            }
            let left = self.hotspots.iter().map(|h| h.underline.x).fold(f64::MAX, f64::min).floor() as i32;
            let top = self.hotspots.iter().map(|h| h.underline.y).fold(f64::MAX, f64::min).floor() as i32;
            let right = self.hotspots.iter().map(|h| h.underline.x + h.underline.width).fold(f64::MIN, f64::max).ceil() as i32;
            let bottom = self.hotspots.iter().map(|h| h.underline.y + h.underline.height).fold(f64::MIN, f64::max).ceil() as i32;
            let (width, height) = ((right - left).max(1), (bottom - top).max(1));

            let screen = GetDC(None);
            let memory = CreateCompatibleDC(Some(screen));
            let info = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: width,
                    biHeight: -height,
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };
            let mut bits: *mut std::ffi::c_void = std::ptr::null_mut();
            let Ok(bitmap) = CreateDIBSection(Some(memory), &info, DIB_RGB_COLORS, &mut bits, None, 0) else {
                let _ = DeleteDC(memory);
                ReleaseDC(None, screen);
                return;
            };
            let pixels = std::slice::from_raw_parts_mut(bits as *mut u32, (width * height) as usize);
            pixels.fill(0);
            for hotspot in &self.hotspots {
                let rgb = if hotspot.suggestion.category.is_correction() { RED } else { YELLOW };
                let u = &hotspot.underline;
                let (x0, y0) = (u.x.round() as i32 - left, u.y.round() as i32 - top);
                let (x1, y1) = (x0 + u.width.round() as i32, y0 + u.height.round() as i32);
                for y in y0.max(0)..y1.min(height) {
                    for x in x0.max(0)..x1.min(width) {
                        // Softened ends, premultiplied alpha.
                        let edge = (x - x0).min(x1 - 1 - x);
                        let alpha: u32 = if edge == 0 { 0x90 } else { 0xFF };
                        let channel = |shift: u32| ((rgb >> shift) & 0xFF) * alpha / 0xFF;
                        pixels[(y * width + x) as usize] = (alpha << 24) | (channel(16) << 16) | (channel(8) << 8) | channel(0);
                    }
                }
            }
            let previous = SelectObject(memory, bitmap.into());
            let blend = BLENDFUNCTION {
                BlendOp: AC_SRC_OVER as u8,
                BlendFlags: 0,
                SourceConstantAlpha: 255,
                AlphaFormat: AC_SRC_ALPHA as u8,
            };
            let _ = UpdateLayeredWindow(
                self.underline_window,
                Some(screen),
                Some(&POINT { x: left, y: top }),
                Some(&SIZE { cx: width, cy: height }),
                Some(memory),
                Some(&POINT::default()),
                COLORREF(0),
                Some(&blend),
                ULW_ALPHA,
            );
            SelectObject(memory, previous);
            let _ = DeleteObject(bitmap.into());
            let _ = DeleteDC(memory);
            ReleaseDC(None, screen);
            let _ = SetWindowPos(
                self.underline_window,
                Some(HWND_TOPMOST),
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW,
            );
        }
    }

    fn install_hook(&mut self) {
        if self.hook.is_some() {
            return;
        }
        let instance = unsafe { GetModuleHandleW(None) }.unwrap_or_default();
        self.hook = unsafe { SetWindowsHookExW(WH_MOUSE_LL, Some(mouse_hook), Some(instance.into()), 0) }.ok();
    }

    fn remove_hook(&mut self) {
        if let Some(hook) = self.hook.take() {
            let _ = unsafe { UnhookWindowsHookEx(hook) };
        }
        self.hovered = None;
        let _ = unsafe { KillTimer(Some(self.owner), HOVER_TIMER) };
    }

    fn hotspot_at(&self, x: f64, y: f64) -> Option<&Hotspot> {
        self.hotspots.iter().find(|h| {
            Rect { x: h.frame.x - 1.0, y: h.frame.y - 1.0, width: h.frame.width + 2.0, height: h.frame.height + 2.0 }
                .contains(x, y)
        })
    }

    fn over_card(&self, x: i32, y: i32, margin: i32) -> bool {
        if self.card.is_none() {
            return false;
        }
        let mut rect = RECT::default();
        let _ = unsafe { GetWindowRect(self.card_window, &mut rect) };
        x >= rect.left - margin && x < rect.right + margin && y >= rect.top - margin && y < rect.bottom + margin
    }

    pub fn pointer_moved(&mut self, x: i32, y: i32) {
        let hovered = self.hotspot_at(x as f64, y as f64).map(|h| h.suggestion.id());
        if hovered == self.hovered {
            return;
        }
        let _ = unsafe { KillTimer(Some(self.owner), HOVER_TIMER) };
        self.hovered = hovered.clone();
        let open = self.card.as_ref().map(|c| c.suggestion.id());
        if hovered.is_some() && hovered != open {
            unsafe { SetTimer(Some(self.owner), HOVER_TIMER, HOVER_DELAY_MS, None) };
        }
    }

    pub fn pointer_down(&mut self, x: i32, y: i32) {
        if self.over_card(x, y, 0) {
            return;
        }
        if let Some(id) = self.hotspot_at(x as f64, y as f64).map(|h| h.suggestion.id()) {
            let _ = unsafe { KillTimer(Some(self.owner), HOVER_TIMER) };
            self.show_card(&id, false);
        } else {
            self.close_card();
        }
    }

    /// Handles the overlay's timers on the owner window.
    pub fn timer(&mut self, id: usize) {
        match id {
            HOVER_TIMER => {
                let _ = unsafe { KillTimer(Some(self.owner), HOVER_TIMER) };
                if let Some(hovered) = self.hovered.clone() {
                    self.show_card(&hovered, true);
                }
            }
            HOVER_CLOSE_TIMER => self.check_hover_card_pointer(),
            _ => {}
        }
    }

    /// Hover-opened cards close once the pointer has left both the word and
    /// the card for a moment.
    fn check_hover_card_pointer(&mut self) {
        let Some(card) = &self.card else { return };
        if !card.by_hover {
            return;
        }
        let id = card.suggestion.id();
        let mut point = POINT::default();
        let _ = unsafe { GetCursorPos(&mut point) };
        let margin = (8.0 * card.scale) as i32;
        let over_word = self.hotspot_at(point.x as f64, point.y as f64).map(|h| h.suggestion.id()) == Some(id);
        if self.over_card(point.x, point.y, margin) || over_word {
            self.pointer_left_card = None;
        } else if let Some(left) = self.pointer_left_card {
            if left.elapsed() >= HOVER_CLOSE_DELAY {
                self.close_card();
            }
        } else {
            self.pointer_left_card = Some(Instant::now());
        }
    }

    fn show_card(&mut self, id: &str, by_hover: bool) {
        let Some(hotspot) = self.hotspots.iter().find(|h| h.suggestion.id() == id) else { return };
        if let Some(card) = &mut self.card {
            if card.suggestion.id() == id {
                if !by_hover {
                    card.by_hover = false;
                }
                return;
            }
        }
        let anchor = hotspot.underline;
        let scale = scale_at(anchor.x as i32, anchor.y as i32);
        let mut card = Card::layout(hotspot.suggestion.clone(), by_hover, scale, self.card_window);
        let (width, height) = card.size;
        let anchor_rect = RECT {
            left: anchor.x as i32,
            top: anchor.y as i32,
            right: (anchor.x + anchor.width) as i32,
            bottom: (anchor.y + anchor.height) as i32,
        };
        let area = work_area(&anchor_rect);
        let gap = (6.0 * scale) as i32;
        let mut y = anchor_rect.bottom + gap;
        if y + height > area.bottom {
            y = (hotspot.frame.y as i32) - height - gap;
        }
        let x = anchor_rect.left.min(area.right - width - 4).max(area.left + 4);
        card.pressed = None;
        if let Some(file) = &self.state_file {
            let screen = |r: &RECT| Rect {
                x: (x + r.left) as f64,
                y: (y + r.top) as f64,
                width: (r.right - r.left) as f64,
                height: (r.bottom - r.top) as f64,
            };
            file.set_card(Some(state::Card {
                source: card.suggestion.source.clone(),
                accept: screen(&card.accept),
                dismiss: screen(&card.dismiss),
            }));
        }
        self.card = Some(card);
        self.pointer_left_card = None;
        unsafe {
            let _ = SetWindowPos(
                self.card_window,
                Some(HWND_TOPMOST),
                x,
                y,
                width,
                height,
                SWP_NOACTIVATE | SWP_SHOWWINDOW,
            );
            let _ = InvalidateRect(Some(self.card_window), None, true);
            if by_hover {
                SetTimer(Some(self.owner), HOVER_CLOSE_TIMER, 200, None);
            }
        }
    }

    pub fn close_card(&mut self) {
        if self.card.take().is_some() {
            unsafe {
                let _ = KillTimer(Some(self.owner), HOVER_CLOSE_TIMER);
                let _ = ShowWindow(self.card_window, SW_HIDE);
            }
            if let Some(file) = &self.state_file {
                file.set_card(None);
            }
        }
        self.pointer_left_card = None;
    }

    /// The card stops closing on hover while its settings menu is open.
    pub fn pin_card(&mut self) {
        if let Some(card) = &mut self.card {
            card.by_hover = false;
        }
    }

    pub fn gear_screen_point(&self) -> POINT {
        let mut rect = RECT::default();
        let _ = unsafe { GetWindowRect(self.card_window, &mut rect) };
        let gear = self.card.as_ref().map(|c| c.gear).unwrap_or_default();
        POINT { x: rect.left + gear.left, y: rect.top + gear.bottom + 4 }
    }

    pub fn paint_card(&self, hdc: HDC) {
        if let Some(card) = &self.card {
            card.paint(hdc);
        }
    }

    /// A press on the card: returns the action once the button is released
    /// over the same button.
    pub fn card_mouse(&mut self, x: i32, y: i32, down: bool) -> Option<CardAction> {
        let card = self.card.as_mut()?;
        let point = POINT { x, y };
        let inside = |r: &RECT| point.x >= r.left && point.x < r.right && point.y >= r.top && point.y < r.bottom;
        let hit = if inside(&card.accept) {
            Some(0)
        } else if inside(&card.dismiss) {
            Some(1)
        } else if inside(&card.gear) {
            Some(2)
        } else {
            None
        };
        if down {
            card.pressed = hit;
            unsafe {
                let _ = InvalidateRect(Some(self.card_window), None, false);
            }
            return None;
        }
        let pressed = card.pressed.take();
        unsafe {
            let _ = InvalidateRect(Some(self.card_window), None, false);
        }
        if pressed != hit {
            return None;
        }
        let id = card.suggestion.id();
        match hit {
            Some(0) => Some(CardAction::Accept(id)),
            Some(1) => Some(CardAction::Dismiss(id)),
            Some(2) => Some(CardAction::Settings),
            _ => None,
        }
    }
}

impl Drop for Overlay {
    fn drop(&mut self) {
        self.remove_hook();
    }
}

struct Fonts {
    category: HFONT,
    source: HFONT,
    replacement: HFONT,
    rationale: HFONT,
    button: HFONT,
    button_bold: HFONT,
    icon: HFONT,
}

impl Fonts {
    fn new(scale: f64) -> Self {
        let font = |size: f64, weight: i32, strike: bool, face: PCWSTR| unsafe {
            CreateFontW(
                -((size * scale).round() as i32),
                0,
                0,
                0,
                weight,
                0,
                strike as u32,
                0,
                DEFAULT_CHARSET,
                OUT_DEFAULT_PRECIS,
                CLIP_DEFAULT_PRECIS,
                CLEARTYPE_QUALITY,
                0,
                face,
            )
        };
        let ui = w!("Segoe UI");
        Fonts {
            category: font(12.0, 600, false, ui),
            source: font(14.0, 500, true, ui),
            replacement: font(14.0, 600, false, ui),
            rationale: font(12.0, 400, false, ui),
            button: font(13.0, 400, false, ui),
            button_bold: font(13.0, 600, false, ui),
            icon: font(14.0, 400, false, w!("Segoe MDL2 Assets")),
        }
    }
}

impl Drop for Fonts {
    fn drop(&mut self) {
        for font in [self.category, self.source, self.replacement, self.rationale, self.button, self.button_bold, self.icon] {
            let _ = unsafe { DeleteObject(font.into()) };
        }
    }
}

fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().collect()
}

fn measure(hdc: HDC, font: HFONT, text: &str, width: i32) -> (i32, i32) {
    let mut rect = RECT { left: 0, top: 0, right: width, bottom: 0 };
    unsafe {
        SelectObject(hdc, font.into());
        DrawTextW(hdc, &mut wide(text), &mut rect, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
    }
    (rect.right - rect.left, rect.bottom - rect.top)
}

impl Card {
    const WIDTH: f64 = 340.0;
    const PADDING: f64 = 18.0;

    fn px(&self, value: f64) -> i32 {
        (value * self.scale).round() as i32
    }

    fn layout(suggestion: Suggestion, by_hover: bool, scale: f64, window: HWND) -> Card {
        let mut card = Card {
            suggestion,
            by_hover,
            scale,
            size: (0, 0),
            accept: RECT::default(),
            dismiss: RECT::default(),
            gear: RECT::default(),
            pressed: None,
        };
        let hdc = unsafe { GetDC(Some(window)) };
        let fonts = Fonts::new(scale);
        let (padding, width) = (card.px(Self::PADDING), card.px(Self::WIDTH));
        let text_width = width - 2 * padding;
        let mut y = padding + card.px(18.0) + card.px(10.0);
        y += card.change_height(hdc, &fonts, text_width) + card.px(6.0);
        if !card.suggestion.rationale.is_empty() {
            y += measure(hdc, fonts.rationale, &card.suggestion.rationale, text_width).1;
        }
        y += card.px(16.0);
        let button_height = card.px(28.0);
        let button_width = |font: HFONT, title: &str| measure(hdc, font, title, 10_000).0.max(0) + card.px(28.0);
        let accept_width = button_width(fonts.button_bold, "Accept").max(card.px(76.0));
        let dismiss_width = button_width(fonts.button, "Dismiss").max(card.px(76.0));
        let right = width - padding;
        card.accept = RECT { left: right - accept_width, top: y, right, bottom: y + button_height };
        let dismiss_right = card.accept.left - card.px(8.0);
        card.dismiss = RECT { left: dismiss_right - dismiss_width, top: y, right: dismiss_right, bottom: y + button_height };
        let gear_size = card.px(22.0);
        card.gear = RECT { left: right - gear_size, top: padding - card.px(3.0), right, bottom: padding - card.px(3.0) + gear_size };
        card.size = (width, y + button_height + padding);
        unsafe { ReleaseDC(Some(window), hdc) };
        card
    }

    /// The source struck through, then the replacement; on one line when it
    /// fits.
    fn change_parts(&self) -> (String, String) {
        let source = if self.suggestion.source.trim().is_empty() { "(space)".to_owned() } else { self.suggestion.source.trim().to_owned() };
        let replacement =
            if self.suggestion.replacement.trim().is_empty() { "(remove)".to_owned() } else { self.suggestion.replacement.trim().to_owned() };
        (source, replacement)
    }

    fn change_height(&self, hdc: HDC, fonts: &Fonts, text_width: i32) -> i32 {
        let (source, replacement) = self.change_parts();
        let (source_width, source_height) = measure(hdc, fonts.source, &source, text_width);
        let (arrow_width, _) = measure(hdc, fonts.source, "  →  ", text_width);
        let (replacement_width, replacement_height) = measure(hdc, fonts.replacement, &replacement, text_width);
        if source_width + arrow_width + replacement_width <= text_width {
            source_height.max(replacement_height)
        } else {
            source_height + measure(hdc, fonts.replacement, &format!("→  {replacement}"), text_width).1
        }
    }

    fn paint(&self, target: HDC) {
        unsafe {
            let (width, height) = self.size;
            let hdc = CreateCompatibleDC(Some(target));
            let bitmap = CreateCompatibleBitmap(target, width, height);
            let previous = SelectObject(hdc, bitmap.into());
            let fonts = Fonts::new(self.scale);
            let fill = |rect: RECT, rgb: u32, radius: i32| {
                let brush = CreateSolidBrush(color(rgb));
                let old_brush = SelectObject(hdc, brush.into());
                let old_pen = SelectObject(hdc, GetStockObject(NULL_PEN));
                let _ = RoundRect(hdc, rect.left, rect.top, rect.right + 1, rect.bottom + 1, radius, radius);
                SelectObject(hdc, old_pen);
                SelectObject(hdc, old_brush);
                let _ = DeleteObject(brush.into());
            };
            let text = |font: HFONT, rgb: u32, value: &str, rect: RECT, flags: DRAW_TEXT_FORMAT| {
                SelectObject(hdc, font.into());
                SetTextColor(hdc, color(rgb));
                let mut rect = rect;
                DrawTextW(hdc, &mut wide(value), &mut rect, flags | DT_NOPREFIX);
            };
            fill(RECT { left: -1, top: -1, right: width, bottom: height }, 0xFFFFFF, 0);
            SetBkMode(hdc, TRANSPARENT);

            let correction = self.suggestion.category.is_correction();
            let tint = if correction { RED } else { ORANGE };
            let (padding, text_width) = (self.px(Self::PADDING), self.px(Self::WIDTH - 2.0 * Self::PADDING));
            let header_height = self.px(18.0);
            let dot = self.px(8.0);
            let dot_top = padding + (header_height - dot) / 2;
            fill(RECT { left: padding, top: dot_top, right: padding + dot, bottom: dot_top + dot }, tint, dot);
            let header = RECT { left: padding + dot + self.px(6.0), top: padding, right: padding + text_width, bottom: padding + header_height };
            text(fonts.category, tint, self.suggestion.category.title(), header, DT_SINGLELINE | DT_VCENTER | DT_LEFT);
            text(fonts.icon, 0x6B6B6B, "\u{E713}", self.gear, DT_SINGLELINE | DT_VCENTER | DT_CENTER);

            let mut y = padding + header_height + self.px(10.0);
            let (source, replacement) = self.change_parts();
            let (source_width, source_height) = measure(hdc, fonts.source, &source, text_width);
            let (arrow_width, _) = measure(hdc, fonts.source, "  →  ", text_width);
            let (replacement_width, _) = measure(hdc, fonts.replacement, &replacement, text_width);
            let line = |left: i32, top: i32| RECT { left, top, right: padding + text_width, bottom: top + self.px(400.0) };
            text(fonts.source, 0x6B6B6B, &source, line(padding, y), DT_WORDBREAK);
            if source_width + arrow_width + replacement_width <= text_width {
                text(fonts.rationale, 0x9B9B9B, "  →  ", line(padding + source_width, y + self.px(1.0)), DT_SINGLELINE);
                text(fonts.replacement, 0x1A1A1A, &replacement, line(padding + source_width + arrow_width, y), DT_SINGLELINE);
                y += self.change_height(hdc, &fonts, text_width);
            } else {
                y += source_height;
                text(fonts.replacement, 0x1A1A1A, &format!("→  {replacement}"), line(padding, y), DT_WORDBREAK);
                y += measure(hdc, fonts.replacement, &format!("→  {replacement}"), text_width).1;
            }
            y += self.px(6.0);
            if !self.suggestion.rationale.is_empty() {
                text(fonts.rationale, 0x6B6B6B, &self.suggestion.rationale, line(padding, y), DT_WORDBREAK);
            }

            let radius = self.px(14.0);
            let accent = if self.pressed == Some(0) { 0x00539C } else { ACCENT };
            let neutral = if self.pressed == Some(1) { 0xDADADA } else { 0xEDEDED };
            fill(self.dismiss, neutral, radius);
            fill(self.accept, accent, radius);
            let center = DT_SINGLELINE | DT_VCENTER | DT_CENTER;
            text(fonts.button, 0x1A1A1A, "Dismiss", self.dismiss, center);
            text(fonts.button_bold, 0xFFFFFF, "Accept", self.accept, center);

            let _ = BitBlt(target, 0, 0, width, height, Some(hdc), 0, 0, SRCCOPY);
            SelectObject(hdc, previous);
            let _ = DeleteObject(bitmap.into());
            let _ = DeleteDC(hdc);
        }
    }
}

unsafe extern "system" fn mouse_hook(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code >= 0 {
        let info = &*(lparam.0 as *const MSLLHOOKSTRUCT);
        let message = match wparam.0 as u32 {
            WM_MOUSEMOVE => Some(WM_APP_POINTER_MOVED),
            WM_LBUTTONDOWN => Some(WM_APP_POINTER_DOWN),
            _ => None,
        };
        if let Some(message) = message {
            let packed = ((info.pt.y as u16 as u32) << 16 | info.pt.x as u16 as u32) as isize;
            let owner = HWND(NOTIFY_WINDOW.load(Ordering::SeqCst) as *mut _);
            let _ = PostMessageW(Some(owner), message, WPARAM(0), LPARAM(packed));
        }
    }
    CallNextHookEx(None, code, wparam, lparam)
}

pub fn unpack_point(lparam: LPARAM) -> (i32, i32) {
    let value = lparam.0 as u32;
    ((value & 0xFFFF) as u16 as i16 as i32, (value >> 16) as u16 as i16 as i32)
}

unsafe extern "system" fn default_procedure(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    DefWindowProcW(window, message, wparam, lparam)
}

/// Forwards the card's messages to the app window, which owns the overlay.
unsafe extern "system" fn card_procedure(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    match message {
        WM_MOUSEACTIVATE => LRESULT(MA_NOACTIVATE as isize),
        WM_PAINT | WM_LBUTTONDOWN | WM_LBUTTONUP | WM_SETCURSOR => {
            let owner = HWND(NOTIFY_WINDOW.load(Ordering::SeqCst) as *mut _);
            crate::app::card_message(owner, window, message, wparam, lparam)
        }
        WM_ERASEBKGND => LRESULT(1),
        _ => DefWindowProcW(window, message, wparam, lparam),
    }
}
