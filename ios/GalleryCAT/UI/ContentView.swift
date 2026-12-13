// ContentView.swift
// 职责：主界面 —— 接收模式/PIN、发现设备与配对、同步进度、内容索引进度、最近日志与权限引导。

import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    private var receiveBinding: Binding<Bool> {
        return Binding(
            get: { model.receiveEnabled },
            set: { newValue in model.setReceiveEnabled(newValue) }
        )
    }

    private var clampedProgress: Double {
        return min(max(model.overallProgress, 0.0), 1.0)
    }

    private var clampedIndexProgress: Double {
        return min(max(model.indexProgress, 0.0), 1.0)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    header
                    if model.transferActive {
                        foregroundWarning
                    }
                    permissionSection
                    receiveCard
                    devicesCard
                    transferCard
                    indexCard
                    logsCard
                    footer
                }
                .padding(16)
            }
            .background(Color(uiColor: UIColor.systemGroupedBackground))
            .navigationTitle("GalleryCAT")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    PhaseBadge(phase: model.syncPhase)
                }
            }
            .sheet(item: $model.pendingPeer) { peer in
                PinEntrySheet(
                    peerName: peer.name,
                    onCancel: { model.cancelPendingPeer() },
                    onConfirm: { enteredPin in model.startSync(peer: peer, enteredPin: enteredPin) }
                )
            }
            .alert(
                "提示",
                isPresented: Binding(
                    get: { model.errorMessage != nil },
                    set: { presented in
                        if !presented { model.errorMessage = nil }
                    }
                )
            ) {
                Button("知道了", role: .cancel) {
                    model.errorMessage = nil
                }
            } message: {
                Text(model.errorMessage ?? "")
            }
        }
        .onAppear {
            model.start()
        }
        .onChange(of: scenePhase) { newPhase in
            model.handleScenePhase(newPhase)
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.blue, Color.indigo],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 58, height: 58)
                Text("GC")
                    .font(.system(size: 22, weight: .heavy, design: .rounded))
                    .foregroundColor(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("GalleryCAT")
                    .font(.title2.bold())
                Text("本机：\(model.localName)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("协议 v\(Proto.version) · 端口 \(Proto.port) · 内容指纹")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var foregroundWarning: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundColor(.orange)
            Text("传输进行中：请保持本页在前台。锁屏或切到后台会暂停传输，回到前台后会自动续传。")
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.orange.opacity(0.14))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 权限

    @ViewBuilder
    private var permissionSection: some View {
        if let message = model.permissionMessage {
            PermissionBanner(
                message: message,
                buttonTitle: "打开系统设置",
                action: { model.openSystemSettings() }
            )
        }
        if let startupError = model.startupError {
            PermissionBanner(
                message: startupError,
                buttonTitle: "打开系统设置",
                action: { model.openSystemSettings() }
            )
        }
    }

    // MARK: - 接收模式

    private var receiveCard: some View {
        CardSection(
            title: "接收模式",
            subtitle: model.receiveEnabled ? "已开启" : "已关闭"
        ) {
            Toggle(isOn: receiveBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("允许附近的设备发送照片到本机")
                        .font(.subheadline)
                    Text("接收端需要“添加到相册”权限，收到的内容会按指纹去重。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .tint(.accentColor)

            if !model.isBaselineCompleted {
                Text("接收模式需要先完成基线索引，否则对端已有的照片会被重复接收。点上方开关可立即建立。")
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if model.receiveEnabled {
                VStack(spacing: 4) {
                    Text("本机 PIN")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(model.pin)
                        .font(.system(size: 38, weight: .bold, design: .monospaced))
                        .tracking(6)
                        .foregroundColor(.primary)
                    Text("在另一台手机上选择本机后输入此 PIN")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)

                HStack {
                    Button("重新生成 PIN") {
                        model.regeneratePin()
                    }
                    .font(.footnote)
                    .buttonStyle(.bordered)

                    Spacer()

                    Text(model.receiveStatusText)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }

            if !model.listenerStatusText.isEmpty && model.receiveEnabled {
                Text(model.listenerStatusText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .alert("需要先建立基线索引", isPresented: $model.baselineRequiredAlert) {
            Button("立即建立") {
                model.startBaselineIndex()
            }
            Button("取消", role: .cancel) {
                model.baselineRequiredAlert = false
            }
        } message: {
            Text("否则对端已有的照片会被重复接收；首次扫描需要几分钟，可中断续跑。")
        }
    }

    // MARK: - 设备列表

    private var devicesCard: some View {
        CardSection(
            title: "发现的设备",
            subtitle: "\(model.peers.count) 台"
        ) {
            if model.peers.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在搜索同一局域网下的 GalleryCAT…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer(minLength: 0)
                }
            } else {
                ForEach(model.peers) { peer in
                    DeviceRow(peer: peer) {
                        model.promptSync(peer: peer)
                    }
                }
            }

            Text("提示：两台设备不仅要连“同一个 Wi-Fi”，还必须在**同一网段**（例如都在 192.168.1.x）。一些路由器会把 2.4G 与 5G 分到不同网段，或者开启了 AP 隔离，此时互相发现不到；都允许“本地网络”权限后再试。发起同步的一方输入对方显示的 PIN。")
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 传输进度

    private var transferCard: some View {
        CardSection(
            title: "传输进度",
            subtitle: model.syncPeerName
        ) {
            HStack(alignment: .top) {
                PhaseBadge(phase: model.syncPhase)
                Spacer(minLength: 8)
                Text(model.syncDetail)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(3)
            }

            ProgressView(value: clampedProgress)
                .progressViewStyle(.linear)
                .tint(.accentColor)

            MetricRow(label: "文件", value: model.filesText.isEmpty ? "—" : model.filesText)
            MetricRow(label: "数据", value: model.bytesText.isEmpty ? "—" : model.bytesText)
            MetricRow(label: "速度", value: model.speedText)
            MetricRow(label: "当前文件", value: model.currentFile)

            if model.receivedCount > 0 {
                MetricRow(
                    label: "已接收",
                    value: "\(model.receivedCount) 个 · \(AppModel.formatBytes(model.receivedBytes))"
                )
            }

            if model.transferActive || model.syncPhase == .syncing || model.syncPhase == .connecting {
                Button(role: .destructive) {
                    model.stopSync()
                } label: {
                    Text("停止同步")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    // MARK: - 索引

    private var indexCard: some View {
        CardSection(
            title: "内容索引",
            subtitle: model.indexText
        ) {
            ProgressView(value: clampedIndexProgress)
                .progressViewStyle(.linear)
                .tint(.green)

            if let current = model.indexCurrentFile {
                Text("当前：\(current)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let icloud = model.icloudStatusText {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(icloud)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
            }

            HStack {
                Button("重新扫描照片库") {
                    model.rescanLibrary()
                }
                .font(.footnote)
                .buttonStyle(.bordered)

                Spacer()

                SelfTestBadge(passed: model.selfTestPassed)
            }

            Text("索引会为每张照片计算 CRC-32 / CRC-32C / 长度组成的 16 字节指纹，这是“是否已传过”的唯一依据。首次索引需要读取全部原图（含 iCloud 下载）。")
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("索引未完成前发起同步，接收端可能无法识别部分已在相册中的照片，从而产生重复副本。建议等索引完成后再同步。")
                .font(.caption2)
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 日志

    private var logsCard: some View {
        CardSection(title: "最近日志") {
            if model.logs.isEmpty {
                Text("暂无日志")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ForEach(Array(model.logs.prefix(8))) { entry in
                    LogRow(entry: entry)
                }
                Button("清空日志") {
                    model.clearLogs()
                }
                .font(.caption)
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - 页脚

    private var footer: some View {
        VStack(spacing: 4) {
            Text("照片只会在两台设备之间通过局域网传输，不经过任何服务器。")
                .font(.caption2)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Text("同一内容只保存一次 · 断点续传 · PIN 认证 + AES-256-GCM")
                .font(.caption2)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.bottom, 8)
    }
}
