import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel
    @Binding var appearance: String

    @AppStorage("prewarmSteamContainer") private var prewarmSteamContainer = ""
    @AppStorage("catalogPrimaryLaunch") private var catalogPrimaryLaunch = true
    @AppStorage(PollingPolicy.highFrequencyKey) private var highFrequency = false

    var body: some View {
        ScrollView {
            settings
                .padding(CDSSpacing.section)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 560, height: 640)
        .background(CDSColor.surface1)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: CDSSpacing.roomy) {
            CDSPageHeader(title: "设置", subtitle: "外观、数据与版本信息。")

            CDSSurface(level: .two, radius: CDSRadius.xl, padding: CDSSpacing.base) {
                VStack(alignment: .leading, spacing: CDSSpacing.snug) {
                    Text("外观").cdsType(12, .semibold)
                    CDSSegmented(selection: $appearance, items: [
                        .init(value: "system", title: "跟随系统"),
                        .init(value: "light", title: "浅色"),
                        .init(value: "dark", title: "深色")
                    ])
                    .frame(width: 300)
                    CDSHairline()
                    Picker("打开 Harbor 时预热 Steam 游戏库", selection: $prewarmSteamContainer) {
                        Text("关闭").tag("")
                        ForEach(model.installedSteamEnvironments) { Text($0.name).tag($0.id.uuidString) }
                    }
                    .fixedSize()
                }
            }

            interactionSettings
            energySettings
            storageSettings

            CDSSurface(level: .two, radius: CDSRadius.xl, padding: CDSSpacing.base) {
                VStack(alignment: .leading, spacing: CDSSpacing.snug) {
                    Text("数据与隐私").cdsType(12, .semibold)
                    CDSKeyValue(label: "游戏与容器", value: "保留在各自的原始位置")
                    CDSHairline()
                    CDSKeyValue(label: "运行组件", value: "固定版本 · 不自动升级")
                    CDSHairline()
                    CDSKeyValue(label: "诊断日志", value: "仅本机保存")
                    HStack(spacing: CDSSpacing.tight) {
                        Button("打开数据目录") { model.reveal(model.paths.dataRoot.path) }
                            .cdsButton(.outline, size: .sm)
                        Button("导出脱敏诊断…") { model.exportDiagnostics() }
                            .cdsButton(.outline, size: .sm)
                    }
                    .padding(.top, 4)
                }
            }

            CDSSurface(level: .two, radius: CDSRadius.xl, padding: CDSSpacing.base) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("关于").cdsType(12, .semibold)
                        Spacer()
                        Text("\(AppPaths.version) · 本地开发预览")
                            .cdsType(10.5, mono: true)
                            .foregroundStyle(CDSColor.textMuted)
                    }
                    Text("原生 macOS 游戏容器管理器。独立项目，非 Valve、Apple 或 Sikarugir 官方产品。尚未进行 Developer ID 公证，不作为公开正式发行版。")
                        .cdsType(10.5)
                        .foregroundStyle(CDSColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var interactionSettings: some View {
        CDSSurface(level: .two, radius: CDSRadius.xl, padding: CDSSpacing.base) {
            VStack(alignment: .leading, spacing: CDSSpacing.snug) {
                Text("交互偏好").cdsType(12, .semibold)
                Picker("双击或按回车", selection: $catalogPrimaryLaunch) {
                    Text("启动或前置窗口").tag(true)
                    Text("仅选中查看详情").tag(false)
                }
            }
        }
    }

    private var energySettings: some View {
        CDSSurface(level: .two, radius: CDSRadius.xl, padding: CDSSpacing.base) {
            VStack(alignment: .leading, spacing: CDSSpacing.snug) {
                Text("后台与节能").cdsType(12, .semibold)
                Picker("状态同步", selection: $highFrequency) {
                    Text("智能节能（推荐）").tag(false)
                    Text("始终保持高频同步").tag(true)
                }
            }
        }
    }

    private var storageSettings: some View {
        CDSSurface(level: .two, radius: CDSRadius.xl, padding: CDSSpacing.base) {
            VStack(alignment: .leading, spacing: CDSSpacing.snug) {
                Text("存储与维护").cdsType(12, .semibold)
                Text("清理 Cache 会移除已下载组件和可确认空闲的 DXMT 着色器缓存。清理后首次启动可能需要重新下载组件或编译着色器。使用中或无法确认状态的环境缓存会保留。")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(StorageMaintenance.Directory.allCases, id: \.self) { directory in
                    CDSHairline()
                    StorageMaintenanceRow(model: model, directory: directory)
                }
            }
        }
    }
}

private struct StorageMaintenanceRow: View {
    let model: AppModel
    let directory: StorageMaintenance.Directory
    @State private var size: Int64?
    @State private var sizeError: String?
    @State private var clearError: String?
    @State private var removedCount: Int?
    @State private var isMeasuring = true
    @State private var isClearing = false

    private var label: String {
        switch directory {
        case .cache: return "缓存（Cache）"
        case .logs: return "日志（Logs）"
        case .launchRequests: return "启动请求（LaunchRequests）"
        case .testReports: return "测试报告（TestReports）"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: CDSSpacing.tight) {
                CDSKeyValue(label: label, value: size.map(Format.bytes) ?? (isMeasuring ? "正在计算…" : "未知"))
                Button(isClearing ? "正在清理…" : "清理…", action: clear)
                    .cdsButton(.outline, size: .sm)
                    .accessibilityLabel("清理\(label)")
                    .disabled(isMeasuring || isClearing)
            }
            if let sizeError {
                Text("无法读取占用空间：\(sizeError)").font(.caption).foregroundStyle(CDSColor.warning)
            }
            if let clearError {
                Text("清理失败：\(clearError)").font(.caption).foregroundStyle(CDSColor.warning)
            } else if let removedCount {
                Text("已清理 \(removedCount) 个文件。").font(.caption).foregroundStyle(CDSColor.textSecondary)
            }
        }
        .task {
            if !isClearing { await measure() }
        }
    }

    private func measure() async {
        isMeasuring = true
        defer { isMeasuring = false }
        do {
            let measuredSize = try await model.storage.size(of: directory)
            guard !Task.isCancelled else { return }
            size = measuredSize
            sizeError = nil
        } catch {
            guard !Task.isCancelled else { return }
            size = nil
            sizeError = error.localizedDescription
        }
    }

    private func clear() {
        guard !isClearing, !isMeasuring,
              Panels.confirm(title: "清理\(label)？", message: "会清理这个目录中可删除的文件，保留活跃任务和新写入的文件。", action: "清理") else { return }
        let cutoff = Date()
        let protection = model.storageProtection
        isClearing = true
        clearError = nil
        removedCount = nil
        Task {
            defer { isClearing = false }
            do {
                removedCount = try await model.storage.clear(directory, protecting: protection, before: cutoff)
            } catch {
                clearError = error.localizedDescription
            }
            await measure()
        }
    }
}
