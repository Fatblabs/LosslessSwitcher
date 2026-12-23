import Foundation

nonisolated struct CachedTrackFormat: Codable, Hashable, Sendable {
    let key: String
    let title: String
    let artist: String
    let album: String
    let sampleRate: Double
    let bitDepth: Int?
    let source: String
    let updatedAt: Date

    var detectedFormat: DetectedAudioFormat {
        DetectedAudioFormat(
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            source: "Cached format",
            date: Date()
        )
    }
}

final class TrackFormatCache {
    private let maximumEntryCount = 10_000
    private let fileURL: URL
    private let writer = DispatchQueue(label: "LosslessSwitcher.CacheWriter", qos: .utility)
    private var entries: [String: CachedTrackFormat] = [:]

    init(fileURL: URL = URL.applicationSupportDirectory
        .appending(path: "LosslessSwitcher/track-format-cache.json")) {
        self.fileURL = fileURL
        load()
    }

    var count: Int {
        entries.count
    }

    func format(for source: DetectedAudioSource) -> DetectedAudioFormat? {
        guard let key = source.cacheKey,
              let entry = entries[key] else {
            return nil
        }

        return entry.detectedFormat
    }

    func resolve(_ source: DetectedAudioSource) -> DetectedAudioSource {
        guard let cached = format(for: source) else { return source }
        if source.isSampleRateReliable {
            guard abs(source.sampleRate - cached.sampleRate) < 0.5,
                  source.bitDepth == nil, cached.bitDepth != nil else { return source }
        }
        return source.withConsoleFormat(cached)
    }

    func probeCandidates(in tracks: [DetectedAudioSource]) -> [DetectedAudioSource] {
        var seen = Set<String>()
        return tracks.filter {
            !$0.isSampleRateReliable && !$0.persistentID.isEmpty
                && seen.insert($0.persistentID).inserted && format(for: $0) == nil
        }
    }

    @discardableResult
    func store(_ source: DetectedAudioSource) -> Bool {
        storeAll([source]) > 0
    }

    @discardableResult
    func storeAll(_ sources: [DetectedAudioSource]) -> Int {
        var changedCount = 0

        for source in sources {
            guard let nextEntry = cacheEntry(for: source) else {
                continue
            }

            if upsert(nextEntry) {
                changedCount += 1
            }
        }

        if changedCount > 0 {
            pruneIfNeeded()
            save()
        }

        return changedCount
    }

    func flush() {
        writer.sync {}
    }

    func clear() throws {
        flush()
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch CocoaError.fileNoSuchFile {
            // The in-memory cache can exist without a backing file.
        }
        entries.removeAll()
    }

    private func cacheEntry(for source: DetectedAudioSource) -> CachedTrackFormat? {
        guard source.isSampleRateReliable,
              source.formatSource != "Cached format",
              source.formatSource != "Music metadata fallback",
              source.sampleRate > 0, source.sampleRate < Double(Int.max),
              let key = source.cacheKey else {
            return nil
        }

        return CachedTrackFormat(
            key: key,
            title: source.displayTitle,
            artist: source.displayArtist,
            album: source.album,
            sampleRate: source.sampleRate,
            bitDepth: source.bitDepth,
            source: source.formatSource,
            updatedAt: Date()
        )
    }

    private func upsert(_ nextEntry: CachedTrackFormat) -> Bool {
        if entries[nextEntry.key]?.source == "CoreAudio decoder",
           nextEntry.source != "CoreAudio decoder" {
            return false
        }
        if let existingEntry = entries[nextEntry.key],
           existingEntry.title == nextEntry.title,
           existingEntry.artist == nextEntry.artist,
           existingEntry.album == nextEntry.album,
           abs(existingEntry.sampleRate - nextEntry.sampleRate) < 0.5,
           existingEntry.bitDepth == nextEntry.bitDepth {
            return false
        }

        entries[nextEntry.key] = nextEntry
        return true
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decodedEntries = try? JSONDecoder().decode([String: CachedTrackFormat].self, from: data) else {
            return
        }

        // Older probes promoted unconfirmed streaming metadata on timeout.
        entries = decodedEntries.filter { key, value in
            key == value.key && value.source != "Music metadata fallback"
                && value.sampleRate > 0 && value.sampleRate < Double(Int.max)
        }
        pruneIfNeeded()
    }

    private func save() {
        writer.async { [entries, fileURL] in
            do {
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try JSONEncoder().encode(entries).write(to: fileURL, options: .atomic)
            } catch {
                NSLog("Could not save song memory: \(error.localizedDescription)")
            }
        }
    }

    private func pruneIfNeeded() {
        guard entries.count > maximumEntryCount else {
            return
        }

        let keysToRemove = entries.values
            .sorted { $0.updatedAt < $1.updatedAt }
            .prefix(entries.count - maximumEntryCount)
            .map(\.key)

        keysToRemove.forEach { entries.removeValue(forKey: $0) }
    }
}
