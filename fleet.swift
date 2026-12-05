// Fleet: the machines this Mac works on through rtool (github.com/ddalcu/rtool), and a page showing what each is doing.
//
// A machine is a name, an ssh destination and the folder its commands start in. Add Machine… installs rtool there
// from this app's bundle and authorizes a key of its own that can only start rtool (a forced command), then
// registers it with Claude Code, Codex and Antigravity, so agents on this Mac get file and shell tools there while the model and
// every credential stay here. It runs in a terminal tab, where a password or host-key question is answered as in
// any ssh login. Forget… undoes it.
//
// While the Fleet window is open, or the web page asked in the last 30 s, each machine has one rtool session
// (ssh -T with that key; this Mac runs the bundled rtool itself) asked for `status` every 5 s: load, memory, GPU,
// temperatures, the coding agents there and what each is doing, jobs and locks. The page is the same in the window
// (the data pushed in) and on the web chat's port at /fleet (polled, behind the web chat's key).
import AppKit
import WebKit

struct FleetMachine: Codable, Equatable {
    var name: String, dest: String, root: String
}

/// One rtool session: JSON-RPC lines over a process's stdin and stdout.
final class RtoolSession {
    private let proc = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
    private var buffer = Data(), nextId = 1
    private var pending: [Int: (String?, String?) -> Void] = [:]  // id: done(text, error), on the main thread
    private(set) var alive = true
    private var stderrTail = ""

    init(_ argv: [String]) {
        proc.executableURL = URL(fileURLWithPath: argv[0])
        proc.arguments = Array(argv.dropFirst())
        proc.standardInput = input; proc.standardOutput = output; proc.standardError = errors
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)  // a dead ssh mustn't take the app with it
        for (pipe, isOut) in [(output, true), (errors, false)] {
            pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil }
                DispatchQueue.main.async {
                    guard let self else { return }
                    if isOut { self.received(d) } else { self.stderrTail = String((self.stderrTail + String(decoding: d, as: UTF8.self)).suffix(300)) }
                }
            }
        }
        proc.terminationHandler = { [weak self] _ in DispatchQueue.main.async { self?.ended() } }
        do { try proc.run() } catch { alive = false; stderrTail = error.localizedDescription; return }
        send(["jsonrpc": "2.0", "id": 0, "method": "initialize",
              "params": ["protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": "itherm", "version": "1"]]])
        send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    /// Calls a tool; done gets its text, or an error (the tool's, the connection's, or a timeout, which ends the session).
    func call(_ tool: String, _ args: [String: Any] = [:], timeout: TimeInterval = 20, done: @escaping (String?, String?) -> Void) {
        guard alive else { return done(nil, failure) }
        let id = nextId; nextId += 1
        pending[id] = done
        send(["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": ["name": tool, "arguments": args]])
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, let done = pending.removeValue(forKey: id) else { return }
            stop()
            done(nil, "no answer in \(Int(timeout)) s")
        }
    }

    func stop() { if proc.isRunning { proc.terminate() }; alive = false }

    private var failure: String {
        let e = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        return e.isEmpty ? "the connection closed" : e
    }

    private func send(_ msg: [String: Any]) {
        guard var d = try? JSONSerialization.data(withJSONObject: msg) else { return }
        d.append(10)
        try? input.fileHandleForWriting.write(contentsOf: d)
    }

    private func received(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 10) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let m = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let id = m["id"] as? Int,
                  let done = pending.removeValue(forKey: id) else { continue }
            let result = m["result"] as? [String: Any]
            let text = ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            if result == nil || result?["isError"] as? Bool == true {
                done(nil, result == nil ? ((m["error"] as? [String: Any])?["message"] as? String ?? "error") : text)
            } else { done(text, nil) }
        }
    }

    private func ended() {
        alive = false
        let p = pending; pending = [:]
        for done in p.values { done(nil, failure) }
    }
}

final class Fleet: NSObject {
    static let shared = Fleet()
    static let here = "this Mac"

    /// Set by the terminal: runs a command in a new tab, on this Mac ("") or an ssh destination; opens a tab on one.
    var runInTab: (_ command: String, _ dest: String) -> Void = { _, _ in }
    var openTab: (String) -> Void = { _ in }
    /// The window redraws.
    var changed: () -> Void = {}

    private(set) var machines: [FleetMachine]
    private var sessions: [String: RtoolSession] = [:], asking: Set<String> = [], down: [String: Date] = [:]  // down: left alone until
    private var states: [String: [String: Any]] = [:]  // per machine: online, error, lastOk, status, history
    private var timer: Timer?, webUntil = Date.distantPast
    var windowOpen = false { didSet { schedule() } }

    /// rtool for each platform, bundled by bundle.sh: rtool/<os>-<arch>/rtool.
    static var binaries: URL? {
        guard let u = Bundle.main.resourceURL?.appendingPathComponent("rtool"), FileManager.default.fileExists(atPath: u.path) else { return nil }
        return u
    }
    static var localBinary: String? {
        #if arch(arm64)
        let platform = "macos-arm64"
        #else
        let platform = "macos-x86_64"
        #endif
        guard let p = binaries?.appendingPathComponent("\(platform)/rtool").path, FileManager.default.isExecutableFile(atPath: p) else { return nil }
        return p
    }
    static func key(_ name: String) -> String { NSHomeDirectory() + "/.ssh/rtool_\(name)_ed25519" }

    override init() {
        let saved = UserDefaults.standard.data(forKey: "fleet").flatMap { try? JSONDecoder().decode([FleetMachine].self, from: $0) }
        machines = saved ?? Fleet.registered()
        super.init()
        if saved == nil { save() }
        Fleet.linkLocal()
    }

    /// ~/.rtool/bin/rtool, the path agents run rtool by on every machine, as a link to the bundled one on this Mac
    /// (unless an rtool of its own is installed there).
    private static func linkLocal() {
        guard let bin = localBinary else { return }
        let fm = FileManager.default, link = NSHomeDirectory() + "/.rtool/bin/rtool"
        if fm.fileExists(atPath: link), (try? fm.destinationOfSymbolicLink(atPath: link)) == nil { return }
        try? fm.createDirectory(atPath: NSHomeDirectory() + "/.rtool/bin", withIntermediateDirectories: true)
        try? fm.removeItem(atPath: link)
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: bin)
    }

    /// Machines set up with rtool's own add-host.sh before: the rtool_ ssh entries in Claude Code's ~/.claude.json.
    private static func registered() -> [FleetMachine] {
        guard let d = FileManager.default.contents(atPath: NSHomeDirectory() + "/.claude.json"),
              let servers = ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["mcpServers"] as? [String: Any] else { return [] }
        return servers.keys.sorted().compactMap { name in
            let s = servers[name] as? [String: Any], args = s?["args"] as? [String] ?? []
            guard s?["command"] as? String == "ssh", args.contains(where: { $0.contains("rtool_") }), let dest = args.last else { return nil }
            return FleetMachine(name: name, dest: dest, root: "work")
        }
    }

    private func save() { UserDefaults.standard.set(try? JSONEncoder().encode(machines), forKey: "fleet") }

    // MARK: Polling

    /// The web page asked: keep polling for 30 s more.
    func watchedFromWeb() { webUntil = Date() + 30; schedule() }

    private func schedule() {
        let wanted = windowOpen || webUntil > Date()
        if wanted, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.poll() }
            poll()
        } else if !wanted, let t = timer {
            t.invalidate(); timer = nil
            if !Hub.enabled { sessions.values.forEach { $0.stop() }; sessions = [:] }  // the hub reads through them too
        }
    }

    private func poll() {
        guard windowOpen || webUntil > Date() else { return schedule() }
        for name in [Fleet.here] + machines.map(\.name) where !asking.contains(name) {
            asking.insert(name)
            call(name, "status") { [weak self] text, error in
                guard let self else { return }
                asking.remove(name)
                var s = states[name] ?? [:]
                if let text, let status = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] {
                    s["online"] = true; s["error"] = nil; s["lastOk"] = Date().timeIntervalSince1970; s["status"] = status
                    let gpu = ((status["gpu"] as? [[String: Any]])?.first?["util"] as? Int) ?? 0
                    s["history"] = Array((((s["history"] as? [Int]) ?? []) + [gpu]).suffix(180))  // an Array: JSONSerialization can't write a slice
                } else if error != Fleet.resting || s["error"] == nil {
                    s["online"] = false
                    s["error"] = error?.contains("Unknown tool") == true ? "Its rtool is older than this iTherm's: Edit… ▸ Save updates it." : error ?? "unreadable status"
                }
                states[name] = s
                changed()
            }
        }
    }

    private static let resting = "not answering: tried again in 30 s"

    /// Calls a tool on a machine's rtool (Fleet.here: this Mac's) in the session kept for it. One that doesn't answer
    /// (no connection, or none in time) is left alone for 30 s: the hub asks every 3 s.
    func call(_ name: String, _ tool: String, _ args: [String: Any] = [:], timeout: TimeInterval = 30, done: @escaping (String?, String?) -> Void) {
        if let until = down[name], until > Date() { return done(nil, Fleet.resting) }
        guard let s = session(name) else { return done(nil, states[name]?["error"] as? String ?? "no such machine") }
        s.call(tool, args, timeout: timeout) { [weak self] text, error in
            if text == nil, !s.alive { self?.down[name] = Date() + 30; if self?.sessions[name] === s { self?.sessions[name] = nil } }
            done(text, error)
        }
    }

    private func session(_ name: String) -> RtoolSession? {
        if let s = sessions[name], s.alive { return s }
        let argv: [String]
        if name == Fleet.here {
            guard let bin = Fleet.localBinary else {
                states[name] = ["online": false, "error": "This build of iTherm has no rtool (bundle.sh builds it from ../rtool)."]
                return nil
            }
            argv = [bin, "--root", NSHomeDirectory()]
        } else {
            guard let m = machines.first(where: { $0.name == name }) else { return nil }
            argv = ["/usr/bin/ssh", "-T", "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=30",
                    "-i", Fleet.key(name), m.dest.contains(":") ? "ssh://" + m.dest : m.dest]
        }
        let s = RtoolSession(argv)
        sessions[name] = s
        return s
    }

    /// What the page shows: every machine with its latest status.
    func json() -> Data {
        let all = [FleetMachine(name: Fleet.here, dest: "", root: "~")] + machines
        let list: [[String: Any]] = all.map { m in
            var s = states[m.name] ?? [:]
            s["name"] = m.name; s["dest"] = m.dest; s["local"] = m.name == Fleet.here
            s["hub"] = Hub.shared.agents.filter { $0.machine == m.name }.map {
                ["name": $0.name, "pid": $0.pid, "tags": $0.tags, "alive": $0.alive, "pane": $0.pane, "program": $0.program] as [String: Any]
            }
            return s
        }
        let out: [String: Any] = ["time": Date().timeIntervalSince1970, "machines": list]
        // JSONSerialization throws an Objective-C exception, which kills the app, on what it can't write, instead of failing
        guard JSONSerialization.isValidJSONObject(out), let d = try? JSONSerialization.data(withJSONObject: out) else { return Data("{\"machines\":[]}".utf8) }
        return d
    }

    // MARK: Actions from the page

    func handle(_ msg: [String: Any]) {
        let name = msg["name"] as? String ?? ""
        let machine = machines.first { $0.name == name }
        switch msg["action"] as? String {
        case "add": edit(nil)
        case "edit": if let machine { edit(machine) }
        case "forget": if let machine { forget(machine) }
        case "tab": name == Fleet.here ? openTab("") : machine.map { openTab($0.dest) }
        case "retry": down[name] = nil; sessions[name]?.stop(); sessions[name] = nil; poll()
        case "kill":
            guard let id = msg["id"] as? Int else { return }
            call(name, "job", ["action": "kill", "id": String(id)]) { [weak self] _, _ in self?.poll() }
        case "join": if let pid = msg["pid"] as? Int { join(name, pid: pid, suggested: msg["suggest"] as? String ?? "") }
        case "launch": launch(name)
        case "attach":
            guard let a = Hub.shared.agents.first(where: { $0.machine == name && $0.name == msg["agent"] as? String }), !a.pane.isEmpty else { return }
            let attach = "tmux attach -t '\(a.pane)'"
            runInTab(name == Fleet.here ? attach : "exec \"$SHELL\" -lc \"\(attach)\"", machine?.dest ?? "")
        case "leave":
            if let a = Hub.shared.agents.first(where: { $0.machine == name && $0.name == msg["agent"] as? String }) { Hub.shared.remove(a); changed() }
        default: break
        }
    }

    @objc func addMachine(_ sender: Any?) { edit(nil) }

    // MARK: From the terminal's sidebar, by ssh address (user@host[:port], or a Host from ~/.ssh/config)

    /// The Fleet machine at that address, if any.
    func machine(at address: String) -> FleetMachine? { machines.first { $0.dest == Fleet.dest(address) } }

    /// Adds the machine at that address: asking for its name, folder and agents first, or quietly (named after the host, in
    /// ~/work, for every agent) unless that name is taken.
    func add(_ address: String, ask: Bool) {
        let d = Fleet.dest(address), n = Fleet.name(d)
        guard !ask, Fleet.valid(n), !machines.contains(where: { $0.name == n }) else { return edit(nil, dest: d) }
        set(FleetMachine(name: n, dest: d, root: "work"), replacing: nil, agents: ["claude", "codex", "agy"])
    }

    func forget(at address: String) { if let m = machine(at: address) { forget(m) } }

    /// ssh's own form of an address: a port only in a URI.
    private static func dest(_ address: String) -> String { address.contains(":") && !address.hasPrefix("ssh://") ? "ssh://" + address : address }

    /// The host's first label: devbox for you@devbox.lan.
    private static func name(_ dest: String) -> String {
        let host = dest.replacingOccurrences(of: "ssh://", with: "").split(separator: "@").last.map(String.init) ?? dest
        return String(host.split(separator: ":").first?.split(separator: ".").first ?? "")
    }

    private static func valid(_ name: String) -> Bool { name.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil && name != here }

    /// Puts an agent running on a machine on the hub, under a name the user picks; it's told how the hub works once it's up.
    private func join(_ machine: String, pid: Int, suggested: String) {
        guard let f = form("Join the Agent Hub", "Other agents and you reach it by this name, and by its tags (#tag).",
                           [("Name:", suggested, "letters, digits, - and _"), ("Tags:", "", "optional: builder, reviewer")]) else { return }
        hubJoin(machine, f[0], tags: f[1], how: "--pid \(pid)")
    }

    /// Starts an agent on a machine in a tmux session of its own, which outlives iTherm and this Mac's connection to it, and
    /// puts it on the hub. Window ▸ Fleet ▸ Attach (or tmux attach there) shows it.
    private func launch(_ machine: String) {
        let root = machines.first { $0.name == machine }?.root
        guard let f = form("Launch an Agent on \(machine)", "It runs in tmux there, which must be installed, and joins the agent hub.",
                           [("Name:", "", "letters, digits, - and _"), ("Folder:", root.map { "~/" + $0 } ?? "~", "where it works"),
                            ("Command:", "claude", "the agent, with any flags"), ("Tags:", "", "optional: builder, reviewer")]) else { return }
        let q = Fleet.quote, dir = f[1].isEmpty ? "~" : f[1]
        let cd = dir == "~" ? "\"$HOME\"" : dir.hasPrefix("~/") ? "\"$HOME\"/" + q(String(dir.dropFirst(2))) : q(dir)
        let start = "T=$(command -v tmux || ls /opt/homebrew/bin/tmux /usr/local/bin/tmux 2>/dev/null | head -1); "
            + "[ -n \"$T\" ] || { echo 'There is no tmux on \(machine): install it first.'; exit 1; }; "
            + "P=$(\"$T\" new-session -d -s \(q(f[0])) -c \(cd) -P -F '#{pane_id}' \(q("exec \"$SHELL\" -lc " + q("exec " + f[2])))) || exit 1; "
        hubJoin(machine, f[0], tags: f[3], how: "--pane \"$P\"", before: start)
    }

    private func hubJoin(_ machine: String, _ name: String, tags: String, how: String, before: String = "") {
        guard name.range(of: "^[A-Za-z0-9_-]{1,32}$", options: .regularExpression) != nil, !["user", "all", "hub"].contains(name) else {
            return complain("A name is letters, digits, - and _ (not user, all or hub).")
        }
        let t = tags.split(whereSeparator: { ", #".contains($0) }).joined(separator: ",")
        let command = before + "\(Hub.rtool) join \(name) \(how)" + (t.isEmpty ? "" : " --tags " + Fleet.quote(t))
        call(machine, "bash", ["command": command, "timeout": 30]) { [weak self] text, error in
            let out = text ?? error ?? ""
            guard out.contains("You're on the iTherm hub") else { return self?.complain("Couldn't join \(name) on \(machine):\n\n\(out)") ?? () }
            Hub.shared.welcome(machine: machine, name: name, text: out.components(separatedBy: "\n").filter { !$0.hasPrefix("[exit") }.joined(separator: "\n"))
            self?.poll()
        }
    }

    /// One shell word.
    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// An alert with text fields; their values, or nil if cancelled.
    private func form(_ title: String, _ info: String, _ fields: [(label: String, value: String, placeholder: String)]) -> [String]? {
        let inputs = fields.map { f -> NSTextField in
            let t = NSTextField(string: f.value)
            t.placeholderString = f.placeholder
            t.widthAnchor.constraint(equalToConstant: 280).isActive = true
            return t
        }
        let grid = NSGridView(views: zip(fields, inputs).map { [NSTextField(labelWithString: $0.label), $1] })
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .lastBaseline
        grid.frame.size = grid.fittingSize
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.accessoryView = grid
        a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = inputs.first
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        return inputs.map { $0.stringValue.trimmingCharacters(in: .whitespaces) }
    }

    /// The machine's address, name and folder; then installs (or reinstalls) rtool there in a tab.
    private func edit(_ old: FleetMachine?, dest prefill: String = "") {
        let dest = NSTextField(string: old?.dest ?? prefill), name = NSTextField(string: old?.name ?? ""), root = NSTextField(string: old?.root ?? "work")
        dest.placeholderString = "user@host, or a Host from ~/.ssh/config"; name.placeholderString = "from the host: devbox for you@devbox.lan"
        let claude = NSButton(checkboxWithTitle: "Claude Code", target: nil, action: nil), codex = NSButton(checkboxWithTitle: "Codex", target: nil, action: nil)
        let agy = NSButton(checkboxWithTitle: "Antigravity (agy)", target: nil, action: nil)
        for b in [claude, codex, agy] { b.state = .on }
        for f in [dest, name, root] { f.widthAnchor.constraint(equalToConstant: 280).isActive = true }
        let harnesses = NSStackView(views: [claude, codex, agy])
        let grid = NSGridView(views: [[NSTextField(labelWithString: "SSH address:"), dest], [NSTextField(labelWithString: "Name:"), name],
                                      [NSTextField(labelWithString: "Folder:"), root], [NSTextField(labelWithString: "Give it to:"), harnesses]])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .lastBaseline
        grid.frame.size = grid.fittingSize
        let a = NSAlert()
        a.messageText = old == nil ? "Add Machine" : "Edit \(old!.name)"
        a.informativeText = "iTherm logs in once with your ssh, in a new tab, to install rtool and a key that can only start it. "
            + "Folder is where commands start, under the home folder there. macOS and Linux (x86_64, arm64)."
        a.accessoryView = grid
        a.addButton(withTitle: old == nil ? "Add" : "Save"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = dest
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let d = Fleet.dest(dest.stringValue.trimmingCharacters(in: .whitespaces))
        let n = name.stringValue.isEmpty ? Fleet.name(d) : name.stringValue
        guard !d.isEmpty, !d.contains(" "), Fleet.valid(n), !machines.contains(where: { $0.name == n && $0.name != old?.name }) else {
            return complain("A machine needs an ssh address and a name of its own (letters, digits, - and _).")
        }
        set(FleetMachine(name: n, dest: d, root: root.stringValue.isEmpty ? "work" : root.stringValue), replacing: old,
            agents: zip([claude, codex, agy], ["claude", "codex", "agy"]).filter { $0.0.state == .on }.map(\.1))
    }

    /// Keeps the machine and installs rtool there in a new tab, for those agents (taking the old one's key off first if it moved).
    private func set(_ new: FleetMachine, replacing old: FleetMachine?, agents: [String]) {
        guard let bins = Fleet.binaries else { return complain("This build of iTherm has no rtool to install (bundle.sh builds it from ../rtool).") }
        if let old, let i = machines.firstIndex(of: old) { machines[i] = new } else { machines.append(new) }
        save()
        sessions[new.name]?.stop(); sessions[new.name] = nil; down[new.name] = nil
        var command = ""
        if let old, old.name != new.name || old.dest != new.dest { command = script(["remove", old.dest, old.name]) + "; " }
        command += script(["add", new.dest, new.name, new.root, bins.path] + agents)
        runInTab(command, "")
        changed()
    }

    private func forget(_ m: FleetMachine) {
        let a = NSAlert()
        a.messageText = "Forget \(m.name)?"
        a.informativeText = "Takes its rtool key off \(m.dest) and out of Claude Code, Codex and Antigravity here, in a new tab (it may ask for your ssh login). "
            + "rtool's files there (~/.rtool) stay."
        a.addButton(withTitle: "Forget"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        machines.removeAll { $0 == m }
        save()
        sessions[m.name]?.stop(); sessions[m.name] = nil; states[m.name] = nil
        runInTab(script(["remove", m.dest, m.name]), "")
        changed()
    }

    private func complain(_ text: String) {
        let a = NSAlert()
        a.messageText = text
        a.runModal()
    }

    /// The install script, written out fresh, with these arguments, as a command line.
    private func script(_ args: [String]) -> String {
        let path = NSHomeDirectory() + "/.itherm/fleet-install.sh"
        try? FileManager.default.createDirectory(atPath: NSHomeDirectory() + "/.itherm", withIntermediateDirectories: true)
        try? Fleet.install.write(toFile: path, atomically: true, encoding: .utf8)
        return (["sh", path] + args).map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    }

    /// rtool's scripts/add-host.sh, picking the binary for the machine, and its undo.
    static let install = #"""
    #!/bin/sh
    # Written by iTherm (Fleet). add <dest> <name> <root> <binaries> [claude] [codex] [agy]: installs rtool on <dest> with a
    # key that can only start it, and registers it. remove <dest> <name>: takes the key off <dest> and out of the agents.
    set -eu
    mode=$1 dest=$2 name=$3
    key="$HOME/.ssh/rtool_${name}_ed25519"
    case "$dest" in *:*) target="ssh://$dest" ;; *) target=$dest ;; esac
    ctl_dir=$(mktemp -d /tmp/itherm-rtool.XXXXXX)
    ctl="$ctl_dir/c"
    echo "Logging in to ${dest}…"
    ssh -fN -o ControlMaster=yes -o ControlPath="$ctl" "$target"
    trap 'ssh -o ControlPath="$ctl" -O exit "$target" 2>/dev/null; rm -rf "$ctl_dir"' EXIT
    r() { ssh -o ControlPath="$ctl" "$target" "$@"; }
    unregister() {
      if command -v claude >/dev/null && claude mcp get "$name" >/dev/null 2>&1; then claude mcp remove "$name" -s user >/dev/null; fi
      if command -v codex >/dev/null && codex mcp get "$name" >/dev/null 2>&1; then codex mcp remove "$name" >/dev/null; fi
      if command -v agy >/dev/null && agy mcp list 2>/dev/null | awk -v n="$name" '$1 == n { f = 1 } END { exit !f }'; then agy mcp remove "$name" >/dev/null; fi
    }

    if [ "$mode" = remove ]; then
      r "if [ -f ~/.ssh/authorized_keys ]; then cp ~/.ssh/authorized_keys ~/.ssh/authorized_keys.bak-rtool; grep -v ' rtool-$name\$' ~/.ssh/authorized_keys.bak-rtool > ~/.ssh/authorized_keys || true; fi"
      unregister
      rm -f "$key" "$key.pub"
      echo "✓ $name forgotten: its key is off $dest and out of the agents here."
      exit 0
    fi

    root=$4 bins=$5
    shift 5
    case "$(r 'uname -sm')" in
      "Darwin arm64") platform=macos-arm64 ;;
      "Darwin x86_64") platform=macos-x86_64 ;;
      "Linux x86_64") platform=linux-x86_64 ;;
      "Linux aarch64" | "Linux arm64") platform=linux-aarch64 ;;
      *) echo "rtool has no build for $(r 'uname -sm')"; exit 1 ;;
    esac
    [ -f "$key" ] || ssh-keygen -q -t ed25519 -N "" -C "rtool-$name" -f "$key"
    pub=$(cat "$key.pub")
    home=$(r 'echo $HOME')
    r "mkdir -p ~/.rtool/bin ~/.ssh '$home/$root'"
    scp -q -o ControlPath="$ctl" "$bins/$platform/rtool" "$target:.rtool/bin/rtool.new"
    r 'chmod +x ~/.rtool/bin/rtool.new && mv ~/.rtool/bin/rtool.new ~/.rtool/bin/rtool'
    echo "Installed rtool ($platform)."
    if r "grep -qF '$(echo "$pub" | cut -d' ' -f2)' ~/.ssh/authorized_keys 2>/dev/null"; then
      echo "Its key was already authorized."
    else
      r 'touch ~/.ssh/authorized_keys; cp ~/.ssh/authorized_keys ~/.ssh/authorized_keys.bak-rtool'
      printf 'restrict,command="%s/.rtool/bin/rtool --root %s/%s" %s\n' "$home" "$home" "$root" "$pub" | r 'cat >> ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys'
      echo "Authorized its key (backup: ~/.ssh/authorized_keys.bak-rtool)."
    fi
    probe='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}'
    if ! printf '%s\n' "$probe" | ssh -T -o IdentitiesOnly=yes -o BatchMode=yes -i "$key" "$target" | grep -q '"name":"rtool"'; then
      echo "rtool did not answer over its key."; exit 1
    fi
    unregister
    for h in "$@"; do
      case $h in
        claude) if command -v claude >/dev/null; then claude mcp add --scope user "$name" -- ssh -T -o IdentitiesOnly=yes -o ServerAliveInterval=30 -o BatchMode=yes -i "$key" "$target" >/dev/null && echo "Claude Code can use it as $name."; fi ;;
        codex) if command -v codex >/dev/null; then codex mcp add "$name" -- ssh -T -o IdentitiesOnly=yes -o ServerAliveInterval=30 -o BatchMode=yes -i "$key" "$target" >/dev/null && echo "Codex can use it as $name."; fi ;;
        agy) if command -v agy >/dev/null; then agy mcp add "$name" -- ssh -T -o IdentitiesOnly=yes -o ServerAliveInterval=30 -o BatchMode=yes -i "$key" "$target" >/dev/null && echo "Antigravity can use it as $name."; fi ;;
      esac
    done
    echo "✓ $name is ready: commands start in $home/$root."
    """#

    // MARK: Window

    private var window: FleetWindow?

    @objc func showWindow(_ sender: Any?) {
        if window == nil { window = FleetWindow() }
        window?.showWindow(nil)
        window?.window?.makeKeyAndOrderFront(nil)
        windowOpen = true
    }

    @objc func showMessages(_ sender: Any?) {
        showWindow(sender)
        window?.show(messages: true)
    }
}

/// Fleet's window: its two pages, Machines (the data pushed in, its buttons handled here) and Messages (the web chat, which
/// calls the hub through the "hub" handler), each with a switch to the other.
final class FleetWindow: NSWindowController, NSWindowDelegate, WKScriptMessageHandler, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    private let machines: WKWebView, messages: WKWebView

    init() {
        let config = WKWebViewConfiguration(), frame = NSRect(x: 0, y: 0, width: 1280, height: 820)
        machines = WKWebView(frame: frame, configuration: config)
        messages = WKWebView(frame: frame, configuration: config)
        let w = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.contentView = machines
        w.title = "Fleet"
        w.minSize = NSSize(width: 420, height: 400)
        w.isReleasedWhenClosed = false
        w.setFrameAutosaveName("Fleet")
        w.backgroundColor = NSColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 1)
        super.init(window: w)
        w.delegate = self
        config.userContentController.add(self, name: "fleet")
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "hub")
        machines.navigationDelegate = self
        machines.setValue(false, forKey: "drawsBackground")
        machines.loadHTMLString(Fleet.page, baseURL: nil)
        messages.loadHTMLString(Hub.page, baseURL: nil)
        Fleet.shared.changed = { [weak self] in self?.push() }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Messages, or Machines.
    func show(messages on: Bool) {
        window?.contentView = on ? messages : machines
        window?.title = on ? "Messages" : "Fleet"
    }

    func windowWillClose(_ notification: Notification) { Fleet.shared.windowOpen = false }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { push() }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any] else { return }
        if m["action"] as? String == "show" { show(messages: m["view"] as? String == "messages") } else { Fleet.shared.handle(m) }
    }

    /// The chat's calls: {path (with its query), body (JSON text)}; the reply is the JSON text.
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        let m = message.body as? [String: Any] ?? [:], u = URLComponents(string: m["path"] as? String ?? "")
        let query = Dictionary((u?.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { a, _ in a }
        Hub.shared.chat(u?.path ?? "", query, Data((m["body"] as? String ?? "").utf8)) { d in
            if let d { replyHandler(String(decoding: d, as: UTF8.self), nil) } else { replyHandler(nil, "no such call") }
        }
    }

    private func push() {
        machines.evaluateJavaScript("update(\(String(decoding: Fleet.shared.json(), as: UTF8.self)))")
    }
}

extension Fleet {
    /// The dashboard. In the window the app pushes the data in (update) and takes its buttons (webkit handler "fleet");
    /// on the web it polls /ui/fleet.json with the web chat's key and only shows.
    static let page = #"""
    <!doctype html>
    <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
    <meta name="color-scheme" content="dark"><title>Fleet · iTherm</title>
    <style>
    :root { --bg:#0d1015; --surface:#12161d; --raised:#181d25; --hover:#1e2430; --border:#232a35; --border-2:#2f3746;
      --text:#e8ebf0; --text-2:#a3acbb; --text-3:#6f7889; --accent:#4c9eff; --accent-bg:rgba(76,158,255,.12);
      --ok:#3fb950; --ok-bg:rgba(63,185,80,.12); --warn:#e0a63b; --warn-bg:rgba(224,166,59,.12); --bad:#f2675f; --bad-bg:rgba(242,103,95,.12);
      --muted-bg:rgba(163,172,187,.10); --r-sm:6px; --r:10px; --r-lg:14px;
      --font:-apple-system, BlinkMacSystemFont, "SF Pro Text", "Inter", "Segoe UI", sans-serif; --mono:"SF Mono", ui-monospace, Menlo, Consolas, monospace }
    * { box-sizing:border-box }
    html, body { margin:0; background:var(--bg); color:var(--text); font:13px/1.45 var(--font); -webkit-font-smoothing:antialiased }
    button { font:inherit; color:var(--text); background:var(--raised); border:1px solid var(--border-2); border-radius:var(--r-sm); padding:5px 11px; cursor:pointer }
    button:hover { background:var(--hover) } button.primary { background:var(--accent); border-color:var(--accent); color:#fff; font-weight:600 }
    button.danger { color:var(--bad) } button.small { padding:2px 8px; font-size:12px }
    header { position:sticky; top:0; z-index:2; display:flex; align-items:center; gap:18px; flex-wrap:wrap; padding:14px 20px;
      background:rgba(13,16,21,.88); backdrop-filter:blur(12px); border-bottom:1px solid var(--border) }
    h1 { font-size:16px; margin:0; letter-spacing:-.01em }
    .views { display:flex; gap:2px; padding:2px; border-radius:8px; background:var(--raised); border:1px solid var(--border) }
    .views a, .views b { padding:3px 12px; border-radius:6px; color:var(--text-2); text-decoration:none; font-weight:600; font-size:12px }
    .views b { background:var(--hover); color:var(--text) } .stats { display:flex; gap:18px; flex-wrap:wrap; flex:1 }
    .stat b { font-size:15px; font-variant-numeric:tabular-nums; margin-right:5px } .stat { color:var(--text-2) }
    main { display:grid; grid-template-columns:minmax(0,1fr); gap:20px; padding:20px; max-width:1600px; margin:0 auto }
    @media (min-width:1100px) { main.open { grid-template-columns:minmax(0,1fr) 480px } #detail { position:sticky; top:78px; max-height:calc(100vh - 98px); overflow:auto } }
    .grid { display:grid; grid-template-columns:repeat(auto-fill, minmax(min(290px,100%),1fr)); gap:14px; align-content:start }
    .card { background:var(--surface); border:1px solid var(--border); border-radius:var(--r-lg); padding:14px 16px; cursor:pointer; transition:border-color .12s }
    .card:hover { border-color:var(--border-2) } .card.sel { border-color:var(--accent); box-shadow:0 0 0 1px var(--accent) inset }
    .top { display:flex; align-items:center; gap:8px } .name { font-weight:600; font-size:14px } .sub { color:var(--text-3); font-size:12px }
    .grow { flex:1; min-width:0 } .ellipsis { overflow:hidden; text-overflow:ellipsis; white-space:nowrap }
    .dot { width:8px; height:8px; border-radius:50%; background:var(--text-3); flex:none } .dot.ok { background:var(--ok) } .dot.bad { background:var(--bad) } .dot.warn { background:var(--warn) } .dot.accent { background:var(--accent) }
    .pill { font-size:11px; font-weight:600; padding:2px 8px; border-radius:99px; white-space:nowrap; background:var(--muted-bg); color:var(--text-2) }
    .pill.ok { background:var(--ok-bg); color:var(--ok) } .pill.warn { background:var(--warn-bg); color:var(--warn) } .pill.bad { background:var(--bad-bg); color:var(--bad) } .pill.accent { background:var(--accent-bg); color:var(--accent) }
    .metrics { display:grid; gap:7px; margin:12px 0 10px } .mrow { display:grid; grid-template-columns:38px 1fr 92px; align-items:center; gap:8px; font-size:12px }
    .mrow span:first-child { color:var(--text-3) } .mrow span:last-child { text-align:right; font-variant-numeric:tabular-nums; color:var(--text-2) }
    .bar { height:6px; background:var(--raised); border-radius:3px; overflow:hidden } .bar i { display:block; height:100%; background:var(--accent); border-radius:3px }
    .bar i.warn { background:var(--warn) } .bar i.bad { background:var(--bad) }
    svg.spark { width:100%; height:30px; display:block } .foot { display:flex; gap:6px; flex-wrap:wrap; align-items:center; margin-top:8px; font-size:12px; color:var(--text-2) }
    .err { color:var(--bad); font-size:12px; margin-top:10px; word-break:break-word }
    #detail { background:var(--surface); border:1px solid var(--border); border-radius:var(--r-lg); padding:18px }
    #detail:empty { display:none } h2 { margin:0; font-size:17px } h3 { margin:20px 0 8px; font-size:11px; text-transform:uppercase; letter-spacing:.06em; color:var(--text-3) }
    .actions { display:flex; gap:8px; flex-wrap:wrap; margin-top:12px }
    .tiles { display:grid; grid-template-columns:repeat(auto-fill,minmax(100px,1fr)); gap:8px; margin-top:14px }
    .tile { background:var(--raised); border-radius:var(--r); padding:8px 10px } .tile b { display:block; font-size:15px; font-variant-numeric:tabular-nums } .tile span { color:var(--text-3); font-size:11px }
    .item { border:1px solid var(--border); border-radius:var(--r); padding:10px 12px; margin-bottom:8px; background:var(--bg) }
    .item .top { gap:8px } .mono { font-family:var(--mono); font-size:11.5px } .quote { color:var(--text-2); margin-top:6px; display:-webkit-box; -webkit-line-clamp:3; -webkit-box-orient:vertical; overflow:hidden }
    .tool { margin-top:6px; color:var(--text-2) } .tool b { color:var(--accent); font-weight:600; margin-right:6px }
    pre.tail { margin:6px 0 0; white-space:pre-wrap; word-break:break-all; color:var(--text-3) } .empty { color:var(--text-3); padding:4px 0 }
    .gate { max-width:360px; margin:18vh auto; text-align:center; color:var(--text-2) } .gate input { width:100%; margin:12px 0; padding:8px 10px; border-radius:var(--r-sm); border:1px solid var(--border-2); background:var(--raised); color:var(--text); font:inherit }
    @media (max-width:640px) { header { padding:12px 14px; gap:10px } main { padding:12px } .stats { gap:12px; order:3; flex-basis:100% } }
    </style></head><body>
    <header><h1>Fleet</h1><nav class="views"><b>Machines</b><a href="/ui" data-view="messages">Messages</a></nav><div class="stats" id="stats"></div><button class="primary" id="add" hidden>Add Machine…</button></header>
    <main id="main"><section class="grid" id="grid"></section><section id="detail"></section></main>
    <script>
    const app = !!(window.webkit && webkit.messageHandlers && webkit.messageHandlers.fleet), $ = id => document.getElementById(id)
    let data = {machines: []}, sel = localStorage.fleetSel || '', key = localStorage.k || ''
    const hash = location.hash.match(/k=([^&]*)/)
    if (hash) { key = localStorage.k = decodeURIComponent(hash[1]); history.replaceState(null, '', location.pathname) }
    const act = m => webkit.messageHandlers.fleet.postMessage(m)
    for (const a of document.querySelectorAll('a[data-view]')) a.onclick = e => { if (app) { e.preventDefault(); act({action: 'show', view: a.dataset.view}) } }

    // h('div.a.b', child, ...): strings become text (data from the machines is never parsed as HTML); {k: v} sets attributes and on*.
    function h(spec, ...kids) {
      const [tag, ...cls] = spec.split('.'), e = document.createElement(tag || 'div')
      if (cls.length) e.className = cls.join(' ')
      for (const k of kids.flat()) {
        if (k == null || k === false) continue
        if (k instanceof Node) e.append(k)
        else if (typeof k == 'object') for (const [a, v] of Object.entries(k)) a.startsWith('on') ? e.addEventListener(a.slice(2), v) : e.setAttribute(a, v)
        else e.append(String(k))
      }
      return e
    }
    const gb = b => (b / 2 ** 30).toFixed(b < 10 * 2 ** 30 ? 1 : 0)
    function dur(s) {  // m:ss under an hour, then h:mm, then days
      s = Math.max(0, Math.round(s)); const d = Math.floor(s / 86400), hh = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60), ss = s % 60
      return d ? `${d}d ${hh}h` : hh ? `${hh}:${String(m).padStart(2, '0')}h` : `${m}:${String(ss).padStart(2, '0')}`
    }
    const ago = t => t ? dur(Date.now() / 1000 - t) + ' ago' : ''
    const level = p => p >= 90 ? 'bad' : p >= 70 ? 'warn' : ''

    // What a machine is doing, most urgent first.
    function state(m) {
      const s = m.status
      if (m.online === false) return ['Offline', 'bad']
      if (!s) return ['Connecting', '']
      const st = (s.agents || []).map(a => a.session && a.session.state)
      if (st.includes('waiting')) return ['Needs you', 'warn']
      if ((s.locks || []).some(l => l.state == 'hard')) return ['Locked', 'warn']
      if (st.includes('working')) return ['Working', 'accent']
      if ((s.jobs || []).some(j => j.state == 'running')) return ['Running jobs', 'accent']
      return ['Idle', 'ok']
    }
    function spark(hist) {
      const v = hist || [], n = Math.max(v.length - 1, 1)
      const pts = v.map((x, i) => `${(i / n * 100).toFixed(1)},${(30 - x * .28).toFixed(1)}`).join(' ')
      const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg')
      svg.setAttribute('class', 'spark'); svg.setAttribute('viewBox', '0 0 100 30'); svg.setAttribute('preserveAspectRatio', 'none')
      if (v.length > 1) svg.innerHTML = `<polyline points="0,30 ${pts} 100,30" fill="rgba(76,158,255,.12)" stroke="none"/><polyline points="${pts}" fill="none" stroke="#4c9eff" stroke-width="1.2" vector-effect="non-scaling-stroke"/>`
      return svg
    }
    const meter = (label, pct, text) => h('div.mrow', h('span', label), h('div.bar', h('i' + (level(pct) ? '.' + level(pct) : ''), {style: `width:${Math.min(100, pct || 0)}%`})), h('span', text))

    function card(m) {
      const s = m.status, [label, tone] = state(m), g = s && (s.gpu || [])[0], mem = s && s.mem
      return h('div.card' + (m.name == sel ? '.sel' : ''), {onclick: () => select(m.name)},
        h('div.top', h('div.dot' + (tone ? '.' + tone : '')), h('div.grow', h('div.name.ellipsis', m.name), h('div.sub.ellipsis', s ? s.chip || s.os : m.dest)), h('span.pill' + (tone ? '.' + tone : ''), label)),
        s && h('div.metrics',
          meter('CPU', s.cpu, s.cpu == null ? '–' : s.cpu.toFixed(0) + '%'),
          g ? meter('GPU', g.util, g.util + '%') : null,
          mem && meter('Mem', mem.used / mem.total * 100, `${gb(mem.used)} / ${gb(mem.total)} GB`)),
        s && g && spark(m.history),
        s && h('div.foot',
          h('span', `${s.agents.length} agent${s.agents.length == 1 ? '' : 's'}`), '·',
          (m.hub || []).length ? [h('span', `${m.hub.filter(x => x.alive).length} on hub`), '·'] : null,
          h('span', `${s.jobs.filter(j => j.state == 'running').length} running`),
          ...s.locks.map(l => h('span.pill.' + (l.state == 'hard' ? 'warn' : 'accent'), '🔒 ' + l.name + ' ' + l.state)),
          m.online === false && m.lastOk ? h('span', 'seen ' + ago(m.lastOk)) : null),
        m.online === false && h('div.err', m.error))
    }

    function agent(m, a) {
      const s = a.session || {}, tone = {waiting: 'warn', working: 'accent', idle: ''}[s.state] || ''
      const hub = (m.hub || []).find(x => x.pid == a.pid), suggest = ((a.cwd || '').split('/').pop() || a.program).replace(/[^A-Za-z0-9_-]/g, '-').slice(0, 32)
      return h('div.item',
        h('div.top', h('div.dot' + (tone ? '.' + tone : '')), h('div.grow', h('div.name.ellipsis', s.title || a.program), h('div.sub.ellipsis', [a.cwd, s.branch && '⎇ ' + s.branch, a.program, s.model].filter(Boolean).join(' · '))),
          hub && h('span.pill.ok', {title: 'On the agent hub'}, '@' + hub.name),
          h('span.pill' + (tone ? '.' + tone : ''), s.state == 'waiting' ? 'needs you' : s.state || 'running')),
        s.tool && h('div.tool.ellipsis', h('b', s.tool.name), s.tool.what),
        s.text && h('div.quote', s.text),
        h('div.sub', [a.tty && a.tty.replace('/dev/', ''), a.pane && 'tmux ' + a.pane, 'up ' + dur(a.elapsed), s.last && 'active ' + ago(s.last)].filter(Boolean).join(' · ')),
        app && h('div.actions', hub
          ? [hub.pane && h('button.small', {onclick: () => act({action: 'attach', name: m.name, agent: hub.name})}, 'Attach'),
             h('button.small', {onclick: () => act({action: 'leave', name: m.name, agent: hub.name})}, 'Leave Hub')]
          : h('button.small', {onclick: () => act({action: 'join', name: m.name, pid: a.pid, suggest})}, 'Join Hub…')))
    }
    function job(m, j) {
      const tone = j.state == 'running' ? 'accent' : j.state.startsWith('waiting') ? 'warn' : j.state == 'exited 0' ? 'ok' : j.state.startsWith('exited') ? 'bad' : ''
      return h('div.item',
        h('div.top', h('span.mono', '#' + j.id), h('div.grow.mono.ellipsis', j.cmd), h('span.pill' + (tone ? '.' + tone : ''), j.state),
          app && (j.state == 'running' || j.state.startsWith('waiting')) ? h('button.small.danger', {onclick: () => act({action: 'kill', name: m.name, id: j.id})}, 'Kill') : null),
        h('div.sub', [j.lock && '🔒 ' + j.lock, j.started && 'started ' + ago(j.started)].filter(Boolean).join(' · ')),
        j.tail && h('pre.tail.mono', j.tail))
    }
    function lockRow(l) {
      return h('div.item', h('div.top', h('div.name.grow', '🔒 ' + l.name), h('span.pill.' + (l.state == 'hard' ? 'warn' : 'accent'), l.state)),
        ...l.holders.map(x => h('div.sub', `held by pid ${x.pid} ${ago(x.since)}: ${x.what}`)),
        ...l.waiting.map(x => h('div.sub', `waiting (${x.mode}) pid ${x.pid} ${ago(x.since)}: ${x.what}`)))
    }

    function detail(m) {
      const s = m.status, here = m.local, [label, tone] = state(m)
      const head = h('div', h('div.top', h('div.dot' + (tone ? '.' + tone : '')), h('h2.grow.ellipsis', m.name), h('span.pill' + (tone ? '.' + tone : ''), label)),
        h('div.sub', [here ? 'this Mac' : m.dest, s && s.os + ' ' + s.os_version, s && s.arch, s && 'up ' + dur(s.uptime)].filter(Boolean).join(' · ')),
        app && h('div.actions', h('button', {onclick: () => act({action: 'tab', name: m.name})}, 'Open Tab'),
          m.status && h('button', {onclick: () => act({action: 'launch', name: m.name})}, 'Launch Agent…'),
          !here && h('button', {onclick: () => act({action: 'edit', name: m.name})}, 'Edit…'),
          m.online === false && h('button', {onclick: () => act({action: 'retry', name: m.name})}, 'Retry'),
          !here && h('button.danger', {onclick: () => act({action: 'forget', name: m.name})}, 'Forget…')))
      if (!s) return [head, m.error ? h('div.err', m.error) : h('div.empty', 'Connecting…')]
      const g = (s.gpu || [])[0], t = s.temps || {}
      const tile = (v, k) => h('div.tile', h('b', v), h('span', k))
      return [head, m.online === false && h('div.err', m.error + (m.lastOk ? ` (showing what it said ${ago(m.lastOk)})` : '')),
        h('div.tiles', tile(s.cpu == null ? '–' : s.cpu.toFixed(0) + '%', `CPU · ${s.cpus} cores`), tile(s.load.map(x => x.toFixed(1)).join(' '), 'load'),
          tile(`${gb(s.mem.used)} GB`, `of ${gb(s.mem.total)} GB`), s.mem.swap ? tile(`${gb(s.mem.swap)} GB`, 'swap') : null,
          g ? tile(g.util + '%', `GPU${g.cores ? ' · ' + g.cores + ' cores' : ''}`) : null, g && g.mem ? tile(`${gb(g.mem)} GB`, g.mem_total ? `GPU memory of ${gb(g.mem_total)} GB` : 'GPU memory') : null,
          t.cpu ? tile(t.cpu + '°', 'CPU temp') : null, t.gpu || (g && g.temp) ? tile((t.gpu || g.temp) + '°', 'GPU temp') : null),
        h('h3', `Agents · ${s.agents.length}`), s.agents.length ? s.agents.map(a => agent(m, a)) : h('div.empty', 'No coding agents running.'),
        h('h3', `Locks · ${s.locks.length}`), s.locks.length ? s.locks.map(lockRow) : h('div.empty', 'All free.'),
        h('h3', `Jobs · ${s.jobs.length}`), s.jobs.length ? s.jobs.map(j => job(m, j)) : h('div.empty', 'No jobs.')]
    }

    function select(name) { sel = sel == name ? '' : name; localStorage.fleetSel = sel; render(); if (sel && !matchMedia('(min-width:1100px)').matches) $('detail').scrollIntoView({behavior: 'smooth'}) }

    function render() {
      const ms = data.machines, live = ms.filter(m => m.status && m.online !== false), agents = live.flatMap(m => m.status.agents)
      const count = st => agents.filter(a => a.session && a.session.state == st).length
      const stat = (n, k) => h('span.stat', h('b', n), k)
      $('stats').replaceChildren(stat(`${live.length}/${ms.length}`, 'online'), stat(agents.length, 'agents'), stat(count('working'), 'working'),
        count('waiting') ? h('span.stat', {style: 'color:var(--warn)'}, h('b', count('waiting')), 'need you') : null,
        stat(live.reduce((n, m) => n + m.status.jobs.filter(j => j.state == 'running').length, 0), 'jobs running'),
        stat(live.reduce((n, m) => n + m.status.locks.length, 0), 'locks held'))
      $('grid').replaceChildren(...ms.map(card))
      const m = ms.find(m => m.name == sel)
      $('detail').replaceChildren(...(m ? detail(m) : []).flat().filter(Boolean))
      $('main').classList.toggle('open', !!m)
    }
    function update(d) { data = d; render() }

    async function poll() {
      while (true) {
        try {
          const r = await fetch('/ui/fleet.json', {headers: {Authorization: 'Bearer ' + encodeURIComponent(key)}})
          if (r.status == 401) return gate('Wrong key.')
          update(await r.json())
        } catch (e) {}
        await new Promise(r => setTimeout(r, 5000))
      }
    }
    function gate(msg) {
      const input = h('input', {type: 'password', placeholder: 'Web chat key', autofocus: ''})
      const go = () => { localStorage.k = input.value; location.reload() }
      input.addEventListener('keydown', e => e.key == 'Enter' && go())
      document.body.replaceChildren(h('div.gate', h('h2', 'Fleet'), h('p', msg || 'Enter the key from iTherm (Agents ▸ Open Web Chat).'), input, h('button.primary', {onclick: go}, 'Open')))
    }
    if (app) { $('add').hidden = false; $('add').onclick = () => act({action: 'add'}); render() } else if (key) poll(); else gate()
    </script></body></html>
    """#
}
