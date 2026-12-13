// Discovery.swift
// 职责：基于 Network.framework 的 mDNS 发现与监听 —— NWBrowser 找设备、NWListener 监听 47321、
//       用 Bonjour 服务类型 `_gcat._tcp` 广播 id/name/v=1 的 TXT 记录。
//        所有 Network 回调都在内部串行队列上执行。

import Foundation
import Network

struct DiscoveredPeer: Identifiable, Equatable {
    let id: String
    let name: String
    let endpoint: NWEndpoint

    static func == (lhs: DiscoveredPeer, rhs: DiscoveredPeer) -> Bool {
        return lhs.id == rhs.id && lhs.name == rhs.name
    }
}

final class Discovery {
    /// 发现列表变化（可能在后台队列回调）。
    var onPeersChanged: (([DiscoveredPeer]) -> Void)?
    /// 有新入站连接（未 start，由 Session 负责 start）。
    var onIncomingConnection: ((NWConnection) -> Void)?
    /// 监听状态的人类可读描述，用于 UI 提示本地网络权限。
    var onListenerState: ((String) -> Void)?
    var onLog: ((String) -> Void)?

    private let queue = DispatchQueue(label: "com.gallerycat.discovery")
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var peers: [String: DiscoveredPeer] = [:]
    private var localIdHex: String = ""
    private var localName: String = ""
    private var listening = false

    // MARK: - 对外接口

    func startBrowsing() {
        queue.async {
            self.startBrowsingOnQueue()
        }
    }

    func stopBrowsing() {
        queue.async {
            self.browser?.cancel()
            self.browser = nil
            self.peers.removeAll()
            self.onPeersChanged?([])
        }
    }

    func startListener(localId: Data, name: String) {
        queue.async {
            self.startListenerOnQueue(localId: localId, name: name)
        }
    }

    func stopListener() {
        queue.async {
            self.stopListenerOnQueue()
        }
    }

    func shutdown() {
        queue.async {
            self.browser?.cancel()
            self.browser = nil
            self.stopListenerOnQueue()
            self.peers.removeAll()
            self.onPeersChanged?([])
        }
    }

    func makeConnection(to peer: DiscoveredPeer) -> NWConnection {
        let parameters = Discovery.makeParameters()
        return NWConnection(to: peer.endpoint, using: parameters)
    }

    func isListening() -> Bool {
        return queue.sync { self.listening }
    }

    // MARK: - 参数

    static func makeParameters() -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = 10
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 30
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.includePeerToPeer = true
        return parameters
    }

    // MARK: - 监听

    private func startListenerOnQueue(localId: Data, name: String) {
        stopListenerOnQueue()
        localIdHex = Proto.hex(localId)
        localName = name

        let parameters = Discovery.makeParameters()
        parameters.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: Proto.port) else {
            onListenerState?("端口号不合法")
            return
        }

        do {
            let listener = try NWListener(using: parameters, on: port)
            let serviceName = Discovery.serviceName(from: name)
            let txt = Discovery.makeTXTRecord(idHex: localIdHex, name: Discovery.truncatedUTF8(name, maxBytes: 100))
            listener.service = NWListener.Service(
                name: serviceName,
                type: Proto.serviceType,
                domain: nil,
                txtRecord: txt
            )
            listener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    self.onListenerState?("正在接收：端口 \(Proto.port)")
                    self.onLog?("接收端口 \(Proto.port) 已就绪，可被附近的 GalleryCAT 发现")
                case .waiting(let error):
                    self.onListenerState?("监听等待中：\(error.localizedDescription)")
                    self.onLog?("监听等待中：\(error.localizedDescription)（请检查本地网络权限）")
                case .failed(let error):
                    self.listening = false
                    self.onListenerState?("监听失败：\(error.localizedDescription)")
                    self.onLog?("监听失败：\(error.localizedDescription)")
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self = self else {
                    connection.cancel()
                    return
                }
                self.onIncomingConnection?(connection)
            }
            listener.start(queue: queue)
            self.listener = listener
            self.listening = true
        } catch {
            self.listening = false
            onListenerState?("无法监听端口 \(Proto.port)：\(error.localizedDescription)")
            onLog?("无法监听端口 \(Proto.port)：\(error.localizedDescription)")
        }
    }

    private func stopListenerOnQueue() {
        listener?.cancel()
        listener = nil
        listening = false
    }

    // MARK: - 浏览

    private func startBrowsingOnQueue() {
        guard browser == nil else { return }
        let parameters = Discovery.makeParameters()
        let browser = NWBrowser(for: .bonjour(type: Proto.serviceType, domain: nil), using: parameters)
        browser.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .failed(let error):
                self.onLog?("设备发现失败：\(error.localizedDescription)")
            case .waiting(let error):
                self.onLog?("设备发现等待中：\(error.localizedDescription)")
            default:
                break
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self = self else { return }
            self.applyBrowseResults(results)
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    private func applyBrowseResults(_ results: Set<NWBrowser.Result>) {
        var updated: [String: DiscoveredPeer] = [:]
        for result in results {
            guard case let .bonjour(txtRecord) = result.metadata else { continue }
            guard let idHex = txtRecord["id"], idHex.count == Proto.deviceIdLength * 2 else { continue }
            if idHex == localIdHex { continue }
            let name = txtRecord["name"] ?? "未知设备"
            updated[idHex] = DiscoveredPeer(id: idHex, name: name, endpoint: result.endpoint)
        }
        let sorted = Array(updated.values).sorted { lhs, rhs in
            return lhs.name.localizedCompare(rhs.name) == .orderedAscending
        }
        peers = updated
        onPeersChanged?(sorted)
    }

    // MARK: - TXT / 名称

    static func makeTXTRecord(idHex: String, name: String) -> Data {
        var data = Data()
        let entries: [String] = ["id=" + idHex, "name=" + name, "v=1"]
        for entry in entries {
            var bytes = Data(entry.utf8)
            if bytes.count > 255 {
                bytes = Data(bytes.prefix(255))
            }
            data.append(UInt8(bytes.count))
            data.append(bytes)
        }
        return data
    }

    static func serviceName(from raw: String) -> String {
        var name = Proto.sanitizeDeviceName(raw)
        while name.utf8.count > 60 && !name.isEmpty {
            name.removeLast()
        }
        return name.isEmpty ? "GalleryCAT" : name
    }

    static func truncatedUTF8(_ raw: String, maxBytes: Int) -> String {
        var text = raw
        while text.utf8.count > maxBytes && !text.isEmpty {
            text.removeLast()
        }
        return text
    }
}
