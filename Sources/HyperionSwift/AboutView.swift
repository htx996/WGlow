import AppKit
import SwiftUI
import HyperionCore

@MainActor
private final class AboutModel: ObservableObject {
    @Published var showsPrivacy = false
    @Published private(set) var result: AppRelease.Status?
    @Published private(set) var errorMessage: String?
    @Published private(set) var isChecking = false
    private var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
        task = nil
        isChecking = false
    }

    func check() {
        guard !isChecking else { return }
        errorMessage = nil
        isChecking = true
        task = Task { [weak self] in
            do {
                let status = try await AppRelease.check()
                guard !Task.isCancelled else { return }
                self?.result = status
            } catch {
                guard !Task.isCancelled else { return }
                if let failure = error as? AppRelease.Failure {
                    self?.errorMessage = failure.localizedDescription
                } else if (error as? URLError)?.code == .timedOut {
                    self?.errorMessage = "检查超时，请稍后再试。"
                } else {
                    self?.errorMessage = "无法连接 GitHub，请检查网络后重试。"
                }
            }
            self?.isChecking = false
            self?.task = nil
        }
    }
}

struct AboutView: View {
    @StateObject private var model = AboutModel()

    private var versionText: String {
        guard let version = AppRelease.version else { return "开发构建" }
        if let build = AppRelease.build { return "版本 \(version)（构建 \(build)）" }
        return "版本 \(version)"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().scaledToFit().frame(width: 104, height: 104)
                    .accessibilityHidden(true)
                Text("WGlow").font(.largeTitle.bold())
                Text(versionText)
                    .font(.body).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.top, 5)

                GroupBox {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.title2).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("软件更新").font(.headline)
                            updateStatus
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 4)
                        if model.isChecking {
                            ProgressView().controlSize(.small).accessibilityLabel("正在检查更新")
                        }
                        if case .available(_, let page) = model.result {
                            Link("前往下载", destination: page)
                                .buttonStyle(.borderedProminent)
                        } else {
                            Button(model.errorMessage == nil ? "检查更新" : "重新检查", action: model.check)
                                .disabled(model.isChecking)
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 9)
                }
                .padding(.top, 26)

                HStack(spacing: 21) {
                    Button("隐私说明", systemImage: "hand.raised") { model.showsPrivacy = true }
                        .buttonStyle(.link)
                    Link(destination: AppRelease.project) { Label("项目主页", systemImage: "house") }
                    Link(destination: AppRelease.releases) { Label("版本记录", systemImage: "clock.arrow.circlepath") }
                    Link(destination: AppRelease.issues) { Label("反馈问题", systemImage: "bubble.left.and.bubble.right") }
                }
                .labelStyle(.titleAndIcon)
                .padding(.top, 22)
            }
            .frame(maxWidth: 500)
            .padding(.horizontal, 24).padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $model.showsPrivacy) { PrivacyNoticeView() }
        .onDisappear { model.cancel() }
    }

    @ViewBuilder private var updateStatus: some View {
        if model.isChecking {
            Text("正在检查更新…")
        } else if let errorMessage = model.errorMessage {
            Text(errorMessage)
        } else {
            switch model.result {
            case .current: Text("已是最新正式版")
            case .ahead(let latest): Text("当前版本高于最新正式版 \(latest)")
            case .available(let version, _): Text("发现新版本 \(version)")
            case nil: Text("从 GitHub 检查最新正式版")
            }
        }
    }
}
