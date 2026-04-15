import XCTest
@testable import ReLife

final class TrendProcessorTests: XCTestCase {
    private let processor = TrendProcessor()

    func testBucketIntervalSnapping() {
        let span = 10 * 3600.0
        let interval = processor.bucketInterval(for: span, targetPoints: 200)
        XCTAssertEqual(interval, 300)

        let span2 = 3 * 24 * 3600.0
        let interval2 = processor.bucketInterval(for: span2, targetPoints: 200)
        XCTAssertEqual(interval2, 1800)

        let span3 = 15 * 24 * 3600.0
        let interval3 = processor.bucketInterval(for: span3, targetPoints: 200)
        XCTAssertEqual(interval3, 7200)
    }

    func testSpO2OutlierRemoval() {
        let start = Date()
        let samples: [RawSample] = [
            RawSample(timestamp: start, metric: .spo2, value: 95),
            RawSample(timestamp: start.addingTimeInterval(60), metric: .spo2, value: 94),
            RawSample(timestamp: start.addingTimeInterval(120), metric: .spo2, value: 100),
            RawSample(timestamp: start.addingTimeInterval(150), metric: .spo2, value: 93), // jump > 5 within 2 min -> drop
            RawSample(timestamp: start.addingTimeInterval(180), metric: .spo2, value: 82)  // out of range -> drop
        ]

        let result = processor.process(samples: samples, from: start, to: start.addingTimeInterval(3600), targetPoints: 200)
        let buckets = result[.spo2] ?? []
        XCTAssertEqual(buckets.count, 3)
    }

    func testStepsAggregationModes() {
        let start = Date()
        let samples: [RawSample] = [
            RawSample(timestamp: start.addingTimeInterval(-60), metric: .steps, value: 5),
            RawSample(timestamp: start.addingTimeInterval(60), metric: .steps, value: 10),
            RawSample(timestamp: start.addingTimeInterval(600), metric: .steps, value: 20),
            RawSample(timestamp: start.addingTimeInterval(3700), metric: .steps, value: 30),
            RawSample(timestamp: start.addingTimeInterval(4300), metric: .steps, value: 40)
        ]

        let span = start.addingTimeInterval(7200)
        let cumulative = processor.process(samples: samples, from: start, to: span, targetPoints: 2, stepsMode: .cumulative)
        let cumulativeBuckets = cumulative[.steps] ?? []
        XCTAssertEqual(cumulativeBuckets.map { Int($0.mean) }, [20, 40])

        let increments = processor.process(samples: samples, from: start, to: span, targetPoints: 2, stepsMode: .increments)
        let incrementBuckets = increments[.steps] ?? []
        XCTAssertEqual(incrementBuckets.map { Int($0.mean) }, [15, 20])
    }

    func testPointCountDoesNotExceedTarget() {
        let start = Date()
        var samples: [RawSample] = []
        for i in 0..<2000 {
            let time = start.addingTimeInterval(Double(i) * 60)
            samples.append(RawSample(timestamp: time, metric: .heartRate, value: 60 + Double(i % 20)))
        }

        let end = start.addingTimeInterval(24 * 3600)
        let result = processor.process(samples: samples, from: start, to: end, targetPoints: 50)
        let buckets = result[.heartRate] ?? []
        XCTAssertLessThanOrEqual(buckets.count, 50)
    }
}
