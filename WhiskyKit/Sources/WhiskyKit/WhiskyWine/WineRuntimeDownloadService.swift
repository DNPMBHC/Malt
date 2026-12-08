// SPDX-License-Identifier: GPL-3.0-or-later
// Reliable multi-component native Wine runtime installer (Wine Core + DXMT + DXVK) replacing legacy Whisky CDN.

import Combine
import Foundation
import SemanticVersion

/// Installation stage for the native Wine translation runtime.
public enum WineRuntimeInstallStage: String, CaseIterable, Identifiable, Sendable {
    case wineCore
    case dxmt
    case dxvk
    case verify

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .wineCore: return "Wine 核心引擎（CrossOver 兼容补丁版）"
        case .dxmt: return "DXMT 图形直译层（DirectX 10/11 → Metal）"
        case .dxvk: return "DXVK 图形兼容层（DirectX 9/10/11 → Vulkan）"
        case .verify: return "校验可执行权限与运行环境清单"
        }
    }
}

/// Progress snapshot for native Wine runtime deployment.
public struct WineRuntimeInstallProgress: Equatable, Sendable {
    public let stage: WineRuntimeInstallStage
    public let detail: String
    public let receivedBytes: Int64
    public let expectedBytes: Int64
    public let bytesPerSecond: Double

    public var fractionCompleted: Double {
        guard expectedBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(receivedBytes) / Double(expectedBytes)))
    }
}

/// Downloads, extracts, normalizes, and verifies native Wine + DXMT + DXVK under `WhiskyWineInstaller.libraryFolder`.
public final class WineRuntimeDownloadService: ObservableObject, @unchecked Sendable {
    /// Target version written into `Libraries/WhiskyWineVersion.plist` after successful verification.
    public static let bundledTargetVersion = SemanticVersion(11, 0, 0)

    /// Minimum free disk space recommended for downloading and unpacking Wine + DXMT + DXVK (2.5 GiB).
    public static let minimumRequiredFreeBytes: Int64 = 2_684_354_560

    /// Verified self-contained macOS Wine mirrors (include full `lib/*.dylib` such as `libinotify` & `libgnutls`).
    public static let wineCoreCandidateURLs: [URL] = [
        "https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.21/wine-staging-11.21-macos-x64.tar.xz",
        "https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.21/wine-devel-11.21-macos-x64.tar.xz"
    ].compactMap(URL.init(string:))

    public static let dxmtDownloadURL = URL(
        string: "https://github.com/3Shain/dxmt/releases/download/v0.80/dxmt-v0.80-builtin.tar.gz"
    ) ?? URL(filePath: "/")

    public static let dxvkDownloadURL = URL(
        string: "https://github.com/Gcenx/DXVK-macOS/releases/download/v1.10.3-20230507-repack/"
            + "dxvk-macOS-async-v1.10.3-20230507-repack.tar.gz"
    ) ?? URL(filePath: "/")

    @Published public private(set) var isInstalling: Bool = false
    @Published public private(set) var progress: WineRuntimeInstallProgress?
    @Published public private(set) var completedStages: Set<WineRuntimeInstallStage> = []
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var didSucceed: Bool = false

    private let fileManager: FileManager
    private let commandRunner: UnifiedRuntimeOrchestrator.CommandRunner

    public init(
        fileManager: FileManager = .default,
        commandRunner: UnifiedRuntimeOrchestrator.CommandRunner? = nil
    ) {
        self.fileManager = fileManager
        self.commandRunner = commandRunner ?? { exe, args, env in
            try await OrchestratorProcessRunner.run(executable: exe, arguments: args, environment: env)
        }
    }

    /// Recommends an external SSD runtime folder automatically if the system volume is low on free space.
    public static func recommendedRuntimeRoot(fileManager: FileManager = .default) -> URL {
        let current = WhiskyWineInstaller.applicationFolder
        if let free = WhiskyWineInstaller.availableCapacityBytes(for: current, fileManager: fileManager),
           free >= minimumRequiredFreeBytes {
            return current
        }
        if let bestExternal = WhiskyWineInstaller.mountedExternalVolumes(fileManager: fileManager).first,
           bestExternal.freeBytes >= minimumRequiredFreeBytes {
            return bestExternal.url.appending(path: "MaltRuntime", directoryHint: .isDirectory)
        }
        return current
    }

    /// Executes full download + extraction + normalization + verification of Wine Core, DXMT, and DXVK.
    public func installAllComponents(targetApplicationFolder: URL? = nil) async throws {
        await MainActor.run {
            self.isInstalling = true
            self.errorMessage = nil
            self.didSucceed = false
            self.completedStages = []
            self.progress = WineRuntimeInstallProgress(
                stage: .wineCore, detail: "正在检查磁盘空间与目标路径…",
                receivedBytes: 0, expectedBytes: 0, bytesPerSecond: 0
            )
        }

        let appFolder = (targetApplicationFolder ?? WhiskyWineInstaller.applicationFolder).standardizedFileURL
        if appFolder != WhiskyWineInstaller.defaultApplicationFolder.standardizedFileURL {
            WhiskyWineInstaller.setCustomRuntimeLocation(appFolder)
        }

        do {
            try WhiskyWineInstaller.validateWineStorageVolume(at: appFolder, fileManager: fileManager)
            try validateFreeSpace(at: appFolder)
            let libraryFolder = appFolder.appending(path: "Libraries", directoryHint: .isDirectory)
            let downloadsDir = appFolder.appending(path: ".RuntimeDownloads", directoryHint: .isDirectory)
            try fileManager.createDirectory(at: libraryFolder, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: downloadsDir, withIntermediateDirectories: true)

            // Stage 1: Wine Core
            try await installWineCore(into: libraryFolder, downloadsDir: downloadsDir)
            await markCompleted(.wineCore)

            // Stage 2: DXMT (D3D10/11 -> Metal)
            try await installDXMT(into: libraryFolder, downloadsDir: downloadsDir)
            await markCompleted(.dxmt)

            // Stage 3: DXVK (D3D9/10/11 -> Vulkan fallback)
            try await installDXVK(into: libraryFolder, downloadsDir: downloadsDir)
            await markCompleted(.dxvk)

            // Stage 4: Verify binaries & dynamic library linking before stamping manifest
            await updateProgress(stage: .verify, detail: "正在核验 Wine / wineserver 可执行性与动态库依赖…")
            try await verifyInstallation(in: libraryFolder)
            try writeVersionPlist(in: libraryFolder, version: Self.bundledTargetVersion)
            await markCompleted(.verify)

            await MainActor.run {
                self.isInstalling = false
                self.didSucceed = true
                self.progress = WineRuntimeInstallProgress(
                    stage: .verify, detail: "原生转译组件（Wine + DXMT + DXVK）已就绪。",
                    receivedBytes: 1, expectedBytes: 1, bytesPerSecond: 0
                )
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            await MainActor.run {
                self.isInstalling = false
                self.didSucceed = false
                self.errorMessage = message
            }
            throw error
        }
    }
}

private extension WineRuntimeDownloadService {
    func validateFreeSpace(at folder: URL) throws {
        if let free = WhiskyWineInstaller.availableCapacityBytes(for: folder, fileManager: fileManager),
           free < Self.minimumRequiredFreeBytes {
            let haveGiB = String(format: "%.1f", Double(free) / 1_073_741_824.0)
            throw UnifiedOrchestrationError.backendUnavailable(
                "目标磁盘剩余空间不足（当前 \(haveGiB) GiB，至少需要 2.5 GiB）。请在上方切换至外置高速磁盘后重试。"
            )
        }
    }

    func installWineCore(into libraryFolder: URL, downloadsDir: URL) async throws {
        let wineDest = libraryFolder.appending(path: "Wine", directoryHint: .isDirectory)
        if await isWineCoreHealthy(in: libraryFolder) {
            await updateProgress(stage: .wineCore, detail: "检测到健康可用的 Wine 核心引擎，跳过重复下载。")
            return
        }
        if fileManager.fileExists(atPath: wineDest.path(percentEncoded: false)) {
            try? fileManager.removeItem(at: wineDest)
        }

        let archiveURL = try await downloadFirstAvailable(
            candidates: Self.wineCoreCandidateURLs,
            stage: .wineCore,
            label: "正在下载 Wine 核心引擎",
            downloadsDir: downloadsDir
        )

        await updateProgress(stage: .wineCore, detail: "正在解压并规范化 Wine 核心目录…")
        let stageDir = downloadsDir.appending(path: "extract-wine-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: stageDir) }

        try await unpackArchive(archiveURL, to: stageDir)
        guard let wineRoot = locateWineRoot(inside: stageDir) else {
            throw UnifiedOrchestrationError.commandFailed("解压后的 Wine 包中未找到 bin/wine 或 bin/wine64。")
        }

        if fileManager.fileExists(atPath: wineDest.path(percentEncoded: false)) {
            try fileManager.removeItem(at: wineDest)
        }
        try fileManager.moveItem(at: wineRoot, to: wineDest)
        try ensureWine64Symlink(in: wineDest)
        try await removeQuarantine(at: wineDest)
    }
    func installDXMT(into libraryFolder: URL, downloadsDir: URL) async throws {
        if WhiskyWineInstaller.dxmtWineFolder(in: libraryFolder, fileManager: fileManager) != nil {
            await updateProgress(stage: .dxmt, detail: "检测到已安装的 DXMT 图形层，跳过重复下载。"); return
        }
        let archiveURL = try await downloadFirstAvailable(
            candidates: [Self.dxmtDownloadURL], stage: .dxmt,
            label: "正在下载 DXMT v0.80 图形直译层", downloadsDir: downloadsDir
        )
        await updateProgress(stage: .dxmt, detail: "正在部署 DXMT 金属直译 DLL 与 winemetal.so…")
        let stageDir = downloadsDir.appending(path: "extract-dxmt-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: stageDir) }
        try await unpackArchive(archiveURL, to: stageDir)
        guard let dxmtWin64 = locateDirectoryContaining("d3d11.dll", named: "x86_64-windows", inside: stageDir) else {
            throw UnifiedOrchestrationError.commandFailed("解压后的 DXMT 包结构异常（缺少 x86_64-windows/d3d11.dll）。")
        }
        let dxmtDest = libraryFolder.appending(path: "DXMT", directoryHint: .isDirectory)
        if fileManager.fileExists(atPath: dxmtDest.path(percentEncoded: false)) {
            try fileManager.removeItem(at: dxmtDest)
        }
        try fileManager.createDirectory(at: dxmtDest, withIntermediateDirectories: true)
        try fileManager.moveItem(at: dxmtWin64.deletingLastPathComponent(), to: dxmtDest.appending(path: "wine"))
        try await removeQuarantine(at: dxmtDest)
    }
    func installDXVK(into libraryFolder: URL, downloadsDir: URL) async throws {
        let dxvkDest = libraryFolder.appending(path: "DXVK", directoryHint: .isDirectory)
        if fileManager.fileExists(atPath: dxvkDest.appending(path: "x64/d3d11.dll").path(percentEncoded: false)) {
            await updateProgress(stage: .dxvk, detail: "检测到已安装的 DXVK 兼容层，跳过重复下载。"); return
        }
        let archiveURL = try await downloadFirstAvailable(
            candidates: [Self.dxvkDownloadURL], stage: .dxvk,
            label: "正在下载 DXVK 图形兼容层", downloadsDir: downloadsDir
        )
        await updateProgress(stage: .dxvk, detail: "正在部署 DXVK DLL 组件…")
        let stageDir = downloadsDir.appending(path: "extract-dxvk-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: stageDir) }
        try await unpackArchive(archiveURL, to: stageDir)
        guard let x64Dir = locateDirectoryContaining("d3d11.dll", named: "x64", inside: stageDir) else {
            throw UnifiedOrchestrationError.commandFailed("解压后的 DXVK 包结构异常（缺少 x64/d3d11.dll）。")
        }
        if fileManager.fileExists(atPath: dxvkDest.path(percentEncoded: false)) {
            try fileManager.removeItem(at: dxvkDest)
        }
        try fileManager.moveItem(at: x64Dir.deletingLastPathComponent(), to: dxvkDest)
        try await removeQuarantine(at: dxvkDest)
    }

    func downloadFirstAvailable(
        candidates: [URL],
        stage: WineRuntimeInstallStage,
        label: String,
        downloadsDir: URL
    ) async throws -> URL {
        var lastError: Error?
        let bootstrap = WindowsImageBootstrapService(commandRunner: commandRunner)
        for url in candidates {
            let filename = url.lastPathComponent
            let finalURL = downloadsDir.appending(path: filename)
            if fileManager.fileExists(atPath: finalURL.path(percentEncoded: false)),
               let attrs = try? fileManager.attributesOfItem(atPath: finalURL.path(percentEncoded: false)),
               let size = (attrs[.size] as? NSNumber)?.int64Value, size > 1_048_576 {
                return finalURL
            }
            do {
                let downloaded = try await bootstrap.downloadArchiveWithResume(
                    from: url, destinationURL: finalURL, label: label, fileManager: fileManager
                ) { [weak self] dlProgress in
                    Task { @MainActor in
                        self?.progress = WineRuntimeInstallProgress(
                            stage: stage, detail: dlProgress.label ?? label,
                            receivedBytes: dlProgress.receivedBytes, expectedBytes: dlProgress.expectedBytes,
                            bytesPerSecond: dlProgress.bytesPerSecond
                        )
                    }
                }
                return downloaded
            } catch {
                lastError = error
            }
        }
        throw lastError ?? UnifiedOrchestrationError.backendUnavailable("所有开源镜像源下载均未成功，请检查网络或代理后重试。")
    }

    func unpackArchive(_ archiveURL: URL, to destination: URL) async throws {
        let result = try await commandRunner(
            "/usr/bin/tar",
            ["-xf", archiveURL.path(percentEncoded: false), "-C", destination.path(percentEncoded: false)],
            ["__DEMOAPP_TIMEOUT_SECONDS": "600"]
        )
        guard result.exitCode == 0 else {
            throw UnifiedOrchestrationError.commandFailed(
                "解压组件 \(archiveURL.lastPathComponent) 失败（tar exit \(result.exitCode)）。"
            )
        }
    }

    func locateWineRoot(inside root: URL) -> URL? {
        guard let enumerator = fileManager.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
        ) else { return nil }
        var fallbackWineDir: URL?
        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            let isWineBin = name == "wine64" || name == "wine"
            if isWineBin && fileURL.deletingLastPathComponent().lastPathComponent == "bin" {
                let candidateRoot = fileURL.deletingLastPathComponent().deletingLastPathComponent()
                if name == "wine64" { return candidateRoot }
                if fallbackWineDir == nil { fallbackWineDir = candidateRoot }
            }
        }
        return fallbackWineDir
    }

    func locateDirectoryContaining(_ filename: String, named dirName: String, inside root: URL) -> URL? {
        guard let enumerator = fileManager.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return nil }
        let targetFile = filename.lowercased()
        for case let fileURL as URL in enumerator where fileURL.lastPathComponent.lowercased() == targetFile {
            let parent = fileURL.deletingLastPathComponent()
            if parent.lastPathComponent.lowercased() == dirName.lowercased() { return parent }
        }
        return nil
    }

    func ensureWine64Symlink(in wineRoot: URL) throws {
        let binDir = wineRoot.appending(path: "bin", directoryHint: .isDirectory)
        let wine64 = binDir.appending(path: "wine64")
        let wine = binDir.appending(path: "wine")
        if !fileManager.fileExists(atPath: wine64.path(percentEncoded: false)),
           fileManager.fileExists(atPath: wine.path(percentEncoded: false)) {
            try fileManager.createSymbolicLink(atPath: wine64.path(percentEncoded: false), withDestinationPath: "wine")
        }
    }

    func removeQuarantine(at url: URL) async throws {
        _ = try? await commandRunner(
            "/usr/bin/xattr",
            ["-dr", "com.apple.quarantine", url.path(percentEncoded: false)],
            ["__DEMOAPP_TIMEOUT_SECONDS": "60"]
        )
    }

    func isWineCoreHealthy(in libraryFolder: URL) async -> Bool {
        let binDir = libraryFolder.appending(path: "Wine/bin")
        let wine64 = binDir.appending(path: "wine64").path(percentEncoded: false)
        let wineserver = binDir.appending(path: "wineserver").path(percentEncoded: false)
        guard fileManager.isExecutableFile(atPath: wine64),
              fileManager.isExecutableFile(atPath: wineserver) else { return false }
        let libDir = libraryFolder.appending(path: "Wine/lib").path(percentEncoded: false)
        let env = ["DYLD_FALLBACK_LIBRARY_PATH": "\(libDir):/usr/lib", "__DEMOAPP_TIMEOUT_SECONDS": "15"]
        guard let wineRes = try? await commandRunner(wine64, ["--version"], env), wineRes.exitCode == 0,
              let srvRes = try? await commandRunner(wineserver, ["--version"], env), srvRes.exitCode == 0 else {
            return false
        }
        return true
    }

    func verifyInstallation(in libraryFolder: URL) async throws {
        let binDir = libraryFolder.appending(path: "Wine/bin")
        let wine64 = binDir.appending(path: "wine64").path(percentEncoded: false)
        let wineserver = binDir.appending(path: "wineserver").path(percentEncoded: false)
        guard fileManager.isExecutableFile(atPath: wine64),
              fileManager.isExecutableFile(atPath: wineserver) else {
            throw UnifiedOrchestrationError.backendUnavailable("Wine 核心可执行文件校验失败（缺少 wine64 或 wineserver）。")
        }
        let libDir = libraryFolder.appending(path: "Wine/lib").path(percentEncoded: false)
        let env = ["DYLD_FALLBACK_LIBRARY_PATH": "\(libDir):/usr/lib", "__DEMOAPP_TIMEOUT_SECONDS": "15"]
        let srvRes = try await commandRunner(wineserver, ["--version"], env)
        guard srvRes.exitCode == 0 else {
            let errText = srvRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw UnifiedOrchestrationError.commandFailed("Wine 内核动态库自检失败（wineserver 无法启动）：\(errText)")
        }
    }
    func writeVersionPlist(in libraryFolder: URL, version: SemanticVersion) throws {
        let plistURL = libraryFolder.appending(path: "WhiskyWineVersion.plist")
        let encoder = PropertyListEncoder(); encoder.outputFormat = .xml
        try encoder.encode(WhiskyWineVersion(version: version)).write(to: plistURL, options: .atomic)
    }
    func updateProgress(stage: WineRuntimeInstallStage, detail: String) async {
        await MainActor.run {
            self.progress = WineRuntimeInstallProgress(
                stage: stage, detail: detail, receivedBytes: 0, expectedBytes: 0, bytesPerSecond: 0
            )
        }
    }
    func markCompleted(_ stage: WineRuntimeInstallStage) async {
        await MainActor.run { self.completedStages.insert(stage) }
    }
}
