// SPDX-License-Identifier: GPL-3.0-or-later
// Fetches Microsoft's official Windows 11 ARM64 catalog (zh-CN / en-US) and converts verified ESDs to UEFI ISOs.

import Foundation

/// Supported one-click official Windows 11 ARM64 display/setup languages.
public enum WindowsOfficialLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case zhCN = "zh-CN"
    case enUS = "en-US"

    public var id: String { rawValue }
    public var catalogCode: String { rawValue.lowercased() }

    public var displayName: String {
        switch self {
        case .zhCN: return "简体中文版 (zh-CN)"
        case .enUS: return "英文版 (en-US)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .zhCN: return "简体中文"
        case .enUS: return "English"
        }
    }

    public var defaultTimeZone: String {
        self == .zhCN ? "China Standard Time" : "UTC"
    }

    public var cachedISOFilename: String { "Win11_24H2_ARM64_\(rawValue).iso" }

    public var isoVolumeName: String {
        self == .zhCN ? "CCCOMA_A64FRE_ZH-CN_DV9" : "CCCOMA_A64FRE_EN-US_DV9"
    }
}

/// Verified entry parsed from Microsoft's official HTTPS Windows 11 catalog (`products.xml`).
public struct WindowsOfficialImageOption: Equatable, Identifiable, Sendable {
    public var id: String { "\(language.rawValue)-\(sha1)" }
    public let language: WindowsOfficialLanguage
    public let edition: String
    public let sizeBytes: Int64
    public let downloadURL: URL
    public let sha1: String
    public let filename: String

    public var sizeGiBText: String {
        String(format: "%.2f GiB", Double(sizeBytes) / 1_073_741_824.0)
    }

    public init(
        language: WindowsOfficialLanguage,
        edition: String,
        sizeBytes: Int64,
        downloadURL: URL,
        sha1: String,
        filename: String
    ) {
        self.language = language
        self.edition = edition
        self.sizeBytes = sizeBytes
        self.downloadURL = downloadURL
        self.sha1 = sha1
        self.filename = filename
    }
}

/// Resolves Microsoft's official Windows 11 ARM64 catalog for zh-CN / en-US and builds bootable UEFI ISOs.
public struct WindowsOfficialCatalogService: @unchecked Sendable {
    public typealias CommandRunner = UnifiedRuntimeOrchestrator.CommandRunner

    /// Official Microsoft Media Creation Tool HTTPS catalog redirect (Products-Win11-24H2-*.cab).
    public static let officialCatalogCABURL = URL(
        string: "https://go.microsoft.com/fwlink/?LinkId=2156292"
    ) ?? URL(filePath: "/")

    private let commandRunner: CommandRunner
    private let fileManager: FileManager

    public init(commandRunner: CommandRunner? = nil, fileManager: FileManager = .default) {
        self.commandRunner = commandRunner ?? { exe, args, env in
            try await OrchestratorProcessRunner.run(executable: exe, arguments: args, environment: env)
        }
        self.fileManager = fileManager
    }

    /// Downloads Microsoft's official HTTPS catalog CAB, extracts `products.xml`, and parses zh-CN / en-US options.
    public func fetchARM64Options() async throws -> [WindowsOfficialImageOption] {
        var request = URLRequest(url: Self.officialCatalogCABURL)
        request.timeoutInterval = 30
        request.setValue("Mozilla/5.0 (Macintosh; ARM64 Mac OS X)", forHTTPHeaderField: "User-Agent")

        let (cabData, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode), !cabData.isEmpty else {
            throw UnifiedOrchestrationError.backendUnavailable(
                "无法获取微软官方 Windows 11 镜像目录，请检查网络连接后重试。"
            )
        }
        guard let cabextractPath = Self.resolveCabextractBinary(fileManager: fileManager) else {
            throw UnifiedOrchestrationError.backendUnavailable(
                "缺少内置 cabextract 解压工具，无法解析微软官方镜像目录。"
            )
        }

        let staging = fileManager.temporaryDirectory.appending(
            path: "malt-ms-catalog-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }

        let cabURL = staging.appending(path: "products.cab")
        try cabData.write(to: cabURL, options: .atomic)
        let extract = try await commandRunner(
            cabextractPath,
            ["-q", "-d", staging.path(percentEncoded: false), cabURL.path(percentEncoded: false)],
            ["__DEMOAPP_TIMEOUT_SECONDS": "30"]
        )
        guard extract.exitCode == 0 else {
            throw UnifiedOrchestrationError.commandFailed(
                "解析微软官方镜像目录失败（cabextract exit \(extract.exitCode)）。"
            )
        }

        let xmlURL = staging.appending(path: "products.xml")
        guard let xmlData = try? Data(contentsOf: xmlURL) else {
            throw UnifiedOrchestrationError.backendUnavailable("微软官方镜像目录中未找到 products.xml。")
        }
        let parsed = Self.parseProductsXML(xmlData)
        guard !parsed.isEmpty else {
            throw UnifiedOrchestrationError.backendUnavailable("微软官方镜像目录中未发现可用的 ARM64 中文或英文镜像。")
        }
        return parsed
    }

    /// Parses Microsoft's `products.xml` catalog into deduplicated ARM64 zh-CN / en-US entries.
    public static func parseProductsXML(_ data: Data) -> [WindowsOfficialImageOption] {
        let delegate = ProductsXMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.options.sorted { lhs, rhs in
            lhs.language == rhs.language ? lhs.filename < rhs.filename : lhs.language == .zhCN
        }
    }

    /// Resolves, downloads, SHA-1 verifies, and converts the requested official ARM64 image into a cached UEFI ISO.
    public func prepareCatalogISO(
        language: WindowsOfficialLanguage,
        cacheDirectory: URL,
        minimumISOSizeBytes: Int64,
        bootstrapService: WindowsImageBootstrapService,
        onProgress: (@Sendable (WindowsImageDownloadProgress) -> Void)? = nil
    ) async throws -> (URL, String) {
        let cachedISO = cacheDirectory.appending(path: language.cachedISOFilename)
        if let existing = try? bootstrapService.validateWindowsARM64ISO(
            at: cachedISO, minimumSizeBytes: minimumISOSizeBytes, fileManager: fileManager
        ) {
            let sizeGiB = String(format: "%.2f", Double(existing.sizeBytes) / 1_073_741_824.0)
            return (existing.isoURL, "已复用本地缓存的微软官方\(language.displayName)镜像（\(sizeGiB) GiB）。")
        }
        let options = try await fetchARM64Options()
        guard let option = options.first(where: { $0.language == language }) else {
            throw UnifiedOrchestrationError.backendUnavailable(
                "微软官方目录中暂未找到 \(language.displayName) Windows 11 ARM64 镜像。"
            )
        }
        let esdURL = try await bootstrapService.downloadOfficialCatalogESD(
            option: option, destinationDirectory: cacheDirectory,
            fileManager: fileManager, onProgress: onProgress
        )
        let isoURL = try await convertESDToBootableISO(
            esdURL: esdURL, outputISOURL: cachedISO, language: language
        )
        let validated = try bootstrapService.validateWindowsARM64ISO(
            at: isoURL, minimumSizeBytes: minimumISOSizeBytes, fileManager: fileManager
        )
        let sizeGiB = String(format: "%.2f", Double(validated.sizeBytes) / 1_073_741_824.0)
        return (
            validated.isoURL,
            "微软官方 Windows 11 ARM64（\(language.shortLabel)）已下载、SHA-1 校验并封装为可启动 ISO（\(sizeGiB) GiB）。"
        )
    }

    /// Converts a SHA-1 verified Microsoft ARM64 `.esd` file into a bootable UEFI Windows 11 ARM64 `.iso`.
    public func convertESDToBootableISO(
        esdURL: URL, outputISOURL: URL, language: WindowsOfficialLanguage
    ) async throws -> URL {
        guard let wimlibPath = Self.resolveWimlibBinary(fileManager: fileManager) else {
            throw UnifiedOrchestrationError.backendUnavailable(
                "未找到 wimlib-imagex 工具，无法将微软官方 .esd 封装为可启动 .iso。"
                    + "请安装 wimlib 或使用「本地官方 ISO」。"
            )
        }
        let targetISO = outputISOURL.standardizedFileURL
        let stageParent = targetISO.deletingLastPathComponent()
        try fileManager.createDirectory(at: stageParent, withIntermediateDirectories: true)
        let staging = stageParent.appending(path: ".malt-esd-stage-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }

        try await unpackESDImages(esdPath: esdURL.standardizedFileURL.path(percentEncoded: false),
                                  wimlibPath: wimlibPath, staging: staging)
        return try await buildHybridISO(staging: staging, targetISO: targetISO, volumeName: language.isoVolumeName)
    }

    /// Resolves `cabextract` bundled in Malt.app or available on the host.
    public static func resolveCabextractBinary(fileManager: FileManager = .default) -> String? {
        var candidates: [String] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appending(path: "cabextract").path(percentEncoded: false))
        }
        candidates.append(contentsOf: [
            "/Applications/Malt.app/Contents/Resources/cabextract",
            "/opt/homebrew/bin/cabextract", "/usr/local/bin/cabextract"
        ])
        return candidates.first { fileManager.isExecutableFile(atPath: $0) }
    }

    /// Resolves `wimlib-imagex` bundled in Malt.app, Malt Tools cache, or host PATH.
    public static func resolveWimlibBinary(fileManager: FileManager = .default) -> String? {
        let appURL = Bundle.main.bundleURL
        var candidates = [
            appURL.appending(path: "Contents/Helpers/wimlib-imagex").path(percentEncoded: false),
            appURL.appending(path: "Contents/Resources/wimlib-imagex").path(percentEncoded: false)
        ]
        if let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            candidates.append(appSupport.appending(path: "Malt/Tools/wimlib-imagex").path(percentEncoded: false))
            let whiskyTools = appSupport.appending(path: "com.isaacmarovitz.Whisky/Tools/wimlib-imagex")
            candidates.append(whiskyTools.path(percentEncoded: false))
        }
        candidates.append(contentsOf: [
            "/Applications/Malt.app/Contents/Helpers/wimlib-imagex",
            "/Applications/Malt.app/Contents/Resources/wimlib-imagex",
            "/opt/homebrew/bin/wimlib-imagex", "/usr/local/bin/wimlib-imagex"
        ])
        return candidates.first { fileManager.isExecutableFile(atPath: $0) }
    }
}

private extension WindowsOfficialCatalogService {
    func unpackESDImages(esdPath: String, wimlibPath: String, staging: URL) async throws {
        let sourcesDir = staging.appending(path: "sources", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: sourcesDir, withIntermediateDirectories: true)
        let stagePath = staging.path(percentEncoded: false)
        let bootWimPath = sourcesDir.appending(path: "boot.wim").path(percentEncoded: false)
        let installESDPath = sourcesDir.appending(path: "install.esd").path(percentEncoded: false)

        let steps: [([String], String)] = [
            (["apply", esdPath, "1", stagePath], "解包 Windows 安装引导介质失败"),
            (["export", esdPath, "2", bootWimPath, "--compress=LZX"], "导出 WinPE 启动卷失败"),
            (["export", esdPath, "3", bootWimPath, "--compress=LZX", "--boot"], "导出 Windows Setup 卷失败")
        ]
        for (args, errPrefix) in steps {
            let res = try await commandRunner(wimlibPath, args, ["__DEMOAPP_TIMEOUT_SECONDS": "600"])
            guard res.exitCode == 0 else {
                throw UnifiedOrchestrationError.commandFailed("\(errPrefix)（exit \(res.exitCode)）。")
            }
        }
        let osIndex = await preferredOSImageIndex(esdPath: esdPath, wimlibPath: wimlibPath)
        let expOS = try await commandRunner(
            wimlibPath, ["export", esdPath, "\(osIndex)", installESDPath, "--compress=none"],
            ["__DEMOAPP_TIMEOUT_SECONDS": "900"]
        )
        guard expOS.exitCode == 0 else {
            throw UnifiedOrchestrationError.commandFailed("导出 Windows 11 系统卷失败（exit \(expOS.exitCode)）。")
        }
    }

    func buildHybridISO(staging: URL, targetISO: URL, volumeName: String) async throws -> URL {
        let tempISO = targetISO.deletingLastPathComponent().appending(path: ".\(targetISO.lastPathComponent).tmp.iso")
        try? fileManager.removeItem(at: tempISO)
        defer { try? fileManager.removeItem(at: tempISO) }

        let res = try await commandRunner(
            "/usr/bin/hdiutil",
            ["makehybrid", "-iso", "-joliet", "-udf", "-default-volume-name", volumeName,
             "-o", tempISO.path(percentEncoded: false), staging.path(percentEncoded: false)],
            ["__DEMOAPP_TIMEOUT_SECONDS": "600"]
        )
        guard res.exitCode == 0 else {
            throw UnifiedOrchestrationError.commandFailed("生成 Windows 11 ARM64 ISO 失败（hdiutil exit \(res.exitCode)）。")
        }
        if fileManager.fileExists(atPath: targetISO.path(percentEncoded: false)) {
            try fileManager.removeItem(at: targetISO)
        }
        try fileManager.moveItem(at: tempISO, to: targetISO)
        return targetISO
    }

    func preferredOSImageIndex(esdPath: String, wimlibPath: String) async -> Int {
        guard let info = try? await commandRunner(
            wimlibPath, ["info", esdPath], ["__DEMOAPP_TIMEOUT_SECONDS": "30"]
        ), info.exitCode == 0 else { return 6 }
        var currentIndex: Int?
        var firstDesktop: Int?
        for rawLine in info.stdout.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Index:") {
                let rawIdx = line.replacingOccurrences(of: "Index:", with: "").trimmingCharacters(in: .whitespaces)
                currentIndex = Int(rawIdx)
            } else if let idx = currentIndex, idx >= 4, line.hasPrefix("Name:") {
                let name = line.lowercased()
                if firstDesktop == nil { firstDesktop = idx }
                let isPlainPro = name.contains("pro") && !name.contains("education")
                    && !name.contains("workstation") && !name.contains("pro n")
                if isPlainPro { return idx }
            }
        }
        return firstDesktop ?? 4
    }
}

private final class ProductsXMLParserDelegate: NSObject, XMLParserDelegate {
    var options: [WindowsOfficialImageOption] = []
    private var inFile = false
    private var currentElement = ""
    private var currentText = ""
    private var fields: [String: String] = [:]
    private var seenLanguages: Set<WindowsOfficialLanguage> = []

    func parser(
        _ parser: XMLParser, didStartElement elementName: String,
        namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]
    ) {
        if elementName == "File" {
            inFile = true
            fields.removeAll(keepingCapacity: true)
        } else if inFile {
            currentElement = elementName
            currentText = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inFile && !currentElement.isEmpty { currentText.append(string) }
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String,
        namespaceURI: String?, qualifiedName qName: String?
    ) {
        if elementName == "File" {
            commitCurrentFile()
            inFile = false
            currentElement = ""
            currentText = ""
        } else if inFile && elementName == currentElement {
            fields[elementName] = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            currentElement = ""
            currentText = ""
        }
    }

    private func commitCurrentFile() {
        guard (fields["Architecture"] ?? "").lowercased() == "arm64" else { return }
        let langCode = (fields["LanguageCode"] ?? "").lowercased()
        guard let language = WindowsOfficialLanguage.allCases.first(where: { $0.catalogCode == langCode }),
              !seenLanguages.contains(language) else { return }
        let edition = fields["Edition"] ?? ""
        guard edition.caseInsensitiveCompare("Professional") == .orderedSame
            || edition.caseInsensitiveCompare("Core") == .orderedSame else { return }
        guard let pathString = fields["FilePath"], let url = URL(string: pathString),
              let host = url.host?.lowercased(), host.hasSuffix(".microsoft.com"),
              let sizeBytes = Int64(fields["Size"] ?? ""), sizeBytes > 1_073_741_824 else { return }
        let sha1 = (fields["Sha1"] ?? "").lowercased()
        guard sha1.count == 40 else { return }
        let rawName = fields["FileName"] ?? ""
        let filename = rawName.isEmpty ? url.lastPathComponent : rawName
        seenLanguages.insert(language)
        options.append(
            WindowsOfficialImageOption(
                language: language, edition: edition, sizeBytes: sizeBytes,
                downloadURL: url, sha1: sha1, filename: filename
            )
        )
    }
}
