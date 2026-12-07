// The website quiet bridge: the HTTP protocol, as pure functions.
//
// Why this exists: the Clacktile website has a playable keyboard that makes
// the same sounds as the app. With the app running, every keystroke on that
// page would sound twice (the page and the app). So while the page is on
// screen and focused it sends heartbeats to the app over loopback HTTP, and
// while heartbeats arrive the app stays silent (site/assets/js/bridge.js is
// the other side of this contract):
//
//   GET  /v1/hello           -> {"app":"clacktile","api":1,"version":"1.0.1","quiet":false}
//   POST /v1/quiet?ms=2500   -> {"app":"clacktile","quiet":true,"ms":2500}   (every second)
//   POST /v1/quiet?ms=0      -> {"app":"clacktile","quiet":false,"ms":0}     (page hidden/left)
//   OPTIONS on either path   -> 204 + CORS preflight headers
//
// A heartbeat only ever *extends* a short quiet window (clamped to
// `maxQuietMilliseconds`), so a page that vanishes without saying goodbye
// (crash, closed lid, killed tab) costs at most a few seconds of silence.
//
// Why pure: everything that decides what a byte sequence means lives here,
// with no sockets, clocks or threads, so the bench can drive every rule
// (and every partial-input cut point) deterministically. WebBridgeServer
// only moves bytes and applies the returned action.
//
// Security model (the listener is reachable by every local process and, via
// the browser, by every web page the user opens):
//  * The server binds 127.0.0.1 only, so nothing off this Mac can connect.
//  * Host must be exactly 127.0.0.1:<port> or localhost:<port>. A DNS
//    rebinding attack (evil.example resolving to 127.0.0.1) arrives with
//    Host: evil.example:<port> and is refused with 403.
//  * Origin is required and must be on a fixed allowlist (the production
//    site, plus http://localhost and http://127.0.0.1 for local preview).
//    Anything else, including "null" (sandboxed iframes, file://) and
//    look-alikes such as http://localhost.evil.example, gets 403 *without*
//    any Access-Control-* header, so a browser never lets the page read it.
//    A non-browser local process can forge Origin, but it can already do far
//    more than mute a key-click app, and the worst it can do here is ask for
//    5 s of silence at a time.
//  * Strict, small parser: request line and header lines are validated byte
//    by byte, header block <= 8 KB (431 above), body <= 1 KB (413 above) and
//    ignored, Transfer-Encoding refused outright (400) so there is never a
//    question of how a body is framed (no request smuggling ambiguity),
//    duplicate Host/Origin/Content-Length refused (400). Every response is
//    `Connection: close`: one request per connection, no keep-alive state.
//  * JSON is built by hand with full string escaping (the version string is
//    the only non-constant text), so the output is always valid JSON.
//
// Threading: none. Every function here is pure and may run on any thread;
// WebBridgeServer calls it on its own serial queue.

import Foundation

public enum WebBridge {
    // MARK: Constants (part of the contract with site/assets/js/bridge.js)

    /// Tried in order; the first one that can be bound wins. The site tries
    /// the same list, so a second copy of the app (or another program on
    /// 41917) just moves us to the next one.
    public static let ports: [UInt16] = [41917, 41918, 41919]
    /// Upper bound for one quiet request. The site asks for 2500 ms once a
    /// second; anything larger is clamped so no request can mute the app for
    /// long.
    public static let maxQuietMilliseconds = 5000
    /// Request line + headers + the blank line, in bytes.
    public static let maxHeaderBytes = 8192
    /// Declared request body (Content-Length); read and ignored.
    public static let maxBodyBytes = 1024
    /// Reported by /v1/hello as "api"; bumped only for incompatible changes.
    public static let apiVersion = 1

    /// The production website's origin (exact string match).
    public static let productionOrigin = "https://clacktile.tirthjivani.in"

    public static let helloPath = "/v1/hello"
    public static let quietPath = "/v1/quiet"

    // MARK: Types

    /// What the server must do besides sending the response.
    public enum Action: Equatable, Sendable {
        case none
        /// Stay silent for this many milliseconds from now (0 = end quiet now).
        /// Already clamped to 0...maxQuietMilliseconds.
        case quiet(milliseconds: Int)
    }

    public struct HeaderField: Equatable, Sendable {
        public let name: String
        public let value: String
    }

    /// A complete HTTP/1.1 response, ready to write to the socket.
    public struct Response: Sendable {
        public let status: Int
        /// In wire order (diagnostics and tests).
        public let headers: [HeaderField]
        public let body: Data
        public let action: Action
        /// Status line + headers + blank line + body.
        public let data: Data

        /// First header with this name (case-insensitive), or nil.
        public func header(_ name: String) -> String? {
            let lower = name.lowercased()
            return headers.first { $0.name.lowercased() == lower }?.value
        }

        public var bodyText: String { String(decoding: body, as: UTF8.self) }
    }

    public enum Outcome: Sendable {
        /// The header block, or the body it declares, is not complete yet.
        case needMore
        case respond(Response)

        public var response: Response? {
            if case .respond(let r) = self { return r }
            return nil
        }
    }

    // MARK: Policy checks (public so tests and the docs can point at them)

    /// Exactly the production site, or http://localhost / http://127.0.0.1
    /// with an optional 1-5 digit port (1...65535). Case-sensitive: browsers
    /// serialise origins in lowercase, so anything else is not a browser.
    public static func isAllowedOrigin(_ origin: String) -> Bool {
        if origin == productionOrigin { return true }
        for base in ["http://localhost", "http://127.0.0.1"] where origin.hasPrefix(base) {
            let rest = origin.dropFirst(base.count)
            if rest.isEmpty { return true }
            guard rest.first == ":" else { return false }
            return isPortNumber(rest.dropFirst(), allowZero: false)
        }
        return false
    }

    /// Host must name this listener on loopback: "127.0.0.1:<port>" or
    /// "localhost:<port>" (case-insensitive). Anything else is either a DNS
    /// rebinding attempt or not a request meant for us.
    public static func isAllowedHost(_ host: String, localPort: UInt16) -> Bool {
        let lower = host.lowercased()
        return lower == "127.0.0.1:\(localPort)" || lower == "localhost:\(localPort)"
    }

    // MARK: The handler

    /// Interprets the bytes received so far on one connection.
    ///
    /// - Parameters:
    ///   - received: everything read from the connection, from its first byte.
    ///   - localPort: the port this listener is bound to (Host check).
    ///   - version: the app's marketing version, reported by /v1/hello.
    ///   - isQuiet: whether a quiet window is running now (/v1/hello).
    /// - Returns: `.needMore` while the request is incomplete, otherwise the
    ///   response to send (after which the connection is closed) and the
    ///   action to apply.
    public static func handle(_ received: Data, localPort: UInt16, version: String, isQuiet: Bool) -> Outcome {
        let bytes = [UInt8](received)

        // 1. Find the end of the header block, within the size limit.
        guard let headerEnd = findHeaderEnd(bytes) else {
            if bytes.count >= maxHeaderBytes {
                return .respond(error(431, "headers too large", cors: nil))
            }
            return .needMore
        }

        // 2. Split into lines (CRLF only; a bare CR or LF is malformed).
        guard let lines = splitLines(bytes[0..<(headerEnd - 4)]), let requestLine = lines.first else {
            return .respond(error(400, "malformed request", cors: nil))
        }
        guard let request = parseRequestLine(requestLine) else {
            return .respond(error(400, "malformed request line", cors: nil))
        }

        // 3. Header fields.
        var fields: [(name: String, value: String)] = []
        fields.reserveCapacity(lines.count - 1)
        for line in lines.dropFirst() {
            guard let field = parseHeaderLine(line) else {
                return .respond(error(400, "malformed header", cors: nil))
            }
            fields.append(field)
        }
        func values(_ name: String) -> [String] { fields.filter { $0.name == name }.map(\.value) }
        let hosts = values("host"), origins = values("origin"), lengths = values("content-length")
        guard hosts.count <= 1, origins.count <= 1, lengths.count <= 1 else {
            return .respond(error(400, "duplicate header", cors: nil))
        }
        // From here on an allowed Origin gets CORS headers on every
        // response, errors included, so the page can see why it failed.
        let origin = origins.first
        let cors = origin.flatMap { isAllowedOrigin($0) ? $0 : nil }

        // 4. Body framing: Content-Length only.
        if !values("transfer-encoding").isEmpty {
            return .respond(error(400, "transfer-encoding not supported", cors: cors))
        }
        var bodyLength = 0
        if let raw = lengths.first {
            guard !raw.isEmpty, raw.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
                return .respond(error(400, "bad content-length", cors: cors))
            }
            // More digits than the limit has can only be over the limit
            // (and must not overflow Int).
            guard raw.utf8.count <= 6, let n = Int(raw), n <= maxBodyBytes else {
                return .respond(error(413, "body too large", cors: cors))
            }
            bodyLength = n
        }
        if bytes.count < headerEnd + bodyLength { return .needMore }

        // 5. Who is asking.
        guard let host = hosts.first, isAllowedHost(host, localPort: localPort) else {
            return .respond(error(403, "forbidden host", cors: cors))
        }
        guard cors != nil else {
            // Missing or not allowlisted: no Access-Control-* at all.
            return .respond(error(403, "forbidden origin", cors: nil))
        }

        // 6. Route.
        let path: String
        let query: Substring
        if let q = request.target.firstIndex(of: "?") {
            path = String(request.target[..<q])
            query = request.target[request.target.index(after: q)...]
        } else {
            path = request.target
            query = ""
        }
        let allow: String
        switch path {
        case helloPath: allow = "GET, OPTIONS"
        case quietPath: allow = "POST, OPTIONS"
        default: return .respond(error(404, "not found", cors: cors))
        }

        if request.method == "OPTIONS" {
            return .respond(makeResponse(204, json: nil, cors: cors, extra: [
                HeaderField(name: "Access-Control-Allow-Methods", value: "GET, POST, OPTIONS"),
                HeaderField(name: "Access-Control-Allow-Headers", value: "Content-Type"),
                HeaderField(name: "Access-Control-Max-Age", value: "600"),
            ]))
        }
        switch (path, request.method) {
        case (helloPath, "GET"):
            let json = "{\"app\":\"clacktile\",\"api\":\(apiVersion),\"version\":\(jsonString(version)),"
                + "\"quiet\":\(isQuiet)}"
            return .respond(makeResponse(200, json: json, cors: cors))
        case (quietPath, "POST"):
            guard let ms = quietMilliseconds(query: query) else {
                return .respond(error(400, "ms must be a non-negative integer", cors: cors))
            }
            let json = "{\"app\":\"clacktile\",\"quiet\":\(ms > 0),\"ms\":\(ms)}"
            return .respond(makeResponse(200, json: json, cors: cors, action: .quiet(milliseconds: ms)))
        default:
            return .respond(error(405, "method not allowed", cors: cors,
                                  extra: [HeaderField(name: "Allow", value: allow)]))
        }
    }

    // MARK: - Parsing helpers

    private static let crlfcrlf: [UInt8] = [13, 10, 13, 10]

    /// Index just past the first CRLFCRLF, searched only where the result can
    /// stay within `maxHeaderBytes`.
    private static func findHeaderEnd(_ bytes: [UInt8]) -> Int? {
        let limit = min(bytes.count, maxHeaderBytes)
        guard limit >= 4 else { return nil }
        var i = 0
        while i + 4 <= limit {
            if bytes[i + 3] != 10 {
                i += 1
                continue
            }
            if bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 { return i + 4 }
            i += 1
        }
        return nil
    }

    /// Splits on CRLF. nil if a CR or LF appears anywhere else.
    private static func splitLines(_ block: ArraySlice<UInt8>) -> [ArraySlice<UInt8>]? {
        var lines: [ArraySlice<UInt8>] = []
        var start = block.startIndex
        var i = block.startIndex
        while i < block.endIndex {
            let b = block[i]
            if b == 13 {
                guard i + 1 < block.endIndex, block[i + 1] == 10 else { return nil }
                lines.append(block[start..<i])
                i += 2
                start = i
            } else if b == 10 {
                return nil
            } else {
                i += 1
            }
        }
        lines.append(block[start..<block.endIndex])
        return lines
    }

    /// RFC 9110 token characters (method and header names).
    private static func isTokenChar(_ b: UInt8) -> Bool {
        switch b {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
        case UInt8(ascii: "!"), UInt8(ascii: "#"), UInt8(ascii: "$"), UInt8(ascii: "%"), UInt8(ascii: "&"),
             UInt8(ascii: "'"), UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "."),
             UInt8(ascii: "^"), UInt8(ascii: "_"), UInt8(ascii: "`"), UInt8(ascii: "|"), UInt8(ascii: "~"):
            return true
        default: return false
        }
    }

    private struct RequestLine {
        let method: String
        let target: String
    }

    /// METHOD SP origin-form-target SP HTTP/1.0|HTTP/1.1, single spaces.
    private static func parseRequestLine(_ line: ArraySlice<UInt8>) -> RequestLine? {
        let parts = line.split(separator: 0x20, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let method = parts[0], target = parts[1], version = parts[2]
        guard !method.isEmpty, method.allSatisfy(isTokenChar) else { return nil }
        // Origin-form only ("/path?query"): visible ASCII, no spaces.
        guard target.first == UInt8(ascii: "/"), target.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { return nil }
        let v = String(decoding: version, as: UTF8.self)
        guard v == "HTTP/1.1" || v == "HTTP/1.0" else { return nil }
        return RequestLine(method: String(decoding: method, as: UTF8.self),
                           target: String(decoding: target, as: UTF8.self))
    }

    /// "name: value" with a token name (no whitespace before the colon, no
    /// obsolete line folding) and a value of visible characters, spaces,
    /// tabs or obs-text. Name lowercased; value trimmed of spaces and tabs.
    private static func parseHeaderLine(_ line: ArraySlice<UInt8>) -> (name: String, value: String)? {
        guard let colon = line.firstIndex(of: UInt8(ascii: ":")) else { return nil }
        let name = line[line.startIndex..<colon]
        guard !name.isEmpty, name.allSatisfy(isTokenChar) else { return nil }
        var value = line[line.index(after: colon)...]
        while let f = value.first, f == 0x20 || f == 0x09 { value = value.dropFirst() }
        while let l = value.last, l == 0x20 || l == 0x09 { value = value.dropLast() }
        guard value.allSatisfy({ $0 == 0x09 || ($0 >= 0x20 && $0 != 0x7F) }) else { return nil }
        let lowerName = String(decoding: name, as: UTF8.self).lowercased()
        // ISO Latin-1 maps every byte, so obs-text never fails to decode
        // (and never matches an allowlist entry either).
        let text = String(bytes: value, encoding: .isoLatin1) ?? ""
        return (lowerName, text)
    }

    /// 1-5 ASCII digits; 1...65535 (or 0...65535 with allowZero).
    private static func isPortNumber(_ s: Substring, allowZero: Bool) -> Bool {
        guard (1...5).contains(s.utf8.count), s.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let n = Int(s) else { return false }
        return n <= 65535 && (allowZero || n >= 1)
    }

    /// The single `ms` parameter: ASCII digits only (so no sign, no
    /// fraction), clamped to 0...maxQuietMilliseconds. nil when missing,
    /// repeated, empty or not a non-negative integer. Other parameters are
    /// ignored (a cache-buster, say).
    private static func quietMilliseconds(query: Substring) -> Int? {
        var found: Int?
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv[0] == "ms" else { continue }
            guard found == nil, kv.count == 2 else { return nil }
            let digits = kv[1]
            guard !digits.isEmpty, digits.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
            // Any value with more digits than Int can hold is a very large
            // non-negative integer: clamp it like any other.
            let n = digits.utf8.count > 9 ? Int.max : (Int(digits) ?? Int.max)
            found = min(n, maxQuietMilliseconds)
        }
        return found
    }

    // MARK: - Building responses

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Content Too Large"
        case 431: return "Request Header Fields Too Large"
        default: return "Error"
        }
    }

    private static func error(_ status: Int, _ message: String, cors: String?,
                              extra: [HeaderField] = []) -> Response {
        makeResponse(status, json: "{\"error\":\(jsonString(message))}", cors: cors, extra: extra)
    }

    /// Every response: no-store, close, nosniff; JSON body with its length
    /// (a 204 has neither body nor Content-Type nor Content-Length, as
    /// RFC 9110 requires). CORS headers only when `cors` is an allowlisted
    /// origin.
    private static func makeResponse(_ status: Int, json: String?, cors: String?,
                                     extra: [HeaderField] = [], action: Action = .none) -> Response {
        let body = Data((json ?? "").utf8)
        var headers: [HeaderField] = []
        if status != 204 {
            headers.append(HeaderField(name: "Content-Type", value: "application/json; charset=utf-8"))
            headers.append(HeaderField(name: "Content-Length", value: String(body.count)))
        }
        headers.append(HeaderField(name: "Cache-Control", value: "no-store"))
        headers.append(HeaderField(name: "Connection", value: "close"))
        headers.append(HeaderField(name: "X-Content-Type-Options", value: "nosniff"))
        if let cors {
            headers.append(HeaderField(name: "Access-Control-Allow-Origin", value: cors))
            headers.append(HeaderField(name: "Vary", value: "Origin"))
            headers.append(HeaderField(name: "Access-Control-Allow-Private-Network", value: "true"))
        }
        headers.append(contentsOf: extra)

        var head = "HTTP/1.1 \(status) \(reason(status))\r\n"
        for h in headers { head += "\(h.name): \(h.value)\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        if status != 204 { data.append(body) }
        return Response(status: status, headers: headers, body: status == 204 ? Data() : body,
                        action: action, data: data)
    }

    /// A JSON string literal: quotes, backslash and every control character
    /// escaped (RFC 8259), everything else passed through as UTF-8.
    static func jsonString(_ s: String) -> String {
        var out = "\""
        out.reserveCapacity(s.utf8.count + 2)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F
                || scalar.value == 0x2028 || scalar.value == 0x2029:
                // DEL and the JS line separators are legal JSON, but
                // escaping them keeps the output safe to embed anywhere.
                out += String(format: "\\u%04X", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }
}
