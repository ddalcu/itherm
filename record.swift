// Screen recording (Record menu): the display iTherm's window is on, to ~/Movies as an HEVC .mov, with the system audio and
// the microphone, when ticked, each on an AAC track of its own. ScreenCaptureKit, as in DD Video.
//
// macOS lets an app record the screen only from the launch after it was allowed to, so without the permission Start
// Recording opens System Settings and offers to restart iTherm (TermView.restore brings the windows and tabs back).
import AppKit
import AVFoundation
import ScreenCaptureKit

final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, NSMenuItemValidation, @unchecked Sendable {
    static let shared = ScreenRecorder()

    private static var systemAudio: Bool { UserDefaults.standard.object(forKey: "recordSystemAudio") as? Bool ?? true }
    private static var microphone: Bool {
        guard #available(macOS 15, *) else { return false }  // SCStream captures the microphone from 15 on
        return UserDefaults.standard.bool(forKey: "recordMicrophone")
    }

    private let queue = DispatchQueue(label: "ScreenRecorder")  // the samples, and the writer's end
    private var stream: SCStream?, writer: AVAssetWriter?, stopButton: NSStatusItem?
    private var video: AVAssetWriterInput?, systemTrack: AVAssetWriterInput?, micTrack: AVAssetWriterInput?
    private var started = false  // the first complete frame opened the session

    // MARK: Menu

    @objc func toggle(_ sender: Any?) {
        if stream != nil { stop() } else { Task { @MainActor in await start() } }
    }

    @objc func toggleSystemAudio(_ sender: Any?) { UserDefaults.standard.set(!Self.systemAudio, forKey: "recordSystemAudio") }
    @objc func toggleMicrophone(_ sender: Any?) { UserDefaults.standard.set(!Self.microphone, forKey: "recordMicrophone") }

    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        switch i.action {
        case #selector(toggle): i.title = stream == nil ? "Start Recording" : "Stop Recording"; return true
        case #selector(toggleSystemAudio): i.state = Self.systemAudio ? .on : .off; return stream == nil
        case #selector(toggleMicrophone):
            i.state = Self.microphone ? .on : .off
            if #available(macOS 15, *) { return stream == nil }
            i.toolTip = "Needs macOS 15"; return false
        default: return true
        }
    }

    // MARK: Permissions

    /// Lists iTherm in System Settings (macOS asks once on its own), opens the pane, and offers the restart it takes.
    private func askForScreenAccess() {
        CGRequestScreenCaptureAccess()
        openSettings("Privacy_ScreenCapture")
        let a = NSAlert()
        a.messageText = "Allow iTherm to record the screen"
        a.informativeText = "Turn on iTherm in System Settings › Privacy & Security › Screen & System Audio Recording, then restart iTherm: macOS lets it record only from its next launch. Your windows and tabs reopen, with fresh shells."
        a.addButton(withTitle: "Restart iTherm")
        a.addButton(withTitle: "Later")
        if a.runModal() == .alertFirstButtonReturn { relaunch() }
    }

    private func openSettings(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    /// Quits, and opens iTherm again once this process is gone (two at once would fight over the fan lock).
    private func relaunch() {
        let me = Bundle.main.bundleURL.pathExtension == "app" ? ["/usr/bin/open", Bundle.main.bundlePath] : [Bundle.main.executablePath!]
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; exec \"$@\"", "sh"] + me
        try? p.run()
        NSApp.terminate(nil)
    }

    private func fail(_ message: String, _ info: String, settings pane: String? = nil) {
        let a = NSAlert()
        a.messageText = message
        a.informativeText = info
        if let pane {
            a.addButton(withTitle: "Open System Settings")
            a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn { openSettings(pane) }
        } else { a.runModal() }
    }

    // MARK: Recording

    @MainActor private func start() async {
        guard CGPreflightScreenCaptureAccess() else { return askForScreenAccess() }
        let system = Self.systemAudio, mic = Self.microphone
        if mic, !(await AVCaptureDevice.requestAccess(for: .audio)) {
            return fail("iTherm can't use the microphone", "Turn on iTherm in System Settings › Privacy & Security › Microphone, or untick Record ▸ Microphone.", settings: "Privacy_Microphone")
        }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = URL.moviesDirectory.appending(path: "iTherm Recording \(f.string(from: .now)).mov")
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let screen = (NSApp.keyWindow?.screen ?? NSScreen.main)?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            guard let display = content.displays.first(where: { $0.displayID == screen }) ?? content.displays.first else {
                throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "No display to record."])
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let scale = CGFloat(filter.pointPixelScale)
            let width = Int(filter.contentRect.width * scale) & ~1, height = Int(filter.contentRect.height * scale) & ~1

            let config = SCStreamConfiguration()
            config.width = width
            config.height = height
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            config.showsCursor = true
            config.capturesAudio = system
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
            if #available(macOS 15, *) { config.captureMicrophone = mic }

            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            ])
            video.expectsMediaDataInRealTime = true
            writer.add(video)
            func audioTrack() -> AVAssetWriterInput {
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160_000,
                ])
                input.expectsMediaDataInRealTime = true
                writer.add(input)
                return input
            }
            (self.writer, self.video, started) = (writer, video, false)
            systemTrack = system ? audioTrack() : nil
            micTrack = mic ? audioTrack() : nil
            guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            if system { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
            if #available(macOS 15, *), mic { try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
            self.stream = stream
            do { try await stream.startCapture() } catch { self.stream = nil; throw error }
        } catch {
            writer?.cancelWriting()
            writer = nil
            return fail("Recording didn't start", error.localizedDescription)
        }
        let button = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        button.button?.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "Stop Recording")
        button.button?.toolTip = "Stop Recording"
        button.button?.target = self
        button.button?.action = #selector(toggle)
        stopButton = button
    }

    private func stop() {
        guard let stream else { return }
        self.stream = nil
        stopButton.map(NSStatusBar.system.removeStatusItem)
        stopButton = nil
        Task { @MainActor in
            try? await stream.stopCapture()
            let saved: Result<URL, Error> = await withCheckedContinuation { done in
                queue.async { [self] in
                    guard let writer else { return done.resume(returning: .failure(CocoaError(.fileWriteUnknown))) }
                    self.writer = nil
                    guard started else {
                        writer.cancelWriting()
                        return done.resume(returning: .failure(CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "Nothing was recorded."])))
                    }
                    for t in [video, systemTrack, micTrack] { t?.markAsFinished() }
                    writer.finishWriting {
                        done.resume(returning: writer.status == .completed ? .success(writer.outputURL) : .failure(writer.error ?? CocoaError(.fileWriteUnknown)))
                    }
                }
            }
            switch saved {
            case .success(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
            case .failure(let error): fail("The recording wasn't saved", error.localizedDescription)
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard buffer.isValid, let writer, writer.status == .writing else { return }
        let input: AVAssetWriterInput?
        if type == .screen {  // idle frames carry no image: only complete ones are written
            guard let info = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  info.first?[.status] as? Int == SCFrameStatus.complete.rawValue else { return }
            if !started { writer.startSession(atSourceTime: buffer.presentationTimeStamp); started = true }
            input = video
        } else { input = type == .audio ? systemTrack : micTrack }
        if started, let input, input.isReadyForMoreMediaData { input.append(buffer) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {  // e.g. the display went away
        DispatchQueue.main.async { self.stop() }
    }
}
