# WGlow 灯光管线开发：稳定性与 HDR 实验阶段

基准：WGlow `bebc58b`; 参考 [Hyperion.ng 15c47e2](https://github.com/hyperion-project/hyperion.ng/tree/15c47e2) 的设备生命周期、FlatBuffers 注册/保活、屏幕恢复和多种采样/平滑思路，以及 [HyperHDR 91d42fc](https://github.com/awawa-dev/HyperHDR/tree/91d42fc) 的线性光色彩管线。按现有 Swift 结构独立实现，不引入两个项目的 C++ 源码及依赖。

## 本阶段变更

- WLED: HTTP 状态读取成功后才接管。原本已处于 live 的设备不自动接管。若旧版本残留实时锁，可在对应实例点击「接管并启动」；仅清除该目标的旧实时模式，等待 750ms 后重新读取，若仍处于实时模式则停止接管。正常 DDP 使用固件配置的超时，不再发送可能造成无限期实时锁的 JSON live:true。保存原地址、电源、lor 和已知的 udpn；停用、删除、改配置后重新启动、停止、睡眠与退出均尝试释放实际接管的设备。默认恢复原电源状态而不是强制关灯；未接管的设备不被自动关灯。失败记录保留在本次运行内并在后续停止/启动重试。没有改变灯带其他状态（如原效果段、亮度）。
- 启停请求串行化并使用 generation；屏幕错误或拓扑变化触发限速重建共享流。当前采用全局重启而不是独立的每组恢复；恢复间隔内已停止发帧，随后进行 HTTP 释放。不向指定显示器消失时的其他屏幕静默回退。
- WLED UDP: 不论平滑状态均有静态色保活；NWConnection 本地就绪不等于设备接收确认。发送错误重新建立 UDP 连接。混合输出在网络排队前采样，仅保留最新 LED 帧。
- FlatBuffers: 优先级 100–199、Register 确认门控、单请求待回复与最新帧邮箱、超时重连、有限图像有效期与低频保活。Clear 之后重新 Register。FlatBuffers 不提供按内置实例 ID 路由的能力。
- SDR: 默认保留原 RGB 平均及指数平滑；增加可选 sRGB 线性光平均与均方根平均、固定时间线性平滑。显式 sRGB BGRA 采集；两条 WLED 采样路径使用同一色彩算法。不是原生 HDR、高精度 HDR tone mapping 或 3D LUT。
- 配置边界限制、重复活动端点检查、静态配置校验。首次安装关闭自动启动；已保存的有效旧配置保持原设置，无法安全验证的持久化配置以禁用自动启动的默认配置启动（原数据在重新保存前仍保留）。新添加灯带按实际探测数量生成默认边数。
- 增加实验性 HDR 模式（默认关闭）：Apple Silicon / macOS 15+ 使用 ScreenCaptureKit 的 canonical HDR、l10r 与 Display P3 PQ，检测明确不匹配的格式/传递函数/原色标记后停止并提示，不把错误格式当 SDR。1024 项 ST 2084 解码 LUT、线性 P3→sRGB、基于 203 nit 参考白的固定高光压缩、色域压缩及 8-bit SDR 输出。HDR 经过完整图像处理；普通 SDR 保留原 BGRA 直采快路径。最终 LED 输出及 FlatBuffers 为 SDR，未实现全浮点 LED 区域映射或自适应 HDR。
- 增加 15 项回归测试及 macOS 15 CI；旧 SDK 编译时回退到原半透明材质，新 SDK 保留原 Liquid Glass。

## 验收清单（待 Mac / 实际设备验证）

| 场景 | 通过标准 |
| --- | --- |
| swift test / release build | 现有和新增测试全部通过，原生可执行文件编译成功 |
| WLED 原状态 | 开灯/关灯、不同 udpn、lor 值下启动与停止，设备恢复先前设置；已有 live 不自动接管；旧版本残留可手动恢复；其他持续发帧的源重新激活时拒绝接管 |
| IP 变更、删除、导入 | 旧地址先停止输出和恢复状态，新地址才接管 |
| 频繁启停/睡眠 | 50 次交替点击，最终停止无采集、无发包，无旧任务重新开启 |
| 静态桌面 | 开关平滑分别 30 分钟，WLED 不掉实时模式，Hyperion TCP 不因默认 5 秒 timeout 断开 |
| UDP 断网 / 设备重启 | UI 显示故障，本地连接恢复；实机观察设备是否正确回到同步模式 |
| Hyperion 断网与注册 | 注册拒绝时没有 Image 请求，恢复后重新注册；Clear 后恢复画面 |
| 色彩采样 / 平滑 | 黑白对比测试、灰阶、红绿蓝，RGB 与 BGRA 的算法结果一致；线性过渡到时收敛 |
| 实验 HDR | Apple Silicon Mac 原生 HDR 播放；确认 l10r 与 PQ/P3 标记；灰阶/肤色/高光及 SDR→HDR 切换均正常；显示 HDR→SDR 分辨率标签。发送 Hyperion/HyperHDR 时仅作为 SDR 输入，以免重复色调映射。 |
| CPU/GPU/内存 | 同一 Mac、显示器、尺寸/FPS/灯珠数对照基准，记录 WGlow、WindowServer、GPU、内存及端到端延迟 |

## 后续阶段

实验 HDR 的真实硬件验证、自动/自适应 tone mapping / 3D LUT 与全浮点采样、区域映射预计算、RGBW 与 WLED 分段、源优先级仲裁及持久化设备恢复日志、网络身份识别（IP 与 mDNS 别名）、可控退出/睡眠策略、隔离单组错误、真正的跨设备输出时钟、Keychain 和性能指标。当前手动效果/电源控制的并发仲裁与退出后恢复记录仍需完善；不宣称已通过实机测试。

HDR API 参考：[Apple WWDC24 Capture HDR content with ScreenCaptureKit](https://developer.apple.com/videos/play/wwdc2024/10088/)；[pixelFormat](https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration/pixelformat)。

CI push 构建通过后使用原 build_app.sh 打包 ad-hoc 签名测试 App，生成简单拖拽安装 DMG、验证镜像并作为 Actions artifact 上传（14 天保留）。不会创建正式 Release，正式安装器设计脚本未修改；测试版未公证。
