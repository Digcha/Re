import Foundation

struct RawSample: Hashable {
    let timestamp: Date
    let metric: TrendMetric
    let value: Double
}

struct TrendPoint: Hashable {
    let timestamp: Date
    let value: Double
}

struct TrendBucket: Hashable, Identifiable {
    let timestamp: Date
    let mean: Double
    let min: Double
    let max: Double

    var id: Date { timestamp }
}

enum TrendMetric: String, CaseIterable, Identifiable, Hashable {
    case heartRate
    case spo2
    case skinTemp
    case steps

    var id: String { rawValue }
}

final class TrendProcessor {
    enum StepsAggregationMode {
        case increments
        case cumulative
    }

    private let niceIntervals: [TimeInterval] = [
        60, 120, 300, 600, 900, 1800, 3600, 7200, 21600, 43200, 86400
    ]

    func bucketInterval(for span: TimeInterval, targetPoints: Int) -> TimeInterval {
        guard span > 0, targetPoints > 0 else { return 60 }
        let raw = span / Double(targetPoints)
        if let snapped = niceIntervals.first(where: { $0 >= raw }) {
            return snapped
        }
        let last = niceIntervals.last ?? 86400
        return ceil(raw / last) * last
    }

    func process(
        samples: [RawSample],
        from: Date,
        to: Date,
        targetPoints: Int,
        stepsMode: StepsAggregationMode = .cumulative
    ) -> [TrendMetric: [TrendBucket]] {
        let start = min(from, to)
        let end = max(from, to)
        let span = end.timeIntervalSince(start)
        guard span > 0 else { return [:] }

        var grouped: [TrendMetric: [RawSample]] = [:]
        grouped.reserveCapacity(4)
        for sample in samples {
            grouped[sample.metric, default: []].append(sample)
        }

        var output: [TrendMetric: [TrendBucket]] = [:]
        for metric in TrendMetric.allCases {
            guard var metricSamples = grouped[metric], !metricSamples.isEmpty else {
                continue
            }
            metricSamples.sort { $0.timestamp < $1.timestamp }
            metricSamples = filterSamples(metricSamples, metric: metric, from: start, to: end, stepsMode: stepsMode)
            guard !metricSamples.isEmpty else { continue }

            if metric == .spo2 {
                metricSamples = filterSpO2Outliers(metricSamples)
            }
            guard !metricSamples.isEmpty else { continue }

            let useRaw = span <= 6 * 3600 && metricSamples.count <= targetPoints
            let interval = useRaw ? 0 : bucketInterval(for: span, targetPoints: targetPoints)
            let buckets = aggregateBuckets(
                metric: metric,
                samples: metricSamples,
                start: start,
                interval: interval,
                stepsMode: stepsMode
            )
            output[metric] = applySmoothing(metric: metric, buckets: buckets)
        }

        return output
    }

    private func filterSamples(
        _ samples: [RawSample],
        metric: TrendMetric,
        from start: Date,
        to end: Date,
        stepsMode: StepsAggregationMode
    ) -> [RawSample] {
        switch (metric, stepsMode) {
        case (.steps, .increments):
            return stepsAsIncrements(samples, from: start, to: end)
        default:
            return samples.filter { $0.timestamp >= start && $0.timestamp <= end }
        }
    }

    private func stepsAsIncrements(_ samples: [RawSample], from start: Date, to end: Date) -> [RawSample] {
        guard !samples.isEmpty else { return [] }

        let baseline = samples.last(where: { $0.timestamp < start })
        let inRange = samples.filter { $0.timestamp >= start && $0.timestamp <= end }
        guard !inRange.isEmpty else { return [] }

        var output: [RawSample] = []
        output.reserveCapacity(inRange.count)

        var previousValue = baseline?.value
        for sample in inRange {
            let delta: Double
            if let previousValue {
                delta = sample.value >= previousValue ? sample.value - previousValue : sample.value
            } else {
                delta = 0
            }

            output.append(
                RawSample(
                    timestamp: sample.timestamp,
                    metric: .steps,
                    value: max(delta, 0)
                )
            )
            previousValue = sample.value
        }

        return output
    }

    func ema(values: [Double], alpha: Double) -> [Double] {
        guard !values.isEmpty else { return [] }
        var result: [Double] = []
        result.reserveCapacity(values.count)
        var previous = values[0]
        result.append(previous)
        for value in values.dropFirst() {
            let smoothed = alpha * value + (1 - alpha) * previous
            result.append(smoothed)
            previous = smoothed
        }
        return result
    }

    func ema(values: [Double], window: Int) -> [Double] {
        let length = max(window, 1)
        let alpha = 2.0 / Double(length + 1)
        return ema(values: values, alpha: alpha)
    }

    func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) / 2
        }
        return sorted[mid]
    }

    private func filterSpO2Outliers(_ samples: [RawSample]) -> [RawSample] {
        var filtered: [RawSample] = []
        filtered.reserveCapacity(samples.count)
        var lastValid: RawSample?

        for sample in samples {
            let value = sample.value
            if value < 85 || value > 100 { continue }

            if let last = lastValid {
                let delta = sample.timestamp.timeIntervalSince(last.timestamp)
                if delta <= 120 && abs(value - last.value) > 5 {
                    continue
                }
            }

            filtered.append(sample)
            lastValid = sample
        }

        return filtered
    }

    private struct BucketAccumulator {
        var values: [Double] = []
        var sum: Double = 0
        var min: Double = .infinity
        var max: Double = -.infinity
        var lastTimestamp: Date?
        var lastValue: Double?
        var count: Int = 0
    }

    private func aggregateBuckets(
        metric: TrendMetric,
        samples: [RawSample],
        start: Date,
        interval: TimeInterval,
        stepsMode: StepsAggregationMode
    ) -> [TrendBucket] {
        if interval == 0 {
            return samples.map { TrendBucket(timestamp: $0.timestamp, mean: $0.value, min: $0.value, max: $0.value) }
        }

        var buckets: [Int: BucketAccumulator] = [:]
        buckets.reserveCapacity(256)

        for sample in samples {
            let index = Int(sample.timestamp.timeIntervalSince(start) / interval)
            var bucket = buckets[index, default: BucketAccumulator()]

            if metric == .steps {
                switch stepsMode {
                case .increments:
                    bucket.sum += sample.value
                    bucket.count += 1
                    bucket.min = min(bucket.min, sample.value)
                    bucket.max = max(bucket.max, sample.value)
                case .cumulative:
                    if bucket.lastTimestamp == nil || sample.timestamp >= (bucket.lastTimestamp ?? sample.timestamp) {
                        bucket.lastTimestamp = sample.timestamp
                        bucket.lastValue = sample.value
                    }
                }
            } else {
                bucket.values.append(sample.value)
                bucket.sum += sample.value
                bucket.count += 1
                bucket.min = min(bucket.min, sample.value)
                bucket.max = max(bucket.max, sample.value)
            }

            buckets[index] = bucket
        }

        let sortedKeys = buckets.keys.sorted()
        var output: [TrendBucket] = []
        output.reserveCapacity(sortedKeys.count)

        for key in sortedKeys {
            guard let bucket = buckets[key] else { continue }
            let timestamp = start.addingTimeInterval(TimeInterval(key) * interval)

            if metric == .steps {
                switch stepsMode {
                case .increments:
                    let value = bucket.sum
                    output.append(TrendBucket(timestamp: timestamp, mean: value, min: bucket.min.isFinite ? bucket.min : value, max: bucket.max.isFinite ? bucket.max : value))
                case .cumulative:
                    let value = bucket.lastValue ?? 0
                    output.append(TrendBucket(timestamp: timestamp, mean: value, min: value, max: value))
                }
            } else {
                let count = max(bucket.count, 1)
                let avg = bucket.sum / Double(count)
                let mean: Double
                switch metric {
                case .heartRate, .spo2:
                    mean = median(bucket.values)
                case .skinTemp:
                    mean = avg
                case .steps:
                    mean = avg
                }
                output.append(TrendBucket(
                    timestamp: timestamp,
                    mean: mean,
                    min: bucket.min.isFinite ? bucket.min : mean,
                    max: bucket.max.isFinite ? bucket.max : mean
                ))
            }
        }

        return output
    }

    private func applySmoothing(metric: TrendMetric, buckets: [TrendBucket]) -> [TrendBucket] {
        guard !buckets.isEmpty else { return [] }
        switch metric {
        case .heartRate:
            return smoothBuckets(buckets, window: 5)
        case .skinTemp:
            return smoothBuckets(buckets, window: 8)
        case .spo2:
            return smoothBuckets(buckets, window: 4)
        case .steps:
            return buckets
        }
    }

    private func smoothBuckets(_ buckets: [TrendBucket], window: Int) -> [TrendBucket] {
        let values = buckets.map { $0.mean }
        let smoothed = ema(values: values, window: window)
        return zip(buckets, smoothed).map { bucket, mean in
            TrendBucket(timestamp: bucket.timestamp, mean: mean, min: bucket.min, max: bucket.max)
        }
    }
}
