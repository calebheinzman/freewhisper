import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Captures everything the Mac is playing, via a CoreAudio process tap.
///
/// This is a *global* tap rather than a per-process one, and that is a
/// deliberate trade. Slack plays huddle audio from `Slack Helper (Renderer)`
/// and Chrome plays Meet audio from a renderer process, so targeting an app by
/// PID means chasing helper processes that come and go mid-call. A global tap
/// cannot miss the meeting. The cost is that it also captures Spotify and
/// notification chimes.
///
/// Requires `NSAudioCaptureUsageDescription` and the user's approval; the first
/// `start()` on a fresh install is what raises the prompt.
public final class SystemAudioTap {
    private let queue = DispatchQueue(label: "dev.freewhisper.system-tap", qos: .userInitiated)

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var recorder: ResamplingRecorder?
    private var deviceChangeListener: AudioObjectPropertyListenerBlock?

    public private(set) var isRunning = false
    /// Set when the default output device changes mid-recording. The session
    /// polls this and restarts the tap onto the new device.
    public private(set) var needsRestart = false

    public init() {}

    deinit { stop() }

    // Retained past stop() so callers can still ask "did this stream actually
    // capture anything?" after the recorder has been torn down.
    private var finalPeak: Float = 0
    /// Seconds captured by recorders that have already been closed. The live
    /// recorder's own duration is added on top, so a restart continues the count
    /// rather than dropping it back to zero — which it did, leaving the watchdog
    /// that polls this unable to tell a restarted stream from a stalled one.
    private var capturedBeforeRestart: TimeInterval = 0

    public var level: Float { recorder?.level ?? 0 }
    public var peak: Float { max(finalPeak, recorder?.peak ?? 0) }
    public var duration: TimeInterval { capturedBeforeRestart + (recorder?.duration ?? 0) }

    // MARK: Lifecycle

    public func start(writingTo url: URL) throws {
        guard !isRunning else { return }
        needsRestart = false

        try createTap()
        try createAggregateDevice()
        let format = try deliveredFormat()

        let recorder = try ResamplingRecorder(url: url, sourceFormat: format)
        self.recorder = recorder

        try startIOProc(sourceFormat: format, recorder: recorder)
        observeDefaultOutputDeviceChanges()
        observeSampleRateChanges()

        isRunning = true
        Log.audio.info("system tap running: \(format.sampleRate, privacy: .public)Hz x\(format.channelCount, privacy: .public) -> \(url.lastPathComponent, privacy: .public)")
    }

    public func stop() {
        guard isRunning || tapID.isValid || aggregateDeviceID.isValid else { return }
        isRunning = false

        stopObservingDefaultOutputDevice()
        stopObservingSampleRate()

        if aggregateDeviceID.isValid {
            AudioDeviceStop(aggregateDeviceID, ioProcID)
            if let ioProcID {
                AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
                self.ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }

        if tapID.isValid {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }

        // Drain the audio queue so no in-flight buffer writes to a closed file.
        queue.sync {}

        finalPeak = max(finalPeak, recorder?.peak ?? 0)
        capturedBeforeRestart += recorder?.duration ?? 0
        recorder?.close()
        recorder = nil
    }

    // MARK: Setup

    private func createTap() throws {
        // Exclude ourselves so a dictation chime or preview playback can never
        // feed back into the meeting recording.
        let excluded = ownAudioProcessObject().map { [$0] } ?? []
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.uuid = UUID()
        description.name = "FreeWhisper"
        description.isPrivate = true
        // Never mute what we tap — the user still needs to hear the call.
        description.muteBehavior = .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &newTapID)
        guard status == noErr, newTapID.isValid else {
            throw AudioCaptureError.tapCreationFailed(status)
        }
        tapID = newTapID
        tapUUID = description.uuid
    }

    private var tapUUID = UUID()

    /// Touched only on `queue`, from the IOProc.
    private var rateCheck = DeliveredRateCheck(labelledRate: 0)
    /// A label the delivered-rate check caught lying, kept across restarts so
    /// the rebuilt stream does not repeat the mistake.
    private var rateCorrection: (labelled: Double, measured: Double)?

    /// The format the IOProc's buffers are actually in.
    ///
    /// Not the tap's own format. The tap reports the rate it mixes at, usually
    /// 48 kHz, but an IOProc runs at its *device's* rate and the aggregate
    /// follows its main output device. AirPods in a call run at 24 kHz, so a
    /// whole Slack huddle was converted as though it were 48 kHz and came out
    /// half as long and twice as fast — and the transcript of it was mostly
    /// invented.
    private func deliveredFormat() throws -> AVAudioFormat {
        var description: AudioStreamBasicDescription = try tapID.read(
            AudioObjectPropertyAddress(kAudioTapPropertyFormat)
        )
        let tapRate = description.mSampleRate
        if let deviceRate: Float64 = try? aggregateDeviceID.read(
            AudioObjectPropertyAddress(kAudioDevicePropertyNominalSampleRate)
        ), deviceRate > 0 {
            description.mSampleRate = deviceRate
        }
        // The last stream measured this label as wrong and the HAL is still
        // offering it: believe the measurement.
        if let correction = rateCorrection, correction.labelled == description.mSampleRate {
            Log.audio.notice("""
                system tap labelled \(correction.labelled, privacy: .public)Hz but delivered \
                \(correction.measured, privacy: .public)Hz last time; using the measured rate
                """)
            description.mSampleRate = correction.measured
        }
        if description.mSampleRate != tapRate {
            Log.audio.notice("""
                system tap mixes at \(tapRate, privacy: .public)Hz but its device runs at \
                \(description.mSampleRate, privacy: .public)Hz; recording at the device rate
                """)
        }
        guard description.mSampleRate > 0,
              let format = AVAudioFormat(streamDescription: &description)
        else {
            throw AudioCaptureError.invalidSourceFormat("tap stream description")
        }
        return format
    }

    private func createAggregateDevice() throws {
        // The aggregate needs a real output device as its main sub-device; a
        // tap on its own is not a valid device.
        let outputDeviceID: AudioDeviceID = try AudioObjectID.system.read(
            AudioObjectPropertyAddress(kAudioHardwarePropertyDefaultSystemOutputDevice)
        )
        let outputUID = try outputDeviceID.readString(
            AudioObjectPropertyAddress(kAudioDevicePropertyDeviceUID)
        )

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "FreeWhisper Capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            // Private keeps it out of the user's Sound settings and Audio MIDI Setup.
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                ]
            ],
        ]

        var newDeviceID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &newDeviceID)
        guard status == noErr, newDeviceID.isValid else {
            throw AudioCaptureError.aggregateDeviceFailed(status)
        }
        aggregateDeviceID = newDeviceID
    }

    private func startIOProc(sourceFormat: AVAudioFormat, recorder: ResamplingRecorder) throws {
        rateCheck = DeliveredRateCheck(labelledRate: sourceFormat.sampleRate)

        var procID: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcIDWithBlock(
            &procID, aggregateDeviceID, queue
        ) { [weak self, weak recorder] _, inputData, inputTime, _, _ in
            guard let recorder else { return }
            // Wrapping a buffer list that does not match the format reads past
            // the end of it. That is what a device changing format under a
            // running IOProc delivers, for the moment before the listeners
            // below fire, so check rather than trust — and ask for a rebuild.
            guard Self.bufferList(inputData, matches: sourceFormat) else {
                if self?.needsRestart == false {
                    Log.audio.notice("system tap buffers no longer match their format; needs restart")
                    self?.needsRestart = true
                }
                return
            }
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: sourceFormat,
                bufferListNoCopy: inputData,
                deallocator: nil
            ) else { return }

            self?.checkDeliveredRate(frames: Int(buffer.frameLength), at: inputTime.pointee)

            do {
                try recorder.write(buffer)
            } catch {
                Log.audio.error("system tap write failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard status == noErr, let procID else {
            throw AudioCaptureError.ioProcFailed(status)
        }
        ioProcID = procID

        status = AudioDeviceStart(aggregateDeviceID, procID)
        guard status == noErr else {
            throw AudioCaptureError.ioProcFailed(status)
        }
    }

    // MARK: Output device changes

    /// The aggregate device is bound to whichever output device was default when
    /// it was built. Plugging in headphones mid-meeting silently strands it on
    /// the old device, so watch for the switch and flag a restart.
    private func observeDefaultOutputDeviceChanges() {
        var address = AudioObjectPropertyAddress(kAudioHardwarePropertyDefaultSystemOutputDevice)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.isRunning else { return }
            Log.audio.notice("default output device changed; system tap needs restart")
            self.needsRestart = true
        }
        deviceChangeListener = listener
        AudioObjectAddPropertyListenerBlock(AudioObjectID.system, &address, queue, listener)
    }

    private func stopObservingDefaultOutputDevice() {
        guard let listener = deviceChangeListener else { return }
        var address = AudioObjectPropertyAddress(kAudioHardwarePropertyDefaultSystemOutputDevice)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID.system, &address, queue, listener)
        deviceChangeListener = nil
    }

    /// Runs on `queue`, inside the IOProc.
    private func checkDeliveredRate(frames: Int, at time: AudioTimeStamp) {
        guard time.mFlags.contains(.hostTimeValid) else { return }
        let seconds = Double(AudioConvertHostTimeToNanos(time.mHostTime)) / 1_000_000_000
        guard let measured = rateCheck.record(frames: frames, atHostSeconds: seconds) else { return }

        Log.audio.error("""
            system tap is labelled \(self.rateCheck.labelledRate, privacy: .public)Hz but delivers \
            \(measured, privacy: .public)Hz; restarting at the measured rate
            """)
        rateCorrection = (labelled: rateCheck.labelledRate, measured: measured)
        needsRestart = true
    }

    // MARK: Sample rate changes

    private var sampleRateListener: AudioObjectPropertyListenerBlock?
    private var sampleRateListenerDevice = AudioObjectID(kAudioObjectUnknown)

    /// A Bluetooth headset moves between its music profile (48 kHz) and its
    /// call profile (16 or 24 kHz) when a call starts or ends, without the
    /// default device changing at all. The IOProc's format was read for the old
    /// rate, so the stream has to be rebuilt on the new one.
    private func observeSampleRateChanges() {
        guard aggregateDeviceID.isValid else { return }
        var address = AudioObjectPropertyAddress(kAudioDevicePropertyNominalSampleRate)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.isRunning else { return }
            Log.audio.notice("capture device sample rate changed; system tap needs restart")
            self.needsRestart = true
        }
        sampleRateListener = listener
        sampleRateListenerDevice = aggregateDeviceID
        AudioObjectAddPropertyListenerBlock(aggregateDeviceID, &address, queue, listener)
    }

    private func stopObservingSampleRate() {
        guard let listener = sampleRateListener, sampleRateListenerDevice.isValid else { return }
        var address = AudioObjectPropertyAddress(kAudioDevicePropertyNominalSampleRate)
        AudioObjectRemovePropertyListenerBlock(sampleRateListenerDevice, &address, queue, listener)
        sampleRateListener = nil
        sampleRateListenerDevice = AudioObjectID(kAudioObjectUnknown)
    }

    // MARK: Helpers

    /// Whether `AVAudioPCMBuffer(bufferListNoCopy:)` can safely wrap this list
    /// in `format`: the right number of buffers, each carrying the channels the
    /// format expects, all the same whole number of frames.
    static func bufferList(_ list: UnsafePointer<AudioBufferList>, matches format: AVAudioFormat) -> Bool {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let interleaved = format.isInterleaved
        let expectedCount = interleaved ? 1 : Int(format.channelCount)
        let channelsEach = interleaved ? format.channelCount : 1
        let bytesPerFrame = format.streamDescription.pointee.mBytesPerFrame

        guard buffers.count == expectedCount, bytesPerFrame > 0,
              let first = buffers.first
        else { return false }

        return buffers.allSatisfy { buffer in
            buffer.mData != nil
                && buffer.mNumberChannels == channelsEach
                && buffer.mDataByteSize == first.mDataByteSize
                && buffer.mDataByteSize % bytesPerFrame == 0
        }
    }

    private func ownAudioProcessObject() -> AudioObjectID? {
        var pid = getpid()
        var address = AudioObjectPropertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)

        let status = AudioObjectGetPropertyData(
            AudioObjectID.system, &address,
            UInt32(MemoryLayout<pid_t>.size), &pid,
            &size, &objectID
        )
        // Absent until the process has actually touched audio, which is fine.
        guard status == noErr, objectID.isValid else { return nil }
        return objectID
    }
}
