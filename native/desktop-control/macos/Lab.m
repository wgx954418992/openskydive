#import "Driver.h"
#import "LabText.h"
#import <stdatomic.h>

static NSWindow *window;
static MYBPointer *overlay;
static atomic_bool stopped;
static BOOL automatic, interrupt, running;
static int result = 1;
static bool (*drive)(int, bool);
static NSSegmentedControl *speeds;
static NSButton *button;

// 从主队列结束自动测试时可能没有新的鼠标事件，主动唤醒 AppKit 让 run 返回。
static void stopLab(void) {
    [NSApp stop:nil];
    NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint
        modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0];
    [NSApp postEvent:wake atStart:YES];
}

static NSColor *tint(void) {
    return [NSColor colorWithSRGBRed:0.16 green:0.38 blue:0.9 alpha:1];
}

static void text(NSString *value, NSRect frame, CGFloat size, NSColor *color, BOOL centered) {
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.alignment = centered ? NSTextAlignmentCenter : NSTextAlignmentLeft;
    NSFont *font = [NSFont systemFontOfSize:size weight:size >= 20 ? NSFontWeightSemibold : NSFontWeightMedium];
    NSRect rect = NSInsetRect(frame, 0, MAX(0, (frame.size.height - (font.ascender - font.descender)) / 2.0));
    rect.size.height += 4;
    [value drawInRect:rect withAttributes:@{ NSFontAttributeName:font, NSForegroundColorAttributeName:color, NSParagraphStyleAttributeName:style }];
}

static void block(NSRect rect, NSColor *color) {
    [color setFill];
    [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:13 yRadius:13] fill];
}

@interface Trial : NSView <NSWindowDelegate> {
@public
    BOOL single, twice, right, dragging, dropped, focus, shortcut;
    CGEventFlags modifiers;
    int moves, dragCount, downs, ups, scroll, keys;
    CGPoint current;
    double dragX, lastMove;
    NSMutableArray<NSNumber *> *gaps;
    NSMutableString *typed;
    NSString *state;
}
- (void)begin:(id)sender;
- (void)reset;
@end

static Trial *trial;
@implementation Trial
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }

- (void)reset {
    single = twice = right = dragging = dropped = focus = shortcut = NO;
    moves = dragCount = downs = ups = scroll = keys = 0;
    lastMove = 0;
    gaps = [NSMutableArray array];
    modifiers = 0;
    dragX = 118;
    typed = [NSMutableString new];
    state = @"ready";
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirty {
    [[NSColor.windowBackgroundColor blendedColorWithFraction:0.065 ofColor:NSColor.secondaryLabelColor] setFill];
    NSRectFill(dirty);
    NSColor *ink = NSColor.labelColor;
    NSColor *muted = NSColor.secondaryLabelColor;
    NSColor *paper = NSColor.controlBackgroundColor;
    NSColor *good = [NSColor.systemGreenColor blendedColorWithFraction:0.25 ofColor:ink];
    text(label(@"title"), NSMakeRect(28,14,360,36), 24, ink, NO);
    text(label(@"note"), NSMakeRect(28,51,650,24), 13, muted, NO);
    NSArray *names = @[@"click", @"double", @"right"];
    BOOL passed[] = {single, twice, right};
    for (int i = 0; i < 3; ++i) {
        NSRect rect = NSMakeRect(28+i*232,92,220,76);
        block(rect, passed[i] ? [good colorWithAlphaComponent:0.12] : paper);
        NSString *title = label(names[i]);
        text(passed[i] ? [@"✓  " stringByAppendingString:title] : title, rect, 16, ink, YES);
    }
    block(NSMakeRect(28,186,684,124), paper);
    NSRect drop = NSMakeRect(537,217,148,62);
    block(drop, [muted colorWithAlphaComponent:0.09]);
    text(label(@"drop"),drop,14,muted,YES);
    NSBezierPath *track = [NSBezierPath bezierPath];
    [track moveToPoint:NSMakePoint(118,248)];
    [track lineToPoint:NSMakePoint(320,248)];
    [track moveToPoint:NSMakePoint(420,248)];
    [track lineToPoint:NSMakePoint(517,248)];
    CGFloat dashes[] = {3,5};
    [track setLineDash:dashes count:2 phase:0];
    [[muted colorWithAlphaComponent:0.35] setStroke];
    [track stroke];
    text(@"→",NSMakeRect(334,222,72,52),24,muted,YES);
    NSRect card = NSMakeRect(dragX-67,223,134,50);
    block(card,dropped ? good : tint());
    text(label(dropped ? @"done" : @"drag"),card,15,NSColor.whiteColor,YES);
    NSRect field = NSMakeRect(28,328,440,62);
    block(field,paper);
    if (focus) {
        [tint() setStroke];
        NSBezierPath *border = [NSBezierPath bezierPathWithRoundedRect:field xRadius:13 yRadius:13];
        border.lineWidth = 2;
        [border stroke];
    }
    text(typed.length ? typed : label(@"input"), NSInsetRect(field,18,0),16,typed.length ? ink : muted,NO);
    if (shortcut) text(@"⇧ ←  ✓",NSMakeRect(365,328,88,62),14,good,YES);
    block(NSMakeRect(482,328,230,62),paper);
    text([NSString stringWithFormat:@"%@   %d px",label(@"wheel"),scroll],NSMakeRect(492,328,210,62),15,ink,YES);
    text(label(state),NSMakeRect(28,426,200,32),14,[state isEqual:@"pass"] ? good : muted,NO);
}

- (void)mouseDown:(NSEvent *)e {
    downs++;
    if (current.y < 168 && current.y > 92) {
        if (current.x < 248) single = e.clickCount == 1;
        if (current.x > 260 && current.x < 480) twice = e.clickCount == 2;
    }
    if (fabs(current.x-118) < 67 && fabs(current.y-248) < 25) dragging = YES;
    focus = NSPointInRect(current, NSMakeRect(28,328,440,62));
}
- (void)mouseDragged:(NSEvent *)e {
    if (dragging) {
        dragX = current.x;
        dragCount++;
        if (interrupt && dragCount == 2) atomic_store(&stopped,true);
    }
}
- (void)mouseUp:(NSEvent *)e {
    ups++;
    if (dragging) {
        dragging = NO;
        dropped = fabs(current.x-611) < 0.01 && fabs(current.y-248) < 0.01;
    }
}
- (void)rightMouseDown:(NSEvent *)e {
    downs++;
    right = NSPointInRect(current, NSMakeRect(492,92,220,76));
}
- (void)rightMouseUp:(NSEvent *)e { ups++; }
- (void)scrollWheel:(NSEvent *)e {
    if (NSPointInRect(current,NSMakeRect(482,328,230,62))) {
        scroll -= (int)CGEventGetIntegerValueField(e.CGEvent, kCGScrollWheelEventPointDeltaAxis1);
    }
}
- (void)keyDown:(NSEvent *)e {
    keys++;
    if (!focus) return;
    if (e.keyCode == 123 && (e.modifierFlags & NSEventModifierFlagShift)) shortcut = YES;
    UniChar buffer[20];
    UniCharCount count = 0;
    CGEventKeyboardGetUnicodeString(e.CGEvent,20,&count,buffer);
    if (e.keyCode == 0 && count) [typed appendString:[NSString stringWithCharacters:buffer length:count]];
}
- (void)keyUp:(NSEvent *)e { keys--; }

- (void)begin:(id)sender {
    if (running) {
        atomic_store(&stopped,true);
        return;
    }
    [self reset];
    atomic_store(&stopped,false);
    running = YES;
    speeds.enabled = NO;
    button.title = label(@"stop");
    state = @"running";
    int speed = (int)speeds.selectedSegment;
    BOOL cancel = interrupt;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        @autoreleasepool {
            BOOL ok = drive(speed, cancel);
            dispatch_async(dispatch_get_main_queue(), ^{
                NSUInteger frames = overlay.frames;
                BOOL clean = self->downs == self->ups && !self->dragging && self->keys == 0 && self->modifiers == 0;
                NSArray *ordered = [self->gaps sortedArrayUsingSelector:@selector(compare:)];
                double median = ordered.count ? [ordered[ordered.count/2] doubleValue] : 0;
                double p95 = ordered.count ? [ordered[(ordered.count-1)*95/100] doubleValue] : 0;
                double error = hypot(overlay.position.x-415,overlay.position.y-362);
                BOOL valid = cancel ? (self->dragCount == 2 && !self->dropped && !self->single) :
                    (self->single && self->twice && self->right && self->dropped && self->scroll == 240 &&
                     [self->typed isEqual:@"Hello 世界 👋"] && self->shortcut && self->dragCount >= 2 && frames > 0 && error < 0.01);
                BOOL passed = ok && clean && valid;
                fprintf(stderr,"mode=%d interrupted=%d single=%d double=%d right=%d drag=%d/%d scroll=%d text=%d chord=%d down/up=%d/%d keys=%d moves=%d p50=%.2fms p95=%.2fms frames=%lu %s\n",
                        speed,cancel,self->single,self->twice,self->right,self->dragCount,self->dropped,
                        self->scroll,[self->typed isEqual:@"Hello 世界 👋"],self->shortcut,self->downs,self->ups,
                        self->keys,self->moves,median,p95,(unsigned long)frames,passed ? "PASS" : "FAIL");
                overlay = nil;
                running = NO;
                self->state = passed ? @"pass" : atomic_load(&stopped) ? @"stopped" : @"fail";
                speeds.enabled = YES;
                button.title = label(@"start");
                self.needsDisplay = YES;
                if (automatic) {
                    // 只导出实验窗口自己的视图，不读取桌面或其他应用。
                    NSString *path = NSProcessInfo.processInfo.environment[@"MYB_LAB_PREVIEW"];
                    if (speed == 1 && path.length) {
                        NSBitmapImageRep *rep = [self bitmapImageRepForCachingDisplayInRect:self.bounds];
                        [self cacheDisplayInRect:self.bounds toBitmapImageRep:rep];
                        [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
                    }
                    if (!passed || cancel) {
                        result = passed ? 0 : 1;
                        stopLab();
                    } else {
                        if (speed == 1) speeds.selectedSegment = 0;
                        else if (speed == 0) speeds.selectedSegment = 2;
                        else interrupt = YES;
                        [self begin:nil];
                    }
                }
            });
        }
    });
}

- (void)windowWillClose:(NSNotification *)note {
    atomic_store(&stopped,true);
    if (!automatic) result = 0;
    stopLab();
}
@end

NSWindow *myb_lab_window(void) { return window; }
void myb_lab_pointer(MYBPointer *p) { overlay = p; }
BOOL myb_lab_stopped(void) { return atomic_load(&stopped); }

/// 走真实 CGEvent 构造及 Cocoa 事件转换，只把事件交给当前测试视图。
BOOL myb_lab_deliver(CGEventRef event, CGPoint at) {
    __block BOOL ok = YES;
    dispatch_sync(dispatch_get_main_queue(), ^{
        NSEvent *e = [NSEvent eventWithCGEvent:event];
        if (!e || !running) { ok = NO; return; }
        CGEventType type = CGEventGetType(event);
        if (type != kCGEventLeftMouseDragged && type != kCGEventMouseMoved) trial->lastMove = 0;
        if (type != kCGEventKeyDown && type != kCGEventKeyUp && type != kCGEventFlagsChanged) {
            CGPoint actual = CGEventGetLocation(event);
            if (hypot(actual.x-at.x,actual.y-at.y) > 0.01) { ok = NO; return; }
            trial->current = actual;
        }
        switch (CGEventGetType(event)) {
            case kCGEventLeftMouseDragged:
            case kCGEventMouseMoved: {
                if (CGEventGetType(event) == kCGEventLeftMouseDragged) [trial mouseDragged:e];
                double now = CACurrentMediaTime();
                double dt = now - trial->lastMove;
                if (trial->lastMove > 0) [trial->gaps addObject:@(dt * 1000.0)];
                trial->lastMove = now;
                trial->moves++;
                break;
            }
            case kCGEventLeftMouseDown: [trial mouseDown:e]; break;
            case kCGEventLeftMouseUp: [trial mouseUp:e]; break;
            case kCGEventRightMouseDown: [trial rightMouseDown:e]; break;
            case kCGEventRightMouseUp: [trial rightMouseUp:e]; break;
            case kCGEventScrollWheel: [trial scrollWheel:e]; break;
            case kCGEventFlagsChanged:
                trial->modifiers = CGEventGetFlags(event) &
                    (kCGEventFlagMaskControl | kCGEventFlagMaskShift | kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand);
                break;
            case kCGEventKeyDown: [trial keyDown:e]; break;
            case kCGEventKeyUp: [trial keyUp:e]; break;
            default: fprintf(stderr, "Unexpected test event %u\n",CGEventGetType(event)); ok = NO;
        }
        trial.needsDisplay = YES;
    });
    return ok;
}

int myb_lab_run(bool selfTest, bool (*work)(int, bool)) {
    @autoreleasepool {
        automatic = selfTest;
        drive = work;
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:automatic ? NSApplicationActivationPolicyAccessory : NSApplicationActivationPolicyRegular];
        window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,740,484)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
            backing:NSBackingStoreBuffered defer:NO];
        window.releasedWhenClosed = NO;
        window.title = label(@"title");
        trial = [[Trial alloc] initWithFrame:window.contentView.bounds];
        [trial reset];
        window.contentView = trial;
        window.delegate = trial;
        speeds = [NSSegmentedControl segmentedControlWithLabels:@[label(@"slow"),label(@"normal"),label(@"fast")]
            trackingMode:NSSegmentSwitchTrackingSelectOne target:nil action:nil];
        speeds.frame = NSMakeRect(236,426,306,32);
        speeds.selectedSegment = 1;
        [trial addSubview:speeds];
        button = [NSButton buttonWithTitle:label(@"start") target:trial action:@selector(begin:)];
        button.frame = NSMakeRect(552,422,164,40);
        button.bezelStyle = NSBezelStyleRounded;
        button.bezelColor = tint();
        button.keyEquivalent = @"\r";
        [trial addSubview:button];
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown | NSEventMaskLeftMouseDown | NSEventMaskScrollWheel
            handler:^NSEvent *(NSEvent *event) {
                if (running && event.window == window &&
                    (!automatic || (event.type == NSEventTypeKeyDown && event.keyCode == 53))) {
                    atomic_store(&stopped,true);
                    return nil;
                }
                return event;
            }];
        [window center];
        if (automatic) {
            [window orderFrontRegardless];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 180 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [trial begin:nil]; });
        } else {
            [window makeKeyAndOrderFront:nil];
            [NSApp activate];
        }
        [NSApp run];
        return result;
    }
}
