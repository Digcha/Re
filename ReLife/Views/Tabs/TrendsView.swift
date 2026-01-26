import SwiftUI
import Charts

// Dynamischer Trends-Tab mit einblendbaren Metriken und Zeitraum-Filter
struct TrendsView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var sampleStore: SampleStore
    @State private var showShare = false
    @State private var csvText: String = ""

    @State private var showHR = true
    @State private var showSpO2 = true
    @State private var showSkinTemp = true
    @State private var showSteps = false
    @State private var showRangeBand = true
    @State private var displayMode: TrendDisplayMode = .separate
    @State private var stepsMode: TrendProcessor.StepsAggregationMode = .cumulative

    @State private var filterStart = Date()
    @State private var filterEnd = Date()
    @State private var didInitRange = false
    private let targetPoints = 200
    private let trendProcessor = TrendProcessor()

    private let dateRangeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        return df
    }()

    private var availableRange: (start: Date, end: Date)? {
        guard let minDate = app.samples.min(by: { $0.timestamp < $1.timestamp })?.timestamp,
              let maxDate = app.samples.max(by: { $0.timestamp < $1.timestamp })?.timestamp else {
            return nil
        }
        return (minDate, maxDate)
    }

    private var rawFilteredSamples: [Sample] {
        guard !app.samples.isEmpty else { return [] }
        let start = min(filterStart, filterEnd)
        let end = max(filterStart, filterEnd)
        return app.samples.filter { $0.timestamp >= start && $0.timestamp <= end }
    }

    private var processedBuckets: [TrendMetric: [TrendBucket]] {
        let start = min(filterStart, filterEnd)
        let end = max(filterStart, filterEnd)
        let rawSamples = rawSamplesForProcessing(samples: rawFilteredSamples)
        return trendProcessor.process(samples: rawSamples, from: start, to: end, targetPoints: targetPoints, stepsMode: stepsMode)
    }

    private var activeMetrics: [MetricType] {
        var metrics: [MetricType] = []
        if showHR { metrics.append(.hr) }
        if showSpO2 { metrics.append(.spo2) }
        if showSkinTemp { metrics.append(.skinTemp) }
        if showSteps { metrics.append(.steps) }
        return metrics
    }

    var body: some View {
        Group {
            if sampleStore.isLoading {
                TrendsPlaceholderView(title: "Lade Verlauf", subtitle: "Synchronisiere gespeicherte Samples …")
            } else if app.samples.isEmpty {
                TrendsPlaceholderView(title: "Noch keine Daten", subtitle: "Sobald dein ReLife M1 sendet, erscheinen hier Trends.")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        header

                        filterCard

                        if activeMetrics.isEmpty {
                            emptySelectionCard
                        } else {
                            dynamicChartCard
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .sheet(isPresented: $showShare) {
                    ActivityView(activityItems: [csvText])
                }
                .onAppear {
                    syncRangeIfNeeded()
                }
                .onChange(of: app.samples.count, initial: false) { _, _ in
                    syncRangeIfNeeded()
                }
                .onChange(of: filterStart, initial: false) { _, newValue in
                    if newValue > filterEnd { filterEnd = newValue }
                }
                .onChange(of: filterEnd, initial: false) { _, newValue in
                    if newValue < filterStart { filterStart = newValue }
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Trends")
                    .font(.largeTitle.bold())
                Text(availableRangeText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: { exportCSV() }) {
                Label("CSV exportieren", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.bordered)
        }
    }

    private var filterCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sensorwerte ein-/ausblenden")
                .font(.headline)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 10)], spacing: 10) {
                MetricToggleChip(title: "Puls", color: .rlPrimary, isOn: $showHR)
                MetricToggleChip(title: "SpO₂", color: .rlSecondary, isOn: $showSpO2)
                MetricToggleChip(title: "Hauttemp.", color: .orange, isOn: $showSkinTemp)
                MetricToggleChip(title: "Schritte", color: .blue, isOn: $showSteps)
            }

            Divider().opacity(0.2)

            Text("Anzeige & Glättung")
                .font(.headline)

            HStack(spacing: 10) {
                Picker("Ansicht", selection: $displayMode) {
                    Text("Separat").tag(TrendDisplayMode.separate)
                    Text("Overlay").tag(TrendDisplayMode.overlayNormalized)
                }
                .pickerStyle(.segmented)
            }

            Toggle("Min/Max Band", isOn: $showRangeBand)

            Picker("Schritte", selection: $stepsMode) {
                Text("Kumulativ").tag(TrendProcessor.StepsAggregationMode.cumulative)
                Text("Pro Intervall").tag(TrendProcessor.StepsAggregationMode.increments)
            }
            .pickerStyle(.segmented)

            Divider().opacity(0.2)

            Text("Zeitraum filtern")
                .font(.headline)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 12)], spacing: 12) {
                DateFilterBox(
                    title: "Von",
                    selection: $filterStart,
                    range: availableDateRange
                )
                DateFilterBox(
                    title: "Bis",
                    selection: $filterEnd,
                    range: availableDateRange
                )
            }

            HStack {
                Label("\(rawFilteredSamples.count) Rohsamples", systemImage: "waveform.path.ecg")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(filteredRangeText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Label("\(bucketedCountText)", systemImage: "chart.xyaxis.line")
                    .font(.caption.weight(.semibold))
                Spacer()
            }
        }
        .padding(18)
        .background(Color.rlCardBG.opacity(0.9))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 6)
    }

    private var dynamicChartCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Dynamischer Verlauf")
                .font(.title3.bold())
            Text("Mehrere Metriken gleichzeitig – per Klickbox ein-/ausblenden.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if displayMode == .separate {
                VStack(spacing: 16) {
                    ForEach(activeMetrics, id: \.self) { metric in
                        if let buckets = processedBuckets[metric.toTrendMetric], !buckets.isEmpty {
                            metricChart(metric: metric, buckets: buckets)
                        }
                    }
                }
            } else {
                overlayChart
            }
        }
        .padding(20)
        .background(glassBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 28, y: 12)
    }

    private var emptySelectionCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Wähle mindestens eine Metrik.")
                .font(.headline)
            Text("Nutze die Klickboxen oben, um Werte einzublenden.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ChartContentBuilder
    private func metricLine(metric: MetricType, buckets: [TrendBucket]) -> some ChartContent {
        ForEach(buckets) { bucket in
            LineMark(
                x: .value("Zeit", bucket.timestamp),
                y: .value(metric.rawValue, displayValue(metric: metric, bucket: bucket))
            )
            .interpolationMethod(.catmullRom)
            .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
            .foregroundStyle(metricColor(metric))
        }
    }

    @ChartContentBuilder
    private func metricBand(metric: MetricType, buckets: [TrendBucket]) -> some ChartContent {
        if showRangeBand && !(metric == .steps && stepsMode == .increments) {
            ForEach(buckets) { bucket in
                AreaMark(
                    x: .value("Zeit", bucket.timestamp),
                    yStart: .value("Min", displayValue(metric: metric, rawValue: bucket.min)),
                    yEnd: .value("Max", displayValue(metric: metric, rawValue: bucket.max))
                )
                .interpolationMethod(.catmullRom)
                .foregroundStyle(metricColor(metric).opacity(0.18))
            }
        }
    }

    @ChartContentBuilder
    private func stepsBars(metric: MetricType, buckets: [TrendBucket]) -> some ChartContent {
        if metric == .steps && stepsMode == .increments {
            ForEach(buckets) { bucket in
                BarMark(
                    x: .value("Zeit", bucket.timestamp),
                    y: .value(metric.rawValue, displayValue(metric: metric, bucket: bucket))
                )
                .foregroundStyle(metricColor(metric).opacity(0.7))
            }
        }
    }

    private func displayValue(metric: MetricType, bucket: TrendBucket) -> Double {
        displayValue(metric: metric, rawValue: bucket.mean)
    }

    private func displayValue(metric: MetricType, rawValue: Double) -> Double {
        switch metric {
        case .hr, .all:
            return rawValue
        case .spo2:
            return rawValue
        case .skinTemp:
            return app.temperatureUnit == .celsius ? rawValue : rawValue * 9/5 + 32
        case .steps:
            return rawValue
        }
    }

    private func normalizedValue(metric: MetricType, value: Double, buckets: [TrendBucket]) -> Double {
        let values = buckets.map { displayValue(metric: metric, bucket: $0) }
        guard let min = values.min(), let max = values.max(), max > min else {
            return 0.5
        }
        return (value - min) / (max - min)
    }

    private func metricColor(_ metric: MetricType) -> Color {
        switch metric {
        case .hr, .all:
            return .green
        case .spo2:
            return .blue
        case .skinTemp:
            return .orange
        case .steps:
            return .cyan
        }
    }

    private func metricChart(metric: MetricType, buckets: [TrendBucket]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(metric.rawValue)
                .font(.headline)
            Chart {
                if metric == .steps && stepsMode == .increments {
                    stepsBars(metric: metric, buckets: buckets)
                } else {
                    metricBand(metric: metric, buckets: buckets)
                    metricLine(metric: metric, buckets: buckets)
                }
            }
            .frame(height: 220)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine().foregroundStyle(Color.white.opacity(0.06))
                    AxisTick().foregroundStyle(Color.white.opacity(0.15))
                    AxisValueLabel().foregroundStyle(.secondary)
                }
            }
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine().foregroundStyle(Color.white.opacity(0.04))
                    AxisTick().foregroundStyle(Color.white.opacity(0.15))
                    AxisValueLabel().foregroundStyle(.secondary)
                }
            }
            .chartPlotStyle { plotArea in
                plotArea
                    .background(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(plotGradient)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
        }
    }

    private var overlayChart: some View {
        Chart {
            if showHR, let buckets = processedBuckets[TrendMetric.heartRate], !buckets.isEmpty {
                overlaySeries(metric: .hr, buckets: buckets)
            }
            if showSpO2, let buckets = processedBuckets[TrendMetric.spo2], !buckets.isEmpty {
                overlaySeries(metric: .spo2, buckets: buckets)
            }
            if showSkinTemp, let buckets = processedBuckets[TrendMetric.skinTemp], !buckets.isEmpty {
                overlaySeries(metric: .skinTemp, buckets: buckets)
            }
            if showSteps, let buckets = processedBuckets[TrendMetric.steps], !buckets.isEmpty {
                overlaySeries(metric: .steps, buckets: buckets)
            }
        }
        .frame(height: 260)
        .chartYScale(domain: 0...1)
        .chartForegroundStyleScale([
            MetricType.hr.rawValue: Color.green,
            MetricType.spo2.rawValue: Color.blue,
            MetricType.skinTemp.rawValue: Color.orange,
            MetricType.steps.rawValue: Color.cyan
        ])
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisGridLine().foregroundStyle(Color.white.opacity(0.06))
                AxisTick().foregroundStyle(Color.white.opacity(0.15))
                AxisValueLabel().foregroundStyle(.secondary)
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic()) { _ in
                AxisGridLine().foregroundStyle(Color.white.opacity(0.04))
            }
        }
        .chartPlotStyle { plotArea in
            plotArea
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(plotGradient)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .clipped()
    }

    @ChartContentBuilder
    private func overlaySeries(metric: MetricType, buckets: [TrendBucket]) -> some ChartContent {
        if metric == .steps && stepsMode == .increments {
            ForEach(buckets) { bucket in
                let value = displayValue(metric: metric, bucket: bucket)
                BarMark(
                    x: .value("Zeit", bucket.timestamp),
                    y: .value(metric.rawValue, normalizedValue(metric: metric, value: value, buckets: buckets))
                )
                .foregroundStyle(by: .value("Metrik", metric.rawValue))
                .opacity(0.7)
            }
        } else {
            ForEach(buckets) { bucket in
                let value = displayValue(metric: metric, bucket: bucket)
                LineMark(
                    x: .value("Zeit", bucket.timestamp),
                    y: .value(metric.rawValue, normalizedValue(metric: metric, value: value, buckets: buckets))
                )
                .interpolationMethod(.catmullRom)
                .lineStyle(StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                .foregroundStyle(by: .value("Metrik", metric.rawValue))
            }
        }
    }

    private var availableRangeText: String {
        guard let range = availableRange else { return "Zeitraum wird geladen" }
        return "Verfügbar: \(dateRangeFormatter.string(from: range.start)) – \(dateRangeFormatter.string(from: range.end))"
    }

    private var filteredRangeText: String {
        let start = min(filterStart, filterEnd)
        let end = max(filterStart, filterEnd)
        return "\(dateRangeFormatter.string(from: start)) → \(dateRangeFormatter.string(from: end))"
    }

    private var availableDateRange: ClosedRange<Date> {
        if let range = availableRange {
            return range.start...range.end
        }
        return Date.distantPast...Date.distantFuture
    }

    private var glassBackground: some View {
        RoundedRectangle(cornerRadius: 28, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.85),
                        Color.rlPrimary.opacity(0.2),
                        Color.black.opacity(0.92)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(.ultraThinMaterial.opacity(0.45))
            )
    }

    private var plotGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color.white.opacity(0.02),
                Color.rlPrimary.opacity(0.08),
                Color.black.opacity(0.2)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private func syncRangeIfNeeded() {
        guard let range = availableRange else { return }
        if !didInitRange {
            filterStart = range.start
            filterEnd = range.end
            didInitRange = true
            return
        }
        if filterStart < range.start { filterStart = range.start }
        if filterEnd > range.end { filterEnd = range.end }
    }

    private var bucketedCountText: String {
        let counts = processedBuckets.map { "\($0.key.displayName): \($0.value.count)" }
        if counts.isEmpty { return "0 Buckets" }
        return counts.joined(separator: " · ")
    }

    private func rawSamplesForProcessing(samples: [Sample]) -> [RawSample] {
        var output: [RawSample] = []
        output.reserveCapacity(samples.count * 4)
        for sample in samples {
            output.append(RawSample(timestamp: sample.timestamp, metric: .heartRate, value: Double(sample.hr)))
            output.append(RawSample(timestamp: sample.timestamp, metric: .spo2, value: Double(sample.spo2)))
            output.append(RawSample(timestamp: sample.timestamp, metric: .skinTemp, value: sample.skinTempC))
            output.append(RawSample(timestamp: sample.timestamp, metric: .steps, value: Double(sample.steps)))
        }
        return output
    }

    // Baut eine einfache CSV-Tabelle über alle Messwerte
    private func exportCSV() {
        var out = "timestamp,hr,spo2,skinTempC,steps\n"
        let df = ISO8601DateFormatter()
        for s in app.samples {
            out += "\(df.string(from: s.timestamp)),\(s.hr),\(s.spo2),\(String(format: "%.2f", s.skinTempC)),\(s.steps)\n"
        }
        csvText = out
        showShare = true
    }
}

private enum TrendDisplayMode: String, CaseIterable, Identifiable {
    case separate
    case overlayNormalized

    var id: String { rawValue }
}

private extension MetricType {
    var toTrendMetric: TrendMetric {
        switch self {
        case .hr, .all:
            return .heartRate
        case .spo2:
            return .spo2
        case .skinTemp:
            return .skinTemp
        case .steps:
            return .steps
        }
    }
}

private extension TrendMetric {
    var displayName: String {
        switch self {
        case .heartRate:
            return "Puls"
        case .spo2:
            return "SpO₂"
        case .skinTemp:
            return "Hauttemp."
        case .steps:
            return "Schritte"
        }
    }
}

private struct TrendsPlaceholderView: View {
    var title: String
    var subtitle: String

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
                .progressViewStyle(.circular)
            Text(title)
                .font(.title3.bold())
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

private struct MetricToggleChip: View {
    let title: String
    let color: Color
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(color.opacity(isOn ? 0.9 : 0.2))
                    .frame(width: 10, height: 10)
                Text(title)
                    .font(.subheadline.weight(.semibold))
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isOn ? color.opacity(0.18) : Color.white.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(color.opacity(isOn ? 0.5 : 0.15), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct DateFilterBox: View {
    let title: String
    @Binding var selection: Date
    let range: ClosedRange<Date>

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            DatePicker("", selection: $selection, in: range, displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.compact)
                .labelsHidden()
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
