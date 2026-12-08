// SPDX-License-Identifier: GPL-3.0-or-later
// High-speed virtual USB ISO transfer service and guest zh-CN IME dictionary repair helper.

import Foundation

/// Receipt returned after staging and mounting host files as a virtual USB media image.
public struct VirtualUSBTransferReceipt: Equatable, Sendable {
    public let fileNames: [String]
    public let totalBytes: Int64
    public let imageFileName: String
    public let hasRemovableSlot: Bool
    public let mountedLive: Bool
    public let autoOpenedAction: String?

    public init(
        fileNames: [String],
        totalBytes: Int64,
        imageFileName: String,
        hasRemovableSlot: Bool,
        mountedLive: Bool,
        autoOpenedAction: String? = nil
    ) {
        self.fileNames = fileNames
        self.totalBytes = totalBytes
        self.imageFileName = imageFileName
        self.hasRemovableSlot = hasRemovableSlot
        self.mountedLive = mountedLive
        self.autoOpenedAction = autoOpenedAction
    }
}

public enum VirtualUSBTransferError: LocalizedError, Equatable, Sendable {
    case noFilesSelected
    case unreadableSource(String)
    case missingContainerBundle
    case isoCreationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noFilesSelected:
            return "请先拖入或选择至少一个需要传入容器的文件或文件夹。"
        case .unreadableSource(let name):
            return "无法读取文件「\(name)」，请检查文件权限后重试。"
        case .missingContainerBundle:
            return "尚未配置可游玩 Windows 容器，请先在「环境与存储」中导入或准备容器。"
        case .isoCreationFailed(let detail):
            return "生成模拟 USB 传输镜像失败：\(detail)"
        }
    }
}

/// Packages host installers/files into a local ISO inside VM Data/ and hot-swaps it into the removable USB slot.
public enum VirtualUSBTransferService {
    public static let transferNotificationName = Notification.Name("com.malt.virtualUsbTransfer")
    public static let transferImageFilename = "malt-usb-transfer.iso"
    public static let volumeLabel = "MALT_USB"

    public static func hasRemovableUSBSlot(
        in bundlePath: String,
        fileManager: FileManager = .default
    ) -> Bool {
        let configURL = URL(filePath: bundlePath).appending(path: "config.plist")
        guard let data = try? Data(contentsOf: configURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let drives = plist["Drive"] as? [[String: Any]] else {
            return false
        }
        return drives.contains(where: isRemovableUSBDrive)
    }

    /// Ensures stopped container config.plist contains one empty removable USB media slot.
    @discardableResult
    public static func ensureRemovableUSBSlot(
        in bundlePath: String,
        fileManager: FileManager = .default
    ) throws -> Bool {
        let configURL = URL(filePath: bundlePath).appending(path: "config.plist")
        guard fileManager.fileExists(atPath: configURL.path(percentEncoded: false)),
              let data = try? Data(contentsOf: configURL),
              var plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw VirtualUSBTransferError.missingContainerBundle
        }
        var drives = plist["Drive"] as? [[String: Any]] ?? []
        if drives.contains(where: isRemovableUSBDrive) {
            return false
        }
        drives.append([
            "Identifier": UUID().uuidString.uppercased(),
            "ImageType": "CD",
            "Interface": "USB",
            "InterfaceVersion": 1,
            "ReadOnly": true
        ])
        plist["Drive"] = drives
        let updated = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try updated.write(to: configURL, options: .atomic)
        return true
    }

    public static func stageAndMountFiles(
        _ sourceURLs: [URL],
        vmBundlePath: String,
        vmIdentifier: String,
        isContainerRunning: Bool,
        commandRunner: UnifiedRuntimeOrchestrator.CommandRunner? = nil,
        fileManager: FileManager = .default
    ) async throws -> VirtualUSBTransferReceipt {
        let validURLs = sourceURLs.filter { !$0.path(percentEncoded: false).isEmpty }
        guard !validURLs.isEmpty else { throw VirtualUSBTransferError.noFilesSelected }
        let dataDir = URL(filePath: vmBundlePath).appending(path: "Data", directoryHint: .isDirectory)
        guard fileManager.fileExists(atPath: dataDir.path(percentEncoded: false)) else {
            throw VirtualUSBTransferError.missingContainerBundle
        }

        let stagingDir = fileManager.temporaryDirectory
            .appending(path: "malt-usb-stage-\(UUID().uuidString)", directoryHint: .isDirectory)
        let tempISO = fileManager.temporaryDirectory
            .appending(path: "malt-usb-\(UUID().uuidString).iso")
        try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: stagingDir)
            try? fileManager.removeItem(at: tempISO)
        }

        let (fileNames, totalBytes) = try stageItems(validURLs, into: stagingDir, fileManager: fileManager)

        let runner = commandRunner ?? { exe, args, env in
            try await OrchestratorProcessRunner.run(executable: exe, arguments: args, environment: env)
        }
        let result = try await runner(
            "/usr/bin/hdiutil",
            [
                "makehybrid", "-iso", "-joliet",
                "-default-volume-name", volumeLabel,
                "-o", tempISO.path(percentEncoded: false),
                stagingDir.path(percentEncoded: false)
            ],
            ["__DEMOAPP_TIMEOUT_SECONDS": "120"]
        )
        guard result.exitCode == 0,
              fileManager.fileExists(atPath: tempISO.path(percentEncoded: false)) else {
            let reason = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw VirtualUSBTransferError.isoCreationFailed(reason.isEmpty ? "hdiutil 退出码 \(result.exitCode)" : reason)
        }

        let finalISO = dataDir.appending(path: transferImageFilename)
        if fileManager.fileExists(atPath: finalISO.path(percentEncoded: false)) {
            try? fileManager.removeItem(at: finalISO)
        }
        try fileManager.moveItem(at: tempISO, to: finalISO)

        let hasSlot = hasRemovableUSBSlot(in: vmBundlePath, fileManager: fileManager)
        if isContainerRunning && hasSlot {
            postTransferNotification(payload: "mount|\(vmIdentifier)|\(transferImageFilename)")
        }
        return VirtualUSBTransferReceipt(
            fileNames: fileNames,
            totalBytes: totalBytes,
            imageFileName: transferImageFilename,
            hasRemovableSlot: hasSlot,
            mountedLive: isContainerRunning && hasSlot
        )
    }

    private static func stageItems(
        _ sourceURLs: [URL],
        into stagingDir: URL,
        fileManager: FileManager
    ) throws -> ([String], Int64) {
        var fileNames: [String] = []
        var totalBytes: Int64 = 0
        for source in sourceURLs {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let srcPath = source.path(percentEncoded: false)
            guard fileManager.isReadableFile(atPath: srcPath) else {
                throw VirtualUSBTransferError.unreadableSource(source.lastPathComponent)
            }
            let target = uniqueDestination(named: source.lastPathComponent, in: stagingDir, fileManager: fileManager)
            try copyOrLinkItem(from: source, to: target, fileManager: fileManager)
            fileNames.append(target.lastPathComponent)
            totalBytes += itemByteSize(at: source, fileManager: fileManager)
        }
        return (fileNames, totalBytes)
    }

    public static func eject(
        vmBundlePath: String,
        vmIdentifier: String,
        fileManager: FileManager = .default
    ) {
        postTransferNotification(payload: "eject|\(vmIdentifier)")
        let isoURL = URL(filePath: vmBundlePath)
            .appending(path: "Data", directoryHint: .isDirectory)
            .appending(path: transferImageFilename)
        if fileManager.fileExists(atPath: isoURL.path(percentEncoded: false)) {
            try? fileManager.removeItem(at: isoURL)
        }
    }

    public static func postTransferNotification(payload: String) {
        DistributedNotificationCenter.default().postNotificationName(
            transferNotificationName,
            object: payload,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private static func isRemovableUSBDrive(_ drive: [String: Any]) -> Bool {
        let imageType = (drive["ImageType"] as? String ?? "").lowercased()
        let iface = (drive["Interface"] as? String ?? "").lowercased()
        let imageName = (drive["ImageName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return imageType == "cd" && iface == "usb" && imageName.isEmpty
    }

    private static func uniqueDestination(
        named name: String,
        in directory: URL,
        fileManager: FileManager
    ) -> URL {
        let initial = directory.appending(path: name)
        if !fileManager.fileExists(atPath: initial.path(percentEncoded: false)) {
            return initial
        }
        let stem = initial.deletingPathExtension().lastPathComponent
        let ext = initial.pathExtension
        for index in 2...99 {
            let candidateName = ext.isEmpty ? "\(stem)_\(index)" : "\(stem)_\(index).\(ext)"
            let candidate = directory.appending(path: candidateName)
            if !fileManager.fileExists(atPath: candidate.path(percentEncoded: false)) {
                return candidate
            }
        }
        return directory.appending(path: "\(UUID().uuidString)-\(name)")
    }

    private static func copyOrLinkItem(from source: URL, to destination: URL, fileManager: FileManager) throws {
        do {
            try fileManager.linkItem(at: source, to: destination)
        } catch {
            try fileManager.copyItem(at: source, to: destination)
        }
    }

    private static func itemByteSize(at url: URL, fileManager: FileManager) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        if values?.isDirectory != true {
            return Int64(values?.fileSize ?? 0)
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var sum: Int64 = 0
        for case let fileURL as URL in enumerator {
            let fileValues = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if fileValues?.isRegularFile == true {
                sum += Int64(fileValues?.fileSize ?? 0)
            }
        }
        return sum
    }
}

public extension VirtualUSBTransferService {
    /// Returns the single installer filename when the user dropped one .exe/.msi file.
    static func preferredAutoLaunchInstaller(from fileNames: [String]) -> String? {
        guard fileNames.count == 1, let only = fileNames.first else { return nil }
        let trimmed = only.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..") else {
            return nil
        }
        let lower = trimmed.lowercased()
        return (lower.hasSuffix(".exe") || lower.hasSuffix(".msi")) ? trimmed : nil
    }

    /// Generates a PowerShell script that waits for MALT_USB in Windows and launches the
    /// dropped installer (or opens File Explorer at MALT_USB) inside the interactive desktop.
    static func guestAutoOpenPowerShell(
        installerFileName: String?,
        volumeLabel: String = volumeLabel
    ) -> String {
        let safeLabel = volumeLabel.replacingOccurrences(of: "'", with: "''")
        let targetCheck = autoOpenTargetSnippet(installerFileName: installerFileName)
        return """
        $ErrorActionPreference='Continue';
        $drive=$null;
        for($i=0; $i -lt 20; $i++){
          $v=Get-Volume -FileSystemLabel '\(safeLabel)' -ErrorAction SilentlyContinue | Select-Object -First 1;
          if($v -and $v.DriveLetter){ $drive="$($v.DriveLetter):"; break }
          Start-Sleep -Milliseconds 500;
        }
        if(-not $drive){ Write-Output 'MALT_USB_NOT_FOUND'; exit 1 }
        \(targetCheck)
        $exp=Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" | Select-Object -First 1;
        if(-not $exp){ Write-Output 'MALT_USB_NO_DESKTOP'; exit 1 }
        $own=Invoke-CimMethod -InputObject $exp -MethodName GetOwner;
        $acct="$($own.Domain)\\$($own.User)";
        $act=if($arg){ New-ScheduledTaskAction -Execute $exe -Argument $arg } `
          else { New-ScheduledTaskAction -Execute $exe };
        $pri=New-ScheduledTaskPrincipal -UserId $acct -LogonType Interactive -RunLevel Highest;
        $set=New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries;
        Register-ScheduledTask -TaskName 'MaltUSBAutoOpen' `
          -Action $act -Principal $pri -Settings $set -Force | Out-Null;
        Start-ScheduledTask -TaskName 'MaltUSBAutoOpen';
        Start-Sleep -Milliseconds 400;
        Unregister-ScheduledTask -TaskName 'MaltUSBAutoOpen' -Confirm:$false -ErrorAction SilentlyContinue;
        Write-Output ("MALT_USB_OPENED:" + $tag);
        """
    }

    private static func autoOpenTargetSnippet(installerFileName: String?) -> String {
        if let name = installerFileName, preferredAutoLaunchInstaller(from: [name]) != nil {
            let escaped = name.replacingOccurrences(of: "'", with: "''")
            if name.lowercased().hasSuffix(".msi") {
                return """
                $target = "$drive\\\(escaped)";
                $exe = 'msiexec.exe';
                $arg = "/i `"$target`"";
                $tag = "LAUNCH:$target";
                """
            }
            return """
            $target = "$drive\\\(escaped)";
            $exe = $target;
            $arg = '';
            $tag = "LAUNCH:$target";
            """
        }
        return """
        $target = "$drive\\";
        $exe = 'explorer.exe';
        $arg = "`"$target`"";
        $tag = "EXPLORER:$target";
        """
    }

    /// Installs zh-CN IME & language pack via wuauserv and applies zh-CN UI/IME in the interactive user session.
    static func guestChineseIMERepairPowerShell() -> String {
        let pinyinTip = "0804:{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}{FA550B04-5AD7-411F-A5AC-CA038EC515D7}"
        let argExpr = #"-NoProfile -EP Bypass -File `"$userPs`""#
        return """
        $ErrorActionPreference='Continue';
        $origWu=(Get-Service wuauserv -ErrorAction SilentlyContinue).StartType;
        Set-Service wuauserv -StartupType Manual -ErrorAction SilentlyContinue;
        Start-Service wuauserv -ErrorAction SilentlyContinue;
        Start-Service UsoSvc -ErrorAction SilentlyContinue;
        Add-WindowsCapability -Online -Name 'Language.Basic~~~zh-CN~0.0.1.0' | Out-Null;
        Install-Language -Language zh-CN -CopyToSettings -ErrorAction SilentlyContinue | Out-Null;
        $state=(Get-WindowsCapability -Online -Name 'Language.Basic~~~zh-CN~0.0.1.0').State;
        if ($state -eq 'Installed') {
          Set-TimeZone -Id 'China Standard Time' -ErrorAction SilentlyContinue;
          Set-WinSystemLocale -SystemLocale zh-CN -ErrorAction SilentlyContinue;
          $userPs = "$env:ProgramData\\Malt\\apply-zh-cn-ui.ps1";
          New-Item -ItemType Directory -Path "$env:ProgramData\\Malt" -Force | Out-Null;
          @"
        `$ErrorActionPreference='Continue'
        `$list = New-WinUserLanguageList 'zh-CN'
        `$list[0].InputMethodTips.Clear(); `$list[0].InputMethodTips.Add('\(pinyinTip)')
        `$list.Add('en-US')
        `$list[1].InputMethodTips.Clear(); `$list[1].InputMethodTips.Add('0409:00000409')
        Set-WinUserLanguageList -LanguageList `$list -Force
        Set-WinUILanguageOverride -Language zh-CN; Set-Culture zh-CN
        Set-WinHomeLocation -GeoId 45
        Set-WinDefaultInputMethodOverride -InputTip '\(pinyinTip)'
        Copy-UserInternationalSettingsToSystem -WelcomeScreen `$true -NewUser `$true
        "@ | Set-Content -Encoding UTF8 -LiteralPath $userPs;
          $exp=Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" | Select-Object -First 1;
          if ($exp) {
            $own=Invoke-CimMethod -InputObject $exp -MethodName GetOwner;
            $acct="$($own.Domain)\\$($own.User)";
            $act=New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "\(argExpr)";
            $pri=New-ScheduledTaskPrincipal -UserId $acct -LogonType Interactive -RunLevel Highest;
            $set=New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries;
            Register-ScheduledTask -TaskName 'MaltApplyZhCN' -Action $act `
              -Principal $pri -Settings $set -Force | Out-Null;
            Start-ScheduledTask -TaskName 'MaltApplyZhCN'; Start-Sleep -Seconds 3;
            Unregister-ScheduledTask -TaskName 'MaltApplyZhCN' -Confirm:$false -ErrorAction SilentlyContinue;
          } else { & powershell.exe -NoProfile -EP Bypass -File $userPs }
          Write-Output 'ZH_CN_IME_REPAIR_INSTALLED';
        } else { Write-Output ('ZH_CN_IME_REPAIR_STATE=' + $state) };
        if ($origWu -eq 'Disabled') { Stop-Service wuauserv -Force -ErrorAction SilentlyContinue }
        """
    }
}
