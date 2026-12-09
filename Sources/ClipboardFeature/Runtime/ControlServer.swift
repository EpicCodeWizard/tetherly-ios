import Foundation
import Network
import ClipBridgeKit

/// Serves the control API on 127.0.0.1:47432 with NWListener. Restarts itself after failures.
final class ControlServer {
    private let api: ControlAPI
    private let port: UInt16
    // a shortcut is waiting on every request: run above the default QoS
    private let queue = DispatchQueue(label: "com.epiccodewizard.clipbridge.control", qos: .userInitiated)
    private var listener: NWListener?
    private var wanted = false
    private var restartScheduled = false
    private let onChange: @MainActor (Bool) -> Void

    /// `onChange` is called on the main queue with the running state.
    init(api: ControlAPI, port: UInt16 = ClipBridgeProtocol.localControlPort, onChange: @escaping @MainActor (Bool) -> Void) {
        self.api = api
        self.port = port
        self.onChange = onChange
    }

    /// Starts listening. Idempotent; a failed listener is replaced.
    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wanted = true
            if let l = self.listener, l.state == .ready || l.state == .setup { return }
            self.makeListener()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wanted = false
            self.listener?.cancel()
            self.listener = nil
            self.report(false)
        }
    }

    private func makeListener() {
        listener?.cancel()
        listener = nil
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.acceptLocalOnly = true
        let l: NWListener
        do {
            l = try NWListener(using: params)
        } catch {
            Log.error("control listener create failed: \((error as NSError).code)")
            scheduleRestart()
            return
        }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l, l === self.listener else { return }
            switch state {
            case .ready:
                Log.info("control server ready")
                self.report(true)
            case let .failed(error):
                Log.error("control server failed: \(ControlServer.code(error))")
                self.report(false)
                l.cancel()
                self.listener = nil
                self.scheduleRestart()
            case .cancelled:
                self.report(false)
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            ControlConnection(connection: conn, api: self.api, queue: self.queue).start()
        }
        listener = l
        l.start(queue: queue)
    }

    private func scheduleRestart() {
        guard wanted, !restartScheduled else { return }
        restartScheduled = true
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.restartScheduled = false
            if self.wanted && self.listener == nil { self.makeListener() }
        }
    }

    private func report(_ running: Bool) {
        let onChange = self.onChange
        Task { @MainActor in onChange(running) }
    }

    static func code(_ error: NWError) -> String {
        switch error {
        case let .posix(c): return "posix \(c.rawValue)"
        case let .dns(c): return "dns \(c)"
        case let .tls(c): return "tls \(c)"
        default: return "other"
        }
    }
}

/// One HTTP exchange: read the request, run the API, write the reply, close. State is confined to `queue`.
private final class ControlConnection: @unchecked Sendable {
    static let idleTimeout: TimeInterval = 20
    static let inlineBody = 64 * 1024
    private let connection: NWConnection
    private let api: ControlAPI
    private let queue: DispatchQueue
    private var reader = ControlRequestReader()
    private var idleTimer: DispatchWorkItem?
    private var idleArmedAt: DispatchTime = .now()
    private var finished = false
    private var retainSelf: ControlConnection?
    private let trace = TraceStore.shared.begin()
    private var traceMethod: String?
    private var tracePath: String?
    private var traceStatus: Int?

    init(connection: NWConnection, api: ControlAPI, queue: DispatchQueue) {
        self.connection = connection
        self.api = api
        self.queue = queue
    }

    func start() {
        retainSelf = self
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.teardown()
            default: break
            }
        }
        connection.start(queue: queue)
        armIdleTimer()
        receive()
    }

    private func armIdleTimer() {
        // re-arming per chunk allocated a work item each time; within 250 ms the old one is close enough
        if idleTimer != nil, DispatchTime.now().uptimeNanoseconds - idleArmedAt.uptimeNanoseconds < 250_000_000 { return }
        idleArmedAt = .now()
        idleTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.teardown() }
        idleTimer = item
        queue.asyncAfter(deadline: .now() + ControlConnection.idleTimeout, execute: item)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let data, !data.isEmpty {
                self.trace?.request(data)
                self.armIdleTimer()
                do {
                    if let request = try self.reader.feed(data) {
                        self.idleTimer?.cancel()
                        self.dispatch(request)
                        return
                    }
                } catch {
                    self.idleTimer?.cancel()
                    self.respond(ControlAPI.errorResponse(for: error), cleanup: [])
                    return
                }
            }
            if isComplete || error != nil {
                do {
                    let request = try self.reader.finish()
                    self.dispatch(request)
                } catch {
                    self.teardown()
                }
                return
            }
            self.receive()
        }
    }

    private func dispatch(_ request: ControlRequest) {
        traceMethod = request.method
        tracePath = request.path
        let api = self.api
        Task(priority: .userInitiated) {
            let response = await api.handle(request)
            self.queue.async { self.respond(response, cleanup: request.tempFiles) }
        }
    }

    private func respond(_ response: HTTPResponse, cleanup: [URL]) {
        for url in cleanup { try? FileManager.default.removeItem(at: url) }
        guard !finished else { return }
        traceStatus = response.status
        var out = response.serializedHead()
        switch response.body {
        case let .data(d):
            if d.count <= ControlConnection.inlineBody {
                // head and a small body in one send, one segment
                out.append(d)
                trace?.response(out)
                connection.send(content: out, isComplete: true, completion: .contentProcessed { [weak self] _ in
                    self?.teardown()
                })
            } else {
                // a large body goes as it is: appending it to the head copied all of it
                trace?.response(out)
                trace?.response(d)
                connection.send(content: out, isComplete: false, completion: .contentProcessed { _ in })
                connection.send(content: d, isComplete: true, completion: .contentProcessed { [weak self] _ in
                    self?.teardown()
                })
            }
        case let .file(url, _):
            trace?.response(out)
            connection.send(content: out, isComplete: false, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil { self.teardown(); return }
                self.stream(file: url)
            })
        }
    }

    private func stream(file url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { teardown(); return }
        func next() {
            let chunk = (try? handle.read(upToCount: 256 * 1024)) ?? Data()
            let last = chunk.isEmpty
            if !last { trace?.response(chunk) }
            connection.send(content: last ? nil : chunk, isComplete: last, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if last || error != nil {
                    try? handle.close()
                    self.teardown()
                } else {
                    next()
                }
            })
        }
        next()
    }

    private func teardown() {
        guard !finished else { return }
        finished = true
        trace?.finish(method: traceMethod, path: tracePath, status: traceStatus)
        idleTimer?.cancel()
        reader.discard()
        connection.cancel()
        retainSelf = nil
    }
}
