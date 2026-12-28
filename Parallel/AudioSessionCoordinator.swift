import AVFoundation
import Foundation

struct AudioRouteSnapshot: Equatable {
    let sampleRate: Double
    let outputChannels: Int
    let ioBufferDuration: TimeInterval
    let outputs: [String]
}

protocol AudioSessionControlling: AnyObject {
    var sampleRate: Double { get }
    var outputNumberOfChannels: Int { get }
    var ioBufferDuration: TimeInterval { get }
    var outputNames: [String] { get }
    var hasStereoHeadphoneOutput: Bool { get }
    var hasSupportedPsychoacousticOutput: Bool { get }
    func configureForMixedPlayback() throws
    func activate() throws
    func deactivate() throws
}

extension AudioSessionControlling {
    var hasStereoHeadphoneOutput: Bool { false }
    var hasSupportedPsychoacousticOutput: Bool { hasStereoHeadphoneOutput }
}

final class SystemAudioSession: AudioSessionControlling {
    private let session = AVAudioSession.sharedInstance()
    var sampleRate: Double { session.sampleRate }
    var outputNumberOfChannels: Int { session.outputNumberOfChannels }
    var ioBufferDuration: TimeInterval { session.ioBufferDuration }
    var outputNames: [String] { session.currentRoute.outputs.map(\.portName) }
    var hasStereoHeadphoneOutput: Bool {
        PsychoacousticOutputPolicy.stereoHeadphonesAvailable(session)
    }
    var hasSupportedPsychoacousticOutput: Bool {
        PsychoacousticOutputPolicy.supportedExternalOutput(session)
    }
    func configureForMixedPlayback() throws {
        // Playback already enables Bluetooth A2DP routing on iOS.
        // Explicit A2DP options for input-capable categories can fail with -50.
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
    }
    func activate() throws { try session.setActive(true) }
    func deactivate() throws { try session.setActive(false, options: [.notifyOthersOnDeactivation]) }
}

enum AudioSourceID: Hashable {
    case metronome
    case media(Int)
    case psychoacoustic

    fileprivate var sortKey: Int {
        switch self {
        case .metronome: return 0
        case .media(let slot): return slot + 1
        case .psychoacoustic: return 6
        }
    }
}

enum AudioCoordinatorState: Equatable {
    case inactive, activating, active, interrupted, recovering
    case failed(String)

    var label: String {
        switch self {
        case .inactive: return "Stopped"
        case .activating: return "Starting"
        case .active: return "Playing"
        case .interrupted: return "Interrupted"
        case .recovering: return "Recovering"
        case .failed: return "Needs attention"
        }
    }
}

@MainActor
final class AudioSessionCoordinator {
    private let session: AudioSessionControlling
    private let graph: AudioGraphControlling
    private let notificationCenter: NotificationCenter
    private let emergencyRouteDisarm: @Sendable () -> Void
    private var sources: [AudioSourceID: AudioPlaybackSource]
    private(set) var requestedSources: Set<AudioSourceID> = []
    private(set) var pendingResumeSources: Set<AudioSourceID> = [] {
        didSet { onResumeChange?(pendingResumeSources.count) }
    }
    private var resumeNeedsExternalOutput = false
    var onResumeChange: ((Int) -> Void)?
    private var sessionActivated = false
    private var lastHadExternalOutput = false
    private(set) var state: AudioCoordinatorState = .inactive { didSet { onStateChange?(state) } }
    private(set) var route: AudioRouteSnapshot?
    var userRequestedPlayback: Bool { requestedSources.contains(.metronome) }
    var onStateChange: ((AudioCoordinatorState) -> Void)?
    var onRouteChange: ((AudioRouteSnapshot) -> Void)?
    var onSourceError: ((AudioSourceID, String) -> Void)?
    private var observers: [NSObjectProtocol] = []

    init(session: AudioSessionControlling = SystemAudioSession(),
         graph: AudioGraphControlling,
         notificationCenter: NotificationCenter = .default,
         observeSystemNotifications: Bool = true,
         emergencyRouteDisarm: @escaping @Sendable () -> Void = {}) {
        self.session = session
        self.graph = graph
        self.sources = [.metronome: graph]
        self.notificationCenter = notificationCenter
        self.emergencyRouteDisarm = emergencyRouteDisarm
        graph.onConfigurationChange = { [weak self] in self?.engineConfigurationChanged() }
        if observeSystemNotifications { installObservers() }
    }

    deinit {
        for observer in observers { notificationCenter.removeObserver(observer) }
    }

    @discardableResult
    func register(_ source: AudioPlaybackSource, for id: AudioSourceID) -> Bool {
        guard id != .metronome, sources[id] == nil else { return false }
        sources[id] = source
        return true
    }

    func unregister(_ id: AudioSourceID) {
        guard id != .metronome else { return }
        stopPlayback(for: id)
        sources.removeValue(forKey: id)
    }

    func start() { requestPlayback(for: .metronome) }
    func stop() { stopPlayback(for: .metronome) }

    func requestPlayback(for id: AudioSourceID) {
        guard let source = sources[id] else {
            onSourceError?(id, "Audio source is not registered.")
            return
        }
        guard !requestedSources.contains(id) else { return }
        let wasPending = pendingResumeSources.contains(id)
        // A disconnected external route must not turn a group resume into speaker playback.
        if wasPending, resumeNeedsExternalOutput, !session.hasSupportedPsychoacousticOutput {
            onSourceError?(id, "Reconnect headphones or Bluetooth before resuming.")
            return
        }
        requestedSources.insert(id)

        if state == .interrupted {
            source.markInterrupted()
            return
        }

        if sessionActivated {
            do {
                try source.start(sampleRate: session.sampleRate)
                pendingResumeSources.remove(id)
                state = .active
            } catch {
                if wasPending { source.pauseForResume() } else { source.stop() }
                requestedSources.remove(id)
                onSourceError?(id, error.localizedDescription)
            }
            return
        }

        startRequestedPlayback(recovery: false)
    }

    func stopPlayback(for id: AudioSourceID) {
        let pending = pendingResumeSources.remove(id) != nil
        let requested = requestedSources.remove(id) != nil
        guard pending || requested else { return }
        sources[id]?.stop()
        guard requestedSources.isEmpty else { return }
        do {
            try deactivateSessionIfNeeded()
            state = .inactive
        } catch {
            state = .failed("Playback stopped, but the audio session could not deactivate: \(error.localizedDescription)")
        }
    }

    /// Explicitly resume only the interrupted sources, not empty slots,
    /// completed videos, or transports the user deliberately stopped.
    func resumeAll() {
        guard state != .interrupted, !pendingResumeSources.isEmpty else { return }
        guard !resumeNeedsExternalOutput || session.hasSupportedPsychoacousticOutput else {
            state = .failed("Reconnect headphones or Bluetooth before resuming playback.")
            return
        }
        for id in pendingResumeSources.sorted(by: { $0.sortKey < $1.sortKey }) {
            requestPlayback(for: id)
        }
        if pendingResumeSources.isEmpty { resumeNeedsExternalOutput = false }
    }

    // Rebuild only the metronome audio graph for live tempo edits. Every
    // media AVPlayer and the shared audio-session activation remain untouched.
    func reconfigureMetronome(_ updateEngine: () throws -> Void) throws {
        guard requestedSources.contains(.metronome), sessionActivated else {
            try updateEngine()
            return
        }
        graph.stop()
        do {
            try updateEngine()
            try graph.start(sampleRate: session.sampleRate)
            state = .active
        } catch {
            graph.stop()
            requestedSources.remove(.metronome)
            onSourceError?(.metronome, error.localizedDescription)
            if requestedSources.isEmpty {
                try? deactivateSessionIfNeeded()
                state = .failed(error.localizedDescription)
            } else {
                state = .active
            }
            throw error
        }
    }

    func interruptionBegan() {
        guard !requestedSources.isEmpty else { return }
        for id in requestedSources { sources[id]?.markInterrupted() }
        sessionActivated = false
        state = .interrupted
    }

    func interruptionEnded(shouldResume: Bool) {
        guard !requestedSources.isEmpty else { return }
        if lastHadExternalOutput && !session.hasSupportedPsychoacousticOutput {
            outputDeviceWasRemoved()
            return
        }
        guard shouldResume else {
            pendingResumeSources.formUnion(requestedSources)
            requestedSources.removeAll()
            sessionActivated = false
            state = .inactive
            return
        }
        startRequestedPlayback(recovery: true)
    }

    func outputDeviceWasRemoved() {
        emergencyRouteDisarm()
        guard !requestedSources.isEmpty || !pendingResumeSources.isEmpty else { return }
        resumeNeedsExternalOutput = true
        pendingResumeSources.formUnion(requestedSources)
        for id in requestedSources { sources[id]?.pauseForResume() }
        requestedSources.removeAll()
        try? deactivateSessionIfNeeded()
        state = .failed("Audio output disconnected. Playback stopped to reduce the risk of speaker fallback.")
    }

    func routeChanged() {
        // Not every Bluetooth loss arrives as .oldDeviceUnavailable (some
        // cars hand off through multiple route-change notifications). A
        // transition from an external device to the phone speaker must stop
        // ALL sources, without auto-resume when a device reconnects.
        let hadExternal = lastHadExternalOutput
        refreshRoute()
        if hadExternal && !session.hasSupportedPsychoacousticOutput {
            outputDeviceWasRemoved()
            return
        }
        if requestedSources.contains(.psychoacoustic)
            && !session.hasSupportedPsychoacousticOutput {
            outputDeviceWasRemoved()
        }
    }

    func mediaServicesWereLost() {
        guard !requestedSources.isEmpty else { return }
        for id in requestedSources { sources[id]?.markInterrupted() }
        sessionActivated = false
        state = .interrupted
    }

    func mediaServicesWereReset() {
        guard !requestedSources.isEmpty else { return }
        startRequestedPlayback(recovery: true)
    }

    func engineConfigurationChanged() {
        // The graph's configuration-change callback already stopped its PCM
        // nodes. Restart only requested generated sources; do not restart,
        // seek, or reconfigure the three independent AVPlayers.
        let generated: [AudioSourceID] = [.metronome, .psychoacoustic]
            .filter { requestedSources.contains($0) }
        guard !generated.isEmpty, sessionActivated else { return }
        state = .recovering
        for id in generated { sources[id]?.markRecovering() }
        refreshRoute()

        for id in generated {
            do {
                guard session.sampleRate.isFinite, session.sampleRate > 0 else {
                    throw InvalidAudioRoute.sampleRate
                }
                try sources[id]?.start(sampleRate: session.sampleRate)
            } catch {
                sources[id]?.stop()
                requestedSources.remove(id)
                onSourceError?(id, error.localizedDescription)
            }
        }
        if requestedSources.isEmpty {
            try? deactivateSessionIfNeeded()
            state = .failed("Generated audio could not recover after a route change.")
        } else {
            state = .active
        }
    }

    private func startRequestedPlayback(recovery: Bool) {
        guard !requestedSources.isEmpty else { return }
        state = recovery ? .recovering : .activating
        if recovery {
            for id in requestedSources { sources[id]?.markRecovering() }
        }
        do {
            try session.configureForMixedPlayback()
            try session.activate()
            sessionActivated = true
            refreshRoute()
            guard session.sampleRate.isFinite, session.sampleRate > 0 else {
                throw InvalidAudioRoute.sampleRate
            }
            for id in requestedSources.sorted(by: { $0.sortKey < $1.sortKey }) {
                try sources[id]?.start(sampleRate: session.sampleRate)
            }
            pendingResumeSources.subtract(requestedSources)
            if pendingResumeSources.isEmpty { resumeNeedsExternalOutput = false }
            state = .active
        } catch {
            if recovery { pendingResumeSources.formUnion(requestedSources) }
            for id in requestedSources {
                if pendingResumeSources.contains(id) { sources[id]?.pauseForResume() }
                else { sources[id]?.stop() }
            }
            requestedSources.removeAll()
            try? deactivateSessionIfNeeded()
            state = .failed(error.localizedDescription)
        }
    }

    private func deactivateSessionIfNeeded() throws {
        guard sessionActivated else { return }
        try session.deactivate()
        sessionActivated = false
    }

    private func refreshRoute() {
        let snapshot = AudioRouteSnapshot(
            sampleRate: session.sampleRate,
            outputChannels: session.outputNumberOfChannels,
            ioBufferDuration: session.ioBufferDuration,
            outputs: session.outputNames
        )
        route = snapshot
        lastHadExternalOutput = session.hasSupportedPsychoacousticOutput
        onRouteChange?(snapshot)
    }

    private func installObservers() {
        let sessionObject = AVAudioSession.sharedInstance()
        observers.append(notificationCenter.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: sessionObject, queue: .main
        ) { [weak self] notification in
            Task { @MainActor in self?.handleInterruption(notification) }
        })
        let emergencyDisarm = emergencyRouteDisarm
        observers.append(notificationCenter.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: sessionObject, queue: .main
        ) { [weak self] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                == .oldDeviceUnavailable {
                // This atomic disarm happens BEFORE the MainActor hop.
                emergencyDisarm()
            }
            Task { @MainActor in self?.handleRouteChange(notification) }
        })
        observers.append(notificationCenter.addObserver(
            forName: AVAudioSession.mediaServicesWereLostNotification,
            object: sessionObject, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.mediaServicesWereLost() }
        })
        observers.append(notificationCenter.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: sessionObject, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.mediaServicesWereReset() }
        })
    }

    private func handleInterruption(_ notification: Notification) {
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began: interruptionBegan()
        case .ended:
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            interruptionEnded(shouldResume: AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume))
        @unknown default: interruptionBegan()
        }
    }

    private func handleRouteChange(_ notification: Notification) {
        let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        if rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) == .oldDeviceUnavailable {
            outputDeviceWasRemoved()
        } else {
            routeChanged()
        }
    }
}

private enum InvalidAudioRoute: LocalizedError {
    case sampleRate
    var errorDescription: String? { "The active audio route has no valid sample rate." }
}
