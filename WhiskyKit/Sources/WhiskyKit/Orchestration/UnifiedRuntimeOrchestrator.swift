// SPDX-License-Identifier: GPL-3.0-or-later
// Unified runtime orchestrator bridging native Wine bottles and embedded single-app containers.

// Keep the orchestration facade and its startup transactions together.
// swiftlint:disable file_length

import AppKit
import Combine
import Foundation

/// Configuration overrides for locating embedded helpers, Wine binaries, scripts, and SSD VM bundles.
public struct UnifiedOrchestratorConfiguration: Sendable {
  public let utmCustomAppPath: String
  public let utmAppPath: String
  public let goldenManagerScriptPath: String?
  public let kioskShellScriptPath: String?
  public let defaultPlayableVMBundlePath: String?
  public let defaultBottleURL: URL?
  public let appBundleURL: URL?
  public let workspaceRootURL: URL?
  public let volumesRootURL: URL
  public let wineBinaryURL: URL?
  public let wineLibraryFolderURL: URL?
  public let appShellWindowSize: String
  public let appShellStateDirectory: URL?
  public let localVMSearchRoots: [URL]?
  public let containerControlBinaryURL: URL?
  public let guestAgentReadinessTimeout: TimeInterval
  public let runtimePythonURL: URL?
  public let playableSelectionStorageURL: URL
  public let userNetProxyBinaryURL: URL?

  public init(
    utmCustomAppPath: String = "/Applications/UTM-Custom.app",
    utmAppPath: String = "/Applications/UTM.app",
    goldenManagerScriptPath: String? = nil,
    kioskShellScriptPath: String? = nil,
    defaultPlayableVMBundlePath: String? = nil,
    defaultBottleURL: URL? = nil,
    appBundleURL: URL? = nil,
    workspaceRootURL: URL? = nil,
    volumesRootURL: URL = URL(filePath: "/Volumes"),
    wineBinaryURL: URL? = nil,
    wineLibraryFolderURL: URL? = nil,
    appShellWindowSize: String = "1280x800",
    appShellStateDirectory: URL? = nil,
    localVMSearchRoots: [URL]? = nil,
    containerControlBinaryURL: URL? = nil,
    guestAgentReadinessTimeout: TimeInterval = 90,
    runtimePythonURL: URL? = nil,
    playableSelectionStorageURL: URL? = nil,
    userNetProxyBinaryURL: URL? = nil
  ) {
    self.utmCustomAppPath = utmCustomAppPath
    self.utmAppPath = utmAppPath
    self.goldenManagerScriptPath = goldenManagerScriptPath
    self.kioskShellScriptPath = kioskShellScriptPath
    self.defaultPlayableVMBundlePath = defaultPlayableVMBundlePath
    self.defaultBottleURL = defaultBottleURL
    self.appBundleURL = appBundleURL
    self.workspaceRootURL = workspaceRootURL
    self.volumesRootURL = volumesRootURL
    self.wineBinaryURL = wineBinaryURL
    self.wineLibraryFolderURL = wineLibraryFolderURL
    self.appShellWindowSize = appShellWindowSize
    self.appShellStateDirectory = appShellStateDirectory
    self.localVMSearchRoots = localVMSearchRoots
    self.containerControlBinaryURL = containerControlBinaryURL
    self.guestAgentReadinessTimeout = min(180, max(0.1, guestAgentReadinessTimeout))
    self.runtimePythonURL = runtimePythonURL
    self.playableSelectionStorageURL = playableSelectionStorageURL
      ?? PlayableContainerSelection.defaultStorageURL(fileManager: .default)
    self.userNetProxyBinaryURL = userNetProxyBinaryURL
  }
}

/// Unified entry point for launching, installing, and health-checking Wine and container titles.
public final class UnifiedRuntimeOrchestrator: ObservableObject, @unchecked Sendable {
  public typealias CommandRunner =
    @Sendable (String, [String], [String: String]) async throws -> OrchestratorCommandResult

  @Published public private(set) var activeEntryID: UUID?
  @Published public private(set) var lastStatusMessage: String = ""
  @Published public private(set) var nativeNetworkPermissionState: NativeNetworkPermissionSnapshot?
  @Published public private(set) var latestTelemetryLogURL: URL?

  public let libraryStore: UnifiedGameLibraryStore
  public let configuration: UnifiedOrchestratorConfiguration

  private let fileManager: FileManager
  private let commandRunner: CommandRunner
  private let helperRunningProbe: @Sendable (String) async -> Bool
  private let runtimeSettingsCapabilityProbe: @Sendable (String) -> Bool
  private let appShellSessionBridge: AppShellSessionBridge
  private let helperIdentityProbe: @Sendable (String) async -> String?
  private let managedUserNetProxy: ManagedUserNetProxyService
  private let vmnetStatusProbe: @Sendable () -> NativeVMNetStatus
  private let telemetryCollector: GameTelemetryCollector
  private var guestSelfHealTask: Task<Void, Never>?

  public init(
    libraryStore: UnifiedGameLibraryStore = UnifiedGameLibraryStore(),
    configuration: UnifiedOrchestratorConfiguration = UnifiedOrchestratorConfiguration(),
    fileManager: FileManager = .default,
    commandRunner: CommandRunner? = nil,
    helperRunningProbe: (@Sendable (String) async -> Bool)? = nil,
    runtimeSettingsCapabilityProbe: (@Sendable (String) -> Bool)? = nil,
    appShellSessionBridge: AppShellSessionBridge = AppShellSessionBridge(),
    helperIdentityProbe: (@Sendable (String) async -> String?)? = nil,
    managedUserNetProxy: ManagedUserNetProxyService = ManagedUserNetProxyService(),
    vmnetStatusProbe: (@Sendable () -> NativeVMNetStatus)? = nil,
    telemetryCollector: GameTelemetryCollector? = nil
  ) {
    self.libraryStore = libraryStore
    self.configuration = configuration
    self.fileManager = fileManager
    let resolvedRunner = commandRunner ?? Self.defaultCommandRunner
    let resolvedHelperProbe = helperRunningProbe ?? Self.isContainerHelperRunning
    self.commandRunner = resolvedRunner
    self.helperRunningProbe = resolvedHelperProbe
    self.runtimeSettingsCapabilityProbe = runtimeSettingsCapabilityProbe ?? Self.supportsRuntimeSettings
    self.appShellSessionBridge = appShellSessionBridge
    self.helperIdentityProbe = helperIdentityProbe ?? Self.containerHelperIdentity
    self.managedUserNetProxy = managedUserNetProxy
    self.vmnetStatusProbe = vmnetStatusProbe ?? { UnifiedRuntimeDiscovery.detectNativeVMNetStatus() }
    self.telemetryCollector = telemetryCollector ?? GameTelemetryCollector(
      commandRunner: resolvedRunner,
      helperRunningProbe: resolvedHelperProbe
    )
    self.latestTelemetryLogURL = GameTelemetryCollector.latestTelemetryLogURL(fileManager: fileManager)
  }

  deinit {
    let proxy = managedUserNetProxy
    let collector = telemetryCollector
    Task {
      await collector.stopSession(reason: "orchestrator_deinit")
      await proxy.stop()
    }
  }

  public func resolvedRuntimePaths() -> ResolvedRuntimePaths {
    UnifiedRuntimeDiscovery.resolve(configuration: configuration, fileManager: fileManager)
  }

  public func nativeVMNetStatus() -> NativeVMNetStatus {
    vmnetStatusProbe()
  }

  /// Applies or restores the bridge only after the management helper verifies the VM is stopped.
  @discardableResult
  public func configureNativeNetwork(
    for entry: UnifiedGameEntry,
    restore: Bool = false
  ) async throws -> NativeContainerNetworkConfigurationResult {
    guard entry.engineKind == .antiCheatVM else {
      throw UnifiedOrchestrationError.backendUnavailable("此网络设置仅适用于容器运行环境。")
    }
    let resolved = resolvedRuntimePaths()
    guard let vmPath = entry.vmBundlePath ?? resolved.playableVMBundlePath,
      UnifiedRuntimeDiscovery.isUsablePlayableVMBundle(vmPath, fileManager: fileManager)
    else {
      throw UnifiedOrchestrationError.missingVMBundle(entry.vmBundlePath ?? "")
    }
    guard let python = resolved.pythonExecutablePath,
      let script = resolved.goldenManagerScriptPath,
      let control = resolvedContainerControlBinary(resolved: resolved)
    else {
      throw UnifiedOrchestrationError.backendUnavailable(
        "安装包缺少网络管理组件。请安装包含内嵌管理运行时的完整应用。"
      )
    }
    if !restore && !nativeVMNetStatus().socketActive {
      throw UnifiedOrchestrationError.backendUnavailable(
        "请先申请原生网络权限，并在系统设置中批准网络服务，待服务就绪后重试。"
      )
    }
    let helper = try await prepareContainerForNetworkConfiguration(resolved: resolved, vmPath: vmPath, control: control)
    var arguments = ["-I", script, "configure-network", "--playable", vmPath, "--utmctl", control]
    if restore { arguments.append("--restore") }
    let result = try await commandRunner(
      python, arguments,
      [
        "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1", "__DEMOAPP_TIMEOUT_SECONDS": "25"
      ])
    guard result.exitCode == 0,
      let data = result.stdout.data(using: .utf8),
      let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      report["configured"] as? Bool == true,
      report["config_verified"] as? Bool == true,
      report["dry_run"] as? Bool == false,
      report["restored"] as? Bool == restore,
      report["network_mode"] as? String == (restore ? "restored" : "socket-vmnet")
    else {
      throw UnifiedOrchestrationError.commandFailed(
        "未修改运行中的或状态未知的容器。请正常关闭容器，确认桥接服务可用后重试。"
      )
    }
    try await reloadContainerNetworkConfiguration(helper: helper, vmPath: vmPath)
    let outcome = NativeContainerNetworkConfigurationResult(
      networkMode: restore ? "restored" : "socket-vmnet", restored: restore,
      changed: report["changed"] as? Bool ?? false
    )
    lastStatusMessage = restore ? "已恢复容器原有网络配置。" : "已配置容器桥接网络；下次启动后请核验实际连接。"
    return outcome
  }

  public func launch(entry: UnifiedGameEntry, settings: UnifiedLaunchSettings? = nil) async throws {
    guard entry.installationState != .installerRequested else {
      throw UnifiedOrchestrationError.backendUnavailable(
        "安装器请求已提交。请完成安装并选择真正的游戏主程序，再使用快速启动。"
      )
    }
    let hardware = HardwareAutoTuner().detectHardwareProfile()
    let settings = (settings ?? UnifiedLaunchSettings.load()).resolved(
      for: entry, hardware: hardware)
    activeEntryID = entry.id
    defer { activeEntryID = nil }

    switch entry.engineKind {
    case .nativeWine:
      try await launchWineEntry(entry, settings: settings)
    case .antiCheatVM:
      try await launchAntiCheatVMEntry(entry, settings: settings)
    }

    if settings.enablePerformanceTelemetryLogging {
      let logURL = await startTelemetrySession(for: entry, settings: settings, hardware: hardware)
      await MainActor.run { self.latestTelemetryLogURL = logURL }
    }

    var updated = entry
    updated.lastPlayedAt = Date()
    libraryStore.upsert(updated)
    lastStatusMessage =
      entry.engineKind == .nativeWine
      ? "已提交启动请求：\(entry.name)。原生游戏的分辨率与资源由游戏自身管理。"
      : "已提交启动请求：\(entry.name)。输入与缓存设置需正常关闭 Windows 并完全退出容器引擎后，重新打开时生效。"
  }

  public func install(
    installerURL: URL,
    engineKind: UnifiedEngineKind,
    title: String,
    settings: UnifiedLaunchSettings? = nil,
    targetBottleURL: URL? = nil,
    autoProvisionRuntime: Bool = false,
    onRuntimeProgress: (@Sendable (WineRuntimeInstallProgress) -> Void)? = nil
  ) async throws -> UnifiedGameEntry {
    let installerPath = installerURL.path(percentEncoded: false)
    guard fileManager.isReadableFile(atPath: installerPath),
      (try? installerURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    else {
      throw UnifiedOrchestrationError.missingInstaller(installerPath)
    }

    let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedTitle =
      cleanTitle.isEmpty
      ? installerURL.deletingPathExtension().lastPathComponent
      : cleanTitle

    let settings = settings ?? UnifiedLaunchSettings.load()
    let entry: UnifiedGameEntry
    switch engineKind {
    case .nativeWine:
      entry = try await installViaWine(
        installerURL: installerURL,
        title: resolvedTitle,
        settings: settings,
        explicitBottleURL: targetBottleURL,
        autoProvisionRuntime: autoProvisionRuntime,
        onRuntimeProgress: onRuntimeProgress
      )
    case .antiCheatVM:
      entry = try await installViaAntiCheatVM(
        installerURL: installerURL, title: resolvedTitle, settings: settings)
    }

    libraryStore.upsert(entry)
    lastStatusMessage = "安装器启动请求已提交。安装完成后请选择游戏主程序。"
    return entry
  }

  public func healthStatus() -> [String: Bool] {
    let resolved = resolvedRuntimePaths()
    let wineBinary = resolvedWineBinaryURL(for: nil).path(percentEncoded: false)
    let wineReady = fileManager.isExecutableFile(atPath: wineBinary)
      || WhiskyWineInstaller.isAnySharedRuntimeInstalled(fileManager: fileManager)
    let embeddedHelperReady = resolved.isEmbeddedHelper && resolved.containerHelperBinaryPath != nil
    let utmCustomReady = resolved.containerHelperBinaryPath != nil
    let settingsContractReady = resolved.containerHelperBinaryPath.map(runtimeSettingsCapabilityProbe) ?? false
    let utmAppReady = fileManager.fileExists(atPath: configuration.utmAppPath)
    let goldenManagerReady = resolved.goldenManagerScriptPath != nil
    let kioskScriptReady = resolved.kioskShellScriptPath != nil
    let playableVMDiscovered = resolved.playableVMBundlePath != nil
    let vmnetStatus = nativeVMNetStatus()
    let controlReady = resolvedContainerControlBinary(resolved: resolved) != nil
    let storeParent = libraryStore.storageURL.deletingLastPathComponent().path(
      percentEncoded: false)
    let storeWritable =
      fileManager.isWritableFile(atPath: storeParent)
      || fileManager.isWritableFile(
        atPath: fileManager.homeDirectoryForCurrentUser.path(percentEncoded: false))

    return [
      "wine_ready": wineReady,
      "runtime_python_ready": resolved.pythonExecutablePath != nil,
      "container_control_ready": controlReady,
      "container_settings_contract_ready": settingsContractReady,
      "native_network_service_bundled": NativeNetworkPermissionService.validatePayload(
        in: configuration.appBundleURL ?? Bundle.main.bundleURL
      ),
      "guest_config_valid": resolved.playableVMBundlePath.map {
        (try? ContainerGuestDispatcher.vmIdentifier(bundlePath: $0)) != nil
      } ?? false,
      "network_management_ready": resolved.pythonExecutablePath != nil && goldenManagerReady
        && controlReady,
      "embedded_helper_ready": embeddedHelperReady,
      "embedded_scripts_ready": resolved.usesEmbeddedScripts,
      "utm_custom_ready": utmCustomReady,
      "utm_app_ready": utmAppReady,
      "golden_manager_ready": goldenManagerReady,
      "kiosk_shell_script_ready": kioskScriptReady,
      "playable_vm_discovered": playableVMDiscovered,
      "vmnet_kernel_direct_ready": vmnetStatus.socketActive,
      "managed_user_net_proxy_bundled": resolved.userNetProxyBinaryPath != nil,
      "non_slirp_network_ready": vmnetStatus.socketActive || resolved.userNetProxyBinaryPath != nil,
      "library_store_writable": storeWritable,
      "anti_cheat_vm_ready": utmCustomReady && playableVMDiscovered && kioskScriptReady
        && controlReady && settingsContractReady
    ]
  }
}

public extension UnifiedRuntimeOrchestrator {
  @MainActor
  @discardableResult
  func refreshNativeNetworkStatus() -> NativeNetworkPermissionSnapshot {
    let snapshot = NativeNetworkPermissionService(
      appBundleURL: configuration.appBundleURL ?? Bundle.main.bundleURL
    ).status()
    nativeNetworkPermissionState = snapshot
    return snapshot
  }

  @MainActor
  @discardableResult
  func requestNativeNetworkAuthorization() -> NativeNetworkPermissionSnapshot {
    let snapshot = NativeNetworkPermissionService(
      appBundleURL: configuration.appBundleURL ?? Bundle.main.bundleURL
    ).requestAuthorization()
    nativeNetworkPermissionState = snapshot
    return snapshot
  }

  @MainActor
  func openNativeNetworkApprovalSettings() {
    NativeNetworkPermissionService(
      appBundleURL: configuration.appBundleURL ?? Bundle.main.bundleURL
    ).openApprovalSettings()
  }

  @MainActor
  @discardableResult
  func revokeNativeNetworkAuthorization() async -> NativeNetworkPermissionSnapshot {
    let snapshot = await NativeNetworkPermissionService(
      appBundleURL: configuration.appBundleURL ?? Bundle.main.bundleURL
    ).revokeAuthorization()
    nativeNetworkPermissionState = snapshot
    return snapshot
  }

  /// Directly opens the playable Windows container desktop without hijacking a single guest executable.
  func launchWindowsContainer(
    entry: UnifiedGameEntry? = nil,
    settings: UnifiedLaunchSettings? = nil,
    title: String? = nil
  ) async throws {
    let hardware = HardwareAutoTuner().detectHardwareProfile()
    let baseSettings = settings ?? UnifiedLaunchSettings.load()
    let effectiveSettings = entry.map { baseSettings.resolved(for: $0, hardware: hardware) } ?? baseSettings
    let resolved = resolvedRuntimePaths()
    guard let vmPath = resolveUsableVMBundlePath(for: entry, resolved: resolved) else {
      throw UnifiedOrchestrationError.missingVMBundle(entry?.vmBundlePath ?? "")
    }
    let windowTitle = title ?? entry?.name ?? "Windows 11 容器"
    let dispatcher = try containerDispatcher(resolved: resolved, vmPath: vmPath)
    if let entryID = entry?.id { activeEntryID = entryID }
    defer { activeEntryID = nil }

    try await applyContainerResources(
      effectiveSettings, vmPath: vmPath, dispatcher: dispatcher, resolved: resolved, title: windowTitle)
    if let helper = resolved.containerHelperBinaryPath, !(await helperRunningProbe(helper)) {
      _ = try? VirtualUSBTransferService.ensureRemovableUSBSlot(in: vmPath, fileManager: fileManager)
    }
    let binding = try await startContainerHelper(
      resolved: resolved, vmPath: vmPath, title: windowTitle, settings: effectiveSettings)
    try? await appShellSessionBridge.resetCompact(bindingID: binding.id)
    if let helper = resolved.containerHelperBinaryPath {
      await Self.revealContainerHelperWindow(helper)
    }
    if effectiveSettings.enablePerformanceTelemetryLogging {
      let telemetryEntry = entry ?? UnifiedGameEntry(
        name: windowTitle,
        executablePath: vmPath,
        engineKind: .antiCheatVM,
        presetTier: effectiveSettings.presetTier,
        vmBundlePath: vmPath,
        installationState: .ready
      )
      let logURL = await startTelemetrySession(
        for: telemetryEntry, settings: effectiveSettings, hardware: hardware)
      await MainActor.run { self.latestTelemetryLogURL = logURL }
    }
    if var updated = entry {
      updated.lastPlayedAt = Date()
      libraryStore.upsert(updated)
    }
    lastStatusMessage = "Windows 容器已打开，请直接在容器桌面中启动游戏或登录器。"
    scheduleGuestDisplayAndCursorSelfHeal(vmPath: vmPath, resolved: resolved)
  }

  private func scheduleGuestDisplayAndCursorSelfHeal(
    vmPath: String,
    resolved: ResolvedRuntimePaths
  ) {
    guestSelfHealTask?.cancel()
    guard let vmID = try? ContainerGuestDispatcher.vmIdentifier(bundlePath: vmPath) else { return }
    let executor = ContainerProvisioningGuestExecutor(
      configuration: configuration,
      commandRunner: commandRunner,
      vmnetStatusProvider: vmnetStatusProbe,
      shaderCacheOverrideURL: nil,
      guestReadinessVerifier: nil
    )
    let localFileManager = fileManager
    guestSelfHealTask = Task.detached(priority: .utility) { [weak self] in
      if let message = await executor.ensureDisplayAndCursorHealthOnLaunch(
        vmIdentifier: vmID,
        resolved: resolved,
        fileManager: localFileManager
      ) {
        await MainActor.run {
          self?.lastStatusMessage = message
        }
      }
    }
  }

  /// Packages host files into an ISO and hot-mounts it via the virtual removable USB drive slot.
  func mountFilesViaVirtualUSB(
    _ sourceURLs: [URL],
    autoOpenInGuest: Bool = true
  ) async throws -> VirtualUSBTransferReceipt {
    let resolved = resolvedRuntimePaths()
    guard let vmPath = resolved.playableVMBundlePath,
      UnifiedRuntimeDiscovery.isUsablePlayableVMBundle(vmPath, fileManager: fileManager)
    else {
      throw VirtualUSBTransferError.missingContainerBundle
    }
    let vmID = try ContainerGuestDispatcher.vmIdentifier(bundlePath: vmPath)
    let isRunning: Bool
    if let helper = resolved.containerHelperBinaryPath {
      isRunning = await helperRunningProbe(helper)
    } else {
      isRunning = false
    }
    if !isRunning {
      _ = try? VirtualUSBTransferService.ensureRemovableUSBSlot(in: vmPath, fileManager: fileManager)
    }
    let receipt = try await VirtualUSBTransferService.stageAndMountFiles(
      sourceURLs,
      vmBundlePath: vmPath,
      vmIdentifier: vmID,
      isContainerRunning: isRunning,
      commandRunner: commandRunner,
      fileManager: fileManager
    )
    guard receipt.mountedLive, autoOpenInGuest,
      let control = resolvedContainerControlBinary(resolved: resolved)
    else {
      return receipt
    }
    let action = await autoOpenVirtualUSBInGuest(
      control: control,
      vmIdentifier: vmID,
      fileNames: receipt.fileNames
    )
    return VirtualUSBTransferReceipt(
      fileNames: receipt.fileNames,
      totalBytes: receipt.totalBytes,
      imageFileName: receipt.imageFileName,
      hasRemovableSlot: receipt.hasRemovableSlot,
      mountedLive: receipt.mountedLive,
      autoOpenedAction: action
    )
  }

  private func autoOpenVirtualUSBInGuest(
    control: String,
    vmIdentifier: String,
    fileNames: [String]
  ) async -> String? {
    let installer = VirtualUSBTransferService.preferredAutoLaunchInstaller(from: fileNames)
    let script = VirtualUSBTransferService.guestAutoOpenPowerShell(installerFileName: installer)
    let encoded = ContainerGuestDispatcher.encodedPowerShell(script)
    let execRes = try? await commandRunner(
      control,
      ["exec", vmIdentifier, "--cmd", "powershell.exe", "-NoProfile", "-EncodedCommand", encoded],
      ["__DEMOAPP_TIMEOUT_SECONDS": "25"]
    )
    if let stdout = execRes?.stdout, stdout.contains("MALT_USB_OPENED:LAUNCH:") {
      return installer.map { "已在 Windows 桌面自动启动「\($0)」" }
    }
    if let stdout = execRes?.stdout, stdout.contains("MALT_USB_OPENED:EXPLORER:") {
      return "已在 Windows 桌面自动打开 MALT_USB 盘符"
    }
    return nil
  }

  /// Ejects the mounted virtual USB transfer drive and removes the temporary ISO.
  func ejectVirtualUSB() throws {
    let resolved = resolvedRuntimePaths()
    guard let vmPath = resolved.playableVMBundlePath else {
      throw VirtualUSBTransferError.missingContainerBundle
    }
    let vmID = try ContainerGuestDispatcher.vmIdentifier(bundlePath: vmPath)
    VirtualUSBTransferService.eject(vmBundlePath: vmPath, vmIdentifier: vmID, fileManager: fileManager)
  }

  /// Temporarily enables Windows Update in the running guest to install zh-CN IME dictionaries & pack.
  func repairGuestChineseIME() async throws -> String {
    let resolved = resolvedRuntimePaths()
    guard let vmPath = resolved.playableVMBundlePath,
      let control = resolvedContainerControlBinary(resolved: resolved)
    else {
      throw UnifiedOrchestrationError.backendUnavailable("未找到正在运行的容器或来宾控制组件。")
    }
    let vmID = try ContainerGuestDispatcher.vmIdentifier(bundlePath: vmPath)
    let script = VirtualUSBTransferService.guestChineseIMERepairPowerShell()
    let encoded = ContainerGuestDispatcher.encodedPowerShell(script)
    let result = try await commandRunner(
      control,
      ["exec", vmID, "--cmd", "powershell.exe", "-NoProfile", "-EncodedCommand", encoded],
      ["__DEMOAPP_TIMEOUT_SECONDS": "300"]
    )
    try ContainerGuestDispatcher.requireAutomationAccess(result)
    if result.stdout.contains("ZH_CN_IME_REPAIR_INSTALLED") {
      return "简体中文语言包与微软拼音词库已安装完成，重启一次 Windows 即可彻底生效且不再弹窗。"
    }
    throw UnifiedOrchestrationError.commandFailed(
      "简体中文词库尚未完成安装，请确认容器已联网且 C 盘留有至少 2 GiB 空间后重试。"
    )
  }

  /// Constructs the native WhiskyKit Wine launch environment with per-volume shared runtime routing.
  func buildWineEnvironment(
    for bottleURL: URL, settings: UnifiedLaunchSettings? = nil
  ) -> [String: String] {
    let bottle = Bottle(bottleUrl: bottleURL, readOnly: true)
    let libraryFolder = resolvedWineLibraryFolderURL(for: bottleURL)
    let wineLib = libraryFolder.appending(path: "Wine/lib").path(percentEncoded: false)
    let wineBin = libraryFolder.appending(path: "Wine/bin").path(percentEncoded: false)
    let basePath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
    var wineEnv: [String: String] = [
      "WINEPREFIX": bottleURL.path(percentEncoded: false),
      "WINEDEBUG": "fixme-all",
      "GST_DEBUG": "1",
      "DYLD_FALLBACK_LIBRARY_PATH": "\(wineLib):/usr/lib",
      "PATH": "\(wineBin):\(basePath)"
    ]
    bottle.settings.environmentVariables(
      wineEnv: &wineEnv,
      bottleURL: bottleURL,
      libraryFolder: libraryFolder
    )
    return (settings ?? UnifiedLaunchSettings.load()).applyingWineCachePolicy(to: wineEnv)
  }

  func activeManagedUserNetProxyEndpoint() async -> ManagedUserNetProxyEndpoint? {
    await managedUserNetProxy.activeEndpoint()
  }

  func stopManagedUserNetProxy() async {
    await managedUserNetProxy.stop()
  }

  @discardableResult
  func stopPerformanceTelemetry(reason: String = "manual_stop") async -> URL? {
    let url = await telemetryCollector.stopSession(reason: reason)
    await MainActor.run { self.latestTelemetryLogURL = url }
    return url
  }

  fileprivate func startTelemetrySession(
    for entry: UnifiedGameEntry,
    settings: UnifiedLaunchSettings,
    hardware: HardwareProfileSnapshot
  ) async -> URL {
    let resolved = resolvedRuntimePaths()
    let vmPath = entry.vmBundlePath ?? resolved.playableVMBundlePath
    let vmID = vmPath.flatMap { try? ContainerGuestDispatcher.vmIdentifier(bundlePath: $0) }
    let networkMode: String
    if entry.engineKind == .nativeWine {
      networkMode = "host_native"
    } else if nativeVMNetStatus().socketActive {
      networkMode = "vmnet_kernel_direct"
    } else if await managedUserNetProxy.activeEndpoint() != nil {
      networkMode = "malt_net_proxy"
    } else {
      networkMode = "emulated_fallback"
    }
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    let context = GameTelemetrySessionContext(
      gameName: entry.name,
      engineKind: entry.engineKind,
      executablePath: entry.executablePath,
      settings: settings,
      hardware: hardware,
      networkMode: networkMode,
      appVersion: version,
      controlBinaryPath: resolvedContainerControlBinary(resolved: resolved),
      vmIdentifier: vmID,
      helperBinaryPath: resolved.containerHelperBinaryPath
    )
    return await telemetryCollector.startSession(context: context)
  }
}

extension UnifiedRuntimeOrchestrator {
  /// One-click CrossOver-style Steam setup: auto-provisions the shared per-volume Wine/DXMT/DXVK runtime if missing,
  /// downloads Valve's official `SteamSetup.exe`, prepares an isolated Steam Bottle (with D:\ external drive mapping),
  /// and launches setup (or registers existing steam.exe).
  @discardableResult
  public func installOrRegisterSteam(
    settings: UnifiedLaunchSettings? = nil,
    targetBottleURL: URL? = nil,
    onRuntimeProgress: (@Sendable (WineRuntimeInstallProgress) -> Void)? = nil,
    onDownloadProgress: (@Sendable (WindowsImageDownloadProgress) -> Void)? = nil
  ) async throws -> UnifiedGameEntry {
    let bottleURL = targetBottleURL
      ?? configuration.defaultBottleURL
      ?? SteamWineBootstrapService.steamBottleURL(
        libraryStorageURL: libraryStore.storageURL, fileManager: fileManager
      )
    try fileManager.createDirectory(at: bottleURL, withIntermediateDirectories: true)
    try await ensureSharedWineRuntime(for: bottleURL, onRuntimeProgress: onRuntimeProgress)

    let resolvedSettings = settings ?? UnifiedLaunchSettings.load()
    if let existingSteam = SteamWineBootstrapService.installedSteamExecutableURL(
      in: bottleURL, fileManager: fileManager
    ) {
      SteamWineBootstrapService.configureExternalDriveMapping(for: bottleURL, fileManager: fileManager)
      let entry = UnifiedGameEntry(
        name: "Steam",
        executablePath: existingSteam.path(percentEncoded: false),
        launchArguments: SteamWineBootstrapService.recommendedSteamArguments,
        launchWorkingDirectory: existingSteam.deletingLastPathComponent().path(percentEncoded: false),
        engineKind: .nativeWine,
        presetTier: .balanced,
        bottleURL: bottleURL,
        installationState: .ready
      )
      libraryStore.upsert(entry)
      lastStatusMessage = "已检测到已安装的 Steam，已登记至游戏库可直接启动。"
      return entry
    }

    let setupURL = try await SteamWineBootstrapService.downloadOfficialSteamSetup(
      fileManager: fileManager, onProgress: onDownloadProgress
    )
    let entry = try await installViaWine(
      installerURL: setupURL,
      title: "Steam",
      settings: resolvedSettings,
      explicitBottleURL: bottleURL,
      autoProvisionRuntime: true,
      onRuntimeProgress: onRuntimeProgress
    )
    libraryStore.upsert(entry)
    lastStatusMessage = "官方 Steam 安装器已启动，完成安装后即可在游戏库一键启动 Steam。"
    return entry
  }

  /// Discovers installed Windows executables inside a native Wine Bottle (e.g. `steam.exe` or game binaries).
  public func discoverNativeWineExecutables(for entry: UnifiedGameEntry, query: String? = nil) -> [URL] {
    guard let bottleURL = entry.bottleURL ?? configuration.defaultBottleURL else { return [] }
    return SteamWineBootstrapService.discoverNativeExecutables(
      in: bottleURL, query: query ?? entry.name, fileManager: fileManager
    )
  }

  /// Completely uninstalls a native Wine Bottle: terminates its wineserver, deletes the entire Bottle directory
  /// (including drive_c, registry, and per-bottle shader caches) without touching shared `MaltRuntime` kernels,
  /// and removes all library entries pointing to that Bottle.
  public func uninstallNativeBottle(at bottleURL: URL) async throws {
    let target = bottleURL.standardizedFileURL
    let path = target.path(percentEncoded: false)
    guard fileManager.fileExists(atPath: path) else {
      removeLibraryEntries(matchingBottleURL: target)
      return
    }
    let hasDriveC = fileManager.fileExists(atPath: target.appending(path: "drive_c").path(percentEncoded: false))
    let hasMeta = fileManager.fileExists(atPath: target.appending(path: "Metadata.plist").path(percentEncoded: false))
    let isSharedRuntime = path.contains("/MaltRuntime") || target.lastPathComponent == "Libraries"
    let isValidBottle = hasDriveC || hasMeta
    guard isValidBottle, !isSharedRuntime else {
      throw UnifiedOrchestrationError.backendUnavailable("安全拦截：目标路径不是可卸载的原生转译容器目录。")
    }

    // 1. Gracefully kill any running Wine processes inside this Bottle
    let libFolder = resolvedWineLibraryFolderURL(for: target)
    let wineserver = libFolder.appending(path: "Wine/bin/wineserver").path(percentEncoded: false)
    if fileManager.isExecutableFile(atPath: wineserver) {
      let wineLib = libFolder.appending(path: "Wine/lib").path(percentEncoded: false)
      _ = try? await commandRunner(
        wineserver,
        ["-k"],
        [
          "WINEPREFIX": path,
          "DYLD_FALLBACK_LIBRARY_PATH": "\(wineLib):/usr/lib",
          "__DEMOAPP_TIMEOUT_SECONDS": "15"
        ]
      )
      try? await Task.sleep(nanoseconds: 500_000_000)
    }

    // 2. Remove the Bottle directory (removeItem removes symlinks like dosdevices/d: without deleting targets)
    try fileManager.removeItem(at: target)

    // 3. Clean up all library entries bound to this Bottle
    removeLibraryEntries(matchingBottleURL: target)
    lastStatusMessage = "已完全卸载原生转译容器「\(target.lastPathComponent)」并清理关联游戏条目。"
  }

  /// Removes a game entry from the library, optionally performing a full container uninstall for native Wine.
  public func removeGameEntry(_ entry: UnifiedGameEntry, deleteContainer: Bool) async throws {
    if deleteContainer, entry.engineKind == .nativeWine, let bottleURL = entry.bottleURL {
      try await uninstallNativeBottle(at: bottleURL)
    } else {
      libraryStore.remove(id: entry.id)
    }
  }

  private func removeLibraryEntries(matchingBottleURL bottleURL: URL) {
    let targetPath = bottleURL.standardizedFileURL.path(percentEncoded: false)
    for entry in libraryStore.entries
    where entry.bottleURL?.standardizedFileURL.path(percentEncoded: false) == targetPath {
      libraryStore.remove(id: entry.id)
    }
  }

  /// Resolves the shared `Libraries` folder for a bottle (same-volume shared runtime first, then installed fallback).
  fileprivate func resolvedWineLibraryFolderURL(for bottleURL: URL?) -> URL {
    if let explicit = configuration.wineLibraryFolderURL { return explicit }
    if let embedded = embeddedWineLibraryFolderURL() { return embedded }
    return WhiskyWineInstaller.resolveLibraryFolder(forBottleURL: bottleURL, fileManager: fileManager)
  }

  fileprivate func resolvedWineBinaryURL(for bottleURL: URL? = nil) -> URL {
    if let explicit = configuration.wineBinaryURL { return explicit }
    return resolvedWineLibraryFolderURL(for: bottleURL).appending(path: "Wine/bin/wine64")
  }

  /// Ensures a shared per-volume Wine + DXMT + DXVK runtime exists using safe one-way fallback:
  /// same-volume preferred, external->internal always allowed, internal->external only when internal lacks space.
  fileprivate func ensureSharedWineRuntime(
    for bottleURL: URL,
    onRuntimeProgress: (@Sendable (WineRuntimeInstallProgress) -> Void)?
  ) async throws {
    try WhiskyWineInstaller.validateWineStorageVolume(at: bottleURL, fileManager: fileManager)
    if configuration.wineBinaryURL != nil || embeddedWineLibraryFolderURL() != nil {
      try validateWineRuntime(binaryPath: resolvedWineBinaryURL(for: bottleURL).path(percentEncoded: false))
      return
    }
    let sameVolumeRoot = WhiskyWineInstaller.sharedRuntimeRoot(forBottleURL: bottleURL)
    if WhiskyWineInstaller.isRuntimeInstalled(atApplicationFolder: sameVolumeRoot, fileManager: fileManager),
       await isWineServerRunnable(atApplicationFolder: sameVolumeRoot) {
      return
    }
    let isExternalBottle = WhiskyWineInstaller.externalVolumeRoot(for: bottleURL) != nil
    let targetRoot: URL
    if let free = WhiskyWineInstaller.availableCapacityBytes(for: sameVolumeRoot, fileManager: fileManager),
       free >= WineRuntimeDownloadService.minimumRequiredFreeBytes {
      targetRoot = sameVolumeRoot
    } else if isExternalBottle,
              WhiskyWineInstaller.isRuntimeInstalled(
                atApplicationFolder: WhiskyWineInstaller.defaultApplicationFolder, fileManager: fileManager
              ) {
      // Safe one-way fallback: external bottle reuses faster internal NVMe runtime.
      return
    } else if !isExternalBottle,
              !WhiskyWineInstaller.hasSpaceForInternalRuntime(fileManager: fileManager),
              WhiskyWineInstaller.isAnySharedRuntimeInstalled(fileManager: fileManager) {
      lastStatusMessage = "内置硬盘空间不足，当前容器应急共用外置盘内核（运行期间请勿拔出外置盘）。"
      return
    } else {
      targetRoot = WineRuntimeDownloadService.recommendedRuntimeRoot(fileManager: fileManager)
    }

    try WhiskyWineInstaller.validateWineStorageVolume(at: targetRoot, fileManager: fileManager)
    let downloader = WineRuntimeDownloadService(fileManager: fileManager, commandRunner: commandRunner)
    let cancellable = downloader.$progress.sink { progress in
      if let progress { onRuntimeProgress?(progress) }
    }
    defer { cancellable.cancel() }
    try await downloader.installAllComponents(targetApplicationFolder: targetRoot)
  }

  private func isWineServerRunnable(atApplicationFolder appFolder: URL) async -> Bool {
    let srv = appFolder.appending(path: "Libraries/Wine/bin/wineserver").path(percentEncoded: false)
    guard fileManager.isExecutableFile(atPath: srv) else { return false }
    let lib = appFolder.appending(path: "Libraries/Wine/lib").path(percentEncoded: false)
    let env = ["DYLD_FALLBACK_LIBRARY_PATH": "\(lib):/usr/lib", "__DEMOAPP_TIMEOUT_SECONDS": "10"]
    return (try? await commandRunner(srv, ["--version"], env))?.exitCode == 0
  }

  fileprivate func embeddedWineLibraryFolderURL() -> URL? {
    let app = configuration.appBundleURL ?? Bundle.main.bundleURL
    let folder = app.appending(path: "Contents/Resources/Libraries")
    return fileManager.isExecutableFile(
      atPath: folder.appending(path: "Wine/bin/wine64").path(percentEncoded: false))
      ? folder : nil
  }

  fileprivate func launchWineEntry(_ entry: UnifiedGameEntry, settings: UnifiedLaunchSettings)
    async throws {
    guard let bottleURL = entry.bottleURL ?? configuration.defaultBottleURL else {
      throw UnifiedOrchestrationError.missingBottleURL(entry.name)
    }
    guard fileManager.fileExists(atPath: entry.executablePath) else {
      throw UnifiedOrchestrationError.missingExecutable(entry.executablePath)
    }
    let wineBinary = resolvedWineBinaryURL(for: bottleURL).path(percentEncoded: false)
    try validateWineRuntime(binaryPath: wineBinary)
    guard fileManager.fileExists(atPath: bottleURL.path(percentEncoded: false)) else {
      throw UnifiedOrchestrationError.backendUnavailable("游戏运行环境已移动或不可访问，请重新选择运行环境。")
    }
    let libraryFolder = resolvedWineLibraryFolderURL(for: bottleURL)
    if WhiskyWineInstaller.isUsingExternalRuntimeFallback(
      forBottleURL: bottleURL, resolvedLibraryFolder: libraryFolder
    ) {
      lastStatusMessage = "当前内置盘容器正在应急共用外置盘内核，游戏运行期间请勿拔出外置盘。"
    }
    SteamWineBootstrapService.configureExternalDriveMapping(for: bottleURL, fileManager: fileManager)
    SteamWineBootstrapService.syncGraphicsBackendDLLs(
      for: bottleURL, libraryFolder: libraryFolder, fileManager: fileManager
    )
    var environment = buildWineEnvironment(for: bottleURL, settings: settings)
    let isSteam = URL(filePath: entry.executablePath).lastPathComponent.lowercased() == "steam.exe"
    if isSteam {
      for (key, value) in SteamWineBootstrapService.recommendedSteamEnvironment where environment[key] == nil {
        environment[key] = value
      }
    }
    var launchArgs = ["start", "/unix", entry.executablePath]
    if let rawArgs = entry.launchArguments?.trimmingCharacters(in: .whitespacesAndNewlines), !rawArgs.isEmpty {
      launchArgs.append(contentsOf: rawArgs.split(separator: " ").map(String.init))
    } else if isSteam {
      launchArgs.append(SteamWineBootstrapService.recommendedSteamArguments)
    }
    let result = try await commandRunner(
      wineBinary,
      launchArgs,
      environment
    )
    guard result.exitCode == 0 else {
      throw UnifiedOrchestrationError.commandFailed(result.stderr)
    }
  }

  fileprivate func launchAntiCheatVMEntry(
    _ entry: UnifiedGameEntry, settings: UnifiedLaunchSettings
  ) async throws {
    let resolved = resolvedRuntimePaths()
    guard let vmPath = entry.vmBundlePath ?? resolved.playableVMBundlePath,
      UnifiedRuntimeDiscovery.isUsablePlayableVMBundle(vmPath, fileManager: fileManager)
    else {
      throw UnifiedOrchestrationError.missingVMBundle(entry.vmBundlePath ?? "")
    }
    guard ContainerGuestDispatcher.isWindowsExecutablePath(entry.executablePath) else {
      throw UnifiedOrchestrationError.backendUnavailable(
        "请选择容器内已安装游戏的 Windows 完整路径，不能使用 macOS 安装器路径。"
      )
    }
    let dispatcher = try containerDispatcher(resolved: resolved, vmPath: vmPath)
    try await applyContainerResources(
      settings, vmPath: vmPath, dispatcher: dispatcher, resolved: resolved, title: entry.name)
    let binding = try await startContainerHelper(
      resolved: resolved, vmPath: vmPath, title: entry.name, settings: settings)
    try await appShellSessionBridge.resetCompact(bindingID: binding.id)
    try await dispatcher.waitUntilReady()
    if let helper = resolved.containerHelperBinaryPath {
      await appShellSessionBridge.recordHelperIdentity(await helperIdentityProbe(helper), bindingID: binding.id)
    }
    let session = GuestAppShellSession(vmIdentifier: dispatcher.vmIdentifier, targetExecutable: entry.executablePath)
    do {
      try await dispatcher.submit(
        targetExecutable: entry.executablePath, targetArguments: entry.launchArguments ?? "",
        targetWorkingDirectory: entry.launchWorkingDirectory ?? "",
        kioskScriptPath: try requiredKioskScript(resolved: resolved),
        displayPolicy: settings.displayPolicy, appShellSession: session)
      try Task.checkCancellation()
      if let helper = resolved.containerHelperBinaryPath {
        await Self.revealContainerHelperWindow(helper)
      }
      try await appShellSessionBridge.startMonitoring(session: session, bindingID: binding.id, dispatcher: dispatcher)
    } catch {
      try? await appShellSessionBridge.resetCompact(bindingID: binding.id)
      throw error
    }
  }

  fileprivate func installViaWine(
    installerURL: URL,
    title: String,
    settings: UnifiedLaunchSettings,
    explicitBottleURL: URL? = nil,
    autoProvisionRuntime: Bool = false,
    onRuntimeProgress: (@Sendable (WineRuntimeInstallProgress) -> Void)? = nil
  ) async throws -> UnifiedGameEntry {
    let bottleName = SteamWineBootstrapService.sanitizedBottleName(for: title)
    let defaultStorageRoot = SteamWineBootstrapService.recommendedDefaultStorageLocation(
      libraryStorageURL: libraryStore.storageURL, fileManager: fileManager
    ).directoryURL
    let bottleURL =
      explicitBottleURL
      ?? configuration.defaultBottleURL
      ?? defaultStorageRoot.appending(path: bottleName, directoryHint: .isDirectory)
    try fileManager.createDirectory(at: bottleURL, withIntermediateDirectories: true)

    if autoProvisionRuntime {
      try await ensureSharedWineRuntime(for: bottleURL, onRuntimeProgress: onRuntimeProgress)
    }
    let wineBinary = resolvedWineBinaryURL(for: bottleURL).path(percentEncoded: false)
    let installerPath = installerURL.path(percentEncoded: false)
    try validateWineRuntime(binaryPath: wineBinary)

    let libraryFolder = resolvedWineLibraryFolderURL(for: bottleURL)
    var environment = buildWineEnvironment(for: bottleURL, settings: settings)
    let isSteam = title.caseInsensitiveCompare("Steam") == .orderedSame
      || installerURL.lastPathComponent.lowercased().contains("steam")
    if isSteam {
      for (key, value) in SteamWineBootstrapService.recommendedSteamEnvironment where environment[key] == nil {
        environment[key] = value
      }
    }

    if !SteamWineBootstrapService.isBottleInitialized(bottleURL, fileManager: fileManager) {
      await bootstrapNewWineBottle(
        wineBinary: wineBinary, bottleURL: bottleURL, environment: environment
      )
    }
    SteamWineBootstrapService.configureExternalDriveMapping(for: bottleURL, fileManager: fileManager)
    SteamWineBootstrapService.syncGraphicsBackendDLLs(
      for: bottleURL, libraryFolder: libraryFolder, fileManager: fileManager
    )

    let result = try await commandRunner(
      wineBinary,
      ["start", "/unix", installerPath],
      environment
    )
    guard result.exitCode == 0 else {
      throw UnifiedOrchestrationError.commandFailed(result.stderr)
    }
    return UnifiedGameEntry(
      name: title,
      executablePath: installerPath,
      launchArguments: isSteam ? SteamWineBootstrapService.recommendedSteamArguments : nil,
      engineKind: .nativeWine,
      presetTier: .balanced,
      bottleURL: bottleURL,
      installationState: .installerRequested
    )
  }

  private func bootstrapNewWineBottle(
    wineBinary: String,
    bottleURL: URL,
    environment: [String: String]
  ) async {
    var initEnv = environment
    initEnv["__DEMOAPP_TIMEOUT_SECONDS"] = "90"
    _ = try? await commandRunner(wineBinary, ["wineboot", "-u"], initEnv)

    let regURL = bottleURL.appending(path: ".malt-cjk-fonts.reg")
    if (try? SteamWineBootstrapService.cjkFontLinkRegistryContent()
      .write(to: regURL, atomically: true, encoding: .utf8)) != nil {
      defer { try? fileManager.removeItem(at: regURL) }
      _ = try? await commandRunner(
        wineBinary, ["regedit", "/S", regURL.path(percentEncoded: false)], initEnv
      )
    }
  }

  fileprivate func installViaAntiCheatVM(
    installerURL: URL, title: String, settings: UnifiedLaunchSettings
  ) async throws -> UnifiedGameEntry {
    let resolved = resolvedRuntimePaths()
    guard let vmPath = resolved.playableVMBundlePath else {
      throw UnifiedOrchestrationError.backendUnavailable(
        "尚未配置可游玩容器。请先导入已安装 Windows 和来宾工具的容器；应用安装包不包含 Windows 系统镜像。"
      )
    }
    let dispatcher = try containerDispatcher(resolved: resolved, vmPath: vmPath)
    let kioskScript = try requiredKioskScript(resolved: resolved)
    try await applyContainerResources(
      settings, vmPath: vmPath, dispatcher: dispatcher, resolved: resolved, title: title)
    let binding = try await startContainerHelper(
      resolved: resolved, vmPath: vmPath, title: title, settings: settings)
    try await appShellSessionBridge.resetCompact(bindingID: binding.id)
    try await dispatcher.waitUntilReady()
    try await dispatcher.submit(
      targetExecutable: "", kioskScriptPath: kioskScript, installerURL: installerURL,
      displayPolicy: settings.displayPolicy)
    return UnifiedGameEntry(
      name: title,
      executablePath: installerURL.path(percentEncoded: false),
      engineKind: .antiCheatVM,
      presetTier: .balanced,
      vmBundlePath: vmPath,
      installationState: .installerRequested
    )
  }

  fileprivate func validateWineRuntime(binaryPath: String) throws {
    guard fileManager.isExecutableFile(atPath: binaryPath) else {
      throw UnifiedOrchestrationError.backendUnavailable(
        "原生运行组件尚未安装或无法执行。请在运行环境设置中完成组件安装后重试。"
      )
    }
  }

  fileprivate func requiredKioskScript(resolved: ResolvedRuntimePaths) throws -> String {
    guard let path = resolved.kioskShellScriptPath, fileManager.isReadableFile(atPath: path) else {
      throw UnifiedOrchestrationError.backendUnavailable("安装包缺少来宾启动组件，请重新安装完整应用。")
    }
    return path
  }

  fileprivate func resolvedContainerControlBinary(resolved: ResolvedRuntimePaths) -> String? {
    let candidate =
      configuration.containerControlBinaryURL
      ?? resolved.containerHelperBinaryPath.map {
        URL(filePath: $0).deletingLastPathComponent().appending(path: "utmctl")
      }
    guard let candidate, fileManager.isExecutableFile(atPath: candidate.path(percentEncoded: false))
    else {
      return nil
    }
    return candidate.path(percentEncoded: false)
  }

  fileprivate func containerDispatcher(resolved: ResolvedRuntimePaths, vmPath: String) throws
    -> ContainerGuestDispatcher {
    _ = try requiredKioskScript(resolved: resolved)
    guard resolved.containerHelperBinaryPath != nil,
      let control = resolvedContainerControlBinary(resolved: resolved)
    else {
      throw UnifiedOrchestrationError.backendUnavailable(
        "安装包缺少可执行容器引擎或来宾控制组件，请重新安装完整应用。"
      )
    }
    return ContainerGuestDispatcher(
      controlBinaryPath: control,
      vmIdentifier: try ContainerGuestDispatcher.vmIdentifier(bundlePath: vmPath),
      commandRunner: commandRunner,
      readinessTimeout: configuration.guestAgentReadinessTimeout
    )
  }

  fileprivate static func supportsRuntimeSettings(_ helper: String) -> Bool {
    let info = URL(filePath: helper).deletingLastPathComponent().deletingLastPathComponent()
      .appending(path: "Info.plist")
    guard let data = try? Data(contentsOf: info),
      let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
      let version = values["UTMRuntimeSettingsContractVersion"] as? Int else { return false }
    return version >= 1
  }

  fileprivate func requireRuntimeSettingsSupport(_ helper: String) throws {
    guard runtimeSettingsCapabilityProbe(helper) else {
      throw UnifiedOrchestrationError.backendUnavailable(
        "当前容器运行组件不支持此版本的运行设置。请安装包含新版容器引擎的完整应用后重试。")
    }
  }

  fileprivate func applyContainerResources(
    _ settings: UnifiedLaunchSettings, vmPath: String, dispatcher: ContainerGuestDispatcher,
    resolved: ResolvedRuntimePaths, title: String
  ) async throws {
    guard try ContainerResourceConfigurator.requiresUpdate(settings, bundlePath: vmPath) else { return }
    let hardware = HardwareAutoTuner().detectHardwareProfile()
    try ContainerResourceConfigurator.validate(settings, hardware: hardware)
    guard let helper = resolved.containerHelperBinaryPath else {
      throw UnifiedOrchestrationError.backendUnavailable("缺少容器运行组件，请重新安装完整应用。")
    }
    try requireRuntimeSettingsSupport(helper)
    let preparedBinding: AppShellBinding?
    if !(await helperRunningProbe(helper)) {
      let state = try await createAppShellBinding(vmPath: vmPath, helper: helper, title: title)
      preparedBinding = state
      let args = [
        "--app-shell-vm", vmPath, "--app-shell-prepare-only", "--window-title", title,
        "--window-size", configuration.appShellWindowSize,
        "--app-shell-state-file", state.stateURL.path(percentEncoded: false)
      ]
      let environment = settings.containerEnvironment.merging(["__DEMOAPP_DETACHED": "1"]) { _, new in new }
      let result = try await commandRunner(helper, args, environment)
      guard result.exitCode == 0 else {
        await appShellSessionBridge.invalidate(bindingID: state.id)
        throw UnifiedOrchestrationError.commandFailed("容器引擎未能准备资源设置，未启动 Windows。")
      }
      await waitForFreshHelperScriptingBridge(helper)
    } else { preparedBinding = nil }
    try await ContainerResourceConfigurator.apply(
      settings, bundlePath: vmPath, controlBinaryPath: dispatcher.controlBinaryPath,
      commandRunner: commandRunner, hardware: hardware,
      verifyStopped: {
        try await self.verifyContainerStopped(helper: helper, dispatcher: dispatcher)
        if let preparedBinding {
          var identity = await self.helperIdentityProbe(helper)
          if identity == nil {
            for _ in 0..<20 {
              try? await Task.sleep(for: .milliseconds(100))
              if let resolvedId = await self.helperIdentityProbe(helper) {
                identity = resolvedId
                break
              }
            }
          }
          await self.appShellSessionBridge.recordHelperIdentity(identity, bindingID: preparedBinding.id)
        }
        try await self.reloadContainerConfiguration(
          helper: helper, vmIdentifier: dispatcher.vmIdentifier, beforeWrite: true)
      })
    try await reloadContainerConfiguration(helper: helper, vmIdentifier: dispatcher.vmIdentifier, beforeWrite: false)
  }

  fileprivate func reloadContainerConfiguration(
    helper: String, vmIdentifier: String, beforeWrite: Bool
  ) async throws {
    // The versioned helper rejects running, paused, suspended, or saved-state configurations.
    let helperApp = URL(filePath: helper).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().path(percentEncoded: false)
    let script = """
      on run argv
          set helperApp to item 1 of argv
          set targetID to item 2 of argv
          tell application helperApp
              «event UTMcReLd» («class UTMv» id targetID)
          end tell
      end run
      """
    let reloaded = try await commandRunner(
      "/usr/bin/osascript", ["-e", script, helperApp, vmIdentifier],
      ["__DEMOAPP_TIMEOUT_SECONDS": "15"])
    try ContainerGuestDispatcher.requireAutomationAccess(reloaded)
    guard reloaded.exitCode == 0 else {
      throw UnifiedOrchestrationError.commandFailed(
        beforeWrite
          ? "运行环境仍在运行、挂起或保留保存状态，或引擎无法确认安全冷启动。请正常关闭 Windows 后重试；资源配额未修改。"
          : "资源配额已保存，但容器引擎尚未重新载入配置。请完全退出容器引擎后重试；本次未启动 Windows。")
    }
  }

  fileprivate func verifyContainerStopped(
    helper: String, dispatcher: ContainerGuestDispatcher
  ) async throws {
    let deadline = Date().addingTimeInterval(15)
    while Date() < deadline {
      try Task.checkCancellation()
      // Sending AppleEvents to a missing target app would launch a second ordinary helper.
      if await helperRunningProbe(helper) {
        let result = try await commandRunner(
          dispatcher.controlBinaryPath, ["status", "--hide", dispatcher.vmIdentifier],
          ["__DEMOAPP_TIMEOUT_SECONDS": "5"])
        try ContainerGuestDispatcher.requireAutomationAccess(result)
        if result.exitCode == 0 {
          guard result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "stopped" else {
            throw UnifiedOrchestrationError.backendUnavailable(
              "资源设置已保留，但运行环境尚未确认完全关闭。请正常关闭 Windows 运行环境后重试；从暂停或挂起恢复不会应用新配额。")
          }
          return
        }
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    throw UnifiedOrchestrationError.backendUnavailable(
      "容器引擎尚未完成准备或无法确认停止状态。资源配额未修改，Windows 未启动。")
  }

  fileprivate func startContainerHelper(
    resolved: ResolvedRuntimePaths, vmPath: String, title: String, settings: UnifiedLaunchSettings
  ) async throws -> AppShellBinding {
    guard let helper = resolved.containerHelperBinaryPath else {
      throw UnifiedOrchestrationError.backendUnavailable("缺少容器运行组件，请重新安装完整应用。")
    }
    try requireRuntimeSettingsSupport(helper)
    // A scripting status query launches its target app. Only probe an already-running helper,
    // otherwise that probe would create a second, ordinary instance before the shell instance.
    if await helperRunningProbe(helper),
      let control = resolvedContainerControlBinary(resolved: resolved) {
      let identifier = try ContainerGuestDispatcher.vmIdentifier(bundlePath: vmPath)
      let binding = try await appShellSessionBridge.requireBinding(
        vmIdentifier: identifier, helper: helper, identity: await helperIdentityProbe(helper))
      let status: OrchestratorCommandResult
      do {
        status = try await commandRunner(
          control, ["status", "--hide", identifier], ["__DEMOAPP_TIMEOUT_SECONDS": "5"])
      } catch {
        if error is CancellationError || Task.isCancelled { throw CancellationError() }
        // Only this known helper binding may continue through a transient control timeout.
        return binding
      }
      try ContainerGuestDispatcher.requireAutomationAccess(status)
      guard status.exitCode == 0 else {
        throw UnifiedOrchestrationError.backendUnavailable(
          "容器引擎正在运行，但尚未登记所选容器。请关闭现有容器窗口后从此应用重新打开，避免同时启动多个引擎实例。"
        )
      }
      let state = status.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      if state == "stopped" || state == "paused" {
        let result = try await commandRunner(
          control, ["start", "--hide", identifier], ["__DEMOAPP_TIMEOUT_SECONDS": "15"])
        try ContainerGuestDispatcher.requireAutomationAccess(result)
        guard result.exitCode == 0 else {
          throw UnifiedOrchestrationError.commandFailed("现有容器引擎未能启动所选容器。请检查容器状态后重试。")
        }
      }
      return binding
    }
    return try await launchFreshContainerHelper(
      resolved: resolved, helper: helper, vmPath: vmPath, title: title, settings: settings
    )
  }

  fileprivate func launchFreshContainerHelper(
    resolved: ResolvedRuntimePaths, helper: String, vmPath: String, title: String, settings: UnifiedLaunchSettings
  ) async throws -> AppShellBinding {
    let identifier = try ContainerGuestDispatcher.vmIdentifier(bundlePath: vmPath)
    _ = try await prepareManagedNetworkTransport(
      resolved: resolved, vmPath: vmPath, vmIdentifier: identifier
    )
    let stateFile = try await createAppShellBinding(vmPath: vmPath, helper: helper, title: title)
    let args = [
      "--app-shell-vm", vmPath, "--window-title", title,
      "--window-size", configuration.appShellWindowSize,
      "--app-shell-state-file", stateFile.stateURL.path(percentEncoded: false)
    ]
    let environment = settings.containerEnvironment.merging(["__DEMOAPP_DETACHED": "1"]) { _, new in
      new
    }
    let result = try await commandRunner(helper, args, environment)
    guard result.exitCode == 0 else {
      await appShellSessionBridge.invalidate(bindingID: stateFile.id)
      await managedUserNetProxy.stop()
      throw UnifiedOrchestrationError.commandFailed("容器引擎未能启动，请检查容器配置和系统虚拟化支持。")
    }
    await appShellSessionBridge.recordHelperIdentity(await helperIdentityProbe(helper), bindingID: stateFile.id)
    await waitForFreshHelperScriptingBridge(helper)
    return stateFile
  }

  private func waitForFreshHelperScriptingBridge(_ helper: String) async {
    guard fileManager.isExecutableFile(atPath: helper) else { return }
    // Allow freshly launched MaltContainerHelper to finish initializing its ScriptingBridge sdef
    // before utmctl sends the first AppleEvent (prevents cold-start SIGABRT in utmctl).
    try? await Task.sleep(for: .seconds(2.5))
  }

  fileprivate func prepareManagedNetworkTransport(
    resolved: ResolvedRuntimePaths, vmPath: String, vmIdentifier: String
  ) async throws -> ContainerNetworkMode {
    if nativeVMNetStatus().socketActive {
      await managedUserNetProxy.stop()
      return .vmnetKernelDirect
    }
    guard let proxyBinary = resolved.userNetProxyBinaryPath,
          fileManager.isExecutableFile(atPath: proxyBinary) else {
      return .notVerified
    }
    let endpoint = try await managedUserNetProxy.ensureRunning(
      binaryPath: proxyBinary, vmIdentifier: vmIdentifier
    )
    do {
      try ManagedUserNetConfigRewriter.applyUnixSocketStream(
        bundlePath: vmPath, socketPath: endpoint.socketPath, fileManager: fileManager
      )
    } catch {
      await managedUserNetProxy.stop()
      throw error
    }
    return .zeroPrivilegeNativeTCPUDP
  }

  fileprivate func createAppShellBinding(
    vmPath: String, helper: String, title: String
  ) async throws -> AppShellBinding {
    let directory = configuration.appShellStateDirectory
      ?? fileManager.temporaryDirectory.appending(path: "runtime-app-shell")
    return try await appShellSessionBridge.createBinding(
      vmIdentifier: ContainerGuestDispatcher.vmIdentifier(bundlePath: vmPath), helper: helper,
      directory: directory, title: title, windowSize: configuration.appShellWindowSize)
  }

  private static func containerHelperIdentity(_ executable: String) async -> String? {
    let expected = URL(filePath: executable).standardizedFileURL.resolvingSymlinksInPath()
    return await MainActor.run {
      guard let application = NSWorkspace.shared.runningApplications.first(where: {
        $0.executableURL?.standardizedFileURL.resolvingSymlinksInPath() == expected
      }), let launchDate = application.launchDate else { return nil }
      return String(application.processIdentifier) + ":" + String(launchDate.timeIntervalSince1970)
    }
  }

  private static func revealContainerHelperWindow(_ executable: String) async {
    let expected = URL(filePath: executable).standardizedFileURL.resolvingSymlinksInPath()
    await MainActor.run {
      guard let application = NSWorkspace.shared.runningApplications.first(where: {
        $0.executableURL?.standardizedFileURL.resolvingSymlinksInPath() == expected
      }) else { return }
      application.unhide()
      application.activate(options: [.activateAllWindows])
    }
  }

  private static func isContainerHelperRunning(_ executable: String) async -> Bool {
    let expected = URL(filePath: executable).standardizedFileURL.resolvingSymlinksInPath()
    return await MainActor.run {
      NSWorkspace.shared.runningApplications.contains { application in
        application.executableURL?.standardizedFileURL.resolvingSymlinksInPath() == expected
      }
    }
  }

  fileprivate static func defaultCommandRunner(
    executable: String,
    arguments: [String],
    environment: [String: String]
  ) async throws -> OrchestratorCommandResult {
    try await OrchestratorProcessRunner.run(
      executable: executable, arguments: arguments, environment: environment
    )
  }
}

extension UnifiedRuntimeOrchestrator {
  fileprivate func prepareContainerForNetworkConfiguration(
    resolved: ResolvedRuntimePaths, vmPath: String, control: String
  ) async throws -> String {
    guard let helper = resolved.containerHelperBinaryPath else {
      throw UnifiedOrchestrationError.backendUnavailable("缺少容器运行组件，请重新安装完整应用。")
    }
    try requireRuntimeSettingsSupport(helper)
    let dispatcher = ContainerGuestDispatcher(
      controlBinaryPath: control, vmIdentifier: try ContainerGuestDispatcher.vmIdentifier(bundlePath: vmPath),
      commandRunner: commandRunner)
    if await helperRunningProbe(helper) {
      let status = try await commandRunner(
        control, ["status", "--hide", dispatcher.vmIdentifier], ["__DEMOAPP_TIMEOUT_SECONDS": "5"])
      try ContainerGuestDispatcher.requireAutomationAccess(status)
      guard status.exitCode == 0 else {
        throw UnifiedOrchestrationError.backendUnavailable(
          "容器引擎正在运行，但未登记所选容器或无法核验其状态。请关闭现有容器控制窗口后重试，网络配置尚未修改。")
      }
      guard status.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "stopped" else {
        throw UnifiedOrchestrationError.backendUnavailable("容器尚未确认完全关闭，请正常关闭 Windows 后重试，网络配置尚未修改。")
      }
    } else {
      let state = try await createAppShellBinding(vmPath: vmPath, helper: helper, title: "运行环境网络配置")
      let arguments = ["--app-shell-vm", vmPath, "--app-shell-prepare-only",
        "--window-title", "运行环境网络配置", "--window-size", configuration.appShellWindowSize,
        "--app-shell-state-file", state.stateURL.path(percentEncoded: false)]
      let result = try await commandRunner(helper, arguments, [
        "__DEMOAPP_DETACHED": "1",
        "UTM_KEEP_CURSOR_VISIBLE_ON_INHIBIT": "1",
        "UTM_PURE_RELATIVE_MOUSE": "1",
        "UTM_METAL_DRAWABLE_COUNT": "3",
        "UTM_MAX_INFLIGHT_FRAMES": "3"
      ])
      guard result.exitCode == 0 else {
        throw UnifiedOrchestrationError.commandFailed("容器引擎未能登记所选容器，网络配置尚未修改，Windows 未启动。")
      }
      await waitForFreshHelperScriptingBridge(helper)
      try await verifyContainerStopped(helper: helper, dispatcher: dispatcher)
      await appShellSessionBridge.recordHelperIdentity(await helperIdentityProbe(helper), bindingID: state.id)
    }
    try await reloadContainerNetworkConfiguration(helper: helper, vmPath: vmPath, beforeWrite: true)
    return helper
  }

  fileprivate func reloadContainerNetworkConfiguration(
    helper: String, vmPath: String, beforeWrite: Bool = false
  ) async throws {
    do {
      try await reloadContainerConfiguration(
        helper: helper, vmIdentifier: ContainerGuestDispatcher.vmIdentifier(bundlePath: vmPath),
        beforeWrite: beforeWrite)
    } catch {
      if beforeWrite {
        if error is CancellationError || Task.isCancelled { throw CancellationError() }
        throw UnifiedOrchestrationError.commandFailed(
          "容器仍在运行、挂起或保留保存状态，或无法完成安全重载检查。请先恢复并正常关闭 Windows 后重试，网络配置尚未修改；若系统拒绝控制，请在隐私与安全性的自动化设置中批准。")
      }
      throw UnifiedOrchestrationError.commandFailed(
        "网络配置已写入，但容器引擎未能重新载入。请关闭容器控制组件后重试；Windows 未启动。若 macOS 拒绝控制，请在系统设置的“隐私与安全性 → 自动化”中批准后重试。")
    }
  }

  @MainActor
  public func discoverInstalledGameCandidates(
    for entry: UnifiedGameEntry, query: String? = nil
  ) async throws -> [InstalledGameCandidate] {
    try await installedGameRegistrationService().discover(for: entry, query: query)
  }

  @MainActor
  public func registerInstalledGame(
    _ entry: UnifiedGameEntry, candidate: InstalledGameCandidate
  ) async throws -> UnifiedGameEntry {
    try await installedGameRegistrationService().register(entry: entry, candidate: candidate)
  }

  @MainActor
  private func installedGameRegistrationService() -> InstalledGameRegistrationService {
    let resolved = resolvedRuntimePaths()
    return InstalledGameRegistrationService(
      libraryStore: libraryStore, resolved: resolved,
      controlBinaryPath: resolvedContainerControlBinary(resolved: resolved),
      commandRunner: commandRunner, fileManager: fileManager)
  }

  /// Adopts only an explicitly confirmed, stopped container and remembers the verified selection.
  @MainActor
  public func importPlayableContainer(
    at url: URL, confirmedStopped: Bool
  ) async throws -> ImportedPlayableContainer {
    let importer = PlayableContainerImporter(
      resolved: resolvedRuntimePaths(), selectionStorageURL: configuration.playableSelectionStorageURL,
      fileManager: fileManager, commandRunner: commandRunner)
    let result = try await importer.run(at: url, confirmedStopped: confirmedStopped)
    rebindStaleGameEntries(to: result.bundlePath)
    lastStatusMessage = "已导入所选容器。可继续配置运行环境或选择游戏主程序。"
    return result
  }

  /// Lists all registered managed containers alongside which one is currently active.
  public func listManagedContainers() -> [ManagedContainerItem] {
    ManagedContainerRegistry.listItems(
      selectionURL: configuration.playableSelectionStorageURL, fileManager: fileManager
    )
  }

  /// Switches the active managed container to an already-registered playable `.utm` bundle.
  @MainActor
  public func selectManagedContainer(at bundlePath: String) throws -> ImportedPlayableContainer {
    let selected = try ManagedContainerRegistry.select(
      bundlePath: bundlePath,
      selectionURL: configuration.playableSelectionStorageURL,
      fileManager: fileManager
    )
    rebindStaleGameEntries(to: selected.bundlePath)
    lastStatusMessage = "已切换当前受管容器为「\(URL(filePath: selected.bundlePath).lastPathComponent)」。"
    return selected
  }

  /// Removes a container from the registry and optionally deletes its `.utm` bundle from disk
  /// after verifying it is stopped and not a protected golden master or cold backup.
  @MainActor
  @discardableResult
  public func deleteManagedContainer(at bundlePath: String, deleteFilesOnDisk: Bool) async throws -> String? {
    let nextActive = try await ManagedContainerRegistry.remove(
      bundlePath: bundlePath,
      deleteFilesOnDisk: deleteFilesOnDisk,
      selectionURL: configuration.playableSelectionStorageURL,
      fileManager: fileManager,
      commandRunner: commandRunner
    )
    if let nextActive { rebindStaleGameEntries(to: nextActive) }
    let name = URL(filePath: bundlePath).lastPathComponent
    lastStatusMessage = deleteFilesOnDisk ? "已删除容器「\(name)」并释放磁盘空间。" : "已从列表移除容器「\(name)」（磁盘文件已保留）。"
    return nextActive
  }

  @MainActor
  private func rebindStaleGameEntries(to activeBundlePath: String) {
    for var entry in libraryStore.entries where entry.engineKind == .antiCheatVM {
      if let existing = entry.vmBundlePath,
         UnifiedRuntimeDiscovery.isUsablePlayableVMBundle(existing, fileManager: fileManager) {
        continue
      }
      entry.vmBundlePath = activeBundlePath
      libraryStore.upsert(entry)
    }
  }

  fileprivate func resolveUsableVMBundlePath(
    for entry: UnifiedGameEntry?, resolved: ResolvedRuntimePaths
  ) -> String? {
    if let explicit = entry?.vmBundlePath, !explicit.isEmpty,
       UnifiedRuntimeDiscovery.isUsablePlayableVMBundle(explicit, fileManager: fileManager) {
      return explicit
    }
    if let active = resolved.playableVMBundlePath,
       UnifiedRuntimeDiscovery.isUsablePlayableVMBundle(active, fileManager: fileManager) {
      return active
    }
    return nil
  }
}
