// Agent hub: coding agents on this Mac and on the machines in Fleet talk to the user and to each other, through this app.
//
// Nothing runs for it on those machines but rtool (github.com/ddalcu/rtool, src/hub.zig there). An agent joins with
// `~/.rtool/bin/rtool join <name>` (or iTherm joins one it launched or found, from Fleet) and sends with `rtool send`;
// rtool keeps who joined and what they sent in ~/.rtool there. Every 3 s iTherm reads each machine's log from where it left
// off (sync, over the rtool session Fleet keeps), so what agents send while iTherm or this Mac is away arrives when it's
// back. It keeps the messages 30 days in SQLite (HubDB) and hands each to its recipients (deliver): pasted into the agent's
// tmux pane by rtool, typed into the iTherm tab it runs in (rtool join told the tab which agent it is, even over ssh), or
// left in its inbox (rtool inbox). Not while Claude Code waits on a prompt, which typing would answer.
// The user chats with them in Fleet's Messages (the web chat's page, talking to the hub through WebKit), or from a phone
// in the web chat (/ui on the network port, behind a key of the user's own): a main room for all, and one channel per agent.
import Foundation
import CryptoKit
import Network
import SQLite3
import SystemConfiguration

// MARK: - HTTP: just enough for the web chat and the web sharing

struct HTTPRequest {
    let method: String, path: String, query: [String: String], headers: [String: String], body: Data

    /// nil until the whole request is in.
    init?(_ d: Data) {
        guard let end = d.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: d[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        var h: [String: String] = [:]
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") { h[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) }
        }
        let n = max(0, Int(h["content-length"] ?? "") ?? 0)  // a negative one would make the body's range invalid, a crash
        guard d.count - end.upperBound >= n else { return nil }
        let first = lines[0].split(separator: " "), url = URLComponents(string: first.count > 1 ? String(first[1]) : "")
        method = first.first.map(String.init) ?? ""; path = url?.path ?? ""; headers = h
        query = Dictionary((url?.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { a, _ in a }
        body = Data(d[end.upperBound..<end.upperBound + n])
    }
}

/// Reads one request from c (started on the main queue), up to limit bytes, and hands it to handle. One that sends nothing
/// for 30 s is dropped: else anyone who reaches the port could hold connections open until the app has none left.
func httpServe(_ c: NWConnection, limit: Int, _ handle: @escaping (HTTPRequest, NWConnection) -> Void) {
    var data = Data(), chunks = 0
    func next() {
        let n = chunks
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { if chunks == n { c.cancel() } }
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { chunk, _, done, error in
            chunks += 1
            if let chunk { data.append(chunk) }
            if let r = HTTPRequest(data) { handle(r, c) } else if done || error != nil || data.count > limit { c.cancel() } else { next() }
        }
    }
    next()
}

func httpReply(_ c: NWConnection, _ status: String, _ type: String = "text/plain", _ body: Data = Data(), headers: String = "") {
    let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\(headers)\r\n"
    c.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
}

// MARK: - Hub

final class Hub {
    static let shared = Hub()
    static let webPort: UInt16 = 7778
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "hubEnabled") }
    /// How agents run rtool: the same path on every machine (Fleet links it to the bundled one on this Mac).
    static let rtool = "~/.rtool/bin/rtool"

    /// What the app around the hub gives it: the machines (Fleet's, "" this Mac first), a tool call on one, the terminal an
    /// agent ("name@host") announced itself in, a tab on a machine, and the Fleet page.
    var machines: () -> [String] = { [] }
    var call: (_ machine: String, _ tool: String, _ args: [String: Any], _ done: @escaping (String?, String?) -> Void) -> Void = { _, _, _, done in done(nil, "no rtool") }
    var terminal: (String) -> Term? = { _ in nil }
    var openTab: (String) -> Void = { _ in }
    var fleetPage = "", fleetJSON: () -> Data = { Data("{}".utf8) }

    final class Agent {
        let machine: String, name: String  // machine: Fleet's name for it, "" this Mac
        var host = "", tags: [String] = [], program = "", folder = "", tty = "", pane = "", pid = 0
        var alive = false, state = "", status = ""  // state: Claude Code's working, waiting or idle; status: what it's doing
        var delivering = false
        init(machine: String, name: String) { self.machine = machine; self.name = name }
        var key: String { "\(machine)|\(name)" }  // whom messages are for: outlives its process, as the name does
        var place: String { "\(program.isEmpty ? "agent" : program) on \(Hub.name(machine))" }
    }

    /// kind: message, or report (a task's result: replyTo is the task).
    struct Message { let id: Int, time: Date, kind: String, from: String, fromKey: String, place: String, to: String, replyTo: Int?, text: String }

    private(set) var agents: [Agent] = []
    private(set) var error: String?
    private var cursors = UserDefaults.standard.dictionary(forKey: "hubCursors") as? [String: Int] ?? [:]  // machine: the last log line read
    private var syncing: Set<String> = [], timer: Timer?, webListener: NWListener?, shown = ""
    private lazy var db = HubDB()
    private var viewers: [(id: Int, after: Int, reply: (Data?) -> Void)] = [], viewerID = 0  // the chat's polls, held until something changes

    /// A message to all also lands in the main room, which is the user's: as a recipient "all" whose key is the user's.
    static let room = (name: "all", key: "user")

    /// The web chat's key, which the user picks in Settings ("" turns the web chat off).
    var webKey: String { UserDefaults.standard.string(forKey: "hubWebKey") ?? "" }

    static func name(_ machine: String) -> String { machine.isEmpty ? "this Mac" : machine }

    // MARK: On and off

    /// Runs what the settings ask for: reading the machines' logs, and the web chat's port.
    func update() {
        if Hub.enabled, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.tick() }
            Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in self?.db.expire() }
            tick()
        } else if !Hub.enabled, let t = timer {
            t.invalidate(); timer = nil
            agents = []
        }
        let chat = Hub.enabled && !webKey.isEmpty
        if !chat, let l = webListener { l.cancel(); webListener = nil }
        if chat, webListener == nil { webListener = listen(Hub.webPort) }
        changed()
    }

    private func listen(_ port: UInt16) -> NWListener? {
        let p = NWParameters.tcp
        p.allowLocalEndpointReuse = true
        guard let l = NWEndpoint.Port(rawValue: port).flatMap({ try? NWListener(using: p, on: $0) }) else { error = "Port \(port) can't be opened."; return nil }
        l.newConnectionHandler = { [weak self] c in
            c.start(queue: .main)
            httpServe(c, limit: 1 << 16) { r, c in
                if r.path == "/ui" || r.path.hasPrefix("/ui/") { self?.web(r, c) } else { httpReply(c, "404 Not Found") }
            }
        }
        l.stateUpdateHandler = { [weak self] s in
            if case .failed(let e) = s { self?.error = "Port \(port): \(e.localizedDescription)"; self?.changed() }
        }
        l.start(queue: .main)
        error = nil
        return l
    }

    private func changed() {
        let v = viewers; viewers = []
        for w in v { w.reply(state(after: w.after)) }
    }

    // MARK: Reading the machines

    /// Asks each machine for what its agents sent since last time, and who is there; then hands out what waits.
    private func tick() {
        let roster = agents.filter(\.alive).map { a in
            ([a.name, a.place] + a.tags.map { "#" + $0 } + (a.status.isEmpty ? [] : ["— " + a.status])).joined(separator: "  ")
        }.joined(separator: "\n") + "\n"
        for m in machines() where !syncing.contains(m) {
            syncing.insert(m)
            call(m, "sync", ["after": cursors[m] ?? 0, "roster": roster]) { [weak self] text, _ in
                guard let self else { return }
                syncing.remove(m)
                if let text, let v = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] { synced(m, v) }
                pump()
            }
        }
    }

    private func synced(_ m: String, _ v: [String: Any]) {
        let host = v["host"] as? String ?? ""
        var here: [String] = []
        for d in v["agents"] as? [[String: Any]] ?? [] {
            guard let name = d["name"] as? String else { continue }
            let a = agents.first { $0.machine == m && $0.name == name } ?? { let a = Agent(machine: m, name: name); agents.append(a); return a }()
            a.host = host; a.program = d["program"] as? String ?? ""; a.folder = d["cwd"] as? String ?? ""
            a.tty = d["tty"] as? String ?? ""; a.pane = d["pane"] as? String ?? ""; a.pid = d["pid"] as? Int ?? 0
            a.alive = d["alive"] as? Bool ?? false; a.state = d["state"] as? String ?? ""
            a.status = d["doing"] as? String ?? (a.alive ? "" : "exited")
            a.tags = d["tags"] as? [String] ?? []
            here.append(name)
        }
        agents.removeAll { $0.machine == m && !here.contains($0.name) }  // left
        agents.sort { ($0.machine, $0.name) < ($1.machine, $1.name) }
        let entries = (v["entries"] as? [[String: Any]] ?? []).sorted { ($0["seq"] as? Int ?? 0) < ($1["seq"] as? Int ?? 0) }
        let last = v["last"] as? Int ?? 0
        if last < cursors[m] ?? 0 { cursors[m] = 0 }  // its log started over
        for e in entries {
            receive(m, e)
            cursors[m] = e["seq"] as? Int ?? cursors[m]
        }
        if !entries.isEmpty { UserDefaults.standard.set(cursors, forKey: "hubCursors") }
        // Only redraw for what shows: who's there and what they do, and new messages.
        let now = agents.map { "\($0.key) \($0.alive) \($0.state) \($0.status) \($0.tags)" }.joined(separator: "\n")
        if now != shown || !entries.isEmpty { shown = now; changed() }
    }

    /// A line of a machine's log: what an agent there sent.
    private func receive(_ m: String, _ e: [String: Any]) {
        let name = e["from"] as? String ?? "?", text = e["text"] as? String ?? "", re = e["re"] as? Int
        let time = Date(timeIntervalSince1970: TimeInterval(e["time"] as? Int ?? 0))
        let from = agents.first { $0.machine == m && $0.name == name } ?? Agent(machine: m, name: name)  // it may have left since
        if e["kind"] as? String == "report" {
            let task = re.flatMap { db.message($0) }
            post("report", from, [task.map { ($0.from, $0.fromKey) } ?? ("user", "user")], text, replyTo: re, time: time)
            return
        }
        let to = (e["to"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        if to == "user" || to == "@user" { post("message", from, [("user", "user")], text, replyTo: re, time: time); return }
        let room = Hub.isRoom(to), targets = room ? reach(Hub.tags(text), from: from) : recipients(to, from)
        if !room && targets.isEmpty {
            return note(from, "Nothing of yours went out: no agent that takes messages is \(to). \(Hub.rtool) who lists who's on the hub.", re)
        }
        if !targets.isEmpty && runaway(re) {
            return note(from, "Not sent: that thread is agents answering each other, long enough. Stop here unless the user asks for more.", re)
        }
        post("message", from, (room ? [Hub.room] : []) + targets.map { ($0.name, $0.key) }, text, replyTo: re, time: time)
    }

    /// Keeps a message, waiting for each of its recipients.
    @discardableResult private func post(_ kind: String, _ from: Agent, _ to: [(name: String, key: String)], _ text: String, replyTo: Int?, time: Date = Date()) -> Int {
        db.add(kind, from.name, from.key, from.place, to, text, replyTo, time: time)
    }

    /// A word from the hub itself to one agent.
    private func note(_ a: Agent, _ text: String, _ replyTo: Int? = nil) {
        db.add("message", "hub", "hub", "iTherm", [(a.name, a.key)], text, replyTo)
    }

    // MARK: Delivering

    /// Hands each agent what waits for it, all at once: pasted into its tmux pane, typed into its iTherm tab, or into its inbox.
    private func pump() {
        for a in agents where a.alive && !a.delivering {
            let waiting = db.pending(a.key)
            guard !waiting.isEmpty else { continue }
            let term = terminal("\(a.name)@\(a.host)"), text = Hub.typed(waiting)
            let mode = !a.pane.isEmpty ? "paste" : term != nil ? "record" : "inbox"
            a.delivering = true
            var args: [String: Any] = ["name": a.name, "mode": mode, "id": waiting.last!.id, "text": text,
                                       "from": Set(waiting.map(\.from)).sorted().joined(separator: ", ")]
            if waiting.count == 1, let r = waiting[0].replyTo { args["re"] = r }
            call(a.machine, "deliver", args) { [weak self] reply, _ in
                guard let self else { return }
                a.delivering = false
                let result = reply.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }?["result"] as? String
                switch result {
                case "pasted", "inbox": db.done(a.key, waiting.map(\.id))
                case "recorded": term?.type(text); db.done(a.key, waiting.map(\.id))
                case "gone": a.alive = false
                default: return  // busy, or no answer: next time
                }
                changed()
            }
        }
    }

    /// Messages as an agent reads them, typed in.
    static func typed(_ ms: [Message]) -> String {
        ms.map { m in
            let about = m.kind == "report" ? ", result of #\(m.replyTo ?? 0)" : m.replyTo.map { ", answering #\($0)" } ?? ""
            return "[hub #\(m.id) from \(m.from)\(about)] \(m.text)"
        }.joined(separator: "\n\n") + "\n(Answer with \(rtool) send <to> \"…\" --re <id>)"
    }

    // MARK: Agents, from Fleet

    /// Takes an agent off the hub, on its machine too.
    func remove(_ a: Agent) {
        call(a.machine, "leave", ["name": a.name]) { _, _ in }
        agents.removeAll { $0 === a }
        changed()
    }

    /// Welcomes an agent iTherm joined (it didn't run join itself, so it hasn't read how the hub works): the first thing
    /// typed in, once it's up.
    func welcome(machine: String, name: String, text: String) {
        db.add("message", "hub", "hub", "iTherm", [(name, "\(machine)|\(name)")], text, nil)
        changed()
    }

    /// Agents a message to `to` reaches: a name (or name@machine), #tag or all, among those there, not the sender.
    private func recipients(_ to: String, _ from: Agent?) -> [Agent] {
        let norm = to.hasPrefix("@") ? String(to.dropFirst()) : to
        return agents.filter { b in
            b !== from && b.alive
                && (norm == "all" || b.name == norm || "\(b.name)@\(Hub.name(b.machine))" == norm
                    || (norm.hasPrefix("#") && b.tags.contains(String(norm.dropFirst()))))
        }
    }

    /// Agents @agent, #tag and @all targets reach, each once, not the sender.
    func reach(_ targets: [String], from: Agent? = nil) -> [Agent] {
        var seen = Set<ObjectIdentifier>()
        return targets.flatMap { recipients($0.trimmingCharacters(in: .whitespaces), from) }.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// Whether replying to replyTo would make a thread of more than 6 messages between agents alone: agents thanking each other forever.
    private func runaway(_ replyTo: Int?) -> Bool {
        var id = replyTo, n = 0
        while let i = id, let m = db.message(i), m.from != "user" {
            n += 1
            if n >= 6 { return true }
            id = m.replyTo
        }
        return false
    }

    static func isRoom(_ to: String) -> Bool { ["all", "@all"].contains(to.trimmingCharacters(in: .whitespaces)) }

    /// The @name, #tag and @all tags in a text.
    static func tags(_ text: String) -> [String] {
        text.split(whereSeparator: { !($0.isLetter || $0.isNumber || "@#-_".contains($0)) }).filter { $0.first == "@" || $0.first == "#" }.map(String.init)
    }

    /// The user's message from the chat to an agent or all; nil once sent, else why it wasn't.
    private func sendFromUser(to target: String, text: String) -> String? {
        // Every agent can read the room; a post to all (the Main room) is sent, to answer, only to the agents it tags.
        let room = Hub.isRoom(target), to = reach(room ? Hub.tags(text) : [target])
        guard room || !to.isEmpty else { return "No agent is \(target) now." }
        db.add("message", "user", "user", "iTherm", (room ? [Hub.room] : []) + to.map { ($0.name, $0.key) }, text, nil)
        changed()
        pump()
        return nil
    }

    // MARK: Web chat

    /// GET /ui the chat, /ui/fleet the Fleet page; their calls (chat) with the key (Authorization: Bearer, percent-encoded,
    /// no cookie: no other page can use it). Anyone on the network can try: the key is all that keeps them out.
    private func web(_ r: HTTPRequest, _ c: NWConnection) {
        if r.method == "GET", r.path == "/ui" || r.path == "/ui/fleet" {
            return httpReply(c, "200 OK", "text/html; charset=utf-8", Data((r.path == "/ui" ? Hub.page : fleetPage).utf8), headers: "Content-Security-Policy: default-src 'none'; "
                             + "style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src data:; frame-ancestors 'none'\r\n")
        }
        let key = r.headers["authorization"].flatMap { $0.hasPrefix("Bearer ") ? String($0.dropFirst(7)).removingPercentEncoding : nil }
        guard let key, !webKey.isEmpty, Hub.same(key, webKey) else { return httpReply(c, "401 Unauthorized") }
        guard (r.method == "POST") == (r.path == "/ui/send") else { return httpReply(c, "405 Method Not Allowed") }
        chat(r.path, r.query, r.body) { d in
            if let d { httpReply(c, "200 OK", "application/json", d) } else { httpReply(c, "404 Not Found") }
        }
    }

    /// The chat's calls, from the web or Fleet's window: /ui/poll?after= the agents and the user's messages after that id (with
    /// wait=1, held until something changes), /ui/send {to, text} the user's message to an agent or all, /ui/fleet.json
    /// Fleet's data. JSON, or nil: no such call.
    func chat(_ path: String, _ query: [String: String], _ body: Data, _ reply: @escaping (Data?) -> Void) {
        switch path {
        case "/ui/poll":
            let after = Int(query["after"] ?? "") ?? 0
            guard query["wait"] == "1", db.last() <= after else { return reply(state(after: after)) }
            viewerID += 1
            let id = viewerID
            viewers.append((id, after, reply))
            DispatchQueue.main.asyncAfter(deadline: .now() + 50) { [self] in
                if let i = viewers.firstIndex(where: { $0.id == id }) { viewers.remove(at: i); reply(state(after: after)) }
            }
        case "/ui/send":
            let m = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let to = m["to"] as? String ?? "", text = m["text"] as? String ?? ""
            let error = to.isEmpty || text.isEmpty ? "Nothing to send." : sendFromUser(to: to, text: text)
            reply(try? JSONSerialization.data(withJSONObject: error.map { ["error": $0] } ?? [:]))
        case "/ui/fleet.json": reply(fleetJSON())
        default: reply(nil)
        }
    }

    /// The agents, and the messages after id that are the user's: from or to the user, and the main room's.
    private func state(after: Int) -> Data {
        let mine = db.recent().filter { m in m.id > after && (m.from == "user" || m.to.components(separatedBy: ", ").contains { $0 == "user" || $0 == "all" }) }
        let state: [String: Any] = [
            "last": db.last(),
            "agents": agents.map { ["name": $0.name, "tags": $0.tags, "place": $0.place, "status": $0.alive ? $0.status : "offline"] },
            "messages": mine.map { m -> [String: Any] in
                ["id": m.id, "time": m.time.timeIntervalSince1970, "kind": m.kind, "from": m.from, "to": m.to.components(separatedBy: ", "),
                 "reply_to": m.replyTo ?? 0, "text": m.text]
            },
        ]
        return (try? JSONSerialization.data(withJSONObject: state)) ?? Data("{}".utf8)
    }

    // MARK: Helpers

    /// This Mac's name on the local network, like My-Mac.local.
    static var localName: String { (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0 + ".local" } ?? "localhost" }

    /// Whether two keys are the same, in a time that tells nothing of how much of them is.
    static func same(_ a: String, _ b: String) -> Bool {
        zip(SHA256.hash(data: Data(a.utf8)), SHA256.hash(data: Data(b.utf8))).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    // MARK: The web chat's page

    /// Phone first: the channels on one screen, a channel on the next; both side by side when there's room. On the web it asks
    /// for the key once and keeps it (localStorage); in Fleet's window it calls the hub through WebKit (handler "hub"), keyless.
    /// It long-polls /ui/poll. The messages go in as text, never as HTML.
    static let page = #"""
    <!doctype html>
    <html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
    <meta name="apple-mobile-web-app-capable" content="yes"><meta name="mobile-web-app-capable" content="yes">
    <meta name="apple-mobile-web-app-title" content="iTherm">
    <meta name="theme-color" content="#f2f2f7" media="(prefers-color-scheme: light)">
    <meta name="theme-color" content="#1c1c1e" media="(prefers-color-scheme: dark)">
    <link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 64 64'%3E%3Crect width='64' height='64' rx='14' fill='%230a84ff'/%3E%3Cpath d='M16 18h32a5 5 0 0 1 5 5v15a5 5 0 0 1-5 5H31l-11 9v-9h-4a5 5 0 0 1-5-5V23a5 5 0 0 1 5-5z' fill='%23fff'/%3E%3C/svg%3E">
    <title>iTherm chat</title>
    <style>
    :root{color-scheme:light dark;--bg:#fff;--side:#f2f2f7;--dim:#8e8e93;--line:#d8d8dc;--them:#e9e9eb;--accent:#0a84ff}
    @media (prefers-color-scheme:dark){:root{--bg:#000;--side:#1c1c1e;--line:#38383a;--them:#2c2c2e}}
    *{box-sizing:border-box;margin:0;padding:0}
    body{display:flex;height:100vh;height:100dvh;overflow:hidden;background:var(--bg);font:16px/1.4 -apple-system,system-ui,sans-serif;-webkit-text-size-adjust:100%}
    button{font:inherit;color:inherit;background:none;border:0;cursor:pointer;-webkit-tap-highlight-color:transparent}
    nav{display:flex;flex-direction:column;width:100%;background:var(--side);overflow-y:auto;padding:env(safe-area-inset-top) 0 env(safe-area-inset-bottom) env(safe-area-inset-left)}
    nav h1{font-size:30px;padding:12px 16px 10px}
    .views{display:flex;gap:2px;margin:12px 16px 0;padding:2px;border-radius:9px;background:var(--line);font-size:13px;font-weight:600}
    .views a,.views b{flex:1;text-align:center;padding:5px;border-radius:7px;color:inherit;text-decoration:none}.views b{background:var(--bg)}
    .ch{display:flex;align-items:center;gap:12px;width:100%;min-height:64px;padding:10px 16px;text-align:left;border-top:1px solid var(--line)}
    .ch span{flex:1;min-width:0}.ch b{display:block}
    .ch small,.ch em,header small{display:block;color:var(--dim);font-size:14px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    .ch em{font-style:normal;font-size:13px;color:var(--accent)}
    .ch.on{background:var(--line)}.ch.off b{color:var(--dim)}
    .ch i{flex:none;width:10px;height:10px;border-radius:5px;background:var(--accent);visibility:hidden}.ch.new i{visibility:visible}
    main{display:none;flex:1;flex-direction:column;min-width:0;padding:0 env(safe-area-inset-right) 0 env(safe-area-inset-left)}
    .open nav{display:none}.open main{display:flex}
    header{display:flex;align-items:center;gap:4px;min-height:56px;padding:calc(6px + env(safe-area-inset-top)) 12px 6px 4px;border-bottom:1px solid var(--line)}
    header div{min-width:0}header b{display:block;font-size:17px}
    #back{width:44px;height:44px;font-size:34px;line-height:1;color:var(--accent)}
    #msgs{flex:1;overflow-y:auto;padding:12px;display:flex;flex-direction:column;gap:10px;overscroll-behavior:contain}
    .m{max-width:85%;align-self:flex-start}.m.me{align-self:flex-end}
    .m small{display:block;font-size:12px;color:var(--dim);margin:0 12px 3px}.me small{text-align:right}
    .m div{padding:9px 13px;border-radius:18px;background:var(--them);white-space:pre-wrap;overflow-wrap:anywhere}
    .me div{background:var(--accent);color:#fff}
    #err{color:#ff453a;font-size:14px;padding:0 16px}
    form{display:flex;align-items:flex-end;gap:8px;padding:8px 12px calc(8px + env(safe-area-inset-bottom));border-top:1px solid var(--line)}
    textarea,input{flex:1;min-height:44px;padding:10px 16px;border:1px solid var(--line);border-radius:22px;background:var(--bg);color:inherit;font:inherit;resize:none;outline:none}
    textarea{max-height:40vh}
    form button{height:44px;padding:0 18px;border-radius:22px;background:var(--accent);color:#fff;font-weight:600}
    #login{position:fixed;inset:0;flex-direction:column;align-items:stretch;justify-content:center;gap:12px;border:0;background:var(--bg);padding:24px max(24px,calc(50% - 200px))}
    #login[hidden]{display:none}#login b{font-size:24px}#login input{flex:none}#login small{color:#ff453a;min-height:1.4em}
    @media (min-width:720px){nav{width:300px;flex:none;border-right:1px solid var(--line)}.open nav{display:flex}main{display:flex}#back{display:none}header{padding-left:16px}}
    </style></head><body>
    <nav><div class="views"><a href="/ui/fleet" data-view="machines">Machines</a><b>Messages</b></div><h1>Messages</h1><div id="chs"></div></nav>
    <main><header><button id="back" aria-label="Back">‹</button><div><b id="title"></b><small id="sub"></small></div></header>
    <div id="msgs"></div><div id="err"></div>
    <form id="f"><textarea id="text" rows="1" placeholder="Message"></textarea><button>Send</button></form></main>
    <form id="login" hidden><b>iTherm chat</b><input id="key" type="password" placeholder="Web chat key" autocomplete="current-password"><button>Open</button><small id="why"></small></form>
    <script>
    const $ = id => document.getElementById(id), wide = matchMedia('(min-width: 720px)'), touch = matchMedia('(pointer: coarse)')
    const el = (tag, cls, text) => { const e = document.createElement(tag); e.className = cls; if (text != null) e.textContent = text; return e }
    const app = window.webkit?.messageHandlers?.hub
    let key = app ? 'app' : localStorage.k || '', cur = null, jump = false, last = 0, msgs = [], agents = [], polling = false, loaded = false, audio
    const seen = JSON.parse(localStorage.seen || '{}'), hash = location.hash.match(/k=([^&]*)/)
    if (hash) { key = localStorage.k = decodeURIComponent(hash[1]); history.replaceState(null, '', location.pathname) }

    async function api(path, body) {
      if (app) return JSON.parse(await app.postMessage({path, body: body ? JSON.stringify(body) : ''}))
      const r = await fetch(path, {method: body ? 'POST' : 'GET', body: body && JSON.stringify(body), headers: {Authorization: 'Bearer ' + encodeURIComponent(key)}})
      if (r.status == 401) { login('Wrong key.'); throw 0 }
      if (!r.ok) throw r.status
      return r.json()
    }

    async function poll() {  // one request at a time, which the hub holds until something changes
      if (polling) return
      polling = true
      let wait = ''
      while (key) {
        try {
          const s = await api('/ui/poll?after=' + last + wait), fresh = []
          agents = s.agents; last = s.last; wait = '&wait=1'
          for (const m of s.messages) if (!msgs.length || m.id > msgs.at(-1).id) { msgs.push(m); if (loaded && m.from != 'user') fresh.push(m) }
          loaded = true
          render(); ding(fresh)
        } catch (e) { wait = ''; if (key) await new Promise(r => setTimeout(r, 3000)) }
      }
      polling = false
    }

    // The first tap unlocks sound (iOS plays none before one) and asks to notify (only https and localhost can).
    addEventListener('pointerdown', () => {
      audio ||= new AudioContext(); audio.resume()
      if (window.Notification && isSecureContext && Notification.permission == 'default') Notification.requestPermission()
    })

    // A chime, a buzz on Android, and a notification when the page is out of sight, for what agents send; not for the channel in view.
    function ding(fresh) {
      const looking = document.visibilityState == 'visible' && (wide.matches || document.body.classList.contains('open'))
      fresh = fresh.filter(m => !(looking && chans(m).includes(cur)))
      if (!fresh.length) return
      if (audio) {
        const o = audio.createOscillator(), g = audio.createGain(), t = audio.currentTime
        o.frequency.setValueAtTime(880, t); o.frequency.setValueAtTime(1320, t + .09)
        g.gain.setValueAtTime(.0001, t); g.gain.exponentialRampToValueAtTime(.25, t + .01); g.gain.exponentialRampToValueAtTime(.0001, t + .35)
        o.connect(g).connect(audio.destination); o.start(t); o.stop(t + .35)
      }
      navigator.vibrate?.(80)
      if (document.visibilityState != 'visible' && window.Notification?.permission == 'granted') for (const m of fresh) {
        const n = new Notification(m.to.includes('all') ? m.from + ' in Main room' : m.from, {body: m.text, tag: 'itherm-' + m.id})
        n.onclick = () => { focus(); open(chans(m)[0]); n.close() }
      }
    }

    const chans = m => m.to.includes('all') ? ['all'] : m.from == 'user' ? m.to : [m.from]  // the main room, or the agents' own
    const time = s => { const d = new Date(s * 1000), t = d.toLocaleTimeString([], {hour: '2-digit', minute: '2-digit'})
      return d.toDateString() == new Date().toDateString() ? t : d.toLocaleDateString([], {month: 'short', day: 'numeric'}) + ' ' + t }

    function render() {
      const by = {all: []}, live = new Map(agents.map(a => [a.name, a]))
      for (const m of msgs) for (const c of chans(m)) (by[c] ||= []).push(m)
      const names = [...new Set([...live.keys(), ...Object.keys(by)])].filter(n => n != 'all').sort()
      if (cur && by[cur]?.length && document.visibilityState == 'visible' && (wide.matches || document.body.classList.contains('open'))) {
        seen[cur] = by[cur].at(-1).id; localStorage.seen = JSON.stringify(seen)
      }
      const unread = Object.entries(by).reduce((n, [c, ms]) => n + ms.filter(m => m.from != 'user' && m.id > (seen[c] || 0)).length, 0)
      document.title = (unread ? '(' + unread + ') ' : '') + 'iTherm chat'
      $('chs').replaceChildren(...['all', ...names].map(n => {
        const ms = by[n] || [], a = live.get(n), lm = ms.at(-1), b = el('button', 'ch'), s = el('span', '')
        b.classList.toggle('on', n == cur); b.classList.toggle('off', n != 'all' && !a)
        b.classList.toggle('new', ms.some(m => m.from != 'user' && m.id > (seen[n] || 0)))
        s.append(el('b', '', n == 'all' ? 'Main room' : n),
          el('small', '', lm ? (lm.from == 'user' ? 'You: ' : n == 'all' ? lm.from + ': ' : '') + lm.text : n == 'all' ? 'Everyone' : a ? a.place : 'Offline'),
          ...(a && a.status ? [el('em', '', a.status)] : []))
        b.append(s, el('i', '')); b.onclick = () => open(n)
        return b
      }))
      if (!cur) return
      const a = live.get(cur), box = $('msgs'), end = jump || box.scrollHeight - box.scrollTop - box.clientHeight < 80
      $('title').textContent = cur == 'all' ? 'Main room' : cur
      $('sub').textContent = cur == 'all' ? 'Everyone · ' + agents.length + (agents.length == 1 ? ' agent' : ' agents')
        : a ? [a.status, ...a.tags.map(t => '#' + t), a.place].filter(Boolean).join(' · ') : 'Offline'
      box.replaceChildren(...(by[cur] || []).map(m => {
        const d = el('div', m.from == 'user' ? 'm me' : 'm')
        d.append(el('small', '', [m.from == 'user' ? 'You' : m.from, m.kind == 'report' ? 'result of #' + m.reply_to : '',
          m.from == 'user' && cur != 'all' && m.to.length > 1 ? 'to ' + m.to.join(', ') : '', time(m.time), '#' + m.id].filter(Boolean).join(' · ')),
          el('div', '', m.text))
        return d
      }))
      if (end) box.scrollTop = box.scrollHeight
      jump = false
    }

    function open(n) {
      cur = n; jump = true; $('err').textContent = ''
      document.body.classList.add('open'); render()
      if (!touch.matches) $('text').focus()
    }

    function login(why) {
      key = ''; localStorage.removeItem('k'); $('why').textContent = why; $('login').hidden = false; $('key').focus()
    }

    const text = $('text')
    text.oninput = () => { text.style.height = 'auto'; text.style.height = text.scrollHeight + 2 + 'px' }
    text.onkeydown = e => { if (e.key == 'Enter' && !e.shiftKey && !e.isComposing && !touch.matches) { e.preventDefault(); $('f').requestSubmit() } }
    $('f').onsubmit = async e => {
      e.preventDefault()
      const t = text.value.trim()
      if (!t || !cur) return
      try {
        const r = await api('/ui/send', {to: cur, text: t})
        $('err').textContent = r.error || ''
        if (!r.error) { text.value = ''; text.oninput() }
      } catch (e) { if (key) $('err').textContent = "Not sent: can't reach iTherm." }
    }
    $('login').onsubmit = e => { e.preventDefault(); key = localStorage.k = $('key').value; $('key').value = ''; $('login').hidden = true; poll() }
    $('back').onclick = () => { document.body.classList.remove('open'); render() }
    document.onvisibilitychange = render
    if (window.visualViewport) visualViewport.onresize = () => {  // iOS: keep the composer above the keyboard
      document.body.style.height = visualViewport.height + 'px'; scrollTo(0, 0); if (cur) $('msgs').scrollTop = 1e9
    }
    for (const a of document.querySelectorAll('a[data-view]')) a.onclick = e => {  // in the window, its other view
      if (window.webkit?.messageHandlers?.fleet) { e.preventDefault(); webkit.messageHandlers.fleet.postMessage({action: 'show', view: a.dataset.view}) }
    }
    if (wide.matches) open('all')
    if (key) poll(); else login('')
    </script></body></html>
    """#
}

// MARK: - History: the messages, in SQLite

/// The hub's messages for 30 days, in ~/Library/Application Support/iTherm/hub.sqlite (a folder only the user can open), and
/// which recipients haven't been handed them yet. Recipients and senders are named by their key (machine|name), which
/// outlives their processes: messages wait for an agent that's away, or busy.
final class HubDB {
    private var db: OpaquePointer?
    private static let columns = "id, time, kind, sender, sender_key, place, recipients, reply_to, text"

    init(path: String? = nil) {
        let target: String
        if let path {
            target = path
        } else {
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("iTherm")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            target = dir.appendingPathComponent("hub.sqlite").path
        }
        if sqlite3_open(target, &db) != SQLITE_OK {
            sqlite3_close(db); sqlite3_open(":memory:", &db)  // works on, forgetting at quit
        }
        sqlite3_exec(db, """
            PRAGMA journal_mode = WAL;
            CREATE TABLE IF NOT EXISTS messages (id INTEGER PRIMARY KEY AUTOINCREMENT, time REAL NOT NULL, kind TEXT NOT NULL,
                sender TEXT NOT NULL, sender_key TEXT NOT NULL, place TEXT NOT NULL,
                recipients TEXT NOT NULL, recipient_keys TEXT NOT NULL, reply_to INTEGER, text TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS messages_time ON messages (time);
            CREATE INDEX IF NOT EXISTS messages_reply ON messages (reply_to);
            CREATE TABLE IF NOT EXISTS pending (recipient TEXT NOT NULL, message INTEGER NOT NULL);
            CREATE INDEX IF NOT EXISTS pending_recipient ON pending (recipient);
            """, nil, nil, nil)
        expire()
    }

    /// Runs one statement with ? arguments (Int, Double, String or nil), and returns its rows.
    @discardableResult private func run(_ sql: String, _ args: [Any?] = []) -> [[Any?]] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case let v as Int: sqlite3_bind_int64(st, n, Int64(v))
            case let v as Double: sqlite3_bind_double(st, n, v)
            case let v as String: sqlite3_bind_text(st, n, v, -1, transient)
            default: sqlite3_bind_null(st, n)
            }
        }
        var rows: [[Any?]] = []
        while sqlite3_step(st) == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(st)).map { i -> Any? in
                switch sqlite3_column_type(st, i) {
                case SQLITE_INTEGER: Int(sqlite3_column_int64(st, i))
                case SQLITE_FLOAT: sqlite3_column_double(st, i)
                case SQLITE_TEXT: sqlite3_column_text(st, i).map { String(cString: $0) }
                default: nil
                }
            })
        }
        return rows
    }

    private func messages(_ sql: String, _ args: [Any?] = []) -> [Hub.Message] {
        run(sql, args).map { r in
            Hub.Message(id: r[0] as? Int ?? 0, time: Date(timeIntervalSince1970: r[1] as? Double ?? 0), kind: r[2] as? String ?? "",
                        from: r[3] as? String ?? "", fromKey: r[4] as? String ?? "", place: r[5] as? String ?? "",
                        to: (r[6] as? String ?? "").split(separator: ",").joined(separator: ", "), replyTo: r[7] as? Int, text: r[8] as? String ?? "")
        }
    }

    /// Keeps a message, waiting for each of its recipients; returns its id.
    @discardableResult
    func add(_ kind: String, _ from: String, _ fromKey: String, _ place: String, _ to: [(name: String, key: String)], _ text: String, _ replyTo: Int?,
             time: Date = Date()) -> Int {
        run("INSERT INTO messages (time, kind, sender, sender_key, place, recipients, recipient_keys, reply_to, text) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            [time.timeIntervalSince1970, kind, from, fromKey, place, "," + to.map(\.name).joined(separator: ",") + ",",
             "," + to.map(\.key).joined(separator: ",") + ",", replyTo, text])
        let id = Int(sqlite3_last_insert_rowid(db))
        for r in to where r.key != "user" { run("INSERT INTO pending (recipient, message) VALUES (?, ?)", [r.key, id]) }
        return id
    }

    /// The messages waiting for a recipient, oldest first (at most 20 at a time).
    func pending(_ key: String) -> [Hub.Message] {
        messages("SELECT \(HubDB.columns) FROM messages WHERE id IN (SELECT message FROM pending WHERE recipient = ?) ORDER BY id LIMIT 20", [key])
    }

    /// Those messages reached the recipient: they no longer wait.
    func done(_ key: String, _ ids: [Int]) {
        for id in ids { run("DELETE FROM pending WHERE recipient = ? AND message = ?", [key, id]) }
    }

    /// Any message by id.
    func message(_ id: Int) -> Hub.Message? {
        messages("SELECT \(HubDB.columns) FROM messages WHERE id = ?", [id]).first
    }

    /// The latest 150, oldest first.
    func recent() -> [Hub.Message] { messages("SELECT \(HubDB.columns) FROM messages ORDER BY id DESC LIMIT 150").reversed() }

    /// The latest message's id, 0 if none.
    func last() -> Int { run("SELECT max(id) FROM messages").first?.first as? Int ?? 0 }

    /// Forgets messages older than 30 days, delivered or not.
    func expire() {
        run("DELETE FROM messages WHERE time < ?", [Date().timeIntervalSince1970 - 30 * 86400])
        run("DELETE FROM pending WHERE message NOT IN (SELECT id FROM messages)")
    }

}
