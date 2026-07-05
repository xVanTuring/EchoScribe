import XCTest
@testable import AudioCap

final class PCMFormatConversionTests: XCTestCase {
    private func int16Samples(from data: Data) -> [Int16] {
        data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    }

    private func float32Data(_ values: [Float32]) -> Data {
        values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    func testConvertsKnownValues() {
        let data = float32Data([0.0, 1.0, -1.0, 0.5, -0.5])
        let samples = int16Samples(from: PCMFormatConversion.float32ToInt16(data))

        XCTAssertEqual(samples[0], 0)
        XCTAssertEqual(samples[1], Int16.max)
        XCTAssertEqual(samples[2], -Int16.max) // clamp(-1)*32767 = -32767，不是 Int16.min(-32768)
        XCTAssertEqual(samples[3], Int16(0.5 * Float32(Int16.max)))
        XCTAssertEqual(samples[4], Int16(-0.5 * Float32(Int16.max)))
    }

    func testClampsOutOfRangeValues() {
        let data = float32Data([2.0, -2.0, 100.0, -100.0])
        let samples = int16Samples(from: PCMFormatConversion.float32ToInt16(data))
        XCTAssertEqual(samples[0], Int16.max)
        XCTAssertEqual(samples[1], -Int16.max)
        XCTAssertEqual(samples[2], Int16.max)
        XCTAssertEqual(samples[3], -Int16.max)
    }

    func testOutputByteCountMatchesInputSampleCount() {
        let data = float32Data(Array(repeating: 0.1, count: 100))
        let out = PCMFormatConversion.float32ToInt16(data)
        XCTAssertEqual(out.count, 100 * 2)
    }

    func testEmptyInputProducesEmptyOutput() {
        XCTAssertEqual(PCMFormatConversion.float32ToInt16(Data()), Data())
    }
}
