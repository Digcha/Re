import XCTest
@testable import ReLife

final class ReLifeSyncProtocolTests: XCTestCase {
    func testBuildsEightByteCommandWireFormat() {
        let command = ReLifeBLEProfile.command(.startSync, value: 0x1234_5678)

        XCTAssertEqual(command.count, ReLifeBLEProfile.commandWireLength)
        XCTAssertEqual(command[0], ReLifeOpcode.startSync.rawValue)
        XCTAssertEqual(Array(command[1...3]), [0, 0, 0])
        XCTAssertEqual(Array(command[4...7]), [0x78, 0x56, 0x34, 0x12])
    }

    func testParsesStatusPacket() {
        let packet = Data([
            0x03,
            ReLifeSyncState.waitingAck.rawValue,
            ReLifeErrorCode.none.rawValue,
            0x00,
            0x11, 0x00, 0x00, 0x00,
            0x29, 0x00, 0x00, 0x00,
            0x10, 0x00, 0x00, 0x00,
            0x29, 0x00, 0x00, 0x00
        ])

        let status = ReLifeBLEProfile.parseStatus(packet)
        XCTAssertNotNil(status)
        XCTAssertEqual(status?.protocolVersion, 3)
        XCTAssertEqual(status?.state, .waitingAck)
        XCTAssertEqual(status?.errorCode, .none)
        XCTAssertEqual(status?.oldestRecordID, 17)
        XCTAssertEqual(status?.newestRecordID, 41)
        XCTAssertEqual(status?.lastConfirmedID, 16)
        XCTAssertEqual(status?.snapshotEndID, 41)
    }

    func testParsesFirmwareV3RecordWithCRCAndFlags() {
        var packet = Data([
            0x2A, 0x00, 0x00, 0x00,
            0x80, 0xB4, 0x3D, 0x66,
            0x48,
            0x62,
            0x5B, 0x0E,
            0x39, 0x30, 0x00, 0x00,
            0x57,
            ReLifeRecordFlag.heartRateValid |
                ReLifeRecordFlag.spo2Valid |
                ReLifeRecordFlag.temperatureValid |
                ReLifeRecordFlag.stepsValid |
                ReLifeRecordFlag.batteryValid |
                ReLifeRecordFlag.rtcValid,
            0x00, 0x00
        ])

        let crc = ReLifeBLEProfile.crc16CCITTFalse(packet.prefix(18))
        packet[18] = UInt8(crc & 0xFF)
        packet[19] = UInt8((crc >> 8) & 0xFF)

        let sample = ReLifeBLEProfile.parseRecord(packet)
        XCTAssertNotNil(sample)
        XCTAssertEqual(sample?.recordID, 42)
        XCTAssertEqual(sample?.timestamp, 1_715_123_456)
        XCTAssertEqual(sample?.hr, 72)
        XCTAssertEqual(sample?.spo2, 98)
        XCTAssertEqual(sample?.temp ?? 0, 36.75, accuracy: 0.01)
        XCTAssertEqual(sample?.steps, 12_345)
        XCTAssertEqual(sample?.batteryPercent, 87)
        XCTAssertEqual(sample?.format, .firmwareV3)
        XCTAssertEqual(sample?.flags, 0x3F)
    }
}
