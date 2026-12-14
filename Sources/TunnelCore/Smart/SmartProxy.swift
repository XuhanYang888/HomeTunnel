import Foundation
import Network

/// All listener, session and cache mutations run on one serial queue.
final class SmartProxy: @unchecked Sendable {
    private let queue = DispatchQueue(label: "HomeTunnel.HTTPS")
    private let listener: NWListener
    private let relay: NWEndpoint
    private let direct: (String) -> NWEndpoint
    private let stagger: Double
    private var sessions: [UUID: WebSession] = [:]
    private var cache = SmartCache()
    private var network = UUID()
    private var count = 0
    private var listening = false
    private var pending: CheckedContinuation<UInt16, Error>?

    init(socket: String, stagger: Double = 0.8,
         direct: @escaping (String) -> NWEndpoint = { .hostPort(host: NWEndpoint.Host($0), port: .https) }) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.acceptLocalOnly = true
        listener = try NWListener(using: parameters)
        relay = .unix(path: socket)
        self.direct = direct
        self.stagger = stagger
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                pending = continuation
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        guard let port = self.listener.port else { self.close(); return }
                        self.listening = true
                        self.pending?.resume(returning: port.rawValue)
                        self.pending = nil
                    case .cancelled, .failed: self.close()
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] client in
                    guard let self, self.listening, self.sessions.count < 256 else { client.cancel(); return }
                    self.accept(client)
                }
                listener.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                    if self?.pending != nil { self?.close() }
                }
            }
        }
    }

    var status: (listening: Bool, count: Int) { queue.sync { (listening, count) } }

    func clearCache() {
        queue.sync {
            cache = SmartCache()
            network = UUID()
        }
    }
    func stop() { queue.sync { close() } }

    private func close() {
        listening = false
        pending?.resume(throwing: TunnelError.message("Couldn’t open the local HTTPS proxy."))
        pending = nil
        listener.stateUpdateHandler = nil
        listener.cancel()
        for session in Array(sessions.values) { session.end() }
    }

    private func accept(_ client: NWConnection) {
        let id = UUID()
        let session = WebSession(client: client, relay: relay, direct: direct, stagger: stagger, queue: queue)
        sessions[id] = session
        session.prefersHome = { [weak self] in self?.cache.prefersHome($0) == true }
        let generation = network
        session.didReceiveServerHello = { [weak self] host, home, failed in
            guard let self else { return }
            if home { self.count += 1 }
            guard self.network == generation else { return }
            if home { self.cache.remember(host, directFailed: failed) }
            else { self.cache.forget(host) }
        }
        session.didEnd = { [weak self] in self?.sessions[id] = nil }
        session.start()
    }
}

private final class WebSession: @unchecked Sendable {
    private let client: NWConnection
    private let relay: NWEndpoint
    private let direct: (String) -> NWEndpoint
    private let stagger: Double
    private let queue: DispatchQueue
    private var buffer = Data()
    private var target: WebTarget?
    private var local: NWConnection?
    private var home: NWConnection?
    private var directFailed = false
    private var homeFailed = false
    private var selected: NWConnection?
    private var acknowledged = false
    private var hello: Data?
    private var committed = false
    private var closed = false
    private var rejecting = false
    var prefersHome: ((String) -> Bool)?
    var didReceiveServerHello: ((String, Bool, Bool) -> Void)?
    var didEnd: (() -> Void)?

    init(client: NWConnection, relay: NWEndpoint, direct: @escaping (String) -> NWEndpoint,
         stagger: Double, queue: DispatchQueue) {
        self.client = client
        self.relay = relay
        self.direct = direct
        self.stagger = stagger
        self.queue = queue
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.end() }
        }
        client.start(queue: queue)
        readHeader()
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            if self?.target == nil { self?.end() }
        }
    }

    func end() {
        guard !closed else { return }
        closed = true
        client.cancel()
        local?.cancel()
        home?.cancel()
        didEnd?()
    }

    private func reject(_ code: String) {
        guard !closed, !rejecting, selected == nil else { return }
        if acknowledged { end(); return }
        rejecting = true
        let response = Data("HTTP/1.1 \(code)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8)
        client.send(content: response, completion: .contentProcessed { [weak self] _ in self?.end() })
    }

    private func readHeader() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] bytes, _, done, error in
            guard let self, !self.closed else { return }
            guard let bytes, !done, error == nil else { self.end(); return }
            self.buffer.append(bytes)
            guard let boundary = self.buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if self.buffer.count >= 16_384 { self.reject("431 Header Too Large") }
                else { self.readHeader() }
                return
            }
            guard let target = WebTarget(self.buffer.prefix(upTo: boundary.upperBound)) else {
                self.reject("403 Forbidden")
                return
            }
            self.buffer = Data(self.buffer[boundary.upperBound...])
            self.target = target
            let cached = target.canTryHome && self.prefersHome?(target.host) == true
            self.attempt(home: cached)
            self.queue.asyncAfter(deadline: .now() + self.stagger) { [weak self] in self?.attempt(home: !cached) }
            self.queue.asyncAfter(deadline: .now() + 12) { [weak self] in
                if self?.acknowledged == false { self?.reject("504 Gateway Timeout") }
            }
        }
    }

    private var choosing: Bool { !closed && !rejecting && selected == nil }

    private func attempt(home useHome: Bool) {
        guard choosing, let target, !(useHome ? homeFailed : directFailed) else { return }
        if useHome {
            guard target.canTryHome, home == nil else { return }
        } else if local != nil { return }
        let params = NWParameters.tcp
        params.preferNoProxies = true
        let connection = NWConnection(to: useHome ? relay : direct(target.host), using: params)
        if useHome { home = connection } else { local = connection }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.choosing,
                  connection === (useHome ? self.home : self.local) else { return }
            switch state {
            case .ready:
                if useHome { self.requestHome(connection, target.host) }
                else { self.select(connection, home: false) }
            case .waiting, .failed: self.failed(home: useHome)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + (useHome ? 9 : 6)) { [weak self, weak connection] in
            guard let self, let connection, connection === (useHome ? self.home : self.local) else { return }
            self.failed(home: useHome)
        }
    }

    private func requestHome(_ connection: NWConnection, _ host: String) {
        connection.send(content: Data((host + "\n").utf8), completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let connection, self.home === connection else { return }
            if error != nil { self.failed(home: true) }
        })
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak connection] data, _, _, error in
            guard let self, let connection, self.home === connection else { return }
            if data == Data([43]) && error == nil { self.select(connection, home: true) }
            else { self.failed(home: true) }
        }
    }

    private func failed(home useHome: Bool) {
        guard choosing, !(useHome ? homeFailed : directFailed) else { return }
        if useHome { homeFailed = true; home?.cancel() }
        else { directFailed = true; local?.cancel() }
        if directFailed && (homeFailed || target?.canTryHome != true) { reject("502 Bad Gateway") }
        else { attempt(home: !useHome) }
    }

    // TCP readiness is provisional. Some paths reset on the first TLS
    // packet, after the browser has already received CONNECT 200.
    private func select(_ winner: NWConnection, home useHome: Bool) {
        guard choosing, !(useHome ? homeFailed : directFailed) else { return }
        selected = winner
        if useHome { local?.cancel(); local = nil }
        else { home?.cancel(); home = nil }
        if acknowledged {
            offerHello(winner)
            return
        }
        acknowledged = true
        client.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8),
                    completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            guard error == nil else { self.end(); return }
            self.readOpening(winner)
        })
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in
            if let self, !self.committed, self.hello == nil { self.end() }
        }
    }

    private func readOpening(_ winner: NWConnection) {
        guard !closed else { return }
        switch TLSOpening.inspect(buffer) {
        case .incomplete:
            guard buffer.count < TLSOpening.limit else { end(); return }
            client.receive(minimumIncompleteLength: 1, maximumLength: TLSOpening.limit - buffer.count) {
                [weak self] bytes, _, done, error in
                guard let self, !self.closed else { return }
                guard let bytes, !done, error == nil else { self.end(); return }
                self.buffer.append(bytes)
                self.readOpening(winner)
            }
        case .passthrough:
            // Unknown protocols and ambiguous message boundaries get one path.
            commit(winner)
        case .clientHello(let length):
            hello = Data(buffer.prefix(length))
            buffer = Data(buffer.dropFirst(length))
            offerHello(winner)
        }
    }

    private func offerHello(_ connection: NWConnection) {
        guard let hello, !closed, !committed else { return }
        connection.send(content: hello, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.openingFailed(connection) }
        })
        connection.receive(minimumIncompleteLength: 6, maximumLength: 65_536) {
            [weak self] bytes, _, done, error in
            guard let self, !self.closed, !self.committed, self.selected === connection else { return }
            guard let bytes, !bytes.isEmpty else { self.openingFailed(connection); return }
            // Even an alert commits this path. Pass it to the browser unchanged.
            self.committed = true
            self.hello = nil
            self.client.send(content: bytes, completion: .contentProcessed { [weak self] sendError in
                guard let self, !self.closed else { return }
                guard !done, error == nil, sendError == nil else { self.end(); return }
                if let target = self.target, TLSOpening.startsServerHello(bytes) {
                    self.didReceiveServerHello?(target.host, connection === self.home, self.directFailed)
                }
                self.commit(connection)
            })
        }
        queue.asyncAfter(deadline: .now() + 4) { [weak self, weak connection] in
            if let connection { self?.openingFailed(connection) }
        }
    }

    private func openingFailed(_ connection: NWConnection) {
        guard !closed, !committed, selected === connection else { return }
        selected = nil
        failed(home: connection === home)
    }

    private func commit(_ winner: NWConnection) {
        committed = true
        pipe(winner, client)
        if buffer.isEmpty { pipe(client, winner) }
        else {
            // Flush any bytes coalesced with ClientHello to this path only.
            winner.send(content: buffer, completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else { self?.end(); return }
                self.pipe(self.client, winner)
            })
            buffer = Data()
        }
    }

    private func pipe(_ from: NWConnection, _ to: NWConnection) {
        guard !closed else { return }
        from.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self, !self.closed else { return }
            guard let data, !data.isEmpty, error == nil else { self.end(); return }
            to.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if done || error != nil { self.end() }
                else { self.pipe(from, to) }
            })
        }
    }
}
