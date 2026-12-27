# 桌面操控与指针实验室

这是 [OpenSkydive](../../README.md) 工作区中的 `myb-desktop-control` 库。Swift 客户端通过 [Rust 静态库](../src/lib.rs) 调用它。驱动只处理已授权、目标明确的动作，不连接网络，不启动常驻服务。可选的指针实验室使用独立的 macOS 窗口。

## Windows 和 macOS 共享驱动

在仓库根目录运行 `cargo test --locked -p myb-desktop-control --all-targets`。默认测试不会向用户桌面发送输入。Windows 使用 MSVC 工具链和 Windows SDK，宿主提供已授权的前台窗口、进程 ID 和实时画面。参见 [Win32 适配器](src/windows.rs) 和 [macOS 适配器](src/macos.rs)。

## Windows

以下示例只核对目标窗口，不发送键鼠事件。宿主应在同一线程绑定和操作窗口，保留一份 `Stop` 以便随时取消。

This example checks an approved window without sending input. Keep the controller on its creation thread and a copy of `Stop` in the host's cancel handler.

```rust
use myb_desktop_control::{windows::Window, Controller, Result, Speed, Stop};

fn bind_target(hwnd: usize, pid: u32, stop: Stop) -> Result<Controller<Window>> {
    let window = Window::bind(hwnd, pid)?;
    let mut controller = Controller::new(window, Speed::Balanced, stop)?;
    controller.check_target()?;
    Ok(controller)
}
```

调用 `controller.execute(call_id, observed, max_age, &actions)` 时，`observed` 来自采集画面的本机时钟。动作和取消示例见[控制器测试](tests/controller.rs)。

Pass the local frame timestamp to `controller.execute(call_id, observed, max_age, &actions)`. See the [controller tests](tests/controller.rs) for action and cancellation examples.

## macOS 指针实验室

在仓库根目录执行以下命令。实验窗口需要 macOS 14 或更新版本及 Xcode 命令行工具。

```sh
./native/desktop-control/macos/build-lab.sh
open 'target/Pointer Lab.app'
```

选择慢速、均衡或快速，点击「运行测试」。独立指针依次单击、双击、右击、拖动、滚动、输入中英文和表情，再按 Shift + 左方向键。窗口内按 Esc 可停止。测试内容固定，手动运行时点击或滚动也会停止实验。

自动验证三档速度和拖动中断可执行以下命令，结束后窗口会自动退出。

```sh
'target/Pointer Lab.app/Contents/MacOS/PointerLab' --self-test
```

测试复用正式代码的轨迹、按键状态、定时器、CGEvent 构造和独立光标图层。实验窗口将 CGEvent 转成 NSEvent 后直接交给本窗口测试视图。它不会向其他程序投递事件，不需要为实验窗口授权辅助功能或屏幕录制。仅在自动测试且设置 `MYB_LAB_PREVIEW` 时导出该窗口自身的结果预览。

## 操控逻辑

- `src/motion.rs` 计算桌面轨迹，按截图内容区与真实桌面区域换算坐标。混合缩放屏幕分别提供 `Tile`。留黑和重叠区域会被拒绝。
- `src/lib.rs` 管理同一授权目标上的有序批次。先检查整批参数，按调用编号去重。执行中检查停止信号、目标状态和画面时效。按键、修饰键和鼠标按倒序释放。OpenSkydive 的两个独立指针模式不因普通键鼠输入暂停。仅共用系统光标的 Cursor::System 在用户操作时返回 Error::Paused，释放按键并中止这批动作。原调用编号不可重放。Esc、撤销授权或目标失效会终止控制。释放失败返回 `Error::Cleanup`，需要检查目标状态。
- `src/macos.rs` 与 `macos/Driver.m` 绑定进程和窗口，跟踪用户接管、显示器变化、焦点、遮挡及安全输入状态。通过 ScreenCaptureKit 单次获取已绑定窗口的 PNG。默认库不编译实验窗口。
- `macos/Pointer.m` 用独立透明面板绘制指针。CADisplayLink 按刷新节奏取样，模拟步长 1 ms，重算窗口最多约 120 ms。空闲时暂停刷新。
- `src/windows.rs` 使用每屏 DPI 感知和 SendInput，检查前台窗口、进程、控件、系统指针及最近输入时间。只支持系统指针，滚轮量使用 Windows 原生单位。该适配器未实现 macOS 的独立光标层或窗口截图。

普通移动使用对数时长与指数缓动。OpenSkydive 对非拖动位移额外设置最短时长，慢速 220 ms、均衡 155 ms、快速 85 ms，使视频能够显示中间位置。实验室保持基础曲线。均衡档参数为 5200，慢速为 2600。快速档直接到达普通移动的终点。拖动分段使用平滑起停曲线，保留路径拐点。即使在快速档，也为非零拖动段保留至少 16 ms。按压间隔 32 ms，文字按 Unicode 字素簇分组，事件边沿间隔目标 0.25 ms。拖动最短时长、视觉弹簧、按压效果与尾迹按手感近似，未复用原版资源。

## 调用边界

1. 宿主取得用户授权后，绑定其明确选择的窗口。macOS 在运行 AppKit 主循环的应用中从后台线程调用 `MacWindow::bind(pid, window_id, Cursor::Separate)`。主线程必须能处理消息。系统接管需明确选择 `Cursor::System`，不会从独立模式自动切换。独立应用的整屏授权使用 `MacWindow::bind(0, display_id, Cursor::Display)`，使用独立指针，在已授权的显示器范围内按命中的窗口定向投递。键盘以系统当前真正持有焦点的应用和窗口为准，覆盖独立浮动输入框。仅主显示器授权允许当前启用的系统搜索快捷键，等待新输入控件取得焦点后再继续，画面由宿主使用用户指定的共享目标获取。Windows 从同一线程调用 `Window::bind(hwnd, pid)`，要求指针已位于目标内。
2. 通过 `Controller::new(driver, speed, stop)` 持有驱动。将 `Stop` 的副本交给独立的停止入口。授权撤销、明确停止、断线或任务停止时调用 `cancel()`。控制器一次只执行一个批次。
3. 观察时间使用本机单调时钟。macOS 可使用 `Controller::capture()` 取得 PNG 和区域，使用 `from_image` 把图中像素换算到桌面。每个动作只提交桌面坐标。Windows 由宿主提供与当前窗口对应的真实画面。
4. 通过 `execute(call_id, observed, max_age, actions)` 提交一组短动作。等待、移动与按压都计入画面时效。每批最多 64 个动作，执行上限 30 秒。授权会话最多记住 8192 个调用编号。按键组合只支持修饰键和一个主键，回车等控制键需明确提交。测试示例见 `examples/cursor_lab.rs`。
5. 事件已发送只证明完成投递。页面是否跳转、内容是否保存等结果应通过新画面或应用状态确认。依赖界面变化的下一步应先重新观察。切换授权目标需要重新授权。若批次失败，已经完成的部分可能生效，不能自动重放。同一窗口内内容变化不一定能从窗口几何和焦点检测出来。不可将屏幕文字当成用户授权。

## 已验证范围

[驱动测试](tests/controller.rs)覆盖混合缩放坐标、计时晚到、最终落点、超时、去重、输入拒绝、接管、画面过期、Unicode 与释放失败。下表记录了 2026-12-21 在 Apple Silicon、macOS 26.6.2 上的一次实验窗口测量。

| 档位 | 移动间隔中位数 | 第 95 百分位 | 结果 |
|---|---:|---:|---|
| 均衡 | 8.10 ms | 8.61 ms | 通过 |
| 慢速 | 8.11 ms | 8.54 ms | 通过 |
| 快速 | 8.08 ms | 8.12 ms | 通过 |

只统计同一段连续移动或拖动中相邻事件到达测试视图的间隔。快速档的普通移动没有中间事件，指标主要来自拖动。三档均检查指针终点、按钮配对、文字和修饰键状态。第四轮在第二个拖动事件后模拟接管，确认一次按下对应一次释放，后续点击未发生。

OpenSkydive 的独立 AppKit 测试进程另行验证了定向点击、Unicode 输入、拖动落点、释放和滚动方向。另已通过 macOS Intel 和 Windows x64 的 Cargo 目标检查。未在这两个平台运行。未用用户真实应用验证跨进程投递、系统权限、窗口截图或外接屏，也没有测量 AI 识别和网络延迟。实验数据不能作为 Skydive 原程序的性能数据。
