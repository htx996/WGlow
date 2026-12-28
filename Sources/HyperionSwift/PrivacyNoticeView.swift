import SwiftUI

struct PrivacyNoticeView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("隐私说明")
                .font(.title2.bold())
                .padding(.horizontal, 24).padding(.top, 22)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    section("屏幕与输入", icon: "display",
                            "同步时，WGlow 读取所选屏幕的画面，不保存截图或录像。判断唤醒状态时只统计键盘和鼠标事件次数，不读取输入内容。")
                    section("设备与网络", icon: "network",
                            "WGlow 通过局域网查找设备。直连灯带时，WGlow 发送颜色数据和控制指令。使用 Hyperion 时，缩小的屏幕画面会发送到指定服务器。请只连接可信的网络和服务器。")
                    section("本地存储与导出", icon: "internaldrive",
                            "设置和设备恢复记录保存在本机，诊断报告不会自动上传。导出的配置可能包含设备地址和明文访问令牌，分享前请移除。")
                    section("检查更新与反馈", icon: "arrow.triangle.2.circlepath",
                            "仅在点击「检查更新」时，WGlow 才向 GitHub 查询正式版。GitHub 会收到你的 IP 地址和应用版本，不会收到屏幕画面或设备配置。「反馈问题」会在浏览器中打开 GitHub 网页。")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24).padding(.vertical, 18)
                .textSelection(.enabled)
            }
            .frame(height: 348)
            Divider()
            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 530)
        .onExitCommand { dismiss() }
    }

    private func section(_ title: String, icon: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.tint).frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Text(detail).foregroundStyle(.secondary).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
