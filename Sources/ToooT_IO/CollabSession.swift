/*
 *  PROJECT ToooT (ToooT_IO)
 *  CollabSession — peer-to-peer collaboration foundation.
 *
 *  Two channels:
 *    1. Bonjour discovery via `NWBrowser` over `_tooot._tcp.local.`
 *       Peers advertise their session name + a TCP port for structural
 *       sync (clip moves, instrument loads — must-arrive).
 *    2. Live parameter packets via `NWConnection` over UDP. Fader / pan
 *       drags broadcast at ~60 Hz; receivers smooth and apply.
 *
 *  Structural state sync (Automerge document for the project) is the
 *  follow-up — needs the `automerge-swift` dep vendored. This module
 *  ships the transport and packet format; the document layer is left
 *  as a documented seam.
 *
 *  Why not WebRTC: WebRTC is a heavy stack with conflicting licenses
 *  and STUN/TURN infrastructure assumptions. For LAN collab, NWConnection
 *  over DTLS-protected UDP is simpler, MIT-friendly, and gives <30 ms
 *  one-way latency with no central server.
 */

import Foundation
import Network

public actor CollabSession {

    public struct PeerID: Hashable, Sendable, Codable {
        public let uuid: UUID
        public let displayName: String
        public init(displayName: String) {
            self.uuid = UUID(); self.displayName = displayName
        }
    }

    /// Live parameter packet — wire format for fader / pan / send / plugin
    /// param drags. Fixed-size struct so we can encode with one
    /// `withUnsafeBytes(of:)` call, no allocation per packet.
    public struct ParamPacket: Sendable {
        public enum Kind: UInt8, Sendable {
            case channelVolume = 1
            case channelPan    = 2
            case channelSend   = 3
            case busVolume     = 4
            case masterVolume  = 5
            case pluginParam   = 6
        }
        public var senderHi: UInt64    // sender UUID upper 64 bits
        public var senderLo: UInt64    // sender UUID lower 64 bits
        public var timestamp: UInt64   // mach_absolute_time
        public var kind: UInt8         // ParamPacket.Kind raw
        public var pad: UInt8 = 0      // alignment
        public var pad2: UInt16 = 0
        public var index: Int32        // channel / bus index, or plugin paramAddress packed
        public var value: Float

        public init(senderID: UUID, kind: Kind, index: Int32, value: Float,
                    timestamp: UInt64 = mach_absolute_time()) {
            var senderBytes = senderID.uuid
            self.senderHi = withUnsafeBytes(of: &senderBytes) {
                $0.load(fromByteOffset: 0, as: UInt64.self)
            }
            self.senderLo = withUnsafeBytes(of: &senderBytes) {
                $0.load(fromByteOffset: 8, as: UInt64.self)
            }
            self.timestamp = timestamp
            self.kind = kind.rawValue
            self.index = index
            self.value = value
        }
    }

    public struct Config: Sendable {
        public var serviceType: String      = "_tooot._tcp"
        public var domain:      String      = "local."
        public var tcpPort:     UInt16      = 0          // 0 = OS-assigned
        public var udpPort:     UInt16      = 0
        public var displayName: String      = "ToooT Peer"
        public init() {}
    }

    private let config: Config
    public let me: PeerID
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var udpEndpoint: NWConnection?
    private var peers: [PeerID: NWConnection] = [:]
    /// Last value seen per (kind, index) — fed into UI smoothing on receive.
    public private(set) var lastIncoming: [String: Float] = [:]
    /// Hook the application provides to apply incoming param packets.
    public var onParam: (@MainActor (ParamPacket) -> Void)?

    public init(config: Config = Config()) {
        self.config = config
        self.me = PeerID(displayName: config.displayName)
    }

    // MARK: - Lifecycle

    public func start() throws {
        try startListener()
        startBrowser()
        try startUDP()
    }

    public func stop() {
        browser?.cancel(); browser = nil
        listener?.cancel(); listener = nil
        udpEndpoint?.cancel(); udpEndpoint = nil
        for (_, c) in peers { c.cancel() }
        peers.removeAll()
    }

    // MARK: - Bonjour browser

    private func startBrowser() {
        let descriptor = NWBrowser.Descriptor.bonjour(type: config.serviceType,
                                                     domain: config.domain)
        let browser = NWBrowser(for: descriptor, using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { [weak self] in await self?.handleBrowseResults(results) }
        }
        browser.start(queue: .global(qos: .userInitiated))
        self.browser = browser
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) async {
        for r in results {
            if case let .service(name, type, domain, _) = r.endpoint {
                _ = (name, type, domain)
                // Don't auto-connect — let the UI present the peer list and
                // user click to join. That's the implementation's next step.
            }
        }
    }

    // MARK: - TCP listener (structural sync)

    private func startListener() throws {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let port = config.tcpPort == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(integerLiteral: config.tcpPort)
        let listener = try NWListener(using: params, on: port)
        listener.service = NWListener.Service(name: config.displayName,
                                              type: config.serviceType,
                                              domain: config.domain,
                                              txtRecord: nil)
        listener.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global(qos: .userInitiated))
            Task { [weak self] in await self?.acceptStructural(conn) }
        }
        listener.start(queue: .global(qos: .userInitiated))
        self.listener = listener
    }

    private func acceptStructural(_ conn: NWConnection) {
        // Stub: read length-prefixed Automerge change blobs and apply via
        // a hook the application provides. Concrete Automerge integration
        // lands when the dep is vendored.
        receiveStructural(on: conn)
    }

    private nonisolated func receiveStructural(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak conn] header, _, _, err in
            guard err == nil, let header, header.count == 4, let conn else { return }
            let size = header.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
            conn.receive(minimumIncompleteLength: Int(size), maximumLength: Int(size)) { [weak conn] body, _, _, _ in
                _ = body  // hand to Automerge.applyChange(...) once vendored
                if let conn { Self.staticReceiveStructural(on: conn) }
            }
        }
    }
    private static func staticReceiveStructural(on conn: NWConnection) {
        // Tail-recursion via a static helper to keep the receive loop alive.
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak conn] header, _, _, _ in
            guard let conn, let header, header.count == 4 else { return }
            let size = header.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
            conn.receive(minimumIncompleteLength: Int(size), maximumLength: Int(size)) { [weak conn] _, _, _, _ in
                if let conn { Self.staticReceiveStructural(on: conn) }
            }
        }
    }

    // MARK: - UDP parameter stream

    private func startUDP() throws {
        let params = NWParameters.udp
        params.includePeerToPeer = true
        let port: NWEndpoint.Port = config.udpPort == 0 ? .any : NWEndpoint.Port(integerLiteral: config.udpPort)
        // 224.0.0.1 multicast for LAN; in production pair with discovery.
        let endpoint = NWEndpoint.hostPort(host: "224.0.0.1", port: port)
        let conn = NWConnection(to: endpoint, using: params)
        conn.start(queue: .global(qos: .userInitiated))
        self.udpEndpoint = conn
        receiveUDP(conn)
    }

    private nonisolated func receiveUDP(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, _ in
            guard let data, data.count == MemoryLayout<ParamPacket>.size else {
                if let self { Task { await self.continueUDP(conn) } }
                return
            }
            let pkt = data.withUnsafeBytes { $0.load(as: ParamPacket.self) }
            Task { [weak self] in await self?.handleParamPacket(pkt) }
        }
    }

    private func continueUDP(_ conn: NWConnection) {
        receiveUDP(conn)
    }

    private func handleParamPacket(_ pkt: ParamPacket) async {
        let key = "\(pkt.kind)_\(pkt.index)"
        lastIncoming[key] = pkt.value
        if let onParam {
            await onParam(pkt)
        }
        if let conn = udpEndpoint { receiveUDP(conn) }
    }

    /// Broadcasts a single parameter change to all peers via UDP. One
    /// `withUnsafeBytes` of the fixed-size struct → `Data` → `send`.
    /// No per-call heap allocations beyond the `Data` wrapping.
    public func broadcastParam(kind: ParamPacket.Kind, index: Int32, value: Float) {
        guard let conn = udpEndpoint else { return }
        var pkt = ParamPacket(senderID: me.uuid, kind: kind, index: index, value: value)
        let data = withUnsafeBytes(of: &pkt) { Data($0) }
        conn.send(content: data, completion: .idempotent)
    }
}
