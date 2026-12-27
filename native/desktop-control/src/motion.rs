//! 桌面坐标均从左上角起算。Mac 使用点，Windows 使用开启每屏 DPI 感知后的物理像素。

use crate::{Error, Result};
use std::time::Duration;

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

impl Point {
    pub const fn new(x: f64, y: f64) -> Self {
        Self { x, y }
    }

    pub fn distance(self, to: Self) -> f64 {
        (self.x - to.x).hypot(self.y - to.y)
    }

    pub fn between(self, to: Self, t: f64) -> Self {
        if t >= 1.0 {
            return to;
        }
        Self::new(self.x + (to.x - self.x) * t, self.y + (to.y - self.y) * t)
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub fn valid(self) -> bool {
        [self.x, self.y, self.width, self.height]
            .iter()
            .all(|n| n.is_finite() && n.abs() < 1e7)
            && self.width >= 1.0
            && self.height >= 1.0
    }

    pub fn contains(self, p: Point) -> bool {
        p.x >= self.x && p.y >= self.y && p.x < self.x + self.width && p.y < self.y + self.height
    }

    pub fn center(self) -> Point {
        Point::new(self.x + self.width / 2.0, self.y + self.height / 2.0)
    }
}

/// pixels 为截图中真正显示内容的区域，排除留黑、边框和其他屏幕，desktop 为对应屏幕区域。
#[derive(Clone, Copy, Debug)]
pub struct Tile {
    pub pixels: Rect,
    pub desktop: Rect,
}

/// 单张窗口截图使用一个区域，拼接图按各屏实际尺寸换算，拒绝重叠命中和空洞。
pub fn from_image(tiles: &[Tile], x: u32, y: u32) -> Result<Point> {
    let sample = Point::new(f64::from(x) + 0.5, f64::from(y) + 0.5);
    let mut hit = None;
    for tile in tiles {
        let src = tile.pixels;
        let dst = tile.desktop;
        if !src.valid() || !dst.valid() {
            return Err(Error::Geometry);
        }
        if src.contains(sample) {
            if hit.is_some() {
                return Err(Error::Geometry);
            }
            let axis = |pos: f64, origin: f64, size: f64, extent: f64| {
                ((pos - origin) * extent / size).floor().min(extent - 1.0)
            };
            hit = Some(Point::new(
                dst.x + axis(sample.x, src.x, src.width, dst.width),
                dst.y + axis(sample.y, src.y, src.height, dst.height),
            ));
        }
    }
    hit.ok_or(Error::Geometry)
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Speed {
    Deliberate,
    #[default]
    Balanced,
    Fast,
}

#[derive(Clone, Copy, Debug)]
pub struct Motion {
    pub from: Point,
    pub to: Point,
    pub duration: Duration,
    pub dragging: bool,
}

impl Motion {
    /// 600 点是普通移动对数时长的校准距离；拖动按路径分段走，不能跳过拐点。
    pub fn new(from: Point, to: Point, speed: Speed, dragging: bool) -> Self {
        let d = from.distance(to);
        let rate = match speed {
            Speed::Deliberate => 2600.0,
            Speed::Balanced => 5200.0,
            Speed::Fast => 0.0,
        };
        let seconds = if d == 0.0 || (rate == 0.0 && !dragging) {
            0.0
        } else if dragging {
            // 即使开启 Fast，拖动也要给目标应用识别手势的时间。
            (d / if rate > 0.0 { rate } else { 5200.0 }).max(0.016)
        } else {
            600.0 * (d / 100.0).ln_1p() / (rate * 7.0_f64.ln())
        };
        Self {
            from,
            to,
            dragging,
            duration: Duration::try_from_secs_f64(seconds).unwrap_or(Duration::MAX),
        }
    }

    pub fn sample(self, elapsed: Duration) -> Point {
        if elapsed >= self.duration {
            return self.to;
        }
        let u = elapsed.as_secs_f64() / self.duration.as_secs_f64();
        self.from.between(self.to, progress(u, self.dragging))
    }
}

/// 输入和绘制共享同一条曲线，但取样时钟独立。
pub fn progress(time: f64, dragging: bool) -> f64 {
    let t = time.clamp(0.0, 1.0);
    if dragging {
        t * t * (3.0 - 2.0 * t)
    } else {
        let k = 7.0 * t;
        (1.0 - (1.0 + k) * (-k).exp()) / (1.0 - 8.0 * (-7.0_f64).exp())
    }
}
