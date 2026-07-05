import XCTest
@testable import AudioCap

final class WAVWriterTests: XCTestCase {
    func testStripHeaderRecoversOriginalPCM() {
        let original = Data((0..<2000).map { UInt8($0 % 256) })
        let wav = WAVWriter.pcm16Mono(original, sampleRate: 16000)
        let recovered = WAVWriter.stripHeader(wav)
        XCTAssertEqual(recovered, original)
    }

    func testWAVHeaderFieldsAreCorrect() {
        let pcm = Data(repeating: 0, count: 3200) // 100ms @16k int16 mono = 3200 字节
        let wav = WAVWriter.pcm16Mono(pcm, sampleRate: 16000)
        XCTAssertEqual(wav.count, 44 + pcm.count)
        XCTAssertEqual(String(data: wav.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")
    }

    func testStripHeaderReturnsNilForGarbage() {
        XCTAssertNil(WAVWriter.stripHeader(Data([0, 1, 2, 3])))
    }

    func testEmptyPCMRoundTrips() {
        let wav = WAVWriter.pcm16Mono(Data(), sampleRate: 16000)
        XCTAssertEqual(WAVWriter.stripHeader(wav), Data())
    }
}
