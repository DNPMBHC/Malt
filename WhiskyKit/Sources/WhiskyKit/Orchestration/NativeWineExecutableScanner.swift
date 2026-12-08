// SPDX-License-Identifier: GPL-3.0-or-later
// Native Wine Bottle shortcut (.lnk) and executable (.exe) discovery across drive_c and external D:\.

import Foundation

public extension SteamWineBootstrapService {
    /// Scans a Wine Bottle's Start Menu/Desktop `.lnk` shortcuts, `Program Files`, `Games`, `AppData/Local`,
    /// and mapped external `D:\` (`MaltGames`) for installed Windows executables.
    static func discoverNativeCandidates(
        in bottleURL: URL,
        query: String? = nil,
        fileManager: FileManager = .default
    ) -> [InstalledGameCandidate] {
        let bottleID = bottleURL.standardizedFileURL.path(percentEncoded: false)
        var byPath: [String: InstalledGameCandidate] = [:]

        for lnkURL in discoverShortcutFiles(in: bottleURL, fileManager: fileManager) {
            guard let targetURL = resolveShortcutTarget(lnkURL, in: bottleURL),
                  targetURL.pathExtension.lowercased() == "exe",
                  fileManager.fileExists(atPath: targetURL.path(percentEncoded: false)),
                  !isIgnoredHelperExecutable(targetURL.lastPathComponent) else { continue }
            let displayName = lnkURL.deletingPathExtension().lastPathComponent
            let exePath = targetURL.standardizedFileURL.path(percentEncoded: false)
            let isSteam = targetURL.lastPathComponent.lowercased() == "steam.exe"
            byPath[exePath.lowercased()] = InstalledGameCandidate(
                name: displayName.isEmpty ? targetURL.deletingPathExtension().lastPathComponent : displayName,
                executablePath: exePath,
                arguments: isSteam ? recommendedSteamArguments : "",
                workingDirectory: targetURL.deletingLastPathComponent().path(percentEncoded: false),
                vmIdentifier: bottleID
            )
        }

        for exeURL in discoverNativeExecutables(in: bottleURL, query: query, fileManager: fileManager) {
            let exePath = exeURL.standardizedFileURL.path(percentEncoded: false)
            let key = exePath.lowercased()
            if byPath[key] != nil { continue }
            let isSteam = exeURL.lastPathComponent.lowercased() == "steam.exe"
            byPath[key] = InstalledGameCandidate(
                name: isSteam ? "Steam" : exeURL.deletingPathExtension().lastPathComponent,
                executablePath: exePath,
                arguments: isSteam ? recommendedSteamArguments : "",
                workingDirectory: exeURL.deletingLastPathComponent().path(percentEncoded: false),
                vmIdentifier: bottleID
            )
        }

        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let all = Array(byPath.values)
        let filtered = trimmed.isEmpty ? all : all.filter {
            $0.name.lowercased().contains(trimmed) || $0.executablePath.lowercased().contains(trimmed)
        }
        let result = filtered.isEmpty ? all : filtered
        return result.sorted { lhs, rhs in
            let lSteam = lhs.executablePath.lowercased().hasSuffix("/steam.exe")
            let rSteam = rhs.executablePath.lowercased().hasSuffix("/steam.exe")
            if lSteam != rSteam { return lSteam }
            return lhs.name.lowercased() < rhs.name.lowercased()
        }
    }

    /// Scans a Wine Bottle's `Program Files`, `Games`, `AppData/Local`, and external `D:\` for likely `.exe` files.
    static func discoverNativeExecutables(
        in bottleURL: URL,
        query: String? = nil,
        fileManager: FileManager = .default
    ) -> [URL] {
        let roots = executableSearchRoots(in: bottleURL, fileManager: fileManager)
        let loweredQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        var candidates: [URL] = []
        for root in roots where fileManager.fileExists(atPath: root.path(percentEncoded: false)) {
            guard let enumerator = fileManager.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            ) else { continue }
            for case let fileURL as URL in enumerator {
                if fileURL.pathComponents.count - root.pathComponents.count > 4 {
                    enumerator.skipDescendants(); continue
                }
                guard fileURL.pathExtension.lowercased() == "exe",
                      !isIgnoredHelperExecutable(fileURL.lastPathComponent) else { continue }
                candidates.append(fileURL)
            }
        }
        return sortExecutables(candidates, loweredQuery: loweredQuery)
    }

    private static func executableSearchRoots(in bottleURL: URL, fileManager: FileManager) -> [URL] {
        var roots = [
            bottleURL.appending(path: "drive_c/Program Files (x86)"),
            bottleURL.appending(path: "drive_c/Program Files"),
            bottleURL.appending(path: "drive_c/Games"),
            bottleURL.appending(path: "drive_c/Steam")
        ]
        if let users = try? fileManager.contentsOfDirectory(
            at: bottleURL.appending(path: "drive_c/users"),
            includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) {
            for user in users { roots.append(user.appending(path: "AppData/Local")) }
        }
        let dDrive = bottleURL.appending(path: "dosdevices/d:").resolvingSymlinksInPath()
        if fileManager.fileExists(atPath: dDrive.path(percentEncoded: false)) { roots.append(dDrive) }
        return roots
    }

    private static func sortExecutables(_ list: [URL], loweredQuery: String) -> [URL] {
        list.sorted { lhs, rhs in
            let lSteam = lhs.lastPathComponent.lowercased() == "steam.exe"
            let rSteam = rhs.lastPathComponent.lowercased() == "steam.exe"
            if lSteam != rSteam { return lSteam }
            if !loweredQuery.isEmpty {
                let lMatch = lhs.path(percentEncoded: false).lowercased().contains(loweredQuery)
                let rMatch = rhs.path(percentEncoded: false).lowercased().contains(loweredQuery)
                if lMatch != rMatch { return lMatch }
            }
            return lhs.lastPathComponent.lowercased() < rhs.lastPathComponent.lowercased()
        }
    }

    private static func isIgnoredHelperExecutable(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        let ignored = [
            "unins", "uninstall", "setup", "vcredist", "dxsetup", "redist",
            "crashhandler", "crashreport", "updater", "helper", "webhelper",
            "errorreporter", "steamservice", "streaming_client", "gldriverquery", "vulkandriverquery"
        ]
        return ignored.contains { lower.contains($0) }
    }

    private static func discoverShortcutFiles(in bottleURL: URL, fileManager: FileManager) -> [URL] {
        var roots = [bottleURL.appending(path: "drive_c/ProgramData/Microsoft/Windows/Start Menu/Programs")]
        if let users = try? fileManager.contentsOfDirectory(
            at: bottleURL.appending(path: "drive_c/users"),
            includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) {
            for user in users {
                roots.append(user.appending(path: "Desktop"))
                roots.append(user.appending(path: "AppData/Roaming/Microsoft/Windows/Start Menu/Programs"))
            }
        }
        var found: [URL] = []
        for root in roots where fileManager.fileExists(atPath: root.path(percentEncoded: false)) {
            guard let enumerator = fileManager.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            ) else { continue }
            for case let url as URL in enumerator where url.pathExtension.lowercased() == "lnk" {
                found.append(url)
            }
        }
        return found
    }

    private static func resolveShortcutTarget(_ lnkURL: URL, in bottleURL: URL) -> URL? {
        guard let handle = try? FileHandle(forReadingFrom: lnkURL) else { return nil }
        defer { try? handle.close() }
        let bottle = Bottle(bottleUrl: bottleURL, readOnly: true)
        return ShellLinkHeader.getProgram(url: lnkURL, handle: handle, bottle: bottle)?.url
    }
}
