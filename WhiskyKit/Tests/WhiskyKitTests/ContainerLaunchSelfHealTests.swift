// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
@testable import WhiskyKit
import XCTest

final class ContainerLaunchSelfHealTests: XCTestCase {
    private func makeDummyControlBinary(in dir: URL) throws -> URL {
        let control = dir.appending(path: "utmctl")
        try Data("#!/bin/sh\n".utf8).write(to: control)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: control.path(percentEncoded: false)
        )
        return control
    }

    private func makeProbeJSON(
        overlayDisabled: Bool,
        bridgeRunning: Bool,
        netkvmNdisPollDisabled: Bool = true
    ) -> String {
        let parts = [
            "\"viogpu3dPresent\":true",
            "\"driverName\":\"VirtIO GPU 3D\"",
            "\"secureBootEnabled\":true",
            "\"overlayDisabled\":\(overlayDisabled)",
            "\"userTransparencyDisabled\":true",
            "\"fseDisabled\":true",
            "\"cursorBridgeInstalled\":true",
            "\"cursorBridgeRunning\":\(bridgeRunning)",
            "\"netkvmNdisPollDisabled\":\(netkvmNdisPollDisabled)"
        ]
        return "MALT_GFX_PROBE_V1={" + parts.joined(separator: ",") + "}"
    }

    private func emptyResolvedPaths() -> ResolvedRuntimePaths {
        ResolvedRuntimePaths(
            containerHelperBinaryPath: nil, isEmbeddedHelper: false,
            goldenManagerScriptPath: nil, kioskShellScriptPath: nil, usesEmbeddedScripts: false,
            playableVMBundlePath: nil, pythonExecutablePath: nil,
            optimizerApplyScriptPath: nil, optimizerRollbackScriptPath: nil,
            optimizerProfilePath: nil, userNetProxyBinaryPath: nil
        )
    }

    func testLaunchSelfHealNoOpsWhenDisplayAndCursorBridgeHealthy() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "malt-sh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let control = try makeDummyControlBinary(in: dir)
        let probe = makeProbeJSON(overlayDisabled: true, bridgeRunning: true)

        let counter = SelfHealCallCounter()
        let executor = ContainerProvisioningGuestExecutor(
            configuration: UnifiedOrchestratorConfiguration(containerControlBinaryURL: control),
            commandRunner: { _, _, _ in
                _ = counter.next()
                return OrchestratorCommandResult(exitCode: 0, stdout: probe, stderr: "")
            },
            vmnetStatusProvider: {
                NativeVMNetStatus(
                    daemonInstalled: false, socketActive: false, socketPath: nil, activeMode: .notVerified
                )
            },
            shaderCacheOverrideURL: nil,
            guestReadinessVerifier: { _, _ in }
        )
        let message = await executor.ensureDisplayAndCursorHealthOnLaunch(
            vmIdentifier: UUID().uuidString, resolved: emptyResolvedPaths(), fileManager: .default
        )
        XCTAssertNil(message)
        XCTAssertEqual(counter.next(), 2)
    }

    func testLaunchSelfHealStartsCursorBridgeWhenInstalledButNotRunning() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "malt-sh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let control = try makeDummyControlBinary(in: dir)
        let probe = makeProbeJSON(overlayDisabled: true, bridgeRunning: false)

        let counter = SelfHealCallCounter()
        let executor = ContainerProvisioningGuestExecutor(
            configuration: UnifiedOrchestratorConfiguration(containerControlBinaryURL: control),
            commandRunner: { _, _, _ in
                if counter.next() == 1 {
                    return OrchestratorCommandResult(exitCode: 0, stdout: probe, stderr: "")
                }
                return OrchestratorCommandResult(exitCode: 0, stdout: "OK", stderr: "")
            },
            vmnetStatusProvider: {
                NativeVMNetStatus(
                    daemonInstalled: false, socketActive: false, socketPath: nil, activeMode: .notVerified
                )
            },
            shaderCacheOverrideURL: nil,
            guestReadinessVerifier: { _, _ in }
        )
        let message = await executor.ensureDisplayAndCursorHealthOnLaunch(
            vmIdentifier: UUID().uuidString, resolved: emptyResolvedPaths(), fileManager: .default
        )
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.contains("MaltCursorBridge") == true)
    }

    func testLaunchSelfHealDisablesNetKVMNdisPollWhenEnabled() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "malt-sh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let control = try makeDummyControlBinary(in: dir)
        let probe = makeProbeJSON(overlayDisabled: true, bridgeRunning: true, netkvmNdisPollDisabled: false)

        let counter = SelfHealCallCounter()
        let executor = ContainerProvisioningGuestExecutor(
            configuration: UnifiedOrchestratorConfiguration(containerControlBinaryURL: control),
            commandRunner: { _, args, _ in
                if counter.next() == 1 {
                    return OrchestratorCommandResult(exitCode: 0, stdout: probe, stderr: "")
                }
                if let idx = args.firstIndex(of: "-EncodedCommand"), idx + 1 < args.count,
                   let data = Data(base64Encoded: args[idx + 1]),
                   let script = String(data: data, encoding: .utf16LittleEndian) {
                    XCTAssertTrue(script.contains("'*NdisPoll' -RegistryValue 0"))
                    XCTAssertTrue(script.contains("'DoLog' -RegistryValue 0"))
                    XCTAssertTrue(script.contains("'*RscIPv4' -RegistryValue 1"))
                }
                return OrchestratorCommandResult(exitCode: 0, stdout: "MALT_NETKVM_HEAL_OK", stderr: "")
            },
            vmnetStatusProvider: {
                NativeVMNetStatus(
                    daemonInstalled: false, socketActive: false, socketPath: nil, activeMode: .notVerified
                )
            },
            shaderCacheOverrideURL: nil,
            guestReadinessVerifier: { _, _ in }
        )
        let message = await executor.ensureDisplayAndCursorHealthOnLaunch(
            vmIdentifier: UUID().uuidString, resolved: emptyResolvedPaths(), fileManager: .default
        )
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.contains("NdisPoll=0") == true)
        XCTAssertEqual(counter.next(), 3)
    }
}

private final class SelfHealCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}
