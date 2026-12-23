import Foundation
import OSLog

struct DetectedAudioFormat: Hashable, Sendable {
    let sampleRate: Double
    let bitDepth: Int?
    let source: String
    let date: Date
}

nonisolated final class ConsoleAudioFormatDetector: @unchecked Sendable {
    static func predicate(includeQueue: Bool) -> NSPredicate {
        let decoder = "(subsystem == 'com.apple.coreaudio' AND eventMessage CONTAINS[c] 'ACAppleLosslessDecoder.cpp' AND eventMessage CONTAINS[c] 'Input format:')"
        let queue = "(subsystem == 'com.apple.coremedia' AND eventMessage CONTAINS[c] 'Creating AudioQueue' AND eventMessage CONTAINS[c] 'sampleRate:')"
        let filter = includeQueue ? "(\(decoder) OR \(queue))" : decoder
        return NSPredicate(format: "process == 'Music' AND \(filter)")
    }

    func detectRecentFormat(
        lookback: TimeInterval = 8,
        after minimumDate: Date? = nil
    ) throws -> DetectedAudioFormat? {
        let store = try OSLogStore.local()
        let position = store.position(timeIntervalSinceEnd: -lookback)
        var decoder: DetectedAudioFormat?
        var fallback: DetectedAudioFormat?

        for entry in try store.getEntries(at: position, matching: Self.predicate(includeQueue: true)) {
            guard let logEntry = entry as? OSLogEntryLog,
                  let format = ConsoleAudioFormatParser.parse(logEntry) else {
                continue
            }

            if let minimumDate, format.date < minimumDate {
                continue
            }

            if format.source == "CoreAudio decoder" {
                decoder = format
            } else {
                fallback = format
            }
        }

        return decoder ?? fallback
    }
}

nonisolated final class ConsoleAudioFormatStreamProbe: @unchecked Sendable {
    private let stream: ProbeStream
    private let condition = NSCondition()
    private var decoder: DetectedAudioFormat?
    private var fallback: DetectedAudioFormat?
    private var latestError: String?

    init(stream: ProbeStream = LiveConsoleAudioFormatMonitor(includeQueue: true)) {
        self.stream = stream
        stream.onFormat = { [weak self] format in self?.record(format) }
        stream.onError = { [weak self] message in self?.recordError(message) }
    }

    func start() -> String? {
        guard errorMessage == nil else { return errorMessage }
        stream.startSynchronously()
        return errorMessage
    }

    func stop() {
        recordError("Probe cancelled")
        stream.stop()
    }

    func reset() {
        condition.lock()
        decoder = nil
        fallback = nil
        condition.unlock()
    }

    func record(_ format: DetectedAudioFormat) {
        condition.lock()
        if format.source == "CoreAudio decoder" {
            decoder = format
        } else {
            fallback = format
        }
        condition.broadcast()
        condition.unlock()
    }

    func waitForFormat(after minimumDate: Date, timeout: TimeInterval) -> DetectedAudioFormat? {
        let deadline = Date().addingTimeInterval(timeout)
        var fallbackDeadline: Date?
        condition.lock()
        defer { condition.unlock() }
        while latestError == nil {
            if let decoder, decoder.date >= minimumDate { return decoder }
            if let fallback, fallback.date >= minimumDate {
                if fallbackDeadline == nil {
                    fallbackDeadline = min(deadline, Date().addingTimeInterval(1.2))
                }
                if let fallbackDeadline, Date() >= fallbackDeadline { return fallback }
            }
            if Date() >= deadline { break }
            condition.wait(until: fallbackDeadline ?? deadline)
        }
        return nil
    }

    var errorMessage: String? {
        condition.lock()
        defer { condition.unlock() }
        return latestError
    }

    private func recordError(_ message: String) {
        condition.lock()
        if latestError == nil { latestError = message }
        condition.broadcast()
        condition.unlock()
    }
}

nonisolated enum ConsoleAudioFormatParser {
    private struct LogLine: Decodable {
        let timestamp: String
        let eventMessage: String
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        return formatter
    }()

    static func parse(_ entry: OSLogEntryLog) -> DetectedAudioFormat? {
        parse(message: entry.composedMessage, date: entry.date)
    }

    static func parseStreamLine(_ data: Data) -> DetectedAudioFormat? {
        guard let line = try? JSONDecoder().decode(LogLine.self, from: data),
              let date = timestampFormatter.date(from: line.timestamp) else { return nil }
        return parse(message: line.eventMessage, date: date)
    }

    private static func parse(message: String, date: Date) -> DetectedAudioFormat? {
        if message.contains("ACAppleLosslessDecoder.cpp"),
           message.contains("Input format:"),
           let sampleRateText = message.substring(between: "ch, ", and: " Hz"),
           let sampleRate = Double(sampleRateText.trimmedForNumber),
           sampleRate > 0, sampleRate < Double(Int.max) {
            return DetectedAudioFormat(
                sampleRate: sampleRate,
                bitDepth: message
                    .substring(between: "from ", and: "-bit source")
                    .flatMap { Int($0.trimmedForNumber) },
                source: "CoreAudio decoder",
                date: date
            )
        }

        if message.contains("Creating AudioQueue"),
           let sampleRateText = message.substring(after: "sampleRate:")?.trimmedForNumber.leadingNumberToken,
           let sampleRate = Double(sampleRateText),
           sampleRate > 0, sampleRate < Double(Int.max) {
            return DetectedAudioFormat(
                sampleRate: sampleRate,
                bitDepth: nil,
                source: "CoreMedia AudioQueue",
                date: date
            )
        }

        return nil
    }
}

private extension String {
    nonisolated func substring(between start: String, and end: String) -> String? {
        guard let startRange = range(of: start),
              let endRange = range(of: end, range: startRange.upperBound..<endIndex) else {
            return nil
        }

        return String(self[startRange.upperBound..<endRange.lowerBound])
    }

    nonisolated var trimmedForNumber: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ",;"))
    }

    nonisolated func substring(after start: String) -> String? {
        guard let startRange = range(of: start) else {
            return nil
        }

        return String(self[startRange.upperBound...])
    }

    nonisolated var leadingNumberToken: String {
        let scalars = unicodeScalars.prefix { scalar in
            CharacterSet.decimalDigits.contains(scalar) || scalar.value == 46
        }

        return String(String.UnicodeScalarView(scalars))
    }
}
