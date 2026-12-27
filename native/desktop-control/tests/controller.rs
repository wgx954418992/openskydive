use myb_desktop_control::*;
use std::time::{Duration, Instant};

#[derive(Debug, Clone, PartialEq)]
enum Record {
    Down(Switch),
    Up(Switch),
    Move(Point, Option<Button>),
    Scroll(i32, i32),
}

struct TestWindow {
    clock: Instant,
    events: Vec<Record>,
    cancel: Option<(usize, Stop)>,
    interrupt: Option<(usize, Error)>,
    fail: Option<usize>,
    lag: Duration,
    finish: Vec<bool>,
}

fn rect(x: f64, y: f64, width: f64, height: f64) -> Rect {
    Rect {
        x,
        y,
        width,
        height,
    }
}

impl TestWindow {
    fn new() -> Self {
        Self {
            clock: Instant::now(),
            events: Vec::new(),
            cancel: None,
            interrupt: None,
            fail: None,
            lag: Duration::ZERO,
            finish: Vec::new(),
        }
    }
}

impl Driver for TestWindow {
    fn bounds(&self) -> Rect {
        rect(-1280.0, -240.0, 3200.0, 1320.0)
    }
    fn cursor(&self) -> Point {
        Point::default()
    }
    fn guard(&mut self, _: Option<Point>) -> Result<()> {
        if let Some((n, err)) = self.interrupt {
            if n == self.events.len() {
                return Err(err);
            }
        }
        Ok(())
    }
    fn send(&mut self, at: Point, event: Event<'_>) -> Result<()> {
        if self.fail == Some(self.events.len()) {
            self.fail = None;
            return Err(Error::Delivery);
        }
        self.events.push(match event {
            Event::Move(b) => Record::Move(at, b),
            Event::Down(s) => Record::Down(s.clone()),
            Event::Up(s) => Record::Up(s.clone()),
            Event::Scroll(x, y) => Record::Scroll(x, y),
        });
        if let Some((n, stop)) = &self.cancel {
            if *n == self.events.len() {
                stop.cancel();
            }
        }
        Ok(())
    }
    fn now(&self) -> Instant {
        self.clock
    }
    fn sleep(&mut self, time: Duration) {
        self.clock += time + std::mem::take(&mut self.lag);
    }
    fn finish(&mut self, aborted: bool) {
        self.finish.push(aborted);
    }
}

fn run(c: &mut Controller<TestWindow>, actions: &[Action]) -> Result<Report> {
    c.execute("call", c.driver().clock, Duration::from_secs(60), actions)
}

fn controller(w: TestWindow) -> Controller<TestWindow> {
    Controller::new(w, Speed::Balanced, Stop::default()).unwrap()
}

fn click(count: u8) -> Action {
    Action::Click {
        at: Point::default(),
        button: Button::Left,
        count,
    }
}

fn drag() -> Action {
    Action::Drag {
        path: vec![
            Point::default(),
            Point::new(600.0, 0.0),
            Point::new(690.0, 15.0),
        ],
        button: Button::Left,
    }
}

#[test]
fn calibrated_motion_and_curves() {
    for (distance, ms) in [(100.0, 41.101), (600.0, 115.385), (1800.0, 174.593)] {
        let m = Motion::new(
            Point::default(),
            Point::new(distance, 0.0),
            Speed::Balanced,
            false,
        );
        assert!((m.duration.as_secs_f64() * 1000.0 - ms).abs() < 0.001);
        assert_eq!(m.sample(m.duration + Duration::from_millis(20)), m.to);
        let slow = Motion::new(m.from, m.to, Speed::Deliberate, false);
        assert!(slow.duration.abs_diff(m.duration * 2) <= Duration::from_nanos(1));
    }
    assert!((progress(0.5, false) - 0.8704618422447374).abs() < 1e-10);
    assert_eq!(progress(0.5, true), 0.5);
    for drag in [false, true] {
        let mut last = 0.0;
        for n in 0..=1000 {
            let p = progress(n as f64 / 1000.0, drag);
            assert!(p >= last && p <= 1.0);
            last = p;
        }
        assert_eq!(last, 1.0);
    }
}

#[test]
fn missed_ticks_follow_elapsed_time_without_replaying_points() {
    let mut w = TestWindow::new();
    w.lag = Duration::from_millis(24);
    let mut c = controller(w);
    let dest = Point::new(600.0, 0.0);
    let m = Motion::new(Point::default(), dest, Speed::Balanced, false);
    let r = run(&mut c, &[Action::Move(dest)]).unwrap();
    assert_eq!(r.events, 12);
    assert_eq!(r.elapsed, m.duration);
    assert_eq!(
        c.driver().events[0],
        Record::Move(m.sample(Duration::from_millis(32)), None)
    );
    assert_eq!(r.position, dest);
}

#[test]
fn mixed_scale_displays_reject_padding_and_overlap() {
    let primary = Tile {
        pixels: rect(1280.0, 100.0, 2880.0, 1800.0),
        desktop: rect(0.0, 0.0, 1440.0, 900.0),
    };
    let left = Tile {
        pixels: rect(0.0, 0.0, 1280.0, 720.0),
        desktop: rect(-1280.0, -100.0, 1280.0, 720.0),
    };
    assert_eq!(
        from_image(&[left, primary], 0, 0),
        Ok(Point::new(-1280.0, -100.0))
    );
    assert_eq!(
        from_image(&[left, primary], 4159, 1899),
        Ok(Point::new(1439.0, 899.0))
    );
    assert_eq!(from_image(&[left, primary], 1280, 99), Err(Error::Geometry));
    assert_eq!(from_image(&[left, left], 700, 0), Err(Error::Geometry));
    assert_eq!(from_image(&[primary], 4160, 1899), Err(Error::Geometry));
}

#[test]
fn fast_motion_jumps_but_fast_drag_keeps_button_and_all_waypoints() {
    let mut c = controller(TestWindow::new());
    c.speed = Speed::Fast;
    let r = run(&mut c, &[Action::Move(Point::new(23.0, 0.0)), drag()]).unwrap();
    let list = &c.driver().events;
    assert_eq!(list[1], Record::Move(Point::default(), None));
    let left = Switch::Button(Button::Left, 1);
    assert_eq!(list[2], Record::Down(left.clone()));
    assert_eq!(list.last(), Some(&Record::Up(left)));
    assert!(list[3..list.len() - 1]
        .iter()
        .all(|e| matches!(e, Record::Move(_, Some(Button::Left)))));
    assert!(list.contains(&Record::Move(Point::new(600.0, 0.0), Some(Button::Left))));
    assert_eq!(r.position, Point::new(690.0, 15.0));
}

#[test]
fn double_click_counts_and_scroll_signs_survive_dispatch() {
    let mut c = controller(TestWindow::new());
    let actions = [
        click(2),
        Action::Scroll {
            at: Point::default(),
            dx: -30,
            dy: 240,
        },
    ];
    let r = run(&mut c, &actions).unwrap();
    let a = Switch::Button(Button::Left, 1);
    let b = Switch::Button(Button::Left, 2);
    assert_eq!(
        c.driver().events,
        vec![
            Record::Down(a.clone()),
            Record::Up(a),
            Record::Down(b.clone()),
            Record::Up(b),
            Record::Scroll(-30, 240)
        ]
    );
    assert_eq!(r.elapsed, Duration::from_millis(96));
}

#[test]
fn text_preserves_graphemes_and_hotkeys_release_in_reverse_order() {
    let mut c = controller(TestWindow::new());
    let actions = [
        Action::Text("中👩‍💻e\u{301}".to_string()),
        Action::Chord(vec![Key::Meta, Key::Shift, Key::Letter('A')]),
    ];
    run(&mut c, &actions).unwrap();
    let mut expected = Vec::new();
    for s in ["中", "👩‍💻", "e\u{301}"] {
        let key = Switch::Unicode(s.encode_utf16().collect());
        expected.extend([Record::Down(key.clone()), Record::Up(key)]);
    }
    let keys = [Key::Meta, Key::Shift, Key::Letter('A')];
    expected.extend(keys.map(|k| Record::Down(Switch::Key(k))));
    expected.extend(keys.iter().rev().map(|k| Record::Up(Switch::Key(*k))));
    assert_eq!(c.driver().events, expected);
}

#[test]
fn preflight_entire_batch_before_first_click() {
    for action in [
        Action::Move(Point::new(f64::NAN, 0.0)),
        click(3),
        Action::Text("arbitrary\n".to_owned()),
        Action::Chord(vec![Key::Meta, Key::Meta, Key::Enter]),
        Action::Chord(vec![Key::Letter('中')]),
        Action::Scroll {
            at: Point::default(),
            dx: i32::MIN,
            dy: 0,
        },
        Action::Drag {
            path: vec![Point::default(), Point::new(2100.0, 0.0)],
            button: Button::Left,
        },
    ] {
        let mut c = controller(TestWindow::new());
        assert!(run(&mut c, &[click(1), action]).is_err());
        assert!(c.driver().events.is_empty());
    }
}

#[test]
fn stale_and_replayed_calls_never_click_again() {
    let mut c = controller(TestWindow::new());
    let now = c.driver().clock;
    for (id, time) in [
        ("old", now - Duration::from_secs(2)),
        ("future", now + Duration::from_secs(2)),
    ] {
        assert_eq!(
            c.execute(id, time, Duration::from_secs(1), &[click(1)])
                .unwrap_err(),
            Error::Stale
        );
    }
    run(&mut c, &[click(1)]).unwrap();
    assert_eq!(run(&mut c, &[click(1)]).unwrap_err(), Error::Duplicate);
    assert_eq!(c.driver().events.len(), 2);
}

#[test]
fn focus_loss_or_takeover_stops_drag_and_skips_next_click() {
    for err in [Error::UserInput, Error::TargetChanged] {
        let mut w = TestWindow::new();
        w.interrupt = Some((3, err));
        let mut c = controller(w);
        assert_eq!(run(&mut c, &[drag(), click(1)]).unwrap_err(), err);
        assert_eq!(c.driver().events.len(), 4);
        assert_eq!(
            c.driver().events[3],
            Record::Up(Switch::Button(Button::Left, 1))
        );
        assert_eq!(c.driver().finish, [true]);
        assert_eq!(
            c.execute(
                "next",
                c.driver().clock,
                Duration::from_secs(1),
                &[click(1)]
            )
            .unwrap_err(),
            Error::Stopped
        );
    }
}

#[test]
fn cancellation_releases_only_held_modifiers() {
    let stop = Stop::default();
    let mut w = TestWindow::new();
    w.cancel = Some((2, stop.clone()));
    let mut c = Controller::new(w, Speed::Balanced, stop).unwrap();
    let keys = Action::Chord(vec![Key::Control, Key::Alt, Key::Letter('M')]);
    assert_eq!(run(&mut c, &[keys]).unwrap_err(), Error::Stopped);
    assert_eq!(
        c.driver().events[2..],
        [
            Record::Up(Switch::Key(Key::Alt)),
            Record::Up(Switch::Key(Key::Control))
        ]
    );
}

#[test]
fn release_failure_still_releases_other_keys_and_reports_cleanup() {
    let stop = Stop::default();
    let mut w = TestWindow::new();
    w.cancel = Some((2, stop.clone()));
    w.fail = Some(2);
    let mut c = Controller::new(w, Speed::Balanced, stop).unwrap();
    let keys = Action::Chord(vec![Key::Shift, Key::Alt, Key::Enter]);
    assert_eq!(run(&mut c, &[keys]).unwrap_err(), Error::Cleanup);
    assert_eq!(
        c.driver().events.last(),
        Some(&Record::Up(Switch::Key(Key::Shift)))
    );
}

#[test]
fn hard_timeout_prevents_remaining_actions() {
    let mut c = controller(TestWindow::new());
    let mut actions = vec![Action::Wait(Duration::from_secs(5)); 6];
    actions.push(click(1));
    assert_eq!(run(&mut c, &actions).unwrap_err(), Error::Timeout);
    assert!(c.driver().events.is_empty());
}

#[test]
fn rejected_press_does_not_inject_a_release_into_the_new_window() {
    let mut w = TestWindow::new();
    w.fail = Some(0);
    let mut c = controller(w);
    assert_eq!(run(&mut c, &[click(1)]).unwrap_err(), Error::Delivery);
    assert!(c.driver().events.is_empty());
}

#[test]
fn failed_drag_still_releases_pressed_button_without_issuing_more_moves() {
    let mut w = TestWindow::new();
    w.fail = Some(2);
    let mut c = controller(w);
    assert_eq!(
        run(&mut c, &[drag(), click(1)]).unwrap_err(),
        Error::Delivery
    );
    assert_eq!(c.driver().events.len(), 3);
    assert_eq!(
        c.driver().events[2],
        Record::Up(Switch::Button(Button::Left, 1))
    );
}

#[test]
fn delayed_execution_on_last_tick_lands_exactly_once() {
    let mut w = TestWindow::new();
    w.lag = Duration::from_millis(300);
    let mut c = controller(w);
    let target = Point::new(-1112.25, -90.5);
    run(&mut c, &[Action::Move(target)]).unwrap();
    assert_eq!(c.driver().events, [Record::Move(target, None)]);
}

#[test]
fn stale_during_wait_does_not_click() {
    let mut c = controller(TestWindow::new());
    let now = c.driver().clock;
    let actions = [Action::Wait(Duration::from_millis(100)), click(1)];
    assert_eq!(
        c.execute("wait", now, Duration::from_millis(50), &actions)
            .unwrap_err(),
        Error::Stale
    );
    assert!(c.driver().events.is_empty());
}

#[test]
fn stale_during_hold_releases_without_second_click() {
    let mut c = controller(TestWindow::new());
    let now = c.driver().clock;
    assert_eq!(
        c.execute("double", now, Duration::from_millis(20), &[click(2)])
            .unwrap_err(),
        Error::Stale
    );
    let left = Switch::Button(Button::Left, 1);
    assert_eq!(
        c.driver().events,
        [Record::Down(left.clone()), Record::Up(left)]
    );
}

#[test]
fn modified_click_maintains_modifier_through_release() {
    let mut c = controller(TestWindow::new());
    let command = Action::Modified {
        modifiers: vec![Key::Shift],
        pointer: Box::new(click(1)),
    };
    run(&mut c, &[command]).unwrap();
    let key = Switch::Key(Key::Shift);
    let btn = Switch::Button(Button::Left, 1);
    assert_eq!(
        c.driver().events,
        [
            Record::Down(key.clone()),
            Record::Down(btn.clone()),
            Record::Up(btn),
            Record::Up(key)
        ]
    );
}

#[test]
fn user_pause_releases_drag_and_accepts_only_a_new_call_afterwards() {
    let mut w = TestWindow::new();
    w.interrupt = Some((3, Error::Paused));
    let mut c = controller(w);
    assert_eq!(run(&mut c, &[drag(), click(2)]).unwrap_err(), Error::Paused);
    assert_eq!(c.driver().events.len(), 4);
    assert_eq!(
        c.driver().events[3],
        Record::Up(Switch::Button(Button::Left, 1))
    );
    assert_eq!(run(&mut c, &[drag()]).unwrap_err(), Error::Duplicate);
    let now = c.driver().clock;
    c.execute("new-plan", now, Duration::from_secs(2), &[click(1)])
        .unwrap();
    assert_eq!(c.driver().finish, [true, false]);
}

#[test]
fn focus_interruption_releases_drag_and_keeps_the_grant() {
    let mut w = TestWindow::new();
    w.interrupt = Some((3, Error::FocusChanged));
    let mut c = controller(w);
    assert_eq!(
        run(&mut c, &[drag(), click(2)]).unwrap_err(),
        Error::FocusChanged
    );
    let button = Switch::Button(Button::Left, 1);
    assert_eq!(c.driver().events.last(), Some(&Record::Up(button)));
    let now = c.driver().now();
    c.execute("new-view", now, Duration::from_secs(5), &[click(1)])
        .unwrap();
}

#[test]
fn user_pause_cannot_override_explicit_stop() {
    let stop = Stop::default();
    let mut w = TestWindow::new();
    w.interrupt = Some((1, Error::Paused));
    let mut c = Controller::new(w, Speed::Balanced, stop.clone()).unwrap();
    assert_eq!(run(&mut c, &[click(2)]).unwrap_err(), Error::Paused);
    stop.cancel();
    assert_eq!(c.check_target(), Err(Error::Stopped));
    assert_eq!(
        c.execute(
            "later",
            c.driver().clock,
            Duration::from_secs(1),
            &[click(1)]
        )
        .unwrap_err(),
        Error::Stopped
    );
    assert_eq!(c.driver().events.len(), 2);
}
