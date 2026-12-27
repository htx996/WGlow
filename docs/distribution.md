# WGlow 安装包与发布验收

## 本机测试包

在源码目录执行 `swift test`、`bash scripts/build_app.sh`、`bash scripts/build_dmg.sh`。默认的 `dist/WGlow-版本-arm64.dmg` 使用临时签名，适合本地验证。安装包可在 Finder 中拖入「应用程序」，首次启动引导见 [README](../README.md)。

## 对外分发

需要带私钥的 Developer ID Application 签名身份、已配置的 notarytool 钥匙串凭据、可运行 Finder 的登录会话以及 Apple Silicon 构建机。请参照 [Apple 公证指南](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)。发布凭据保存在钥匙串中，仓库和命令行参数均无需填写密码。

1. 如果有多个发布身份，将 `WGLOW_DEVELOPER_ID` 设置为要使用的完整证书名称。将 `WGLOW_NOTARY_PROFILE` 设置为本机已有的 notarytool 钥匙串配置名称。
2. 运行 `bash scripts/distribute.sh --check` 做本机预检。预检不会上传文件，也不测试凭据是否有效。
3. 确认允许向 Apple 提交公证后，运行 `bash scripts/distribute.sh --submit`。该操作执行测试、重新编译、启用强化运行时和时间戳、签署 App 与 DMG、向 Apple 提交 DMG、附加公证票据并验证。中间结果保存在 `dist/release-staging`。脚本不会创建 GitHub Release。
4. 仅使用本次命令成功后输出的 `dist/distribution` 下的安装包，记录输出的 SHA-256。外层 DMG 图标依赖 Finder 资源分支，经网络分发后外层文件图标可能丢失。挂载后的卷标、背景和应用图标存放于镜像内。

## 交付前的实际验收

- 用另一台从未安装过 WGlow 的 Mac，通过浏览器下载待分发文件，保持默认系统安全设置，检查打开、拖入、首次启动及退出重开。
- 拒绝和允许本地网络、屏幕录制权限各测一次。检查授权前不会开始同步，重启后保留设备，关闭引导后能从菜单栏重新打开设置。
- 选择一台真实的 WLED，核对灯珠总数、起点和方向，检查有黑边视频的首次启灯、锁屏、解锁、休眠恢复及关机再登录。
- 验证路由器重启、显示器延迟上线、其他控制器接管、异常退出后重开，以及升级旧配置时原设备和电源策略是否保留。
- 在目标硬件上记录长时间运行的整机 GPU、应用 CPU、驻留内存以及从画面到灯珠的实际延迟。本机回环测试覆盖数据处理与发包，无法替代以上验收。
