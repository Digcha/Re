import Foundation

enum TLVParser {
    private static let legacySampleSize = 13
    private static let documentedMagic0: UInt8 = 0xAB
    private static let documentedMagic1: UInt8 = 0xCD
    private static let documentedHeaderSize = 9
    private static let documentedCRCSize = 2
    private static let devTransferRecordSize = 18

    static func parse(data: Data) -> [ReLifeSample] {
        parseLegacyNotification(data: data)
    }

    static func parseTransferBlob(data: Data) -> [ReLifeSample] {
        guard !data.isEmpty else {
            return []
        }

        let firmwareV3 = parseV3RecordStream(data: data)
        if !firmwareV3.isEmpty {
            return firmwareV3
        }

        let documented = parseDocumentedRecordStream(data: data)
        if !documented.isEmpty {
            return documented
        }

        let devTransfer = parseDevTransferStream(data: data)
        if !devTransfer.isEmpty {
            return devTransfer
        }

        return parseLegacyNotification(data: data)
    }

    static func parseV3Record(_ data: Data) -> ReLifeSample? {
        ReLifeBLEProfile.parseRecord(data)
    }

    // MARK: - Firmware V3 fixed record stream
    private static func parseV3RecordStream(data: Data) -> [ReLifeSample] {
        guard data.count >= ReLifeBLEProfile.recordWireLength,
              data.count % ReLifeBLEProfile.recordWireLength == 0 else {
            return []
        }

        var samples: [ReLifeSample] = []
        var offset = 0

        while offset + ReLifeBLEProfile.recordWireLength <= data.count {
            let record = data.subdata(in: offset..<(offset + ReLifeBLEProfile.recordWireLength))
            guard let sample = parseV3Record(record) else {
                return []
            }
            samples.append(sample)
            offset += ReLifeBLEProfile.recordWireLength
        }

        return samples
    }

    // MARK: - Documented FRAM/TLV format
    private static func parseDocumentedRecordStream(data: Data) -> [ReLifeSample] {
        guard data.count >= documentedHeaderSize + documentedCRCSize else {
            return []
        }

        var offset = 0
        var samples: [ReLifeSample] = []

        while offset + documentedHeaderSize + documentedCRCSize <= data.count {
            guard data[offset] == documentedMagic0, data[offset + 1] == documentedMagic1 else {
                offset += 1
                continue
            }

            guard let payloadLength = choosePayloadLength(in: data, offset: offset) else {
                offset += 1
                continue
            }

            let recordLength = documentedHeaderSize + payloadLength + documentedCRCSize
            guard offset + recordLength <= data.count else {
                break
            }

            let record = data.subdata(in: offset..<(offset + recordLength))
            let timestampBytes = record.subdata(in: 3..<7)
            let timestamp = chooseTimestamp(timestampBytes)
            let payload = record.subdata(in: documentedHeaderSize..<(documentedHeaderSize + payloadLength))
            let crcBytes = record.suffix(documentedCRCSize)
            let crcMatches = matchesKnownCRC(Data(record.dropLast(documentedCRCSize)), expected: Data(crcBytes))

            if !crcMatches {
                debug("TLVParser: documented record CRC mismatch at offset \(offset), parsing defensively")
            }

            if let sample = parseDocumentedPayload(payload, timestamp: timestamp) {
                samples.append(sample)
                offset += recordLength
            } else {
                offset += 1
            }
        }

        return samples
    }

    private static func choosePayloadLength(in data: Data, offset: Int) -> Int? {
        let lengthOffset = offset + 7
        guard lengthOffset + 2 <= data.count else {
            return nil
        }

        let be = Int(readUInt16BE(data, lengthOffset))
        let le = Int(readUInt16LE(data, lengthOffset))
        let maxReasonablePayload = 128

        let beFits = be > 0 && be <= maxReasonablePayload && offset + documentedHeaderSize + be + documentedCRCSize <= data.count
        let leFits = le > 0 && le <= maxReasonablePayload && offset + documentedHeaderSize + le + documentedCRCSize <= data.count

        if beFits {
            return be
        }

        if leFits {
            return le
        }

        return nil
    }

    private static func parseDocumentedPayload(_ payload: Data, timestamp: UInt32) -> ReLifeSample? {
        var offset = 0
        var hr: UInt16?
        var spo2: UInt8?
        var temp: Double?
        var steps: UInt32?
        var battery: UInt8?

        while offset + 2 <= payload.count {
            let type = payload[offset]
            let length = Int(payload[offset + 1])
            offset += 2

            guard length > 0, offset + length <= payload.count else {
                debug("TLVParser: documented payload truncated")
                return nil
            }

            let value = payload.subdata(in: offset..<(offset + length))
            offset += length

            switch type {
            case 0x01:
                hr = decodeHeartRate(value)
            case 0x02:
                spo2 = decodePercentage(value)
            case 0x03:
                temp = decodeTemperature(value)
            case 0x04:
                steps = decodeSteps(value)
            case 0x05:
                battery = decodeBattery(value)
            default:
                debug("TLVParser: skip unknown documented type \(type)")
            }
        }

        guard let hr, let spo2 else {
            return nil
        }

        return ReLifeSample(
            timestamp: timestamp,
            hr: hr,
            spo2: spo2,
            temp: temp ?? 0,
            steps: steps ?? 0,
            batteryPercent: battery,
            format: .documentedFRAM
        )
    }

    // MARK: - Dev transfer format
    private static func parseDevTransferStream(data: Data) -> [ReLifeSample] {
        guard data.count >= devTransferRecordSize, data.count % devTransferRecordSize == 0 else {
            return []
        }

        var offset = 0
        var samples: [ReLifeSample] = []

        while offset + devTransferRecordSize <= data.count {
            let record = data.subdata(in: offset..<(offset + devTransferRecordSize))
            guard
                record[4] == 0x01, record[5] == 0x01,
                record[7] == 0x02, record[8] == 0x01,
                record[10] == 0x03, record[11] == 0x02,
                record[14] == 0x04, record[15] == 0x02
            else {
                return []
            }

            let timestamp = readUInt32LE(record, 0)
            let hr = UInt16(record[6])
            let spo2 = record[9]
            let tempRaw = Int(readUInt16LE(record, 12))
            let vbatMv = Int(readUInt16LE(record, 16))

            samples.append(
                ReLifeSample(
                    timestamp: timestamp,
                    hr: hr,
                    spo2: spo2,
                    temp: Double(tempRaw) / 100.0,
                    steps: 0,
                    batteryPercent: batteryPercent(fromMilliVolts: vbatMv),
                    format: .devTransfer
                )
            )

            offset += devTransferRecordSize
        }

        return samples
    }

    // MARK: - Legacy direct notifications
    private static func parseLegacyNotification(data: Data) -> [ReLifeSample] {
        guard !data.isEmpty else {
            debug("TLVParser: empty packet")
            return []
        }

        var offset = 0
        var samples: [ReLifeSample] = []

        while offset < data.count {
            let type = data[offset]
            offset += 1

            switch type {
            case 0x10:
                guard offset < data.count else {
                    debug("TLVParser: bulk count missing")
                    return samples
                }

                let count = Int(data[offset])
                offset += 1
                let required = count * legacySampleSize
                guard offset + required <= data.count else {
                    debug("TLVParser: bulk payload truncated")
                    return samples
                }

                for i in 0..<count {
                    let start = offset + (i * legacySampleSize)
                    let end = start + legacySampleSize
                    if let sample = parseLegacySample(from: data, range: start..<end) {
                        samples.append(sample)
                    }
                }
                offset += required

            case 0x01:
                guard offset < data.count else {
                    debug("TLVParser: single length missing")
                    return samples
                }

                let length = Int(data[offset])
                offset += 1

                guard length == legacySampleSize, offset + legacySampleSize <= data.count else {
                    debug("TLVParser: invalid single sample length \(length)")
                    return samples
                }

                if let sample = parseLegacySample(from: data, range: offset..<(offset + legacySampleSize)) {
                    samples.append(sample)
                }
                offset += legacySampleSize

            default:
                debug("TLVParser: unknown legacy notify type \(type)")
                return samples
            }
        }

        return samples
    }

    private static func parseLegacySample(from data: Data, range: Range<Int>) -> ReLifeSample? {
        guard range.upperBound <= data.count else {
            return nil
        }

        let payload = data.subdata(in: range)
        let timestamp = readUInt32LE(payload, 0)
        let hr = readUInt16LE(payload, 4)
        guard let spo2 = payload.byte(at: 6) else {
            return nil
        }
        let tempRaw = Int(readInt16LE(payload, 7))
        let steps = readUInt32LE(payload, 9)

        return ReLifeSample(
            timestamp: timestamp,
            hr: hr,
            spo2: spo2,
            temp: Double(tempRaw) / 100.0,
            steps: steps,
            batteryPercent: nil,
            format: .legacyNotification
        )
    }

    // MARK: - Decoding helpers
    private static func decodeHeartRate(_ data: Data) -> UInt16? {
        if data.count == 1 {
            return UInt16(data[0])
        }

        guard data.count == 2 else {
            return nil
        }

        let be = Int(readUInt16BE(data, 0))
        let le = Int(readUInt16LE(data, 0))
        if (25...240).contains(be) || !(25...240).contains(le) {
            return UInt16(be)
        }
        return UInt16(le)
    }

    private static func decodePercentage(_ data: Data) -> UInt8? {
        if data.count == 1 {
            return data[0]
        }

        let value = decodeUnsignedInteger(data, preferBigEndian: true)
        guard let value else {
            return nil
        }
        return UInt8(min(value, 100))
    }

    private static func decodeTemperature(_ data: Data) -> Double? {
        switch data.count {
        case 1:
            let raw = Double(data[0])
            if (20...50).contains(raw) {
                return raw
            }
            return raw
        case 2:
            let be = Int(readUInt16BE(data, 0))
            let le = Int(readUInt16LE(data, 0))
            let candidates = [be, le]
            if let centi = candidates.first(where: { (2500...4500).contains($0) }) {
                return Double(centi) / 100.0
            }
            if let deci = candidates.first(where: { (250...450).contains($0) }) {
                return Double(deci) / 10.0
            }
            if let whole = candidates.first(where: { (20...50).contains($0) }) {
                return Double(whole)
            }
            return Double(be)
        case 4:
            let be = Int(readUInt32BE(data, 0))
            let le = Int(readUInt32LE(data, 0))
            let candidates = [be, le]
            if let centi = candidates.first(where: { (2500...4500).contains($0) }) {
                return Double(centi) / 100.0
            }
            return Double(be)
        default:
            return nil
        }
    }

    private static func decodeSteps(_ data: Data) -> UInt32? {
        if let value = decodeUnsignedInteger(data, preferBigEndian: true) {
            return value
        }
        return nil
    }

    private static func decodeBattery(_ data: Data) -> UInt8? {
        if data.count == 1 {
            return UInt8(min(Int(data[0]), 100))
        }

        guard let rawValue = decodeUnsignedInteger(data, preferBigEndian: true) else {
            return nil
        }

        if rawValue <= 100 {
            return UInt8(rawValue)
        }

        if rawValue >= 3000 && rawValue <= 4300 {
            return batteryPercent(fromMilliVolts: Int(rawValue))
        }

        return nil
    }

    private static func decodeUnsignedInteger(_ data: Data, preferBigEndian: Bool) -> UInt32? {
        switch data.count {
        case 1:
            return UInt32(data[0])
        case 2:
            let be = UInt32(readUInt16BE(data, 0))
            let le = UInt32(readUInt16LE(data, 0))
            return preferBigEndian ? be : le
        case 4:
            let be = readUInt32BE(data, 0)
            let le = readUInt32LE(data, 0)
            return preferBigEndian ? be : le
        default:
            return nil
        }
    }

    private static func chooseTimestamp(_ data: Data) -> UInt32 {
        let be = readUInt32BE(data, 0)
        let le = readUInt32LE(data, 0)
        let current = UInt32(Date().timeIntervalSince1970)
        let earliest: UInt32 = 1_577_836_800 // 2020-01-01
        let latest = current &+ 31_536_000

        let bePlausible = (earliest...latest).contains(be)
        let lePlausible = (earliest...latest).contains(le)

        if bePlausible || !lePlausible {
            return be
        }

        return le
    }

    private static func matchesKnownCRC(_ payload: Data, expected: Data) -> Bool {
        guard expected.count == 2 else {
            return false
        }

        let expectedBE = readUInt16BE(expected, 0)
        let expectedLE = readUInt16LE(expected, 0)
        let computed: Set<UInt16> = [
            crc16CCITTFalse(payload),
            crc16XMODEM(payload),
            crc16IBM(payload)
        ]

        return computed.contains(expectedBE) || computed.contains(expectedLE)
    }

    private static func crc16CCITTFalse(_ data: Data) -> UInt16 {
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

    private static func crc16XMODEM(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0x0000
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

    private static func crc16IBM(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0x0000
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                if (crc & 0x0001) != 0 {
                    crc = (crc >> 1) ^ 0xA001
                } else {
                    crc >>= 1
                }
            }
        }
        return crc
    }

    private static func batteryPercent(fromMilliVolts millivolts: Int) -> UInt8 {
        let clamped = min(max(millivolts, 3300), 4200)
        let percentage = Double(clamped - 3300) / 900.0 * 100.0
        return UInt8(min(max(Int(percentage.rounded()), 0), 100))
    }

    private static func readUInt16LE(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt16BE(_ data: Data, _ offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func readInt16LE(_ data: Data, _ offset: Int) -> Int16 {
        Int16(bitPattern: readUInt16LE(data, offset))
    }

    private static func readUInt32LE(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) |
        (UInt32(data[offset + 1]) << 8) |
        (UInt32(data[offset + 2]) << 16) |
        (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt32BE(_ data: Data, _ offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24) |
        (UInt32(data[offset + 1]) << 16) |
        (UInt32(data[offset + 2]) << 8) |
        UInt32(data[offset + 3])
    }
}

private extension Data {
    func byte(at offset: Int) -> UInt8? {
        guard offset >= 0, offset < count else {
            return nil
        }
        return self[index(startIndex, offsetBy: offset)]
    }
}
