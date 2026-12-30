import AVFoundation
import CoreAudio
import Foundation
import os

/// Plays the phone's microphone audio into the BlackHole 2ch virtual device so that other apps can
/// record it as a microphone. Audio is 24 kHz mono signed 16-bit little-endian PCM in 20 ms pieces.
///
/// Audio is never written to disk or to logs. Playback stays inside the TailRemote process, which the
/// host's own sound capture already excludes, so the user does not hear their own voice back.
final class MicSink: @unchecked Sendable {
    static let shared = MicSink()

    /// Values sent to the phone in the 0x17 message.
    enum State: UInt8 {
        case off = 0
        case on = 1
        case noDevice = 2
        case failed = 3
        case inUse = 4
    }

    static let messageBytes = 964
    private static let samplesPerPiece = 480
    private static let prebufferSamples = 1_440     // about 60 ms
    private static let capacitySamples = 4_800      // about 200 ms
    private static let graceSeconds: TimeInterval = 10
    private static let previousInputKey = "tailremote.mic.previousInputUID"
    private static let logger = Logger(subsystem: "com.reddawn.tailremote", category: "MicSink")

    private let stateLock = NSLock()
    private var owner: ObjectIdentifier?
    private var micOn = false
    private var engine: AVAudioEngine?
    private var teardownItem: DispatchWorkItem?
    private var configObserver: NSObjectProtocol?
    // Automatic mode: while "armed", the Mac watches for another app recording from the virtual mic
    // and tells the phone (0x18) so it can start its microphone.
    private var armedOwner: ObjectIdentifier?
    private var armTimer: DispatchSourceTimer?
    private var armNotify: ((Bool) -> Void)?
    private var requested = false
    private var lastOthersRecording = Date.distantPast

    // Ring buffer shared between the network thread (writer) and the audio render thread (reader).
    private var ringLock = os_unfair_lock_s()
    private let ring: UnsafeMutablePointer<Int16>
    private var ringHead = 0
    private var ringCount = 0
    private var playing = false
    private var lastSequence: UInt16?
    // Diagnostics: counts and a peak number only, never audio. Logged at most every 2 seconds.
    private var statPieces = 0
    private var statPeak = 0
    private var statSince = DispatchTime.now().uptimeNanoseconds

    private init() {
        ring = UnsafeMutablePointer<Int16>.allocate(capacity: Self.capacitySamples)
        ring.initialize(repeating: 0, count: Self.capacitySamples)
    }

    // MARK: - Control (main thread)

    /// Turns the microphone on for `session`. Returns the state to report to the phone.
    func start(owner session: ObjectIdentifier) -> State {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let current = owner, current != session { return .inUse }
        teardownItem?.cancel()
        teardownItem = nil
        if engine == nil {
            guard let deviceID = Self.blackHoleDevice() else { return .noDevice }
            // The default input must be switched BEFORE the engine starts. Switching it afterwards
            // makes macOS move the engine's output away from BlackHole, so apps hear silence even
            // though the engine still reports that it is running (reproduced and measured).
            Self.makeDefaultInput(deviceID)
            do {
                let created = try makeEngine(outputDevice: deviceID)
                engine = created
                observeConfigurationChanges(of: created)
            } catch {
                Self.restoreDefaultInput()
                Self.logger.error("Mic engine failed to start: \(String(describing: error), privacy: .public)")
                engine = nil
                return .failed
            }
        }
        owner = session
        micOn = true
        Self.logger.info("Mic on")
        return .on
    }

    /// Another app opening or reconfiguring the virtual device (or a sample-rate change) can stop an
    /// AVAudioEngine. Rebuild it so the phone's mic keeps working instead of silently going quiet.
    private func observeConfigurationChanges(of watched: AVAudioEngine) {
        if let existing = configObserver { NotificationCenter.default.removeObserver(existing) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: watched, queue: .main
        ) { [weak self] _ in self?.engineConfigurationChanged(watched) }
    }

    private func engineConfigurationChanged(_ changed: AVAudioEngine) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard engine === changed, owner != nil else { return }
        Self.logger.info("Audio configuration changed; restarting the virtual mic")
        changed.stop()
        guard let deviceID = Self.blackHoleDevice() else {
            Self.logger.error("Virtual mic device disappeared")
            engine = nil
            return
        }
        do {
            let rebuilt = try makeEngine(outputDevice: deviceID)
            engine = rebuilt
            observeConfigurationChanges(of: rebuilt)
            clearRing()
        } catch {
            Self.logger.error("Virtual mic restart failed: \(String(describing: error), privacy: .public)")
            engine = nil
        }
    }

    /// Turns the microphone off but keeps the virtual device alive so a running call keeps its input.
    func stop(owner session: ObjectIdentifier, reason: UInt8 = 0) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard owner == session else { return }
        micOn = false
        clearRing()
        // Reason codes come from the phone page: 0 user, 1 page hidden, 2 page closed,
        // 3 capture track ended, 4 audio interrupted, 5 session ended.
        Self.logger.info("Mic off (phone reason \(reason, privacy: .public))")
    }

    /// Called when the owning session ends. The device stays for a short grace period.
    func release(owner session: ObjectIdentifier) {
        stateLock.lock()
        defer { stateLock.unlock() }
        disarmLocked(session)
        guard owner == session else { return }
        owner = nil
        micOn = false
        clearRing()
        Self.logger.info("Mic session released")
        let item = DispatchWorkItem { [weak self] in self?.teardownIfIdle() }
        teardownItem?.cancel()
        teardownItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.graceSeconds, execute: item)
    }

    private func teardownIfIdle() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard owner == nil, let running = engine else { return }
        running.stop()
        engine = nil
        teardownItem = nil
        if armedOwner == nil { Self.restoreDefaultInput() }
    }

    // MARK: - Automatic mode (main thread)

    /// Starts watching for apps that record from the virtual mic. `notify(true)` is called when one
    /// starts, `notify(false)` about 2 seconds after the last one stops.
    func arm(owner session: ObjectIdentifier, notify: @escaping (Bool) -> Void) -> State {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let current = armedOwner, current != session { return .inUse }
        guard let deviceID = Self.blackHoleDevice() else { return .noDevice }
        Self.makeDefaultInput(deviceID)
        armedOwner = session
        armNotify = notify
        requested = false
        armTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "tailremote.mic.watch", qos: .utility))
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.pollOtherRecorders(deviceID) }
        armTimer = timer
        timer.resume()
        Self.logger.info("Automatic mic armed")
        return .on
    }

    func disarm(owner session: ObjectIdentifier) {
        stateLock.lock()
        defer { stateLock.unlock() }
        disarmLocked(session)
    }

    private func disarmLocked(_ session: ObjectIdentifier) {
        guard armedOwner == session else { return }
        armTimer?.cancel()
        armTimer = nil
        armedOwner = nil
        armNotify = nil
        requested = false
        Self.logger.info("Automatic mic disarmed")
        if engine == nil && owner == nil { Self.restoreDefaultInput() }
    }

    private func pollOtherRecorders(_ device: AudioDeviceID) {
        let others = Self.otherProcessRecording(on: device)
        var callback: ((Bool) -> Void)?
        var value = false
        stateLock.lock()
        if others {
            lastOthersRecording = Date()
            if !requested { requested = true; callback = armNotify; value = true }
        } else if requested && Date().timeIntervalSince(lastOthersRecording) >= 2.0 {
            requested = false
            callback = armNotify
            value = false
        }
        stateLock.unlock()
        if let callback {
            Self.logger.info("Another app \(value ? "started" : "stopped", privacy: .public) recording from the virtual mic")
            callback(value)
        }
    }

    /// True when a process other than TailRemote has audio input running on `device`.
    private static func otherProcessRecording(on device: AudioDeviceID) -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        for process in objectList(system, kAudioHardwarePropertyProcessObjectList) {
            guard uint32Property(process, kAudioProcessPropertyIsRunningInput) == 1,
                  pid_t(uint32Property(process, kAudioProcessPropertyPID)) != getpid() else { continue }
            if objectList(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput).contains(device) {
                return true
            }
        }
        return false
    }

    private static func objectList(
        _ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var result = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr else { return [] }
        return result
    }

    private static func uint32Property(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        return value
    }

    /// At launch: if a previous run crashed while the virtual mic was the default input, undo it.
    static func recoverAfterCrash() {
        guard UserDefaults.standard.string(forKey: previousInputKey) != nil else { return }
        restoreDefaultInput()
    }

    // MARK: - Audio (network thread)

    /// Called from the data channel callback for a 0x20 message. Wrong sizes, other versions and
    /// audio that arrives while the mic is off are dropped.
    func push(owner session: ObjectIdentifier, bytes: UnsafePointer<UInt8>, count: Int) {
        guard count == Self.messageBytes, bytes[1] == 0 else { return }
        stateLock.lock()
        let accept = micOn && owner == session
        stateLock.unlock()
        guard accept else { return }
        let sequence = UInt16(bytes[2]) | (UInt16(bytes[3]) << 8)
        os_unfair_lock_lock(&ringLock)
        defer { os_unfair_lock_unlock(&ringLock) }
        if let last = lastSequence {
            // Lost pieces are replaced by silence so the timing stays right (at most 5 pieces).
            let gap = Int(sequence &- last &- 1)
            if gap > 0 && gap < 0x8000 { appendLocked(silence: min(gap, 5) * Self.samplesPerPiece) }
            else if gap >= 0x8000 { return } // late or duplicate piece
        }
        lastSequence = sequence
        let pcm = bytes + 4
        var peak = 0
        for i in 0..<Self.samplesPerPiece {
            let sample = Int16(bitPattern: UInt16(pcm[2 * i]) | (UInt16(pcm[2 * i + 1]) << 8))
            peak = max(peak, abs(Int(sample)))
            appendLocked(sample)
        }
        statPieces += 1
        statPeak = max(statPeak, peak)
        let now = DispatchTime.now().uptimeNanoseconds
        if now - statSince >= 2_000_000_000 {
            Self.logger.info("Mic audio arriving: \(self.statPieces, privacy: .public) pieces in 2s, peak \(self.statPeak, privacy: .public)/32767")
            statPieces = 0
            statPeak = 0
            statSince = now
        }
    }

    private func appendLocked(_ sample: Int16) {
        if ringCount == Self.capacitySamples {
            // Over 200 ms queued: drop the oldest audio.
            ringHead = (ringHead + 1) % Self.capacitySamples
            ringCount -= 1
        }
        ring[(ringHead + ringCount) % Self.capacitySamples] = sample
        ringCount += 1
    }

    private func appendLocked(silence samples: Int) {
        for _ in 0..<samples { appendLocked(0) }
    }

    private func clearRing() {
        os_unfair_lock_lock(&ringLock)
        ringHead = 0
        ringCount = 0
        playing = false
        lastSequence = nil
        os_unfair_lock_unlock(&ringLock)
    }

    // MARK: - Audio (render thread)

    private func render(frames: Int, into out: UnsafeMutablePointer<Float>) {
        os_unfair_lock_lock(&ringLock)
        defer { os_unfair_lock_unlock(&ringLock) }
        if !playing && ringCount >= Self.prebufferSamples { playing = true }
        var written = 0
        if playing {
            let n = min(frames, ringCount)
            for i in 0..<n {
                out[i] = Float(ring[(ringHead + i) % Self.capacitySamples]) / 32768.0
            }
            ringHead = (ringHead + n) % Self.capacitySamples
            ringCount -= n
            written = n
            if ringCount == 0 { playing = false } // underrun: refill before playing again
        }
        if written < frames {
            for i in written..<frames { out[i] = 0 }
        }
    }

    private func makeEngine(outputDevice: AudioDeviceID) throws -> AVAudioEngine {
        let engine = AVAudioEngine()
        // Send this engine's output to BlackHole only. The Mac's default output stays unchanged.
        var device = outputDevice
        let status = AudioUnitSetProperty(
            engine.outputNode.audioUnit!,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0,
            &device, UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else { throw MicSinkError.audioUnit(status) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
        let source = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard let first = buffers.first, let data = first.mData else { return noErr }
            let out = data.assumingMemoryBound(to: Float.self)
            if let self {
                self.render(frames: Int(frameCount), into: out)
            } else {
                for i in 0..<Int(frameCount) { out[i] = 0 }
            }
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        return engine
    }

    // MARK: - Core Audio devices

    private enum MicSinkError: Error { case audioUnit(OSStatus) }

    private static func allDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        return status == noErr ? (value as String) : nil
    }

    private static func uid(of device: AudioDeviceID) -> String? {
        stringProperty(device, kAudioDevicePropertyDeviceUID)
    }

    static func blackHoleDevice() -> AudioDeviceID? {
        allDevices().first { device in
            let name = stringProperty(device, kAudioObjectPropertyName) ?? ""
            let uid = uid(of: device) ?? ""
            return name == "BlackHole 2ch" || uid.hasPrefix("BlackHole2ch")
        }
    }

    private static func device(forUID wanted: String) -> AudioDeviceID? {
        allDevices().first { uid(of: $0) == wanted }
    }

    private static func defaultInputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    private static func setDefaultInput(_ device: AudioDeviceID) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = device
        AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id)
    }

    /// Makes BlackHole the default input and remembers the previous one on disk.
    private static func makeDefaultInput(_ blackHole: AudioDeviceID) {
        if defaultInputDevice() == blackHole { return }
        if let current = defaultInputDevice(), current != blackHole, let currentUID = uid(of: current) {
            UserDefaults.standard.set(currentUID, forKey: previousInputKey)
        }
        setDefaultInput(blackHole)
    }

    /// Puts the previous input back, but only if BlackHole is still the default: if the user picked
    /// another input in the meantime, that choice is left alone.
    private static func restoreDefaultInput() {
        defer { UserDefaults.standard.removeObject(forKey: previousInputKey) }
        guard let blackHole = blackHoleDevice(), defaultInputDevice() == blackHole,
              let savedUID = UserDefaults.standard.string(forKey: previousInputKey),
              let previous = device(forUID: savedUID) else { return }
        setDefaultInput(previous)
    }
}
