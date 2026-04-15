import XCTest
@testable import ReLife

final class TLVParserTests: XCTestCase {
    func testParsesDocumentedRecordStream() {
        let timestamp: UInt32 = 1_715_123_456
        let payload = Data([
            0x01, 0x01, 0x4B,       // HR 75
            0x02, 0x01, 0x62,       // SpO2 98
            0x03, 0x02, 0x0D, 0x24, // Temp 33.64 C
            0x04, 0x02, 0x04, 0xD8, // Steps 1240
            0x05, 0x01, 0x57        // Battery 87%
        ])

        var record = Data([
            0xAB, 0xCD, 0x01,
            UInt8((timestamp >> 24) & 0xFF),
            UInt8((timestamp >> 16) & 0xFF),
            UInt8((timestamp >> 8) & 0xFF),
            UInt8(timestamp & 0xFF),
            0x00, UInt8(payload.count)
        ])
        record.append(payload)

        let crc = crc16CCITTFalse(record)
        record.append(UInt8((crc >> 8) & 0xFF))
        record.append(UInt8(crc & 0xFF))

        let samples = TLVParser.parseTransferBlob(data: record)
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.timestamp, timestamp)
        XCTAssertEqual(samples.first?.hr, 75)
        XCTAssertEqual(samples.first?.spo2, 98)
        XCTAssertEqual(samples.first?.steps, 1240)
        XCTAssertEqual(samples.first?.batteryPercent, 87)
        XCTAssertEqual(samples.first?.format, .documentedFRAM)
    }

    func testParsesDevTransferBlob() {
        let timestamp: UInt32 = 1_715_123_456
        let record = Data([
            UInt8(timestamp & 0xFF),
            UInt8((timestamp >> 8) & 0xFF),
            UInt8((timestamp >> 16) & 0xFF),
            UInt8((timestamp >> 24) & 0xFF),
            0x01, 0x01, 0x48,       // HR 72
            0x02, 0x01, 0x62,       // SpO2 98
            0x03, 0x02, 0x5B, 0x0E, // Temp 36.75
            0x04, 0x02, 0xAA, 0x0E  // VBat 3754 mV
        ])

        let samples = TLVParser.parseTransferBlob(data: record)
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.timestamp, timestamp)
        XCTAssertEqual(samples.first?.hr, 72)
        XCTAssertEqual(samples.first?.spo2, 98)
        XCTAssertEqual(samples.first?.temp ?? 0, 36.75, accuracy: 0.01)
        XCTAssertEqual(samples.first?.batteryPercent, 50)
        XCTAssertEqual(samples.first?.format, .devTransfer)
    }

    func testParsesLegacyBulkNotification() {
        let timestamp: UInt32 = 1_715_123_456
        let hr: UInt16 = 77
        let tempRaw: Int16 = 3345
        let steps: UInt32 = 9_876

        let payload = Data([
            0x10, 0x01,
            UInt8(timestamp & 0xFF),
            UInt8((timestamp >> 8) & 0xFF),
            UInt8((timestamp >> 16) & 0xFF),
            UInt8((timestamp >> 24) & 0xFF),
            UInt8(hr & 0xFF),
            UInt8((hr >> 8) & 0xFF),
            0x63,
            UInt8(UInt16(bitPattern: tempRaw) & 0xFF),
            UInt8((UInt16(bitPattern: tempRaw) >> 8) & 0xFF),
            UInt8(steps & 0xFF),
            UInt8((steps >> 8) & 0xFF),
            UInt8((steps >> 16) & 0xFF),
            UInt8((steps >> 24) & 0xFF)
        ])

        let samples = TLVParser.parse(data: payload)
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.timestamp, timestamp)
        XCTAssertEqual(samples.first?.hr, 77)
        XCTAssertEqual(samples.first?.spo2, 99)
        XCTAssertEqual(samples.first?.temp ?? 0, 33.45, accuracy: 0.01)
        XCTAssertEqual(samples.first?.steps, 9_876)
        XCTAssertEqual(samples.first?.format, .legacyNotification)
    }

    private func crc16CCITTFalse(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }
}
