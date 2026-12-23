import Foundation

nonisolated protocol ProbeStream: AnyObject, Sendable {
    var onFormat: (@Sendable (DetectedAudioFormat) -> Void)? { get set }
    var onError: (@Sendable (String) -> Void)? { get set }
    func startSynchronously()
    func stop()
}

nonisolated final class LiveConsoleAudioFormatMonitor: ProbeStream, @unchecked Sendable {
    var onFormat: (@Sendable (DetectedAudioFormat) -> Void)?
    var onError: (@Sendable (String) -> Void)?

    private let queue = DispatchQueue(label: "LosslessSwitcher.LiveConsoleAudioFormatMonitor", qos: .utility)
    private var process: Process?
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var buffer = Data()
    private let includeQueue: Bool

    init(includeQueue: Bool = false) {
        self.includeQueue = includeQueue
    }

    func start() {
        queue.async { [weak self] in self?.startLocked() }
    }

    func startSynchronously() {
        queue.sync { startLocked() }
    }

    func stop() {
        queue.sync {
            let running = process
            detach()
            if running?.isRunning == true { running?.terminate() }
        }
    }

    private func detach() {
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        errorPipe?.fileHandleForReading.readabilityHandler = nil
        outputPipe = nil
        errorPipe = nil
        process = nil
        buffer.removeAll()
    }

    private func startLocked() {
        guard process == nil else { return }
        let output = Pipe()
        let errors = Pipe()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        child.arguments = [
            "stream", "--style", "ndjson", "--level", "info", "--predicate",
            ConsoleAudioFormatDetector.predicate(includeQueue: includeQueue).predicateFormat
        ]
        child.standardOutput = output
        child.standardError = errors
        process = child
        outputPipe = output
        errorPipe = errors

        for pipe in [output, errors] {
            let isError = pipe === errors
            pipe.fileHandleForReading.readabilityHandler = { [weak self, weak child] handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                self?.queue.async { [weak self, weak child] in
                    guard let self, let child, self.process === child else { return }
                    if isError { self.consumeError(data) } else { self.consumeOutput(data) }
                }
            }
        }

        child.terminationHandler = { [weak self] finished in
            self?.queue.async { [weak self] in
                // A delayed exit from an older stream must not detach its replacement.
                guard let self, self.process === finished else { return }
                self.detach()
                self.onError?("Live log monitor exited with status \(finished.terminationStatus)")
            }
        }
        do {
            try child.run()
        } catch {
            detach()
            onError?(error.localizedDescription)
        }
    }

    private func consumeOutput(_ data: Data) {
        guard !data.isEmpty else {
            return
        }

        buffer.append(data)
        while let newlineIndex = buffer.firstIndex(of: 10) {
            let lineData = buffer.prefix(upTo: newlineIndex)
            buffer.removeSubrange(...newlineIndex)

            if let format = ConsoleAudioFormatParser.parseStreamLine(lineData) {
                onFormat?(format)
            }
        }
    }

    private func consumeError(_ data: Data) {
        guard !data.isEmpty,
              let message = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty,
              !message.localizedCaseInsensitiveContains("filtering the log data") else {
            return
        }

        onError?(message)
    }
}
