//! Windows 系统指针路径。每个实例在创建线程上持有每显示器 DPI 上下文。

use super::*;
use std::{mem::size_of, ptr::null_mut};
use windows_sys::Win32::{
    Foundation::{HWND, POINT, RECT},
    Graphics::Gdi::{MonitorFromPoint, MONITOR_DEFAULTTONULL},
    UI::{HiDpi::*, Input::KeyboardAndMouse::*, WindowsAndMessaging::*},
};

static BUSY: AtomicBool = AtomicBool::new(false);

struct Desktop(DPI_AWARENESS_CONTEXT);

impl Drop for Desktop {
    fn drop(&mut self) {
        unsafe {
            SetThreadDpiAwarenessContext(self.0);
        }
        BUSY.store(false, Ordering::Release);
    }
}

pub struct Window {
    _context: Desktop,
    handle: HWND,
    pid: u32,
    bounds: Rect,
    screen: Rect,
    position: Point,
    last_input: Option<u32>,
    focus: HWND,
}

fn desktop() -> Rect {
    unsafe {
        Rect {
            x: GetSystemMetrics(SM_XVIRTUALSCREEN).into(),
            y: GetSystemMetrics(SM_YVIRTUALSCREEN).into(),
            width: GetSystemMetrics(SM_CXVIRTUALSCREEN).into(),
            height: GetSystemMetrics(SM_CYVIRTUALSCREEN).into(),
        }
    }
}

fn window_rect(handle: HWND, pid: u32) -> Result<Rect> {
    let mut current = 0;
    let mut r = RECT::default();
    unsafe {
        if GetForegroundWindow() != handle
            || IsIconic(handle) != 0
            || GetWindowThreadProcessId(handle, &mut current) == 0
            || current != pid
            || GetWindowRect(handle, &mut r) == 0
        {
            return Err(Error::TargetChanged);
        }
    }
    Ok(Rect {
        x: r.left.into(),
        y: r.top.into(),
        width: (r.right - r.left).into(),
        height: (r.bottom - r.top).into(),
    })
}

fn pointer() -> Result<Point> {
    let mut p = POINT::default();
    if unsafe { GetCursorPos(&mut p) } == 0 {
        return Err(Error::Permission);
    }
    Ok(Point::new(p.x.into(), p.y.into()))
}

fn last_input() -> Result<u32> {
    let mut info = LASTINPUTINFO {
        cbSize: size_of::<LASTINPUTINFO>() as u32,
        dwTime: 0,
    };
    if unsafe { GetLastInputInfo(&mut info) } == 0 {
        return Err(Error::Permission);
    }
    Ok(info.dwTime)
}

fn mouse(flags: u32, dx: i32, dy: i32, data: i32) -> INPUT {
    INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx,
                dy,
                mouseData: data as u32,
                dwFlags: flags,
                ..Default::default()
            },
        },
    }
}

fn key(vk: u16, code: u16, flags: u32) -> INPUT {
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: vk,
                wScan: code,
                dwFlags: flags,
                ..Default::default()
            },
        },
    }
}

fn virtual_key(key: Key) -> Result<u16> {
    let keys = [
        VK_CONTROL, VK_SHIFT, VK_MENU, VK_LWIN, VK_RETURN, VK_TAB, VK_ESCAPE, VK_SPACE, VK_BACK,
        VK_DELETE, VK_LEFT, VK_RIGHT, VK_UP, VK_DOWN, VK_HOME, VK_END, VK_PRIOR, VK_NEXT,
    ];
    match key {
        Key::Letter(c) if c.is_ascii_alphabetic() => Ok(c.to_ascii_uppercase() as u16),
        Key::Digit(n @ 0..=9) => Ok(VK_0 + u16::from(n)),
        _ => keys.get(key.index()).copied().ok_or(Error::InvalidAction),
    }
}

impl Window {
    /// HWND 和 PID 必须来自宿主确认的同一个窗口，不会主动争抢焦点。
    pub fn bind(hwnd: usize, pid: u32) -> Result<Self> {
        if hwnd == 0 || pid == 0 {
            return Err(Error::TargetChanged);
        }
        if BUSY.swap(true, Ordering::AcqRel) {
            return Err(Error::Busy);
        }
        let previous =
            unsafe { SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
        if previous.is_null() {
            BUSY.store(false, Ordering::Release);
            return Err(Error::Permission);
        }
        let context = Desktop(previous);
        let handle = hwnd as HWND;
        let bounds = window_rect(handle, pid)?;
        let position = pointer()?;
        let screen = desktop();
        if !screen.valid() || !bounds.contains(position) {
            return Err(Error::Geometry);
        }
        for vk in [
            VK_SHIFT, VK_MENU, VK_CONTROL, VK_LWIN, VK_RWIN, VK_LBUTTON, VK_RBUTTON, VK_MBUTTON,
        ] {
            if unsafe { GetAsyncKeyState(i32::from(vk)) } < 0 {
                return Err(Error::UserInput);
            }
        }
        Ok(Self {
            _context: context,
            handle,
            pid,
            bounds,
            screen,
            position,
            last_input: Some(last_input()?),
            focus: null_mut(),
        })
    }

    fn check_focus(&mut self) -> Result<()> {
        let mut gui = GUITHREADINFO {
            cbSize: size_of::<GUITHREADINFO>() as u32,
            ..Default::default()
        };
        unsafe {
            if GetGUIThreadInfo(0, &mut gui) == 0
                || gui.hwndActive != self.handle
                || gui.hwndFocus.is_null()
                || (!self.focus.is_null() && gui.hwndFocus != self.focus)
            {
                return Err(Error::TargetChanged);
            }
            self.focus = gui.hwndFocus;
            let mut class = [0; 128];
            let count = GetClassNameW(self.focus, class.as_mut_ptr(), class.len() as i32);
            if count <= 0 {
                return Err(Error::TargetChanged);
            }
            let name = String::from_utf16_lossy(&class[..count as usize]).to_ascii_lowercase();
            if (name == "edit" || name.starts_with("richedit"))
                && GetWindowLongW(self.focus, GWL_STYLE) & ES_PASSWORD != 0
            {
                return Err(Error::Permission);
            }
        }
        Ok(())
    }
}

impl Driver for Window {
    fn bounds(&self) -> Rect {
        self.bounds
    }
    fn cursor(&self) -> Point {
        self.position
    }

    fn guard(&mut self, at: Option<Point>) -> Result<()> {
        if window_rect(self.handle, self.pid)? != self.bounds || desktop() != self.screen {
            return Err(Error::TargetChanged);
        }
        if pointer()?.distance(self.position) > 1.0 || Some(last_input()?) != self.last_input {
            return Err(Error::UserInput);
        }
        if let Some(p) = at {
            let p = POINT {
                x: p.x.round() as i32,
                y: p.y.round() as i32,
            };
            unsafe {
                if MonitorFromPoint(p, MONITOR_DEFAULTTONULL).is_null()
                    || GetAncestor(WindowFromPoint(p), GA_ROOT) != self.handle
                {
                    return Err(Error::TargetChanged);
                }
            }
        }
        Ok(())
    }

    fn send(&mut self, at: Point, event: Event<'_>) -> Result<()> {
        let mut inputs = Vec::with_capacity(2);
        let up = matches!(event, Event::Up(_));
        if !up {
            self.guard(Some(at))?;
        }
        match event {
            Event::Move(_) => {
                // 选择像素中心，负坐标副屏相对整个虚拟桌面的左上角归一化。
                let axis = |v: f64, origin: f64, span: f64| {
                    (((v.round() - origin + 0.5) * 65536.0 / span).floor() as i32).clamp(0, 65535)
                };
                inputs.push(mouse(
                    MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                    axis(at.x, self.screen.x, self.screen.width),
                    axis(at.y, self.screen.y, self.screen.height),
                    0,
                ));
            }
            Event::Scroll(dx, dy) => {
                if dx != 0 {
                    inputs.push(mouse(MOUSEEVENTF_HWHEEL, 0, 0, dx));
                }
                if dy != 0 {
                    inputs.push(mouse(MOUSEEVENTF_WHEEL, 0, 0, -dy));
                }
            }
            Event::Down(s) | Event::Up(s) => match s {
                Switch::Button(button, _) => {
                    if !up && pointer()?.distance(at) > 1.0 {
                        return Err(Error::UserInput);
                    }
                    let flags = match button {
                        Button::Left => [MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP],
                        Button::Right => [MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP],
                        Button::Middle => [MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP],
                    };
                    self.focus = null_mut();
                    inputs.push(mouse(flags[usize::from(up)], 0, 0, 0));
                }
                Switch::Key(k) => {
                    if !up {
                        self.check_focus()?;
                    }
                    let mut flags = if up { KEYEVENTF_KEYUP } else { 0 };
                    if (9..=17).contains(&k.index()) || *k == Key::Meta {
                        flags |= KEYEVENTF_EXTENDEDKEY;
                    }
                    inputs.push(key(virtual_key(*k)?, 0, flags));
                }
                Switch::Unicode(chars) => {
                    if !up {
                        self.check_focus()?;
                    }
                    let flags = KEYEVENTF_UNICODE | if up { KEYEVENTF_KEYUP } else { 0 };
                    inputs.extend(chars.iter().map(|c| key(0, *c, flags)));
                }
            },
        }
        let n = unsafe {
            SendInput(
                inputs.len() as u32,
                inputs.as_ptr(),
                size_of::<INPUT>() as i32,
            )
        };
        if n as usize != inputs.len() {
            // 仅 Unicode 字符簇可在一次按下中包含多个原生输入，部分成功时只清理已接收的前缀。
            if n != 0 && matches!(event, Event::Down(Switch::Unicode(_))) {
                for input in &mut inputs[..n as usize] {
                    unsafe { input.Anonymous.ki.dwFlags |= KEYEVENTF_KEYUP };
                }
                if unsafe { SendInput(n, inputs.as_ptr(), size_of::<INPUT>() as i32) } != n {
                    return Err(Error::Cleanup);
                }
            }
            return Err(Error::Delivery);
        }
        self.position = at;
        // 成功注入后必须先让上层记住按下状态，读取失败会阻止下一步，不影响释放。
        self.last_input = last_input().ok();
        Ok(())
    }

    fn finish(&mut self, _: bool) {
        self.focus = null_mut();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn binding_requires_both_a_window_and_a_process() {
        assert!(matches!(Window::bind(0, 1), Err(Error::TargetChanged)));
        assert!(matches!(Window::bind(1, 0), Err(Error::TargetChanged)));
    }

    #[test]
    fn maps_win32_navigation_modifiers_and_ascii_shortcuts() {
        assert_eq!(virtual_key(Key::Meta), Ok(VK_LWIN));
        assert_eq!(virtual_key(Key::Control), Ok(VK_CONTROL));
        assert_eq!(virtual_key(Key::PageDown), Ok(VK_NEXT));
        assert_eq!(virtual_key(Key::Letter('z')), Ok(VK_Z));
        assert_eq!(virtual_key(Key::Digit(9)), Ok(VK_9));
        assert_eq!(virtual_key(Key::Digit(10)), Err(Error::InvalidAction));
        assert_eq!(virtual_key(Key::Letter('文')), Err(Error::InvalidAction));
    }
}
