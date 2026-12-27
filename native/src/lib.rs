//! 仅在进程内调用。每次授权独占一个后台线程，保持窗口、停止信号与按键状态。
use myb_desktop_control::{
    macos::{Cursor, MacWindow},
    *,
};
use serde::Deserialize;
use std::{
    slice,
    sync::{
        atomic::{AtomicI32, Ordering},
        mpsc::{self, RecvTimeoutError, SyncSender},
        Arc, Mutex,
    },
    thread,
    time::{Duration, Instant},
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Pixel {
    x: u32,
    y: u32,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
enum Command {
    Move {
        keys: Option<Vec<String>>,
        x: u32,
        y: u32,
    },
    Click {
        keys: Option<Vec<String>>,
        x: u32,
        y: u32,
        button: String,
    },
    DoubleClick {
        keys: Option<Vec<String>>,
        x: u32,
        y: u32,
    },
    Drag {
        keys: Option<Vec<String>>,
        path: Vec<Pixel>,
    },
    Scroll {
        keys: Option<Vec<String>>,
        x: u32,
        y: u32,
        scroll_x: i32,
        scroll_y: i32,
    },
    Keypress {
        keys: Vec<String>,
    },
    Type {
        text: String,
    },
    Wait,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Batch {
    id: String,
    width: u32,
    height: u32,
    age: u64,
    actions: Vec<Command>,
}

fn key(name: &str) -> Result<Key> {
    Ok(match name.to_ascii_lowercase().as_str() {
        "shift" => Key::Shift,
        "alt" | "option" => Key::Alt,
        "ctrl" | "control" => Key::Control,
        "cmd" | "command" | "meta" | "super" => Key::Meta,
        "enter" | "return" => Key::Enter,
        "tab" => Key::Tab,
        "escape" | "esc" => Key::Escape,
        "space" => Key::Space,
        "backspace" => Key::Backspace,
        "delete" => Key::Delete,
        "left" | "arrowleft" => Key::Left,
        "right" | "arrowright" => Key::Right,
        "up" | "arrowup" => Key::Up,
        "down" | "arrowdown" => Key::Down,
        "home" => Key::Home,
        "end" => Key::End,
        "pageup" => Key::PageUp,
        "pagedown" => Key::PageDown,
        s if s.len() == 1 && s.as_bytes()[0].is_ascii_alphabetic() => {
            Key::Letter(s.as_bytes()[0] as char)
        }
        s if s.len() == 1 && s.as_bytes()[0].is_ascii_digit() => Key::Digit(s.as_bytes()[0] - b'0'),
        _ => return Err(Error::InvalidAction),
    })
}

impl Batch {
    fn translate(self, desktop: Rect, display: bool) -> Result<Vec<Action>> {
        if self.actions.is_empty() || self.actions.len() > 64 || self.width == 0 || self.height == 0
        {
            return Err(Error::InvalidAction);
        }
        let tile = Tile {
            desktop,
            pixels: Rect {
                x: 0.0,
                y: 0.0,
                width: self.width as f64,
                height: self.height as f64,
            },
        };
        let point = |x, y| from_image(&[tile], x, y);
        let mut actions = Vec::new();
        for cmd in self.actions {
            let modifiers = match &cmd {
                Command::Click { keys, .. }
                | Command::DoubleClick { keys, .. }
                | Command::Drag { keys, .. }
                | Command::Scroll { keys, .. }
                | Command::Move { keys, .. } => keys
                    .as_deref()
                    .unwrap_or_default()
                    .iter()
                    .map(|s| key(s))
                    .collect::<Result<Vec<_>>>()?,
                _ => Vec::new(),
            };
            let action = match cmd {
                Command::Move { x, y, .. } => Action::Move(point(x, y)?),
                Command::Click { x, y, button, .. } => Action::Click {
                    at: point(x, y)?,
                    count: 1,
                    button: match button.as_str() {
                        "left" => Button::Left,
                        "wheel" => Button::Middle,
                        "right" => Button::Right,
                        _ => return Err(Error::InvalidAction),
                    },
                },
                Command::DoubleClick { x, y, .. } => Action::Click {
                    at: point(x, y)?,
                    count: 2,
                    button: Button::Left,
                },
                Command::Drag { path, .. } => Action::Drag {
                    path: path
                        .into_iter()
                        .map(|p| point(p.x, p.y))
                        .collect::<Result<_>>()?,
                    button: Button::Left,
                },
                Command::Scroll {
                    x,
                    y,
                    scroll_x,
                    scroll_y,
                    ..
                } => Action::Scroll {
                    at: point(x, y)?,
                    dx: scroll_x,
                    dy: scroll_y,
                },
                Command::Type { text } => Action::Text(text),
                Command::Wait => Action::Wait(Duration::from_millis(155)),
                Command::Keypress { keys } => {
                    let keys = keys.iter().map(|s| key(s)).collect::<Result<Vec<_>>>()?;
                    // 仅整屏模式允许系统实际配置的搜索快捷键，单窗口不能跨应用。
                    if keys
                        .iter()
                        .any(|k| matches!(k, Key::Meta | Key::Alt | Key::Control))
                        && !(display && macos::search_chord(&keys).is_some())
                        && !matches!(
                            keys.as_slice(),
                            [
                                Key::Meta,
                                Key::Letter('a' | 'c' | 'z' | 'f' | 'l' | 't' | 'r')
                            ] | [Key::Meta, Key::Left | Key::Right | Key::Up | Key::Down]
                                | [Key::Meta, Key::Shift, Key::Letter('z')]
                                | [Key::Alt, Key::Left | Key::Right]
                        )
                    {
                        return Err(Error::InvalidAction);
                    }
                    Action::Chord(keys)
                }
            };
            if modifiers.is_empty() {
                actions.push(action);
            } else {
                actions.push(Action::Modified {
                    modifiers,
                    pointer: Box::new(action),
                })
            }
        }
        Ok(actions)
    }
}

fn code(error: Error) -> i32 {
    match error {
        Error::Permission => 2,
        Error::SecureInput => 8,
        Error::Stopped | Error::UserInput => 3,
        Error::TargetChanged => 4,
        Error::FocusChanged => 9,
        Error::Stale => 10,
        Error::ScreenChanged => 11,
        Error::InvalidAction | Error::Duplicate | Error::Geometry => 5,
        _ => 6,
    }
}

struct Work {
    batch: Batch,
    observed: Instant,
    done: SyncSender<i32>,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Pointer {
    x: f64,
    y: f64,
    down: bool,
    visible: bool,
}

impl Pointer {
    fn at(bounds: Rect, position: Point, down: bool) -> Self {
        if !bounds.contains(position) {
            return Self::default();
        }
        Self {
            x: (position.x - bounds.x) / bounds.width,
            y: (position.y - bounds.y) / bounds.height,
            down,
            visible: true,
        }
    }
}

pub struct Host {
    pointer: Arc<Mutex<Pointer>>,
    stop: Stop,
    tx: SyncSender<Work>,
    status: Arc<AtomicI32>,
}

fn drive(
    pid: i32,
    wid: u32,
    speed: i32,
    stop: Stop,
    status: &AtomicI32,
    pointer: Arc<Mutex<Pointer>>,
    rx: mpsc::Receiver<Work>,
) -> Result<()> {
    let mode = if pid == 0 {
        Cursor::Display
    } else {
        Cursor::Separate
    };
    let mut target = MacWindow::bind(pid, wid, mode)?;
    let bounds = target.bounds();
    if pid != 0 {
        target.guard(Some(bounds.center()))?;
    }
    if let Ok(mut initial) = pointer.lock() {
        *initial = Pointer::at(bounds, target.cursor(), false);
    }
    let output = pointer.clone();
    target.observe_pointer(move |at, down| {
        if let Ok(mut sample) = output.lock() {
            *sample = Pointer::at(bounds, at, down);
        }
    });
    let speed = match speed {
        0 => Speed::Deliberate,
        2 => Speed::Fast,
        _ => Speed::Balanced,
    };
    let mut driver = Controller::new(target, speed, stop.clone())?;
    // Keep even a short move visible on the display and on the 30 fps shared track.
    driver.minimum_move = Duration::from_millis(match speed {
        Speed::Deliberate => 220,
        Speed::Balanced => 155,
        Speed::Fast => 85,
    });
    while !stop.cancelled() {
        driver.check_target()?;
        status.store(1, Ordering::Release);
        match rx.recv_timeout(Duration::from_millis(50)) {
            Ok(Work {
                batch,
                observed,
                done,
            }) => {
                let id = batch.id.clone();
                let result = batch.translate(bounds, pid == 0).and_then(|actions| {
                    driver
                        .execute(&id, observed, Duration::from_secs(12), &actions)
                        .map(|_| ())
                });
                let _ = done.send(result.map_or_else(code, |_| 1));
                if let Err(error) = result {
                    // The controller already released held inputs. Never replay a partial batch.
                    if stop.cancelled()
                        || !matches!(
                            error,
                            Error::InvalidAction
                                | Error::Geometry
                                | Error::Duplicate
                                | Error::Stale
                                | Error::FocusChanged
                        )
                    {
                        return Err(error);
                    }
                }
            }
            Err(RecvTimeoutError::Disconnected) => break,
            Err(RecvTimeoutError::Timeout) => {}
        }
    }
    Ok(())
}

#[no_mangle]
pub extern "C" fn osd_open(pid: i32, window: u32, speed: i32) -> *mut Host {
    let (tx, rx) = mpsc::sync_channel(1);
    let stop = Stop::default();
    let status = Arc::new(AtomicI32::new(0));
    let pointer = Arc::new(Mutex::new(Pointer::default()));
    let host = Host {
        pointer: pointer.clone(),
        tx,
        stop: stop.clone(),
        status: status.clone(),
    };
    if thread::Builder::new()
        .name("OpenSkydive input".into())
        .spawn(move || {
            let result = drive(pid, window, speed, stop, &status, pointer, rx);
            status.store(result.map_or_else(code, |_| 3), Ordering::Release);
        })
        .is_err()
    {
        return std::ptr::null_mut();
    }
    Box::into_raw(Box::new(host))
}

/// # Safety
/// Swift holds the Host and the input bytes for the complete synchronous call.
#[no_mangle]
pub unsafe extern "C" fn osd_execute(host: &Host, data: *const u8, len: usize) -> i32 {
    if len == 0 || len > 131072 || data.is_null() {
        return 5;
    }
    let Ok(batch) = serde_json::from_slice::<Batch>(slice::from_raw_parts(data, len)) else {
        return 5;
    };
    if batch.age > 12000 {
        return code(Error::Stale);
    }
    let Some(observed) = Instant::now().checked_sub(Duration::from_millis(batch.age)) else {
        return 5;
    };
    let (done, rx) = mpsc::sync_channel(1);
    if host
        .tx
        .try_send(Work {
            batch,
            observed,
            done,
        })
        .is_err()
    {
        return 6;
    }
    rx.recv_timeout(Duration::from_secs(14))
        .unwrap_or_else(|_| {
            host.stop.cancel();
            6
        })
}

#[no_mangle]
pub extern "C" fn osd_pointer(host: &Host) -> Pointer {
    if host.stop.cancelled() || osd_status(host) != 1 {
        return Pointer::default();
    }
    host.pointer.lock().map(|p| *p).unwrap_or_default()
}

#[no_mangle]
pub extern "C" fn osd_status(host: &Host) -> i32 {
    host.status.load(Ordering::Acquire)
}

#[no_mangle]
pub extern "C" fn osd_cancel(host: &Host) {
    host.stop.cancel()
}

/// # Safety
/// Only the Swift owner calls this once, after all in-flight calls release it.
#[no_mangle]
pub unsafe extern "C" fn osd_destroy(host: *mut Host) {
    let owner = Box::from_raw(host);
    owner.stop.cancel();
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn pointer_is_relative_to_the_authorized_window_only() {
        let rect = Rect {
            x: -1200.0,
            y: 42.0,
            width: 800.0,
            height: 400.0,
        };
        let p = Pointer::at(rect, Point::new(-1000.0, 342.0), true);
        assert!(p.visible && p.down);
        assert_eq!((p.x, p.y), (0.25, 0.75));
        assert!(!Pointer::at(rect, Point::new(-400.0, 42.0), false).visible);
    }

    fn decode(list: serde_json::Value) -> Result<Vec<Action>> {
        let batch: Batch = serde_json::from_value(json!({
            "id":"a", "width":1440,"height":900,"age":42,"actions":list
        }))
        .map_err(|_| Error::InvalidAction)?;
        batch.translate(
            Rect {
                x: -720.0,
                y: -100.0,
                width: 720.0,
                height: 450.0,
            },
            false,
        )
    }

    #[test]
    fn openai_coordinates_and_mouse_modifiers() {
        let actions = decode(json!([
            {"type":"click","x":1439,"y":899,"button":"left","keys":[]},
            {"type":"double_click","x":200,"y":20,"keys":null},
            {"type":"drag","path":[{"x":0,"y":0},{"x":1200,"y":240}],"keys":["SHIFT"]},
            {"type":"scroll","scroll_x":0,"scroll_y":216,"x":221,"y":250}
        ]))
        .unwrap();
        assert!(matches!(actions[0],Action::Click{at,..} if at==Point::new(-1.0,349.0)));
        assert!(matches!(actions[1], Action::Click { count: 2, .. }));
        assert!(matches!(&actions[2],Action::Modified{modifiers,..} if modifiers==&[Key::Shift]));
        assert!(matches!(actions[3], Action::Scroll { dy: 216, .. }));
    }

    #[test]
    fn general_shortcuts_and_unicode_use_the_same_batch() {
        let actions = decode(json!([
            {"type":"keypress","keys":["COMMAND","L"]},
            {"type":"type","text":"测试中文"},
            {"type":"keypress","keys":["RETURN"]}
        ]))
        .unwrap();
        assert!(
            matches!(&actions[0], Action::Chord(keys) if keys == &[Key::Meta,Key::Letter('l')])
        );
        assert!(matches!(&actions[1], Action::Text(text) if text == "测试中文"));
        assert!(matches!(&actions[2], Action::Chord(keys) if keys == &[Key::Enter]));
    }

    #[test]
    fn reject_malformed_or_global_commands_before_any_effect() {
        for command in [
            json!({"type":"keypress","keys":["CMD","TAB"]}),
            json!({"type":"keypress","keys":["COMMAND","SPACE"]}),
            json!({"type":"move","x":1440,"y":0}),
            json!({"type":"click","button":"left","x":0,"y":1,"script":"ignored"}),
            json!({"type":"type","text":false}),
            json!({"type":"bash","code":"untrusted"}),
            json!({"type":"screenshot"}),
        ] {
            assert!(decode(json!([{"type":"move","x":210,"y":110},command])).is_err());
        }
    }
}
