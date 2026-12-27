//! 单个已授权目标的桌面输入。没有网络入口，调用方负责授权、绑定目标与提供最新画面。

mod motion;
pub use motion::{from_image, progress, Motion, Point, Rect, Speed, Tile};

#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(windows)]
pub mod windows;

use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use unicode_segmentation::UnicodeSegmentation;

const TICK: Duration = Duration::from_millis(8);
const PRESS: Duration = Duration::from_millis(32);
const TEXT_EDGE: Duration = Duration::from_micros(250);
const MAX_BATCH: Duration = Duration::from_secs(30);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    Geometry,
    InvalidAction,
    Stale,
    Duplicate,
    Stopped,
    Busy,
    Timeout,
    Permission,
    TargetChanged,
    SecureInput,
    FocusChanged,
    ScreenChanged,
    UserInput,
    Paused,
    Delivery,
    Cleanup,
    Capture,
    Unsupported,
}

pub type Result<T> = std::result::Result<T, Error>;

#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Button {
    Left,
    Right,
    Middle,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Key {
    Control,
    Shift,
    Alt,
    Meta,
    Enter,
    Tab,
    Escape,
    Space,
    Backspace,
    Delete,
    Left,
    Right,
    Up,
    Down,
    Home,
    End,
    PageUp,
    PageDown,
    Letter(char),
    Digit(u8),
}

impl Key {
    fn modifier(self) -> bool {
        matches!(self, Self::Control | Self::Shift | Self::Alt | Self::Meta)
    }

    /// 两端共用按键顺序，文字输入不走物理键位映射。
    pub fn index(self) -> usize {
        match self {
            Self::Control => 0,
            Self::Shift => 1,
            Self::Alt => 2,
            Self::Meta => 3,
            Self::Enter => 4,
            Self::Tab => 5,
            Self::Escape => 6,
            Self::Space => 7,
            Self::Backspace => 8,
            Self::Delete => 9,
            Self::Left => 10,
            Self::Right => 11,
            Self::Up => 12,
            Self::Down => 13,
            Self::Home => 14,
            Self::End => 15,
            Self::PageUp => 16,
            Self::PageDown => 17,
            Self::Letter(c) if c.is_ascii_alphabetic() => {
                18 + c.to_ascii_lowercase() as usize - 'a' as usize
            }
            Self::Digit(n @ 0..=9) => 44 + usize::from(n),
            _ => usize::MAX,
        }
    }
}

/// 坐标均为桌面坐标。拖动路径含起点和终点，滚动正值表示向右、向下。
#[derive(Debug, Clone)]
pub enum Action {
    Move(Point),
    /// 修饰键只在一个完整的鼠标动作期间保持。
    Modified {
        modifiers: Vec<Key>,
        pointer: Box<Action>,
    },
    Click {
        at: Point,
        button: Button,
        count: u8,
    },
    Drag {
        path: Vec<Point>,
        button: Button,
    },
    Scroll {
        at: Point,
        dx: i32,
        dy: i32,
    },
    Text(String),
    Chord(Vec<Key>),
    Wait(Duration),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Switch {
    Button(Button, u8),
    Key(Key),
    Unicode(Vec<u16>),
}

#[derive(Clone, Copy, Debug)]
pub enum Event<'a> {
    Move(Option<Button>),
    Down(&'a Switch),
    Up(&'a Switch),
    Scroll(i32, i32),
}

/// 一次驱动实例绑定一个窗口。guard 在每次物理操作前检查接管、焦点与窗口几何。
/// send 返回按下失败时必须确保该次没有遗留按键。释放操作不能再被取消或失焦挡住。
pub trait Driver {
    fn bounds(&self) -> Rect;
    fn cursor(&self) -> Point;
    fn guard(&mut self, at: Option<Point>) -> Result<()>;
    fn send(&mut self, at: Point, event: Event<'_>) -> Result<()>;
    /// 返回 true 表示该组合由操作系统处理，不再向原窗口重复发送。
    fn system_chord(&mut self, _keys: &[Key]) -> Result<bool> {
        Ok(false)
    }
    fn present(&mut self, _motion: Motion) {}
    fn finish(&mut self, _aborted: bool) {}
    fn now(&self) -> Instant {
        Instant::now()
    }
    fn sleep(&mut self, time: Duration) {
        std::thread::sleep(time)
    }
}

#[derive(Clone, Default)]
pub struct Stop(Arc<AtomicBool>);

impl Stop {
    pub fn cancel(&self) {
        self.0.store(true, Ordering::Release);
    }
    pub fn cancelled(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Report {
    pub completed: usize,
    pub events: usize,
    pub elapsed: Duration,
    pub position: Point,
}

/// 一次授权会话内的批次只能按顺序提交。发生取消或目标变化后需重新绑定窗口。
pub struct Controller<D: Driver> {
    driver: D,
    stop: Stop,
    seen: HashSet<String>,
    position: Point,
    held: Vec<Switch>,
    deadline: Instant,
    deadline_error: Error,
    events: usize,
    pub speed: Speed,
    pub minimum_move: Duration,
}

impl<D: Driver> Controller<D> {
    pub fn new(mut driver: D, speed: Speed, stop: Stop) -> Result<Self> {
        if stop.cancelled() {
            return Err(Error::Stopped);
        }
        let bounds = driver.bounds();
        if !bounds.valid() {
            return Err(Error::Geometry);
        }
        match driver.guard(None) {
            Ok(()) | Err(Error::Paused) => {}
            Err(error) => return Err(error),
        }
        let cursor = driver.cursor();
        let position = if bounds.contains(cursor) {
            cursor
        } else {
            bounds.center()
        };
        let deadline = driver.now();
        Ok(Self {
            driver,
            speed,
            minimum_move: Duration::ZERO,
            stop,
            deadline,
            deadline_error: Error::Timeout,
            position,
            seen: HashSet::new(),
            held: Vec::with_capacity(5),
            events: 0,
        })
    }

    pub fn driver(&self) -> &D {
        &self.driver
    }

    /// 在没有新指令时也能发现用户接管，及时释放独立光标。
    pub fn check_target(&mut self) -> Result<()> {
        if self.stop.cancelled() {
            return Err(Error::Stopped);
        }
        self.driver.guard(None)
    }

    /// 观察时间必须来自本机单调时钟，不能使用模型或网络对端提供的时间。
    pub fn execute(
        &mut self,
        call_id: &str,
        observed: Instant,
        max_age: Duration,
        actions: &[Action],
    ) -> Result<Report> {
        if self.stop.cancelled() {
            return Err(Error::Stopped);
        }
        if call_id.trim().is_empty()
            || call_id.len() > 256
            || actions.is_empty()
            || actions.len() > 64
        {
            return Err(Error::InvalidAction);
        }
        if self.seen.len() >= 8192 {
            return Err(Error::Busy);
        }
        if !self.seen.insert(call_id.to_owned()) {
            return Err(Error::Duplicate);
        }
        for action in actions {
            self.validate(action)?;
        }
        let started = self.driver.now();
        if started
            .checked_duration_since(observed)
            .is_none_or(|age| age > max_age)
        {
            return Err(Error::Stale);
        }
        // 授权、移动和等待都消耗观察的时效。不能先通过校验，再等很久按旧坐标点击。
        self.deadline = started + MAX_BATCH;
        self.deadline_error = Error::Timeout;
        if let Some(expiry) = observed.checked_add(max_age) {
            if expiry < self.deadline {
                self.deadline = expiry;
                self.deadline_error = Error::Stale;
            }
        }
        self.events = 0;
        for action in actions {
            if let Err(error) = self.check(None).and_then(|_| self.perform(action)) {
                let released = self.release();
                if !matches!(error, Error::Paused | Error::Stale | Error::FocusChanged)
                    || released.is_err()
                {
                    self.stop.cancel();
                }
                self.driver.finish(true);
                released?;
                return Err(error);
            }
        }
        self.driver.finish(false);
        Ok(Report {
            completed: actions.len(),
            events: self.events,
            elapsed: self.driver.now() - started,
            position: self.position,
        })
    }

    fn validate(&self, action: &Action) -> Result<()> {
        let inside = |p: &Point| self.driver.bounds().contains(*p);
        match action {
            Action::Move(at) | Action::Click { at, .. } | Action::Scroll { at, .. }
                if !inside(at) =>
            {
                Err(Error::Geometry)
            }
            Action::Click { count, .. } if !matches!(count, 1 | 2) => Err(Error::InvalidAction),
            Action::Drag { path, .. } if !(2..=512).contains(&path.len()) => {
                Err(Error::InvalidAction)
            }
            Action::Drag { path, .. } if !path.iter().all(inside) => Err(Error::Geometry),
            Action::Drag { path, .. } if path.iter().all(|p| p.distance(path[0]) < 1.0) => {
                Err(Error::InvalidAction)
            }
            Action::Scroll { dx, dy, .. }
                if (dx == &0 && dy == &0) || dx.unsigned_abs().max(dy.unsigned_abs()) > 10000 =>
            {
                Err(Error::InvalidAction)
            }
            Action::Wait(t) if *t > Duration::from_secs(5) => Err(Error::InvalidAction),
            Action::Modified { modifiers, pointer } => {
                if !matches!(
                    **pointer,
                    Action::Move(_)
                        | Action::Click { .. }
                        | Action::Drag { .. }
                        | Action::Scroll { .. }
                ) || modifiers.is_empty()
                    || modifiers.len() > 4
                    || modifiers
                        .iter()
                        .enumerate()
                        .any(|(i, k)| !k.modifier() || modifiers[..i].contains(k))
                {
                    return Err(Error::InvalidAction);
                }
                self.validate(pointer)
            }
            Action::Chord(keys) => {
                let Some((last, mods)) = keys.split_last() else {
                    return Err(Error::InvalidAction);
                };
                if keys.len() > 5
                    || last.modifier()
                    || last.index() >= 54
                    || mods
                        .iter()
                        .enumerate()
                        .any(|(i, k)| !k.modifier() || mods[..i].contains(k))
                {
                    return Err(Error::InvalidAction);
                }
                Ok(())
            }
            Action::Text(s)
                if s.is_empty()
                    || s.len() > 16384
                    || s.chars().any(char::is_control)
                    || s.graphemes(true).any(|g| g.encode_utf16().count() > 20) =>
            {
                Err(Error::InvalidAction)
            }
            _ => Ok(()),
        }
    }

    fn check(&mut self, at: Option<Point>) -> Result<()> {
        if self.stop.cancelled() {
            return Err(Error::Stopped);
        }
        if self.driver.now() >= self.deadline {
            return Err(self.deadline_error);
        }
        self.driver.guard(at)?;
        if self.driver.now() >= self.deadline {
            return Err(self.deadline_error);
        }
        if self.stop.cancelled() {
            return Err(Error::Stopped);
        }
        Ok(())
    }

    fn wait(&mut self, duration: Duration) -> Result<()> {
        let end = self.driver.now() + duration;
        loop {
            let now = self.driver.now();
            if now >= end {
                return Ok(());
            }
            self.driver.sleep((end - now).min(TICK));
            self.check(None)?;
        }
    }

    fn perform(&mut self, action: &Action) -> Result<()> {
        match action {
            Action::Move(p) => self.move_to(*p, None),
            Action::Modified { modifiers, pointer } => {
                for key in modifiers {
                    self.down(Switch::Key(*key))?;
                }
                self.perform(pointer)?;
                for _ in modifiers {
                    self.up()?;
                }
                Ok(())
            }
            Action::Click { at, button, count } => {
                self.move_to(*at, None)?;
                for n in 1..=*count {
                    if n == 2 {
                        self.wait(PRESS)?;
                    }
                    self.down(Switch::Button(*button, n))?;
                    self.wait(PRESS)?;
                    self.up()?;
                }
                Ok(())
            }
            Action::Drag { path, button } => {
                self.move_to(path[0], None)?;
                self.down(Switch::Button(*button, 1))?;
                self.wait(PRESS)?;
                for p in &path[1..] {
                    self.move_to(*p, Some(*button))?;
                }
                self.up()
            }
            Action::Scroll { at, dx, dy } => {
                self.move_to(*at, None)?;
                self.check(Some(*at))?;
                self.driver.send(*at, Event::Scroll(*dx, *dy))?;
                self.events += 1;
                Ok(())
            }
            Action::Text(text) => {
                for g in text.graphemes(true) {
                    self.down(Switch::Unicode(g.encode_utf16().collect()))?;
                    self.wait(TEXT_EDGE)?;
                    self.up()?;
                    self.wait(TEXT_EDGE)?;
                }
                Ok(())
            }
            Action::Chord(keys) => {
                if self.driver.system_chord(keys)? {
                    self.events += 2;
                    return Ok(());
                }
                for key in keys {
                    self.down(Switch::Key(*key))?;
                }
                self.wait(PRESS)?;
                while !self.held.is_empty() {
                    self.up()?;
                }
                Ok(())
            }
            Action::Wait(duration) => self.wait(*duration),
        }
    }

    fn move_to(&mut self, to: Point, button: Option<Button>) -> Result<()> {
        self.check(Some(to))?;
        let mut motion = Motion::new(self.position, to, self.speed, button.is_some());
        if button.is_none() {
            motion.duration = motion.duration.max(self.minimum_move);
        }
        if self.position == to {
            return Ok(());
        }
        let start = self.driver.now();
        if motion.duration > self.deadline.saturating_duration_since(start) {
            return Err(self.deadline_error);
        }
        self.driver.present(motion);
        loop {
            let now = self.driver.now();
            let remaining = motion.duration.saturating_sub(now - start);
            if !remaining.is_zero() {
                self.driver.sleep(remaining.min(TICK));
            }
            self.check(None)?;
            let elapsed = self.driver.now() - start;
            let next = motion.sample(elapsed);
            if elapsed >= motion.duration || button.is_some() {
                self.check(Some(next))?;
            }
            self.driver.send(next, Event::Move(button))?;
            self.position = next;
            self.events += 1;
            if elapsed >= motion.duration {
                return Ok(());
            }
        }
    }

    fn down(&mut self, input: Switch) -> Result<()> {
        self.check(matches!(input, Switch::Button(..)).then_some(self.position))?;
        self.driver.send(self.position, Event::Down(&input))?;
        self.held.push(input);
        self.events += 1;
        Ok(())
    }

    fn up(&mut self) -> Result<()> {
        self.check(matches!(self.held.last(), Some(Switch::Button(..))).then_some(self.position))?;
        self.driver
            .send(self.position, Event::Up(self.held.last().unwrap()))?;
        self.held.pop();
        self.events += 1;
        Ok(())
    }

    fn release(&mut self) -> Result<()> {
        let mut failed = false;
        while let Some(held) = self.held.pop() {
            if self.driver.send(self.position, Event::Up(&held)).is_err() {
                failed = true;
            }
        }
        if failed {
            Err(Error::Cleanup)
        } else {
            Ok(())
        }
    }
}

impl<D: Driver> Drop for Controller<D> {
    fn drop(&mut self) {
        if !self.held.is_empty() {
            let _ = self.release();
            self.driver.finish(true);
        }
    }
}
