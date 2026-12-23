import AppKit
import Foundation
import Testing
@testable import SwitcherCore

@MainActor
struct DetectionTests {
    private func track(_ id: String, rate: Double = 44_100, reliable: Bool = false) -> DetectedAudioSource {
        DetectedAudioSource(
            appName: "Music", title: id, artist: "Test", album: "Mix", kind: "", cloudStatus: "",
            persistentID: id, sampleRate: rate, bitDepth: nil, bitRate: nil, formatSource: "Music metadata",
            isSampleRateReliable: reliable, sampleRateNote: nil
        )
    }

    private let decoder = DetectedAudioFormat(
        sampleRate: 96_000, bitDepth: 24, source: "CoreAudio decoder", date: Date()
    )

    @Test func cachePersistenceAndClear() throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let cache = TrackFormatCache(fileURL: file)
        let song = track("A")
        #expect(!cache.store(song))
        #expect(cache.store(song.withConsoleFormat(decoder)))
        #expect(!cache.store(song.withConsoleFormat(decoder)))
        #expect(!cache.store(track("A", reliable: true)))
        cache.flush()
        let restored = TrackFormatCache(fileURL: file)
        #expect(restored.resolve(song).sampleRate == 96_000)
        #expect(restored.resolve(song).bitDepth == 24)
        #expect(restored.resolve(track("A", rate: 48_000, reliable: true)).sampleRate == 48_000)
        #expect(restored.probeCandidates(in: [song, track("B"), track(""), track("B"),
                                            track("C", reliable: true)]) == [track("B")])
        #expect(restored.store(track("D", reliable: true)))
        try restored.clear()
        #expect(TrackFormatCache(fileURL: file).count == 0)
        try restored.clear()
    }

    @Test func ignoreLegacyGuesses() throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let entry = CachedTrackFormat(key: "persistent:A", title: "A", artist: "Test", album: "Mix",
                                      sampleRate: 44_100, bitDepth: nil, source: "Music metadata fallback",
                                      updatedAt: Date())
        try JSONEncoder().encode([entry.key: entry]).write(to: file)
        let cache = TrackFormatCache(fileURL: file)
        #expect(cache.count == 0)
        #expect(!cache.resolve(track("A")).isSampleRateReliable)
    }

    @Test func timestampedLogParsing() throws {
        func parse(_ message: String) throws -> DetectedAudioFormat? {
            let data = try JSONEncoder().encode([
                "timestamp": "2026-12-21 14:32:45.448877-0800", "eventMessage": message
            ])
            return ConsoleAudioFormatParser.parseStreamLine(data)
        }
        let format = try #require(try parse("ACAppleLosslessDecoder.cpp Input format: 2 ch, 96000 Hz from 24-bit source"))
        #expect(format.sampleRate == 96_000)
        #expect(format.bitDepth == 24)
        let date = try Date("2026-12-21T22:32:45Z", strategy: .iso8601)
        #expect(abs(format.date.timeIntervalSince(date) - 0.448877) < 0.001)
        #expect(try parse("Creating AudioQueue sampleRate: 44100.0, channels: 2")?.sampleRate == 44_100)
        #expect(try parse("ACAppleLosslessDecoder.cpp Input format: 2 ch, inf Hz") == nil)
        #expect(try parse("Creating AudioQueue sampleRate: 0") == nil)
        #expect(ConsoleAudioFormatParser.parseStreamLine(Data("invalid".utf8)) == nil)
    }

    @Test func lateEventsAndCompetingFormats() {
        let probe = ConsoleAudioFormatStreamProbe()
        let queue = DetectedAudioFormat(sampleRate: 44_100, bitDepth: nil, source: "CoreMedia AudioQueue", date: Date())
        probe.record(decoder)
        probe.record(queue)
        #expect(probe.waitForFormat(after: decoder.date, timeout: 0.01)?.sampleRate == 96_000)
        probe.reset()
        probe.record(decoder)
        #expect(probe.waitForFormat(after: decoder.date.addingTimeInterval(1), timeout: 0.01) == nil)
        probe.record(queue)
        #expect(probe.waitForFormat(after: queue.date, timeout: 0.01)?.sampleRate == 44_100)
    }

    @Test func cancellationInterruptsWait() {
        let probe = ConsoleAudioFormatStreamProbe()
        let start = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { probe.stop() }
        #expect(probe.waitForFormat(after: start, timeout: 3) == nil)
        #expect(Date().timeIntervalSince(start) < 1)
        #expect(probe.errorMessage != nil)
    }

    @Test func compileMusicScriptsWithoutExecutingThem() throws {
        let snapshot = MusicPlaybackSnapshot(playerState: "paused", persistentID: "ABC123", playerPosition: 3.5)
        let scripts = [
            MusicSourceDetector.detectorScriptSource,
            MusicSourceDetector.currentViewScanScriptSource,
            MusicSourceDetector.playbackSnapshotScriptSource,
            MusicSourceDetector.playTrackScriptSource(persistentID: "ABC123", confirmationTimeout: 4, settleDuration: 0.65),
            MusicSourceDetector.restorePlaybackScriptSource(snapshot: snapshot),
            MusicSourceDetector.restorePlaybackScriptSource(snapshot: .init(playerState: "stopped", persistentID: "", playerPosition: 0))
        ]
        for (index, source) in scripts.enumerated() {
            let script = try #require(NSAppleScript(source: source))
            var error: NSDictionary?
            let compiled = script.compileAndReturnError(&error)
            #expect(compiled, "Script \(index): \(String(describing: error))")
        }
    }
}
