import Foundation

func debug(_ msg: String) {
#if DEBUG
    let verboseEnabled =
        ProcessInfo.processInfo.environment["RELIFE_VERBOSE_LOGS"] == "1" ||
        UserDefaults.standard.bool(forKey: "ReLifeVerboseLogs")

    if verboseEnabled {
        print("[ReLife DEBUG] \(msg)")
    }
#endif
}

struct ReLifeSample: Codable, Hashable, Identifiable {
    let recordID: UInt32?
    let timestamp: UInt32
    let hr: UInt16
    let spo2: UInt8
    let temp: Double
    let steps: UInt32
    let batteryPercent: UInt8?
    let flags: UInt8?
    let format: ReLifeTransferFormat?

    init(recordID: UInt32? = nil,
         timestamp: UInt32,
         hr: UInt16,
         spo2: UInt8,
         temp: Double,
         steps: UInt32,
         batteryPercent: UInt8?,
         flags: UInt8? = nil,
         format: ReLifeTransferFormat?) {
        self.recordID = recordID
        self.timestamp = timestamp
        self.hr = hr
        self.spo2 = spo2
        self.temp = temp
        self.steps = steps
        self.batteryPercent = batteryPercent
        self.flags = flags
        self.format = format
    }

    var id: String {
        if let recordID {
            return "record-\(recordID)"
        }

        return [
            String(timestamp),
            String(hr),
            String(spo2),
            String(Int((temp * 100).rounded())),
            String(steps),
            String(batteryPercent ?? 255)
        ].joined(separator: "-")
    }

    var date: Date {
        Date(timeIntervalSince1970: TimeInterval(timestamp))
    }

    var hasHeartRate: Bool {
        metricIsValid(flag: ReLifeRecordFlag.heartRateValid, fallback: hr > 0)
    }

    var hasSpO2: Bool {
        metricIsValid(flag: ReLifeRecordFlag.spo2Valid, fallback: spo2 > 0)
    }

    var hasSkinTemp: Bool {
        metricIsValid(flag: ReLifeRecordFlag.temperatureValid, fallback: temp > 0)
    }

    var hasSteps: Bool {
        metricIsValid(flag: ReLifeRecordFlag.stepsValid, fallback: steps > 0)
    }

    var hasBattery: Bool {
        metricIsValid(flag: ReLifeRecordFlag.batteryValid, fallback: batteryPercent != nil)
    }

    var hasRTC: Bool {
        metricIsValid(flag: ReLifeRecordFlag.rtcValid, fallback: true)
    }

    func merged(with newer: ReLifeSample) -> ReLifeSample {
        let mergedFlags: UInt8? = {
            switch (flags, newer.flags) {
            case (.some(let lhs), .some(let rhs)):
                return lhs | rhs
            case (.some(let lhs), .none):
                return lhs
            case (.none, .some(let rhs)):
                return rhs
            case (.none, .none):
                return nil
            }
        }()

        return ReLifeSample(
            recordID: newer.recordID ?? recordID,
            timestamp: newer.timestamp,
            hr: newer.hasHeartRate ? newer.hr : hr,
            spo2: newer.hasSpO2 ? newer.spo2 : spo2,
            temp: newer.hasSkinTemp ? newer.temp : temp,
            steps: newer.hasSteps ? max(steps, newer.steps) : steps,
            batteryPercent: newer.hasBattery ? newer.batteryPercent : batteryPercent,
            flags: mergedFlags,
            format: newer.format ?? format
        )
    }

    func toUISample() -> Sample {
        Sample(
            timestamp: date,
            hr: Int(hr),
            spo2: Int(spo2),
            skinTempC: temp,
            steps: Int(steps),
            batteryPercent: hasBattery ? batteryPercent.map(Int.init) : nil,
            recordID: recordID,
            flags: flags,
            id: id
        )
    }

    private func metricIsValid(flag: UInt8, fallback: Bool) -> Bool {
        guard let flags else {
            return fallback
        }
        return (flags & flag) != 0
    }

    enum CodingKeys: String, CodingKey {
        case recordID
        case timestamp
        case hr
        case spo2
        case temp
        case steps
        case batteryPercent
        case flags
        case format
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.recordID = try container.decodeIfPresent(UInt32.self, forKey: .recordID)
        self.timestamp = try container.decode(UInt32.self, forKey: .timestamp)
        self.hr = try container.decode(UInt16.self, forKey: .hr)
        self.spo2 = try container.decode(UInt8.self, forKey: .spo2)
        self.temp = try container.decode(Double.self, forKey: .temp)
        self.steps = try container.decode(UInt32.self, forKey: .steps)
        self.batteryPercent = try container.decodeIfPresent(UInt8.self, forKey: .batteryPercent)
        self.flags = try container.decodeIfPresent(UInt8.self, forKey: .flags)
        self.format = try container.decodeIfPresent(ReLifeTransferFormat.self, forKey: .format)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(recordID, forKey: .recordID)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encode(hr, forKey: .hr)
        try container.encode(spo2, forKey: .spo2)
        try container.encode(temp, forKey: .temp)
        try container.encode(steps, forKey: .steps)
        try container.encodeIfPresent(batteryPercent, forKey: .batteryPercent)
        try container.encodeIfPresent(flags, forKey: .flags)
        try container.encodeIfPresent(format, forKey: .format)
    }
}
