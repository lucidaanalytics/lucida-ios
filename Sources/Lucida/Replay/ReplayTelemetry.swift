import Foundation

/// Network and console entries for replay (browser `replay/network.ts` / `console.ts` shapes). Built here so the
/// redaction rules are testable without a URLSession: no headers, no bodies, query values and fragments stripped.
enum ReplayTelemetry {
    static let maxLogBytes = 1000

    /// `{method, url, status, start, duration, type}`; status 0 = failed before a response.
    static func network(method: String, url: URL, status: Int, startMs: Int64, durationMs: Int64) -> JSONValue {
        .object([
            "method": .string(method.uppercased()), "url": .string(redact(url)), "status": .number(Double(status)),
            "start": .number(Double(startMs)), "duration": .number(Double(max(0, durationMs))), "type": "urlsession",
        ])
    }

    /// `{level, args}` with the text withheld under masking (the level is kept), capped at `maxLogBytes`.
    static func console(level: String, line: String, masked: Bool) -> JSONValue {
        .object(["level": .string(level), "args": .array([.string(masked ? "[masked]" : String(decoding: line.utf8.prefix(maxLogBytes), as: UTF8.self))])])
    }

    /// Scheme, host, port and path; query keys stay with their values removed; user info and fragment dropped.
    static func redact(_ url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        c.user = nil; c.password = nil; c.fragment = nil
        c.queryItems = c.queryItems?.map { URLQueryItem(name: $0.name, value: $0.value == nil ? nil : "") }
        return c.string ?? ""
    }
}

/// Receives finished entries; set by the recorder while it runs (one recorder per process).
enum ReplayTelemetrySink {
    private static let lock = NSLock()
    private static var sink: ((String, JSONValue) -> Void)?
    private static var ownHost: String?

    static func set(_ fn: ((String, JSONValue) -> Void)?, ownHost host: String?) { lock.locked { sink = fn; ownHost = host } }
    static func emit(_ tag: String, _ payload: JSONValue) { lock.locked { sink }?(tag, payload) }
    /// The SDK's own requests (capture, replay, flags) are never recorded.
    static func isOwn(_ url: URL) -> Bool { lock.locked { ownHost != nil && url.host == ownHost } }
    static var active: Bool { lock.locked { sink != nil } }
}

/// Opt-in `URLProtocol` that times `http(s)` requests for replay and passes them through unchanged on its own session.
/// `URLProtocol.registerClass` covers `URLSession.shared`; add it to `protocolClasses` of your own configurations.
public final class LucidaURLProtocol: URLProtocol {
    private static let handled = "lucida.replay.handled"
    private static let session = URLSession(configuration: .default, delegate: Forwarder(), delegateQueue: nil)
    private var dataTask: URLSessionDataTask?
    private var startMs: Int64 = 0
    private var status = 0
    private var responded = false

    override public class func canInit(with request: URLRequest) -> Bool {
        guard ReplayTelemetrySink.active, let url = request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              property(forKey: handled, in: request) == nil, !ReplayTelemetrySink.isOwn(url) else { return false }
        return true
    }

    override public class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override public func startLoading() {
        guard let r = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else { return }
        Self.setProperty(true, forKey: Self.handled, in: r)
        startMs = Int64(Date().timeIntervalSince1970 * 1000)
        let t = Self.session.dataTask(with: r as URLRequest)
        Forwarder.register(t, self)
        dataTask = t
        t.resume()
    }

    override public func stopLoading() { dataTask?.cancel() }

    /// The response goes to the client once, before any data (read from the task, so no completion-handler delegate is needed).
    fileprivate func respond(_ task: URLSessionTask) {
        guard !responded, let response = task.response else { return }
        responded = true
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
    }

    fileprivate func received(_ data: Data, _ task: URLSessionTask) {
        respond(task)
        client?.urlProtocol(self, didLoad: data)
    }

    fileprivate func finished(_ error: Error?, _ task: URLSessionTask) {
        respond(task)
        if let error { client?.urlProtocol(self, didFailWithError: error) } else { client?.urlProtocolDidFinishLoading(self) }
        if let url = request.url {
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            ReplayTelemetrySink.emit("network", ReplayTelemetry.network(method: request.httpMethod ?? "GET", url: url,
                                                                       status: error == nil ? status : 0, startMs: startMs, durationMs: now - startMs))
        }
    }

    /// One delegate for the shared pass-through session, routing callbacks to the protocol instance of each task.
    private final class Forwarder: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private static let lock = NSLock()
        private static var owners: [Int: LucidaURLProtocol] = [:]
        static func register(_ t: URLSessionTask, _ p: LucidaURLProtocol) { lock.locked { owners[t.taskIdentifier] = p } }
        private static func owner(_ t: URLSessionTask) -> LucidaURLProtocol? { lock.locked { owners[t.taskIdentifier] } }

        func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { Self.owner(dataTask)?.received(data, dataTask) }

        func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let p = Self.lock.locked { Self.owners.removeValue(forKey: task.taskIdentifier) }
            p?.finished(error, task)
        }
    }
}

/// Mirrors stdout / stderr lines into the replay console and still writes them to the original streams.
/// shortcut: `os_log` / `Logger` on a device bypass stdio and are not seen; read `OSLogStore` if that is needed.
final class ReplayLogCapture {
    private var pipes: [(fd: Int32, saved: Int32, pipe: Pipe)] = []

    func start(_ onLine: @escaping (String, String) -> Void) {
        guard pipes.isEmpty else { return }
        setvbuf(stdout, nil, _IOLBF, 0)  // a pipe is block-buffered by default: keep lines timely
        for (fd, level) in [(STDOUT_FILENO, "log"), (STDERR_FILENO, "error")] {
            let saved = dup(fd)
            guard saved >= 0 else { continue }
            let p = Pipe()
            dup2(p.fileHandleForWriting.fileDescriptor, fd)
            let original = FileHandle(fileDescriptor: saved, closeOnDealloc: false)
            p.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                guard !d.isEmpty else { return }
                original.write(d)  // the Xcode console still sees everything
                for line in String(decoding: d, as: UTF8.self).split(separator: "\n") where !line.isEmpty { onLine(level, String(line)) }
            }
            pipes.append((fd, saved, p))
        }
    }

    func stop() {
        for (fd, saved, p) in pipes {
            fflush(nil)
            dup2(saved, fd)
            close(saved)
            p.fileHandleForReading.readabilityHandler = nil
        }
        pipes = []
    }
}
