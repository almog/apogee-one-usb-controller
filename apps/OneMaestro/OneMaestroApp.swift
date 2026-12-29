import AppKit
import Combine
import CoreAudio
import Foundation
import SwiftUI

struct StatusEnvelope: Decodable {
    let device: DeviceStatus
}

struct CommandEnvelope: Decodable {
    let ok: Bool
    let command: String
    let changed: Bool
    let dryRun: Bool
    let message: String
}

struct DeviceStatus: Decodable {
    let vendorId: Int
    let productId: Int
    let coreAudio: CoreAudioStatus
    let uac: UACStatus
    let monitor: MonitorStatus
}

struct CoreAudioStatus: Decodable {
    let visible: Bool
    let deviceId: AudioDeviceID?
    let name: String?
    let manufacturer: String?
    let uid: String?
    let nominalSampleRate: Double?
    let inputChannels: Int?
    let outputChannels: Int?
    let defaultRoles: DefaultRoles?
}

struct DefaultRoles: Decodable {
    let input: Bool
    let output: Bool
    let systemOutput: Bool
}

struct UACStatus: Decodable {
    let mainOutput: OutputStatus
    let headphone: HeadphoneStatus
    let input: InputStatus
}

struct OutputStatus: Decodable {
    let featureUnit: Int
    let mute: Bool?
    let volume: VolumeStatus
}

struct HeadphoneStatus: Decodable {
    let featureUnit: Int
    let mute: Bool?
}

struct InputStatus: Decodable {
    let selectorUnit: Int
    let sources: [InputSourceStatus]
    let currentSource: InputSourceStatus?
    let currentGain: VolumeStatus?
}

struct InputSourceStatus: Decodable, Identifiable, Hashable {
    let pin: Int
    let featureUnit: Int
    let name: String
    let cliName: String
    let descriptorHint: String
    let phantomPower: Bool?
    let hiZ: Bool?
    let microphone: Bool?
    let externalInput: Bool?

    var id: String { cliName }
}

struct VolumeStatus: Decodable {
    let currentDb: Double?
    let minimumDb: Double?
    let maximumDb: Double?
    let resolutionDb: Double?
}

struct MonitorStatus: Decodable {
    let attenuationWrite: MonitorWriteStatus
    let directInputMixWrite: MonitorMixStatus
}

struct MonitorWriteStatus: Decodable {
    let enabled: Bool
    let readback: Bool
    let bRequest: Int?
    let audibleEffectConfirmed: Bool?
    let volumeDbRange: [Double]?
}

struct MonitorMixStatus: Decodable {
    let enabled: Bool
    let dryRunOnly: Bool
    let bRequest: Int?
    let rawDirection: String?
    let levelRange: [Int]?
    let volumeDbRange: [Double]?
}

enum ControlError: LocalizedError {
    case missingTool
    case commandFailed(Int32, String)
    case hardwareLevel

    var errorDescription: String? {
        switch self {
        case .missingTool:
            return "one-control was not found."
        case let .commandFailed(code, output):
            return "one-control exited \(code): \(output)"
        case .hardwareLevel:
            return "Could not set the hardware level. Refresh to check the ONE and selected input."
        }
    }
}

enum HardwareLevel: String, Sendable {
    case output = "outputVolumeDb"
    case gain = "inputGainDb"
    case monitor = "monitorVolumeDb"
}

protocol HardwareControls: Sendable {
    func run(_ arguments: [String]) async throws -> String
    func write(_ level: HardwareLevel, db: Double, pin: UInt8?) async throws
    func finishLevels() async
}

actor OneControlExecutor: HardwareControls {
    static let shared = OneControlExecutor()
    private var session: ONELevelSession?

    func write(_ level: HardwareLevel, db: Double, pin: UInt8?) throws {
        if session == nil { session = ONELevelSession.open() }
        guard let session else { throw ControlError.hardwareLevel }
        let ok: Bool
        switch level {
        case .output:
            ok = session.setOutputDb(db)
        case .gain:
            ok = pin.map { session.setGainDb(db, forPin: $0) } ?? false
        case .monitor:
            ok = pin.map { session.setMonitorDb(db, forPin: $0) } ?? false
        }
        guard ok else { throw ControlError.hardwareLevel }
    }

    func finishLevels() {
        session = nil
    }

    func run(_ arguments: [String]) throws -> String {
        // Never leave a USB session open across a helper call or source switch.
        finishLevels()
        let toolURL = try controlToolURL()
        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()

        process.executableURL = toolURL
        process.arguments = arguments
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        try process.run()
        process.waitUntilExit()

        let output = String(data: outputPipe.fileHandleForReading.readDataToEndOfFile(),
                            encoding: .utf8) ?? ""
        let error = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(),
                           encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            throw ControlError.commandFailed(process.terminationStatus,
                                             (error.isEmpty ? output : error).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output
    }

    private static func controlToolURL() throws -> URL {
        if let bundled = Bundle.main.url(forResource: "one-control", withExtension: nil) {
            return bundled
        }

        let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/one-control")
        if FileManager.default.isExecutableFile(atPath: local.path) {
            return local
        }

        throw ControlError.missingTool
    }

    private func controlToolURL() throws -> URL {
        try Self.controlToolURL()
    }
}

@MainActor
protocol PlaybackVolume: AnyObject {
    var scalar: Double? { get }
    var decibels: Double? { get }
    var isRunning: Bool { get }
    var onChange: (() -> Void)? { get set }
    func setScalar(_ value: Double) -> OSStatus
}

// Address the ONE explicitly, even when another device is the default output.
@MainActor
final class MacPlaybackVolume: PlaybackVolume {
    private let device: AudioDeviceID
    private var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                                     mScope: kAudioDevicePropertyScopeOutput,
                                                     mElement: kAudioObjectPropertyElementMain)
    private var listener: AudioObjectPropertyListenerBlock?
    var onChange: (() -> Void)?

    init?(device: AudioDeviceID, uid: String?) {
        self.device = device
        var writable: DarwinBoolean = false
        guard device != kAudioObjectUnknown,
              AudioObjectIsPropertySettable(device, &address, &writable) == noErr,
              writable.boolValue else { return nil }
        if let uid {
            var property = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                      mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
            var value: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout.size(ofValue: value))
            guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr,
                  let value, value.takeRetainedValue() as String == uid else { return nil }
        }

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.onChange?() }
        }
        if AudioObjectAddPropertyListenerBlock(device, &address, .main, block) == noErr {
            listener = block
        }
    }

    deinit {
        if let listener {
            AudioObjectRemovePropertyListenerBlock(device, &address, .main, listener)
        }
    }

    var isRunning: Bool {
        var property = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: running))
        return AudioObjectGetPropertyData(device, &property, 0, nil, &size, &running) == noErr && running != 0
    }

    var scalar: Double? { read(kAudioDevicePropertyVolumeScalar) }
    var decibels: Double? { read(kAudioDevicePropertyVolumeDecibels) }

    private func read(_ selector: AudioObjectPropertySelector) -> Double? {
        var property = address
        property.mSelector = selector
        var value: Float32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr,
              size == MemoryLayout<Float32>.size, value.isFinite else { return nil }
        return Double(value)
    }

    func setScalar(_ value: Double) -> OSStatus {
        var scalar = Float32(value)
        return AudioObjectSetPropertyData(device, &address, 0, nil,
                                          UInt32(MemoryLayout<Float32>.size), &scalar)
    }
}

@MainActor
final class DeviceModel: ObservableObject {
    @Published private(set) var status: DeviceStatus?
    @Published private(set) var outputScalar: Double?
    @Published private(set) var outputVolumeDb: Double = -20
    @Published private(set) var outputMuted = false
    @Published private(set) var inputSource = "ext-48v-mic"
    @Published private(set) var inputGainDb: Double = 0
    @Published private(set) var monitorVolumeDb: Double = -48
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published private(set) var lastSeenUID = ""

    private let defaults: UserDefaults
    private let controls: HardwareControls
    private var busyCount = 0
    private var statusRevision = 0
    private var pendingLevels: [HardwareLevel: Double] = [:]
    private var activeLevels: Set<HardwareLevel> = []
    private var editingLevel: HardwareLevel?
    private let makePlayback: (AudioDeviceID, String?) -> PlaybackVolume?
    private var playback: PlaybackVolume?
    private var editingPlayback = false
    private var pendingScalar: Double?
    private var scalarTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard,
         makePlayback: @escaping @MainActor (AudioDeviceID, String?) -> PlaybackVolume? = {
             MacPlaybackVolume(device: $0, uid: $1)
         },
         controls: HardwareControls = OneControlExecutor.shared) {
        self.defaults = defaults
        self.makePlayback = makePlayback
        self.controls = controls
        loadPersistedState()
    }

    var outputRange: ClosedRange<Double> {
        range(from: status?.uac.mainOutput.volume, fallback: -64...0)
    }

    var inputGainRange: ClosedRange<Double> {
        range(from: status?.uac.input.currentGain, fallback: 0...63)
    }

    var inputGainStep: Double {
        step(from: status?.uac.input.currentGain)
    }

    var outputStep: Double {
        step(from: status?.uac.mainOutput.volume)
    }

    var canAdjustInputGain: Bool {
        guard let input = status?.uac.input, input.currentSource?.cliName == inputSource,
              let minimum = input.currentGain?.minimumDb,
              let maximum = input.currentGain?.maximumDb else { return false }
        return minimum < maximum
    }

    var canAdjustMonitor: Bool {
        guard let mix = status?.monitor.directInputMixWrite else { return false }
        return mix.enabled && !mix.dryRunOnly && status?.uac.input.currentSource?.cliName == inputSource
    }

    var monitorRange: ClosedRange<Double> {
        guard let values = status?.monitor.directInputMixWrite.volumeDbRange,
              values.count == 2, values[0] < values[1] else {
            return -63...0
        }
        return values[0]...values[1]
    }

    func refresh() async {
        guard !busy else { return }
        beginBusy()
        defer { endBusy() }
        await reloadStatus()
    }

    func pollStatus() async {
        while !Task.isCancelled {
            await pollOnce()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func pollOnce() async {
        guard !busy, !editingPlayback, scalarTask == nil else { return }
        // Opening the USB helper can interrupt an active stream. The native
        // volume listener and this readback both work without opening USB.
        if playback?.isRunning == true {
            readPlaybackVolume()
            return
        }
        await reloadStatus()
    }

    // Only UI binding setters and explicit buttons initiate writes. Device reads update
    // the published values directly, even when SwiftUI renders the changes later.
    func setOutputVolume(_ value: Double) {
        guard status?.coreAudio.visible == false, outputRange.contains(value) else { return }
        scheduleLevel(.output, db: value)
    }

    func editPlaybackVolume(_ editing: Bool) {
        editingPlayback = editing
        if !editing { readPlaybackVolume() }
    }

    func setPlaybackVolume(_ value: Double) {
        guard let playback, outputScalar != nil, (0...1).contains(value) else { return }
        outputScalar = value
        pendingScalar = value
        guard scalarTask == nil else { return }
        // Keep the latest drag position and issue at most one write per frame.
        scalarTask = Task { @MainActor in
            while !Task.isCancelled, let target = self.pendingScalar {
                self.pendingScalar = nil
                let result = playback.setScalar(target)
                if result != noErr {
                    self.message = "Could not change macOS volume (\(result))"
                    self.editingPlayback = false
                    break
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard !Task.isCancelled else { return }
            self.scalarTask = nil
            self.readPlaybackVolume()
        }
    }

    func setOutputMuted(_ muted: Bool) {
        guard !busy, muted != outputMuted else { return }
        outputMuted = muted
        performUpdate {
            await self.runCommand(["output", "--mute", muted ? "on" : "off"], reload: true)
        }
    }

    func setInputSource(_ source: String) {
        guard !busy, source != inputSource else { return }
        inputSource = source
        performUpdate {
            if await self.runCommand(["input", "--source", source], reload: true), self.canAdjustMonitor {
                await self.runCommand(["monitor", "--volume-db", self.dbArgument(self.monitorVolumeDb)], reload: false)
            }
        }
    }

    func setInputGain(_ value: Double) {
        guard canAdjustInputGain, inputGainRange.contains(value) else { return }
        scheduleLevel(.gain, db: value)
    }

    func setMonitorVolume(_ value: Double) {
        guard canAdjustMonitor, monitorRange.contains(value) else { return }
        scheduleLevel(.monitor, db: value.rounded())
    }

    func dryRunMonitorVolume() {
        let db = dbArgument(monitorVolumeDb)
        performUpdate {
            await self.runCommand(["monitor", "--volume-db", db, "--dry-run"], reload: false)
        }
    }

    func editHardwareLevel(_ level: HardwareLevel, editing: Bool) {
        if editing {
            editingLevel = level
        } else if editingLevel == level {
            editingLevel = nil
        }
    }

    func endSliderEdits() {
        editingLevel = nil
        editPlaybackVolume(false)
    }

    private func scheduleLevel(_ level: HardwareLevel, db: Double) {
        let pin = level == .output ? nil : status?.uac.input.currentSource.flatMap { UInt8(exactly: $0.pin) }
        guard level == .output || pin != nil else { return }
        let key: ReferenceWritableKeyPath<DeviceModel, Double>
        switch level {
        case .output: key = \.outputVolumeDb
        case .gain: key = \.inputGainDb
        case .monitor: key = \.monitorVolumeDb
        }
        let previous = self[keyPath: key]
        if editingLevel == level && previous == db { return }
        self[keyPath: key] = db
        pendingLevels[level] = db
        guard activeLevels.insert(level).inserted else { return }
        performUpdate {
            var applied = previous
            // Keep a single USB connection even if the user pauses mid-drag.
            // Only the newest requested position needs to reach the hardware.
            repeat {
                if let target = self.pendingLevels.removeValue(forKey: level) {
                    do {
                        try await self.controls.write(level, db: target, pin: pin)
                        applied = target
                        self.defaults.set(target, forKey: level.rawValue)
                        self.message = "Ready"
                    } catch {
                        self.message = error.localizedDescription
                        if self.pendingLevels[level] == nil { self[keyPath: key] = applied }
                    }
                }
                try? await Task.sleep(for: .milliseconds(40))
            } while self.editingLevel == level || self.pendingLevels[level] != nil
            self.activeLevels.remove(level)
            if self.activeLevels.isEmpty {
                await self.controls.finishLevels()
            }
        }
    }

    private func performUpdate(_ action: @escaping @MainActor () async -> Void) {
        // Invalidate any poll already in flight before yielding to the helper.
        statusRevision += 1
        beginBusy()
        Task { @MainActor in
            defer { self.endBusy() }
            await action()
        }
    }

    @discardableResult
    private func runCommand(_ command: [String], reload: Bool) async -> Bool {
        do {
            let output = try await controls.run(jsonCommand(command))
            let result = try JSONDecoder().decode(CommandEnvelope.self, from: Data(output.utf8))
            message = result.message
            persistEditableState()
            if reload {
                await reloadStatus()
            }
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    private func reloadStatus() async {
        statusRevision += 1
        let revision = statusRevision
        let levelsInFlight = activeLevels
        do {
            let output = try await controls.run(["status", "--json"])
            guard revision == statusRevision else { return }
            let decoded = try JSONDecoder().decode(StatusEnvelope.self, from: Data(output.utf8))
            updatePlaybackDevice(decoded.device.coreAudio)
            status = decoded.device
            if !decoded.device.coreAudio.visible, !levelsInFlight.contains(.output) {
                outputVolumeDb = decoded.device.uac.mainOutput.volume.currentDb ?? outputVolumeDb
            }
            outputMuted = decoded.device.uac.mainOutput.mute ?? outputMuted
            inputSource = decoded.device.uac.input.currentSource?.cliName ?? inputSource
            if !levelsInFlight.contains(.gain) {
                inputGainDb = decoded.device.uac.input.currentGain?.currentDb ?? inputGainDb
            }
            lastSeenUID = decoded.device.coreAudio.uid ?? lastSeenUID
            persistEditableState()
            message = decoded.device.coreAudio.visible && outputScalar == nil
                ? "macOS output volume unavailable" : "Ready"
        } catch {
            guard revision == statusRevision else { return }
            updatePlaybackDevice(nil)
            status = nil
            message = error.localizedDescription
        }
    }

    private func beginBusy() {
        busyCount += 1
        busy = true
    }

    private func endBusy() {
        busyCount = max(0, busyCount - 1)
        busy = busyCount > 0
    }

    private func range(from volume: VolumeStatus?, fallback: ClosedRange<Double>) -> ClosedRange<Double> {
        guard let min = volume?.minimumDb, let max = volume?.maximumDb, min < max else {
            return fallback
        }
        return min...max
    }

    private func step(from volume: VolumeStatus?) -> Double {
        guard let step = volume?.resolutionDb, step > 0 else { return 1 }
        return step
    }

    private func dbArgument(_ value: Double) -> String {
        String(format: "%.0f", value)
    }

    private func updatePlaybackDevice(_ info: CoreAudioStatus?) {
        if playback != nil, info?.visible == true,
           status?.coreAudio.deviceId == info?.deviceId, status?.coreAudio.uid == info?.uid {
            readPlaybackVolume()
            return
        }

        scalarTask?.cancel()
        scalarTask = nil
        pendingScalar = nil
        editingPlayback = false
        playback?.onChange = nil
        playback = nil
        outputScalar = nil
        guard let info, info.visible, let id = info.deviceId, id != kAudioObjectUnknown else { return }
        playback = makePlayback(id, info.uid)
        playback?.onChange = { [weak self] in self?.readPlaybackVolume() }
        readPlaybackVolume()
    }

    private func readPlaybackVolume() {
        guard !editingPlayback, scalarTask == nil, let playback else { return }
        guard let scalar = playback.scalar, (0...1).contains(scalar) else {
            outputScalar = nil
            return
        }
        if outputScalar != scalar { outputScalar = scalar }
        if let db = playback.decibels, outputVolumeDb != db { outputVolumeDb = db }
    }

    private func jsonCommand(_ command: [String]) -> [String] {
        guard let first = command.first, first != "status", !command.contains("--json") else {
            return command
        }
        return [first, "--json"] + command.dropFirst()
    }

    private func loadPersistedState() {
        if defaults.object(forKey: "outputVolumeDb") != nil {
            outputVolumeDb = defaults.double(forKey: "outputVolumeDb")
        }
        if defaults.object(forKey: "outputMuted") != nil {
            outputMuted = defaults.bool(forKey: "outputMuted")
        }
        if let source = defaults.string(forKey: "inputSource") {
            inputSource = source
        }
        if defaults.object(forKey: "inputGainDb") != nil {
            inputGainDb = defaults.double(forKey: "inputGainDb")
        }
        if defaults.object(forKey: "monitorVolumeDb") != nil {
            monitorVolumeDb = defaults.double(forKey: "monitorVolumeDb")
        }
        if let uid = defaults.string(forKey: "lastSeenUID") {
            lastSeenUID = uid
        }
    }

    private func persistEditableState() {
        // A different command may finish before the queued level reaches the ONE.
        if !activeLevels.contains(.output) { defaults.set(outputVolumeDb, forKey: HardwareLevel.output.rawValue) }
        defaults.set(outputMuted, forKey: "outputMuted")
        defaults.set(inputSource, forKey: "inputSource")
        if !activeLevels.contains(.gain) { defaults.set(inputGainDb, forKey: HardwareLevel.gain.rawValue) }
        if !activeLevels.contains(.monitor) { defaults.set(monitorVolumeDb, forKey: HardwareLevel.monitor.rawValue) }
        defaults.set(lastSeenUID, forKey: "lastSeenUID")
    }
}

struct ContentView: View {
    @StateObject private var model = DeviceModel()

    var body: some View {
        DeviceControls(model: model)
            .task { await model.pollStatus() }
    }
}

struct DeviceControls: View {
    @ObservedObject var model: DeviceModel
    private let monitorPresets: [(label: String, value: Double)] = [
        ("Silent", -63),
        ("Quiet", -54),
        ("Medium", -36),
        ("Loud", -18),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            Divider()
            outputSection
            inputSection
            monitorSection
            diagnosticsSection
            Spacer(minLength: 0)
            footer
        }
        .padding(22)
        .frame(minWidth: 620, minHeight: 540)
        .onDisappear { model.endSliderEdits() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.status?.coreAudio.name ?? "Apogee ONE")
                    .font(.title2.weight(.semibold))
                Text(statusLine)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await model.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .help("Refresh")
            .disabled(model.busy)
        }
    }

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Output")
            HStack(spacing: 12) {
                if model.status?.coreAudio.visible == false {
                    Slider(value: Binding(get: { model.outputVolumeDb }, set: model.setOutputVolume),
                           in: model.outputRange, step: model.outputStep,
                           onEditingChanged: { model.editHardwareLevel(.output, editing: $0) })
                        .accessibilityLabel("Hardware output")
                    Text(dbText(model.outputVolumeDb))
                        .monospacedDigit()
                        .frame(width: 72, alignment: .trailing)
                } else {
                    Slider(value: Binding(get: { model.outputScalar ?? 0 }, set: model.setPlaybackVolume),
                           in: 0...1, onEditingChanged: model.editPlaybackVolume)
                        .accessibilityLabel("macOS output")
                        .disabled(model.outputScalar == nil)
                    Text(model.outputScalar.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "—")
                        .monospacedDigit()
                        .frame(width: 72, alignment: .trailing)
                }
            }
            Toggle("Mute", isOn: Binding(get: { model.outputMuted }, set: model.setOutputMuted))
                .disabled(model.busy)
        }
    }

    private var inputSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Input")
            HStack(spacing: 12) {
                Picker("Source", selection: Binding(get: { model.inputSource }, set: model.setInputSource)) {
                    ForEach(model.status?.uac.input.sources ?? []) { source in
                        Text(source.name).tag(source.cliName)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(model.busy)
            }
            Text(inputModeLine)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Slider(value: Binding(get: { model.inputGainDb }, set: model.setInputGain),
                       in: model.inputGainRange, step: model.inputGainStep,
                       onEditingChanged: { model.editHardwareLevel(.gain, editing: $0) })
                    .accessibilityLabel("Input gain")
                    .disabled(!model.canAdjustInputGain)
                Text(dbText(model.inputGainDb))
                    .monospacedDigit()
                    .frame(width: 72, alignment: .trailing)
            }
        }
    }

    private var monitorSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Monitor")
            HStack(spacing: 12) {
                Slider(value: Binding(get: { model.monitorVolumeDb }, set: model.setMonitorVolume),
                       in: model.monitorRange, step: 1,
                       onEditingChanged: { model.editHardwareLevel(.monitor, editing: $0) })
                    .accessibilityLabel("Direct monitor volume")
                    .disabled(!model.canAdjustMonitor)
                Text(dbText(model.monitorVolumeDb))
                    .monospacedDigit()
                    .frame(width: 72, alignment: .trailing)
                Button {
                    model.dryRunMonitorVolume()
                } label: {
                    Label("Dry Run", systemImage: "doc.text.magnifyingglass")
                }
                .disabled(model.busy)
            }
            HStack(spacing: 8) {
                ForEach(monitorPresets, id: \.label) { preset in
                    Button(preset.label) {
                        model.setMonitorVolume(preset.value)
                    }
                    .disabled(model.busy || !model.canAdjustMonitor || !model.monitorRange.contains(preset.value))
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            if model.busy {
                ProgressView()
                    .scaleEffect(0.75)
                    .frame(width: 20, height: 20)
            }
            Text(model.message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.tail)
            Spacer()
        }
        .frame(minHeight: 28)
    }

    private var diagnosticsSection: some View {
        DisclosureGroup {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                diagnosticRow("USB", usbLine)
                diagnosticRow("Core Audio", coreAudioLine)
                diagnosticRow("Output", outputDiagnosticLine)
                diagnosticRow("Input", inputDiagnosticLine)
                diagnosticRow("Monitor", monitorDiagnosticLine)
                diagnosticRow("Legacy", legacyDiagnosticLine)
            }
            .font(.caption)
            .textSelection(.enabled)
            .padding(.top, 6)
        } label: {
            sectionTitle("Diagnostics")
        }
    }

    private var statusLine: String {
        guard let status = model.status else {
            if model.lastSeenUID.isEmpty {
                return "Disconnected"
            }
            return "Disconnected - last seen \(model.lastSeenUID)"
        }
        let rate = status.coreAudio.nominalSampleRate.map { "\(Int($0)) Hz" } ?? "rate unavailable"
        let output = status.coreAudio.defaultRoles?.output == true ? "default output" : "not default output"
        return "\(status.coreAudio.manufacturer ?? "Apogee") - \(output) - \(rate)"
    }

    private var usbLine: String {
        guard let status = model.status else {
            return "unavailable"
        }
        return String(format: "vendor 0x%04x product 0x%04x", status.vendorId, status.productId)
    }

    private var coreAudioLine: String {
        guard let status = model.status else {
            return "unavailable"
        }
        let roles = status.coreAudio.defaultRoles
        return "uid \(status.coreAudio.uid ?? "unavailable"), in \(roles?.input == true ? "yes" : "no"), out \(roles?.output == true ? "yes" : "no"), system \(roles?.systemOutput == true ? "yes" : "no")"
    }

    private var outputDiagnosticLine: String {
        guard let status = model.status else {
            return "unavailable"
        }
        let uacDb = status.uac.mainOutput.volume.currentDb.map { dbText($0) } ?? "unavailable"
        let coreDb = model.outputScalar == nil ? "unavailable" : dbText(model.outputVolumeDb)
        return "UAC feature \(status.uac.mainOutput.featureUnit) \(uacDb), Core Audio output \(coreDb), headphone feature \(status.uac.headphone.featureUnit)"
    }

    private var inputDiagnosticLine: String {
        guard let input = model.status?.uac.input else {
            return "unavailable"
        }
        let current = input.currentSource.map { "\($0.cliName) pin \($0.pin) feature \($0.featureUnit)" } ?? "unknown"
        return "selector \(input.selectorUnit), current \(current)"
    }

    private var inputModeLine: String {
        guard let source = model.status?.uac.input.currentSource else {
            return "Input mode unavailable"
        }
        if source.phantomPower == true {
            return "48V external microphone mode"
        }
        if source.hiZ == true {
            return "Hi-Z instrument mode"
        }
        if source.externalInput == true {
            return "External microphone mode"
        }
        return "Internal microphone mode"
    }

    private var monitorDiagnosticLine: String {
        guard let monitor = model.status?.monitor.directInputMixWrite else {
            return "unavailable"
        }
        return "request 0x\(String(monitor.bRequest ?? 0, radix: 16)), \(monitor.rawDirection ?? "raw direction unavailable")"
    }

    private var legacyDiagnosticLine: String {
        guard let legacy = model.status?.monitor.attenuationWrite else {
            return "unavailable"
        }
        let audible = legacy.audibleEffectConfirmed == true ? "audible" : "not audible"
        return "request 0x\(String(legacy.bRequest ?? 0, radix: 16)), enabled \(legacy.enabled ? "yes" : "no"), \(audible)"
    }

    private func diagnosticRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .monospaced()
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.headline)
    }

    private func dbText(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2))) + " dB"
    }
}

#if !ONE_MAESTRO_TESTS
@main
struct OneMaestroApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.titleBar)
    }
}
#endif
