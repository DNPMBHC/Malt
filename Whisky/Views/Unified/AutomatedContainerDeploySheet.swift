// SPDX-License-Identifier: GPL-3.0-or-later
// One-click Windows 11 ARM64 container creation (zh-CN / en-US), v3.3 debloat, and disk compaction sheet.

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WhiskyKit

@MainActor
struct AutomatedContainerDeploySheet: View {
    enum SourceMode: String, CaseIterable, Identifiable {
        case officialCatalog = "一键官方下载"
        case localISO = "本地官方 ISO"
        case officialURL = "官方 HTTPS 直链"
        var id: String { rawValue }
    }

    @ObservedObject var orchestrator: UnifiedRuntimeOrchestrator
    @ObservedObject var preferences: UnifiedPreferencesModel
    let onDeployed: (AutoDeployReport) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var deployService: ContainerAutoDeployService

    @State private var sourceMode: SourceMode = .officialCatalog
    @State private var selectedLanguage: WindowsOfficialLanguage = .zhCN
    @State private var catalogOptions: [WindowsOfficialImageOption] = []
    @State private var isLoadingCatalog = false
    @State private var catalogError: String?
    @State private var selectedISOURL: URL?
    @State private var officialURLString = ""
    @State private var expectedSHA256 = ""
    @State private var driverDirectoryURL: URL?
    @State private var autoDownloadDrivers = true
    @State private var detectedISOLanguage: String?
    @State private var destinationDirectoryURL: URL
    @State private var containerName = "malt-win11-arm64-zh"
    @State private var diskSizeGiB = 64
    @State private var feedbackMessage: String?
    @State private var feedbackIsError = false
    private let hardwareSnapshot: HardwareProfileSnapshot

    init(orchestrator: UnifiedRuntimeOrchestrator, preferences: UnifiedPreferencesModel,
         onDeployed: @escaping (AutoDeployReport) -> Void) {
        self.orchestrator = orchestrator; self.preferences = preferences; self.onDeployed = onDeployed
        self.hardwareSnapshot = HardwareAutoTuner().detectHardwareProfile()
        _deployService = StateObject(
            wrappedValue: ContainerAutoDeployService(configuration: orchestrator.configuration)
        )
        _driverDirectoryURL = State(initialValue: ContainerBootstrapPreflight.discoverLocalDriverSource(beside: nil))
        _destinationDirectoryURL = State(initialValue: Self.recommendedDefaultDestinationDirectory())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    imageSourceSection; targetContainerSection
                    if deployService.isRunning || deployService.lastReport != nil {
                        AutoDeployProgressSection(deployService: deployService)
                    }
                    if let feedbackMessage {
                        AppStatusLabel(text: feedbackMessage,
                                       systemImage: feedbackIsError ? "exclamationmark.triangle" : "checkmark.circle",
                                       tint: feedbackIsError ? .orange : .green)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.padding(.trailing, 4)
            }
            Divider(); footerActions
        }
        .padding(20).frame(width: 640, height: 600)
        .task { await loadOfficialCatalogIfNeeded() }
    }

    private var headerSection: some View {
        let preset = UnifiedLaunchSettings.containerPreset(
            preferences.runtimeSettings.presetTier, hardware: hardwareSnapshot
        )
        let hostmem = HardwareAutoTuner.recommendedVirglHostmem(
            forPhysicalMemoryBytes: ProcessInfo.processInfo.physicalMemory
        )
        let lang = sourceMode == .officialCatalog ? selectedLanguage.rawValue : detectedISOLanguage
        let chipLine = "当前本机自适应：\(hardwareSnapshot.chipName)（\(hardwareSnapshot.physicalMemoryGiB) GiB · "
            + "\(hardwareSnapshot.displayRefreshRateHz) Hz）→ \(preset.virtualCPUCount) vCPU / "
            + "\(preset.memoryMiB / 1024) GiB RAM / \(hostmem) 显存" + (lang.map { " · 镜像语言 \($0)" } ?? "")
        return VStack(alignment: .leading, spacing: 6) {
            Text("一键创建并精简 Windows 11 ARM64 容器").font(.title3.weight(.semibold))
            Text("直连微软官方通道获取正版镜像，保留 Secure Boot / TPM 2.0，自动注入 VirtIO 3D 驱动与 v3.3 优化。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(chipLine).font(.caption2).foregroundStyle(.secondary)
            Link(destination: ContainerProvisioningService.officialWindowsARM64GuideURL()) {
                Label("微软官方 Windows 11 ARM64 说明页", systemImage: "arrow.up.right.square")
                    .font(.caption.weight(.medium))
            }
        }
    }

    private var imageSourceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("1. 官方 Windows 11 ARM64 镜像来源").font(.subheadline.weight(.medium))
            Picker("镜像来源", selection: $sourceMode) {
                ForEach(SourceMode.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().disabled(deployService.isRunning)
            switch sourceMode {
            case .officialCatalog: officialCatalogSection
            case .localISO: localISOSection
            case .officialURL: officialURLSection
            }
        }
    }

    private var officialCatalogSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("系统语言版本").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Picker("系统语言版本", selection: $selectedLanguage) {
                    ForEach(WindowsOfficialLanguage.allCases) { Text($0.displayName).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().disabled(deployService.isRunning)
                .onChange(of: selectedLanguage) { _, newLang in
                    if ["malt-win11-arm64-zh", "malt-win11-arm64-en", "malt-win11-arm64"].contains(containerName) {
                        containerName = newLang == .zhCN ? "malt-win11-arm64-zh" : "malt-win11-arm64-en"
                    }
                }
            }
            catalogStatusRow
        }.padding(10).background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private var catalogStatusRow: some View {
        HStack(spacing: 8) {
            if isLoadingCatalog {
                ProgressView().controlSize(.small)
                Text("正在查询微软官方 Windows 11 ARM64 目录…").font(.caption).foregroundStyle(.secondary)
            } else if let option = catalogOptions.first(where: { $0.language == selectedLanguage }) {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Windows 11 24H2 ARM64 · \(option.language.displayName) · \(option.sizeGiBText)")
                        .font(.caption.weight(.medium))
                    Text("微软官方直连 · 支持断点续传与官方 SHA-1 完整性校验").font(.caption2).foregroundStyle(.secondary)
                }
            } else if let catalogError {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(catalogError).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("重试") { Task { await loadOfficialCatalogIfNeeded(force: true) } }.controlSize(.small)
            } else {
                Text("点击开始后将自动从微软官方通道下载并校验所选语言镜像。").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var localISOSection: some View {
        HStack(spacing: 10) {
            Text(selectedISOURL?.lastPathComponent ?? "尚未选择本地 .iso 镜像")
                .font(.caption).foregroundStyle(selectedISOURL == nil ? .secondary : .primary)
                .lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("选择本地 ISO…", action: pickLocalISO).disabled(deployService.isRunning)
        }.padding(10).background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
    private var officialURLSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("粘贴微软官方 HTTPS .iso 下载直链", text: $officialURLString)
                .textFieldStyle(.roundedBorder).disabled(deployService.isRunning)
            TextField("可选：官方 SHA-256 校验值（留空跳过）", text: $expectedSHA256)
                .textFieldStyle(.roundedBorder).disabled(deployService.isRunning)
        }
    }
    private var targetContainerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("2. 容器保存位置与 VirtIO 驱动").font(.subheadline.weight(.medium))
            HStack(spacing: 10) {
                TextField("容器名称", text: $containerName).textFieldStyle(.roundedBorder)
                    .disabled(deployService.isRunning)
                Picker("虚拟盘上限", selection: $diskSizeGiB) {
                    Text("64 GiB（推荐稀疏）").tag(64); Text("96 GiB（稀疏）").tag(96); Text("128 GiB（稀疏）").tag(128)
                }.frame(width: 170).disabled(deployService.isRunning)
            }
            destinationDiskRow; driverRow
            if driverDirectoryURL == nil {
                Toggle("自动下载开源官方 VirtIO / QGA 驱动包（推荐，首次下载后本地缓存）", isOn: $autoDownloadDrivers)
                    .font(.caption2).disabled(deployService.isRunning)
            }
        }.padding(12).background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }
    private var destinationDiskRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("保存目录：\(destinationDirectoryURL.path(percentEncoded: false))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if let freeGiB = destinationFreeGiB {
                    let suffix = freeGiB < 25 ? "（不足 25 GiB，请更换外置 SSD）" : ""
                    Text(String(format: "目标磁盘可用空间：%.1f GiB%@", freeGiB, suffix))
                        .font(.caption2).foregroundStyle(freeGiB < 25 ? .orange : .secondary)
                }
            }
            Spacer()
            Button("更改目录…", action: pickDestinationDirectory).disabled(deployService.isRunning)
        }
    }

    private var driverRow: some View {
        HStack(spacing: 10) {
            Text(driverDirectoryURL.map { "驱动包：\($0.lastPathComponent)" }
                 ?? (autoDownloadDrivers ? "将自动下载并缓存开源官方 VirtIO 3D 驱动包" : "未选择 VirtIO / viogpu3d 驱动包"))
                .font(.caption).lineLimit(1)
                .foregroundStyle(driverDirectoryURL == nil && !autoDownloadDrivers ? .orange : .secondary)
            Spacer()
            if driverDirectoryURL != nil { Button("清除") { driverDirectoryURL = nil }.disabled(deployService.isRunning) }
            Button("选择驱动包…", action: pickDriverDirectory).disabled(deployService.isRunning)
        }
    }

    private var footerActions: some View {
        HStack {
            Button(deployService.lastReport?.allPassed == true ? "完成" : "关闭") { dismiss() }
                .disabled(deployService.isRunning)
            Spacer()
            Button(action: startAutomatedDeploy) {
                HStack(spacing: 6) {
                    if deployService.isRunning { ProgressView().controlSize(.small) } else {
                        Image(systemName: "sparkles")
                    }
                    Text(deployService.isRunning ? "正在全自动部署…" : "开始一键下载与部署")
                }
            }.buttonStyle(.borderedProminent).disabled(!canStartDeploy)
        }
    }
}

private extension AutomatedContainerDeploySheet {
    static func recommendedDefaultDestinationDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let defaultLocal = docs.appending(path: "MaltContainers", directoryHint: .isDirectory)
        let localFree = ContainerBootstrapPreflight.availableCapacityBytes(at: docs) ?? 0
        if localFree >= ContainerBootstrapPreflight.minimumNewContainerFreeBytes { return defaultLocal }
        if let bestExt = WhiskyWineInstaller.mountedExternalVolumes().first,
           bestExt.freeBytes >= ContainerBootstrapPreflight.minimumNewContainerFreeBytes {
            return bestExt.url.appending(path: "MaltContainers", directoryHint: .isDirectory)
        }
        return defaultLocal
    }

    var destinationFreeGiB: Double? {
        guard let bytes = ContainerBootstrapPreflight.availableCapacityBytes(at: destinationDirectoryURL)
            ?? WhiskyWineInstaller.availableCapacityBytes(for: destinationDirectoryURL) else { return nil }
        return Double(bytes) / 1_073_741_824.0
    }

    var canStartDeploy: Bool {
        guard !deployService.isRunning, driverDirectoryURL != nil || autoDownloadDrivers,
              !containerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch sourceMode {
        case .officialCatalog: return true
        case .localISO: return selectedISOURL != nil
        case .officialURL:
            let trimmed = officialURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            return URL(string: trimmed)?.scheme?.lowercased() == "https"
        }
    }

    func loadOfficialCatalogIfNeeded(force: Bool = false) async {
        if !force && !catalogOptions.isEmpty { return }
        isLoadingCatalog = true
        catalogError = nil
        do { catalogOptions = try await WindowsOfficialCatalogService().fetchARM64Options() } catch {
            catalogError = error.localizedDescription
        }
        isLoadingCatalog = false
    }

    func pickLocalISO() {
        let panel = NSOpenPanel()
        panel.title = "选择官方 Windows 11 ARM64 ISO 镜像"
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        if let isoType = UTType(filenameExtension: "iso") { panel.allowedContentTypes = [isoType] }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        selectedISOURL = url
        detectedISOLanguage = ContainerBootstrapPreflight.detectSetupUILanguage(for: url)
        if driverDirectoryURL == nil {
            driverDirectoryURL = ContainerBootstrapPreflight.discoverLocalDriverSource(beside: url)
        }
    }

    func pickDestinationDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择容器保存目录（建议使用高速 SSD）"
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { destinationDirectoryURL = url }
    }

    func pickDriverDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择 VirtIO / viogpu3d / QGA 驱动目录或驱动 ISO"
        panel.canChooseFiles = true; panel.canChooseDirectories = true
        if let isoType = UTType(filenameExtension: "iso") { panel.allowedContentTypes = [isoType, .folder] }
        if panel.runModal() == .OK, let url = panel.url { driverDirectoryURL = url }
    }

    func startAutomatedDeploy() {
        feedbackMessage = nil; feedbackIsError = false
        let imageSource: AutoDeployImageSource
        switch sourceMode {
        case .officialCatalog: imageSource = .officialCatalog(language: selectedLanguage)
        case .localISO:
            guard let isoURL = selectedISOURL else { return }
            imageSource = .localISO(isoURL)
        case .officialURL:
            let trimmed = officialURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let remoteURL = URL(string: trimmed) else { return }
            let hash = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
            imageSource = .officialDownloadURL(remoteURL, expectedSHA256: hash.isEmpty ? nil : hash)
        }
        let request = AutoDeployRequest(
            imageSource: imageSource, destinationDirectory: destinationDirectoryURL,
            containerName: containerName, diskSizeGiB: diskSizeGiB,
            driverDirectory: driverDirectoryURL, autoDownloadDrivers: autoDownloadDrivers,
            launchSettings: preferences.runtimeSettings
        )
        Task {
            do {
                let report = try await deployService.deployNewContainer(request: request)
                _ = try? await orchestrator.importPlayableContainer(
                    at: URL(filePath: report.containerPath), confirmedStopped: true
                )
                await MainActor.run {
                    feedbackIsError = false
                    feedbackMessage = report.compactionReport.map {
                        String(format: "容器创建与瘦身完成（%.1f GiB → %.1f GiB），已登记为当前受管容器。",
                               $0.beforeGiB, $0.afterGiB)
                    } ?? "容器创建与优化完成，已自动登记为当前受管容器。"
                    onDeployed(report)
                }
            } catch {
                await MainActor.run {
                    feedbackIsError = true
                    feedbackMessage = InstalledGameDiscoverySection.redactedMessage(error.localizedDescription)
                }
            }
        }
    }
}

@MainActor
private struct AutoDeployProgressSection: View {
    @ObservedObject var deployService: ContainerAutoDeployService
    private var completedCount: Int {
        deployService.steps.filter { $0.state == .succeeded || $0.state == .skipped }.count
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("自动化部署进度").font(.subheadline.weight(.medium)); Spacer()
                Text("\(completedCount) / \(deployService.steps.count)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            ProgressView(value: Double(completedCount) / Double(max(1, deployService.steps.count)), total: 1.0)
                .progressViewStyle(.linear)
            if let prog = deployService.downloadProgress, prog.expectedBytes > 0 {
                let rec = Double(prog.receivedBytes) / 1_073_741_824.0
                let exp = Double(prog.expectedBytes) / 1_073_741_824.0
                let speed = prog.bytesPerSecond / 1_048_576.0
                let speedText = speed >= 0.05 ? String(format: " · %.1f MB/s", speed) : ""
                ProgressView(value: prog.fractionCompleted, total: 1.0).progressViewStyle(.linear)
                Text(String(format: "%@：%.2f / %.2f GiB%@", prog.label ?? "正在下载官方镜像", rec, exp, speedText))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(deployService.steps) { step in
                    HStack(alignment: .top, spacing: 8) {
                        stepIcon(for: step.state).padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(step.stage.displayTitle).font(.caption.weight(.semibold))
                            Text(InstalledGameDiscoverySection.redactedMessage(step.detail))
                                .font(.caption2).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }.padding(10).background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder
    private func stepIcon(for state: ProvisioningStepState) -> some View {
        switch state {
        case .pending: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
        case .running: ProgressView().controlSize(.mini)
        case .succeeded, .skipped: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }
}
