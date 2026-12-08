// SPDX-License-Identifier: GPL-3.0-or-later
// Reliable multi-component native Wine runtime download view.

import AppKit
import SwiftUI
import WhiskyKit

struct WhiskyWineDownloadView: View {
    @Binding var tarLocation: URL
    @Binding var path: [SetupStage]

    @StateObject private var installer = WineRuntimeDownloadService()
    @State private var targetFolder: URL = WineRuntimeDownloadService.recommendedRuntimeRoot()
    @State private var hasStarted = false

    private var freeGiBText: String {
        guard let free = WhiskyWineInstaller.availableCapacityBytes(for: targetFolder) else {
            return ""
        }
        let gib = Double(free) / 1_073_741_824.0
        return String(format: "可用 %.1f GiB", gib)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("安装原生转译运行组件")
                    .font(.title2.weight(.bold))
                Text("自动从开源官方源部署 Wine 核心引擎、DXMT（Metal 直译）与 DXVK 兼容层，支持断点续传。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("安装位置：\(targetFolder.path(percentEncoded: false))")
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !freeGiBText.isEmpty {
                        Text(freeGiBText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("更改目录…", action: pickTargetFolder)
                    .disabled(installer.isInstalling)
            }
            .padding(10)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 6) {
                ForEach(WineRuntimeInstallStage.allCases) { stage in
                    HStack(spacing: 8) {
                        stageIcon(for: stage)
                        Text(stage.displayTitle)
                            .font(.caption)
                            .foregroundStyle(installer.completedStages.contains(stage) ? .primary : .secondary)
                        Spacer()
                    }
                }
            }

            if let prog = installer.progress {
                VStack(alignment: .leading, spacing: 4) {
                    if prog.expectedBytes > 0 {
                        ProgressView(value: prog.fractionCompleted, total: 1.0)
                            .progressViewStyle(.linear)
                        let doneMB = Double(prog.receivedBytes) / 1_048_576.0
                        let totalMB = Double(prog.expectedBytes) / 1_048_576.0
                        let speedMB = prog.bytesPerSecond / 1_048_576.0
                        let speedText = speedMB >= 0.05 ? String(format: " · %.1f MB/s", speedMB) : ""
                        Text(String(format: "%@：%.1f / %.1f MiB%@", prog.detail, doneMB, totalMB, speedText))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                        Text(prog.detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let error = installer.errorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 4)

            HStack {
                if installer.errorMessage != nil {
                    Button("重试安装", action: startInstall)
                        .buttonStyle(.borderedProminent)
                } else if !hasStarted {
                    Button("开始下载与安装", action: startInstall)
                        .buttonStyle(.borderedProminent)
                }
                Spacer()
            }
        }
        .frame(width: 480, height: 320)
        .onAppear {
            if !hasStarted {
                startInstall()
            }
        }
    }

    @ViewBuilder
    private func stageIcon(for stage: WineRuntimeInstallStage) -> some View {
        if installer.completedStages.contains(stage) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        } else if installer.isInstalling && installer.progress?.stage == stage {
            ProgressView().controlSize(.mini)
        } else {
            Image(systemName: "circle.dashed").foregroundStyle(.secondary)
        }
    }

    private func pickTargetFolder() {
        let panel = NSOpenPanel()
        panel.title = "选择原生转译组件安装目录（建议选择剩余空间充足的磁盘）"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            targetFolder = url.appending(path: "MaltRuntime", directoryHint: .isDirectory)
        }
    }

    private func startInstall() {
        hasStarted = true
        let destination = targetFolder
        Task {
            do {
                try await installer.installAllComponents(targetApplicationFolder: destination)
                await MainActor.run {
                    tarLocation = destination
                    proceed()
                }
            } catch {
                // Error is displayed inline with a retry action; never silently proceed.
            }
        }
    }

    private func proceed() {
        path.append(.whiskyWineInstall)
    }
}
