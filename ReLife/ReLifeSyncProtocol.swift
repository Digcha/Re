import CoreBluetooth
import Foundation

enum ReLifeTransferFormat: String, Codable {
    case firmwareV3 = "firmware_v3"
    case documentedFRAM = "documented_fram"
    case devTransfer = "dev_transfer"
    case legacyNotification = "legacy_notification"
}

enum ReLifeOpcode: UInt8 {
    case getStatus = 0x01
    case startSync = 0x02
    case ackUpTo = 0x03
    case abortSync = 0x04
    case rtcSync = 0x05
}

enum ReLifeSyncState: UInt8 {
    case idle = 0
    case syncing = 1
    case waitingAck = 2
    case error = 3
}

enum ReLifeErrorCode: UInt8 {
    case none = 0
    case fram = 1
    case storage = 2
    case rtc = 3
    case sensor = 4
    case sync = 5
    case protocolError = 6
}

enum ReLifeRecordFlag {
    static let heartRateValid: UInt8 = 1 << 0
    static let spo2Valid: UInt8 = 1 << 1
    static let temperatureValid: UInt8 = 1 << 2
    static let stepsValid: UInt8 = 1 << 3
    static let batteryValid: UInt8 = 1 << 4
    static let rtcValid: UInt8 = 1 << 5
}

struct ReLifeStatusPacket: Equatable {
    let protocolVersion: UInt8
    let state: ReLifeSyncState
    let errorCode: ReLifeErrorCode
    let oldestRecordID: UInt32
    let newestRecordID: UInt32
    let lastConfirmedID: UInt32
    let snapshotEndID: UInt32
}

enum ReLifeBLEProfile {
    static let deviceName = "ReLife M1"
    static let serviceUUID = CBUUID(string: "12345678-1234-5678-1234-56789ABCDEF0")
    static let dataUUID = CBUUID(string: "12345678-1234-5678-1234-56789ABCDEF1")
    static let controlUUID = CBUUID(string: "12345678-1234-5678-1234-56789ABCDEF2")
    static let statusUUID = CBUUID(string: "12345678-1234-5678-1234-56789ABCDEF3")

    static let commandWireLength = 8
    static let recordWireLength = 20
    static let statusWireLength = 20

    static func advertisementMatches(_ advertisementData: [String: Any], peripheralName: String?) -> Bool {
        if peripheralName == deviceName {
            return true
        }

        if let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String,
           localName == deviceName {
            return true
        }

        if let uuids = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID],
           uuids.contains(serviceUUID) {
            return true
        }

        return false
    }

    static func command(_ opcode: ReLifeOpcode, value: UInt32 = 0) -> Data {
        var payload = Data([opcode.rawValue, 0x00, 0x00, 0x00])
        var littleEndianValue = value.littleEndian
        withUnsafeBytes(of: &littleEndianValue) { payload.append(contentsOf: $0) }
        return payload
    }

    static func rtcSyncCommand(for date: Date = Date()) -> Data {
        let unixTime = UInt32(max(date.timeIntervalSince1970.rounded(.down), 0))
        return command(.rtcSync, value: unixTime)
    }

    static func parseStatus(_ data: Data) -> ReLifeStatusPacket? {
        guard data.count >= statusWireLength else {
            return nil
        }

        guard
            let state = ReLifeSyncState(rawValue: data[1]),
            let errorCode = ReLifeErrorCode(rawValue: data[2])
        else {
            return nil
        }

        return ReLifeStatusPacket(
            protocolVersion: data[0],
            state: state,
            errorCode: errorCode,
            oldestRecordID: readUInt32LE(data, 4),
            newestRecordID: readUInt32LE(data, 8),
            lastConfirmedID: readUInt32LE(data, 12),
            snapshotEndID: readUInt32LE(data, 16)
        )
    }

    static func parseRecord(_ data: Data) -> ReLifeSample? {
        guard data.count >= recordWireLength else {
            return nil
        }

        let record = data.prefix(recordWireLength)
        let expectedCRC = readUInt16LE(record, 18)
        let computedCRC = crc16CCITTFalse(record.prefix(18))
        guard expectedCRC == computedCRC else {
            return nil
        }

        let flags = record[17]
        let battery = (flags & ReLifeRecordFlag.batteryValid) != 0 ? record[16] : nil

        return ReLifeSample(
            recordID: readUInt32LE(record, 0),
            timestamp: readUInt32LE(record, 4),
            hr: UInt16(record[8]),
            spo2: record[9],
            temp: Double(readInt16LE(record, 10)) / 100.0,
            steps: readUInt32LE(record, 12),
            batteryPercent: battery,
            flags: flags,
            format: .firmwareV3
        )
    }

    static func crc16CCITTFalse(_ data: some DataProtocol) -> UInt16 {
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

    private static func readUInt16LE(_ data: some DataProtocol, _ offset: Int) -> UInt16 {
        let bytes = Array(data)
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readInt16LE(_ data: some DataProtocol, _ offset: Int) -> Int16 {
        Int16(bitPattern: readUInt16LE(data, offset))
    }

    private static func readUInt32LE(_ data: some DataProtocol, _ offset: Int) -> UInt32 {
        let bytes = Array(data)
        return UInt32(bytes[offset]) |
        (UInt32(bytes[offset + 1]) << 8) |
        (UInt32(bytes[offset + 2]) << 16) |
        (UInt32(bytes[offset + 3]) << 24)
    }
}
