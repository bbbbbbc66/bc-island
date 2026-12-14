import AppKit
import Combine
import CoreAudio
import Defaults
import os

struct QQMusicWaveformEnvelope {
    static let barCount = 6
    private(set) var levels = [Float](repeating: 0, count: barCount)
    private let framesPerBar: Int
    private var frameCount = 0
    private var squaredSum: Float = 0

    init(framesPerBar: Int) {
        self.framesPerBar = max(1, framesPerBar)
    }

    mutating func append(_ samples: some Sequence<Float>) -> Bool {
        var completedBar = false
        for sample in samples {
            let amplitude = sample.isFinite ? min(1, abs(sample)) : 0
            squaredSum += amplitude * amplitude
            frameCount += 1
            if frameCount == framesPerBar {
                let rms = (squaredSum / Float(framesPerBar)).squareRoot()
                levels.removeFirst()
                levels.append(min(1, rms * 3))
                squaredSum = 0
                frameCount = 0
                completedBar = true
            }
        }
        return completedBar
    }
}

/// The audio callback retains recent levels and passes no audio buffers to the UI.
private final class QQMusicWaveformSamples: Sendable {
    private struct State {
        var envelope: QQMusicWaveformEnvelope
        var lastUpdate: ContinuousClock.Instant?
        var hasSignal = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(sampleRate: Double) {
        state = OSAllocatedUnfairLock(initialState: State(
            envelope: QQMusicWaveformEnvelope(framesPerBar: Int(sampleRate * 0.022))
        ))
    }

    func append(_ samples: UnsafeBufferPointer<Float>) {
        // This closure runs synchronously while the Core Audio buffer is valid.
        _ = state.withLockIfAvailableUnchecked { state in
            guard state.envelope.append(samples) else { return }
            state.lastUpdate = .now
            if !state.hasSignal {
                state.hasSignal = state.envelope.levels.contains { $0 > 0.0004 }
            }
        }
    }

    var currentLevels: [Float]? {
        state.withLock { state in
            guard state.hasSignal, let lastUpdate = state.lastUpdate,
                  lastUpdate.duration(to: .now) < .milliseconds(250) else { return nil }
            return state.envelope.levels
        }
    }
}

@MainActor
final class QQMusicWaveform: ObservableObject {
    static let shared = QQMusicWaveform()
    static let bundleIdentifier = "com.tencent.QQMusicMac"

    enum Status: Equatable {
        case idle
        case waitingForAudio
        case live
        case unavailable
    }

    @Published private(set) var status: Status = .idle
    private var timer: Timer?
    private var process: AudioObjectID?
    private var captureGeneration = 0
    private var samples: QQMusicWaveformSamples?
    private let worker = CaptureWorker()

    var levels: [Float]? { samples?.currentLevels }

    func start() {
        guard #available(macOS 14.2, *), timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        refresh()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        changeProcess(to: nil)
    }

    private func refresh() {
        guard #available(macOS 14.2, *), timer != nil else { return }
        let music = MusicManager.shared
        guard Defaults[.qqMusicRealWaveform], Defaults[.useMusicVisualizer],
              music.isPlaying, !music.isCurrentSourceExcluded,
              music.bundleIdentifier == Self.bundleIdentifier else {
            changeProcess(to: nil)
            return
        }

        let currentProcess = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier)
            .lazy.compactMap { Self.audioProcess(for: $0.processIdentifier) }.first
        if currentProcess != process { changeProcess(to: currentProcess) }
        if status != .unavailable {
            let next: Status = levels == nil ? .waitingForAudio : .live
            if status != next {
                status = next
                if next == .live { NSLog("QQ Music waveform received audio samples") }
            }
        }
    }

    private func changeProcess(to process: AudioObjectID?) {
        guard self.process != process else {
            if process == nil && status != .idle { status = .idle }
            return
        }
        self.process = process
        captureGeneration += 1
        let generation = captureGeneration
        samples = nil
        status = process == nil ? .idle : .waitingForAudio
        worker.setProcess(process) { [weak self] result in
            guard let self, self.captureGeneration == generation else { return }
            switch result {
            case .success(let samples):
                self.samples = samples
            case .failure(let error):
                NSLog("QQ Music waveform setup failed: %@", String(describing: error))
                self.status = .unavailable
            }
        }
    }

    @available(macOS 14.2, *)
    private static func audioProcess(for pid: pid_t) -> AudioObjectID? {
        var pid = pid
        var process = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let result = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size),
            &pid, &size, &process
        )
        return result == noErr && process != kAudioObjectUnknown ? process : nil
    }

    private final class CaptureWorker: @unchecked Sendable {
        // Only this queue accesses the active tap. Permission dialogs cannot block SwiftUI.
        private let queue = DispatchQueue(label: "BoringNotch.QQMusicCapture")
        private var tap: (any Sendable)?

        func setProcess(
            _ process: AudioObjectID?,
            completion: @escaping @MainActor @Sendable (Result<QQMusicWaveformSamples, Error>) -> Void
        ) {
            queue.async {
                self.tap = nil
                guard #available(macOS 14.2, *), let process else { return }
                let result = Result {
                    let tap = try QQMusicProcessTap(process: process)
                    self.tap = tap
                    return tap.samples
                }
                Task { @MainActor in completion(result) }
            }
        }
    }
}

@available(macOS 14.2, *)
private final class QQMusicProcessTap: @unchecked Sendable {
    let samples: QQMusicWaveformSamples
    private let tap: AudioObjectID
    private let device: AudioObjectID
    private let ioProc: AudioDeviceIOProcID

    private enum CaptureError: Error {
        case coreAudio(String, OSStatus)
        case unsupportedFormat
    }

    init(process: AudioObjectID) throws {
        let description = CATapDescription(monoMixdownOfProcesses: [process])
        description.name = "Boring Notch QQ Music Waveform"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        try Self.check(AudioHardwareCreateProcessTap(description, &tap), "create QQ Music tap")
        var device = AudioObjectID(kAudioObjectUnknown)
        var ioProc: AudioDeviceIOProcID?
        do {
            let samples = try QQMusicWaveformSamples(sampleRate: Self.sampleRate(for: tap))
            let configuration: [String: Any] = [
                kAudioAggregateDeviceNameKey: description.name,
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]],
            ]
            try Self.check(AudioHardwareCreateAggregateDevice(configuration as CFDictionary, &device),
                           "create audio input device")
            try Self.check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, device, nil) { _, input, _, _, _ in
                guard input.pointee.mNumberBuffers == 1 else { return }
                let buffer = input.pointee.mBuffers
                guard let data = buffer.mData, buffer.mNumberChannels == 1 else { return }
                let frames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                samples.append(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: frames))
            }, "attach waveform reader")
            guard let ioProc else { throw CaptureError.coreAudio("attach waveform reader", kAudioHardwareUnspecifiedError) }
            try Self.check(AudioDeviceStart(device, ioProc), "start audio input")
            self.tap = tap
            self.device = device
            self.ioProc = ioProc
            self.samples = samples
        } catch {
            if let ioProc { AudioDeviceDestroyIOProcID(device, ioProc) }
            if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
            AudioHardwareDestroyProcessTap(tap)
            throw error
        }
    }

    deinit {
        AudioDeviceStop(device, ioProc)
        AudioDeviceDestroyIOProcID(device, ioProc)
        AudioHardwareDestroyAggregateDevice(device)
        AudioHardwareDestroyProcessTap(tap)
    }

    private static func sampleRate(for tap: AudioObjectID) throws -> Double {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "read QQ Music tap format")
        guard format.mFormatID == kAudioFormatLinearPCM, format.mChannelsPerFrame == 1,
              format.mBytesPerFrame == MemoryLayout<Float>.size,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              (8_000...384_000).contains(format.mSampleRate) else {
            throw CaptureError.unsupportedFormat
        }
        return format.mSampleRate
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw CaptureError.coreAudio(operation, status) }
    }
}
