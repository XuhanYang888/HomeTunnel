import Foundation
import Network

/// All listener, session and cache mutations run on one serial queue.
final class SmartProxy: @unchecked Sendable {
    private let queue = DispatchQueue(label: "HomeTunnel.HTTPS")
    private let listener: NWListener
    private let user: uid_t
    private var probe: NWConnection?
    private var awaitingOwner: [NWConnection] = []
    private var checking: [NWConnection] = []
    private let relay: NWEndpoint
    private let direct: (String) -> NWEndpoint
    private let stagger: Double
    private let idleTimeout: TimeInterval
    private let domainReader: () -> LocalDomains
    private var domains: LocalDomains
    private let testHost: String?
    private var sessions: [UUID: WebSession] = [:]
    private var cache = SmartCache()
    private var network = UUID()
    private var count = 0
    private var listening = false
    private var pending: CheckedContinuation<UInt16, Error>?

    init(socket: String, testHost: String? = nil, user: uid_t = geteuid(), stagger: Double = 0.8, idleTimeout: TimeInterval = 600,
         domainReader: @escaping () -> LocalDomains = LocalDomains.current,
         direct: @escaping (String) -> NWEndpoint = { .hostPort(host: NWEndpoint.Host($0), port: .https) }) throws {
        self.testHost = testHost
        self.user = user
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.acceptLocalOnly = true
        listener = try NWListener(using: parameters)
        relay = .unix(path: socket)
        self.direct = direct
        self.stagger = stagger
        self.idleTimeout = idleTimeout
        self.domainReader = domainReader
        domains = domainReader()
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
                        self.verifyOwnerCheck(port)
                    case .cancelled, .failed: self.close()
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] client in
                    guard let self, self.listening || self.probe != nil,
                          self.sessions.count + self.awaitingOwner.count + self.checking.count < 256
                    else { client.cancel(); return }
                    self.awaitingOwner.append(client)
                    self.checkOwners()
                }
                listener.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                    if self?.pending != nil { self?.close() }
                }
            }
        }
    }

    // One bounded lookup at a time. Connections accepted during a lookup
    // need their own fresh snapshot. Never block the forwarding queue.
    private func checkOwners() {
        guard checking.isEmpty, !awaitingOwner.isEmpty, let port = listener.port else { return }
        checking = awaitingOwner
        awaitingOwner.removeAll()
        DispatchQueue.global(qos: .userInitiated).async { [weak self, user] in
            let allowed = try? LoopbackOwner.clients(listener: port.rawValue, user: user)
            self?.queue.async { [weak self] in
                guard let self else { return }
                for client in self.checking {
                    if let source = LoopbackOwner.port(client.endpoint), allowed?.contains(source) == true {
                        self.accept(client)
                    } else {
                        client.cancel()
                    }
                }
                self.checking.removeAll()
                self.checkOwners()
            }
        }
    }

    // Before publishing a system proxy, prove that the owner check works on
    // this Mac. An invalid request exercises the listener without opening any
    // upstream connection. The normal startup deadline also bounds this probe.
    private func verifyOwnerCheck(_ port: NWEndpoint.Port) {
        guard pending != nil, probe == nil else { return }
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        let client = NWConnection(host: "127.0.0.1", port: port, using: parameters)
        probe = client
        client.start(queue: queue)
        client.send(content: Data("GET / HTTP/1.0\r\n\r\n".utf8), completion: .idempotent)
        let expected = Data("HTTP/1.1 403 ".utf8)
        client.receive(minimumIncompleteLength: expected.count, maximumLength: expected.count) {
            [weak self, weak client] bytes, _, _, _ in
            guard let self, let client, self.probe === client else { return }
            client.cancel()
            self.probe = nil
            guard bytes == expected else {
                self.pending?.resume(throwing: TunnelError.message("Can’t verify local proxy users on this Mac. Try Full Tunnel."))
                self.pending = nil
                self.close()
                return
            }
            self.listening = true
            self.pending?.resume(returning: port.rawValue)
            self.pending = nil
        }
    }

    var sessionCount: Int { queue.sync { sessions.count } }

    var status: (listening: Bool, count: Int) { queue.sync { (listening, count) } }

    func clearCache() {
        queue.sync {
            domains = domainReader()
            cache = SmartCache()
            network = UUID()
        }
    }
    func stop() { queue.sync { close() } }

    private func close() {
        listening = false
        for client in awaitingOwner + checking { client.cancel() }
        awaitingOwner.removeAll()
        checking.removeAll()
        probe?.cancel()
        probe = nil
        pending?.resume(throwing: TunnelError.message("Couldn’t open the local HTTPS proxy."))
        pending = nil
        listener.stateUpdateHandler = nil
        listener.cancel()
        for session in Array(sessions.values) { session.end() }
    }

    private func accept(_ client: NWConnection) {
        let id = UUID()
        let session = WebSession(client: client, relay: relay, direct: direct, stagger: stagger, queue: queue,
                                 idleTimeout: idleTimeout)
        session.testHost = testHost
        session.permitsHome = { [weak self] in self?.domains.permits($0) == true }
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
    var testHost: String?
    var permitsHome: ((String) -> Bool)?
    private let idleTimeout: TimeInterval
    private var lastActivity = DispatchTime.now()
    private var completedDirections = 0
    var prefersHome: ((String) -> Bool)?
    var didReceiveServerHello: ((String, Bool, Bool) -> Void)?
    var didEnd: (() -> Void)?

    init(client: NWConnection, relay: NWEndpoint, direct: @escaping (String) -> NWEndpoint,
         stagger: Double, queue: DispatchQueue, idleTimeout: TimeInterval) {
        self.idleTimeout = idleTimeout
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
            // A diagnostic listener serves one hostname and one path.
            // Never report direct fallback as a successful home check.
            if let testHost = self.testHost {
                guard target.host == testHost else { self.reject("403 Forbidden"); return }
                self.directFailed = true
                self.attempt(home: true)
                return
            }
            let cached = target.canTryHome && self.prefersHome?(target.host) == true
            self.attempt(home: cached)
            self.queue.asyncAfter(deadline: .now() + self.stagger) { [weak self] in self?.attempt(home: !cached) }
            // A shared home DNS repair can outlast the direct TCP attempt.
            self.queue.asyncAfter(deadline: .now() + 27) { [weak self] in
                if self?.acknowledged == false { self?.reject("504 Gateway Timeout") }
            }
        }
    }

    private var choosing: Bool { !closed && !rejecting && selected == nil }

    private func attempt(home useHome: Bool) {
        guard choosing, let target, !(useHome ? homeFailed : directFailed) else { return }
        if useHome {
            guard home == nil else { return }
            guard target.canTryHome, permitsHome?(target.host) == true else {
                if directFailed { reject("502 Bad Gateway") }
                else { self.attempt(home: false) }
                return
            }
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
        queue.asyncAfter(deadline: .now() + (useHome ? 24 : 6)) { [weak self, weak connection] in
            guard let self, let connection, connection === (useHome ? self.home : self.local) else { return }
            self.failed(home: useHome)
        }
    }

    private func requestHome(_ connection: NWConnection, _ host: String) {
        guard permitsHome?(host) == true else { failed(home: true); return }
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
            // The home relay only accepts recognizable TLS openings.
            // Preserve opaque direct traffic without retrying or replaying it.
            guard winner !== home else { end(); return }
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
        lastActivity = .now()
        checkIdle()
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

    private func checkIdle() {
        let deadline = lastActivity + idleTimeout
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, !self.closed else { return }
            if self.lastActivity + self.idleTimeout <= .now() { self.end() }
            else { self.checkIdle() }
        }
    }

    private func finishSending(to destination: NWConnection) {
        // Preserve the reverse direction until it has drained as well.
        destination.send(content: nil, contentContext: .finalMessage, isComplete: true,
                         completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            self.completedDirections += 1
            if error != nil || self.completedDirections == 2 { self.end() }
        })
    }

    private func pipe(_ from: NWConnection, _ to: NWConnection) {
        guard !closed else { return }
        from.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self, !self.closed else { return }
            guard error == nil else { self.end(); return }
            guard let data, !data.isEmpty else {
                if done { self.finishSending(to: to) } else { self.end() }
                return
            }
            self.lastActivity = .now()
            to.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self, !self.closed else { return }
                if error != nil { self.end() }
                else if done { self.finishSending(to: to) }
                else { self.pipe(from, to) }
            })
        }
    }
}
