#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>

typedef struct { double x, y, width, height; } MYBRect;
typedef struct { double x, y; } MYBPoint;
extern double myb_curve(double time, bool drag);

@interface MYBPointer : NSView
- (void)moveFrom:(CGPoint)from to:(CGPoint)to duration:(double)seconds drag:(BOOL)drag started:(double)started;
- (void)press:(BOOL)down at:(CGPoint)at;
- (void)stop;
@property(nonatomic, readonly) NSUInteger frames;
@property(nonatomic, readonly) CGPoint position;
@end

#ifdef MYB_LAB
// 测试窗口只接受进程内的事件，不投递到系统或任何其他应用。
extern NSWindow *myb_lab_window(void);
extern BOOL myb_lab_deliver(CGEventRef event, CGPoint at);
extern void myb_lab_pointer(MYBPointer *pointer);
extern BOOL myb_lab_stopped(void);
#endif
