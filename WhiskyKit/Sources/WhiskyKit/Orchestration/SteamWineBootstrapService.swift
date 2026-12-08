// SPDX-License-Identifier: GPL-3.0-or-later
// CrossOver-inspired per-game Wine Bottle initialization, CJK font linking, and one-click Steam deployment.

import Foundation

/// A candidate storage root (internal disk or mounted external SSD) for native Wine Bottles.
public struct NativeBottleStorageLocation: Equatable, Identifiable, Hashable, Sendable {
    public var id: String { directoryURL.path(percentEncoded: false) }
    public let displayName: String
    public let directoryURL: URL
    public let freeBytes: Int64
    public let isExternal: Bool

    public var freeGiBText: String {
        String(format: "%.1f GiB", Double(freeBytes) / 1_073_741_824.0)
    }

    public init(displayName: String, directoryURL: URL, freeBytes: Int64, isExternal: Bool) {
        self.displayName = displayName
        self.directoryURL = directoryURL
        self.freeBytes = freeBytes
        self.isExternal = isExternal
    }
}

/// Provides CrossOver-style isolated Bottle provisioning, CJK font fallback, and one-click Steam setup.
public struct SteamWineBootstrapService: Sendable {
    public static let officialSteamSetupURL = URL(
        string: "https://cdn.fastly.steamstatic.com/client/installer/SteamSetup.exe"
    )!

    public static let steamBottleDirectoryName = "Steam"
    public static let steamExecutableRelativePath = "drive_c/Program Files (x86)/Steam/steam.exe"

    /// Recommended Steam launch arguments for stable Wine/macOS UI rendering.
    public static let recommendedSteamArguments = "-noverifyfiles"

    /// Additional Wine environment defaults that keep Steam & steamwebhelper responsive on macOS.
    public static let recommendedSteamEnvironment: [String: String] = [
        "WINEMSYNC": "1",
        "WINEESYNC": "1",
        "LC_ALL": "zh_CN.UTF-8",
        "LANG": "zh_CN.UTF-8",
        "STEAM_DISABLE_AUDIO_DEVICE_CHANGE_NOTIFICATION": "1"
    ]

    /// Produces a safe, isolated Bottle directory name for a game title (CrossOver-style bottle isolation).
    public static func sanitizedBottleName(for title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = trimmed.replacingOccurrences(
            of: "[^A-Za-z0-9\\u4E00-\\u9FFF._-]",
            with: "_",
            options: .regularExpression
        )
        let collapsed = allowed.replacingOccurrences(of: "_+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        return collapsed.isEmpty ? "Default" : String(collapsed.prefix(48))
    }

    /// Lists all writable bottle storage roots: mounted external SSDs (`<Vol>/MaltBottles`) and internal disk.
    public static func availableStorageLocations(
        libraryStorageURL: URL,
        fileManager: FileManager = .default
    ) -> [NativeBottleStorageLocation] {
        var locations: [NativeBottleStorageLocation] = []
        for ext in WhiskyWineInstaller.mountedExternalVolumes(fileManager: fileManager)
        where WhiskyWineInstaller.supportsPOSIXSymlinks(at: ext.url, fileManager: fileManager) {
            let dir = ext.url.appending(path: "MaltBottles", directoryHint: .isDirectory)
            locations.append(
                NativeBottleStorageLocation(
                    displayName: "外置 APFS 硬盘：\(ext.url.lastPathComponent)",
                    directoryURL: dir,
                    freeBytes: ext.freeBytes,
                    isExternal: true
                )
            )
        }
        let internalDir = libraryStorageURL.deletingLastPathComponent()
            .appending(path: "Bottles", directoryHint: .isDirectory)
        let internalFree = WhiskyWineInstaller.availableCapacityBytes(for: internalDir, fileManager: fileManager) ?? 0
        locations.append(
            NativeBottleStorageLocation(
                displayName: "内置硬盘（本机默认）",
                directoryURL: internalDir,
                freeBytes: internalFree,
                isExternal: false
            )
        )
        return locations
    }

    /// Recommends an external volume automatically when internal disk free space is below 15 GiB.
    public static func recommendedDefaultStorageLocation(
        libraryStorageURL: URL,
        fileManager: FileManager = .default
    ) -> NativeBottleStorageLocation {
        let all = availableStorageLocations(libraryStorageURL: libraryStorageURL, fileManager: fileManager)
        let minInternal: Int64 = 15 * 1_073_741_824
        if let internalLoc = all.first(where: { !$0.isExternal }), internalLoc.freeBytes >= minInternal {
            return internalLoc
        }
        if let bestExt = all.first(where: { $0.isExternal && $0.freeBytes >= 5 * 1_073_741_824 }) {
            return bestExt
        }
        return all.first ?? NativeBottleStorageLocation(
            displayName: "内置硬盘（本机默认）",
            directoryURL: libraryStorageURL.deletingLastPathComponent().appending(path: "Bottles"),
            freeBytes: 0, isExternal: false
        )
    }

    /// Discovers all existing isolated Wine Bottles across internal disk and mounted external volumes.
    public static func discoverExistingBottles(
        libraryStorageURL: URL,
        extraRoots: [URL] = [],
        fileManager: FileManager = .default
    ) -> [URL] {
        var roots = availableStorageLocations(
            libraryStorageURL: libraryStorageURL, fileManager: fileManager
        ).map(\.directoryURL)
        roots.append(contentsOf: extraRoots)

        var seen: Set<String> = []
        var bottles: [URL] = []
        for root in roots {
            guard let items = try? fileManager.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { continue }
            for item in items {
                guard (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let hasDriveC = fileManager.fileExists(
                    atPath: item.appending(path: "drive_c").path(percentEncoded: false)
                )
                let hasMeta = fileManager.fileExists(
                    atPath: item.appending(path: "Metadata.plist").path(percentEncoded: false)
                )
                if hasDriveC || hasMeta {
                    let key = item.standardizedFileURL.path(percentEncoded: false)
                    if seen.insert(key).inserted {
                        bottles.append(item.standardizedFileURL)
                    }
                }
            }
        }
        return bottles.sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
    }

    /// Maps `dosdevices/d:` to `<ExternalVolume>/MaltGames` so Steam and installers can install to D:\.
    public static func configureExternalDriveMapping(
        for bottleURL: URL,
        fileManager: FileManager = .default
    ) {
        guard let extRoot = WhiskyWineInstaller.externalVolumeRoot(for: bottleURL) else { return }
        let gamesDir = extRoot.appending(path: "MaltGames", directoryHint: .isDirectory)
        let dosDevices = bottleURL.appending(path: "dosdevices", directoryHint: .isDirectory)
        try? fileManager.createDirectory(at: gamesDir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: dosDevices, withIntermediateDirectories: true)
        let dDrive = dosDevices.appending(path: "d:")
        let dPath = dDrive.path(percentEncoded: false)
        if fileManager.fileExists(atPath: dPath) { return }
        try? fileManager.createSymbolicLink(atPath: dPath, withDestinationPath: gamesDir.path(percentEncoded: false))
    }

    /// Resolves the dedicated Steam Bottle directory (prefers existing Steam bottle or recommended storage root).
    public static func steamBottleURL(
        libraryStorageURL: URL,
        preferredStorageRoot: URL? = nil,
        fileManager: FileManager = .default
    ) -> URL {
        if let preferredStorageRoot {
            return preferredStorageRoot.appending(path: steamBottleDirectoryName, directoryHint: .isDirectory)
        }
        let existing = discoverExistingBottles(libraryStorageURL: libraryStorageURL, fileManager: fileManager)
        if let found = existing.first(where: {
            $0.lastPathComponent.caseInsensitiveCompare(steamBottleDirectoryName) == .orderedSame
        }) {
            return found
        }
        let recommended = recommendedDefaultStorageLocation(
            libraryStorageURL: libraryStorageURL, fileManager: fileManager
        )
        return recommended.directoryURL.appending(path: steamBottleDirectoryName, directoryHint: .isDirectory)
    }
}

public extension SteamWineBootstrapService {

    /// Returns the installed `steam.exe` path inside the Steam Bottle if already installed.
    public static func installedSteamExecutableURL(
        in bottleURL: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        let candidate = bottleURL.appending(path: steamExecutableRelativePath)
        return fileManager.fileExists(atPath: candidate.path(percentEncoded: false)) ? candidate : nil
    }

    /// Checks whether a Bottle has been initialized with a Windows `system32` directory.
    public static func isBottleInitialized(_ bottleURL: URL, fileManager: FileManager = .default) -> Bool {
        let sys32 = bottleURL.appending(path: "drive_c/windows/system32")
        return fileManager.fileExists(atPath: sys32.path(percentEncoded: false))
    }

    /// Synchronizes graphics backend DLLs (DXMT / DXVK) into the Bottle before launching Wine.
    public static func syncGraphicsBackendDLLs(
        for bottleURL: URL,
        libraryFolder: URL = WhiskyWineInstaller.libraryFolder,
        fileManager: FileManager = .default
    ) {
        let bottle = Bottle(bottleUrl: bottleURL, readOnly: true)
        let available = WhiskyWineInstaller.availableGraphicsBackends(
            fileManager: fileManager,
            libraryFolder: libraryFolder
        )
        let selected = bottle.settings.effectiveGraphicsBackend(available: available)
        switch selected {
        case .dxmt:
            try? Wine.enableDXMT(
                bottle: bottle,
                dxmtFolder: libraryFolder.appending(path: "DXMT"),
                fileManager: fileManager
            )
        case .dxvk:
            let x64 = libraryFolder.appending(path: "DXVK/x64")
            let x32 = libraryFolder.appending(path: "DXVK/x32")
            let sys32 = bottleURL.appending(path: "drive_c/windows/system32")
            let syswow64 = bottleURL.appending(path: "drive_c/windows/syswow64")
            if fileManager.fileExists(atPath: x64.path(percentEncoded: false)) {
                try? fileManager.replaceDLLs(in: sys32, withContentsIn: x64)
            }
            if fileManager.fileExists(atPath: x32.path(percentEncoded: false)) {
                try? fileManager.replaceDLLs(in: syswow64, withContentsIn: x32)
            }
        case .d3dMetal:
            break
        }
    }

    /// Writes a macOS CJK font fallback `.reg` file so Chinese Steam UI & game installers never render boxes.
    public static func cjkFontLinkRegistryContent() -> String {
        """
        Windows Registry Editor Version 5.00

        [HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows NT\\CurrentVersion\\FontLink\\SystemLink]
        "Tahoma"=hex(7):50,00,69,00,6e,00,67,00,46,00,61,00,6e,00,67,00,20,00,53,00,43,00,00,00,00,00
        "Segoe UI"=hex(7):50,00,69,00,6e,00,67,00,46,00,61,00,6e,00,67,00,20,00,53,00,43,00,00,00,00,00
        "Microsoft YaHei"=hex(7):50,00,69,00,6e,00,67,00,46,00,61,00,6e,00,67,00,20,00,53,00,43,00,00,00,00,00
        "SimSun"=hex(7):50,00,69,00,6e,00,67,00,46,00,61,00,6e,00,67,00,20,00,53,00,43,00,00,00,00,00

        [HKEY_CURRENT_USER\\Software\\Wine\\Fonts\\Replacements]
        "SimSun"="PingFang SC"
        "NSimSun"="PingFang SC"
        "Microsoft YaHei"="PingFang SC"
        "Microsoft YaHei UI"="PingFang SC"
        """
    }

    /// Downloads Valve's official `SteamSetup.exe` with chunked resume to the Malt cache directory.
    public static func downloadOfficialSteamSetup(
        destinationDirectory: URL? = nil,
        fileManager: FileManager = .default,
        onProgress: (@Sendable (WindowsImageDownloadProgress) -> Void)? = nil
    ) async throws -> URL {
        let dir = destinationDirectory
            ?? (fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fileManager.temporaryDirectory)
            .appending(path: "Malt/Installers", directoryHint: .isDirectory)
        let destURL = dir.appending(path: "SteamSetup.exe")
        if fileManager.fileExists(atPath: destURL.path(percentEncoded: false)),
           let attrs = try? fileManager.attributesOfItem(atPath: destURL.path(percentEncoded: false)),
           let size = (attrs[.size] as? NSNumber)?.int64Value, size > 1_000_000 {
            return destURL
        }
        let bootstrap = WindowsImageBootstrapService()
        return try await bootstrap.downloadArchiveWithResume(
            from: officialSteamSetupURL,
            destinationURL: destURL,
            label: "正在下载 Valve 官方 SteamSetup.exe",
            fileManager: fileManager,
            onProgress: onProgress
        )
    }
}
