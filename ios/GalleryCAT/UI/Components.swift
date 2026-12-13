// Components.swift
// 职责：可复用的 SwiftUI 小组件 —— 卡片容器、状态徽章、设备行、权限提示、PIN 输入弹窗、日志行。

import SwiftUI

// MARK: - 卡片容器

struct CardSection<Content: View>: View {
    let title: String
    let subtitle: String?
    let content: Content

    init(title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.headline)
                Spacer(minLength: 8)
                if let subtitle = subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - 状态徽章

struct PhaseBadge: View {
    let phase: SyncPhase

    private var text: String {
        switch phase {
        case .idle: return "空闲"
        case .connecting: return "连接中"
        case .syncing: return "同步中"
        case .waitingRetry: return "重连中"
        case .paused: return "已暂停"
        case .completed: return "已完成"
        case .failed: return "失败"
        }
    }

    private var color: Color {
        switch phase {
        case .idle: return .gray
        case .connecting, .waitingRetry: return .orange
        case .syncing: return .blue
        case .paused: return .orange
        case .completed: return .green
        case .failed: return .red
        }
    }

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(color)
            .clipShape(Capsule())
    }
}

// MARK: - 指标行

struct MetricRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.subheadline.monospacedDigit())
                .foregroundColor(.primary)
                .multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - 设备行

struct DeviceRow: View {
    let peer: DiscoveredPeer
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.15))
                    .frame(width: 40, height: 40)
                Image(systemName: "iphone")
                    .foregroundColor(.accentColor)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.name)
                    .font(.subheadline.weight(.medium))
                Text(String(peer.id.prefix(8)) + "…")
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button(action: action) {
                Text("同步")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 权限提示

struct PermissionBanner: View {
    let message: String
    let buttonTitle: String
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 8) {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(buttonTitle, action: action)
                    .font(.footnote.weight(.semibold))
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - 日志行

struct LogRow: View {
    let entry: LogEntry

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(LogRow.formatter.string(from: entry.time))
                .font(.caption2.monospacedDigit())
                .foregroundColor(.secondary)
            Text(entry.message)
                .font(.caption)
                .foregroundColor(entry.isError ? .red : .primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

// MARK: - PIN 输入弹窗

struct PinEntrySheet: View {
    let peerName: String
    let onCancel: () -> Void
    let onConfirm: (String) -> Void

    @State private var pin: String = ""
    @FocusState private var pinFieldFocused: Bool

    init(peerName: String, onCancel: @escaping () -> Void, onConfirm: @escaping (String) -> Void) {
        self.peerName = peerName
        self.onCancel = onCancel
        self.onConfirm = onConfirm
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 18) {
                VStack(spacing: 6) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 40))
                        .foregroundColor(.accentColor)
                    Text("输入 \(peerName) 上显示的 6 位 PIN")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                }
                .padding(.top, 24)

                TextField("000000", text: $pin)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .padding(.vertical, 12)
                    .background(Color(uiColor: UIColor.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .focused($pinFieldFocused)
                    .onChange(of: pin) { newValue in
                        let digits = newValue.filter { $0.isNumber }
                        let limited = String(digits.prefix(6))
                        if limited != newValue {
                            pin = limited
                        }
                    }

                Text("PIN 只在局域网内用于本次连接，不会上传到任何服务器。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                Spacer()
            }
            .padding(.horizontal, 24)
            .navigationTitle("配对")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onCancel() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("开始同步") { onConfirm(pin) }
                        .disabled(pin.count != 6)
                }
            }
        }
        .onAppear {
            pinFieldFocused = true
        }
    }
}

// MARK: - 自检徽章

struct SelfTestBadge: View {
    let passed: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: passed ? "checkmark.seal.fill" : "xmark.seal.fill")
                .foregroundColor(passed ? .green : .red)
            Text(passed ? "内容指纹自检通过" : "内容指纹自检失败")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}
