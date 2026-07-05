import SwiftUI
import AudioToolbox
import OSLog
import AVFoundation

@Observable
final class ProcessTap {

    typealias InvalidationHandler = (ProcessTap) -> Void

    let process: AudioProcess
    let muteWhenRunning: Bool
    private let logger: Logger

    private(set) var errorMessage: String? = nil

    init(process: AudioProcess, muteWhenRunning: Bool = false) {
        self.process = process
        self.muteWhenRunning = muteWhenRunning
        self.logger = Logger(subsystem: kAppSubsystem, category: "\(String(describing: ProcessTap.self))(\(process.name))")
    }

    @ObservationIgnored
    private var processTapID: AudioObjectID = .unknown
    @ObservationIgnored
    private var aggregateDeviceID = AudioObjectID.unknown
    @ObservationIgnored
    private var deviceProcID: AudioDeviceIOProcID?
    @ObservationIgnored
    private(set) var tapStreamDescription: AudioStreamBasicDescription?
    @ObservationIgnored
    private var invalidationHandler: InvalidationHandler?

    @ObservationIgnored
    private(set) var activated = false

    @MainActor
    func activate() {
        guard !activated else { return }
        activated = true

        logger.debug(#function)

        self.errorMessage = nil

        do {
            try prepare(for: process.objectID)
        } catch {
            logger.error("\(error, privacy: .public)")
            self.errorMessage = error.localizedDescription
        }
    }

    func invalidate() {
        guard activated else { return }
        defer { activated = false }

        logger.debug(#function)

        invalidationHandler?(self)
        self.invalidationHandler = nil

        if aggregateDeviceID.isValid {
            var err = AudioDeviceStop(aggregateDeviceID, deviceProcID)
            if err != noErr { logger.warning("Failed to stop aggregate device: \(err, privacy: .public)") }

            if let deviceProcID {
                err = AudioDeviceDestroyIOProcID(aggregateDeviceID, deviceProcID)
                if err != noErr { logger.warning("Failed to destroy device I/O proc: \(err, privacy: .public)") }
                self.deviceProcID = nil
            }

            err = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            if err != noErr {
                logger.warning("Failed to destroy aggregate device: \(err, privacy: .public)")
            }
            aggregateDeviceID = .unknown
        }

        if processTapID.isValid {
            let err = AudioHardwareDestroyProcessTap(processTapID)
            if err != noErr {
                logger.warning("Failed to destroy audio tap: \(err, privacy: .public)")
            }
            self.processTapID = .unknown
        }
    }

    private func prepare(for objectID: AudioObjectID) throws {
        errorMessage = nil

        let tapDescription = CATapDescription(stereoMixdownOfProcesses: [objectID])
        tapDescription.uuid = UUID()
        tapDescription.muteBehavior = muteWhenRunning ? .mutedWhenTapped : .unmuted
        var tapID: AUAudioObjectID = .unknown
        var err = AudioHardwareCreateProcessTap(tapDescription, &tapID)

        guard err == noErr else {
            errorMessage = "Process tap creation failed with error \(err)"
            return
        }

        logger.debug("Created process tap #\(tapID, privacy: .public)")

        self.processTapID = tapID

        let systemOutputID = try AudioDeviceID.readDefaultSystemOutputDevice()

        let outputUID = try systemOutputID.readDeviceUID()

        let aggregateUID = UUID().uuidString

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Tap-\(process.id)",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: outputUID
                ]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapDescription.uuid.uuidString
                ]
            ]
        ]

        self.tapStreamDescription = try tapID.readAudioTapStreamBasicDescription()

        aggregateDeviceID = AudioObjectID.unknown
        err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateDeviceID)
        guard err == noErr else {
            throw "Failed to create aggregate device: \(err)"
        }

        logger.debug("Created aggregate device #\(self.aggregateDeviceID, privacy: .public)")
    }

    func run(on queue: DispatchQueue, ioBlock: @escaping AudioDeviceIOBlock, invalidationHandler: @escaping InvalidationHandler) throws {
        assert(activated, "\(#function) called with inactive tap!")
        assert(self.invalidationHandler == nil, "\(#function) called with tap already active!")

        errorMessage = nil

        logger.debug("Run tap!")

        self.invalidationHandler = invalidationHandler

        var err = AudioDeviceCreateIOProcIDWithBlock(&deviceProcID, aggregateDeviceID, queue, ioBlock)
        guard err == noErr else { throw "Failed to create device I/O proc: \(err)" }

        err = AudioDeviceStart(aggregateDeviceID, deviceProcID)
        guard err == noErr else { throw "Failed to start audio device: \(err)" }
    }

    deinit { invalidate() }

}

@Observable
final class ProcessTapRecorder {

    let fileURL: URL?
    let saveToFile: Bool
    let process: AudioProcess
    private let queue = DispatchQueue(label: "ProcessTapRecorder", qos: .userInitiated)
    private let logger: Logger

    @ObservationIgnored
    private weak var _tap: ProcessTap?

    private(set) var isRecording = false

    /// 音频消费端，仅实时模式用它做低延迟预览（流式协议要 float32）。录制前设置，录制期间锁定。
    var sink: AudioSink?

    /// 16k/mono/int16 裸流回调（ASR 用）：离线模式攒它整段转写，实时模式只用来算时长。
    /// 跟 sink 是否存在、是什么采样格式无关。
    var onSessionAudio: ((Data) -> Void)?

    /// 会话 take 的持久化音频目标（采集原始采样率/声道，AAC 压缩）。录制前设置。
    /// 这是给"回放"用的高质量音频，跟 saveToFile 的用户副本、以及 ASR 用的 16kHz 都无关。
    var sessionAudioURL: URL?

    @ObservationIgnored
    private var resampler: AudioResampler?

    init(fileURL: URL?, saveToFile: Bool, tap: ProcessTap) {
        self.process = tap.process
        self.fileURL = fileURL
        self.saveToFile = saveToFile
        self._tap = tap
        let logLabel = fileURL?.lastPathComponent ?? "no-file"
        self.logger = Logger(subsystem: kAppSubsystem, category: "\(String(describing: ProcessTapRecorder.self))(\(logLabel))")
    }

    private var tap: ProcessTap {
        get throws {
            guard let _tap else { throw "Process tab unavailable" }
            return _tap
        }
    }

    @ObservationIgnored
    private var currentFile: AVAudioFile?

    /// 持久化 take 的高质量音频文件（AAC）。
    @ObservationIgnored
    private var sessionFile: AVAudioFile?

    @MainActor
    func start() throws {
        logger.debug(#function)
        
        guard !isRecording else {
            logger.warning("\(#function, privacy: .public) while already recording")
            return
        }

        let tap = try tap

        if !tap.activated { tap.activate() }

        guard var streamDescription = tap.tapStreamDescription else {
            throw "Tap stream description not available."
        }

        guard let format = AVAudioFormat(streamDescription: &streamDescription) else {
            throw "Failed to create AVAudioFormat."
        }

        logger.info("Using audio format: \(format, privacy: .public)")

        // Only create file when saveToFile is enabled
        if saveToFile, let fileURL {
            let settings: [String: Any] = [
                AVFormatIDKey: streamDescription.mFormatID,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount
            ]
            let file = try AVAudioFile(forWriting: fileURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: format.isInterleaved)
            self.currentFile = file
        }

        // 持久化 take 的高质量音频：采集原始采样率/声道，AAC 压缩落盘（回放用；ASR 另走 16kHz）。
        if let sessionAudioURL {
            let aacSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitRateKey: 128_000
            ]
            do {
                self.sessionFile = try AVAudioFile(forWriting: sessionAudioURL, settings: aacSettings, commonFormat: .pcmFormatFloat32, interleaved: format.isInterleaved)
            } catch {
                logger.error("Failed to create session audio file: \(error, privacy: .public)")
                self.sessionFile = nil
            }
        }

        // Set up resampler if either the live sink or session persistence needs resampled PCM.
        // 采样格式优先看 sink 的需求（实时流式协议要 float32）；没有 sink 时（离线采集）直接产出 int16。
        if sink != nil || onSessionAudio != nil {
            do {
                let fmt: AudioResampler.SampleFormat = (sink?.wantsFloat32 ?? false) ? .float32 : .int16
                self.resampler = try AudioResampler(sourceFormat: format, sampleFormat: fmt)
                sink?.sinkStart(sampleRate: 16000)
                logger.info("Audio resampler started (float32=\(self.sink?.wantsFloat32 ?? false, privacy: .public))")
            } catch {
                logger.error("Failed to create resampler: \(error, privacy: .public)")
                self.resampler = nil
            }
        }

        let resampler = self.resampler
        let sink = self.sink
        let onSessionAudio = self.onSessionAudio

        try tap.run(on: queue) { [weak self] inNow, inInputData, inInputTime, outOutputData, inOutputTime in
            guard let self else { return }
            do {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inInputData, deallocator: nil) else {
                    throw "Failed to create PCM buffer"
                }

                // Write to file if enabled
                if let currentFile = self.currentFile {
                    try currentFile.write(from: buffer)
                }

                // 持久化 take 的高质量音频（原始采样率，AAC）
                if let sessionFile = self.sessionFile {
                    try sessionFile.write(from: buffer)
                }

                // Feed resampled PCM to the live sink (realtime preview) and/or session persistence
                if let resampler, let pcmData = resampler.convert(buffer) {
                    sink?.sinkAudio(pcmData)
                    if let onSessionAudio {
                        let isFloat32 = sink?.wantsFloat32 ?? false
                        onSessionAudio(isFloat32 ? PCMFormatConversion.float32ToInt16(pcmData) : pcmData)
                    }
                }
            } catch {
                logger.error("\(error, privacy: .public)")
            }
        } invalidationHandler: { [weak self] tap in
            guard let self else { return }
            handleInvalidation()
        }

        isRecording = true
    }

    func stop() {
        do {
            logger.debug(#function)

            guard isRecording else { return }

            currentFile = nil
            sessionFile = nil        // 触发 AVAudioFile 收尾，写完 AAC 文件
            sink?.sinkStop()
            resampler = nil

            isRecording = false

            try tap.invalidate()
        } catch {
            logger.error("Stop failed: \(error, privacy: .public)")
        }
    }

    private func handleInvalidation() {
        guard isRecording else { return }

        logger.debug(#function)
    }

}
