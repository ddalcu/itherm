// Music player (Window ▸ Music Player, ⌃⌘P): a playlist and a player for mp3 and wav files, in Winamp's green on black.
// Files open in it from Finder too (Open With ▸ iTherm, or drop them on the playlist), and the media keys and Control
// Center's Now Playing drive it. Keys as in Winamp: z previous, x play, c pause, v stop, b next. Closing it stops the music.
import AppKit
import AVFoundation
import MediaPlayer
import UniformTypeIdentifiers

final class Player: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, AVAudioPlayerDelegate {
    static let shared = Player()
    static let extensions: Set<String> = ["mp3", "wav"]

    private final class Track {
        let url: URL
        var title: String, duration: Double?
        init(_ url: URL) { self.url = url; title = url.deletingPathExtension().lastPathComponent }
    }

    private var tracks: [Track] = [], current: Track?, audio: AVAudioPlayer?, timer: Timer?
    private let table = NSTableView(), seek = NSSlider(), volume = NSSlider()
    private let time = NSTextField(labelWithString: ""), song = NSTextField(labelWithString: ""), total = NSTextField(labelWithString: "")
    private let green = NSColor(red: 0, green: 0.85, blue: 0, alpha: 1), mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    private init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 460), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = "Music Player"; w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: .darkAqua); w.backgroundColor = NSColor(white: 0.13, alpha: 1)
        w.minSize = NSSize(width: 320, height: 260)
        super.init(window: w)
        w.delegate = self

        // The display: time and track, green on black.
        time.font = .monospacedDigitSystemFont(ofSize: 28, weight: .medium); time.textColor = green
        song.font = mono; song.textColor = green; song.lineBreakMode = .byTruncatingTail
        song.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let lines = NSStackView(views: [time, song])
        lines.orientation = .vertical; lines.alignment = .leading; lines.spacing = 2
        lines.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 8, right: 10)
        let display = NSStackView(views: [lines])
        display.wantsLayer = true; display.layer?.backgroundColor = .black; display.layer?.cornerRadius = 3

        seek.minValue = 0; seek.isContinuous = false; seek.target = self; seek.action = #selector(seeked)
        volume.minValue = 0; volume.maxValue = 1; volume.doubleValue = UserDefaults.standard.object(forKey: "playerVolume") as? Double ?? 1
        volume.target = self; volume.action = #selector(volumeChanged)
        volume.widthAnchor.constraint(equalToConstant: 90).isActive = true

        let controls = NSStackView()
        for b in [button("backward.end.fill", "Previous", #selector(prev), "z"), button("play.fill", "Play", #selector(play), "x"),
                  button("pause.fill", "Pause", #selector(pause), "c"), button("stop.fill", "Stop", #selector(stop), "v"),
                  button("forward.end.fill", "Next", #selector(next), "b"), button("eject.fill", "Add Files…", #selector(addFiles))] {
            controls.addView(b, in: .leading)
        }
        controls.addView(NSImageView(image: NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Volume")!), in: .trailing)
        controls.addView(volume, in: .trailing)

        // The playlist.
        for (id, width) in [("title", 280.0), ("time", 50.0)] {
            let c = NSTableColumn(identifier: .init(id))
            c.width = width
            if id == "time" { c.resizingMask = [] }
            table.addTableColumn(c)
        }
        table.headerView = nil; table.style = .plain; table.backgroundColor = .black; table.rowHeight = 17
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle; table.allowsMultipleSelection = true
        table.dataSource = self; table.delegate = self; table.target = self; table.doubleAction = #selector(picked)
        table.registerForDraggedTypes([.fileURL])
        let scroll = NSScrollView()
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.backgroundColor = .black
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true

        let bottom = NSStackView()
        let remove = button("minus", "Remove", #selector(removeSelected), "\u{7f}")
        for b in [button("plus", "Add Files…", #selector(addFiles)), remove, button("trash", "Clear Playlist", #selector(clear))] {
            bottom.addView(b, in: .leading)
        }
        total.font = mono; total.textColor = .secondaryLabelColor
        bottom.addView(total, in: .trailing)

        let stack = NSStackView(views: [display, seek, controls, scroll, bottom])
        stack.orientation = .vertical; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        for v in stack.arrangedSubviews { v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true }
        w.contentView = stack
        w.center()
        w.setFrameAutosaveName("MusicPlayer")

        remoteCommands()
        add((UserDefaults.standard.stringArray(forKey: "playlist") ?? []).filter(FileManager.default.fileExists).map(URL.init(fileURLWithPath:)))
    }

    required init?(coder: NSCoder) { fatalError() }

    private func button(_ symbol: String, _ label: String, _ action: Selector, _ key: String = "") -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: self, action: action)
        b.bezelStyle = .toolbar; b.toolTip = label
        b.keyEquivalent = key; b.keyEquivalentModifierMask = []
        return b
    }

    /// Opens the files from Finder: added to the playlist, the first of them playing.
    func open(_ urls: [URL]) {
        showWindow(nil)
        add(urls, play: true)
    }

    override func showWindow(_ sender: Any?) {
        if timer == nil { timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [self] _ in tick() } }
        super.showWindow(sender)
    }

    func windowWillClose(_ n: Notification) {  // Winamp's close is its quit: the music stops with it
        timer?.invalidate(); timer = nil
        audio?.stop(); audio = nil; current = nil
        changed()
        if TermView.all.isEmpty { NSApp.terminate(nil) }
    }

    // MARK: Playlist

    /// Appends the files, and the mp3 and wav files in the folders, in Finder's order.
    private func add(_ urls: [URL], play: Bool = false) {
        let files = urls.flatMap { url -> [URL] in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return [url] }
            let all = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            return all.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        }.filter { Self.extensions.contains($0.pathExtension.lowercased()) }
        let new = files.map(Track.init)
        tracks += new
        save()
        if play, let first = new.first { start(first) } else { changed() }
        Task { @MainActor in  // "Artist - Title" from the tags, and the length, one file at a time
            for t in new {
                let asset = AVURLAsset(url: t.url)
                guard let (meta, length) = try? await asset.load(.commonMetadata, .duration) else { continue }
                func tag(_ id: AVMetadataIdentifier) async -> String? {
                    try? await AVMetadataItem.metadataItems(from: meta, filteredByIdentifier: id).first?.load(.stringValue)
                }
                if let name = await tag(.commonIdentifierTitle), !name.isEmpty {
                    let artist = await tag(.commonIdentifierArtist)
                    t.title = [artist, name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " - ")
                }
                if length.seconds.isFinite { t.duration = length.seconds }
            }
            changed()
        }
    }

    private func save() { UserDefaults.standard.set(tracks.map(\.url.path), forKey: "playlist") }

    @objc private func addFiles() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true; p.canChooseDirectories = true
        p.allowedContentTypes = Self.extensions.compactMap { UTType(filenameExtension: $0) }
        p.beginSheetModal(for: window!) { [self] r in if r == .OK { add(p.urls) } }
    }

    @objc private func removeSelected() {
        for i in table.selectedRowIndexes.reversed() { tracks.remove(at: i) }
        table.deselectAll(nil)
        save(); changed()
    }

    @objc private func clear() {
        tracks = []
        save(); changed()
    }

    @objc private func picked() { if table.clickedRow >= 0 { start(tracks[table.clickedRow]) } }

    func numberOfRows(in t: NSTableView) -> Int { tracks.count }

    func tableView(_ t: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        guard let id = col?.identifier else { return nil }
        let l = t.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? {
            let l = NSTextField(labelWithString: "")
            l.identifier = id; l.font = mono; l.lineBreakMode = .byTruncatingTail
            l.alignment = id.rawValue == "time" ? .right : .left
            return l
        }()
        let track = tracks[row]
        l.stringValue = id.rawValue == "time" ? clock(track.duration) : "\(row + 1). \(track.title)"
        l.textColor = track === current ? .white : green
        return l
    }

    func tableView(_ t: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
        t.setDropRow(-1, dropOperation: .on)  // the whole list: dropped files go at the end
        return .copy
    }

    func tableView(_ t: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        add(urls)
        return !urls.isEmpty
    }

    // MARK: Playing

    private func start(_ t: Track) {
        audio?.stop()
        current = t
        guard let a = try? AVAudioPlayer(contentsOf: t.url) else { audio = nil; return step(1) }  // unreadable: on to the next
        a.delegate = self; a.volume = Float(volume.doubleValue)
        a.play()
        audio = a
        if t.duration == nil { t.duration = a.duration }
        changed()
    }

    /// Plays the track `by` places from the current one, if there's one there.
    private func step(_ by: Int) {
        guard let t = current, let i = tracks.firstIndex(where: { $0 === t }), tracks.indices.contains(i + by) else { return changed() }
        start(tracks[i + by])
    }

    /// Winamp's play: resumes when paused or stopped, starts over when playing, or starts the selected (or first) track.
    @objc private func play() {
        if let audio {
            if audio.isPlaying { audio.currentTime = 0 } else { audio.play() }
            return changed()
        }
        if let t = table.selectedRow >= 0 ? tracks[table.selectedRow] : tracks.first { start(t) }
    }

    @objc private func pause() {  // and resumes, as Winamp's does
        guard let audio, audio.isPlaying else { return play() }
        audio.pause()
        changed()
    }

    @objc private func stop() {
        audio?.stop(); audio?.currentTime = 0
        changed()
    }

    @objc private func prev() { step(-1) }
    @objc private func next() { step(1) }

    @objc private func seeked() { audio?.currentTime = seek.doubleValue; changed() }

    @objc private func volumeChanged() {
        audio?.volume = Float(volume.doubleValue)
        UserDefaults.standard.set(volume.doubleValue, forKey: "playerVolume")
    }

    func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully ok: Bool) { step(1) }

    // MARK: Display

    /// After anything changed: the playlist, the display, the total and Now Playing.
    private func changed() {
        table.reloadData()
        tick()
        let known = tracks.compactMap(\.duration)
        total.stringValue = tracks.isEmpty ? "" : "\(tracks.count) tracks, \(clock(known.reduce(0, +)))\(known.count < tracks.count ? "+" : "")"
        nowPlaying()
    }

    private func tick() {
        let state = audio?.isPlaying == true ? "▶" : (audio?.currentTime ?? 0) > 0 ? "❚❚" : "■"
        time.stringValue = "\(state) \(clock(audio?.currentTime ?? 0))"
        if let t = current, let i = tracks.firstIndex(where: { $0 === t }) {
            song.stringValue = "\(i + 1). \(t.title) (\(clock(t.duration)))"
        } else { song.stringValue = current?.title ?? "iTherm Music Player" }
        seek.isEnabled = audio != nil
        seek.maxValue = audio?.duration ?? 1
        if NSEvent.pressedMouseButtons == 0 { seek.doubleValue = audio?.currentTime ?? 0 }  // not under a dragging knob
    }

    private func clock(_ s: Double?) -> String {
        guard let s, s.isFinite else { return "" }
        let t = Int(s)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    // MARK: Media keys and Now Playing

    private func remoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ run: @escaping () -> Void) {
            command.addTarget { [self] _ in
                guard window?.isVisible == true else { return .noActionableNowPlayingItem }
                run()
                return .success
            }
        }
        on(c.playCommand) { [self] in if audio?.isPlaying != true { play() } }
        on(c.pauseCommand) { [self] in audio?.pause(); changed() }
        on(c.togglePlayPauseCommand) { [self] in pause() }
        on(c.stopCommand) { [self] in stop() }
        on(c.nextTrackCommand) { [self] in step(1) }
        on(c.previousTrackCommand) { [self] in step(-1) }
        c.changePlaybackPositionCommand.addTarget { [self] e in
            guard let audio, let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            audio.currentTime = e.positionTime
            changed()
            return .success
        }
    }

    private func nowPlaying() {
        let c = MPNowPlayingInfoCenter.default()
        guard let audio, let t = current else { c.nowPlayingInfo = nil; c.playbackState = .stopped; return }
        c.nowPlayingInfo = [MPMediaItemPropertyTitle: t.title, MPMediaItemPropertyPlaybackDuration: audio.duration,
                            MPNowPlayingInfoPropertyElapsedPlaybackTime: audio.currentTime,
                            MPNowPlayingInfoPropertyPlaybackRate: audio.isPlaying ? 1.0 : 0.0]
        c.playbackState = audio.isPlaying ? .playing : audio.currentTime > 0 ? .paused : .stopped
    }
}
