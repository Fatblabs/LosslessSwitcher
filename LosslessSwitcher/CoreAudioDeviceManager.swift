import AudioToolbox
import CoreAudio
import Foundation

enum CoreAudioDeviceError: LocalizedError {
    case propertyUnavailable(String)
    case commandFailed(String, OSStatus)
    case unsupportedSampleRate(Double, String)
    case outputDeviceUnavailable
    case deviceUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .propertyUnavailable(let property):
            return "\(property) is not available."
        case .commandFailed(let command, let status):
            return "\(command) failed (\(status.audioErrorDescription))."
        case .unsupportedSampleRate(let sampleRate, let deviceName):
            return "\(deviceName) does not report support for \(sampleRateLabel(sampleRate))."
        case .outputDeviceUnavailable:
            return "No default output device is available."
        case .deviceUnavailable(let deviceName):
            return "\(deviceName) is no longer available."
        }
    }
}

protocol AudioHardware {
    func defaultOutputDevice() throws -> AudioDevice
    func outputDevices() throws -> [AudioDevice]
    func outputStreamIDs(for deviceID: AudioObjectID) throws -> [AudioObjectID]
    func physicalFormat(for streamID: AudioObjectID) throws -> AudioStreamBasicDescription
    func availablePhysicalFormats(for streamID: AudioObjectID) throws -> [AudioStreamRangedDescription]
    func setNominalSampleRate(_ sampleRate: Double, for deviceID: AudioObjectID) throws
    func setPhysicalFormatIfNeeded(_ format: AudioStreamBasicDescription, for streamID: AudioObjectID) throws -> Bool
}

private struct AudioOutputFormatSnapshot {
    let deviceUID: String
    let nominalSampleRate: Double
    let physicalFormats: [AudioObjectID: AudioStreamBasicDescription]

    func matches(_ device: AudioDevice) -> Bool {
        device.uid == deviceUID && abs(device.currentSampleRate - nominalSampleRate) < 0.5
    }
}

final class CoreAudioDeviceManager {
    private struct OutputChange {
        let original: AudioOutputFormatSnapshot
        let applied: AudioOutputFormatSnapshot
    }

    private var changes: [String: OutputChange] = [:]
    private let hardware: AudioHardware

    init(hardware: AudioHardware = SystemAudioHardware()) {
        self.hardware = hardware
    }

    func defaultOutputDevice() throws -> AudioDevice {
        try hardware.defaultOutputDevice()
    }

    func restoreOutputs() {
        guard !changes.isEmpty else { return }
        defer { changes.removeAll() }
        for device in (try? hardware.outputDevices()) ?? [] {
            guard let change = changes[device.uid], change.applied.matches(device) else { continue }
            do {
                let streams = try hardware.outputStreamIDs(for: device.id)
                // A different format means someone else took control after our last write.
                guard change.applied.physicalFormats.allSatisfy({ id, target in
                    !streams.contains(id) || (try? hardware.physicalFormat(for: id).isSameFormat(as: target)) == true
                }) else { continue }
                if !change.original.matches(device) {
                    try hardware.setNominalSampleRate(change.original.nominalSampleRate, for: device.id)
                }
                for id in streams where change.applied.physicalFormats[id] != nil {
                    guard let original = change.original.physicalFormats[id] else { continue }
                    _ = try hardware.setPhysicalFormatIfNeeded(original, for: id)
                }
            } catch {
                NSLog("Could not restore \(device.name): \(error.localizedDescription)")
            }
        }
    }

    func apply(to expected: AudioDevice, sampleRate: Double, preferredBitDepth: Int?) throws -> Bool {
        let device = try defaultOutputDevice()
        guard device.uid == expected.uid, !device.uid.isEmpty, device.currentSampleRate > 0 else {
            throw CoreAudioDeviceError.deviceUnavailable(expected.name)
        }
        guard device.supports(sampleRate: sampleRate) else {
            throw CoreAudioDeviceError.unsupportedSampleRate(sampleRate, device.name)
        }

        let streams = try hardware.outputStreamIDs(for: device.id)
        var formats: [AudioObjectID: AudioStreamBasicDescription] = [:]
        for id in streams {
            formats[id] = try? hardware.physicalFormat(for: id)
        }
        let original = changes[device.uid]?.original ?? AudioOutputFormatSnapshot(
            deviceUID: device.uid,
            nominalSampleRate: device.currentSampleRate, physicalFormats: formats
        )
        var changed = false
        var targets = changes[device.uid]?.applied.physicalFormats ?? [:]
        // Even if a later stream fails, a successful nominal write must be reversible.
        defer {
            if changed {
                let applied = AudioOutputFormatSnapshot(
                    deviceUID: device.uid,
                    nominalSampleRate: sampleRate, physicalFormats: targets
                )
                changes[device.uid] = OutputChange(original: original, applied: applied)
            }
        }
        if abs(device.currentSampleRate - sampleRate) > 0.5 {
            try hardware.setNominalSampleRate(sampleRate, for: device.id)
            for id in targets.keys {
                targets[id]?.mSampleRate = sampleRate
            }
            changed = true
        }

        if let preferredBitDepth {
            for id in streams {
                guard let current = formats[id], original.physicalFormats[id] != nil,
                      let selected = bestPhysicalFormat(
                        from: try hardware.availablePhysicalFormats(for: id),
                        sampleRate: sampleRate,
                        preferredBitDepth: preferredBitDepth,
                        currentFormat: current
                      ) else { continue }
                var target = selected.mFormat
                target.mSampleRate = sampleRate
                if try hardware.setPhysicalFormatIfNeeded(target, for: id) {
                    changed = true
                    targets[id] = target
                }
            }
        }

        return changed
    }

    private func bestPhysicalFormat(
        from descriptions: [AudioStreamRangedDescription],
        sampleRate: Double,
        preferredBitDepth: Int,
        currentFormat: AudioStreamBasicDescription
    ) -> AudioStreamRangedDescription? {
        let candidates = descriptions.filter { description in
            let format = description.mFormat
            let rateMatches = description.mSampleRateRange.contains(sampleRate)
                || abs(format.mSampleRate - sampleRate) < 0.5

            return rateMatches
                && format.mFormatID == kAudioFormatLinearPCM
                && format.mBitsPerChannel > 0
                && format.mChannelsPerFrame == currentFormat.mChannelsPerFrame
        }

        return candidates.max { lhs, rhs in
            score(
                lhs,
                sampleRate: sampleRate,
                preferredBitDepth: preferredBitDepth,
                currentFormat: currentFormat
            ) < score(
                rhs,
                sampleRate: sampleRate,
                preferredBitDepth: preferredBitDepth,
                currentFormat: currentFormat
            )
        }
    }

    private func score(
        _ description: AudioStreamRangedDescription,
        sampleRate: Double,
        preferredBitDepth: Int,
        currentFormat: AudioStreamBasicDescription
    ) -> Int {
        let format = description.mFormat
        var score = 0

        if abs(format.mSampleRate - sampleRate) < 0.5 {
            score += 10
        }

        let bits = Int(format.mBitsPerChannel)
        if bits == preferredBitDepth {
            score += 5_000
        } else if bits > preferredBitDepth {
            score += 3_000 - min(bits - preferredBitDepth, 256)
        } else {
            score += max(0, 1_000 - (preferredBitDepth - bits))
        }

        if (format.mFormatFlags & kAudioFormatFlagIsFloat) == 0 {
            score += 500
        }

        if format.mFormatFlags == currentFormat.mFormatFlags {
            score += 100
        }

        return score
    }

}

private struct SystemAudioHardware: AudioHardware {
    func defaultOutputDeviceID() throws -> AudioObjectID {
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)

        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &dataSize,
                &deviceID
            ),
            "Read default output device"
        )

        guard deviceID != kAudioObjectUnknown else {
            throw CoreAudioDeviceError.outputDeviceUnavailable
        }

        return deviceID
    }

    func outputDevices() throws -> [AudioDevice] {
        let defaultDeviceID = try? defaultOutputDeviceID()
        let deviceIDs = try allDeviceIDs()
        return deviceIDs.compactMap { audioDevice(for: $0, defaultDeviceID: defaultDeviceID) }
    }

    func defaultOutputDevice() throws -> AudioDevice {
        let defaultID = try defaultOutputDeviceID()
        guard let device = audioDevice(for: defaultID, defaultDeviceID: defaultID) else {
            throw CoreAudioDeviceError.outputDeviceUnavailable
        }

        return device
    }

    func setNominalSampleRate(_ sampleRate: Double, for deviceID: AudioObjectID) throws {
        var address = propertyAddress(kAudioDevicePropertyNominalSampleRate)

        guard AudioObjectHasProperty(deviceID, &address) else {
            throw CoreAudioDeviceError.propertyUnavailable("Nominal sample rate")
        }

        var settable = DarwinBoolean(false)
        try check(AudioObjectIsPropertySettable(deviceID, &address, &settable), "Check sample-rate access")
        guard settable.boolValue else {
            throw CoreAudioDeviceError.propertyUnavailable("Nominal sample rate is read-only")
        }

        var target = Float64(sampleRate)
        try check(
            AudioObjectSetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                UInt32(MemoryLayout<Float64>.size),
                &target
            ),
            "Set nominal sample rate"
        )
    }

    private func propertyAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private func allDeviceIDs() throws -> [AudioObjectID] {
        var address = propertyAddress(kAudioHardwarePropertyDevices)

        var dataSize: UInt32 = 0
        try check(
            AudioObjectGetPropertyDataSize(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &dataSize
            ),
            "Read device list size"
        )

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.stride
        var deviceIDs = Array(repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        try check(
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &dataSize,
                &deviceIDs
            ),
            "Read device list"
        )

        return deviceIDs
    }

    private func audioDevice(
        for deviceID: AudioObjectID,
        defaultDeviceID: AudioObjectID?
    ) -> AudioDevice? {
        let streamIDs = (try? outputStreamIDs(for: deviceID)) ?? []
        guard !streamIDs.isEmpty else {
            return nil
        }

        let name = (try? stringProperty(
            objectID: deviceID,
            selector: kAudioObjectPropertyName,
            scope: kAudioObjectPropertyScopeGlobal
        )) ?? "Unknown Output"
        let uid = (try? deviceUID(for: deviceID)) ?? ""
        let currentRate = (try? nominalSampleRate(for: deviceID)) ?? 0
        let currentBitDepth = currentOutputBitDepth(for: streamIDs)
        let sampleRates = (try? availableNominalSampleRates(for: deviceID)) ?? []

        return AudioDevice(
            id: deviceID,
            uid: uid,
            name: name,
            isDefaultOutput: deviceID == defaultDeviceID,
            currentSampleRate: currentRate,
            currentBitDepth: currentBitDepth,
            supportedSampleRates: sampleRates
        )
    }

    func outputStreamIDs(for deviceID: AudioObjectID) throws -> [AudioObjectID] {
        var address = propertyAddress(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput)

        guard AudioObjectHasProperty(deviceID, &address) else {
            return []
        }

        var dataSize: UInt32 = 0
        try check(
            AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize),
            "Read output stream list size"
        )

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.stride
        guard count > 0 else {
            return []
        }

        var streamIDs = Array(repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        try check(
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &streamIDs),
            "Read output stream list"
        )

        return streamIDs
    }

    private func nominalSampleRate(for deviceID: AudioObjectID) throws -> Double {
        var address = propertyAddress(kAudioDevicePropertyNominalSampleRate)

        var sampleRate = Float64(0)
        var dataSize = UInt32(MemoryLayout<Float64>.size)
        try check(
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &sampleRate),
            "Read nominal sample rate"
        )

        return Double(sampleRate)
    }

    private func deviceUID(for deviceID: AudioObjectID) throws -> String {
        try stringProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyDeviceUID,
            scope: kAudioObjectPropertyScopeGlobal
        )
    }

    private func availableNominalSampleRates(for deviceID: AudioObjectID) throws -> [AudioSampleRateRange] {
        var address = propertyAddress(kAudioDevicePropertyAvailableNominalSampleRates)

        guard AudioObjectHasProperty(deviceID, &address) else {
            return []
        }

        var dataSize: UInt32 = 0
        try check(
            AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize),
            "Read supported sample-rate size"
        )

        let count = Int(dataSize) / MemoryLayout<AudioValueRange>.stride
        guard count > 0 else {
            return []
        }

        var ranges = Array(repeating: AudioValueRange(), count: count)
        try check(
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &ranges),
            "Read supported sample rates"
        )

        return ranges
            .map { AudioSampleRateRange(minimum: $0.mMinimum, maximum: $0.mMaximum) }
            .sorted { $0.minimum < $1.minimum }
    }

    private func stringProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) throws -> String {
        var address = propertyAddress(selector, scope: scope)

        guard AudioObjectHasProperty(objectID, &address) else {
            throw CoreAudioDeviceError.propertyUnavailable("String property")
        }

        var value: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value)
        try check(status, "Read audio object string")

        return value?.takeRetainedValue() as String? ?? ""
    }

    private func currentOutputBitDepth(for streamIDs: [AudioObjectID]) -> Int? {
        for streamID in streamIDs {
            if let format = try? physicalFormat(for: streamID), format.mBitsPerChannel > 0 {
                return Int(format.mBitsPerChannel)
            }
        }

        return nil
    }

    func physicalFormat(for streamID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = propertyAddress(kAudioStreamPropertyPhysicalFormat)

        var format = AudioStreamBasicDescription()
        var dataSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(
            AudioObjectGetPropertyData(streamID, &address, 0, nil, &dataSize, &format),
            "Read stream physical format"
        )

        return format
    }

    func setPhysicalFormatIfNeeded(
        _ format: AudioStreamBasicDescription,
        for streamID: AudioObjectID
    ) throws -> Bool {
        var address = propertyAddress(kAudioStreamPropertyPhysicalFormat)

        guard AudioObjectHasProperty(streamID, &address) else {
            return false
        }

        var settable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(streamID, &address, &settable) == noErr,
              settable.boolValue else {
            return false
        }

        if let current = try? physicalFormat(for: streamID),
           current.isSameFormat(as: format) {
            return false
        }

        var target = format
        try check(
            AudioObjectSetPropertyData(
                streamID,
                &address,
                0,
                nil,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
                &target
            ),
            "Set stream physical format"
        )
        return true
    }

    func availablePhysicalFormats(for streamID: AudioObjectID) throws -> [AudioStreamRangedDescription] {
        var address = propertyAddress(kAudioStreamPropertyAvailablePhysicalFormats)

        guard AudioObjectHasProperty(streamID, &address) else {
            return []
        }

        var dataSize: UInt32 = 0
        try check(
            AudioObjectGetPropertyDataSize(streamID, &address, 0, nil, &dataSize),
            "Read stream format list size"
        )

        let count = Int(dataSize) / MemoryLayout<AudioStreamRangedDescription>.stride
        guard count > 0 else {
            return []
        }

        var descriptions = Array(repeating: AudioStreamRangedDescription(), count: count)
        try check(
            AudioObjectGetPropertyData(streamID, &address, 0, nil, &dataSize, &descriptions),
            "Read stream format list"
        )

        return descriptions
    }

    private func check(_ status: OSStatus, _ command: String) throws {
        guard status == noErr else {
            throw CoreAudioDeviceError.commandFailed(command, status)
        }
    }
}

private extension AudioValueRange {
    func contains(_ value: Double) -> Bool {
        value >= mMinimum - 0.5 && value <= mMaximum + 0.5
    }
}

private extension AudioStreamBasicDescription {
    func isSameFormat(as other: AudioStreamBasicDescription) -> Bool {
        abs(mSampleRate - other.mSampleRate) < 0.5
            && mFormatID == other.mFormatID
            && mFormatFlags == other.mFormatFlags
            && mBytesPerPacket == other.mBytesPerPacket
            && mFramesPerPacket == other.mFramesPerPacket
            && mBytesPerFrame == other.mBytesPerFrame
            && mChannelsPerFrame == other.mChannelsPerFrame
            && mBitsPerChannel == other.mBitsPerChannel
    }
}

private extension OSStatus {
    var audioErrorDescription: String {
        let bigEndian = UInt32(bitPattern: self)
        let text = [
            UInt8((bigEndian >> 24) & 0xff),
            UInt8((bigEndian >> 16) & 0xff),
            UInt8((bigEndian >> 8) & 0xff),
            UInt8(bigEndian & 0xff)
        ]

        if text.allSatisfy({ $0 >= 32 && $0 < 127 }) {
            return "'\(String(bytes: text, encoding: .macOSRoman) ?? "\(self)")'"
        }

        return "\(self)"
    }
}
