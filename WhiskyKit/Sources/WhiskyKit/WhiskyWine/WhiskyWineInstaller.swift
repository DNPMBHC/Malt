//
//  WhiskyWineInstaller.swift
//  WhiskyKit
//
//  This file is part of Whisky.
//
//  Whisky is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Whisky is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Whisky.
//  If not, see https://www.gnu.org/licenses/.
//

import Darwin
import Foundation
import SemanticVersion

public class WhiskyWineInstaller {
    public static let customRuntimeLocationKey = "customRuntimeLocation"
    public static let runtimeLocationEnvironmentKey = "WHISKY_RUNTIME_ROOT"

    /// Default system-disk application folder.
    public static var defaultApplicationFolder: URL {
        FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appending(path: Bundle.whiskyBundleIdentifier)
    }

    /// Active Whisky application folder (honors env override, then custom user/external volume path).
    public static var applicationFolder: URL {
        resolveApplicationFolder()
    }

    public static func resolveApplicationFolder(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userDefaults: UserDefaults = .standard
    ) -> URL {
        if let envPath = environment[runtimeLocationEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envPath.isEmpty {
            return URL(fileURLWithPath: envPath, isDirectory: true).standardizedFileURL
        }
        if let stored = userDefaults.string(forKey: customRuntimeLocationKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !stored.isEmpty {
            return URL(fileURLWithPath: stored, isDirectory: true).standardizedFileURL
        }
        return defaultApplicationFolder
    }

    public static func setCustomRuntimeLocation(_ url: URL?, userDefaults: UserDefaults = .standard) {
        if let url {
            userDefaults.set(url.standardizedFileURL.path(percentEncoded: false), forKey: customRuntimeLocationKey)
        } else {
            userDefaults.removeObject(forKey: customRuntimeLocationKey)
        }
    }

    public static func isUsingCustomRuntimeLocation(userDefaults: UserDefaults = .standard) -> Bool {
        guard let stored = userDefaults.string(forKey: customRuntimeLocationKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return !stored.isEmpty
    }

    /// Available bytes on the volume containing `url` (or nearest existing ancestor).
    public static func availableCapacityBytes(for url: URL, fileManager: FileManager = .default) -> Int64? {
        var current = url.standardizedFileURL
        while !fileManager.fileExists(atPath: current.path(percentEncoded: false)) {
            let parent = current.deletingLastPathComponent()
            if parent == current { break }
            current = parent
        }
        let values = try? current.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                           .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Lists mounted external/removable writable volumes sorted by free space descending.
    public static func mountedExternalVolumes(fileManager: FileManager = .default) -> [(url: URL, freeBytes: Int64)] {
        let keys: [URLResourceKey] = [
            .volumeIsInternalKey, .volumeIsReadOnlyKey,
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey
        ]
        guard let urls = fileManager.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else { return [] }
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.volumeIsInternal == false,
                  values.volumeIsReadOnly != true else { return nil }
            let free = values.volumeAvailableCapacityForImportantUsage
                ?? values.volumeAvailableCapacity.map(Int64.init) ?? 0
            return (url, free)
        }.sorted { $0.freeBytes > $1.freeBytes }
    }

    /// The folder of all the library files
    public static var libraryFolder: URL { applicationFolder.appending(path: "Libraries") }

    /// URL to the installed `wine` `bin` directory
    public static var binFolder: URL { libraryFolder.appending(path: "Wine").appending(path: "bin") }

    /// URL to the installed `DXVK` directory
    public static var dxvkFolder: URL { libraryFolder.appending(path: "DXVK") }

    /// URL to the installed `DXMT` directory
    public static var dxmtFolder: URL { libraryFolder.appending(path: "DXMT") }

    /// Returns the DXMT `wine` directory (containing `x86_64-windows` and `x86_64-unix`) when installed.
    public static func dxmtWineFolder(
        in libraryFolder: URL = WhiskyWineInstaller.libraryFolder,
        fileManager: FileManager = .default
    ) -> URL? {
        let root = libraryFolder.appending(path: "DXMT")
        let wineDir = root.appending(path: "wine")
        let win64 = wineDir.appending(path: "x86_64-windows")
        let unix64 = wineDir.appending(path: "x86_64-unix")
        let hasStandard = fileManager.fileExists(atPath: win64.appending(path: "d3d11.dll").path(percentEncoded: false))
            && fileManager.fileExists(atPath: win64.appending(path: "dxgi.dll").path(percentEncoded: false))
            && fileManager.fileExists(atPath: unix64.appending(path: "winemetal.so").path(percentEncoded: false))
        if hasStandard {
            return wineDir
        }
        return nil
    }

    /// Returns the directory containing DXMT x86_64 Windows DLLs (`d3d11.dll`, `dxgi.dll`, etc.).
    public static func dxmtPEFolder(
        in dxmtFolder: URL = WhiskyWineInstaller.dxmtFolder,
        fileManager: FileManager = .default
    ) -> URL? {
        let candidates = [
            dxmtFolder.appending(path: "wine").appending(path: "x86_64-windows"),
            dxmtFolder.appending(path: "x64")
        ]
        for candidate in candidates {
            let probe = candidate.appending(path: "d3d11.dll").path(percentEncoded: false)
            if fileManager.fileExists(atPath: probe) {
                return candidate
            }
        }
        return nil
    }

    /// Probes which Wine DirectX translation backends are installed under the given library folder.
    public static func availableGraphicsBackends(
        fileManager: FileManager = .default,
        libraryFolder: URL = WhiskyWineInstaller.libraryFolder
    ) -> HostAvailableWineBackends {
        let hasDXMT = dxmtWineFolder(in: libraryFolder, fileManager: fileManager) != nil
        let dxvkCandidates = [
            libraryFolder.appending(path: "DXVK/x64/d3d11.dll"),
            libraryFolder.appending(path: "DXVK/wine/x86_64-windows/d3d11.dll")
        ]
        let hasDXVK = dxvkCandidates.contains {
            fileManager.fileExists(atPath: $0.path(percentEncoded: false))
        }
        let d3dMetalCandidates = [
            libraryFolder.appending(path: "Wine/lib/external/libd3dshared.dylib"),
            libraryFolder.appending(path: "GPTK/external/libd3dshared.dylib")
        ]
        let hasD3DMetal = d3dMetalCandidates.contains {
            fileManager.fileExists(atPath: $0.path(percentEncoded: false))
        }
        return HostAvailableWineBackends(hasD3DMetal: hasD3DMetal, hasDXMT: hasDXMT, hasDXVK: hasDXVK)
    }

    public static func isWhiskyWineInstalled() -> Bool {
        return whiskyWineVersion() != nil
    }

    public static func install(from: URL) {
        do {
            if !FileManager.default.fileExists(atPath: applicationFolder.path(percentEncoded: false)) {
                try FileManager.default.createDirectory(at: applicationFolder, withIntermediateDirectories: true)
            } else if FileManager.default.fileExists(atPath: libraryFolder.path(percentEncoded: false)) {
                try FileManager.default.removeItem(at: libraryFolder)
            }

            try Tar.untar(tarBall: from, toURL: applicationFolder)
            try FileManager.default.removeItem(at: from)
        } catch {
            print("Failed to install WhiskyWine: \(error)")
        }
    }

    public static func uninstall() {
        do {
            try FileManager.default.removeItem(at: libraryFolder)
        } catch {
            print("Failed to uninstall WhiskyWine: \(error)")
        }
    }

    public static func shouldUpdateWhiskyWine() async -> (Bool, SemanticVersion) {
        let target = WineRuntimeDownloadService.bundledTargetVersion
        guard let localVersion = whiskyWineVersion() else {
            return (false, SemanticVersion(0, 0, 0))
        }
        if localVersion < target {
            return (true, target)
        }
        return (false, SemanticVersion(0, 0, 0))
    }

    public static func whiskyWineVersion() -> SemanticVersion? {
        do {
            let versionPlist = libraryFolder
                .appending(path: "WhiskyWineVersion")
                .appendingPathExtension("plist")

            let decoder = PropertyListDecoder()
            let data = try Data(contentsOf: versionPlist)
            let info = try decoder.decode(WhiskyWineVersion.self, from: data)
            return info.version
        } catch {
            print(error)
            return nil
        }
    }
}

struct WhiskyWineVersion: Codable {
    var version: SemanticVersion = SemanticVersion(1, 0, 0)
}

public extension WhiskyWineInstaller {
    /// Extracts the external volume root (`/Volumes/<Name>`) when `url` resides on a mounted external volume.
    static func externalVolumeRoot(for url: URL) -> URL? {
        let components = url.standardizedFileURL.pathComponents
        guard components.count >= 3, components[0] == "/", components[1] == "Volumes" else {
            return nil
        }
        return URL(fileURLWithPath: "/Volumes/\(components[2])", isDirectory: true)
    }

    /// Returns the dedicated shared runtime root for the volume containing `bottleURL`.
    static func sharedRuntimeRoot(forBottleURL bottleURL: URL) -> URL {
        if let extRoot = externalVolumeRoot(for: bottleURL) {
            return extRoot.appending(path: "MaltRuntime", directoryHint: .isDirectory)
        }
        return defaultApplicationFolder
    }

    /// Checks whether a valid executable Wine runtime is installed under `appFolder/Libraries`.
    static func isRuntimeInstalled(
        atApplicationFolder appFolder: URL, fileManager: FileManager = .default
    ) -> Bool {
        let wine64 = appFolder.appending(path: "Libraries/Wine/bin/wine64").path(percentEncoded: false)
        return fileManager.isExecutableFile(atPath: wine64)
    }

    /// Returns the kernel filesystem type name (e.g. `apfs`, `exfat`, `msdos`) for the volume containing `url`.
    static func filesystemTypeName(for url: URL, fileManager: FileManager = .default) -> String {
        var current = url.standardizedFileURL
        while !fileManager.fileExists(atPath: current.path(percentEncoded: false)) {
            let parent = current.deletingLastPathComponent()
            if parent == current { break }
            current = parent
        }
        var stat = statfs()
        guard statfs(current.path(percentEncoded: false), &stat) == 0 else { return "" }
        return withUnsafePointer(to: &stat.f_fstypename) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { cStr in
                String(cString: cStr).lowercased()
            }
        }
    }

    /// Returns whether the volume filesystem supports POSIX symlinks required by Wine runtimes and Bottles.
    static func supportsPOSIXSymlinks(at url: URL, fileManager: FileManager = .default) -> Bool {
        let fsType = filesystemTypeName(for: url, fileManager: fileManager)
        if fsType.isEmpty { return true }
        return !["exfat", "msdos", "fat32", "fat16", "ntfs"].contains { fsType.contains($0) }
    }

    /// Rejects non-POSIX volumes (exFAT/FAT32) for Wine runtimes and Bottles before any download or extraction.
    static func validateWineStorageVolume(at url: URL, fileManager: FileManager = .default) throws {
        guard !supportsPOSIXSymlinks(at: url, fileManager: fileManager) else { return }
        let fsType = filesystemTypeName(for: url, fileManager: fileManager).uppercased()
        throw UnifiedOrchestrationError.backendUnavailable(
            "目标硬盘格式为 \(fsType)，不支持 Wine 内核与容器所需的符号链接。请改用 APFS 格式外置盘，或仅将该盘用作纯游戏数据目录。"
        )
    }

    /// Resolves the shared `Libraries` folder using safe one-way fallback (external->internal allowed;
    /// internal->external only when internal disk lacks space for its own runtime).
    static func resolveLibraryFolder(
        forBottleURL bottleURL: URL?, fileManager: FileManager = .default
    ) -> URL {
        let isExternalBottle = bottleURL.flatMap { externalVolumeRoot(for: $0) } != nil
        if let bottleURL {
            let sameVolumeRoot = sharedRuntimeRoot(forBottleURL: bottleURL)
            if isRuntimeInstalled(atApplicationFolder: sameVolumeRoot, fileManager: fileManager) {
                return sameVolumeRoot.appending(path: "Libraries", directoryHint: .isDirectory)
            }
        }
        if isRuntimeInstalled(atApplicationFolder: defaultApplicationFolder, fileManager: fileManager) {
            return defaultApplicationFolder.appending(path: "Libraries", directoryHint: .isDirectory)
        }
        if isRuntimeInstalled(atApplicationFolder: applicationFolder, fileManager: fileManager) {
            let appIsExternal = externalVolumeRoot(for: applicationFolder) != nil
            if isExternalBottle || !appIsExternal || !hasSpaceForInternalRuntime(fileManager: fileManager) {
                return applicationFolder.appending(path: "Libraries", directoryHint: .isDirectory)
            }
        }
        if isExternalBottle || !hasSpaceForInternalRuntime(fileManager: fileManager) {
            for ext in mountedExternalVolumes(fileManager: fileManager)
            where supportsPOSIXSymlinks(at: ext.url, fileManager: fileManager) {
                let extRoot = ext.url.appending(path: "MaltRuntime", directoryHint: .isDirectory)
                if isRuntimeInstalled(atApplicationFolder: extRoot, fileManager: fileManager) {
                    return extRoot.appending(path: "Libraries", directoryHint: .isDirectory)
                }
            }
        }
        if let bottleURL {
            return sharedRuntimeRoot(forBottleURL: bottleURL).appending(path: "Libraries", directoryHint: .isDirectory)
        }
        return libraryFolder
    }

    static func hasSpaceForInternalRuntime(fileManager: FileManager = .default) -> Bool {
        let free = availableCapacityBytes(for: defaultApplicationFolder, fileManager: fileManager) ?? 0
        return free >= WineRuntimeDownloadService.minimumRequiredFreeBytes
    }

    static func isUsingExternalRuntimeFallback(forBottleURL bottleURL: URL, resolvedLibraryFolder: URL) -> Bool {
        externalVolumeRoot(for: bottleURL) == nil && externalVolumeRoot(for: resolvedLibraryFolder) != nil
    }

    static func isAnySharedRuntimeInstalled(fileManager: FileManager = .default) -> Bool {
        let lib = resolveLibraryFolder(forBottleURL: nil, fileManager: fileManager)
        return fileManager.isExecutableFile(atPath: lib.appending(path: "Wine/bin/wine64").path(percentEncoded: false))
    }
}
