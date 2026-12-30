import XCTest
@testable import TailRemote

final class MicSinkTests: XCTestCase {
    func testMessageFormatConstants() {
        // 0x20 audio message: type, version, sequence (uint16 LE), 480 samples of s16le.
        XCTAssertEqual(MicSink.messageBytes, 4 + 480 * 2)
        XCTAssertEqual(MicSink.messageBytes, 964)
    }

    func testStateCodesMatchThePhonePage() {
        XCTAssertEqual(MicSink.State.off.rawValue, 0)
        XCTAssertEqual(MicSink.State.on.rawValue, 1)
        XCTAssertEqual(MicSink.State.noDevice.rawValue, 2)
        XCTAssertEqual(MicSink.State.failed.rawValue, 3)
        XCTAssertEqual(MicSink.State.inUse.rawValue, 4)
    }

    func testWrongSizedAndOffAudioIsDropped() {
        let owner = ObjectIdentifier(NSObject())
        var tooShort = [UInt8](repeating: 0, count: 100)
        tooShort[0] = 0x20
        tooShort.withUnsafeBufferPointer {
            // Must not crash or accept anything: the mic is off and the size is wrong.
            MicSink.shared.push(owner: owner, bytes: $0.baseAddress!, count: $0.count)
        }
        var wrongVersion = [UInt8](repeating: 0, count: MicSink.messageBytes)
        wrongVersion[0] = 0x20
        wrongVersion[1] = 7
        wrongVersion.withUnsafeBufferPointer {
            MicSink.shared.push(owner: owner, bytes: $0.baseAddress!, count: $0.count)
        }
    }
}

/// Needs BlackHole 2ch and ffmpeg; skipped elsewhere. Briefly makes BlackHole the default input
/// and puts the previous one back.
final class MicSinkAutomaticModeTests: XCTestCase {
    func testArmedHostReportsAnotherAppRecordingFromTheVirtualMic() throws {
        try XCTSkipIf(MicSink.blackHoleDevice() == nil, "BlackHole 2ch not installed")
        let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
        try XCTSkipIf(ffmpeg == nil, "ffmpeg not installed")

        let owner = ObjectIdentifier(NSObject())
        let started = expectation(description: "another app started recording")
        let stopped = expectation(description: "another app stopped recording")
        var sawStart = false
        let state = MicSink.shared.arm(owner: owner) { requested in
            if requested, !sawStart { sawStart = true; started.fulfill() }
            if !requested, sawStart { stopped.fulfill() }
        }
        XCTAssertEqual(state, .on)
        defer { MicSink.shared.disarm(owner: owner) }

        // "Another app": ffmpeg reads the default input, which is BlackHole while armed.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg!)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-f", "avfoundation", "-i", ":default", "-t", "4", "-f", "null", "-"]
        try process.run()
        wait(for: [started], timeout: 6)
        process.waitUntilExit()
        wait(for: [stopped], timeout: 8)
    }
}
