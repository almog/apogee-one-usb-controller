import CoreAudio
import Foundation
import SwiftUI

@MainActor
private final class FakeControl: HardwareControls {
    struct Write: Equatable {
        let level: HardwareLevel
        let db: Double
        let pin: UInt8?
    }

    var calls: [[String]] = []
    var writes: [Write] = []
    var closedSessions = 0
    var failWrite = false
    var holdStatus = false
    var holdVolume = false
    var coreAudio = #"{"visible":false}"#
    var gain = #"{"currentDb":17,"minimumDb":0,"maximumDb":45,"resolutionDb":1}"#
    var statusReply: CheckedContinuation<Void, Never>?
    var volumeReply: CheckedContinuation<Void, Never>?

    func run(_ arguments: [String]) async throws -> String {
        calls.append(arguments)
        if arguments.first == "status" {
            if holdStatus {
                holdStatus = false
                await withCheckedContinuation { statusReply = $0 }
            }
            return """
            {"device":{"vendorId":3168,"productId":3,"coreAudio":\(coreAudio),
              "uac":{"mainOutput":{"featureUnit":2,"mute":null,
                       "volume":{"currentDb":-24,"minimumDb":-64,"maximumDb":0}},
                     "headphone":{"featureUnit":22,"mute":false},
                     "input":{"selectorUnit":7,"sources":[
                       {"pin":4,"featureUnit":9,"name":"Inst","cliName":"inst","descriptorHint":"Inst"},
                       {"pin":1,"featureUnit":5,"name":"Int Mic","cliName":"int-mic","descriptorHint":"Mic"}],
                       "currentSource":{"pin":4,"featureUnit":9,"name":"Inst","cliName":"inst","descriptorHint":"Inst"},
                       "currentGain":\(gain)}},
              "monitor":{"attenuationWrite":{"enabled":false,"readback":false},
                         "directInputMixWrite":{"enabled":true,"dryRunOnly":false,"volumeDbRange":[-63,0]}}}}
            """
        }
        return #"{"ok":true,"command":"test","changed":true,"dryRun":false,"message":"Updated"}"#
    }

    func write(_ level: HardwareLevel, db: Double, pin: UInt8?) async throws {
        writes.append(Write(level: level, db: db, pin: pin))
        if holdVolume && level == .output {
            holdVolume = false
            await withCheckedContinuation { volumeReply = $0 }
        }
        if failWrite { throw ControlError.hardwareLevel }
    }

    func finishLevels() { closedSessions += 1 }
}

@MainActor
private final class FakePlayback: PlaybackVolume {
    var scalar: Double? = 0.3525390625
    var decibels: Double? = -26
    var isRunning = true
    var onChange: (() -> Void)?
    var writes: [Double] = []
    var error: OSStatus = noErr

    func setScalar(_ value: Double) -> OSStatus {
        writes.append(value)
        if error == noErr { scalar = value }
        return error
    }
}

@main
@MainActor
struct DeviceModelTests {
    static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Timed out waiting for the model")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func main() async throws {
        let suite = "OneMaestroTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "outputMuted")
        let helper = FakeControl()
        let playback = FakePlayback()
        let model = DeviceModel(defaults: defaults, makePlayback: { id, uid in
            precondition(id == 126 && uid == "Apogee:ONE")
            return playback
        }, controls: helper)
        let renderer = ImageRenderer(content: DeviceControls(model: model).frame(width: 700, height: 650))
        let status = ["status", "--json"]

        // Render both sides of the change so delayed SwiftUI callbacks also run.
        precondition(renderer.cgImage != nil)
        await model.refresh()
        precondition(renderer.cgImage != nil)
        await Task.yield()
        precondition(model.outputMuted, "A missing mute read must preserve the previous state")
        precondition(model.outputVolumeDb == -24 && model.inputGainDb == 17 && model.inputSource == "inst")
        precondition(helper.calls == [status] && helper.writes.isEmpty, "Rendering a refresh must not write to the device")

        helper.calls = []
        model.setMonitorVolume(-54)
        precondition(renderer.cgImage != nil)
        try await waitUntil { !model.busy }
        let monitor = ["monitor", "--json", "--volume-db", "-54"]
        precondition(helper.calls.isEmpty && helper.writes == [.init(level: .monitor, db: -54, pin: 4)],
                     "A preset must write exactly once")

        helper.writes = []
        model.setMonitorVolume(.infinity)
        model.setInputGain(.nan)
        model.setOutputVolume(-256)
        precondition(!model.busy && helper.calls.isEmpty && helper.writes.isEmpty)
        model.dryRunMonitorVolume()
        try await waitUntil { !model.busy }
        precondition(helper.calls == [monitor + ["--dry-run"]])

        helper.calls = []
        model.setOutputMuted(false)
        try await waitUntil { !model.busy }
        precondition(helper.calls == [["output", "--json", "--mute", "off"], status])
        helper.calls = []
        model.setInputSource("int-mic")
        try await waitUntil { !model.busy }
        precondition(helper.calls == [["input", "--json", "--source", "int-mic"], status, monitor])

        // A poll started before a drag returns while the first write is pending.
        helper.calls = []
        helper.holdStatus = true
        let poll = Task { await model.pollStatus() }
        try await waitUntil { helper.statusReply != nil }
        helper.holdVolume = true
        model.setOutputVolume(-21)
        try await waitUntil { helper.volumeReply != nil }
        model.setOutputVolume(-33)
        model.setOutputVolume(-55)
        model.setInputGain(34)
        poll.cancel()
        helper.statusReply?.resume()
        await poll.value
        precondition(model.outputVolumeDb == -55 && model.inputGainDb == 34)
        helper.volumeReply?.resume()
        try await waitUntil { !model.busy }
        precondition(helper.calls == [status])
        precondition(helper.writes.filter { $0.level == .output }.map(\.db) == [-21, -55])
        precondition(helper.writes.contains(.init(level: .gain, db: 34, pin: 4)))

        // Even a response arriving after the write finishes must be discarded.
        helper.statusReply = nil
        helper.holdStatus = true
        let latePoll = Task { await model.pollStatus() }
        try await waitUntil { helper.statusReply != nil }
        model.setInputGain(42)
        try await waitUntil { !model.busy }
        latePoll.cancel()
        helper.statusReply?.resume()
        await latePoll.value
        precondition(model.inputGainDb == 42 && model.outputVolumeDb == -55)

        // The native control is independent of the USB range and may be nonlinear.
        helper.coreAudio = #"{"visible":true,"deviceId":126,"uid":"Apogee:ONE"}"#
        helper.calls = []
        helper.writes = []
        await model.refresh()
        precondition(renderer.cgImage != nil)
        precondition(model.outputScalar == 0.3525390625 && model.outputVolumeDb == -26)
        playback.scalar = 0.125
        playback.decibels = -42
        playback.onChange?()
        precondition(model.outputScalar == 0.125 && model.outputVolumeDb == -42)
        await model.pollOnce()
        model.setPlaybackVolume(.nan)
        model.setPlaybackVolume(-0.1)
        model.setPlaybackVolume(1.01)
        model.setOutputVolume(-42)
        await Task.yield()
        precondition(playback.writes.isEmpty && helper.calls == [status] && helper.writes.isEmpty)

        model.editPlaybackVolume(true)
        model.setPlaybackVolume(0)
        try await waitUntil { playback.writes == [0] }
        for tick in 1...100 { model.setPlaybackVolume(Double(tick) / 100) }
        playback.onChange?()
        precondition(model.outputScalar == 1, "An older notification must not move the slider during a drag")
        await model.pollOnce()
        model.editPlaybackVolume(false)
        try await waitUntil { playback.writes == [0, 1] }
        // Simulate the driver reporting its nearest supported position.
        playback.scalar = 0.968994140625
        playback.onChange?()
        try await waitUntil { model.outputScalar == playback.scalar }
        await model.pollOnce()
        precondition(helper.calls == [status] && helper.writes.isEmpty, "Playback changes must not use USB")

        playback.error = kAudioHardwareBadDeviceError
        model.setPlaybackVolume(0.25)
        try await waitUntil { model.outputScalar == playback.scalar }
        precondition(model.message.contains("Could not change") && playback.writes == [0, 1, 0.25])
        precondition(helper.calls == [status])

        // A paused drag must keep a single session open and leave Mac volume untouched.
        let sessions = helper.closedSessions
        model.editHardwareLevel(.gain, editing: true)
        model.setInputGain(0)
        try await waitUntil { helper.writes.count == 1 }
        try await Task.sleep(for: .milliseconds(100))
        precondition(helper.closedSessions == sessions)
        for gain in 1...45 { model.setInputGain(Double(gain)) }
        model.setInputGain(46)
        await model.pollOnce()
        model.editHardwareLevel(.gain, editing: false)
        try await waitUntil { !model.busy }
        precondition(helper.closedSessions == sessions + 1)
        precondition(helper.writes == [.init(level: .gain, db: 0, pin: 4), .init(level: .gain, db: 45, pin: 4)])
        helper.writes = []
        model.editHardwareLevel(.monitor, editing: true)
        model.setMonitorVolume(-63)
        try await waitUntil { helper.writes.count == 1 }
        for db in -62...0 { model.setMonitorVolume(Double(db)) }
        model.setMonitorVolume(1)
        model.endSliderEdits()
        try await waitUntil { !model.busy }
        precondition(helper.closedSessions == sessions + 2)
        precondition(helper.writes == [.init(level: .monitor, db: -63, pin: 4), .init(level: .monitor, db: 0, pin: 4)])
        precondition(helper.calls == [status] && playback.writes == [0, 1, 0.25])

        helper.failWrite = true
        model.setMonitorVolume(-20)
        try await waitUntil { !model.busy }
        precondition(model.monitorVolumeDb == 0 && defaults.double(forKey: "monitorVolumeDb") == 0)
        helper.failWrite = false
        helper.gain = #"{"currentDb":32,"minimumDb":10,"maximumDb":63,"resolutionDb":0.5}"#
        await model.refresh()
        precondition(model.inputGainRange == 10...63 && model.inputGainStep == 0.5)
        helper.writes = []
        model.setInputGain(9.5)
        model.setInputGain(62.5)
        try await waitUntil { !model.busy }
        precondition(helper.writes == [.init(level: .gain, db: 62.5, pin: 4)])

        playback.isRunning = false
        helper.calls = []
        helper.coreAudio = #"{"visible":false}"#
        await model.pollOnce()
        precondition(helper.calls == [status])
        precondition(playback.onChange == nil && model.outputScalar == nil && model.outputVolumeDb == -24)
        print("DeviceModel tests passed")
    }
}
