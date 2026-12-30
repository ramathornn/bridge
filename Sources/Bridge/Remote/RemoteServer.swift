import AppKit
import Network
import Observation
import SwiftTerm

/// Serves Bridge's tabs to a phone on the same network: a list of every tab, what each one last
/// said, and a way to type into it. Off until switched on, off again when Bridge quits, and it only
/// answers private (LAN) addresses that have entered the pairing code.
@MainActor
@Observable
final class RemoteServer {
    static let shared = RemoteServer()
    static let port: UInt16 = 7433
    private static let cookie = "bridge_remote"
    private static let tokensKey = "remote.pairedTokens"

    private(set) var isOn = false
    /// Six digits, new each time the server is switched on (and after repeated wrong guesses).
    private(set) var code = ""
    /// This Mac's address on the local network, when it has one.
    private(set) var address: String?
    private(set) var problem: String?

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var tokens = Set(UserDefaults.standard.stringArray(forKey: RemoteServer.tokensKey) ?? [])
    @ObservationIgnored private var misses = 0
    @ObservationIgnored private var claudeCache: [UUID: (at: Date, isClaude: Bool)] = [:]
    @ObservationIgnored private lazy var page: Data = {
        Bundle.main.url(forResource: "remote", withExtension: "html").flatMap { try? Data(contentsOf: $0) }
            ?? Data("Bridge remote page is missing from the app bundle.".utf8)
    }()

    /// What to open on the phone. Carries the pairing code so scanning the QR pairs in one step.
    var link: String? { address.map { "http://\($0):\(Self.port)/?code=\(code)" } }
    var plainLink: String? { address.map { "http://\($0):\(Self.port)" } }

    func toggle() { isOn ? stop() : start() }

    func start() {
        guard listener == nil else { return }
        problem = nil
        address = Self.localAddress()
        guard let address, let lan = IPv4Address(address) else { problem = "This Mac is not on a local network."; return }
        do {
            let params = NWParameters.tcp
            // Bound to the private LAN address alone: not to every interface, so a VPN, a tether or a
            // public address on another interface never carries it. Nothing here opens a router port.
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(lan), port: NWEndpoint.Port(rawValue: Self.port)!)
            params.acceptLocalOnly = true
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] c in MainActor.assumeIsolated { self?.accept(c) } }
            l.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    if case .failed(let error) = state {
                        self?.stop()
                        self?.problem = "Could not listen on port \(Self.port): \(error.localizedDescription)"
                    }
                }
            }
            l.start(queue: .main)
            listener = l
            newCode()
            isOn = true
        } catch {
            problem = "Could not listen on port \(Self.port): \(error.localizedDescription)"
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isOn = false
    }

    /// Forgets every paired phone; each has to enter the code again.
    func unpairAll() {
        tokens.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.tokensKey)
    }

    private func newCode() {
        var rng = SystemRandomNumberGenerator()
        code = String(format: "%06d", Int.random(in: 0..<1_000_000, using: &rng))
        misses = 0
    }

    // MARK: - Connections

    private func accept(_ c: NWConnection) {
        guard Self.isLocal(c.endpoint) else { c.cancel(); return }
        c.start(queue: .main)
        read(c, buffer: Data())
    }

    private func read(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self else { c.cancel(); return }
                var buf = buffer
                if let data { buf.append(data) }
                if let request = Request(buf) {
                    self.respond(to: request, on: c)
                } else if done || error != nil || buf.count > 262_144 {
                    c.cancel()
                } else {
                    self.read(c, buffer: buf)
                }
            }
        }
    }

    private struct Request {
        var method: String
        var path: String
        var query: [String: String] = [:]
        var headers: [String: String] = [:]
        var body = Data()

        /// Nil until the whole request (headers and declared body) has arrived.
        init?(_ data: Data) {
            guard let split = data.range(of: Data("\r\n\r\n".utf8)),
                  let head = String(data: data[data.startIndex..<split.lowerBound], encoding: .utf8) else { return nil }
            var lines = head.components(separatedBy: "\r\n")
            let first = lines.removeFirst().split(separator: " ")
            guard first.count >= 2 else { return nil }
            method = String(first[0])
            let target = String(first[1])
            let parts = target.split(separator: "?", maxSplits: 1)
            path = String(parts.first ?? "/")
            if parts.count > 1 {
                for pair in parts[1].split(separator: "&") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 { query[String(kv[0])] = String(kv[1]).removingPercentEncoding ?? String(kv[1]) }
                }
            }
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let length = Int(headers["content-length"] ?? "") ?? 0
            let rest = data[split.upperBound...]
            guard rest.count >= length else { return nil }
            body = Data(rest.prefix(length))
        }

        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:] }

        func cookie(_ name: String) -> String? {
            for part in (headers["cookie"] ?? "").split(separator: ";") {
                let kv = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                if kv.count == 2, kv[0] == name { return String(kv[1]) }
            }
            return nil
        }
    }

    private func send(_ c: NWConnection, status: String = "200 OK", type: String = "application/json", headers: [String] = [], body: Data) {
        var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nX-Frame-Options: DENY\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n"
        for h in headers { head += h + "\r\n" }
        head += "\r\n"
        c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
    }

    private func send(_ c: NWConnection, status: String = "200 OK", headers: [String] = [], json: [String: Any]) {
        send(c, status: status, headers: headers, body: (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8))
    }

    // MARK: - Routes

    private func respond(to r: Request, on c: NWConnection) {
        // The page is only ever reached by this Mac's LAN address. A request naming any other host is a
        // public site pointing its own domain at this address (DNS rebinding): refuse it.
        guard let address, r.headers["host"] == "\(address):\(Self.port)" else {
            return send(c, status: "403 Forbidden", json: ["error": "host"])
        }
        if r.method == "GET", r.path == "/" || r.path == "/index.html" {
            return send(c, type: "text/html; charset=utf-8", body: page)
        }
        if r.method == "POST", r.path == "/api/pair" { return pair(r, on: c) }

        guard let token = r.cookie(Self.cookie), tokens.contains(token) else {
            return send(c, status: "401 Unauthorized", json: ["error": "pair"])
        }
        // A custom header no cross-site form can set: keeps other pages from posting into the terminals.
        if r.method == "POST", r.headers["x-bridge"] != "1" {
            return send(c, status: "403 Forbidden", json: ["error": "forbidden"])
        }

        switch (r.method, r.path) {
        case ("GET", "/api/state"):
            send(c, json: ["mac": Host.current().localizedName ?? "Mac", "now": Date().timeIntervalSince1970,
                           "tabs": allTabs().map { summary($0.tab, folder: $0.folder) }])
        case ("GET", "/api/tab"):
            guard let found = find(r.query["id"]) else { return send(c, status: "404 Not Found", json: ["error": "gone"]) }
            send(c, json: detail(found.tab, folder: found.folder))
        case ("POST", "/api/send"):
            let body = r.json
            guard let found = find(body["id"] as? String) else { return send(c, status: "404 Not Found", json: ["error": "gone"]) }
            deliver(body, to: found.tab.activeSession.surface)
            send(c, json: ["ok": true])
        default:
            send(c, status: "404 Not Found", json: ["error": "not found"])
        }
    }

    private func pair(_ r: Request, on c: NWConnection) {
        guard let given = r.json["code"] as? String, !code.isEmpty, given == code else {
            if !code.isEmpty { misses += 1 }
            if misses >= 5 {
                // No more guesses: pairing stays shut until Remote is switched off and on at the Mac.
                code = ""
                problem = "Too many wrong pairing codes. Switch Remote off and on for a new code."
            }
            return send(c, status: "403 Forbidden", json: ["error": code.isEmpty ? "locked" : "code"])
        }
        misses = 0
        var rng = SystemRandomNumberGenerator()
        let token = (0..<4).map { _ in String(format: "%016llx", UInt64.random(in: 0...UInt64.max, using: &rng)) }.joined()
        tokens.insert(token)
        UserDefaults.standard.set(Array(tokens), forKey: Self.tokensKey)
        send(c, headers: ["Set-Cookie: \(Self.cookie)=\(token); Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict"], json: ["ok": true])
    }

    // MARK: - Tabs

    private func allTabs() -> [(tab: Tab, folder: String?)] {
        guard let app = NSApp.delegate as? AppDelegate else { return [] }
        let controllers: [MainWindowController] = app.mainWindows + [app.hotkeyWindow].compactMap { $0 }
        return controllers.flatMap { wc in wc.workspace.tabs.map { ($0, wc.workspace.folder(of: $0)?.name) } }
    }

    private func find(_ id: String?) -> (tab: Tab, folder: String?)? {
        guard let id, let uuid = UUID(uuidString: id) else { return nil }
        return allTabs().first { $0.tab.id == uuid }
    }

    /// Whether the session is running Claude Code. Checked every few seconds; the same pass keeps
    /// the session's activity feed (Claude's finished messages) current.
    private func isClaude(_ s: Session) -> Bool {
        if let hit = claudeCache[s.id], Date().timeIntervalSince(hit.at) < 4 { return hit.isClaude }
        let yes = ClaudeResume.detect(in: s.surface) != nil
        claudeCache[s.id] = (Date(), yes)
        if yes { s.activity.refresh(surface: s.surface) }
        return yes
    }

    private func summary(_ tab: Tab, folder: String?) -> [String: Any] {
        let s = tab.activeSession
        let claude = isClaude(s)
        let screen = s.surface.tailLines(scrollback: 0)
        let prompt = claude ? RemotePrompt.detect(in: screen) : nil

        let status: String
        if tab.status == .exited { status = "exited" }
        else if prompt != nil { status = "waiting" }
        else if tab.status == .working { status = "working" }
        else { status = "quiet" }

        var last = ""
        if let prompt { last = prompt.question }
        else if claude { last = s.activity.items.last { $0.kind == .reply }?.text ?? "" }
        else { last = screen.last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?.trimmingCharacters(in: .whitespaces) ?? "" }

        var out: [String: Any] = [
            "id": tab.id.uuidString, "title": tab.title, "kind": claude ? "claude" : "shell", "status": status,
            "unread": tab.sessions.contains { $0.status == .attention },
            "last": String(last.prefix(280)), "panes": tab.sessions.count,
        ]
        if let folder { out["folder"] = folder }
        if s.lastOutput > .distantPast { out["at"] = s.lastOutput.timeIntervalSince1970 }
        if let prompt {
            out["prompt"] = ["question": prompt.question, "options": prompt.options.map { ["key": $0.key, "label": $0.label] }]
        }
        return out
    }

    private func detail(_ tab: Tab, folder: String?) -> [String: Any] {
        let s = tab.activeSession
        // Reading it on the phone counts as having seen it: clear the Mac's attention mark too.
        for session in tab.sessions where session.status == .attention { session.status = .idle }
        if isClaude(s) { s.activity.refresh(surface: s.surface) }
        var out = summary(tab, folder: folder)
        var lines = s.surface.tailLines(scrollback: 300)
        while let l = lines.last, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        out["screen"] = lines.joined(separator: "\n")
        // While Claude is mid-turn, say so in its own words: the status line it keeps above its prompt
        // ("Levitating… (12s · 340 tokens)"), without the rest of the terminal around it.
        if out["kind"] as? String == "claude", tab.status == .working {
            let status = lines.suffix(16).last { $0.contains("…") && $0.contains("(") && $0.first.map { !$0.isLetter && !$0.isNumber } == true }
            out["live"] = status.map { String($0.drop { !$0.isLetter }) } ?? "Working…"
        }
        let kinds: [ActivityItem.Kind: String] = [.prompt: "asked", .reply: "said", .note: "note", .step: "step"]
        out["items"] = s.activity.items.suffix(240).map { item -> [String: Any] in
            var o: [String: Any] = ["kind": kinds[item.kind] ?? "note", "text": item.text]
            if let d = item.date { o["at"] = d.timeIntervalSince1970 }
            return o
        }
        out["now"] = Date().timeIntervalSince1970
        return out
    }

    private static let keys: [String: String] = [
        "esc": "\u{1b}", "ctrl-c": "\u{03}", "tab": "\t", "enter": "\r", "up": "\u{1b}[A", "down": "\u{1b}[B",
    ]

    private func deliver(_ body: [String: Any], to surface: TerminalSurface) {
        if let key = body["key"] as? String {
            if let seq = Self.keys[key] { surface.send(txt: seq) }
            else if key.count == 1, key.first?.isNumber == true { surface.send(txt: key) }   // a numbered answer
            return
        }
        guard let text = body["text"] as? String, !text.isEmpty else { return }
        surface.insertText(String(text.prefix(20_000)))
        // Claude Code needs a beat between a paste and the return that submits it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak surface] in surface?.submit() }
    }

    // MARK: - Network helpers

    /// Loopback, private IPv4 ranges, link-local and unique-local IPv6. Nothing routable.
    private static func isLocal(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        func v4(_ b: [UInt8]) -> Bool {
            b[0] == 10 || b[0] == 127 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
        }
        switch host {
        case .ipv4(let a): return v4([UInt8](a.rawValue))
        case .ipv6(let a):
            let b = [UInt8](a.rawValue)
            if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff { return v4(Array(b[12...])) }   // IPv4-mapped
            if b[0..<15].allSatisfy({ $0 == 0 }), b[15] == 1 { return true }                                    // ::1
            return (b[0] & 0xfe) == 0xfc || (b[0] == 0xfe && (b[1] & 0xc0) == 0x80)
        default: return false
        }
    }

    /// First private IPv4 address on an active interface (Wi-Fi or Ethernet).
    private static func localAddress() -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return nil }
        defer { freeifaddrs(first) }
        var found: String?
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  (ifa.ifa_flags & UInt32(IFF_UP)) != 0, (ifa.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            let name = String(cString: ifa.ifa_name)
            let isPrivate = ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || (ip.hasPrefix("172.") && (16...31).contains(Int(ip.split(separator: ".")[1]) ?? 0))
            guard isPrivate else { continue }
            if name.hasPrefix("en") { return ip }
            if found == nil { found = ip }
        }
        return found
    }
}

/// A numbered question on a Claude Code screen ("Do you want to proceed?  ❯ 1. Yes  2. … 3. No").
enum RemotePrompt {
    struct Found { var question: String; var options: [(key: String, label: String)] }

    private static let edge = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "│┃|╭╮╰╯─"))

    static func detect(in lines: [String]) -> Found? {
        let clean = lines.map { $0.trimmingCharacters(in: edge) }
        var i = clean.count - 1
        var skipped = 0
        // Step over the footer under the choices (blank rows, "Esc to cancel").
        while i >= 0, option(clean[i]) == nil {
            if !clean[i].isEmpty { skipped += 1; if skipped > 4 { return nil } }
            i -= 1
        }
        var options: [(key: String, label: String)] = []
        var cursor = false
        while i >= 0, let o = option(clean[i]) {
            options.insert((o.key, o.label), at: 0)
            cursor = cursor || o.cursor
            i -= 1
        }
        // Only a live menu has the selection arrow; a numbered list in ordinary output does not.
        guard cursor, options.count >= 2, options.enumerated().allSatisfy({ $0.element.key == String($0.offset + 1) }) else { return nil }
        while i >= 0, clean[i].isEmpty { i -= 1 }
        return Found(question: i >= 0 ? clean[i] : "Claude is asking", options: options)
    }

    private static func option(_ line: String) -> (key: String, label: String, cursor: Bool)? {
        var rest = Substring(line)
        var cursor = false
        if let f = rest.first, "❯›>".contains(f) { cursor = true; rest = rest.dropFirst().drop { $0 == " " } }
        guard let digit = rest.first, digit.isNumber, rest.dropFirst().hasPrefix(". ") else { return nil }
        let label = rest.dropFirst(3).trimmingCharacters(in: .whitespaces)
        return label.isEmpty ? nil : (String(digit), label, cursor)
    }
}

extension TerminalSurface {
    /// The live screen as text, preceded by up to `scrollback` lines of history.
    func tailLines(scrollback: Int) -> [String] {
        guard let snap = terminalContentSnapshot(region: .history(maximumScrollbackRows: scrollback > 0 ? scrollback : -1)) else { return [] }
        return snap.rows.map { row in
            var text = row.text
            while text.last == " " || text.last == "\0" { text.removeLast() }
            return text.replacingOccurrences(of: "\0", with: " ")
        }
    }
}
