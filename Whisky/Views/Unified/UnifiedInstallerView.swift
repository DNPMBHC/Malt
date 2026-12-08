// SPDX-License-Identifier: GPL-3.0-or-later
// One-click installer with CrossOver-style Bottle isolation, external SSD selection, and auto runtime provisioning.

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WhiskyKit

struct UnifiedInstallerView: View {
    enum BottleTargetMode: String, CaseIterable, Identifiable {
        case createNew = "新建独立容器"
        case useExisting = "安装到已有容器"
        var id: String { rawValue }
    }

    @ObservedObject var libraryStore: UnifiedGameLibraryStore
    @ObservedObject var orchestrator: UnifiedRuntimeOrchestrator
    @ObservedObject var preferences: UnifiedPreferencesModel
    let onInstallCompleted: () -> Void

    @State private var selectedInstallerURL: URL?; @State private var gameTitle = ""
    @State private var selectedEngine: UnifiedEngineKind = .nativeWine
    @State private var recommendedEngine: UnifiedEngineKind?
    @State private var bottleTargetMode: BottleTargetMode = .createNew; @State private var newBottleName = ""
    @State private var storageLocations: [NativeBottleStorageLocation] = []
    @State private var selectedStorageDirectory: URL?; @State private var existingBottles: [URL] = []
    @State private var selectedExistingBottle: URL?; @State private var isDropTargeted = false
    @State private var isInstalling = false; @State private var isInstallingSteam = false
    @State private var runtimeProgress: WineRuntimeInstallProgress?
    @State private var steamDownloadProgress: WindowsImageDownloadProgress?
    @State private var discoveredWineExes: [URL] = []; @State private var statusMessage: String?
    @State private var errorMessage: String?; @State private var requestedEntry: UnifiedGameEntry?
    @State private var registeredEntry: UnifiedGameEntry?

    var body: some View {
        AppPage(title: "安装游戏", subtitle: "自动按硬盘复用共享内核，支持独立隔离容器、外置硬盘与 Steam 一键部署。") {
            steamQuickInstallCard
            if let prog = runtimeProgress { runtimeProgressBanner(prog) }
            dropZoneCard
            if let installerURL = selectedInstallerURL { configurationCard(for: installerURL) }
            if let reg = registeredEntry {
                registeredConfirmationCard(for: reg)
            } else if let req = requestedEntry { installerPendingCard(for: req) }
            if let error = errorMessage {
                AppSection {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.subheadline).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.onAppear(perform: refreshStorageAndBottles)
    }

    private var steamQuickInstallCard: some View {
        let steamBottle = SteamWineBootstrapService.steamBottleURL(
            libraryStorageURL: libraryStore.storageURL, preferredStorageRoot: selectedStorageDirectory
        )
        let hasSteam = SteamWineBootstrapService.installedSteamExecutableURL(in: steamBottle) != nil
        return AppSection {
            VStack(alignment: .leading, spacing: 10) {
                AppAdaptiveRow {
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: "gamecontroller.fill")
                            .font(.title2).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Steam 一键部署（原生转译）").font(.headline)
                            Text(hasSteam
                                 ? "检测到独立 Steam 容器已就绪，点击直接登记入库并启动。"
                                 : "自动补齐该硬盘共享内核（Wine/DXMT/DXVK），创建独立 Steam 容器并映射外置盘 D:\\。")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } trailing: {
                    Button(action: startSteamOneClickInstall) {
                        HStack(spacing: 6) {
                            if isInstallingSteam { ProgressView().controlSize(.small) } else {
                                Image(systemName: hasSteam ? "checkmark.circle" : "arrow.down.circle.fill")
                            }
                            Text(isInstallingSteam ? "正在自动配置…" : (hasSteam ? "登记 Steam 入库" : "一键安装 Steam"))
                        }
                    }.buttonStyle(.borderedProminent).controlSize(.large).disabled(isInstallingSteam || isInstalling)
                }
                storagePickerRow(label: "安装硬盘位置")
                if let download = steamDownloadProgress, download.expectedBytes > 0 {
                    ProgressView(value: download.fractionCompleted, total: 1.0).progressViewStyle(.linear)
                    let done = Double(download.receivedBytes) / 1_048_576.0
                    let total = Double(download.expectedBytes) / 1_048_576.0
                    Text(String(format: "正在下载 Valve 官方 SteamSetup.exe：%.1f / %.1f MiB", done, total))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 4)
        }
    }
    private func runtimeProgressBanner(_ prog: WineRuntimeInstallProgress) -> some View {
        AppSection(title: "正在自动配置共享转译内核（同盘容器永久复用）") {
            VStack(alignment: .leading, spacing: 6) {
                if prog.expectedBytes > 0 {
                    ProgressView(value: prog.fractionCompleted, total: 1.0).progressViewStyle(.linear)
                    let done = Double(prog.receivedBytes) / 1_048_576.0
                    let total = Double(prog.expectedBytes) / 1_048_576.0
                    let spd = prog.bytesPerSecond / 1_048_576.0
                    let speed = spd >= 0.05 ? String(format: " · %.1f MB/s", spd) : ""
                    Text(String(format: "%@：%.1f / %.1f MiB%@", prog.detail, done, total, speed))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    ProgressView().progressViewStyle(.linear)
                    Text(prog.detail).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
    private var dropZoneCard: some View {
        AppSection {
            AppAdaptiveRow {
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: "arrow.down.doc").font(.title2)
                        .foregroundStyle(isDropTargeted ? Color.accentColor : Color.secondary).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(selectedInstallerURL == nil ? "拖入安装包" : "已选择安装包").font(.headline)
                        Text(selectedInstallerURL == nil
                             ? "支持 .exe 和 .msi，也可以点击选择文件。" : "拖入其他文件或重新选择，即可替换安装包。")
                            .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            } trailing: {
                Button("选择安装包…", action: pickInstallerFile).buttonStyle(.bordered).controlSize(.large)
            }.padding(.vertical, 8)
        }
        .overlay { RoundedRectangle(cornerRadius: 12)
            .strokeBorder(isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 1) }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDrop(providers:))
    }
    private func configurationCard(for installerURL: URL) -> some View {
        AppSection(title: "安装选项") {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(installerURL.lastPathComponent, systemImage: "doc")
                        .font(.subheadline.weight(.medium)).lineLimit(2).truncationMode(.middle)
                    if let rec = recommendedEngine {
                        AppStatusLabel(text: "建议使用\(rec == .antiCheatVM ? "硬件加速容器" : "原生转译")",
                                       systemImage: "sparkles")
                    }
                }
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("游戏名称").font(.caption.weight(.medium))
                        TextField("游戏库显示名称", text: $gameTitle).textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("运行方式").font(.caption.weight(.medium))
                        Picker("运行方式", selection: $selectedEngine) {
                            Text("原生转译").tag(UnifiedEngineKind.nativeWine)
                            Text("硬件加速容器").tag(UnifiedEngineKind.antiCheatVM)
                        }.pickerStyle(.menu).labelsHidden()
                    }.frame(width: 150)
                }
                if selectedEngine == .nativeWine { bottleIsolationSection }
                AppAdaptiveRow {
                    Text(isInstalling ? "正在自动检查内核并启动安装器…" : "缺失依赖会自动补齐，同硬盘容器共用独立内核。")
                        .font(.caption).foregroundStyle(.secondary)
                } trailing: { installActionButton }
            }
        }
    }

    private var bottleIsolationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("原生转译容器隔离（CrossOver 模式）").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Picker("容器模式", selection: $bottleTargetMode) {
                ForEach(BottleTargetMode.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().disabled(isInstalling)
            if bottleTargetMode == .createNew {
                HStack(spacing: 10) {
                    Text("容器名称").font(.caption).foregroundStyle(.secondary)
                    TextField("例如：Steam 或 游戏专用容器", text: $newBottleName).textFieldStyle(.roundedBorder)
                }
                storagePickerRow(label: "容器存放硬盘")
                Text("内置盘容器共用内置内核，外置盘容器共用外置盘独立内核，并自动映射外置盘 D:\\。")
                    .font(.caption2).foregroundStyle(.secondary)
            } else if existingBottles.isEmpty {
                Text("当前暂无已有原生转译容器，请先选择「新建独立容器」。").font(.caption).foregroundStyle(.orange)
            } else {
                Picker("选择已有容器", selection: $selectedExistingBottle) {
                    ForEach(existingBottles, id: \.self) { url in
                        let locTag = WhiskyWineInstaller.externalVolumeRoot(for: url)?.lastPathComponent ?? "内置盘"
                        Text("\(url.lastPathComponent)（\(locTag)）").tag(Optional(url))
                    }
                }.pickerStyle(.menu)
            }
        }.padding(10).background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
    private func storagePickerRow(label: String) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Picker(label, selection: $selectedStorageDirectory) {
                ForEach(storageLocations) { loc in
                    Text("\(loc.displayName)（可用 \(loc.freeGiBText)）").tag(Optional(loc.directoryURL))
                }
                if let custom = selectedStorageDirectory,
                   !storageLocations.contains(where: { $0.directoryURL == custom }) {
                    Text("自选：\(custom.path(percentEncoded: false))").tag(Optional(custom))
                }
            }.pickerStyle(.menu).labelsHidden()
            Spacer()
            Button("自选目录…", action: pickCustomStorageDirectory).controlSize(.small)
                .disabled(isInstalling || isInstallingSteam)
        }
    }
}
private extension UnifiedInstallerView {
    var installActionButton: some View {
        Button(action: startInstallation) {
            HStack(spacing: 8) {
                if isInstalling { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.down.circle") }
                Text(isInstalling ? "正在配置与安装…" : "开始安装").fontWeight(.semibold)
            }
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
        .disabled(isInstalling || isInstallingSteam || (selectedEngine == .nativeWine
            && bottleTargetMode == .useExisting && selectedExistingBottle == nil))
    }

    func refreshStorageAndBottles() {
        let storeURL = libraryStore.storageURL
        storageLocations = SteamWineBootstrapService.availableStorageLocations(libraryStorageURL: storeURL)
        if selectedStorageDirectory == nil {
            selectedStorageDirectory = SteamWineBootstrapService
                .recommendedDefaultStorageLocation(libraryStorageURL: storeURL).directoryURL
        }
        existingBottles = SteamWineBootstrapService.discoverExistingBottles(libraryStorageURL: storeURL)
        if selectedExistingBottle == nil { selectedExistingBottle = existingBottles.first }
    }
    func pickCustomStorageDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择容器与游戏存放目录（推荐外置高速 SSD）"
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { selectedStorageDirectory = url }
    }
    func pickInstallerFile() {
        let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = false
        let exe = UTType(filenameExtension: "exe") ?? .data, msi = UTType(filenameExtension: "msi") ?? .data
        panel.allowedContentTypes = [exe, msi]
        if panel.runModal() == .OK, let url = panel.url { applySelectedInstaller(url) }
    }
    func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) })
        else { return false }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil),
                  ["exe", "msi"].contains(url.pathExtension.lowercased()) else { return }
            Task { @MainActor in applySelectedInstaller(url) }
        }
        return true
    }
    func applySelectedInstaller(_ url: URL) {
        selectedInstallerURL = url; let defaultName = url.deletingPathExtension().lastPathComponent
        gameTitle = defaultName
        if newBottleName.isEmpty || newBottleName == "Default" { newBottleName = defaultName }
        let classified = libraryStore.classifyInstaller(url: url)
        recommendedEngine = classified; selectedEngine = classified
        statusMessage = nil; errorMessage = nil; requestedEntry = nil; registeredEntry = nil; discoveredWineExes = []
    }
    func resolvedTargetBottleURL() -> URL? {
        guard selectedEngine == .nativeWine else { return nil }
        if bottleTargetMode == .useExisting { return selectedExistingBottle }
        let baseRoot = selectedStorageDirectory ?? SteamWineBootstrapService
            .recommendedDefaultStorageLocation(libraryStorageURL: libraryStore.storageURL).directoryURL
        let rawName = newBottleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? gameTitle : newBottleName
        return baseRoot.appending(path: SteamWineBootstrapService.sanitizedBottleName(for: rawName),
                                  directoryHint: .isDirectory)
    }
    func startInstallation() {
        guard let installerURL = selectedInstallerURL else { return }
        isInstalling = true; statusMessage = nil; errorMessage = nil; requestedEntry = nil; registeredEntry = nil
        let settings = preferences.runtimeSettings, engine = selectedEngine, title = gameTitle
        let targetBottle = resolvedTargetBottleURL()
        Task {
            do {
                let entry = try await orchestrator.install(
                    installerURL: installerURL, engineKind: engine, title: title, settings: settings,
                    targetBottleURL: targetBottle, autoProvisionRuntime: true
                ) { prog in Task { @MainActor in runtimeProgress = prog } }
                await MainActor.run {
                    isInstalling = false; runtimeProgress = nil; requestedEntry = entry
                    statusMessage = "安装器已启动（等待你在弹窗中完成安装）。"; refreshStorageAndBottles()
                }
            } catch {
                await MainActor.run {
                    isInstalling = false; runtimeProgress = nil
                    errorMessage = InstalledGameDiscoverySection.redactedMessage(error.localizedDescription)
                }
            }
        }
    }
    func startSteamOneClickInstall() {
        isInstallingSteam = true; steamDownloadProgress = nil; statusMessage = nil
        errorMessage = nil; requestedEntry = nil; registeredEntry = nil
        let settings = preferences.runtimeSettings
        let steamBottle = SteamWineBootstrapService.steamBottleURL(
            libraryStorageURL: libraryStore.storageURL, preferredStorageRoot: selectedStorageDirectory
        )
        Task {
            do {
                let entry = try await orchestrator.installOrRegisterSteam(
                    settings: settings, targetBottleURL: steamBottle,
                    onRuntimeProgress: { prog in Task { @MainActor in runtimeProgress = prog } },
                    onDownloadProgress: { dlProg in Task { @MainActor in steamDownloadProgress = dlProg } }
                )
                await MainActor.run {
                    isInstallingSteam = false; runtimeProgress = nil; steamDownloadProgress = nil
                    if entry.installationState == .ready {
                        registeredEntry = entry; requestedEntry = entry; statusMessage = "Steam 已就绪并登记至游戏库。"
                    } else {
                        requestedEntry = entry; statusMessage = "Steam 安装器已启动，完成后点击「扫描容器内主程序」即可入库。"
                    }; refreshStorageAndBottles()
                }
            } catch {
                await MainActor.run {
                    isInstallingSteam = false; runtimeProgress = nil; steamDownloadProgress = nil
                    errorMessage = InstalledGameDiscoverySection.redactedMessage(error.localizedDescription)
                }
            }
        }
    }
    func installerPendingCard(for entry: UnifiedGameEntry) -> some View {
        AppSection(title: "安装器已启动 · 待登记游戏入口") {
            VStack(alignment: .leading, spacing: 12) {
                AppAdaptiveRow {
                    AppStatusLabel(text: statusMessage ?? "安装器已启动（等待你在弹窗中完成安装）。",
                                   systemImage: "hourglass", tint: .orange).fixedSize(horizontal: false, vertical: true)
                } trailing: {
                    Button("稍后在游戏库处理", action: onInstallCompleted).buttonStyle(.bordered)
                }
                Divider()
                InstalledGameDiscoverySection(
                    entry: entry, orchestrator: orchestrator,
                    onRegistered: { reg in registeredEntry = reg; requestedEntry = reg; errorMessage = nil },
                    onManualFallback: { configureManualExecutable(for: entry) }
                )
            }
        }
    }
    func discoveredWineExecutablesList(for entry: UnifiedGameEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("已发现容器内可执行程序（点击一键入库）").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(discoveredWineExes.prefix(8), id: \.self) { exeURL in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(exeURL.lastPathComponent).font(.subheadline.weight(.medium))
                        Text(exeURL.path(percentEncoded: false)).font(.caption2.monospaced())
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }; Spacer()
                    Button("登记此程序") { registerDiscoveredWineExecutable(exeURL, for: entry) }
                        .buttonStyle(.bordered).controlSize(.small)
                }.padding(8).background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }
    func registerDiscoveredWineExecutable(_ exeURL: URL, for entry: UnifiedGameEntry) {
        var updated = entry; updated.executablePath = exeURL.path(percentEncoded: false)
        updated.launchWorkingDirectory = exeURL.deletingLastPathComponent().path(percentEncoded: false)
        updated.installationState = .ready
        if exeURL.lastPathComponent.lowercased() == "steam.exe" && updated.launchArguments == nil {
            updated.launchArguments = SteamWineBootstrapService.recommendedSteamArguments
        }
        libraryStore.upsert(updated); registeredEntry = updated; requestedEntry = updated
        discoveredWineExes = []; errorMessage = nil
    }
    func registeredConfirmationCard(for entry: UnifiedGameEntry) -> some View {
        AppSection(title: "已核验并登记入库") {
            AppAdaptiveRow {
                VStack(alignment: .leading, spacing: 6) {
                    AppStatusLabel(text: "「\(entry.name)」已完成游戏入口核验并登记入库。",
                                   systemImage: "checkmark.circle", tint: .green)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("主程序：\(InstalledGameDiscoverySection.redactedPath(entry.executablePath))")
                        .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                }
            } trailing: { Button("前往游戏库", action: onInstallCompleted).buttonStyle(.borderedProminent) }
        }
    }
    func configureManualExecutable(for entry: UnifiedGameEntry) {
        guard let path = InstalledGameDiscoverySection.promptManualExecutablePath(
            for: entry, onError: { errorMessage = $0 }
        ) else { return }
        var updated = entry; updated.executablePath = path; updated.installationState = .ready
        libraryStore.upsert(updated); registeredEntry = updated; requestedEntry = updated; errorMessage = nil
    }
}
