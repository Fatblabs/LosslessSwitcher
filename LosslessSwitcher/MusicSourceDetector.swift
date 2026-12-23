import AppKit
import Foundation

enum MusicDetectionResult: Hashable, Sendable {
    case playing(DetectedAudioSource, position: TimeInterval?)
    case inactive(String)
    case failed(String)
}

nonisolated protocol MusicPlayback: Sendable {
    func detect() -> MusicDetectionResult
    func scanCurrentView() -> MusicLibraryTrackScanResult
    func capturePlaybackSnapshot() -> MusicPlaybackSnapshot?
    func playTrack(persistentID: String, confirmationTimeout: TimeInterval, settleDuration: TimeInterval) -> String?
    func restorePlayback(_ snapshot: MusicPlaybackSnapshot) -> String?
}

// All instances and their cached scripts are used on the serial detection queue.
nonisolated final class MusicSourceDetector: MusicPlayback, @unchecked Sendable {
    private let musicBundleIdentifier = "com.apple.Music"
    private let detectorScript = NSAppleScript(source: MusicSourceDetector.detectorScriptSource)
    private let currentViewScanScript = NSAppleScript(source: MusicSourceDetector.currentViewScanScriptSource)

    func detect() -> MusicDetectionResult {
        guard isMusicRunning else {
            return .inactive("Music is not running")
        }

        guard let appleScript = detectorScript else {
            return .failed("Unable to prepare Music detector")
        }

        var errorInfo: NSDictionary?
        let descriptor = appleScript.executeAndReturnError(&errorInfo)
        if let errorInfo {
            return scriptFailureResult(from: errorInfo)
        }

        guard descriptor.descriptorType == typeAEList else {
            return .failed("Music returned an unexpected response")
        }

        let playerState = descriptor.atIndex(1)?.stringValue ?? "unknown"
        guard playerState == "playing" else {
            return .inactive("Music is \(playerState)")
        }

        let sampleRate = Double(descriptor.atIndex(2)?.int32Value ?? 0)
        let bitRateValue = descriptor.atIndex(3)?.int32Value ?? 0
        let kind = descriptor.atIndex(7)?.stringValue ?? ""
        let cloudStatus = descriptor.atIndex(8)?.stringValue ?? ""
        let reliability = sampleRateReliability(sampleRate: sampleRate, kind: kind, cloudStatus: cloudStatus)
        let source = DetectedAudioSource(
            appName: "Music",
            title: descriptor.atIndex(4)?.stringValue ?? "",
            artist: descriptor.atIndex(5)?.stringValue ?? "",
            album: descriptor.atIndex(6)?.stringValue ?? "",
            kind: kind,
            cloudStatus: cloudStatus,
            persistentID: descriptor.atIndex(9)?.stringValue ?? "",
            sampleRate: sampleRate,
            bitDepth: nil,
            bitRate: bitRateValue > 0 ? Int(bitRateValue) : nil,
            formatSource: "Music metadata",
            isSampleRateReliable: reliability.isReliable,
            sampleRateNote: reliability.note
        )

        return .playing(source, position: descriptor.atIndex(10)?.doubleValue)
    }

    func scanCurrentView() -> MusicLibraryTrackScanResult {
        guard isMusicRunning else {
            return .inactive("Music is not running")
        }
        guard let script = currentViewScanScript else {
            return .failed("Unable to prepare Music library scan")
        }

        var errorInfo: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            return scriptFailureResult(from: errorInfo).libraryScanResult
        }

        return parseTrackScan(descriptor, requestedScope: .currentView)
    }

    func capturePlaybackSnapshot() -> MusicPlaybackSnapshot? {
        guard isMusicRunning,
              let script = NSAppleScript(source: Self.playbackSnapshotScriptSource) else {
            return nil
        }

        var errorInfo: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorInfo)
        guard errorInfo == nil, descriptor.descriptorType == typeAEList else {
            return nil
        }

        let snapshot = MusicPlaybackSnapshot(
            playerState: descriptor.atIndex(1)?.stringValue ?? "stopped",
            persistentID: descriptor.atIndex(2)?.stringValue ?? "",
            playerPosition: descriptor.atIndex(3)?.doubleValue ?? 0
        )
        guard snapshot.playerState == "stopped" || !snapshot.persistentID.isEmpty else { return nil }
        return snapshot
    }

    func playTrack(
        persistentID: String,
        confirmationTimeout: TimeInterval,
        settleDuration: TimeInterval
    ) -> String? {
        guard isMusicRunning else {
            return "Music is not running"
        }

        let escapedPersistentID = persistentID.escapedForAppleScriptString
        guard !escapedPersistentID.isEmpty,
              let script = NSAppleScript(
                source: Self.playTrackScriptSource(
                    persistentID: escapedPersistentID,
                    confirmationTimeout: confirmationTimeout,
                    settleDuration: settleDuration
                )
              ) else {
            return "Track is missing a persistent ID"
        }

        var errorInfo: NSDictionary?
        _ = script.executeAndReturnError(&errorInfo)
        return errorInfo.flatMap(scriptErrorMessage)
    }

    func restorePlayback(_ snapshot: MusicPlaybackSnapshot) -> String? {
        guard isMusicRunning else { return "Music is not running" }
        guard let script = NSAppleScript(source: Self.restorePlaybackScriptSource(snapshot: snapshot)) else {
            return "Unable to prepare playback restoration"
        }

        var errorInfo: NSDictionary?
        _ = script.executeAndReturnError(&errorInfo)
        return errorInfo.flatMap(scriptErrorMessage)
    }

    var isMusicRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: musicBundleIdentifier).isEmpty
    }

    static let detectorScriptSource = trackSnapshotHandlerSource + """

        tell application "Music"
            set playerState to player state as text
            if playerState is not "playing" then return {playerState}
            set trackData to my losslessSwitcherTrackSnapshot(current track)
            set trackPosition to 0
            try
                set trackPosition to player position
            end try
            return {playerState} & trackData & {trackPosition}
        end tell
        """

    static let playbackSnapshotScriptSource = """
        tell application "Music"
            set playerStateText to player state as text
            set trackPersistentID to ""
            set trackPosition to 0

            try
                set trackPersistentID to persistent ID of current track
            end try
            try
                set trackPosition to player position
            end try

            return {playerStateText, trackPersistentID, trackPosition}
        end tell
        """

    private static let stopPlaybackScriptSource = """
        tell application "Music"
            stop
            repeat 20 times
                if (player state as text) is "stopped" then return "ok"
                delay 0.05
            end repeat
            error "Music did not stop"
        end tell
        """

    static func playTrackScriptSource(
        persistentID: String,
        confirmationTimeout: TimeInterval,
        settleDuration: TimeInterval
    ) -> String {
        let attempts = max(1, Int(ceil(confirmationTimeout / 0.05)))
        let settleChecks = max(1, Int(ceil(settleDuration / 0.05)))

        return """
        tell application "Music"
            set targetTrack to missing value

            try
                set targetTrack to first track of view of front browser window whose persistent ID is "\(persistentID)"
            end try
            if targetTrack is missing value then
                try
                    set targetTrack to first track of current playlist whose persistent ID is "\(persistentID)"
                end try
            end if
            if targetTrack is missing value then
                try
                    set targetTrack to first track of library playlist 1 whose persistent ID is "\(persistentID)"
                end try
            end if
            if targetTrack is missing value then error "Track is no longer available in Music"

            try
                stop
            end try
            delay 0.05
            play targetTrack once true
            set matchedChecks to 0
            repeat \(attempts) times
                try
                    if persistent ID of current track is "\(persistentID)" and (player state as text) is "playing" then
                        if matchedChecks >= \(settleChecks) then return "ok"
                        set matchedChecks to matchedChecks + 1
                    else
                        set matchedChecks to 0
                    end if
                on error
                    set matchedChecks to 0
                end try
                delay 0.05
            end repeat

            error "Music did not start the requested probe track"
        end tell
        """
    }

    static func restorePlaybackScriptSource(snapshot: MusicPlaybackSnapshot) -> String {
        guard snapshot.playerState != "stopped" else { return stopPlaybackScriptSource }
        let persistentID = snapshot.persistentID.escapedForAppleScriptString
        let playerState = snapshot.playerState.escapedForAppleScriptString
        let playerPosition = max(snapshot.playerPosition, 0)

        return """
        tell application "Music"
            try
                stop
            end try
            delay 0.08

            try
                set targetTrack to first track of current playlist whose persistent ID is "\(persistentID)"
            on error
                set targetTrack to first track of library playlist 1 whose persistent ID is "\(persistentID)"
            end try
            play targetTrack
            repeat 40 times
                set isOriginal to false
                try
                    set isOriginal to (persistent ID of current track is "\(persistentID)")
                end try
                if isOriginal and (player state as text) is "playing" then
                    if "\(playerState)" is "paused" then pause
                    set player position to \(playerPosition)
                    return "ok"
                end if
                delay 0.05
            end repeat
            if "\(playerState)" is "paused" then stop
            error "Music did not return to the original track"
        end tell
        """
    }

    private static let trackSnapshotHandlerSource = """
        on losslessSwitcherTrackSnapshot(theTrack)
            tell application "Music"
                set trackSampleRate to 0
                set trackBitRate to 0
                set trackName to ""
                set trackArtist to ""
                set trackAlbum to ""
                set trackKind to ""
                set trackCloudStatus to ""
                set trackPersistentID to ""

                try
                    set trackSampleRate to sample rate of theTrack
                end try
                try
                    set trackBitRate to bit rate of theTrack
                end try
                try
                    set trackName to name of theTrack
                end try
                try
                    set trackArtist to artist of theTrack
                end try
                try
                    set trackAlbum to album of theTrack
                end try
                try
                    set trackKind to kind of theTrack
                end try
                try
                    set trackCloudStatus to cloud status of theTrack as text
                end try
                try
                    set trackPersistentID to persistent ID of theTrack
                end try

                return {trackSampleRate, trackBitRate, trackName, trackArtist, trackAlbum, trackKind, trackCloudStatus, trackPersistentID}
            end tell
        end losslessSwitcherTrackSnapshot
        """

    static let currentViewScanScriptSource = trackSnapshotHandlerSource + """

        tell application "Music"
            set targetPlaylist to missing value
            try
                set targetPlaylist to view of front browser window
            on error
                try
                    set targetPlaylist to current playlist
                on error
                    return {"error", "Open or play an album or playlist in Music first", "", 0, 0, {}}
                end try
            end try

            set seedTrack to missing value
            try
                set seedTrack to item 1 of selection of front browser window
            on error
                try
                    set seedTrack to current track
                on error
                    try
                        set seedTrack to track 1 of targetPlaylist
                    end try
                end try
            end try

            set playlistName to name of targetPlaylist
            set playlistIdentity to ""
            try
                set playlistIdentity to playlistIdentity & ((class of targetPlaylist) as text)
            end try
            try
                set playlistIdentity to playlistIdentity & " " & ((special kind of targetPlaylist) as text)
            end try
            set playlistLooksLibrary to false
            if playlistIdentity contains "library" or playlistIdentity contains "Library" then set playlistLooksLibrary to true
            if playlistIdentity contains "Purchased" then set playlistLooksLibrary to true

            set scanLimit to 1000
            set snapshots to {}
            set targetAlbum to ""
            set targetArtist to ""

            if playlistLooksLibrary then
                if seedTrack is not missing value then
                    try
                        set targetAlbum to album of seedTrack
                        set targetArtist to album artist of seedTrack
                        if targetArtist is "" then set targetArtist to artist of seedTrack
                    end try
                end if
                if targetAlbum is "" then return {"error", "Select a track from an album in Music first"}
                set albumTracks to every track of targetPlaylist whose album is targetAlbum
                set matchingCount to 0
                repeat with theTrack in albumTracks
                    set trackArtist to ""
                    try
                        set trackArtist to album artist of theTrack
                        if trackArtist is "" then set trackArtist to artist of theTrack
                    end try
                    if targetArtist is "" or trackArtist is targetArtist then
                        set matchingCount to matchingCount + 1
                        if matchingCount is less than or equal to scanLimit then
                            set end of snapshots to my losslessSwitcherTrackSnapshot(contents of theTrack)
                        end if
                    end if
                end repeat
                return {"ok", "currentAlbum", targetAlbum, matchingCount, count of snapshots, snapshots}
            end if

            set totalCount to count of tracks of targetPlaylist
            set scannedCount to totalCount
            if scannedCount is greater than scanLimit then set scannedCount to scanLimit
            set singleAlbum to totalCount is equal to scannedCount
            repeat with trackIndex from 1 to scannedCount
                set trackData to my losslessSwitcherTrackSnapshot(track trackIndex of targetPlaylist)
                set end of snapshots to trackData
                if trackIndex is 1 then set targetAlbum to item 5 of trackData
                if item 5 of trackData is not targetAlbum then set singleAlbum to false
            end repeat
            if singleAlbum and targetAlbum is not "" then
                return {"ok", "currentAlbum", targetAlbum, totalCount, scannedCount, snapshots}
            end if
            return {"ok", "currentPlaylist", playlistName, totalCount, scannedCount, snapshots}
        end tell
        """

    private func scriptFailureResult(from errorInfo: NSDictionary) -> MusicDetectionResult {
        let number = errorInfo[NSAppleScript.errorNumber] as? NSNumber
        let message = errorInfo[NSAppleScript.errorMessage] as? String ?? "Music automation failed"

        if number?.intValue == -1743 {
            return .failed("Music automation is not allowed. Enable LosslessSwitcher in System Settings > Privacy & Security > Automation.")
        }

        if number?.intValue == -600
            || message.localizedCaseInsensitiveContains("application isn't running")
            || message.localizedCaseInsensitiveContains("application is not running")
            || message.localizedCaseInsensitiveContains("isn't running")
            || message.localizedCaseInsensitiveContains("is not running") {
            return .inactive("Music is not ready")
        }

        return .failed(message)
    }

    private func parseTrackScan(
        _ descriptor: NSAppleEventDescriptor,
        requestedScope: MusicLibraryCacheScope
    ) -> MusicLibraryTrackScanResult {
        guard descriptor.descriptorType == typeAEList else {
            return .failed("Music returned an unexpected library scan response")
        }

        let status = descriptor.atIndex(1)?.stringValue ?? "error"
        guard status == "ok" else {
            return .failed(descriptor.atIndex(2)?.stringValue ?? "Music could not scan tracks")
        }

        let rawScope = descriptor.atIndex(2)?.stringValue ?? requestedScope.rawValue
        let scope = MusicLibraryCacheScope(rawValue: rawScope) ?? requestedScope
        let name = descriptor.atIndex(3)?.stringValue ?? scope.label
        let totalCount = Int(descriptor.atIndex(4)?.int32Value ?? 0)
        let scannedCount = Int(descriptor.atIndex(5)?.int32Value ?? 0)
        guard let trackList = descriptor.atIndex(6), trackList.descriptorType == typeAEList else {
            return .failed("Music returned no track list")
        }

        let itemCount = max(trackList.numberOfItems, 0)
        let tracks = itemCount == 0
            ? []
            : (1...itemCount).compactMap { index in
                source(fromTrackDescriptor: trackList.atIndex(index))
            }

        return .success(
            MusicLibraryTrackScan(
                scope: scope,
                name: name,
                totalTrackCount: totalCount,
                scannedTrackCount: scannedCount,
                tracks: tracks
            )
        )
    }

    private func source(fromTrackDescriptor descriptor: NSAppleEventDescriptor?) -> DetectedAudioSource? {
        guard let descriptor, descriptor.descriptorType == typeAEList else {
            return nil
        }

        let sampleRate = Double(descriptor.atIndex(1)?.int32Value ?? 0)
        let bitRateValue = descriptor.atIndex(2)?.int32Value ?? 0
        let kind = descriptor.atIndex(6)?.stringValue ?? ""
        let cloudStatus = descriptor.atIndex(7)?.stringValue ?? ""
        let reliability = sampleRateReliability(sampleRate: sampleRate, kind: kind, cloudStatus: cloudStatus)

        return DetectedAudioSource(
            appName: "Music",
            title: descriptor.atIndex(3)?.stringValue ?? "",
            artist: descriptor.atIndex(4)?.stringValue ?? "",
            album: descriptor.atIndex(5)?.stringValue ?? "",
            kind: kind,
            cloudStatus: cloudStatus,
            persistentID: descriptor.atIndex(8)?.stringValue ?? "",
            sampleRate: sampleRate,
            bitDepth: nil,
            bitRate: bitRateValue > 0 ? Int(bitRateValue) : nil,
            formatSource: "Music library metadata",
            isSampleRateReliable: reliability.isReliable,
            sampleRateNote: reliability.note
        )
    }

    private func sampleRateReliability(
        sampleRate: Double,
        kind: String,
        cloudStatus: String
    ) -> (isReliable: Bool, note: String?) {
        if sampleRate <= 0 {
            return (
                false,
                "Music has not reported this track's sample rate."
            )
        }

        let combined = "\(kind) \(cloudStatus)".lowercased()
        guard combined.contains("hls") || combined.contains("subscription") else {
            return (true, nil)
        }

        return (
            false,
            "Waiting for CoreAudio's decoder format. Music metadata reports this as \(kind.isEmpty ? "streaming media" : kind)."
        )
    }

    private func scriptErrorMessage(from errorInfo: NSDictionary) -> String {
        errorInfo[NSAppleScript.errorMessage] as? String ?? "Music automation failed"
    }
}

private extension MusicDetectionResult {
    nonisolated var libraryScanResult: MusicLibraryTrackScanResult {
        switch self {
        case .inactive(let message):
            return .inactive(message)
        case .failed(let message):
            return .failed(message)
        case .playing:
            return .failed("Music returned an unexpected playback result")
        }
    }
}

private extension String {
    nonisolated var escapedForAppleScriptString: String {
        replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
