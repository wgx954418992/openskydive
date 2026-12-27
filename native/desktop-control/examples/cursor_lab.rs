//! 只有固定的窗口内测试动作，不接收外部事件或命令。
#[cfg(target_os = "macos")]
use myb_desktop_control::{
    macos::{Cursor, MacWindow},
    Action, Button, Controller, Error, Key, Point, Speed, Stop,
};

#[cfg(target_os = "macos")]
extern "C" fn run(speed: i32, interrupt: bool) -> bool {
    use std::time::{Duration, Instant};
    let result = std::panic::catch_unwind(|| {
        let mode = match speed {
            0 => Speed::Deliberate,
            2 => Speed::Fast,
            _ => Speed::Balanced,
        };
        let target = MacWindow::bind(std::process::id() as i32, 0, Cursor::Lab)?;
        let mut session = Controller::new(target, mode, Stop::default())?;
        let p = Point::new;
        let click = |x, y, button, count| Action::Click {
            at: p(x, y),
            button,
            count,
        };
        let pause = Action::Wait(Duration::from_millis(160));
        let drag = Action::Drag {
            path: vec![p(118.0, 248.0), p(611.0, 248.0)],
            button: Button::Left,
        };
        let actions = if interrupt {
            vec![drag, click(119.0, 130.0, Button::Left, 1)]
        } else {
            vec![
                click(119.0, 130.0, Button::Left, 1),
                pause.clone(),
                click(369.0, 130.0, Button::Left, 2),
                pause.clone(),
                click(618.0, 130.0, Button::Right, 1),
                pause.clone(),
                drag,
                pause.clone(),
                Action::Scroll {
                    at: p(618.0, 353.0),
                    dx: 0,
                    dy: 240,
                },
                pause.clone(),
                click(124.0, 353.0, Button::Left, 1),
                Action::Text("Hello 世界 👋".into()),
                Action::Chord(vec![Key::Shift, Key::Left]),
                Action::Move(p(415.0, 362.0)),
                Action::Wait(Duration::from_millis(340)),
            ]
        };
        match session.execute("lab", Instant::now(), Duration::from_secs(8), &actions) {
            Err(Error::UserInput) if interrupt => Ok(()),
            Ok(report) if !interrupt => {
                eprintln!(
                    "{} actions · {} events · {:?} · endpoint {:?}",
                    report.completed, report.events, report.elapsed, report.position
                );
                Ok(())
            }
            Err(err) => Err(err),
            _ => Err(Error::Delivery),
        }
    });
    if let Ok(Ok(())) = result {
        true
    } else {
        eprintln!("Desktop control trial failed: {result:?}");
        false
    }
}

#[cfg(target_os = "macos")]
fn main() {
    extern "C" {
        fn myb_lab_run(automatic: bool, work: extern "C" fn(i32, bool) -> bool) -> i32;
    }
    let auto = std::env::args().nth(1).as_deref() == Some("--self-test");
    std::process::exit(unsafe { myb_lab_run(auto, run) });
}

#[cfg(not(target_os = "macos"))]
fn main() {
    eprintln!("The native cursor lab window requires macOS 14 or later.");
}
