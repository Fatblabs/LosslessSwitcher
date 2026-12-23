import AudioToolbox
import AppKit
import Combine
import Foundation
import ServiceManagement

@MainActor
final class LosslessSwitcherController: NSObject, ObservableObject {
    @Published var isAutoSwitchEnabled: Bool {
        didSet {
            defaults.set(isAutoSwitchEnabled, forKey: Defaults.autoSwitchEnabled)
            detectionGeneration += 1
            pendingMatch = nil
            didSearchCurrentTrack = false
            syncLiveFormatMonitor()
            if isAutoSwitchEnabled {
                matchCurrentTrackNow()
            }
        }
    }

    @Published var bitDepthPreference: BitDepthPreference {
        didSet {
            defaults.set(bitDepthPreference.rawValue, forKey: Defaults.bitDepthPreference)
            if isAutoSwitchEnabled {
                lastAppliedSignature = nil
                matchCurrentTrackNow()
            }
        }
    }

    @Published var isMenuBarEnabled: Bool {
        didSet {
            defaults.set(isMenuBarEnabled, forKey: Defaults.menuBarEnabled)
            if !isMenuBarEnabled, isMenuBarOnlyModeEnabled {
                isMenuBarOnlyModeEnabled = false
            }
        }
    }

    @Published var isMenuBarOnlyModeEnabled: Bool {
        didSet {
            defaults.set(isMenuBarOnlyModeEnabled, forKey: Defaults.menuBarOnlyModeEnabled)
            if isMenuBarOnlyModeEnabled, !isMenuBarEnabled {
                isMenuBarEnabled = true
            }
            onMenuBarModeChanged?()
        }
    }

    @Published private(set) var defaultOutputDevice: AudioDevice?
    @Published private(set) var currentSource: DetectedAudioSource?
    @Published private(set) var detectorStatus = "Waiting"
    @Published private(set) var lastSwitchStatus = "Ready"
    @Published private(set) var logEntries: [SwitchLogEntry] = []
    @Published private(set) var cachedTrackCount = 0
    @Published private(set) var isLaunchAtLoginEnabled = false
    @Published private(set) var isLibraryCacheScanInProgress = false

    private enum Defaults {
        static let autoSwitchEnabled = "autoSwitchEnabled"
        static let bitDepthPreference = "bitDepthPreference"
        static let menuBarEnabled = "menuBarEnabled"
        static let menuBarOnlyModeEnabled = "menuBarOnlyModeEnabled"
    }

    var onMenuBarModeChanged: (() -> Void)?
    private let defaults: UserDefaults
    private let audioManager: CoreAudioDeviceManager
    private let musicDetector: MusicPlayback
    private let formatCache: TrackFormatCache
    private let makeProbe: () -> ConsoleAudioFormatStreamProbe
    private let liveFormatMonitor = LiveConsoleAudioFormatMonitor()
    private let detectionQueue = DispatchQueue(label: "LosslessSwitcher.MusicDetection", qos: .userInitiated)
    private var timer: Timer?
    private var isDetectionInFlight = false
    private var detectionGeneration = 0
    private var pendingMatch: Bool?
    private var isTerminating = false
    private var activeProbe: ConsoleAudioFormatStreamProbe?
    private var lastAppliedSignature: String?
    private var lastObservedSourceSignature: String?
    private var lastObservedTrackIdentity: String?
    private var lastConsoleError: String?
    private var lastLiveFormatLogSignature: String?
    private var isLiveFormatMonitorActive = false
    private var liveFormatMonitorStartedAt: Date?
    private var liveFormatMonitorSuppressedTrackIdentity: String?
    private var lastDeviceRefreshDate = Date.distantPast
    private var didSearchCurrentTrack = false
    private var outputChangeNumber = 0
    private var lastInactiveDetectionDate = Date.distantPast
    private var earliestFormatDate = Date.distantPast
    private var lastAcceptedFormatDate = Date.distantPast
    private var lastProbeEnd = Date.distantPast
    private var isMusicPlaybackActive = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var pendingImmediateDetection: DispatchWorkItem?

    private let playbackPollInterval: TimeInterval = 5
    private let inactiveDetectionInterval: TimeInterval = 8
    private let deviceRefreshInterval: TimeInterval = 20
    private let liveFormatMonitorTimeout: TimeInterval = 12
    private let maximumProbeTrackCount = 200
    private let probeTrackTimeout: TimeInterval = 8
    private let probePlaybackStartTimeout: TimeInterval = 4
    private let probePlaybackSettleDuration: TimeInterval = 0.65

    private struct LibraryProbeResult: Sendable {
        let scan: MusicLibraryTrackScan
        let metadataStoredCount: Int
        let probedSources: [DetectedAudioSource]
        let failedProbeCount: Int
        let skippedProbeCount: Int
        let probeError: String?
        let restoreError: String?
    }

    override convenience init() {
        self.init(defaults: .standard, audioManager: CoreAudioDeviceManager(),
                  musicDetector: MusicSourceDetector(), formatCache: TrackFormatCache())
    }

    init(
        defaults: UserDefaults,
        audioManager: CoreAudioDeviceManager,
        musicDetector: MusicPlayback,
        formatCache: TrackFormatCache,
        makeProbe: @escaping () -> ConsoleAudioFormatStreamProbe = { ConsoleAudioFormatStreamProbe() }
    ) {
        self.defaults = defaults
        self.audioManager = audioManager
        self.musicDetector = musicDetector
        self.formatCache = formatCache
        self.makeProbe = makeProbe
        isAutoSwitchEnabled = Self.boolDefault(
            Defaults.autoSwitchEnabled,
            defaultValue: true,
            defaults: defaults
        )
        let bitDepthRawValue = defaults.object(forKey: Defaults.bitDepthPreference) as? Int
            ?? BitDepthPreference.twentyFour.rawValue
        bitDepthPreference = BitDepthPreference(rawValue: bitDepthRawValue) ?? .twentyFour
        isMenuBarEnabled = Self.boolDefault(
            Defaults.menuBarEnabled,
            defaultValue: true,
            defaults: defaults
        )
        isMenuBarOnlyModeEnabled = Self.boolDefault(
            Defaults.menuBarOnlyModeEnabled,
            defaultValue: false,
            defaults: defaults
        )

        super.init()

        cachedTrackCount = formatCache.count
    }

    func start() {
        guard timer == nil, !isTerminating else { return }
        refreshLaunchAtLoginStatus()
        configureLiveFormatMonitor()
        configureMusicNotifications()
        refreshDevices()
        startMonitoring()
        detectMusic(forceSwitch: false)
    }

    private static func boolDefault(
        _ key: String,
        defaultValue: Bool,
        defaults: UserDefaults
    ) -> Bool {
        defaults.object(forKey: key) == nil ? defaultValue : defaults.bool(forKey: key)
    }

    func prepareForTermination() -> Bool {
        guard !isTerminating else { return activeProbe != nil }
        isTerminating = true
        timer?.invalidate()
        pendingImmediateDetection?.cancel()
        workspaceObservers.forEach {
            NSWorkspace.shared.notificationCenter.removeObserver($0)
        }
        distributedObservers.forEach {
            DistributedNotificationCenter.default().removeObserver($0)
        }
        activeProbe?.stop()
        clearPlaybackState(status: "Stopped")
        audioManager.restoreOutputs()
        formatCache.flush()
        return activeProbe != nil
    }

    var supportedRatesForDefaultDevice: [Double] {
        guard let defaultOutputDevice else {
            return []
        }

        let preferredRates: [Double] = [
            44_100,
            48_000,
            88_200,
            96_000,
            176_400,
            192_000,
            352_800,
            384_000,
            705_600,
            768_000
        ]

        let exactRates = defaultOutputDevice.supportedSampleRates
            .filter(\.isFixed)
            .map(\.minimum)

        let standardRates = preferredRates.filter { defaultOutputDevice.supports(sampleRate: $0) }
        return Array(Set(exactRates + standardRates)).sorted()
    }

    func refreshDevices() {
        lastDeviceRefreshDate = Date()
        do {
            let device = try audioManager.defaultOutputDevice()
            if defaultOutputDevice != device {
                if defaultOutputDevice?.uid != device.uid {
                    lastAppliedSignature = nil
                }
                defaultOutputDevice = device
            }
        } catch {
            if defaultOutputDevice != nil { defaultOutputDevice = nil }
            lastAppliedSignature = nil
            lastSwitchStatus = error.localizedDescription
            appendLog(title: "Device Refresh Failed", detail: error.localizedDescription, isError: true)
        }
    }

    private func showPendingOutputFormat(sampleRate: Double, bitDepth: Int?) {
        guard let device = defaultOutputDevice else {
            return
        }

        defaultOutputDevice = AudioDevice(
            id: device.id,
            uid: device.uid,
            name: device.name,
            isDefaultOutput: device.isDefaultOutput,
            currentSampleRate: sampleRate,
            currentBitDepth: device.currentBitDepth,
            supportedSampleRates: device.supportedSampleRates
        )

        outputChangeNumber += 1
        let change = outputChangeNumber
        [0.35, 1.0].forEach { delay in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, !self.isTerminating, self.outputChangeNumber == change else { return }
                self.refreshDevices()
                guard delay == 1.0, let output = self.defaultOutputDevice, output.uid == device.uid,
                      !self.isLibraryCacheScanInProgress else { return }
                if abs(output.currentSampleRate - sampleRate) > 0.5 || (bitDepth != nil && bitDepth != output.currentBitDepth) {
                    let actual = formatLabel(sampleRate: output.currentSampleRate, bitDepth: output.currentBitDepth)
                    self.lastSwitchStatus = "Output reports \(actual)"
                    self.appendLog(title: "Output Format", detail: self.lastSwitchStatus, isError: false)
                }
            }
        }
    }

    func refreshDevicesIfStale() {
        guard Date().timeIntervalSince(lastDeviceRefreshDate) >= deviceRefreshInterval else {
            return
        }

        refreshDevices()
    }

    func requestMusicAccess() {
        guard !isLibraryCacheScanInProgress else { return }
        detectorStatus = "Requesting Music access..."
        detectMusic(forceSwitch: false)
    }

    func matchCurrentTrackNow() {
        guard !isLibraryCacheScanInProgress else { return }
        detectorStatus = "Checking Music..."
        detectMusic(forceSwitch: true)
    }

    func openMusic() {
        let musicURL = URL(fileURLWithPath: "/System/Applications/Music.app")
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.openApplication(at: musicURL, configuration: configuration) { [weak self] _, error in
            let errorMessage = error?.localizedDescription
            DispatchQueue.main.async { [weak self, errorMessage] in
                if let errorMessage {
                    self?.appendLog(title: "Open Music Failed", detail: errorMessage, isError: true)
                } else {
                    self?.detectorStatus = "Music opened"
                    self?.detectMusic(forceSwitch: false)
                }
            }
        }
    }

    func setManualSampleRate(_ sampleRate: Double) {
        guard !isTerminating, let device = defaultOutputDevice else { return }
        detectionGeneration += 1
        pendingMatch = nil
        do {
            let targetBitDepth = bitDepthPreference.targetBitDepth
            let changed = try audioManager.apply(
                to: device,
                sampleRate: sampleRate,
                preferredBitDepth: targetBitDepth
            )
            if changed {
                showPendingOutputFormat(sampleRate: sampleRate, bitDepth: targetBitDepth)
            } else {
                refreshDevices()
            }
            let actualDepth = defaultOutputDevice?.currentBitDepth
            lastSwitchStatus = changed
                ? "Requested \(formatLabel(sampleRate: sampleRate, bitDepth: targetBitDepth))"
                : "Output at \(formatLabel(sampleRate: sampleRate, bitDepth: actualDepth))"
            appendLog(title: "Manual Switch", detail: lastSwitchStatus, isError: false)
            lastAppliedSignature = nil
        } catch {
            refreshDevices()
            lastSwitchStatus = error.localizedDescription
            appendLog(title: "Manual Switch Failed", detail: error.localizedDescription, isError: true)
        }
    }

    func setLaunchAtLoginEnabled(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }

            refreshLaunchAtLoginStatus()
            appendLog(
                title: "Settings Updated",
                detail: enabled ? "Launch at login enabled" : "Launch at login disabled",
                isError: false
            )
        } catch {
            refreshLaunchAtLoginStatus()
            appendLog(title: "Login Item Failed", detail: error.localizedDescription, isError: true)
        }
    }

    func clearFormatCache() {
        guard !isLibraryCacheScanInProgress else { return }
        do {
            try formatCache.clear()
        } catch {
            appendLog(title: "Clear Failed", detail: error.localizedDescription, isError: true)
            return
        }
        cachedTrackCount = formatCache.count
        appendLog(title: "Song Memory Cleared", detail: "Removed all cached song formats", isError: false)
    }

    func cacheCurrentMusicView() {
        guard !isTerminating, !isLibraryCacheScanInProgress else {
            return
        }

        isLibraryCacheScanInProgress = true
        detectionGeneration += 1
        pendingMatch = nil
        lastSwitchStatus = "Scanning current view..."
        pendingImmediateDetection?.cancel()
        stopLiveFormatMonitor()

        let detector = musicDetector
        detectionQueue.async { [weak self] in
            let result = detector.scanCurrentView()

            DispatchQueue.main.async { [weak self] in
                self?.finishLibraryCacheScan(result)
            }
        }
    }

    private func finishLibraryCacheScan(_ result: MusicLibraryTrackScanResult) {
        guard !isTerminating else { return }
        switch result {
        case .success(let scan):
            let cacheableTracks = scan.tracks.filter(\.isSampleRateReliable)
            let metadataStoredCount = formatCache.storeAll(cacheableTracks)
            cachedTrackCount = formatCache.count

            let probeCandidates = formatCache.probeCandidates(in: scan.tracks)

            guard !probeCandidates.isEmpty else {
                isLibraryCacheScanInProgress = false
                finishLibraryCacheScanWithoutProbe(scan: scan, metadataStoredCount: metadataStoredCount)
                return
            }

            lastSwitchStatus = "Probing \(min(probeCandidates.count, maximumProbeTrackCount)) \(scan.scope.label.lowercased()) tracks..."
            probeLibraryTracks(scan: scan, metadataStoredCount: metadataStoredCount, candidates: probeCandidates)

        case .inactive(let message):
            isLibraryCacheScanInProgress = false
            lastSwitchStatus = message
            appendLog(title: "Song Memory Scan Skipped", detail: message, isError: true)
            syncLiveFormatMonitor()

        case .failed(let message):
            isLibraryCacheScanInProgress = false
            lastSwitchStatus = message
            appendLog(title: "Song Memory Scan Failed", detail: message, isError: true)
            syncLiveFormatMonitor()
        }
    }

    private func finishLibraryCacheScanWithoutProbe(
        scan: MusicLibraryTrackScan,
        metadataStoredCount: Int
    ) {
        let limitedSuffix = scan.scannedTrackCount < scan.totalTrackCount
            ? " Scanned first \(scan.scannedTrackCount) of \(scan.totalTrackCount)."
            : ""
        let skippedCount = scan.tracks.filter { source in
            !source.isSampleRateReliable && formatCache.format(for: source) == nil
        }.count
        let skippedSuffix = skippedCount > 0
            ? " \(skippedCount) tracks need playback probing."
            : ""

        lastSwitchStatus = "\(scan.scope.label) cache updated: \(metadataStoredCount) new"
        appendLog(
            title: "\(scan.scope.label) Cached",
            detail: "\(scan.name): \(metadataStoredCount) new from metadata.\(skippedSuffix)\(limitedSuffix)",
            isError: false
        )
        syncLiveFormatMonitor()
    }

    private func probeLibraryTracks(
        scan: MusicLibraryTrackScan,
        metadataStoredCount: Int,
        candidates: [DetectedAudioSource]
    ) {
        let detector = musicDetector
        let probeTrackTimeout = probeTrackTimeout
        let maximumProbeTrackCount = maximumProbeTrackCount
        let probePlaybackStartTimeout = probePlaybackStartTimeout
        let probePlaybackSettleDuration = probePlaybackSettleDuration
        let formatProbe = makeProbe()
        activeProbe = formatProbe

        detectionQueue.async { [weak self] in
            let snapshot = detector.capturePlaybackSnapshot()
            let probeTargets = Array(candidates.prefix(maximumProbeTrackCount))
            let skippedProbeCount = max(candidates.count - probeTargets.count, 0)
            let probeStartError = snapshot == nil ? "Could not save Music playback state" : formatProbe.start()
            var probedSources: [DetectedAudioSource] = []
            var failedProbeCount = 0
            var probeError = probeStartError
            var attemptedPlayback = false

            if probeStartError != nil {
                failedProbeCount = probeTargets.count
            } else {
                for (index, source) in probeTargets.enumerated() {
                    if let error = formatProbe.errorMessage {
                        probeError = error
                        failedProbeCount += probeTargets.count - index
                        break
                    }
                    DispatchQueue.main.async { [weak self] in
                        self?.lastSwitchStatus = "Probing \(index + 1) of \(probeTargets.count)..."
                    }

                    formatProbe.reset()
                    let startedAt = Date()
                    attemptedPlayback = true
                    if let error = detector.playTrack(
                        persistentID: source.persistentID,
                        confirmationTimeout: probePlaybackStartTimeout,
                        settleDuration: probePlaybackSettleDuration
                    ) {
                        failedProbeCount += 1
                        if Self.shouldAbortProbe(afterPlaybackError: error) {
                            probeError = error
                            failedProbeCount += max(probeTargets.count - index - 1, 0)
                            break
                        }
                        continue
                    }

                    if let format = formatProbe.waitForFormat(after: startedAt, timeout: probeTrackTimeout) {
                        probedSources.append(source.withConsoleFormat(format))
                    } else if let error = formatProbe.errorMessage {
                        probeError = error
                        failedProbeCount += probeTargets.count - index
                        break
                    } else {
                        failedProbeCount += 1
                    }
                }
            }

            formatProbe.stop()
            var restoreError: String?
            if attemptedPlayback, let snapshot {
                DispatchQueue.main.async { [weak self] in
                    self?.lastSwitchStatus = "Restoring Music..."
                }
                restoreError = detector.restorePlayback(snapshot)
            }
            let result = LibraryProbeResult(
                scan: scan,
                metadataStoredCount: metadataStoredCount,
                probedSources: probedSources,
                failedProbeCount: failedProbeCount,
                skippedProbeCount: skippedProbeCount,
                probeError: probeError,
                restoreError: restoreError
            )

            DispatchQueue.main.async { [weak self] in
                self?.finishLibraryProbe(result)
            }
        }
    }

    nonisolated private static func shouldAbortProbe(afterPlaybackError error: String) -> Bool {
        let normalizedError = error.lowercased()
        return normalizedError.contains("not running")
            || normalizedError.contains("not ready")
            || normalizedError.contains("automation")
            || normalizedError.contains("not allowed")
            || normalizedError.contains("did not start")
    }

    private func finishLibraryProbe(_ result: LibraryProbeResult) {
        activeProbe = nil
        isLibraryCacheScanInProgress = false

        let probedStoredCount = formatCache.storeAll(result.probedSources)
        if isTerminating {
            formatCache.flush()
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
            return
        }
        cachedTrackCount = formatCache.count

        let totalStoredCount = result.metadataStoredCount + probedStoredCount
        let limitedSuffix = result.scan.scannedTrackCount < result.scan.totalTrackCount
            ? " Scanned first \(result.scan.scannedTrackCount) of \(result.scan.totalTrackCount)."
            : ""
        let skippedSuffix = result.skippedProbeCount > 0
            ? " Skipped \(result.skippedProbeCount) beyond the \(maximumProbeTrackCount)-track probe limit."
            : ""
        let failedSuffix = result.failedProbeCount > 0
            ? " \(result.failedProbeCount) probes did not produce a decoder format."
            : ""
        let errorSuffix = result.probeError.map { " Probe monitor: \($0)" } ?? ""

        let restoreNote = result.restoreError.map { "Playback restore failed: \($0). " } ?? ""
        lastSwitchStatus = result.restoreError == nil
            ? "\(result.scan.scope.label) cache updated: \(totalStoredCount) new"
            : "Music playback could not be restored"
        appendLog(
            title: "\(result.scan.scope.label) Cached",
            detail: "\(restoreNote)\(result.scan.name): \(result.metadataStoredCount) metadata, \(probedStoredCount) live.\(failedSuffix)\(skippedSuffix)\(limitedSuffix)\(errorSuffix)",
            isError: result.restoreError != nil || result.probeError != nil || (result.failedProbeCount > 0 && totalStoredCount == 0)
        )
        lastProbeEnd = Date()
        earliestFormatDate = lastProbeEnd
        detectMusic(forceSwitch: false)
    }

    func refreshLaunchAtLoginStatus() {
        isLaunchAtLoginEnabled = SMAppService.mainApp.status == .enabled
    }

    private func startMonitoring() {
        let timer = Timer(timeInterval: playbackPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollTimerFired() }
        }
        timer.tolerance = 0.5
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func pollTimerFired() {
        refreshDevicesIfStale()
        guard !isLibraryCacheScanInProgress else {
            return
        }

        if !isMusicPlaybackActive {
            let now = Date()
            guard now.timeIntervalSince(lastInactiveDetectionDate) >= inactiveDetectionInterval else {
                return
            }
            lastInactiveDetectionDate = now
        }

        detectMusic(forceSwitch: false)
    }

    private func detectMusic(forceSwitch: Bool) {
        guard !isTerminating, !isLibraryCacheScanInProgress else { return }
        guard !isDetectionInFlight else {
            pendingMatch = (pendingMatch ?? false) || forceSwitch
            return
        }

        isDetectionInFlight = true
        let generation = detectionGeneration
        let detector = musicDetector
        detectionQueue.async { [weak self] in
            let result = detector.detect()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isDetectionInFlight = false
                guard !self.isTerminating, !self.isLibraryCacheScanInProgress else { return }
                if generation == self.detectionGeneration {
                    self.handle(result, forceSwitch: forceSwitch)
                }
                if let pending = self.pendingMatch {
                    self.pendingMatch = nil
                    self.detectMusic(forceSwitch: pending)
                }
            }
        }
    }

    private func configureLiveFormatMonitor() {
        liveFormatMonitor.onFormat = { [weak self] format in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isLiveFormatMonitorActive,
                      let started = self.liveFormatMonitorStartedAt, format.date >= started else { return }
                self.handleLiveFormat(format)
            }
        }

        liveFormatMonitor.onError = { [weak self] message in
            DispatchQueue.main.async { [weak self] in
                self?.recordConsoleError(message)
            }
        }
    }

    private func configureMusicNotifications() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let launchObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: NSWorkspace.shared,
            queue: .main
        ) { [weak self] notification in
            let bundleIdentifier = Self.notificationApplicationBundleIdentifier(notification)
            guard bundleIdentifier == "com.apple.Music" else {
                return
            }

            Task { @MainActor [weak self] in
                self?.scheduleImmediateDetection(forceSwitch: false)
            }
        }

        let terminateObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: NSWorkspace.shared,
            queue: .main
        ) { [weak self] notification in
            let bundleIdentifier = Self.notificationApplicationBundleIdentifier(notification)
            guard bundleIdentifier == "com.apple.Music" else {
                return
            }

            Task { @MainActor [weak self] in
                self?.detectionGeneration += 1
                self?.clearPlaybackState(status: "Music is not running")
            }
        }

        workspaceObservers = [launchObserver, terminateObserver]

        let distributedCenter = DistributedNotificationCenter.default()
        let playerInfoNames = [
            Notification.Name("com.apple.Music.playerInfo"),
            Notification.Name("com.apple.iTunes.playerInfo")
        ]

        distributedObservers = playerInfoNames.map { name in
            distributedCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleImmediateDetection(forceSwitch: false)
                }
            }
        }
    }

    nonisolated private static func notificationApplicationBundleIdentifier(_ notification: Notification) -> String? {
        (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
    }

    private func scheduleImmediateDetection(forceSwitch: Bool) {
        pendingImmediateDetection?.cancel()
        guard !isTerminating, !isLibraryCacheScanInProgress else {
            return
        }

        detectionGeneration += 1
        stopLiveFormatMonitor()
        let workItem = DispatchWorkItem { [weak self] in
            self?.detectMusic(forceSwitch: forceSwitch)
        }
        pendingImmediateDetection = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: workItem)
    }

    private func syncLiveFormatMonitor() {
        guard !isTerminating, isAutoSwitchEnabled, !isLibraryCacheScanInProgress, isMusicPlaybackActive else {
            stopLiveFormatMonitor()
            return
        }

        guard shouldRunLiveFormatMonitor() else {
            stopLiveFormatMonitor()
            return
        }

        startLiveFormatMonitor()
    }

    private func shouldRunLiveFormatMonitor() -> Bool {
        let now = Date()
        if let currentSource,
           liveFormatMonitorSuppressedTrackIdentity == identity(for: currentSource) {
            return false
        }

        if let liveFormatMonitorStartedAt,
           now.timeIntervalSince(liveFormatMonitorStartedAt) > liveFormatMonitorTimeout {
            if let currentSource {
                liveFormatMonitorSuppressedTrackIdentity = identity(for: currentSource)
            }
            return false
        }

        guard let currentSource else {
            return true
        }

        return currentSource.awaitsDecoder
    }

    private func startLiveFormatMonitor() {
        guard !isLiveFormatMonitorActive else {
            return
        }

        isLiveFormatMonitorActive = true
        liveFormatMonitorStartedAt = Date()
        liveFormatMonitor.start()
    }

    private func stopLiveFormatMonitor() {
        guard isLiveFormatMonitorActive else {
            return
        }

        isLiveFormatMonitorActive = false
        liveFormatMonitorStartedAt = nil
        liveFormatMonitor.stop()
    }

    private func handleLiveFormat(_ format: DetectedAudioFormat, manual: Bool = false) {
        guard !isTerminating, !isLibraryCacheScanInProgress, isAutoSwitchEnabled || manual,
              let source = currentSource, source.awaitsDecoder,
              format.date >= earliestFormatDate, format.date > lastAcceptedFormatDate else { return }
        if format.source == "CoreAudio decoder" {
            lastAcceptedFormatDate = format.date
        }
        let resolved = source.withConsoleFormat(format)
        updateSource(resolved)
        syncLiveFormatMonitor()
        maybeLogLiveFormat(format)
        rememberFormatIfPossible(resolved)
        switchTo(source: resolved, force: manual)
    }

    private func handle(_ result: MusicDetectionResult, forceSwitch: Bool) {
        switch result {
        case .playing(let source, let position):
            isMusicPlaybackActive = true
            let trackIdentity = identity(for: source)
            let isNewTrack = lastObservedTrackIdentity != trackIdentity
            if isNewTrack {
                stopLiveFormatMonitor()
                lastObservedTrackIdentity = trackIdentity
                lastAppliedSignature = nil
                liveFormatMonitorSuppressedTrackIdentity = nil
                let lookback = min(8, max(0, position ?? 2) + 1)
                earliestFormatDate = max(lastProbeEnd, Date().addingTimeInterval(-lookback))
                didSearchCurrentTrack = false
            }

            let resolved: DetectedAudioSource
            if !isNewTrack, let currentSource, currentSource.isSampleRateReliable,
               !source.isSampleRateReliable {
                resolved = currentSource
            } else {
                resolved = formatCache.resolve(source)
            }
            let sourceChanged = isNewTrack || currentSource != resolved
            updateSource(resolved)
            syncLiveFormatMonitor()
            if sourceChanged {
                maybeLogNewSource(resolved)
                rememberFormatIfPossible(resolved)
            }
            if isAutoSwitchEnabled || forceSwitch {
                switchTo(source: resolved, force: forceSwitch)
                if !resolved.isSampleRateReliable {
                    searchRecentLogs(forceSwitch: forceSwitch)
                }
            }

        case .inactive(let status):
            clearPlaybackState(status: status)
        case .failed(let message):
            clearPlaybackState(status: message)
            if message != "Music is not running" {
                appendLog(title: "Detector Failed", detail: message, isError: true)
            }
        }
    }

    private func updateSource(_ source: DetectedAudioSource) {
        if currentSource != source { currentSource = source }
        let status = "\(source.appName) \(formatLabel(sampleRate: source.sampleRate, bitDepth: source.bitDepth))"
        if detectorStatus != status { detectorStatus = status }
    }

    private func clearPlaybackState(status: String) {
        stopLiveFormatMonitor()
        isMusicPlaybackActive = false
        if currentSource != nil { currentSource = nil }
        if detectorStatus != status { detectorStatus = status }
        lastAppliedSignature = nil
        lastObservedSourceSignature = nil
        lastObservedTrackIdentity = nil
        lastLiveFormatLogSignature = nil
        liveFormatMonitorSuppressedTrackIdentity = nil
    }

    private func searchRecentLogs(forceSwitch: Bool) {
        guard forceSwitch || !didSearchCurrentTrack else { return }
        didSearchCurrentTrack = true
        let generation = detectionGeneration
        let track = lastObservedTrackIdentity
        let start = earliestFormatDate
        detectionQueue.async { [weak self] in
            let result = Result { try ConsoleAudioFormatDetector().detectRecentFormat(after: start) }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTerminating, self.lastObservedTrackIdentity == track else { return }
                guard generation == self.detectionGeneration else {
                    self.didSearchCurrentTrack = false
                    return
                }
                switch result {
                case .success(let format):
                    if let format { self.handleLiveFormat(format, manual: forceSwitch) }
                case .failure(let error):
                    self.recordConsoleError(error.localizedDescription)
                }
            }
        }
    }

    private func switchTo(source: DetectedAudioSource, force: Bool) {
        let targetBitDepth = targetBitDepth(for: source)
        let context = switchContext(
            sampleRate: source.sampleRate,
            bitDepth: targetBitDepth,
            reliability: source.isSampleRateReliable ? "reliable" : "unreliable",
            force: force
        )
        guard let context else {
            return
        }

        if !source.isSampleRateReliable {
            lastAppliedSignature = context.signature
            let detail = source.sampleRateNote ?? "Music did not expose a reliable stream sample rate"
            lastSwitchStatus = "Waiting for reliable Music rate"
            appendLog(title: "Apple Music Stream", detail: detail, isError: false)
            return
        }

        applySwitch(
            context,
            changedTitle: "Switched",
            matchedTitle: "Matched",
            detail: { "\(source.displayTitle) -> \($0)" }
        )
    }

    private typealias SwitchContext = (
        device: AudioDevice,
        sampleRate: Double,
        bitDepth: Int?,
        signature: String
    )

    private func switchContext(
        sampleRate: Double,
        bitDepth: Int?,
        reliability: String,
        force: Bool
    ) -> SwitchContext? {
        guard let defaultOutputDevice else {
            lastSwitchStatus = "No default output device"
            return nil
        }

        let signature = formatSignature(
            device: defaultOutputDevice,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            reliability: reliability
        )
        guard force || signature != lastAppliedSignature else {
            return nil
        }

        return (defaultOutputDevice, sampleRate, bitDepth, signature)
    }

    private func applySwitch(
        _ context: SwitchContext,
        changedTitle: String,
        matchedTitle: String,
        detail: (String) -> String
    ) {
        guard context.device.supports(sampleRate: context.sampleRate) else {
            lastAppliedSignature = context.signature
            lastSwitchStatus = "\(context.device.name) does not support \(sampleRateLabel(context.sampleRate))"
            appendLog(title: "Unsupported Rate", detail: lastSwitchStatus, isError: true)
            return
        }

        do {
            let changed = try audioManager.apply(
                to: context.device,
                sampleRate: context.sampleRate,
                preferredBitDepth: context.bitDepth
            )
            if changed {
                showPendingOutputFormat(sampleRate: context.sampleRate, bitDepth: context.bitDepth)
            } else if defaultOutputDevice?.currentSampleRate != context.sampleRate {
                refreshDevices()
            }
            lastAppliedSignature = context.signature
            lastSwitchStatus = changed
                ? "Requested \(formatLabel(sampleRate: context.sampleRate, bitDepth: context.bitDepth))"
                : "Output at \(formatLabel(sampleRate: context.sampleRate, bitDepth: defaultOutputDevice?.currentBitDepth))"
            appendLog(title: changed ? changedTitle : matchedTitle, detail: detail(lastSwitchStatus), isError: false)
        } catch {
            refreshDevices()
            lastSwitchStatus = error.localizedDescription
            appendLog(title: "Switch Failed", detail: error.localizedDescription, isError: true)
        }
    }

    private func maybeLogNewSource(_ source: DetectedAudioSource) {
        let signature = "\(source.title)-\(source.artist)-\(Int(source.sampleRate.rounded()))-\(source.bitDepth ?? 0)-\(source.formatSource)"
        guard signature != lastObservedSourceSignature else {
            return
        }

        lastObservedSourceSignature = signature
        appendLog(
            title: "Detected",
            detail: "\(source.displayTitle) at \(formatLabel(sampleRate: source.sampleRate, bitDepth: source.bitDepth)) from \(source.formatSource)",
            isError: false
        )
    }

    private func targetBitDepth(for source: DetectedAudioSource) -> Int? {
        bitDepthPreference.targetBitDepth ?? source.bitDepth
    }

    private func identity(for source: DetectedAudioSource) -> String {
        source.cacheKey ?? "\(source.title)-\(source.artist)-\(source.album)"
    }

    private func formatSignature(
        device: AudioDevice,
        sampleRate: Double,
        bitDepth: Int?,
        reliability: String
    ) -> String {
        "\(device.uid)-\(Int(sampleRate.rounded()))-\(bitDepth ?? 0)-\(reliability)"
    }

    private func maybeLogLiveFormat(_ format: DetectedAudioFormat) {
        let signature = "\(Int(format.sampleRate.rounded()))-\(format.bitDepth ?? 0)-\(format.source)"
        guard signature != lastLiveFormatLogSignature else {
            return
        }

        lastLiveFormatLogSignature = signature
        appendLog(
            title: "Live Format",
            detail: "\(formatLabel(sampleRate: format.sampleRate, bitDepth: format.bitDepth)) from \(format.source)",
            isError: false
        )
    }

    private func rememberFormatIfPossible(_ source: DetectedAudioSource) {
        let previousCount = formatCache.count
        let didChange = formatCache.store(source)
        if previousCount != formatCache.count { cachedTrackCount = formatCache.count }

        if didChange, formatCache.count > previousCount {
            appendLog(
                title: "Remembered Song",
                detail: "\(source.displayTitle) -> \(formatLabel(sampleRate: source.sampleRate, bitDepth: source.bitDepth))",
                isError: false
            )
        }
    }

    private func recordConsoleError(_ message: String?) {
        guard let message, message != lastConsoleError else {
            return
        }

        lastConsoleError = message
        appendLog(title: "Console Log Access Failed", detail: message, isError: true)
    }

    private func appendLog(title: String, detail: String, isError: Bool) {
        if logEntries.first?.title == title,
           logEntries.first?.detail == detail,
           logEntries.first?.isError == isError {
            return
        }

        logEntries.insert(
            SwitchLogEntry(date: Date(), title: title, detail: detail, isError: isError),
            at: 0
        )

        if logEntries.count > 12 {
            logEntries.removeLast(logEntries.count - 12)
        }
    }
}
