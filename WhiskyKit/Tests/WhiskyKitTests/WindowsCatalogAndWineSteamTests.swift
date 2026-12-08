// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import XCTest
@testable import WhiskyKit

final class WindowsCatalogAndWineSteamTests: XCTestCase {
    func testParseMicrosoftProductsXMLExtractsARM64ZhCNAndEnUS() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <MCT>
          <Catalogs><Catalog><PublishedMedia><Files>
            <File id="1">
              <FileName>26100.4349_A64FRE_zh-cn.esd</FileName>
              <LanguageCode>zh-cn</LanguageCode>
              <Architecture>ARM64</Architecture>
              <Edition>Professional</Edition>
              <Size>4734426500</Size>
              <Sha1>dc07b7584a6056434c36d9d06f198d8df0235383</Sha1>
              <FilePath>http://dl.delivery.mp.microsoft.com/filestreamingservice/files/a/26100_zh-cn.esd</FilePath>
            </File>
            <File id="2">
              <FileName>26100.4349_A64FRE_en-us.esd</FileName>
              <LanguageCode>en-us</LanguageCode>
              <Architecture>ARM64</Architecture>
              <Edition>Professional</Edition>
              <Size>4527171158</Size>
              <Sha1>c78fd344e845d3b17cb91c40bf4a856459da1b6c</Sha1>
              <FilePath>http://dl.delivery.mp.microsoft.com/filestreamingservice/files/b/26100_en-us.esd</FilePath>
            </File>
            <File id="3">
              <FileName>26100_x64_en-us.esd</FileName>
              <LanguageCode>en-us</LanguageCode>
              <Architecture>x64</Architecture>
              <Edition>Professional</Edition>
              <Size>5000000000</Size>
              <Sha1>aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa</Sha1>
              <FilePath>http://dl.delivery.mp.microsoft.com/filestreamingservice/files/c/26100_x64.esd</FilePath>
            </File>
          </Files></PublishedMedia></Catalog></Catalogs>
        </MCT>
        """
        let options = WindowsOfficialCatalogService.parseProductsXML(Data(xml.utf8))
        XCTAssertEqual(options.count, 2)
        XCTAssertEqual(options[0].language, .zhCN)
        XCTAssertEqual(options[0].sha1, "dc07b7584a6056434c36d9d06f198d8df0235383")
        XCTAssertEqual(options[1].language, .enUS)
        XCTAssertEqual(options[1].sha1, "c78fd344e845d3b17cb91c40bf4a856459da1b6c")
    }

    func testSteamBottleNameSanitizationAndExecutableDiscovery() throws {
        XCTAssertEqual(SteamWineBootstrapService.sanitizedBottleName(for: "Steam"), "Steam")
        XCTAssertEqual(SteamWineBootstrapService.sanitizedBottleName(for: "黑神话：悟空 / Setup"), "黑神话_悟空_Setup")
        XCTAssertEqual(SteamWineBootstrapService.sanitizedBottleName(for: "   "), "Default")

        let temp = FileManager.default.temporaryDirectory.appending(path: "malt-steam-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let steamDir = temp.appending(path: "drive_c/Program Files (x86)/Steam")
        try FileManager.default.createDirectory(at: steamDir, withIntermediateDirectories: true)
        let steamExe = steamDir.appending(path: "steam.exe")
        let helperExe = steamDir.appending(path: "steamwebhelper.exe")
        FileManager.default.createFile(atPath: steamExe.path(percentEncoded: false), contents: Data("MZ".utf8))
        FileManager.default.createFile(atPath: helperExe.path(percentEncoded: false), contents: Data("MZ".utf8))

        XCTAssertEqual(
            SteamWineBootstrapService.installedSteamExecutableURL(in: temp)?.standardizedFileURL,
            steamExe.standardizedFileURL
        )
        let discovered = SteamWineBootstrapService.discoverNativeExecutables(in: temp, query: "Steam")
        XCTAssertEqual(discovered.map(\.lastPathComponent), ["steam.exe"])
    }

    func testCJKFontLinkRegistryContainsPingFangFallback() {
        let reg = SteamWineBootstrapService.cjkFontLinkRegistryContent()
        XCTAssertTrue(reg.contains("FontLink\\SystemLink"))
        XCTAssertTrue(reg.contains("\"Microsoft YaHei\"=\"PingFang SC\""))
        XCTAssertTrue(reg.contains("\"SimSun\"=\"PingFang SC\""))
    }

    func testPerVolumeSharedRuntimeResolutionDecouplesInternalAndExternalDisks() {
        let extBottleA = URL(filePath: "/Volumes/ZiYunDrive/MaltBottles/Steam")
        let extBottleB = URL(filePath: "/Volumes/ZiYunDrive/MaltBottles/HollowKnight")
        let intBottle = URL(filePath: "/Users/test/Library/Application Support/Malt/Bottles/Demo")

        let extRuntimeA = WhiskyWineInstaller.sharedRuntimeRoot(forBottleURL: extBottleA)
        let extRuntimeB = WhiskyWineInstaller.sharedRuntimeRoot(forBottleURL: extBottleB)
        let intRuntime = WhiskyWineInstaller.sharedRuntimeRoot(forBottleURL: intBottle)

        XCTAssertEqual(extRuntimeA.standardizedFileURL.path, "/Volumes/ZiYunDrive/MaltRuntime")
        XCTAssertEqual(extRuntimeA, extRuntimeB, "同一外置盘上的多个容器应共用同一份独立内核")
        XCTAssertEqual(intRuntime, WhiskyWineInstaller.defaultApplicationFolder, "内置盘容器应共用内置盘默认内核")
        XCTAssertTrue(
            WhiskyWineInstaller.isUsingExternalRuntimeFallback(
                forBottleURL: intBottle,
                resolvedLibraryFolder: URL(filePath: "/Volumes/ZiYunDrive/MaltRuntime/Libraries")
            )
        )
        XCTAssertFalse(
            WhiskyWineInstaller.isUsingExternalRuntimeFallback(
                forBottleURL: extBottleA,
                resolvedLibraryFolder: WhiskyWineInstaller.defaultApplicationFolder.appending(path: "Libraries")
            )
        )
        XCTAssertTrue(WhiskyWineInstaller.supportsPOSIXSymlinks(at: FileManager.default.temporaryDirectory))
    }

    func testUnattendedDefaultsAndChineseIMERepairConfigureZhCNAndDualInput() {
        let config = UnattendedWindowsConfig()
        XCTAssertEqual(config.setupUILanguage, "zh-CN")
        XCTAssertEqual(config.locale, "zh-CN")
        XCTAssertEqual(config.timeZone, "China Standard Time")

        let xml = WindowsUnattendXMLBuilder.generate(config: config)
        XCTAssertTrue(xml.contains("<UILanguage>zh-CN</UILanguage>"))
        XCTAssertTrue(xml.contains("<SystemLocale>zh-CN</SystemLocale>"))
        let expectedTip = WindowsUnattendXMLBuilder.defaultChineseInputLocale
        XCTAssertTrue(xml.contains("<InputLocale>\(expectedTip)</InputLocale>"))

        let repair = VirtualUSBTransferService.guestChineseIMERepairPowerShell()
        XCTAssertTrue(repair.contains("Set-WinHomeLocation -GeoId 45"))
        XCTAssertTrue(repair.contains("Copy-UserInternationalSettingsToSystem"))
        XCTAssertTrue(repair.contains("LogonType Interactive"))
        XCTAssertTrue(repair.contains("China Standard Time"))
    }
}
