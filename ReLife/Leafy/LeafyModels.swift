import Foundation

struct LeafyMessage: Identifiable, Codable, Hashable {
    let id: UUID
    let text: String
    let isUser: Bool
    let timestamp: Date

    init(id: UUID = UUID(), text: String, isUser: Bool, timestamp: Date = Date()) {
        self.id = id
        self.text = text
        self.isUser = isUser
        self.timestamp = timestamp
    }
}

struct LeafyContext {
    let recentMessages: [LeafyMessage]
    let healthPayload: String
    let healthSummary: String
    let prioritySignals: [String]
    let suggestedActions: [String]
    let introLine: String

    static func build(from appState: AppState, recentMessages: [LeafyMessage]) -> LeafyContext {
        let package = LeafyDataBuilder.buildPackage(appState: appState, learningModeEnabled: false)
        let brief = LeafyAnalysisBrief.build(appState: appState, package: package, recentMessages: recentMessages)

        return LeafyContext(
            recentMessages: Array(recentMessages.suffix(10)),
            healthPayload: brief.payload,
            healthSummary: brief.summary,
            prioritySignals: brief.prioritySignals,
            suggestedActions: brief.suggestedActions,
            introLine: brief.introLine
        )
    }
}

extension Notification.Name {
    static let leafyClearToday = Notification.Name("LeafyClearToday")
}

private struct LeafyAnalysisBrief {
    let payload: String
    let summary: String
    let prioritySignals: [String]
    let suggestedActions: [String]
    let introLine: String

    static func build(appState: AppState, package: LeafyDataPackage, recentMessages: [LeafyMessage]) -> LeafyAnalysisBrief {
        let samples = appState.samples.sorted { $0.timestamp < $1.timestamp }
        let transcript = recentMessages.suffix(10).map { message in
            [
                "role": message.isUser ? "user" : "assistant",
                "text": message.text,
                "timestamp": isoTimestamp(message.timestamp)
            ]
        }

        guard let lastSample = samples.last else {
            let emptyPayload = makeJSONString(from: [
                "message": "Keine Sensordaten verfügbar – bitte ReLife verbinden.",
                "recent_chat": transcript,
                "relife_data": jsonObject(from: package.jsonPayload),
                "signals": [],
                "suggested_actions": []
            ])

            return LeafyAnalysisBrief(
                payload: emptyPayload,
                summary: "Keine ReLife-Daten verbunden. Leafy hat gerade nur Gesprächskontext, aber keine validen Messwerte.",
                prioritySignals: ["Es fehlen aktuelle Messwerte vom Board."],
                suggestedActions: ["Verbinde ReLife und starte einen Sync, bevor du Werte bewerten lässt."],
                introLine: "Hi, ich habe gerade noch keine frischen ReLife-Werte. Wenn du magst, sag mir trotzdem kurz, wie du dich fühlst."
            )
        }

        let now = Date()
        let last24h = samples.inLast(hours: 24, from: now)
        let last72h = samples.inLast(hours: 72, from: now)
        let todayStart = Calendar.current.startOfDay(for: now)
        let vitality = appState.snapshot(for: now)

        let latestHeartRate = latestIntObservation(
            from: samples,
            key: "heart_rate_bpm",
            label: "Puls",
            unit: "bpm"
        ) { $0.heartRateValue }
        let latestSpO2 = latestIntObservation(
            from: samples,
            key: "spo2_percent",
            label: "SpO₂",
            unit: "%"
        ) { $0.spo2Value }
        let latestSkinTemp = latestDoubleObservation(
            from: samples,
            key: "skin_temp_c",
            label: "Hauttemperatur",
            unit: "°C"
        ) { $0.skinTemperatureValue }
        let latestStepsTotal = latestIntObservation(
            from: samples,
            key: "steps_total",
            label: "Schritte gesamt",
            unit: ""
        ) { $0.stepsValue }
        let latestBattery = latestIntObservation(
            from: samples,
            key: "battery_percent",
            label: "Batterie",
            unit: "%"
        ) { $0.batteryValue }

        let hr24 = last24h.compactMap(\.heartRateValue)
        let spo224 = last24h.compactMap(\.spo2Value)
        let temp24 = last24h.compactMap(\.skinTemperatureValue)
        let temp72 = last72h.compactMap(\.skinTemperatureValue)

        let stepsToday = stepDelta(in: samples, from: todayStart, to: now)
        let steps24h = stepDelta(
            in: samples,
            from: Calendar.current.date(byAdding: .hour, value: -24, to: now) ?? now,
            to: now
        )

        let freshness = freshnessText(since: lastSample.timestamp, reference: now)
        let freshnessMinutes = max(Int(now.timeIntervalSince(lastSample.timestamp) / 60), 0)
        let validCounts: [String: Int] = [
            "heart_rate": hr24.count,
            "spo2": spo224.count,
            "skin_temp": temp24.count,
            "steps": last24h.filter(\.hasSteps).count
        ]

        var signals: [String] = []
        if freshnessMinutes > 240 {
            signals.append("Die letzten Werte sind \(freshness) alt. Aktuelle Beschwerden sind wichtiger als ältere Messpunkte.")
        }

        if let latestHeartRate {
            if latestHeartRate.numericValue >= 110 {
                signals.append("Der letzte valide Puls lag bei \(latestHeartRate.displayValue) und damit deutlich erhöht.")
            } else if latestHeartRate.numericValue >= 95 {
                signals.append("Der letzte valide Puls lag bei \(latestHeartRate.displayValue) und wirkt eher erhöht.")
            } else if latestHeartRate.numericValue < 50 {
                signals.append("Der letzte valide Puls lag bei \(latestHeartRate.displayValue) und damit eher niedrig.")
            }

            if let delta = latestHeartRate.delta, abs(delta) >= 15 {
                let direction = delta > 0 ? "gestiegen" : "gefallen"
                signals.append("Der Puls ist gegenüber dem vorherigen validen Messpunkt um \(abs(delta)) bpm \(direction).")
            }
        }

        if let latestSpO2 {
            if latestSpO2.numericValue <= 92 {
                signals.append("Die letzte valide SpO₂ lag bei \(latestSpO2.displayValue). Das ist auffällig und sollte bei Beschwerden rasch abgeklärt werden.")
            } else if latestSpO2.numericValue <= 94 {
                signals.append("Die letzte valide SpO₂ lag bei \(latestSpO2.displayValue). Das sollte eher beobachtet und erneut gemessen werden.")
            } else if latestSpO2.numericValue >= 97 {
                signals.append("Die letzte valide SpO₂ lag bei \(latestSpO2.displayValue) und wirkt im Verlauf erstmal stabil.")
            }
        } else {
            signals.append("Für SpO₂ gibt es aktuell keinen validen Wert. Leafy sollte dazu nichts erfinden.")
        }

        if let latestSkinTemp {
            let baseline = temp72.average()
            if !temp72.isEmpty {
                let delta = latestSkinTemp.numericValue - baseline
                if delta >= 0.8 {
                    signals.append("Die Hauttemperatur liegt mit \(latestSkinTemp.displayValue) spürbar über deinem jüngeren Verlauf.")
                } else if delta <= -0.8 {
                    signals.append("Die Hauttemperatur liegt mit \(latestSkinTemp.displayValue) spürbar unter deinem jüngeren Verlauf.")
                }
            }
        }

        if let stepsToday {
            if stepsToday < 2_000 && Calendar.current.component(.hour, from: now) >= 15 {
                signals.append("Die Bewegung heute ist mit rund \(stepsToday.formatted()) Schritten bisher eher niedrig.")
            } else if stepsToday >= 8_000 {
                signals.append("Die Bewegung heute ist mit rund \(stepsToday.formatted()) Schritten bereits ordentlich.")
            }
        }

        if vitality.relifeScore > 0 {
            if vitality.relifeScore < 60 {
                signals.append("Der ReLife Score liegt bei \(vitality.relifeScore) und spricht eher für Belastung als für gute Reserve.")
            } else if vitality.relifeScore >= 80 {
                signals.append("Der ReLife Score liegt bei \(vitality.relifeScore) und deutet eher auf eine solide Tagesreserve.")
            }
        }

        if signals.isEmpty {
            signals.append("Die letzten validen Werte zeigen gerade keinen klaren roten Marker, aber Leafy sollte weiter auf Symptome und Verlauf achten.")
        }

        var suggestedActions: [String] = []
        if let latestSpO2, latestSpO2.numericValue <= 94 {
            suggestedActions.append("Miss SpO₂ in Ruhe erneut und achte darauf, dass Handgelenk und Sensor ruhig sitzen. Bei Atemnot, Brustschmerz oder Blaufärbung nicht abwarten.")
        }
        if let latestHeartRate, latestHeartRate.numericValue >= 95 {
            suggestedActions.append("Setz dich zwei bis fünf Minuten ruhig hin, trink etwas Wasser und miss den Puls danach erneut. Wenn Herzrasen oder Schwindel dazukommen, ärztlich abklären.")
        }
        if let latestSkinTemp, !temp72.isEmpty, latestSkinTemp.numericValue - temp72.average() >= 0.8 {
            suggestedActions.append("Beobachte, ob zusätzlich Müdigkeit, Frösteln oder Krankheitsgefühl dazukommen, und gönn dir eher Ruhe als Belastung.")
        }
        if let stepsToday, stepsToday < 2_000 && Calendar.current.component(.hour, from: now) >= 12 {
            suggestedActions.append("Wenn du dich okay fühlst, könnte ein kurzer lockerer Spaziergang helfen, statt weiter komplett inaktiv zu bleiben.")
        }
        if suggestedActions.isEmpty {
            suggestedActions.append("Schau vor allem auf Verlauf, Symptome und frische Nachmessungen, nicht nur auf einen einzelnen Punkt.")
        }

        let summaryParts = [
            "Letzte ReLife-Daten sind \(freshness) alt.",
            metricSummaryText(for: latestHeartRate),
            metricSummaryText(for: latestSpO2),
            metricSummaryText(for: latestSkinTemp),
            stepSummaryText(todaySteps: stepsToday, last24h: steps24h),
            "ReLife Score \(vitality.relifeScore), Phase \(vitality.recoveryPhase).",
            signals.prefix(3).joined(separator: " ")
        ].filter { !$0.isEmpty }

        let summary = summaryParts.joined(separator: " ")

        let introLine = makeIntroLine(
            freshness: freshness,
            latestHeartRate: latestHeartRate,
            latestSpO2: latestSpO2,
            latestSkinTemp: latestSkinTemp,
            stepsToday: stepsToday
        )

        let payloadObject: [String: Any] = [
            "freshness": [
                "latest_sample_time": isoTimestamp(lastSample.timestamp),
                "latest_record_id": jsonOrNull(samples.compactMap(\.recordID).max()),
                "description": freshness
            ],
            "latest_metrics": [
                "heart_rate": jsonOrNull(latestHeartRate?.payloadValue),
                "spo2": jsonOrNull(latestSpO2?.payloadValue),
                "skin_temperature": jsonOrNull(latestSkinTemp?.payloadValue),
                "steps_total": jsonOrNull(latestStepsTotal?.payloadValue),
                "battery": jsonOrNull(latestBattery?.payloadValue)
            ],
            "windows": [
                "last_24h": [
                    "heart_rate_avg": jsonOrNull(roundedAverage(hr24.map(Double.init))),
                    "heart_rate_min": jsonOrNull(hr24.min()),
                    "heart_rate_max": jsonOrNull(hr24.max()),
                    "spo2_avg": jsonOrNull(roundedAverage(spo224.map(Double.init))),
                    "spo2_min": jsonOrNull(spo224.min()),
                    "skin_temp_avg": jsonOrNull(roundedAverage(temp24)),
                    "steps_delta": jsonOrNull(steps24h),
                    "valid_counts": validCounts
                ],
                "today": [
                    "steps_delta": jsonOrNull(stepsToday)
                ]
            ],
            "vitality": [
                "relife_score": vitality.relifeScore,
                "balance_score": vitality.balanceScore,
                "recovery_phase": vitality.recoveryPhase,
                "highlight": vitality.highlight,
                "trend_description": vitality.trendDescription
            ],
            "signals": signals,
            "suggested_actions": suggestedActions,
            "recent_chat": transcript,
            "relife_data": jsonObject(from: package.jsonPayload)
        ]

        return LeafyAnalysisBrief(
            payload: makeJSONString(from: payloadObject),
            summary: summary,
            prioritySignals: signals,
            suggestedActions: suggestedActions,
            introLine: introLine
        )
    }

    private static func makeIntroLine(
        freshness: String,
        latestHeartRate: LeafyMetricObservation?,
        latestSpO2: LeafyMetricObservation?,
        latestSkinTemp: LeafyMetricObservation?,
        stepsToday: Int?
    ) -> String {
        let hasFreshData = latestHeartRate != nil || latestSpO2 != nil || latestSkinTemp != nil || stepsToday != nil

        if hasFreshData {
            return "Hi, ich habe deine ReLife-Daten von \(freshness) im Blick. Sag mir einfach, was dich gerade beschäftigt, dann schaue ich passend dazu genauer hin."
        }

        return "Hi, ich bin bereit. Sag mir, was dich gerade beschäftigt, dann schaue ich gezielt auf deine ReLife-Werte."
    }

    private static func metricSummaryText(for observation: LeafyMetricObservation?) -> String {
        guard let observation else { return "" }
        var text = "\(observation.label) zuletzt \(observation.displayValue)"
        if let deltaText = observation.deltaText {
            text += " (\(deltaText))"
        }
        return text + "."
    }

    private static func stepSummaryText(todaySteps: Int?, last24h: Int?) -> String {
        var parts: [String] = []
        if let todaySteps {
            parts.append("Schritte heute etwa \(todaySteps.formatted())")
        }
        if let last24h {
            parts.append("in den letzten 24 h etwa \(last24h.formatted())")
        }
        guard !parts.isEmpty else { return "" }
        return parts.joined(separator: ", ") + "."
    }

    private static func latestIntObservation(
        from samples: [Sample],
        key: String,
        label: String,
        unit: String,
        extractor: (Sample) -> Int?
    ) -> LeafyMetricObservation? {
        let valid = samples.compactMap { sample -> (Sample, Int)? in
            guard let value = extractor(sample) else { return nil }
            return (sample, value)
        }
        guard let latest = valid.last else { return nil }
        let previous = valid.dropLast().last?.1
        let delta = previous.map { latest.1 - $0 }
        let displayValue = unit.isEmpty ? latest.1.formatted() : "\(latest.1.formatted()) \(unit)"

        return LeafyMetricObservation(
            key: key,
            label: label,
            displayValue: displayValue,
            numericValue: Double(latest.1),
            timestamp: latest.0.timestamp,
            delta: delta.map(Double.init),
            deltaText: delta.map { formattedDelta($0, unit: unit) }
        )
    }

    private static func latestDoubleObservation(
        from samples: [Sample],
        key: String,
        label: String,
        unit: String,
        extractor: (Sample) -> Double?
    ) -> LeafyMetricObservation? {
        let valid = samples.compactMap { sample -> (Sample, Double)? in
            guard let value = extractor(sample) else { return nil }
            return (sample, value)
        }
        guard let latest = valid.last else { return nil }
        let previous = valid.dropLast().last?.1
        let delta = previous.map { latest.1 - $0 }
        let displayValue = "\(decimalString(latest.1)) \(unit)"

        return LeafyMetricObservation(
            key: key,
            label: label,
            displayValue: displayValue,
            numericValue: latest.1,
            timestamp: latest.0.timestamp,
            delta: delta,
            deltaText: delta.map { formattedDelta($0, unit: unit) }
        )
    }

    private static func stepDelta(in samples: [Sample], from start: Date, to end: Date) -> Int? {
        let ordered = samples
            .filter { $0.timestamp <= end && $0.hasSteps }
            .sorted { $0.timestamp < $1.timestamp }
        guard let lastInRange = ordered.last(where: { $0.timestamp >= start }),
              let lastValue = lastInRange.stepsValue else {
            return nil
        }

        if let baseline = ordered.last(where: { $0.timestamp < start })?.stepsValue {
            return lastValue >= baseline ? lastValue - baseline : lastValue
        }

        if let firstInRange = ordered.first(where: { $0.timestamp >= start })?.stepsValue {
            return lastValue >= firstInRange ? lastValue - firstInRange : lastValue
        }

        return lastValue
    }

    private static func freshnessText(since date: Date, reference: Date) -> String {
        let minutes = max(Int(reference.timeIntervalSince(date) / 60), 0)
        if minutes < 1 {
            return "gerade eben"
        }
        if minutes < 60 {
            return "vor \(minutes) min"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "vor \(hours) h"
        }
        let days = hours / 24
        return "vor \(days) Tag" + (days == 1 ? "" : "en")
    }

    private static func roundedAverage(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return Double(String(format: "%.2f", values.average())) ?? values.average()
    }

    private static func makeJSONString(from object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted]) else {
            return "{ \"error\": \"JSON Encoding fehlgeschlagen\" }"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func jsonObject(from jsonString: String) -> Any {
        guard let data = jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return ["raw": jsonString]
        }
        return object
    }

    private static func isoTimestamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private static func decimalString(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    private static func jsonOrNull(_ value: Any?) -> Any {
        value ?? NSNull()
    }

    private static func formattedDelta(_ value: Int, unit: String) -> String {
        let sign = value > 0 ? "+" : ""
        let renderedUnit = unit.isEmpty ? "" : " \(unit)"
        return "\(sign)\(value)\(renderedUnit) vs. davor"
    }

    private static func formattedDelta(_ value: Double, unit: String) -> String {
        let sign = value > 0 ? "+" : ""
        return "\(sign)\(decimalString(value)) \(unit) vs. davor"
    }
}

private struct LeafyMetricObservation {
    let key: String
    let label: String
    let displayValue: String
    let numericValue: Double
    let timestamp: Date
    let delta: Double?
    let deltaText: String?

    var payloadValue: [String: Any] {
        [
            "key": key,
            "label": label,
            "display_value": displayValue,
            "numeric_value": numericValue,
            "timestamp": ISO8601DateFormatter().string(from: timestamp),
            "delta": delta ?? NSNull(),
            "delta_text": deltaText ?? NSNull()
        ]
    }
}
