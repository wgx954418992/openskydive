#import "Driver.h"

/// 本地悬浮层、视频和截图共用同一条轮廓。调用方把原点放在箭头尖端，Y 轴向下。
void myb_draw_pointer(CGContextRef ctx) {
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1.5), 3, [NSColor colorWithWhite:0 alpha:0.34].CGColor);
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, 0, 0);
    CGContextAddCurveToPoint(ctx, 0.7, -0.7, 1.6, -0.8, 3.1, -0.4);
    CGContextAddLineToPoint(ctx, 15.5, 3.7);
    CGContextAddCurveToPoint(ctx, 18.4, 4.7, 18.3, 8.3, 15.3, 9.1);
    CGContextAddLineToPoint(ctx, 11.7, 10.2);
    CGContextAddCurveToPoint(ctx, 10.8, 10.5, 10.4, 10.9, 10.1, 12);
    CGContextAddLineToPoint(ctx, 9.2, 15.4);
    CGContextAddCurveToPoint(ctx, 8.4, 18.5, 4.7, 18.6, 3.7, 15.6);
    CGContextAddLineToPoint(ctx, -0.4, 3.1);
    CGContextAddCurveToPoint(ctx, -0.9, 1.7, -0.7, 0.7, 0, 0);
    CGContextClosePath(ctx);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineWidth(ctx, 1.65);
    CGContextSetGrayFillColor(ctx, 0, 1);
    CGContextSetGrayStrokeColor(ctx, 1, 1);
    CGContextDrawPath(ctx, kCGPathFillStroke);
    CGContextRestoreGState(ctx);
}

/// 只在主线程更新。轨迹按绝对时间采样，弹簧和拖尾按 1 ms 的小步长推进。
@implementation MYBPointer {
    CADisplayLink *_link;
    CGPoint _from, _to, _position, _trail;
    double _started, _duration, _simulated, _ripple, _strength, _velocity;
    BOOL _drag, _down, _visible;
    NSUInteger _frames;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return NO; }
- (NSUInteger)frames { return _frames; }
- (CGPoint)position { return _position; }

- (void)wake {
    if (!_link) {
        _link = [self displayLinkWithTarget:self selector:@selector(tick:)];
        [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
    _link.paused = NO;
}

- (CGPoint)sample:(double)now {
    double u = _duration > 0 ? (now - _started) / _duration : 1;
    double p = myb_curve(u, _drag);
    return CGPointMake(_from.x + (_to.x - _from.x) * p, _from.y + (_to.y - _from.y) * p);
}

- (void)moveFrom:(CGPoint)from to:(CGPoint)to duration:(double)seconds drag:(BOOL)drag started:(double)started {
    if (!_visible || started - _simulated > 0.12) {
        _trail = from;
        _simulated = started;
    }
    _visible = YES;
    _from = from;
    _to = to;
    _duration = seconds;
    _started = started;
    _drag = drag;
    [self wake];
}

- (void)press:(BOOL)down at:(CGPoint)at {
    _down = down;
    _visible = YES;
    _to = _from = _position = at;
    _duration = 0;
    if (down) _ripple = CACurrentMediaTime();
    [self wake];
}

- (void)tick:(CADisplayLink *)link {
    double now = CACurrentMediaTime();
    if (now - _simulated > 0.120) {
        _simulated = now - 0.120;
        _trail = [self sample:_simulated];
        _velocity = 0;
    }
    while (_simulated + 0.001 <= now) {
        _simulated += 0.001;
        CGPoint p = [self sample:_simulated];
        _trail.x += (p.x - _trail.x) * 0.075;
        _trail.y += (p.y - _trail.y) * 0.075;
        _velocity += ((_down - _strength) * 1300 - 55 * _velocity) * 0.001;
        _strength += _velocity * 0.001;
    }
    _position = [self sample:now];
    _frames++;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.needsDisplay = YES;
    [CATransaction commit];
    if (now >= _started + _duration && now >= _ripple + 0.28 &&
        hypot(_trail.x - _position.x, _trail.y - _position.y) < 0.1 &&
        fabs(_strength - _down) < 0.002 && fabs(_velocity) < 0.05) {
        link.paused = YES;
    }
}

- (void)drawRect:(NSRect)dirty {
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    CGContextClearRect(ctx, dirty);
    if (!_visible) return;
    NSColor *blue = [NSColor colorWithSRGBRed:0.14 green:0.35 blue:0.94 alpha:1];
    CGFloat x = _position.x, y = _position.y;
    CGFloat d = hypot(_trail.x - x, _trail.y - y);
    if (d > 1) {
        CGFloat k = MIN(1.0, 40.0 / d);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        for (int i = 1; i <= 9; i++) {
            CGFloat t = k * i / 9.0;
            CGContextSetLineWidth(ctx, 13 - i);
            CGContextSetStrokeColorWithColor(ctx, [blue colorWithAlphaComponent:0.055].CGColor);
            CGContextMoveToPoint(ctx, x + 5, y + 6);
            CGContextAddLineToPoint(ctx, x + 5 + (_trail.x - x) * t, y + 6 + (_trail.y - y) * t);
            CGContextStrokePath(ctx);
        }
    }
    double t = (CACurrentMediaTime() - _ripple) / 0.28;
    if (t >= 0 && t < 1) {
        CGFloat r = 6 + 19 * (1 - (1-t)*(1-t));
        CGContextSetStrokeColorWithColor(ctx, [blue colorWithAlphaComponent:(1-t)*0.9].CGColor);
        CGContextSetLineWidth(ctx, 2.2);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(x-r, y-r, 2*r, 2*r));
    }
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, x, y);
    CGFloat scale = 1 - 0.17 * _strength;
    CGContextScaleCTM(ctx, scale, scale);
    myb_draw_pointer(ctx);
    CGContextRestoreGState(ctx);
}

- (void)stop {
    [_link invalidate];
    _link = nil;
    _visible = NO;
    _down = NO;
    _velocity = _strength = _ripple = 0;
    self.needsDisplay = YES;
}
@end
