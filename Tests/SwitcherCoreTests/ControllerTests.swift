import Foundation
import Testing
@testable import SwitcherCore

// The controller serializes calls into Music and delivers completion on the main queue.
private final class SimulatedMusic: MusicPlayback, ProbeStream, @unchecked Sendable {
    var onFormat: (@Sendable (DetectedAudioFormat) -> Void)?
    var onError: (@Sendable (String) -> Void)?
    var played: [String] = []
    var paused = false
    var restored = false
    var startFailure = false
    var missingSnapshot = false
    var failRestore = false
    var detectionCount = 0

    func startSynchronously() {
        if startFailure { onError?("No log access") }
    }
    func stop() {}

    private func song(_ id: String, reliable: Bool = false) -> DetectedAudioSource {
        DetectedAudioSource(
            appName: "Music", title: id, artist: "Test", album: "Album", kind: "", cloudStatus: "",
            persistentID: id, sampleRate: reliable ? 96_000 : 44_100, bitDepth: nil, bitRate: nil,
            formatSource: "Music metadata", isSampleRateReliable: reliable, sampleRateNote: nil
        )
    }

    func detect() -> MusicDetectionResult {
        detectionCount += 1
        return paused ? .inactive("Music is paused") : .playing(song("A", reliable: true), position: 0)
    }

    func scanCurrentView() -> MusicLibraryTrackScanResult {
        .success(.init(scope: .currentPlaylist, name: "Mix", totalTrackCount: 4, scannedTrackCount: 4,
                       tracks: [song("A"), song("B"), song("A"), song("C", reliable: true)]))
    }

    func capturePlaybackSnapshot() -> MusicPlaybackSnapshot? {
        missingSnapshot ? nil : .init(playerState: "paused", persistentID: "Original", playerPosition: 15)
    }

    func playTrack(persistentID: String, confirmationTimeout: TimeInterval, settleDuration: TimeInterval) -> String? {
        paused = false
        played.append(persistentID)
        let rate = persistentID == "A" ? 96_000.0 : 192_000.0
        let callback = onFormat
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) {
            callback?(.init(sampleRate: rate, bitDepth: 24, source: "CoreAudio decoder", date: Date()))
        }
        return nil
    }

    func restorePlayback(_ snapshot: MusicPlaybackSnapshot) -> String? {
        if failRestore { return "Missing original" }
        restored = snapshot.persistentID == "Original" && snapshot.playerPosition == 15
        paused = snapshot.playerState == "paused"
        return nil
    }
}

@MainActor
struct ControllerTests {
    private let dac = TestDAC()
    private let music = SimulatedMusic()
    private let file = URL.temporaryDirectory.appending(path: UUID().uuidString)

    private func controller() throws -> LosslessSwitcherController {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        defaults.register(defaults: ["autoSwitchEnabled": false])
        let controller = LosslessSwitcherController(
            defaults: defaults, audioManager: CoreAudioDeviceManager(hardware: dac),
            musicDetector: music, formatCache: TrackFormatCache(fileURL: file),
            makeProbe: { ConsoleAudioFormatStreamProbe(stream: music) }
        )
        controller.refreshDevices()
        return controller
    }

    private func waitFor(_ done: () -> Bool) async throws {
        for _ in 0..<200 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(done(), "Timed out waiting for controller completion")
    }

    @Test func matchDuringDetectionThenQuit() async throws {
        let controller = try controller()
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(!controller.isAutoSwitchEnabled)
        controller.requestMusicAccess()
        controller.matchCurrentTrackNow()
        try await waitFor { dac.rate == 96_000 }
        #expect(music.detectionCount == 2)
        #expect(controller.currentSource?.persistentID == "A")
        controller.matchCurrentTrackNow()
        #expect(!controller.prepareForTermination())
        try await Task.sleep(for: .milliseconds(100))
        #expect(controller.currentSource == nil)
        #expect(dac.nominalWrites == [96_000, 44_100])
        #expect(TrackFormatCache(fileURL: file).count == 1)
    }

    @Test func singleProbePassAndRestore() async throws {
        let controller = try controller()
        defer { try? FileManager.default.removeItem(at: file) }
        controller.cacheCurrentMusicView()
        controller.cacheCurrentMusicView()
        try await waitFor { !controller.isLibraryCacheScanInProgress }
        #expect(music.restored)
        #expect(music.played == ["A", "B"])
        #expect(controller.cachedTrackCount == 3)
        #expect(controller.logEntries.map(\.title) == ["Playlist Cached"])
        controller.cacheCurrentMusicView()
        try await waitFor { !controller.isLibraryCacheScanInProgress }
        #expect(music.played == ["A", "B"])
        #expect(!controller.prepareForTermination())
        let saved = try JSONDecoder().decode([String: CachedTrackFormat].self, from: Data(contentsOf: file))
        #expect(saved["persistent:A"]?.sampleRate == 96_000)
        #expect(saved["persistent:B"]?.sampleRate == 192_000)
        #expect(dac.nominalWrites.isEmpty)
    }

    @Test(arguments: [true, false])
    func noPlaybackOnProbeSetupFailure(_ missingSnapshot: Bool) async throws {
        music.paused = true
        music.missingSnapshot = missingSnapshot
        music.startFailure = !missingSnapshot
        let controller = try controller()
        defer { try? FileManager.default.removeItem(at: file) }
        controller.cacheCurrentMusicView()
        try await waitFor { !controller.isLibraryCacheScanInProgress && controller.detectorStatus == "Music is paused" }
        #expect(!controller.prepareForTermination())
        #expect(music.played.isEmpty)
        #expect(!music.restored)
        #expect(controller.cachedTrackCount == 1)
    }

    @Test func reportsRestoreFailure() async throws {
        music.failRestore = true
        let controller = try controller()
        defer { try? FileManager.default.removeItem(at: file) }
        controller.cacheCurrentMusicView()
        try await waitFor { !controller.isLibraryCacheScanInProgress }
        #expect(!controller.prepareForTermination())
        #expect(controller.logEntries.contains { $0.isError && $0.detail.contains("Missing original") })
        #expect(controller.cachedTrackCount == 3)
    }
}
