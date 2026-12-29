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
