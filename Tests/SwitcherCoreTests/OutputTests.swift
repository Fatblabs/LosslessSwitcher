import CoreAudio
import Testing
@testable import SwitcherCore

@MainActor
final class TestDAC: AudioHardware {
    var uid = "external"
    var rate = 44_100.0
    var depth: UInt32 = 16
    var nominalWrites: [Double] = []
    var streamWrites: [AudioObjectID] = []
    var failPhysicalWrite = false
    var connected = true

    func defaultOutputDevice() -> AudioDevice {
        AudioDevice(id: 1, uid: uid, name: "Test DAC", isDefaultOutput: true, currentSampleRate: rate,
                    currentBitDepth: Int(depth), supportedSampleRates: [.init(minimum: 44_100, maximum: 192_000)])
    }

    func outputDevices() -> [AudioDevice] { connected ? [defaultOutputDevice()] : [] }
    func outputStreamIDs(for deviceID: AudioObjectID) -> [AudioObjectID] { [10, 20] }

    func physicalFormat(for streamID: AudioObjectID) throws -> AudioStreamBasicDescription {
        guard streamID == 20 else { throw CoreAudioDeviceError.propertyUnavailable("Unreadable stream") }
        var format = AudioStreamBasicDescription()
        format.mSampleRate = rate
        format.mBitsPerChannel = depth
        format.mChannelsPerFrame = 2
        format.mFormatID = kAudioFormatLinearPCM
        return format
    }

    func availablePhysicalFormats(for streamID: AudioObjectID) throws -> [AudioStreamRangedDescription] {
        var fixed = AudioStreamRangedDescription()
        fixed.mFormat = try physicalFormat(for: streamID)
        var ranged = fixed
        ranged.mFormat.mSampleRate = 0
        ranged.mFormat.mBitsPerChannel = 24
        ranged.mSampleRateRange = AudioValueRange(mMinimum: 44_100, mMaximum: 192_000)
        var surround = fixed
        surround.mFormat.mChannelsPerFrame = 6
        surround.mFormat.mBitsPerChannel = 24
        return [surround, fixed, ranged]
    }

    func setNominalSampleRate(_ sampleRate: Double, for deviceID: AudioObjectID) {
        nominalWrites.append(sampleRate)
        rate = sampleRate
    }

    func setPhysicalFormatIfNeeded(_ format: AudioStreamBasicDescription, for streamID: AudioObjectID) throws -> Bool {
        if failPhysicalWrite { throw CoreAudioDeviceError.propertyUnavailable("Read-only") }
        #expect(format.mChannelsPerFrame == 2)
        guard format.mBitsPerChannel != depth else { return false }
        streamWrites.append(streamID)
        depth = format.mBitsPerChannel
        return true
    }
}

@MainActor
struct OutputTests {
    private let dac = TestDAC()

    @Test func restoresOriginalOnceAcrossSeveralSwitches() throws {
        let manager = CoreAudioDeviceManager(hardware: dac)
        _ = try manager.apply(to: dac.defaultOutputDevice(), sampleRate: 96_000, preferredBitDepth: 24)
        #expect(dac.depth == 24)
        _ = try manager.apply(to: dac.defaultOutputDevice(), sampleRate: 192_000, preferredBitDepth: nil)
        manager.restoreOutputs()
        manager.restoreOutputs()
        #expect(dac.nominalWrites == [96_000, 192_000, 44_100])
        #expect(dac.streamWrites == [20, 20])
        #expect(dac.depth == 16)
    }

    @Test func bitDepthOnlyDoesNotWriteNominalRate() throws {
        let manager = CoreAudioDeviceManager(hardware: dac)
        _ = try manager.apply(to: dac.defaultOutputDevice(), sampleRate: dac.rate, preferredBitDepth: 24)
        manager.restoreOutputs()
        #expect(dac.nominalWrites.isEmpty)
        #expect(dac.streamWrites == [20, 20])
    }

    @Test func partialFailureStillRestores() {
        let manager = CoreAudioDeviceManager(hardware: dac)
        dac.failPhysicalWrite = true
        #expect(throws: CoreAudioDeviceError.self) {
            try manager.apply(to: dac.defaultOutputDevice(), sampleRate: 96_000, preferredBitDepth: 24)
        }
        manager.restoreOutputs()
        #expect(dac.nominalWrites == [96_000, 44_100])
    }

    @Test(arguments: ["unplugged", "different UID", "external rate", "external depth"])
    func leaveExternalChangesAlone(_ change: String) throws {
        let manager = CoreAudioDeviceManager(hardware: dac)
        _ = try manager.apply(to: dac.defaultOutputDevice(), sampleRate: 96_000, preferredBitDepth: 24)
        switch change {
        case "unplugged": dac.connected = false
        case "different UID": dac.uid = "built-in"
        case "external rate": dac.rate = 48_000
        default: dac.depth = 32
        }
        manager.restoreOutputs()
        #expect(dac.nominalWrites == [96_000])
        #expect(dac.streamWrites == [20])
    }

    @Test func noWritesForUnsupportedUnchangedOrStaleDevice() throws {
        let manager = CoreAudioDeviceManager(hardware: dac)
        let first = dac.defaultOutputDevice()
        let changed = try manager.apply(to: first, sampleRate: dac.rate, preferredBitDepth: 16)
        #expect(!changed)
        #expect(throws: CoreAudioDeviceError.self) {
            try manager.apply(to: first, sampleRate: 384_000, preferredBitDepth: 24)
        }
        dac.uid = "built-in"
        #expect(throws: CoreAudioDeviceError.self) {
            try manager.apply(to: first, sampleRate: 96_000, preferredBitDepth: 24)
        }
        manager.restoreOutputs()
        #expect(dac.nominalWrites.isEmpty)
        #expect(dac.streamWrites.isEmpty)
    }
}
