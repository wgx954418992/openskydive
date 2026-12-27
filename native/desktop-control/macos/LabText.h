#import <Foundation/Foundation.h>

static NSString *label(NSString *key) {
    static NSDictionary *strings;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        strings = @{
            @"title": @[@"指针实验室", @"Pointer lab"],
            @"note": @[@"蓝色指针仅在本窗口内操作，按 Esc 可随时停止。", @"The blue pointer stays in this window. Press Esc to stop."],
            @"click": @[@"单击", @"Click"], @"double": @[@"双击", @"Double-click"], @"right": @[@"右键", @"Right-click"],
            @"drag": @[@"拖动", @"Drag"], @"drop": @[@"放到这里", @"Drop here"], @"done": @[@"已放下", @"Dropped"],
            @"input": @[@"中英文输入和组合键", @"Unicode text and key chord"],
            @"wheel": @[@"滚动", @"Scroll"], @"start": @[@"运行测试", @"Run test"], @"stop": @[@"停止", @"Stop"],
            @"slow": @[@"慢速", @"Deliberate"], @"normal": @[@"均衡", @"Balanced"], @"fast": @[@"快速", @"Fast"],
            @"ready": @[@"等待运行", @"Ready"], @"running": @[@"运行中", @"Running"],
            @"pass": @[@"全部通过", @"Passed"], @"fail": @[@"未完成", @"Incomplete"],
            @"stopped": @[@"已停止", @"Stopped"]
        };
    });
    return strings[key][[NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"] ? 0 : 1];
}
