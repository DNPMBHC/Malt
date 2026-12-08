// SPDX-License-Identifier: GPL-3.0-or-later
// Native Wine runtime verification view.

import SwiftUI
import WhiskyKit

struct WhiskyWineInstallView: View {
    @State private var installing: Bool = true
    @State private var isReady: Bool = false
    @Binding var tarLocation: URL
    @Binding var path: [SetupStage]
    @Binding var showSetup: Bool

    var body: some View {
        VStack(spacing: 14) {
            Text(isReady ? "原生转译组件已就绪" : "正在核验原生转译组件")
                .font(.title2.weight(.bold))
            Text(isReady
                 ? "Wine 核心引擎、DXMT 与 DXVK 已完成校验，现在可以安装 Steam 或任意 Windows 游戏。"
                 : "正在确认可执行文件权限与图形后端清单…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            if installing {
                ProgressView()
                    .progressViewStyle(.circular)
                    .frame(width: 64, height: 64)
            } else if isReady {
                Image(systemName: "checkmark.circle.fill")
                    .resizable()
                    .frame(width: 64, height: 64)
                    .foregroundStyle(.green)
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .resizable()
                    .frame(width: 64, height: 64)
                    .foregroundStyle(.orange)
            }
            Spacer()
            if !installing {
                Button(isReady ? "完成" : "返回重试") {
                    if isReady {
                        showSetup = false
                    } else if !path.isEmpty {
                        path.removeLast()
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(width: 440, height: 240)
        .onAppear {
            Task.detached {
                let installed = WhiskyWineInstaller.isWhiskyWineInstalled()
                    && FileManager.default.isExecutableFile(
                        atPath: WhiskyWineInstaller.binFolder.appending(path: "wine64").path(percentEncoded: false)
                    )
                await MainActor.run {
                    installing = false
                    isReady = installed
                }
                if installed {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    await proceed()
                }
            }
        }
    }

    @MainActor
    func proceed() {
        showSetup = false
    }
}
