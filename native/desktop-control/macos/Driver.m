#import "Driver.h"
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <stdatomic.h>

enum { Separate = 0, System = 1, Lab = 2, Display = 3 };
enum { Permission = 1, TargetChanged, UserInput, Busy, Capture, Unsupported, Delivery, Paused, SecureInput, FocusChanged, ScreenChanged };
static atomic_bool occupied = false;

typedef struct {
    pid_t pid;
    CGWindowID number;
    CGRect rect;
} MYBHit;

@interface MYBTarget : NSObject {
@public
    pid_t pid;
    CGWindowID number;
    CGRect rect;
    int mode;
    CGEventSourceRef source;
    dispatch_source_t timer;
    dispatch_semaphore_t wake;
    CGEventFlags flags;
    int64_t tag;
    CGPoint last;
    MYBHit mouseTarget;
    pid_t keyTarget;
    atomic_bool interrupted;
    atomic_bool userHolding;
    atomic_uint_fast64_t resumeAt;
    NSPanel *panel;
    MYBPointer *pointer;
    NSRunningApplication *app;
    id inputMonitor, localMonitor, activationMonitor;
    CGWindowID overlayID;
    NSData *imageData;
    AXUIElementRef ax, focus, boundWindow, system;
    BOOL typed;
}
@end

@implementation MYBTarget
- (void)dealloc {
    if (timer) dispatch_source_cancel(timer);
    if (source) CFRelease(source);
    if (ax) CFRelease(ax);
    if (system) CFRelease(system);
    if (boundWindow) CFRelease(boundWindow);
    if (focus) CFRelease(focus);
}
@end

/// 控制器串行使用单次定时器，空闲时无周期唤醒。计时误差由轨迹采样补偿。
void myb_wait(void *raw, uint64_t nanos) {
    MYBTarget *t = (__bridge MYBTarget *)raw;
    dispatch_source_set_timer(t->timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)nanos), DISPATCH_TIME_FOREVER, 0);
    dispatch_semaphore_wait(t->wake, DISPATCH_TIME_FOREVER);
}

static CGRect focusedFrame(MYBTarget *t) {
    CFTypeRef pos = NULL, size = NULL;
    CGPoint origin = CGPointZero;
    CGSize dimensions = CGSizeZero;
    BOOL ok = AXUIElementCopyAttributeValue(t->boundWindow,kAXPositionAttribute,&pos) == kAXErrorSuccess &&
        AXUIElementCopyAttributeValue(t->boundWindow,kAXSizeAttribute,&size) == kAXErrorSuccess &&
        pos && size && CFGetTypeID(pos) == AXValueGetTypeID() && CFGetTypeID(size) == AXValueGetTypeID() &&
        AXValueGetValue(pos,kAXValueCGPointType,&origin) && AXValueGetValue(size,kAXValueCGSizeType,&dimensions);
    if (pos) CFRelease(pos);
    if (size) CFRelease(size);
    CGRect focused = (CGRect){origin,dimensions};
    return ok ? focused : CGRectNull;
}

/// 取系统报告的窗口顺序。被其他窗口挡住时拒绝点击，绝不尝试激活其他目标。
static BOOL locate(MYBTarget *t, BOOL bind, const CGPoint *hit) {
    if (!t->app.active || t->app.terminated) return NO;
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    // 同进程的提示条和浮层也可能位于普通窗口层，不能用层级代替焦点窗口的身份。
    CGRect focused = bind ? focusedFrame(t) : t->rect;
    if (CGRectIsEmpty(focused)) return NO;
    for (NSDictionary *window in windows) {
        if ([window[(__bridge NSString *)kCGWindowAlpha] doubleValue] <= 0) continue;
        CGRect frame;
        CFDictionaryRef bounds = (__bridge CFDictionaryRef)window[(__bridge NSString *)kCGWindowBounds];
        if (!bounds || !CGRectMakeWithDictionaryRepresentation(bounds, &frame)) continue;
        CGWindowID wid = [window[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
        pid_t owner = [window[(__bridge NSString *)kCGWindowOwnerPID] intValue];
        if (owner == t->pid && wid == t->number) {
            if (!CGRectEqualToRect(frame, focused)) return NO;
            if (bind) t->rect = frame;
            return !hit || CGRectContainsPoint(frame, *hit);
        }
        if (owner == t->pid && CGRectEqualToRect(frame, focused)) return NO;
        if (wid != t->overlayID && hit && CGRectContainsPoint(frame, *hit)) {
            return NO;
        }
    }
    return NO;
}

static BOOL sameWindow(MYBTarget *t) {
    CFTypeRef current = NULL;
    if (AXUIElementCopyAttributeValue(t->ax, kAXFocusedWindowAttribute, &current) != kAXErrorSuccess || !current) return NO;
    BOOL same = !t->boundWindow || CFEqual(current, t->boundWindow);
    if (!t->boundWindow) t->boundWindow = (AXUIElementRef)CFRetain(current);
    CFRelease(current);
    return same;
}

static int checkFocus(MYBTarget *t) {
    CFTypeRef current = NULL;
    AXError result = AXUIElementCopyAttributeValue(t->ax, kAXFocusedUIElementAttribute, &current);
    // 有些绘制区只暴露焦点窗口。仅在刚核对过该窗口且系统未保护输入时允许按窗口绑定。
    // 本段输入一旦绑定具体控件，后续读不到它也不能降为窗口校验。
    if (result == kAXErrorNoValue && !current && t->boundWindow) {
        if (!t->focus) t->focus = (AXUIElementRef)CFRetain(t->boundWindow);
        return CFEqual(t->focus, t->boundWindow) ? 0 : FocusChanged;
    }
    if (result != kAXErrorSuccess || !current) return FocusChanged;
    CFTypeRef role = NULL;
    BOOL ok = AXUIElementCopyAttributeValue(current, kAXSubroleAttribute, &role) == kAXErrorSuccess;
    BOOL secure = ok && role && CFEqual(role, kAXSecureTextFieldSubrole);
    if (role) CFRelease(role);
    BOOL same = !t->focus || CFEqual(current, t->focus);
    if (!t->focus) t->focus = (AXUIElementRef)CFRetain(current);
    CFRelease(current);
    if (secure) return SecureInput;
    return same ? 0 : FocusChanged;
}

/// 菜单、搜索栏和浮动面板能独立持有键盘焦点。前台应用并不总是键盘接收者。
static pid_t keyboardOwner(MYBTarget *t) {
    if (!t->system) {
        t->system = AXUIElementCreateSystemWide();
        if (!t->system) return 0;
        AXUIElementSetMessagingTimeout(t->system,0.05);
    }
    CFTypeRef app = NULL;
    pid_t owner = 0;
    if (AXUIElementCopyAttributeValue(t->system,kAXFocusedApplicationAttribute,&app) == kAXErrorSuccess && app) {
        if (CFGetTypeID(app) == AXUIElementGetTypeID()) AXUIElementGetPid((AXUIElementRef)app,&owner);
        CFRelease(app);
    }
    return owner;
}

static BOOL displayFocus(MYBTarget *t) {
    pid_t owner = keyboardOwner(t);
    if (owner <= 0 || owner == getpid()) return NO;
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:owner];
    if (!app || app.terminated) return NO;
    if (t->ax && t->app.processIdentifier != app.processIdentifier) return NO;
    if (!t->ax) {
        t->app = app;
        t->ax = AXUIElementCreateApplication(app.processIdentifier);
        if (!t->ax) return NO;
        AXUIElementSetMessagingTimeout(t->ax, 0.05);
    }
    if (!sameWindow(t)) return NO;
    CGRect focused = focusedFrame(t);
    return !CGRectIsEmpty(focused) && CGRectContainsRect(t->rect,focused);
}

static void clearElement(MYBTarget *t) {
    if (t->focus) { CFRelease(t->focus); t->focus = NULL; }
}

static void clearFocus(MYBTarget *t) {
    clearElement(t);
    if (t->mode == Display) {
        if (t->boundWindow) { CFRelease(t->boundWindow); t->boundWindow = NULL; }
        if (t->ax) { CFRelease(t->ax); t->ax = NULL; }
        t->app = nil;
    }
}

/// 独立指针不移动系统光标。按当前窗口顺序确定鼠标接收者，拖动和释放沿用按下时的目标。
static BOOL displayHit(MYBTarget *t, CGPoint p, MYBHit *hit) {
    if (!CGRectContainsPoint(t->rect,p)) return NO;
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly,kCGNullWindowID));
    for (NSDictionary *item in windows) {
        CGWindowID wid = [item[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
        if (!wid || wid == t->overlayID || [item[(__bridge NSString *)kCGWindowAlpha] doubleValue] <= 0) continue;
        CGRect bounds;
        CFDictionaryRef box = (__bridge CFDictionaryRef)item[(__bridge NSString *)kCGWindowBounds];
        if (!box || !CGRectMakeWithDictionaryRepresentation(box,&bounds) || !CGRectContainsPoint(bounds,p)) continue;
        pid_t owner = [item[(__bridge NSString *)kCGWindowOwnerPID] intValue];
        if (owner <= 0 || owner == getpid()) return NO;
        if (hit) *hit = (MYBHit){owner,wid,bounds};
        return YES;
    }
    return NO;
}

static uint64_t monotonicMilliseconds(void) {
    return (uint64_t)(CACurrentMediaTime() * 1000);
}

/// 独立指针只监听用户按下的 Esc。共用系统指针时仍需让出物理键鼠。
static void handleInput(MYBTarget *t, NSEvent *event) {
    if (!t || (event.CGEvent && CGEventGetIntegerValueField(event.CGEvent, kCGEventSourceUserData) == t->tag)) return;
    if (event.type == NSEventTypeKeyDown && event.keyCode == kVK_Escape) {
        atomic_store(&t->interrupted, true);
        return;
    }
    if (t->mode != System) return;
    BOOL keyboard = event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp || event.type == NSEventTypeFlagsChanged;
    atomic_store(&t->resumeAt, monotonicMilliseconds() + (keyboard ? 850 : 500));
    NSEventModifierFlags modifierMask = NSEventModifierFlagShift | NSEventModifierFlagControl |
        NSEventModifierFlagOption | NSEventModifierFlagCommand;
    atomic_store(&t->userHolding, NSEvent.pressedMouseButtons != 0 || (event.modifierFlags & modifierMask) != 0);
}

static BOOL systemPointerBusy(MYBTarget *t) {
    if (t->mode != System) return NO;
    if (atomic_load(&t->resumeAt) > monotonicMilliseconds()) return YES;
    if (!atomic_load(&t->userHolding)) return NO;
    // A release can happen outside the app. Confirm the current state rather than waiting forever.
    CGEventFlags flags = CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState);
    return (flags & (kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand | kCGEventFlagMaskShift)) ||
        CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft) ||
        CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonRight) ||
        CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonCenter);
}

static void setup(MYBTarget *t) {
    CGFloat height = CGDisplayBounds(CGMainDisplayID()).size.height;
    NSRect bounds = NSMakeRect(t->rect.origin.x, height - CGRectGetMaxY(t->rect),
                               t->rect.size.width, t->rect.size.height);
#ifdef MYB_LAB
    if (t->mode == Lab) {
        NSWindow *window = myb_lab_window();
        bounds = [window convertRectToScreen:window.contentView.bounds];
        t->rect = CGRectMake(0, 0, bounds.size.width, bounds.size.height);
    } else
#endif
    {
        __weak MYBTarget *weak = t;
        NSEventMask mask = NSEventMaskKeyDown;
        if (t->mode == System) {
            mask |= NSEventMaskMouseMoved | NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown |
                NSEventMaskOtherMouseDown | NSEventMaskScrollWheel | NSEventMaskFlagsChanged |
                NSEventMaskLeftMouseDragged | NSEventMaskOtherMouseDragged | NSEventMaskRightMouseDragged |
                NSEventMaskKeyUp | NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp | NSEventMaskOtherMouseUp;
        }
        t->inputMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:mask handler:^(NSEvent *event) {
            handleInput(weak, event);
        }];
        t->localMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *event) {
            handleInput(weak, event);
            return event;
        }];
        if (t->mode == System) {
            t->activationMonitor = [NSWorkspace.sharedWorkspace.notificationCenter
                addObserverForName:NSWorkspaceDidActivateApplicationNotification object:nil
                queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                    MYBTarget *live = weak;
                    NSRunningApplication *active = note.userInfo[NSWorkspaceApplicationKey];
                    if (live && active.processIdentifier != live->pid) {
                        atomic_store(&live->resumeAt, monotonicMilliseconds() + 500);
                    }
                }];
        }
    }
    if (t->mode == System) return;
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:bounds
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    panel.opaque = NO;
    panel.releasedWhenClosed = NO;
    panel.hidesOnDeactivate = NO;
    panel.hasShadow = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.ignoresMouseEvents = YES;
    panel.level = t->mode == Display ? NSStatusWindowLevel : NSFloatingWindowLevel;
    panel.sharingType = NSWindowSharingNone;
    panel.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorTransient |
        NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorIgnoresCycle;
    t->pointer = [[MYBPointer alloc] initWithFrame:NSMakeRect(0, 0, bounds.size.width, bounds.size.height)];
    panel.contentView = t->pointer;
    t->panel = panel;
#ifdef MYB_LAB
    if (t->mode == Lab) {
        [myb_lab_window() addChildWindow:panel ordered:NSWindowAbove];
        myb_lab_pointer(t->pointer);
    }
#endif
    [panel orderFrontRegardless];
    t->overlayID = (CGWindowID)panel.windowNumber;
    if (t->mode != Lab) [t->pointer press:NO at:CGPointMake(bounds.size.width / 2, bounds.size.height / 2)];
}

static void teardown(MYBTarget *t) {
    if (t->inputMonitor) [NSEvent removeMonitor:t->inputMonitor];
    if (t->localMonitor) [NSEvent removeMonitor:t->localMonitor];
    if (t->activationMonitor) [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:t->activationMonitor];
    [t->pointer stop];
    [t->panel.parentWindow removeChildWindow:t->panel];
    [t->panel orderOut:nil];
    [t->panel close];
    atomic_store(&occupied, false);
}

void *myb_bind(int pid, uint32_t number, uint8_t mode, MYBRect *bounds, MYBPoint *point, int *error) {
    @autoreleasepool {
        if (@available(macOS 14.0, *)) {} else { *error = Unsupported; return NULL; }
        if (NSThread.isMainThread || !NSApp) {
            *error = Unsupported;
            return NULL;
        }
        if (atomic_exchange(&occupied, true)) { *error = Busy; return NULL; }
        MYBTarget *t = [MYBTarget new];
        t->mode = mode;
        t->pid = pid;
        t->number = number;
        t->tag = (int64_t)arc4random() + 1;
        if (mode == Lab) {
#ifdef MYB_LAB
            if (pid != getpid() || number != 0) *error = TargetChanged;
#else
            *error = Unsupported;
#endif
        } else if (!number || (mode == Display ? pid != 0 : pid <= 0 || pid == getpid() || mode > System)) {
            *error = TargetChanged;
        } else if (!AXIsProcessTrusted() || !CGPreflightPostEventAccess() || !CGPreflightListenEventAccess()) {
            *error = Permission;
        } else {
            if (mode == Display) {
                t->rect = CGDisplayBounds(number);
                if (!CGDisplayIsActive(number) || CGRectIsEmpty(t->rect)) *error = TargetChanged;
            } else {
                t->app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
                t->ax = AXUIElementCreateApplication(pid);
                if (!t->ax) *error = Permission;
                else {
                    AXUIElementSetMessagingTimeout(t->ax, 0.05);
                    if (!sameWindow(t) || !locate(t, YES, NULL)) *error = TargetChanged;
                }
            }
            if (mode == System) {
                CGEventFlags held = CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState);
                if ((held & (kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand | kCGEventFlagMaskShift)) ||
                    CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft) ||
                    CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonRight)) {
                    atomic_store(&t->resumeAt, monotonicMilliseconds()+500);
                    atomic_store(&t->userHolding, true);
                }
            }
        }
        if (!*error) {
            t->source = CGEventSourceCreate(kCGEventSourceStatePrivate);
            if (!t->source) *error = Delivery;
        }
        if (*error) { atomic_store(&occupied, false); return NULL; }
        dispatch_semaphore_t wake = dispatch_semaphore_create(0);
        t->wake = wake;
        t->timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT,
            dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
        dispatch_source_set_event_handler(t->timer, ^{ dispatch_semaphore_signal(wake); });
        dispatch_activate(t->timer);
        CGEventSourceSetLocalEventsSuppressionInterval(t->source, 0);
        dispatch_sync(dispatch_get_main_queue(), ^{ setup(t); });
        if (mode != Lab && (!t->inputMonitor || !t->localMonitor || (mode == System && !t->activationMonitor))) {
            dispatch_sync(dispatch_get_main_queue(), ^{ teardown(t); });
            *error = Permission;
            return NULL;
        }
        *bounds = (MYBRect){t->rect.origin.x, t->rect.origin.y, t->rect.size.width, t->rect.size.height};
        t->last = CGPointMake(CGRectGetMidX(t->rect), CGRectGetMidY(t->rect));
        if (mode == System) {
            CGEventRef mouse = CGEventCreate(NULL);
            if (mouse) {
                CGPoint actual = CGEventGetLocation(mouse);
                if (CGRectContainsPoint(t->rect, actual)) t->last = actual;
                CFRelease(mouse);
            }
        }
        *point = (MYBPoint){t->last.x, t->last.y};
        return (__bridge_retained void *)t;
    }
}

int myb_check(void *raw, bool hit, MYBPoint at) {
    @autoreleasepool {
        MYBTarget *t = (__bridge MYBTarget *)raw;
#ifdef MYB_LAB
        if (t->mode == Lab) return myb_lab_stopped() ? UserInput : 0;
#endif
        if (atomic_load(&t->interrupted)) return UserInput;
        if (systemPointerBusy(t)) return Paused;
        CGPoint p = CGPointMake(at.x, at.y);
        if (t->mode == Display) {
            if (!CGDisplayIsActive(t->number) || !CGRectEqualToRect(t->rect, CGDisplayBounds(t->number))) return ScreenChanged;
            if (hit && !displayHit(t,p,NULL)) return FocusChanged;
            return 0;
        }
        if (t->app.terminated) return TargetChanged;
        if (!t->app.active) {
            if (t->mode == System) return Paused;
            return hit ? FocusChanged : 0;
        }
        if (hit) {
            CGDirectDisplayID display = 0;
            uint32_t count = 0;
            if (CGGetDisplaysWithPoint(p, 1, &display, &count) != kCGErrorSuccess || !count) return TargetChanged;
            if (!locate(t, NO, &p)) return locate(t, NO, NULL) ? FocusChanged : TargetChanged;
        }
        return 0;
    }
}

void myb_present(void *raw, MYBPoint from, MYBPoint to, double seconds, bool drag) {
    MYBTarget *t = (__bridge MYBTarget *)raw;
    if (!t->pointer) return;
    double start = CACurrentMediaTime();
    CGPoint origin = t->rect.origin;
    dispatch_async(dispatch_get_main_queue(), ^{
        [t->pointer moveFrom:CGPointMake(from.x-origin.x, from.y-origin.y)
            to:CGPointMake(to.x-origin.x, to.y-origin.y) duration:seconds drag:drag started:start];
    });
}

static const CGKeyCode codes[] = {
    59,56,58,55,36,48,53,49,51,117,123,124,126,125,115,119,116,121,
    0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6,
    29,18,19,20,21,23,22,26,28,25
};

/// 从当前用户的系统设置读取搜索快捷键。低 8 位为主键字符，其余为系统修饰键。
/// 未启用、键位无法表达或使用了其他修饰键时，不向模型提供这个组合。
uint32_t myb_search_hotkey(void) {
    @autoreleasepool {
        NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:@"com.apple.symbolichotkeys"];
        NSDictionary *item = [prefs dictionaryForKey:@"AppleSymbolicHotKeys"][@"64"];
        NSArray *params = item[@"value"][@"parameters"];
        if (![item[@"enabled"] boolValue] || params.count != 3) return 0;
        uint32_t flags = [params[2] unsignedIntValue];
        uint32_t key = [params[1] unsignedIntValue];
        uint32_t allowed = kCGEventFlagMaskCommand | kCGEventFlagMaskShift | kCGEventFlagMaskControl | kCGEventFlagMaskAlternate;
        if ((flags & ~allowed) || !(flags & (allowed & ~kCGEventFlagMaskShift))) return 0;
        if (key == kVK_Space) return flags | ' ';
        for (int i=18; i<44; i++) if (codes[i] == key) return flags | ('a'+i-18);
        return 0;
    }
}

/// 只有主显示器授权允许投递已核对的系统快捷键。下一步必须等到新的输入控件真正取得焦点。
int myb_system_chord(void *raw, uint32_t chord) {
    @autoreleasepool {
        MYBTarget *t = (__bridge MYBTarget *)raw;
        if (t->mode != Display || t->number != CGMainDisplayID() || !chord || chord != myb_search_hotkey()) return FocusChanged;
        int state = myb_check(raw,NO,(MYBPoint){0});
        if (state) return state;
        if (IsSecureEventInputEnabled()) return SecureInput;
        pid_t before = keyboardOwner(t);
        if (before <= 0) return FocusChanged;
        uint32_t key = chord & 255;
        CGKeyCode code = key == ' ' ? kVK_Space : codes[18 + key - 'a'];
        CGEventRef down = CGEventCreateKeyboardEvent(t->source,code,true);
        CGEventRef up = CGEventCreateKeyboardEvent(t->source,code,false);
        if (!down || !up) {
            if (down) CFRelease(down);
            if (up) CFRelease(up);
            return Delivery;
        }
        clearFocus(t);
        CGEventSetFlags(down,chord & ~255u);
        CGEventSetFlags(up,chord & ~255u);
        CGEventSetIntegerValueField(down,kCGEventSourceUserData,t->tag);
        CGEventSetIntegerValueField(up,kCGEventSourceUserData,t->tag);
        CGEventPost(kCGHIDEventTap,down);
        CGEventPost(kCGHIDEventTap,up);
        CFRelease(down);
        CFRelease(up);
        uint64_t deadline = monotonicMilliseconds() + 650;
        while (monotonicMilliseconds() < deadline) {
            myb_wait(raw,12000000);
            state = myb_check(raw,NO,(MYBPoint){0});
            if (state) return state;
            if (IsSecureEventInputEnabled()) return SecureInput;
            if (keyboardOwner(t) == before) continue;
            if (displayFocus(t) && t->app.processIdentifier != before && !checkFocus(t) && t->focus) {
                CFTypeRef role = NULL;
                AXUIElementCopyAttributeValue(t->focus,kAXRoleAttribute,&role);
                BOOL text = role && CFEqual(role,kAXTextFieldRole);
                if (role) CFRelease(role);
                if (text && keyboardOwner(t) == t->app.processIdentifier) return 0;
            }
            clearFocus(t);
        }
        return FocusChanged;
    }
}

/// CGEventPostToPid 不会替其他进程填充窗口号。用 NSEvent 在创建时携带窗口号，
/// 接收端按窗口左上角解释该坐标。再次设置全局位置会清空 AppKit 的局部位置。
static CGEventRef windowMouse(MYBHit target, CGEventType type, CGPoint p, int count, BOOL up) {
    CGFloat mainHeight = CGRectGetHeight(CGDisplayBounds(CGMainDisplayID()));
    NSPoint local = NSMakePoint(p.x-target.rect.origin.x, mainHeight-(p.y-target.rect.origin.y));
    NSEvent *mouse = [NSEvent mouseEventWithType:(NSEventType)type location:local
        modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:target.number
        context:nil eventNumber:0 clickCount:count pressure:up ? 0 : 1];
    return mouse.CGEvent ? CGEventCreateCopy(mouse.CGEvent) : NULL;
}

int myb_send(void *raw, MYBPoint at, uint8_t kind, int a, int b, const uint16_t *text, size_t length) {
    @autoreleasepool {
        MYBTarget *t = (__bridge MYBTarget *)raw;
        CGPoint p = CGPointMake(at.x, at.y);
        BOOL up = kind == 3 || kind == 5 || kind == 7;
        BOOL keyboard = kind >= 4;
        BOOL directed = t->mode == Separate || t->mode == Display;
        MYBHit hit = {t->pid,t->number,t->rect};
        if (t->mode == Display) hit = t->mouseTarget;
        if (t->mode != Lab && !up) {
            if (atomic_load(&t->interrupted)) return UserInput;
            if (systemPointerBusy(t)) return Paused;
            if (t->mode == Display) {
                if (!CGRectContainsPoint(t->rect,p)) return TargetChanged;
                if (keyboard) {
                    // 异步搜索面板需先处理上一段输入，回车前再核对一次目标。
                    if (kind == 4 && a == 4 && t->typed && t->app.activationPolicy != NSApplicationActivationPolicyRegular) {
                        myb_wait(raw,150000000);
                    }
                    if (!displayFocus(t)) return FocusChanged;
                    t->keyTarget = t->app.processIdentifier;
                } else if (kind != 0 || a < 0) {
                    if (!displayHit(t,p,&hit)) {
                        // A trajectory may cross our panel. Never send events into it.
                        if (kind == 0) { t->last = p; return 0; }
                        return FocusChanged;
                    }
                    if (kind == 2) {
                        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:hit.pid];
                        if (!app || app.terminated) return FocusChanged;
                        if (!app.active && app.activationPolicy == NSApplicationActivationPolicyRegular) {
                            [app activateWithOptions:0];
                            for (int i=0; i<20 && !app.active; i++) myb_wait(raw,10000000);
                            MYBHit current;
                            if (!app.active || !displayHit(t,p,&current) || current.number != hit.number ||
                                current.pid != hit.pid || !CGRectEqualToRect(current.rect,hit.rect)) return FocusChanged;
                        }
                        t->mouseTarget = hit;
                    }
                }
            } else {
                if (t->app.terminated) return TargetChanged;
                if (!t->app.active) return t->mode == System ? Paused : FocusChanged;
                if ((kind == 2 || kind == 1 || keyboard) && !sameWindow(t)) return FocusChanged;
            }
            if (keyboard) {
                int focus = checkFocus(t);
                if (IsSecureEventInputEnabled()) return SecureInput;
                if (focus) return focus;
            }
            if (atomic_load(&t->interrupted)) return UserInput;
            if (systemPointerBusy(t)) return Paused;
        }
        CGEventRef event = NULL;
        if (kind == 0 || kind == 2 || kind == 3) {
            if (a < -1 || a > 2 || (kind != 0 && a < 0)) return Delivery;
            CGEventType type = kCGEventMouseMoved;
            if (a >= 0) {
                const CGEventType types[][3] = {
                    {kCGEventLeftMouseDragged, kCGEventLeftMouseDown, kCGEventLeftMouseUp},
                    {kCGEventRightMouseDragged, kCGEventRightMouseDown, kCGEventRightMouseUp},
                    {kCGEventOtherMouseDragged, kCGEventOtherMouseDown, kCGEventOtherMouseUp}
                };
                type = types[a][kind == 0 ? 0 : kind - 1];
            }
            if (directed) {
                event = windowMouse(hit, type, p, b, kind == 3);
                if (event) CGEventSetIntegerValueField(event,kCGMouseEventButtonNumber,MAX(a,0));
            } else {
                event = CGEventCreateMouseEvent(t->source, type, p, (CGMouseButton)MAX(a,0));
            }
            if (event && kind == 0) {
                CGEventSetIntegerValueField(event, kCGMouseEventDeltaX, llround(p.x) - llround(t->last.x));
                CGEventSetIntegerValueField(event, kCGMouseEventDeltaY, llround(p.y) - llround(t->last.y));
            }
            if (event && kind != 0) CGEventSetIntegerValueField(event, kCGMouseEventClickState, b);
        } else if (kind == 1) {
            CGEventRef wheel = CGEventCreateScrollWheelEvent2(t->source,kCGScrollEventUnitPixel,2,-b,-a,0);
            if (!wheel) return Delivery;
            if (directed) {
                event = windowMouse(hit,kCGEventMouseMoved,p,0,NO);
                if (event) {
                    CGEventSetType(event,kCGEventScrollWheel);
                    const CGEventField fields[] = {
                        kCGScrollWheelEventIsContinuous,kCGScrollWheelEventDeltaAxis1,kCGScrollWheelEventDeltaAxis2,
                        kCGScrollWheelEventPointDeltaAxis1,kCGScrollWheelEventPointDeltaAxis2,
                        kCGScrollWheelEventFixedPtDeltaAxis1,kCGScrollWheelEventFixedPtDeltaAxis2
                    };
                    for (size_t index=0; index<sizeof(fields)/sizeof(*fields); index++) {
                        CGEventSetDoubleValueField(event,fields[index],CGEventGetDoubleValueField(wheel,fields[index]));
                    }
                }
                CFRelease(wheel);
            } else {
                event = wheel;
                CGEventSetLocation(event,p);
            }
        } else if (keyboard) {
            if (a < 0 || (size_t)a >= sizeof(codes)/sizeof(*codes) || length > 20) return Delivery;
            const CGEventFlags flags[] = {kCGEventFlagMaskControl,kCGEventFlagMaskShift,kCGEventFlagMaskAlternate,kCGEventFlagMaskCommand};
            if (a < 4 && kind < 6) {
                if (up) t->flags &= ~flags[a];
                else t->flags |= flags[a];
            }
            event = CGEventCreateKeyboardEvent(t->source, kind < 6 ? codes[a] : 0, !up);
            if (event && kind >= 6) CGEventKeyboardSetUnicodeString(event, length, text);
        }
        if (!event) return Delivery;
        // 定向投递同时标明 AppKit 的命中窗口，避免沿用用户系统光标所在的窗口。
        if (!keyboard && directed) {
            CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointer, hit.number);
            CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, hit.number);
        }
        CGEventSetFlags(event, t->flags);
        CGEventSetIntegerValueField(event, kCGEventSourceUserData, t->tag);
        BOOL delivered = YES;
#ifdef MYB_LAB
        if (t->mode == Lab) {
            delivered = myb_lab_deliver(event, p);
        } else
#endif
        if (directed) {
            pid_t recipient = keyboard && t->mode == Display ? t->keyTarget : hit.pid;
            if (recipient > 0 && recipient != getpid()) CGEventPostToPid(recipient, event);
            else delivered = NO;
        }
        else CGEventPost(kCGHIDEventTap, event);
        CFRelease(event);
        if (!delivered) return Delivery;
        t->last = p;
        if (kind == 6) t->typed = YES;
        if (kind == 4 || kind == 2) t->typed = NO;
        // Tab 或快捷键完成后焦点可在同一窗口内变化。下一次输入重新检查控件和安全输入状态。
        if (kind == 5 && !t->flags) clearElement(t);
        if (kind == 2 || kind == 3) {
            clearFocus(t);
            dispatch_async(dispatch_get_main_queue(), ^{
                [t->pointer press:!up at:CGPointMake(p.x-t->rect.origin.x, p.y-t->rect.origin.y)];
            });
        }
        return 0;
    }
}

void myb_finish(void *raw, bool aborted) {
    MYBTarget *t = (__bridge MYBTarget *)raw;
    clearFocus(t);
    t->typed = NO;
    if (aborted) {
        CGPoint point = CGPointMake(t->last.x-t->rect.origin.x, t->last.y-t->rect.origin.y);
        dispatch_async(dispatch_get_main_queue(), ^{ [t->pointer press:NO at:point]; });
    }
}

void myb_close(void *raw) {
    MYBTarget *t = (__bridge_transfer MYBTarget *)raw;
    if (NSThread.isMainThread) teardown(t);
    else dispatch_sync(dispatch_get_main_queue(), ^{ teardown(t); });
}

int myb_capture(void *raw, const uint8_t **bytes, size_t *length, uint32_t *width, uint32_t *height) {
    @autoreleasepool {
        MYBTarget *t = (__bridge MYBTarget *)raw;
        if (NSThread.isMainThread || t->mode == Lab || t->mode == Display) return Unsupported;
        if (!CGPreflightScreenCaptureAccess()) return Permission;
        if (!locate(t, NO, NULL)) return TargetChanged;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block SCWindow *chosen = nil;
        [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
            completionHandler:^(SCShareableContent *content, NSError * __unused error) {
                for (SCWindow *window in content.windows) {
                    if (window.windowID == t->number && window.owningApplication.processID == t->pid) {
                        chosen = window;
                        break;
                    }
                }
                dispatch_semaphore_signal(done);
            }];
        if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)) || !chosen) return Capture;
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:chosen];
        SCStreamConfiguration *config = [SCStreamConfiguration new];
        config.showsCursor = NO;
        config.ignoreShadowsSingleWindow = YES;
        config.width = lround(chosen.frame.size.width * filter.pointPixelScale);
        config.height = lround(chosen.frame.size.height * filter.pointPixelScale);
        if (config.width * config.height > 32000000) return Capture;
        __block NSData *png = nil;
        __block uint32_t w = 0, h = 0;
        [SCScreenshotManager captureImageWithFilter:filter configuration:config
            completionHandler:^(CGImageRef image, NSError * __unused error) {
                if (image) {
                    CGImageRef shot = image;
                    w = (uint32_t)CGImageGetWidth(shot);
                    h = (uint32_t)CGImageGetHeight(shot);
                    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:shot];
                    png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                }
                dispatch_semaphore_signal(done);
            }];
        if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)) || !png.length) return Capture;
        if (!locate(t, NO, NULL)) return TargetChanged;
        t->imageData = png;
        *bytes = png.bytes;
        *length = png.length;
        *width = w;
        *height = h;
        return 0;
    }
}
