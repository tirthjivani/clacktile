// clacktile-bench --selftest, website quiet bridge section.
//
// Two halves:
//  * Pure: WebBridge.handle() driven with hand-built byte sequences, covering
//    every protocol rule (origin allowlist, Host check against DNS
//    rebinding, preflight, routes, the quiet clamp, size limits, framing,
//    malformed input, every partial-input cut point). No sockets, no clocks.
//  * Live: a real WebBridgeServer on an ephemeral 127.0.0.1 port, spoken to
//    with plain POSIX sockets (not URLSession, so the test controls Host and
//    Origin byte for byte). Checks the responses, that onQuiet arrives on the
//    main queue with the clamped value, port fallback when a port is taken,
//    the connection limit, the per-connection timeout, that nothing answers
//    on a non-loopback address, and that stop() closes the port. Then a
//    second server with the app's default accept rate is flooded from 8
//    threads for 1.5 s: it must accept no more than its budget allows and
//    the footprint must stay within a small fixed bound (with the throttle
//    disabled the same flood measured ~4,200 accepts and +48 MB, mostly
//    Network.framework per-connection records; see WebBridgeServer.swift).
//
// Threading: everything here runs on the main thread. Socket I/O blocks
// (with timeouts) while the server works on its own queue; whenever a result
// is delivered to the main queue the test spins the main run loop until it
// arrives. Nothing plays audio and nothing outside this process is started.

import Darwin
import Foundation
import ClacktileCore

// MARK: - Helpers

/// A parsed HTTP response (header names lowercased).
struct HTTPReply {
    let status: Int
    let headers: [String: String]
    let body: String
    let raw: String
}

func parseReply(_ bytes: [UInt8]) -> HTTPReply? {
    let raw = String(decoding: bytes, as: UTF8.self)
    guard let split = raw.range(of: "\r\n\r\n") else { return nil }
    let head = raw[..<split.lowerBound].components(separatedBy: "\r\n")
    let statusParts = head[0].split(separator: " ", maxSplits: 2)
    guard statusParts.count >= 2, statusParts[0] == "HTTP/1.1", let status = Int(statusParts[1]) else { return nil }
    var headers: [String: String] = [:]
    for line in head.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    return HTTPReply(status: status, headers: headers, body: String(raw[split.upperBound...]), raw: raw)
}

/// JSON object from a body, or nil.
func jsonObject(_ text: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
}

/// Spins the main run loop (so main-queue blocks run) until `done` or timeout.
@discardableResult
func spinMain(timeout: TimeInterval, until done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: timeout)
    while !done() && Date() < end {
        _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
    }
    return done()
}

/// Blocking TCP client socket to address:port with send/receive timeouts.
/// Connect is non-blocking with its own timeout. nil when the connection is
/// refused or times out.
func tcpConnect(_ address: String, _ port: UInt16, timeout: TimeInterval = 2) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else { Darwin.close(fd); return nil }
    let flags = fcntl(fd, F_GETFL)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    let r = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    if r != 0 {
        guard errno == EINPROGRESS else { Darwin.close(fd); return nil }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard poll(&pfd, 1, Int32(timeout * 1000)) == 1,
              getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0, err == 0 else {
            Darwin.close(fd)
            return nil
        }
    }
    _ = fcntl(fd, F_SETFL, flags)
    return fd
}

func sendAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var off = 0
    while off < bytes.count {
        let n = bytes[off...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        guard n > 0 else { return false }
        off += n
    }
    return true
}

/// Reads until the peer closes (or the receive timeout / a reset ends it).
func readToEOF(_ fd: Int32) -> [UInt8] {
    var out: [UInt8] = []
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
        guard n > 0 else { break }
        out.append(contentsOf: buf[0..<n])
    }
    return out
}

/// One request over a fresh connection, sent in `parts` with a short pause
/// between them; returns everything the server sent before closing.
func exchange(_ port: UInt16, _ parts: [String], pause: TimeInterval = 0.05) -> [UInt8]? {
    guard let fd = tcpConnect("127.0.0.1", port) else { return nil }
    defer { Darwin.close(fd) }
    for (i, part) in parts.enumerated() {
        if i > 0 { Thread.sleep(forTimeInterval: pause) }
        guard sendAll(fd, Array(part.utf8)) else { return nil }
    }
    return readToEOF(fd)
}

/// A request as a browser would send it (CRLF line ends, Host and Origin
/// unless nil).
func rawRequest(_ method: String, _ target: String, host: String? = "127.0.0.1:41917",
                origin: String? = WebBridge.productionOrigin, extra: [String] = [], body: String = "",
                version: String = "HTTP/1.1") -> String {
    var s = "\(method) \(target) \(version)\r\n"
    if let host { s += "Host: \(host)\r\n" }
    if let origin { s += "Origin: \(origin)\r\n" }
    s += "User-Agent: clacktile-bench\r\nAccept: */*\r\n"
    for e in extra { s += e + "\r\n" }
    if method == "POST" && !extra.contains(where: { $0.lowercased().hasPrefix("content-length") })
        && !extra.contains(where: { $0.lowercased().hasPrefix("transfer-encoding") }) {
        s += "Content-Length: \(body.utf8.count)\r\n"
    }
    s += "\r\n" + body
    return s
}

/// First non-loopback IPv4 address of this Mac (e.g. en0), if any.
func nonLoopbackIPv4() -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(list) }
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let ifa = p {
        defer { p = ifa.pointee.ifa_next }
        guard let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET),
              ifa.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
              ifa.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { continue }
        return String(cString: host)
    }
    return nil
}

// MARK: - Self-test

func webBridgeSelftest() {
    webBridgePureTests()
    webBridgeLiveTests()
}

private func webBridgePureTests() {
    section("selftest: web bridge protocol (WebBridge.handle, pure)")
    let port: UInt16 = 41917
    let host = "127.0.0.1:\(port)"
    var all: [WebBridge.Response] = []

    /// Runs a complete request; nil if the handler still wants more.
    func run(_ request: String, quiet: Bool = false, version: String = "1.2.3") -> WebBridge.Response? {
        let r = WebBridge.handle(Data(request.utf8), localPort: port, version: version, isQuiet: quiet).response
        if let r { all.append(r) }
        return r
    }
    func runBytes(_ bytes: [UInt8]) -> WebBridge.Response? {
        let r = WebBridge.handle(Data(bytes), localPort: port, version: "1.2.3", isQuiet: false).response
        if let r { all.append(r) }
        return r
    }
    func status(_ request: String) -> Int { run(request)?.status ?? -1 }
    func hasAccessControl(_ r: WebBridge.Response) -> Bool {
        String(decoding: r.data, as: UTF8.self).lowercased().contains("access-control")
    }

    check(WebBridge.ports == [41917, 41918, 41919] && WebBridge.maxQuietMilliseconds == 5000
          && WebBridge.maxHeaderBytes == 8192 && WebBridge.maxBodyBytes == 1024 && WebBridge.apiVersion == 1,
          "constants: ports 41917-41919, quiet <= 5000 ms, headers <= 8192 B, body <= 1024 B, api 1")

    // Origins.
    let allowed = [WebBridge.productionOrigin, "http://localhost", "http://localhost:8080",
                   "http://127.0.0.1", "http://127.0.0.1:41917", "http://localhost:65535", "http://127.0.0.1:1"]
    let denied = ["https://evil.example", "http://localhost.evil.example", "null", "",
                  "https://clacktile.tirthjivani.in.evil.example", "http://clacktile.tirthjivani.in",
                  "https://clacktile.tirthjivani.in/", "https://clacktile.tirthjivani.in:443",
                  "https://www.clacktile.tirthjivani.in", "https://clacktile.vercel.app",
                  "https://clacktile-git-main.vercel.app", "HTTPS://CLACKTILE.TIRTHJIVANI.IN",
                  "http://localhost:", "http://localhost:0", "http://localhost:65536", "http://localhost:123456",
                  "http://localhost:80a", "https://localhost", "http://127.0.0.1.evil.example",
                  "http://127.0.0.1@evil.example", "http://[::1]:8080", "file://", "http://localhost/"]
    check(allowed.allSatisfy(WebBridge.isAllowedOrigin), "allowlist accepts \(allowed.joined(separator: " "))")
    let wronglyAllowed = denied.filter(WebBridge.isAllowedOrigin)
    check(wronglyAllowed.isEmpty, "allowlist refuses \(denied.count) look-alikes (null, evil.example, "
          + "localhost.evil.example, vercel.app, http/https swaps, bad ports)\(wronglyAllowed.isEmpty ? "" : ": \(wronglyAllowed)")")

    var allowedOK = true
    for origin in allowed {
        guard let r = run(rawRequest("GET", "/v1/hello", host: host, origin: origin)) else { allowedOK = false; continue }
        allowedOK = allowedOK && r.status == 200 && r.header("Access-Control-Allow-Origin") == origin
            && r.header("Vary") == "Origin" && r.header("Access-Control-Allow-Private-Network") == "true"
    }
    check(allowedOK, "allowed origins: 200 with Access-Control-Allow-Origin echoed, Vary: Origin, Allow-Private-Network")

    var deniedOK = true
    var deniedCount = 0
    for origin in denied.map(Optional.some) + [nil] {
        for (method, target) in [("GET", "/v1/hello"), ("POST", "/v1/quiet?ms=2500"), ("OPTIONS", "/v1/quiet")] {
            deniedCount += 1
            guard let r = run(rawRequest(method, target, host: host, origin: origin)) else { deniedOK = false; continue }
            if r.status != 403 || hasAccessControl(r) || r.action != .none {
                deniedOK = false
                print("        denied origin \(origin ?? "(missing)") \(method) \(target): \(r.status)")
            }
        }
    }
    check(deniedOK, "denied or missing Origin: 403, no Access-Control-* header, no quiet (\(deniedCount) requests)")

    // Host (DNS rebinding).
    let badHosts: [String?] = ["evil.example:\(port)", "evil.example", "127.0.0.1:\(port + 1)", "localhost:41918",
                               "127.0.0.1", "localhost", "", "127.0.0.1:\(port).evil.example", "[::1]:\(port)",
                               "0.0.0.0:\(port)", nil]
    var hostOK = true
    for h in badHosts {
        let r = run(rawRequest("POST", "/v1/quiet?ms=2500", host: h))
        if r?.status != 403 || r?.action != WebBridge.Action.none { hostOK = false; print("        host \(h ?? "(missing)"): \(r?.status ?? -1)") }
    }
    check(hostOK, "Host mismatch (evil.example, wrong port, no port, missing, ...): 403 and no quiet")
    check(status(rawRequest("GET", "/v1/hello", host: "LOCALHOST:\(port)")) == 200
          && status(rawRequest("GET", "/v1/hello", host: "localhost:\(port)")) == 200
          && status(rawRequest("GET", "/v1/hello", host: "127.0.0.1:\(port)")) == 200,
          "Host 127.0.0.1:<port> and localhost:<port> (any case) accepted")
    check(WebBridge.isAllowedHost("127.0.0.1:41917", localPort: 41917) && !WebBridge.isAllowedHost("127.0.0.1:41917", localPort: 41918),
          "isAllowedHost compares against the listener's own port")

    // Preflight.
    for path in ["/v1/quiet", "/v1/hello"] {
        let r = run(rawRequest("OPTIONS", path, host: host,
                               extra: ["Access-Control-Request-Method: POST",
                                       "Access-Control-Request-Private-Network: true"]))
        let ok = r?.status == 204 && r?.header("Access-Control-Allow-Origin") == WebBridge.productionOrigin
            && r?.header("Vary") == "Origin"
            && r?.header("Access-Control-Allow-Methods") == "GET, POST, OPTIONS"
            && r?.header("Access-Control-Allow-Headers") == "Content-Type"
            && r?.header("Access-Control-Allow-Private-Network") == "true"
            && r?.header("Access-Control-Max-Age") == "600"
            && r?.header("Content-Type") == nil && r?.header("Content-Length") == nil
            && r?.body.isEmpty == true && r?.action == WebBridge.Action.none
            && String(decoding: r?.data ?? Data(), as: UTF8.self).hasSuffix("\r\n\r\n")
        check(ok, "OPTIONS \(path): 204, CORS + preflight headers (methods, Content-Type, private network, max-age 600), no body")
    }

    // Hello.
    do {
        let r = run(rawRequest("GET", "/v1/hello", host: host), quiet: false, version: "1.0.1-beta.1")
        let j = r.flatMap { jsonObject($0.bodyText) }
        check(r?.status == 200 && r?.header("Content-Type") == "application/json; charset=utf-8"
              && j?["app"] as? String == "clacktile" && j?["api"] as? Int == 1
              && j?["version"] as? String == "1.0.1-beta.1" && j?["quiet"] as? Bool == false
              && r?.action == WebBridge.Action.none,
              "GET /v1/hello: \(r?.bodyText ?? "nil")")
        let q = run(rawRequest("GET", "/v1/hello", host: host), quiet: true)
        check(jsonObject(q?.bodyText ?? "")?["quiet"] as? Bool == true, "hello reports quiet: true while quiet")
        let nasty = "1.0 \"beta\" \\ \n\t\u{1}</script>\u{2028}é"
        let e = run(rawRequest("GET", "/v1/hello", host: host), version: nasty)
        check(jsonObject(e?.bodyText ?? "")?["version"] as? String == nasty,
              "version string with quotes, backslash, control chars, U+2028 is escaped into valid JSON")
        check(status(rawRequest("GET", "/v1/hello?cb=123", host: host)) == 200, "query string ignored on hello")
        check(status(rawRequest("GET", "/v1/hello", host: host, version: "HTTP/1.0")) == 200, "HTTP/1.0 accepted")
        check(status("GET /v1/hello HTTP/1.1\r\nhOsT: \(host)\r\nORIGIN:   \(WebBridge.productionOrigin) \t\r\n\r\n") == 200,
              "header names case-insensitive, value whitespace trimmed")
    }

    // Quiet.
    do {
        func quiet(_ query: String) -> (Int, Int?, Bool?, WebBridge.Action) {
            guard let r = run(rawRequest("POST", "/v1/quiet" + query, host: host)) else { return (-1, nil, nil, .none) }
            let j = jsonObject(r.bodyText)
            return (r.status, j?["ms"] as? Int, j?["quiet"] as? Bool, r.action)
        }
        let a = quiet("?ms=2500")
        check(a.0 == 200 && a.1 == 2500 && a.2 == true && a.3 == .quiet(milliseconds: 2500), "POST ?ms=2500: 200 quiet 2500")
        let b = quiet("?ms=9999")
        check(b.0 == 200 && b.1 == 5000 && b.3 == .quiet(milliseconds: 5000), "ms=9999 clamped to 5000")
        let c = quiet("?ms=0")
        check(c.0 == 200 && c.1 == 0 && c.2 == false && c.3 == .quiet(milliseconds: 0), "ms=0: 200 quiet false, ends quiet")
        let huge = quiet("?ms=99999999999999999999999")
        check(huge.0 == 200 && huge.1 == 5000, "huge ms clamped to 5000 (no overflow)")
        check(quiet("?cb=1&ms=2500").1 == 2500 && quiet("?ms=05").1 == 5, "other parameters ignored, leading zeros fine")
        var badOK = true
        for q in ["?ms=-1", "?ms=abc", "", "?", "?x=1", "?ms=", "?ms", "?ms=1.5", "?ms=+5", "?ms=1&ms=2", "?ms=%31", "?ms= 5"] {
            let r = quiet(q)
            if r.0 != 400 || r.3 != .none { badOK = false; print("        quiet\(q): \(r.0)") }
        }
        check(badOK, "ms=-1, ms=abc, missing, empty, fractional, signed, repeated: 400 and no quiet")
        check(status(rawRequest("POST", "/v1/quiet?ms=100", host: host, body: "abc")) == 200,
              "a small body is read and ignored")
    }

    // Routes and methods.
    check(["/", "/v1", "/v1/nope", "/v1/hello/", "/v2/hello", "/v1/quiet/x", "/V1/HELLO"].allSatisfy {
        status(rawRequest("GET", $0, host: host)) == 404 }, "unknown paths: 404")
    do {
        let a = run(rawRequest("POST", "/v1/hello", host: host))
        let b = run(rawRequest("GET", "/v1/quiet?ms=2500", host: host))
        let c = run(rawRequest("PUT", "/v1/quiet?ms=2500", host: host))
        let d = run(rawRequest("get", "/v1/hello", host: host))
        check(a?.status == 405 && a?.header("Allow") == "GET, OPTIONS"
              && b?.status == 405 && b?.header("Allow") == "POST, OPTIONS" && b?.action == WebBridge.Action.none
              && c?.status == 405 && d?.status == 405,
              "wrong method: 405 with Allow (GET quiet does not quiet; methods are case-sensitive)")
    }

    // Partial input.
    do {
        let post = rawRequest("POST", "/v1/quiet?ms=2500", host: host, body: "abc")
        let get = rawRequest("GET", "/v1/hello", host: host)
        var cuts = 0, early = 0
        for full in [post, get] {
            let bytes = Array(full.utf8)
            for cut in 0..<bytes.count {
                cuts += 1
                if WebBridge.handle(Data(bytes[0..<cut]), localPort: port, version: "1", isQuiet: false).response != nil {
                    early += 1
                }
            }
            check(runBytes(bytes)?.status == 200, "complete request (\(bytes.count) B) answers 200")
        }
        check(early == 0, "every proper prefix is needMore (\(cuts) cut points incl. mid request line, mid header, "
              + "before the blank line, mid body)")
        // Data slices (non-zero startIndex), as a receive buffer may be.
        let sliced = (Data([0, 0]) + Data(get.utf8)).dropFirst(2)
        check(WebBridge.handle(sliced, localPort: port, version: "1", isQuiet: false).response?.status == 200,
              "works on a Data slice")
    }

    // Size limits and framing.
    do {
        check(runBytes([UInt8](repeating: UInt8(ascii: "a"), count: 9000))?.status == 431,
              "9000 bytes without a blank line: 431")
        check(runBytes([UInt8](repeating: UInt8(ascii: "a"), count: WebBridge.maxHeaderBytes))?.status == 431,
              "exactly maxHeaderBytes without a blank line: 431")
        // Header block of exactly maxHeaderBytes is fine; one more byte is not.
        let base = rawRequest("GET", "/v1/hello", host: host)
        let fill = WebBridge.maxHeaderBytes - base.utf8.count - "X-Pad: \r\n".utf8.count
        let padded = { (n: Int) in
            rawRequest("GET", "/v1/hello", host: host, extra: ["X-Pad: " + String(repeating: "p", count: n)])
        }
        check(padded(fill).utf8.count == WebBridge.maxHeaderBytes && status(padded(fill)) == 200
              && status(padded(fill + 1)) == 431, "header block of exactly 8192 B accepted, 8193 B: 431")
        let big = run(rawRequest("POST", "/v1/quiet?ms=2500", host: host, extra: ["Content-Length: 2000"]))
        check(big?.status == 413 && big?.action == WebBridge.Action.none, "Content-Length: 2000 (no body sent): 413 at once")
        check(status(rawRequest("POST", "/v1/quiet?ms=1", host: host, body: String(repeating: "b", count: 1024))) == 200
              && status(rawRequest("POST", "/v1/quiet?ms=1", host: host, extra: ["Content-Length: 1025"])) == 413
              && status(rawRequest("POST", "/v1/quiet?ms=1", host: host, extra: ["Content-Length: 99999999999999999999"])) == 413,
              "1024-byte body accepted, 1025 and absurd lengths: 413")
        check(status(rawRequest("POST", "/v1/quiet?ms=1", host: host, extra: ["Content-Length: 1a"])) == 400
              && status(rawRequest("POST", "/v1/quiet?ms=1", host: host, extra: ["Content-Length: -1"])) == 400
              && status(rawRequest("POST", "/v1/quiet?ms=1", host: host, extra: ["Content-Length: 0", "Content-Length: 0"])) == 400,
              "bad or duplicate Content-Length: 400")
        let te = run(rawRequest("POST", "/v1/quiet?ms=2500", host: host, extra: ["Transfer-Encoding: chunked"], body: "0\r\n\r\n"))
        let teCL = run(rawRequest("POST", "/v1/quiet?ms=2500", host: host,
                                  extra: ["Transfer-Encoding: chunked", "Content-Length: 5"], body: "0\r\n\r\n"))
        check(te?.status == 400 && teCL?.status == 400 && te?.action == WebBridge.Action.none,
              "Transfer-Encoding (alone or with Content-Length): 400, no quiet")
    }

    // Malformed input.
    do {
        let o = "Origin: \(WebBridge.productionOrigin)\r\n"
        let h = "Host: \(host)\r\n"
        let cases: [(String, String)] = [
            ("two-part request line", "GET /v1/hello\r\n\(h)\(o)\r\n"),
            ("HTTP/2.0", "GET /v1/hello HTTP/2.0\r\n\(h)\(o)\r\n"),
            ("double space", "GET  /v1/hello HTTP/1.1\r\n\(h)\(o)\r\n"),
            ("relative target", "GET v1/hello HTTP/1.1\r\n\(h)\(o)\r\n"),
            ("absolute-form target", "GET http://\(host)/v1/hello HTTP/1.1\r\n\(h)\(o)\r\n"),
            ("bad method char", "G@T /v1/hello HTTP/1.1\r\n\(h)\(o)\r\n"),
            ("leading blank line", "\r\nGET /v1/hello HTTP/1.1\r\n\(h)\(o)\r\n"),
            ("space in header name", "GET /v1/hello HTTP/1.1\r\n\(h)\(o)Bad Header: x\r\n\r\n"),
            ("space before colon", "GET /v1/hello HTTP/1.1\r\nHost : \(host)\r\n\(o)\r\n"),
            ("no colon", "GET /v1/hello HTTP/1.1\r\n\(h)\(o)NoColon\r\n\r\n"),
            ("empty name", "GET /v1/hello HTTP/1.1\r\n\(h)\(o): x\r\n\r\n"),
            ("obs-fold", "GET /v1/hello HTTP/1.1\r\n\(h)\(o)X-A: 1\r\n  folded\r\n\r\n"),
            ("control char in value", "GET /v1/hello HTTP/1.1\r\n\(h)\(o)X-A: a\u{1}b\r\n\r\n"),
            ("DEL in value", "GET /v1/hello HTTP/1.1\r\n\(h)\(o)X-A: a\u{7F}b\r\n\r\n"),
            ("bare LF", "GET /v1/hello HTTP/1.1\n\(h)\(o)\r\n"),
            ("bare CR", "GET /v1/hello HTTP/1.1\r\(h)\(o)\r\n"),
            ("duplicate Host", "GET /v1/hello HTTP/1.1\r\n\(h)\(h)\(o)\r\n"),
            ("duplicate Origin", "GET /v1/hello HTTP/1.1\r\n\(h)\(o)\(o)\r\n"),
        ]
        var bad: [String] = []
        for (name, req) in cases where status(req) != 400 { bad.append("\(name)=\(status(req))") }
        check(bad.isEmpty, "malformed requests: 400 (\(cases.count) cases\(bad.isEmpty ? "" : "; wrong: \(bad)"))")
    }

    // Every response's common headers and wire format.
    var formatOK = true
    for r in all {
        let wire = parseReply([UInt8](r.data))
        let common = r.header("Cache-Control") == "no-store" && r.header("Connection") == "close"
            && r.header("X-Content-Type-Options") == "nosniff"
        let framing = r.status == 204
            ? (r.body.isEmpty && r.header("Content-Length") == nil && r.header("Content-Type") == nil)
            : (r.header("Content-Type") == "application/json; charset=utf-8"
               && r.header("Content-Length") == String(r.body.count) && jsonObject(r.bodyText) != nil)
        let cors = r.header("Access-Control-Allow-Origin").map(WebBridge.isAllowedOrigin) ?? true
        if !(common && framing && cors && wire?.status == r.status) {
            formatOK = false
            print("        bad response format: \(String(decoding: r.data, as: UTF8.self).prefix(200))")
        }
    }
    check(formatOK, "all \(all.count) responses: no-store, Connection: close, nosniff, JSON body with exact "
          + "Content-Length (204: none), CORS only for allowlisted origins, valid status line")
}

private func webBridgeLiveTests() {
    section("selftest: web bridge server (real loopback sockets)")
    let origin = WebBridge.productionOrigin

    /// Starts a server and waits for onReady. Returns (server, port or nil).
    /// `acceptsPerSecond` nil = the app's default.
    func startServer(_ ports: [UInt16], timeout: TimeInterval = 2, acceptsPerSecond: Int? = nil,
                     onQuiet: ((Int) -> Void)? = nil) -> (WebBridgeServer, UInt16?)? {
        let server = acceptsPerSecond.map {
            WebBridgeServer(ports: ports, version: "9.9.9-test", connectionTimeout: timeout, acceptsPerSecond: $0)
        } ?? WebBridgeServer(ports: ports, version: "9.9.9-test", connectionTimeout: timeout)
        var ready = false
        var port: UInt16?
        server.onReady = { p in ready = true; port = p }
        server.onQuiet = onQuiet
        server.start()
        guard spinMain(timeout: 5, until: { ready }) else { return nil }
        return (server, port)
    }

    var quietCalls: [Int] = []
    var quietOnMain = true
    // The functional checks send dozens of requests back to back; a fast
    // accept rate keeps them from queueing behind the throttle (which has
    // its own test, with the default rate, further down).
    guard let (server, maybePort) = startServer([0], acceptsPerSecond: 1000, onQuiet: { ms in
        quietOnMain = quietOnMain && Thread.isMainThread
        quietCalls.append(ms)
    }) else {
        check(false, "WebBridgeServer reports ready within 5 s")
        return
    }
    guard let port = maybePort, port != 0 else {
        check(false, "WebBridgeServer binds an ephemeral 127.0.0.1 port")
        server.stop()
        return
    }
    check(server.boundPort == port, "listening on 127.0.0.1:\(port) (ephemeral), boundPort matches")
    let host = "127.0.0.1:\(port)"
    func reply(_ parts: [String]) -> HTTPReply? { exchange(port, parts).flatMap(parseReply) }

    // Hello.
    let hello = reply([rawRequest("GET", "/v1/hello", host: host)])
    let hj = jsonObject(hello?.body ?? "")
    check(hello?.status == 200 && hj?["app"] as? String == "clacktile" && hj?["version"] as? String == "9.9.9-test"
          && hj?["quiet"] as? Bool == false && hello?.headers["access-control-allow-origin"] == origin
          && hello?.headers["connection"] == "close",
          "GET /v1/hello over TCP: \(hello?.body ?? "no reply"), then the server closed the connection")

    // Quiet, delivered on main.
    let q = reply([rawRequest("POST", "/v1/quiet?ms=2500", host: host)])
    let gotQuiet = spinMain(timeout: 2) { quietCalls.count == 1 }
    check(q?.status == 200 && jsonObject(q?.body ?? "")?["quiet"] as? Bool == true && gotQuiet
          && quietCalls == [2500] && quietOnMain,
          "POST /v1/quiet?ms=2500: 200, onQuiet(2500) on the main queue")
    let helloQuiet = reply([rawRequest("GET", "/v1/hello", host: host)])
    check(jsonObject(helloQuiet?.body ?? "")?["quiet"] as? Bool == true, "hello now reports quiet: true")
    _ = reply([rawRequest("POST", "/v1/quiet?ms=9999", host: host)])
    _ = reply([rawRequest("POST", "/v1/quiet?ms=0", host: host)])
    check(spinMain(timeout: 2) { quietCalls.count == 3 } && quietCalls == [2500, 5000, 0] && quietOnMain,
          "ms=9999 arrives clamped (5000), ms=0 arrives as 0: \(quietCalls)")
    let helloAfter = reply([rawRequest("GET", "/v1/hello", host: host)])
    check(jsonObject(helloAfter?.body ?? "")?["quiet"] as? Bool == false, "ms=0 ends quiet (hello: quiet false)")

    // Refusals never reach the app.
    let evil = exchange(port, [rawRequest("POST", "/v1/quiet?ms=2500", host: host, origin: "https://evil.example")])
    let evilReply = evil.flatMap(parseReply)
    let rebinding = reply([rawRequest("POST", "/v1/quiet?ms=2500", host: "evil.example:\(port)")])
    let wrongPort = reply([rawRequest("POST", "/v1/quiet?ms=2500", host: "127.0.0.1:\(port == 65535 ? 1 : port + 1)")])
    spinMain(timeout: 0.2) { false }
    check(evilReply?.status == 403 && !(evilReply?.raw.lowercased().contains("access-control") ?? true)
          && rebinding?.status == 403 && wrongPort?.status == 403 && quietCalls.count == 3,
          "evil origin, rebinding Host and wrong-port Host: 403, onQuiet not called")

    // Real network behaviour: split writes, preflight.
    let split = reply(["POST /v1/quiet?ms=10", "00 HTTP/1.1\r\nHost: \(host)\r\nOri",
                       "gin: \(origin)\r\nContent-Length: 0\r\n", "\r\n"])
    check(split?.status == 200 && jsonObject(split?.body ?? "")?["ms"] as? Int == 1000
          && spinMain(timeout: 2) { quietCalls.count == 4 } && quietCalls.last == 1000,
          "request split over 4 writes 50 ms apart: 200, onQuiet(1000)")
    let pre = reply([rawRequest("OPTIONS", "/v1/quiet", host: host,
                                extra: ["Access-Control-Request-Method: POST",
                                        "Access-Control-Request-Private-Network: true"])])
    check(pre?.status == 204 && pre?.headers["access-control-allow-private-network"] == "true"
          && pre?.headers["access-control-allow-origin"] == origin && pre?.body.isEmpty == true,
          "OPTIONS preflight over TCP: 204 with private-network permission")

    // Not reachable on any other address.
    if let lan = nonLoopbackIPv4() {
        let fd = tcpConnect(lan, port, timeout: 1)
        if let fd { Darwin.close(fd) }
        check(fd == nil, "nothing listens on \(lan):\(port) (bound to 127.0.0.1 only)")
    } else {
        check(true, "no non-loopback IPv4 address up; loopback-only bind not re-checked")
    }

    // Connection limit: 8 idle connections fill the server; the 9th is
    // dropped without an answer; once they close, requests work again.
    do {
        var idle: [Int32] = []
        for _ in 0..<8 { if let fd = tcpConnect("127.0.0.1", port) { idle.append(fd) } }
        Thread.sleep(forTimeInterval: 0.15)   // let the server accept all eight
        let ninth = exchange(port, [rawRequest("GET", "/v1/hello", host: host)])
        for fd in idle { Darwin.close(fd) }
        var recovered: HTTPReply?
        let end = Date(timeIntervalSinceNow: 2)
        while recovered?.status != 200 && Date() < end {
            Thread.sleep(forTimeInterval: 0.05)
            recovered = reply([rawRequest("GET", "/v1/hello", host: host)])
        }
        check(idle.count == 8 && (ninth?.isEmpty ?? true) && recovered?.status == 200
              && server.openConnectionCount == 0,
              "9th concurrent connection refused (\(ninth?.count ?? 0) bytes); served again once the 8 idle ones close")
    }

    // Port fallback and giving up.
    if let (second, p2) = startServer([port, 0]) {
        check(p2 != nil && p2 != port, "port \(port) in use: second server moves on to \(p2.map { String($0) } ?? "nil")")
        second.stop()
    } else {
        check(false, "second server reports ready")
    }
    if let (third, p3) = startServer([port]) {
        check(p3 == nil && third.boundPort == nil, "every port in use: onReady(nil), bridge simply off")
        third.stop()
    } else {
        check(false, "third server reports (failure) within 5 s")
    }

    // Per-connection timeout (shortened to 0.3 s for the test).
    if let (quick, qp) = startServer([0], timeout: 0.3), let qp {
        let t0 = Date()
        var got: [UInt8] = []
        if let fd = tcpConnect("127.0.0.1", qp, timeout: 3) {
            _ = sendAll(fd, Array("GET /v1/hel".utf8))   // never finished
            got = readToEOF(fd)
            Darwin.close(fd)
        }
        let waited = Date().timeIntervalSince(t0)
        check(got.isEmpty && waited > 0.2 && waited < 2, "unfinished request closed by the timeout after \(f(waited, 2)) s")
        quick.stop()
    } else {
        check(false, "timeout server starts")
    }

    // Requests leave nothing of ours open. (Memory under load is checked
    // against the default accept rate by the flood test at the end: here
    // the fast test rate would only measure Network.framework's
    // per-connection cache filling up.)
    do {
        for _ in 0..<100 { _ = exchange(port, [rawRequest("POST", "/v1/quiet?ms=1", host: host)]) }
        spinMain(timeout: 0.3) { false }
        check(server.openConnectionCount == 0, "after 100 requests back to back no connection of ours is left open")
    }

    // stop(): idempotent, port closed, no late callbacks.
    let callsBeforeStop = quietCalls.count
    _ = reply([rawRequest("POST", "/v1/quiet?ms=2500", host: host)])
    server.stop()
    server.stop()
    var refused = false
    let end = Date(timeIntervalSinceNow: 2)
    while !refused && Date() < end {
        if let fd = tcpConnect("127.0.0.1", port, timeout: 0.5) {
            Darwin.close(fd)
            Thread.sleep(forTimeInterval: 0.02)
        } else {
            refused = true
        }
    }
    spinMain(timeout: 0.2) { false }
    check(refused && server.boundPort == nil && quietCalls.count == callsBeforeStop,
          "stop() twice: port closed, boundPort nil, callbacks queued before stop() dropped")

    // Quit and relaunch: the same port binds again at once, although the
    // connections just served still sit in TIME_WAIT on it.
    if let (again, pa) = startServer([port]) {
        check(pa == port, "restart binds the same port \(port) again right away (\(pa.map { String($0) } ?? "nil"))")
        again.stop()
    } else {
        check(false, "restarted server reports ready")
    }

    webBridgeThrottleTests(startServer)
}

/// The accept throttle, with the app's default rate. Every connection
/// Network.framework accepts (refused ones too) leaves a ~7.5 KB record for
/// 30-45 s, so the open-connection cap alone does not bound memory; the
/// accept budget does (WebBridgeServer.swift header).
private func webBridgeThrottleTests(
    _ startServer: ([UInt16], TimeInterval, Int?, ((Int) -> Void)?) -> (WebBridgeServer, UInt16?)?
) {
    guard let (paced, maybePort) = startServer([0], 2, nil, nil), let port = maybePort else {
        check(false, "server with the default accept rate starts")
        return
    }
    defer { paced.stop() }
    let host = "127.0.0.1:\(port)"
    let budget = paced.maxConnections, rate = paced.acceptsPerSecond

    // The website's page load (hello, then heartbeats) fits in the burst;
    // three more than the budget must wait for three refills, so the run
    // cannot finish before 3/rate s whatever the machine's speed.
    do {
        let extra = 3
        var answered = 0
        let t0 = Date()
        var burstTime: TimeInterval = 0
        for i in 0..<(budget + extra) {
            let req = i % 2 == 0 ? rawRequest("GET", "/v1/hello", host: host)
                                 : rawRequest("POST", "/v1/quiet?ms=2500", host: host)
            if exchange(port, [req]).flatMap(parseReply)?.status == 200 { answered += 1 }
            if i == budget - 1 { burstTime = Date().timeIntervalSince(t0) }
        }
        let total = Date().timeIntervalSince(t0)
        let lowerBound = Double(extra) / Double(rate)
        check(answered == budget + extra && total >= lowerBound - 0.05 && total < lowerBound + 1.5,
              "default budget: \(budget) requests answered at once (\(f(burstTime * 1000, 0)) ms), "
              + "\(extra) more paced at \(rate)/s (all \(answered) in \(f(total, 2)) s, >= \(f(lowerBound, 2)) s)")
    }

    // Flood: 8 threads open a connection, send a refused-origin request and
    // drop it, as fast as they can. A short warm-up first, so the worker
    // threads' stacks are not counted as growth.
    let request = Array(rawRequest("POST", "/v1/quiet?ms=1", host: host, origin: "https://evil.example").utf8)
    func flood(_ seconds: TimeInterval) -> Int {
        let group = DispatchGroup()
        let lock = NSLock()
        var attempts = 0
        let end = Date(timeIntervalSinceNow: seconds)
        for _ in 0..<8 {
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                var n = 0
                while Date() < end {
                    if let fd = tcpConnect("127.0.0.1", port, timeout: 0.05) {
                        _ = sendAll(fd, request)
                        Darwin.close(fd)
                    }
                    n += 1
                }
                lock.lock(); attempts += n; lock.unlock()
            }
        }
        group.wait()
        return attempts
    }
    _ = flood(0.1)
    spinMain(timeout: 0.2) { false }
    let before = physFootprint()
    let acceptedBefore = paced.acceptedConnectionCount
    let t0 = Date()
    let attempts = flood(1.5)
    spinMain(timeout: 0.3) { false }
    let elapsed = Date().timeIntervalSince(t0)
    let accepted = paced.acceptedConnectionCount - acceptedBefore
    let after = physFootprint()
    let allowed = budget + Int(Double(rate) * elapsed) + 2
    check(accepted > 0 && accepted <= allowed,
          "flood of \(attempts) connection attempts in 1.5 s: \(accepted) accepted (budget allows <= \(allowed)), "
          + "the rest left in the kernel's backlog")
    // Throttled: ~10 accepts, a few hundred KB (mostly the flood's own
    // sockets and threads). With the throttle disabled this flood measured
    // ~4,200 accepts and +48 MB.
    check(after <= before + 1024 * 1024, "footprint under the flood \(kbDelta(before, after)) (< 1024 KB)")
}
