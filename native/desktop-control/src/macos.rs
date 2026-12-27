//! AppKit 主线程负责显示；绑定、输入和窗口快照均在后台线程执行。

use super::*;
use std::{ffi::c_void, ptr::NonNull};

type Handle = *mut c_void;

extern "C" {
    fn myb_search_hotkey() -> u32;
    fn myb_system_chord(handle: Handle, chord: u32) -> i32;
    fn myb_wait(handle: Handle, nanos: u64);
    fn myb_bind(
        pid: i32,
        window: u32,
        mode: u8,
        bounds: *mut Rect,
        point: *mut Point,
        error: *mut i32,
    ) -> Handle;
    fn myb_check(handle: Handle, hit: bool, point: Point) -> i32;
    fn myb_present(handle: Handle, from: Point, to: Point, seconds: f64, drag: bool);
    fn myb_send(
        handle: Handle,
        at: Point,
        event: u8,
        a: i32,
        b: i32,
        text: *const u16,
        length: usize,
    ) -> i32;
    fn myb_finish(handle: Handle, aborted: bool);
    fn myb_close(handle: Handle);
    fn myb_capture(
        handle: Handle,
        data: *mut *const u8,
        length: *mut usize,
        width: *mut u32,
        height: *mut u32,
    ) -> i32;
}

#[no_mangle]
extern "C" fn myb_curve(time: f64, drag: bool) -> f64 {
    progress(time, drag)
}

fn checked(code: i32) -> Result<()> {
    match code {
        0 => Ok(()),
        1 => Err(Error::Permission),
        2 => Err(Error::TargetChanged),
        3 => Err(Error::UserInput),
        4 => Err(Error::Busy),
        5 => Err(Error::Capture),
        6 => Err(Error::Unsupported),
        8 => Err(Error::Paused),
        9 => Err(Error::SecureInput),
        10 => Err(Error::FocusChanged),
        11 => Err(Error::ScreenChanged),
        _ => Err(Error::Delivery),
    }
}

#[derive(Clone, Copy)]
#[repr(u8)]
pub enum Cursor {
    /// 对已绑定进程投递事件，使用单独的指针面板，保留用户原有的光标。
    Separate,
    /// 使用系统指针，仅在调用方明确选择接管时启用。
    System,
    /// 整屏授权下按独立指针命中的窗口投递，保留用户的系统光标。
    Display = 3,
    #[cfg(feature = "lab")]
    Lab = 2,
}

pub struct MacWindow {
    handle: NonNull<c_void>,
    bounds: Rect,
    display: bool,
    cursor: Point,
    on_pointer: Option<Box<dyn FnMut(Point, bool)>>,
}

/// 与 Key::index 共用 Mac 虚拟键码表，配置项以 NSEvent 修饰位和主键字符表示。
pub fn search_chord(keys: &[Key]) -> Option<u32> {
    let (key, modifiers) = keys.split_last()?;
    let mut chord = match key {
        Key::Space => b' ' as u32,
        Key::Letter(c) if c.is_ascii_alphabetic() => c.to_ascii_lowercase() as u32,
        _ => return None,
    };
    for modifier in modifiers {
        chord |= match modifier {
            Key::Shift => 1 << 17,
            Key::Control => 1 << 18,
            Key::Alt => 1 << 19,
            Key::Meta => 1 << 20,
            _ => return None,
        };
    }
    if modifiers.is_empty() || chord != unsafe { myb_search_hotkey() } {
        return None;
    }
    Some(chord)
}

impl MacWindow {
    /// 调用方传入用户明确选择的前台窗口。绑定失败不切换目标，不弹系统权限窗口。
    pub fn bind(pid: i32, window: u32, cursor: Cursor) -> Result<Self> {
        let mut bounds = Rect {
            x: 0.0,
            y: 0.0,
            width: 0.0,
            height: 0.0,
        };
        let mut point = Point::default();
        let mut code = 0;
        let raw = unsafe {
            myb_bind(
                pid,
                window,
                cursor as u8,
                &mut bounds,
                &mut point,
                &mut code,
            )
        };
        checked(code)?;
        Ok(Self {
            handle: NonNull::new(raw).ok_or(Error::Delivery)?,
            bounds,
            display: matches!(cursor, Cursor::Display),
            cursor: point,
            on_pointer: None,
        })
    }

    /// 仅报告成功投递的鼠标热点和按下状态。调用方用它合成独立窗口之外的指针。
    pub fn observe_pointer(&mut self, observer: impl FnMut(Point, bool) + 'static) {
        self.on_pointer = Some(Box::new(observer));
    }

    /// 只取得绑定窗口的 PNG，保留真实像素大小，调用方可以直接据此构造 Tile。
    pub fn capture(&mut self) -> Result<(Vec<u8>, Tile)> {
        self.guard(None)?;
        let mut data = std::ptr::null();
        let (mut len, mut width, mut height) = (0, 0, 0);
        checked(unsafe {
            myb_capture(
                self.handle.as_ptr(),
                &mut data,
                &mut len,
                &mut width,
                &mut height,
            )
        })?;
        if data.is_null() || len == 0 || len > 64 * 1024 * 1024 || width == 0 || height == 0 {
            return Err(Error::Capture);
        }
        // 缓冲由本窗口持有，下次抓图前有效；离开原生边界时复制。
        let bytes = unsafe { std::slice::from_raw_parts(data, len) }.to_vec();
        self.guard(None)?;
        Ok((
            bytes,
            Tile {
                pixels: Rect {
                    x: 0.0,
                    y: 0.0,
                    width: width.into(),
                    height: height.into(),
                },
                desktop: self.bounds,
            },
        ))
    }
}

impl Controller<MacWindow> {
    /// 回传窗口状态前再次检查本轮是否已停止，停止时丢弃迟到的快照。
    pub fn capture(&mut self) -> Result<(Vec<u8>, Tile)> {
        if self.stop.cancelled() {
            return Err(Error::Stopped);
        }
        let output = self.driver.capture()?;
        if self.stop.cancelled() {
            return Err(Error::Stopped);
        }
        Ok(output)
    }
}

impl Driver for MacWindow {
    fn bounds(&self) -> Rect {
        self.bounds
    }
    fn cursor(&self) -> Point {
        self.cursor
    }
    fn guard(&mut self, at: Option<Point>) -> Result<()> {
        checked(unsafe { myb_check(self.handle.as_ptr(), at.is_some(), at.unwrap_or_default()) })
    }

    fn sleep(&mut self, time: Duration) {
        unsafe { myb_wait(self.handle.as_ptr(), time.min(TICK).as_nanos() as u64) }
    }

    fn system_chord(&mut self, keys: &[Key]) -> Result<bool> {
        if !self.display {
            return Ok(false);
        }
        let Some(chord) = search_chord(keys) else {
            return Ok(false);
        };
        checked(unsafe { myb_system_chord(self.handle.as_ptr(), chord) })?;
        Ok(true)
    }

    fn present(&mut self, motion: Motion) {
        unsafe {
            myb_present(
                self.handle.as_ptr(),
                motion.from,
                motion.to,
                motion.duration.as_secs_f64(),
                motion.dragging,
            )
        }
    }

    fn send(&mut self, at: Point, event: Event<'_>) -> Result<()> {
        let mut text: &[u16] = &[];
        let (kind, a, b) = match event {
            Event::Move(button) => (0, button.map_or(-1, |b| b as i32), 0),
            Event::Scroll(x, y) => (1, x, y),
            Event::Down(switch) | Event::Up(switch) => {
                let up = i32::from(matches!(event, Event::Up(_)));
                match switch {
                    Switch::Button(button, count) => (2 + up, *button as i32, i32::from(*count)),
                    Switch::Key(key) => (4 + up, key.index() as i32, 0),
                    Switch::Unicode(chars) => {
                        text = chars;
                        (6 + up, 0, 0)
                    }
                }
            }
        };
        checked(unsafe {
            myb_send(
                self.handle.as_ptr(),
                at,
                kind as u8,
                a,
                b,
                text.as_ptr(),
                text.len(),
            )
        })?;
        self.cursor = at;
        if kind <= 3 {
            if let Some(observer) = self.on_pointer.as_mut() {
                observer(
                    at,
                    matches!(
                        event,
                        Event::Move(Some(_)) | Event::Down(Switch::Button(..))
                    ),
                );
            }
        }
        Ok(())
    }

    fn finish(&mut self, aborted: bool) {
        unsafe { myb_finish(self.handle.as_ptr(), aborted) }
    }
}

impl Drop for MacWindow {
    fn drop(&mut self) {
        unsafe { myb_close(self.handle.as_ptr()) }
    }
}
