// The website quiet bridge: a tiny loopback HTTP listener (Network.framework).
//
// What it does: accepts the Clacktile website's heartbeats (see WebBridge.swift
// for the protocol and the security model) and tells the app, on the main
// queue, how long to stay silent. It never plays, records or forwards
// anything; the only state it keeps is when the current quiet window ends,
// for /v1/hello's "quiet" field.
//
// Why Network.framework and not URLSession or a BSD socket loop: NWListener
// gives a non-blocking, queue-driven accept/receive/send with no thread of
// our own, and is part of the OS (no dependency, no WebKit). URLSession
// cannot listen at all.
//
// Why it is safe to leave running:
//  * Bound to 127.0.0.1 only (requiredLocalEndpoint + requiredInterfaceType
//    .loopback): `lsof -iTCP -sTCP:LISTEN` shows 127.0.0.1:41917, never
//    *:41917, so no other machine can reach it whatever the firewall says.
//  * At most `maxConnections` (8) open at once; extra ones are cancelled on
//    arrival. Each connection lives at most `connectionTimeout` (2 s), reads
//    at most maxHeaderBytes + maxBodyBytes, answers once and is closed (no
//    keep-alive).
//  * At most `acceptsPerSecond` (5) new connections a second, after a burst
//    of `maxConnections`: a token bucket kept in the listener's own
//    `newConnectionLimit`. The open-connection cap alone does not bound
//    memory, because every connection Network.framework accepts (even one
//    refused at once, or answered 403) leaves a ~7.5 KB record behind for
//    30-45 s (see Memory below). Unthrottled, a local flood of ~1,000
//    connections a second took the process from 2 MB to ~100 MB, and ~45 MB
//    stayed dirty minutes later. With the budget at 0, Network.framework
//    stops calling accept(): new connections wait in the kernel's listen
//    backlog (128) or their SYNs are dropped once it is full, and never
//    become NWConnections. Measured under the same kind of flood (30
//    client threads for 60 s): 2.2 MB -> 4.3 MB, flat from the first 20 s.
//    The website needs one request a second plus a few at page load. The
//    price under a flood is availability, not memory: the backlog fills
//    with the flooder's dead connections, which drain at 5 a second, so the
//    bridge answers again about half a minute after a flood stops (the page
//    then reports the app absent until the visitor links again). Anyone who
//    can flood the port can also hold all 8 slots, so the bridge was never
//    flood-proof; the throttle only makes sure a flood cannot grow the app's
//    memory.
//  * If every configured port is taken (another copy of the app, another
//    program), it gives up quietly: the app works exactly as before, just
//    without the handoff.
//
// Threading:
//  * main  - init, start(), stop(), `boundPort`, and both callbacks
//            (`onReady`, `onQuiet`), which are always delivered on the main
//            queue. Set the callbacks before start().
//  * queue - a private serial DispatchQueue (utility QoS) owns the listener,
//            every connection, the receive buffers, the timeouts,
//            `quietUntil` and the accept-budget refill (a one-shot
//            asyncAfter chain that runs only while the budget is below
//            full, so an idle bridge has no timer at all). Network.framework
//            calls back on it.
// A main-thread `session` number, bumped by start() and stop(), is carried
// by every hop to main, so a callback queued before stop() (or before a
// restart) is dropped instead of reaching the app late.
//
// Memory: per connection one small object, a buffer of at most ~9 KB and a
// timer work item, all released when the connection closes. Nothing of ours
// grows with the number of requests (the bench checks `openConnectionCount`
// returns to 0). Network.framework itself keeps a small record of each
// closed connection (an nw_association plus its path evaluator, ~7 KB) for
// roughly 30-45 s before freeing it; measured with heap(1): 2,470 of them
// after a burst, 0 a minute later. At the website's one heartbeat a second
// that is a bounded ~0.3 MB while the page is open, gone shortly after it
// closes. That cache grows with the rate of accepted connections, not with
// how many are open, which is why the accept rate is capped: at most
// 5/s x ~45 s x ~7.5 KB, about 1.7 MB, whatever a local process or a web
// page throws at the port (the bench floods it and checks both the number
// accepted and the footprint). Malloc keeps freed small regions dirty, so
// whatever peak the cache reaches mostly stays in the footprint; bounding
// the peak is what bounds it. The queue drains its autorelease pool after
// every work item so ObjC objects Network hands back never pile up on a
// long-lived thread.

import Foundation
import Network
import os

private let log = Logger(subsystem: "Clacktile", category: "WebBridge")

public final class WebBridgeServer: @unchecked Sendable {
    // @unchecked Sendable: the configuration is immutable; main-thread state
    // and queue state are kept strictly apart (see the file header), and the
    // callbacks are written before start() and only read on main.

    // MARK: Configuration (immutable)

    /// Tried in order; a port that cannot be bound moves on to the next.
    /// 0 asks the system for any free port (tests).
    public let ports: [UInt16]
    /// The app's marketing version, reported by /v1/hello.
    public let version: String
    /// Whole-connection deadline: accept to close.
    public let connectionTimeout: TimeInterval
    /// Connections open at once; more are refused on arrival.
    public let maxConnections: Int
    /// New connections accepted per second once the burst of
    /// `maxConnections` is spent; the rest wait in the kernel's backlog.
    /// Bounds Network.framework's per-connection cache (file header).
    public let acceptsPerSecond: Int

    // MARK: Main-thread state

    /// Main queue. Called once per start(): the bound port, or nil when no
    /// configured port could be bound (the bridge is then simply off).
    public var onReady: ((UInt16?) -> Void)?
    /// Main queue. Called for every accepted quiet request with the clamped
    /// milliseconds (0 = end quiet now).
    public var onQuiet: ((Int) -> Void)?
    /// Main thread. The port being listened on, nil while not listening.
    public private(set) var boundPort: UInt16?

    private var isActive = false
    private var session: UInt64 = 0

    // MARK: Queue state (only touched on `queue`)

    private let queue = DispatchQueue(label: "dev.clacktile.web-bridge", qos: .utility,
                                      autoreleaseFrequency: .workItem)
    private var running = false
    private var queueSession: UInt64 = 0
    private var listener: NWListener?
    private var listenerReady = false
    private var nextPortIndex = 0
    private var listeningPort: UInt16 = 0
    private var clients: [ObjectIdentifier: Client] = [:]
    /// A refill of the listener's accept budget is queued.
    private var refillScheduled = false
    /// Connections the listener has delivered since start() (diagnostics).
    private var acceptedCount = 0
    /// End of the current quiet window (monotonic; not counting sleep).
    private var quietUntil = DispatchTime(uptimeNanoseconds: 0)

    /// One accepted connection. Queue-confined.
    private final class Client {
        enum Phase { case reading, sending, closed }
        let connection: NWConnection
        var buffer = Data()
        var phase = Phase.reading
        var timeout: DispatchWorkItem?

        init(_ connection: NWConnection) {
            self.connection = connection
        }
    }

    public init(ports: [UInt16] = WebBridge.ports, version: String,
                connectionTimeout: TimeInterval = 2, maxConnections: Int = 8,
                acceptsPerSecond: Int = 5) {
        self.ports = ports
        self.version = version
        self.connectionTimeout = connectionTimeout
        self.maxConnections = max(1, maxConnections)
        self.acceptsPerSecond = min(1000, max(1, acceptsPerSecond))
    }

    deinit {
        // stop() should have run; if not, release the listener without
        // touching `self` from another thread.
        let listener = self.listener
        let clients = self.clients.values.map(\.connection)
        if listener != nil || !clients.isEmpty {
            queue.async {
                listener?.cancel()
                for c in clients { c.cancel() }
            }
        }
    }

    // MARK: - Start / stop (main thread)

    /// Begins listening on the first free configured port. Returns at once;
    /// `onReady` reports the outcome. A second call while running does nothing.
    public func start() {
        guard !isActive else { return }
        isActive = true
        session &+= 1
        let s = session
        queue.async { [self] in
            running = true
            queueSession = s
            nextPortIndex = 0
            acceptedCount = 0
            bindNextPort()
        }
    }

    /// Stops listening and closes every connection. Idempotent. Callbacks
    /// queued before this call are not delivered.
    public func stop() {
        guard isActive else { return }
        isActive = false
        session &+= 1
        boundPort = nil
        queue.async { [self] in
            running = false
            listener?.cancel()
            listener = nil
            listenerReady = false
            for client in Array(clients.values) { close(client) }
            quietUntil = DispatchTime(uptimeNanoseconds: 0)
        }
    }

    /// Diagnostics and tests: connections currently open (0 when idle).
    /// Waits briefly for the server queue; call from main, never from a
    /// callback of this server.
    public var openConnectionCount: Int {
        queue.sync { clients.count }
    }

    /// Diagnostics and tests: connections the listener has handed over since
    /// start(), refused ones included (each one cost Network.framework its
    /// per-connection record). Same calling rules as `openConnectionCount`.
    public var acceptedConnectionCount: Int {
        queue.sync { acceptedCount }
    }

    /// Runs `body` on main unless stop()/start() happened since `s`.
    private func onMain(_ s: UInt64, _ body: @escaping () -> Void) {
        DispatchQueue.main.async { [self] in
            guard isActive, session == s else { return }
            body()
        }
    }

    // MARK: - Listener (queue)

    private func bindNextPort() {
        guard running else { return }
        guard nextPortIndex < ports.count else {
            log.notice("web bridge off: none of the ports \(self.ports.map { String($0) }.joined(separator: ", "), privacy: .public) could be bound")
            onMain(queueSession) { [self] in
                boundPort = nil
                onReady?(nil)
            }
            return
        }
        let port = ports[nextPortIndex]
        nextPortIndex += 1

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        // Loopback only, twice over: the address and the interface.
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        params.requiredInterfaceType = .loopback
        // Never share a port with another listener (no SO_REUSEPORT): a port
        // someone else holds must fail so we move to the next one.
        params.allowLocalEndpointReuse = false
        params.includePeerToPeer = false

        let candidate: NWListener
        do {
            candidate = try NWListener(using: params)
        } catch {
            log.info("web bridge: cannot listen on 127.0.0.1:\(port, privacy: .public): \(error.localizedDescription, privacy: .public)")
            bindNextPort()
            return
        }
        // The accept budget (token bucket, see the file header): full to
        // start with; Network.framework takes one per delivered connection
        // and stops accepting at 0; refillAcceptBudget() adds them back.
        candidate.newConnectionLimit = maxConnections
        listener = candidate
        listenerReady = false
        candidate.stateUpdateHandler = { [weak self, weak candidate] state in
            guard let self, let candidate, candidate === self.listener else { return }
            self.listenerStateChanged(state, candidate, requested: port)
        }
        candidate.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            self.accept(connection)
        }
        candidate.start(queue: queue)
    }

    private func listenerStateChanged(_ state: NWListener.State, _ l: NWListener, requested: UInt16) {
        switch state {
        case .ready:
            listenerReady = true
            let port = l.port?.rawValue ?? requested
            listeningPort = port
            log.info("web bridge listening on 127.0.0.1:\(port, privacy: .public)")
            onMain(queueSession) { [self] in
                boundPort = port
                onReady?(port)
            }
        case .failed(let error), .waiting(let error):
            // Before .ready this is almost always "address in use": try the
            // next port. After .ready the listener died (should not happen on
            // loopback); give up rather than hop ports under the page's feet.
            l.cancel()
            listener = nil
            if listenerReady {
                listenerReady = false
                log.error("web bridge listener failed: \(error.localizedDescription, privacy: .public)")
                onMain(queueSession) { [self] in boundPort = nil }
            } else {
                log.info("web bridge: 127.0.0.1:\(requested, privacy: .public) unavailable: \(error.localizedDescription, privacy: .public)")
                bindNextPort()
            }
        case .setup, .cancelled:
            break
        @unknown default:
            break
        }
    }

    // MARK: - Connections (queue)

    private func accept(_ connection: NWConnection) {
        // This connection has spent one unit of the listener's budget,
        // whether it is served or refused below.
        acceptedCount += 1
        scheduleAcceptRefill()
        guard running, listenerReady, clients.count < maxConnections else {
            connection.cancel()
            return
        }
        let client = Client(connection)
        clients[ObjectIdentifier(client)] = client
        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .failed, .cancelled: self.close(client)
            default: break
            }
        }
        let timeout = DispatchWorkItem { [weak self, weak client] in
            guard let self, let client else { return }
            self.close(client)
        }
        client.timeout = timeout
        queue.asyncAfter(deadline: .now() + connectionTimeout, execute: timeout)
        connection.start(queue: queue)
        receive(client)
    }

    private func receive(_ client: Client) {
        let room = WebBridge.maxHeaderBytes + WebBridge.maxBodyBytes - client.buffer.count
        guard room > 0 else {
            close(client)
            return
        }
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: room) {
            [weak self, weak client] data, _, isComplete, error in
            guard let self, let client, client.phase == .reading else { return }
            if let data, !data.isEmpty { client.buffer.append(data) }
            let isQuiet = DispatchTime.now() < self.quietUntil
            switch WebBridge.handle(client.buffer, localPort: self.listeningPort,
                                    version: self.version, isQuiet: isQuiet) {
            case .respond(let response):
                self.apply(response.action)
                self.send(response.data, to: client)
            case .needMore:
                if isComplete || error != nil {
                    self.close(client)   // peer gave up mid-request
                } else {
                    self.receive(client)
                }
            }
        }
    }

    private func send(_ data: Data, to client: Client) {
        client.phase = .sending
        client.buffer = Data()
        client.connection.send(content: data, contentContext: .finalMessage, isComplete: true,
                               completion: .contentProcessed { [weak self, weak client] _ in
            guard let self, let client else { return }
            self.close(client)
        })
    }

    /// Idempotent: cancels the timeout and the connection, forgets the client.
    private func close(_ client: Client) {
        guard client.phase != .closed else { return }
        client.phase = .closed
        client.timeout?.cancel()
        client.timeout = nil
        client.connection.stateUpdateHandler = nil
        client.connection.cancel()
        clients.removeValue(forKey: ObjectIdentifier(client))
    }

    /// Tops the current listener's `newConnectionLimit` up by one every
    /// 1/acceptsPerSecond s until it is back at `maxConnections`. One chain
    /// at a time; it ends when the budget is full or the server stops, so an
    /// idle bridge schedules nothing. A refill left over from before a
    /// stop()/start() only adds a token to the new listener, never more than
    /// the cap.
    private func scheduleAcceptRefill() {
        guard !refillScheduled else { return }
        refillScheduled = true
        let interval = DispatchTimeInterval.microseconds(1_000_000 / acceptsPerSecond)
        queue.asyncAfter(deadline: .now() + interval) { [weak self] in
            guard let self else { return }
            self.refillScheduled = false
            guard self.running, let listener = self.listener else { return }
            let budget = listener.newConnectionLimit
            guard budget >= 0, budget < self.maxConnections else { return }
            listener.newConnectionLimit = budget + 1
            if budget + 1 < self.maxConnections { self.scheduleAcceptRefill() }
        }
    }

    private func apply(_ action: WebBridge.Action) {
        guard case .quiet(let ms) = action else { return }
        quietUntil = ms > 0 ? .now() + .milliseconds(ms) : DispatchTime(uptimeNanoseconds: 0)
        onMain(queueSession) { [self] in onQuiet?(ms) }
    }
}
