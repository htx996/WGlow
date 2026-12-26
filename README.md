# WGlow

原生 Swift 编写的 macOS 菜单栏流光溢彩客户端，**以直连 WLED（UDP DDP + JSON API）为主，同时兼容 Hyperion.ng（FlatBuffers + JSON-RPC）**。零 Qt / CMake / Homebrew / 第三方包依赖，仅需 macOS Command Line Tools 即可编译与打包。

## 核心特性

- **多实例共享抓屏架构**
  - 支持同时配置多个灯带实例（如多台 WLED、或混合 WLED + Hyperion.ng）。
  - 采集参数一致的实例**共享同一路 ScreenCaptureKit `SCStream`**，不会成倍增加 `WindowServer` CPU 开销。
- **直连 WLED（推荐主力模式）**
  - UDP **DDP**（默认端口 `4048`），内置自动分片（支持 >480 LEDs）、四边灯珠布局可视化预览、起点角落/顺逆时针/采样深度调节。
  - **WLED HTTP JSON API**（`/json`、`/json/state`）：读取设备名/版本/灯珠数（自动校验与布局是否一致）、电源开关、硬件亮度、**内置特效切换**（自动暂停 DDP 防覆盖，一键恢复流光溢彩）。
- **完整校色 LUT 与时间无关平滑引擎**
  - 预计算 3×256 项 RGB **LUT 查找表**（亮度 / 独立 RGB Gamma / 白平衡增益 / 暗部阈值），外加饱和度增益，运行时零 `pow()`。
  - 独立固定频率（15–90 Hz）**时间平滑定时器**，基于真实 `dt` 做指数逼近，低抓屏 FPS 也能输出丝滑灯效。
- **低 CPU 采集与防抖黑边检测**
  - 持久化 `SCStream`（只枚举一次 `SCShareableContent`，避开官方版 Issue #1921 的 `WindowServer` 飙高问题）。
  - `SCStreamConfiguration.sourceRect` **GPU 硬件裁剪**。
  - 同尺寸输入跳过冗余 `vImageScale_ARGB8888`。
  - 带多帧确认与滞回（Hysteresis）的 **黑边防抖检测**。
- **可选兼容 Hyperion.ng**
  - 零依赖 FlatBuffers 编码器（TCP `19400`）与 JSON-RPC 客户端（HTTP `8090`）。

## WLED 接管与恢复

启动同步前，WGlow 在本机保存设备身份、实时覆盖模式和 UDP 同步参数。支持接收组的固件会临时停用接收组，停止时恢复原掩码。正常停止、锁屏和退出沿用「实例与连接 → 电源管理」的设置。

- 同步期间，WGlow 约每 4 秒查询一次设备的 `/json/si`。检测到关灯、实时覆盖或其他实时源时，会暂停对应设备的 DDP。网络超时不会触发关灯。需要继续时，在其他实时源停止后点击「恢复流光溢彩」。
- 异常退出后，下次启动会检查设备身份和实时状态。仅在身份一致且没有实时输入时恢复同步参数，保留当时的电源、颜色和亮度。成功回读后清除记录。
- 如果设备离线、正在接收实时输入或无法核实身份，可在「实例与连接 → WLED 接管恢复」重试。确定已更换设备时，可选择「移除记录」。这只清除本机记录，不向设备发送指令。

## 构建、测试与打包

```bash
# 运行单元测试
swift test

# 构建并打包为原生 .app（输出到 dist/WGlow.app）
chmod +x scripts/build_app.sh
./scripts/build_app.sh

# 启动应用
open dist/WGlow.app
```

> 首次启动请在 **系统设置 → 隐私与安全性 → 屏幕与系统音频录制** 中授权 `WGlow.app`。
