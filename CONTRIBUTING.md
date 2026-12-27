# 参与贡献 · Contributing

欢迎提交中文或英文的 [Issue](https://github.com/wgx954418992/openskydive/issues) 和 Pull Request。

- 报告问题时，请提供 Windows 或 macOS 版本、芯片架构、应用或驱动版本和最短复现步骤。请用虚构数据复现，移除 API Key、通话内容、私人截图及个人信息。
- 修改界面文字时，请同步更新 [中文](Resources/zh-Hans.lproj/Localizable.strings) 和 [英文](Resources/en.lproj/Localizable.strings) 资源。修改工具或驱动时，请补充对应的授权、停止或错误处理测试。
- 在仓库根目录运行下列命令。说明你实际运行的测试，以及哪些功能仍需手动验证。请勿提交 `target/` 中的文件。

**Windows 和 macOS · Shared driver**

```sh
cargo fmt --all --check
cargo test --locked -p myb-desktop-control --all-targets
```

**macOS · SwiftUI client, native bridge and WebRTC**

```sh
./build.sh
./Tests/run.sh
```

Issues and pull requests are welcome in English or Chinese.

- Include your Windows or macOS version, CPU architecture, app or driver version and minimal steps to reproduce the issue. Use sample data and remove keys, conversation content, private screenshots and personal details.
- Keep the [English](Resources/en.lproj/Localizable.strings) and [Chinese](Resources/zh-Hans.lproj/Localizable.strings) strings in sync. Cover relevant permission checks, cancellation and error paths when changing tools or input handling.
- Run the commands above from the repository root. Mention what you tested and what still needs manual verification. Leave build products in `target/` out of your commits.

The default tests use no API key. Run `./Tests/run.sh --window` only in a local session with the required macOS permissions. To try the self-contained pointer demo, run the following from the repository root.

```sh
./native/desktop-control/macos/build-lab.sh
'target/Pointer Lab.app/Contents/MacOS/PointerLab' --self-test
```
