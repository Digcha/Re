import Foundation
import SwiftUI
import Charts

struct TrendsView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var sampleStore: SampleStore

    @State private var exportDocument: TrendExportDocument?
    @State private var exportErrorMessage: String?

    @State private var showHR = true
    @State private var showSpO2 = true
    @State private var showSkinTemp = true
    @State private var showSteps = false
    @State private var showRangeBand = true
    @State private var displayMode: TrendDisplayMode = .details
    @State private var selectedCompareDate: Date?

    @State private var filterStart = Date()
    @State private var filterEnd = Date()
    @State private var didInitRange = false

    private let targetPoints = 200
    private let trendProcessor = TrendProcessor()

    private let dateRangeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private let compareTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private let exportDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM.yyyy"
        return formatter
    }()

    private let exportTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private let fileNameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        return formatter
    }()

    private var availableRange: (start: Date, end: Date)? {
        guard let minDate = app.samples.min(by: { $0.timestamp < $1.timestamp })?.timestamp,
              let maxDate = app.samples.max(by: { $0.timestamp < $1.timestamp })?.timestamp else {
            return nil
        }
        return (minDate, maxDate)
    }

    private var selectedStart: Date {
        min(filterStart, filterEnd)
    }

    private var selectedEnd: Date {
        max(filterStart, filterEnd)
    }

    private var rawFilteredSamples: [Sample] {
        guard !app.samples.isEmpty else { return [] }
        return app.samples.filter { $0.timestamp >= selectedStart && $0.timestamp <= selectedEnd }
    }

    private var rawAllSamples: [RawSample] {
        rawSamplesForProcessing(samples: app.samples)
    }

    private var detailBuckets: [TrendMetric: [TrendBucket]] {
        trendProcessor.process(
            samples: rawAllSamples,
            from: selectedStart,
            to: selectedEnd,
            targetPoints: targetPoints,
            stepsMode: .cumulative
        )
    }

    private var compareBuckets: [TrendMetric: [TrendBucket]] {
        trendProcessor.process(
            samples: rawAllSamples,
            from: selectedStart,
            to: selectedEnd,
            targetPoints: targetPoints,
            stepsMode: .increments
        )
    }

    private var activeMetrics: [MetricType] {
        var metrics: [MetricType] = []
        if showHR { metrics.append(.hr) }
        if showSpO2 { metrics.append(.spo2) }
        if showSkinTemp { metrics.append(.skinTemp) }
        if showSteps { metrics.append(.steps) }
        return metrics
    }

    private var selectedQuickRange: TrendQuickRange? {
        guard let range = availableRange else { return nil }
        let endMatches = abs(selectedEnd.timeIntervalSince(range.end)) < 60
        let total = selectedEnd.timeIntervalSince(selectedStart)

        if abs(selectedStart.timeIntervalSince(range.start)) < 60 && endMatches {
            return .all
        }

        for preset in TrendQuickRange.presets {
            guard let duration = preset.duration else { continue }
            let expectedStart = max(range.start, range.end.addingTimeInterval(-duration))
            if abs(selectedStart.timeIntervalSince(expectedStart)) < 60 && endMatches && abs(total - range.end.timeIntervalSince(expectedStart)) < 60 {
                return preset
            }
        }

        return nil
    }

    private var compareSelectionSnapshot: TrendSelectionSnapshot? {
        let metrics = activeMetrics
        let selectionDate = resolvedCompareSelectionDate(for: metrics)
        guard let selectionDate else { return nil }

        let items = metrics.compactMap { metric -> TrendSelectionValue? in
            guard let buckets = compareBuckets[metric.toTrendMetric],
                  let bucket = nearestBucket(to: selectionDate, in: buckets) else {
                return nil
            }

            return TrendSelectionValue(
                metric: metric,
                color: metricColor(metric),
                valueText: formattedMetricValue(metric: metric, value: displayValue(metric: metric, bucket: bucket)),
                detailText: metric == .steps ? "Aktivität pro Intervall" : rangeCaption(for: metric, buckets: buckets)
            )
        }

        guard !items.isEmpty else { return nil }
        return TrendSelectionSnapshot(timestamp: selectionDate, items: items)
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
                        controlCard

                        if activeMetrics.isEmpty {
                            emptySelectionCard
                        } else if displayMode == .details {
                            detailsSection
                        } else if displayMode == .compare {
                            compareSection
                        } else {
                            overlaySection
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .sheet(item: $exportDocument) { document in
                    ActivityView(activityItems: [document.url])
                }
                .alert(
                    "Export fehlgeschlagen",
                    isPresented: Binding(
                        get: { exportErrorMessage != nil },
                        set: { isPresented in
                            if !isPresented {
                                exportErrorMessage = nil
                            }
                        }
                    )
                ) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(exportErrorMessage ?? "Die Datei konnte nicht erstellt werden.")
                }
                .onAppear {
                    syncRangeIfNeeded()
                }
                .onChange(of: app.samples.count, initial: false) { _, _ in
                    syncRangeIfNeeded()
                    selectedCompareDate = nil
                }
                .onChange(of: filterStart, initial: false) { _, newValue in
                    if newValue > filterEnd { filterEnd = newValue }
                    selectedCompareDate = nil
                }
                .onChange(of: filterEnd, initial: false) { _, newValue in
                    if newValue < filterStart { filterStart = newValue }
                    selectedCompareDate = nil
                }
                .onChange(of: displayMode, initial: false) { _, _ in
                    selectedCompareDate = nil
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Trends")
                        .font(.largeTitle.bold())
                    Text(availableRangeText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Der gewählte Zeitraum bleibt immer die Basis für Analyse und Export.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 12)

                Button(action: exportCSV) {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .disabled(rawFilteredSamples.isEmpty)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    TrendFactChip(icon: "calendar.badge.clock", title: "Zeitraum", value: selectedRangeDurationText)
                    TrendFactChip(icon: "waveform.path.ecg", title: "Rohdaten", value: "\(rawFilteredSamples.count)")
                    TrendFactChip(icon: "chart.xyaxis.line", title: "Trendpunkte", value: "\(currentBucketCount)")
                    TrendFactChip(icon: "sensor.tag.radiowaves.forward", title: "Aktiv", value: "\(activeMetrics.count) Sensoren")
                }
            }
        }
    }

    private var controlCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Zeitraum")
                    .font(.headline)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(TrendQuickRange.allCases) { preset in
                            Button {
                                applyQuickRange(preset)
                            } label: {
                                Text(preset.label)
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.vertical, 8)
                                    .padding(.horizontal, 12)
                                    .background(
                                        Capsule()
                                            .fill(selectedQuickRange == preset ? Color.rlPrimary.opacity(0.2) : Color.white.opacity(0.04))
                                    )
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(selectedQuickRange == preset ? Color.rlPrimary.opacity(0.55) : Color.white.opacity(0.12), lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 12)], spacing: 12) {
                    DateFilterBox(title: "Von", selection: $filterStart, range: availableDateRange)
                    DateFilterBox(title: "Bis", selection: $filterEnd, range: availableDateRange)
                }

                Text(filteredRangeText)
                    .font(.subheadline.weight(.semibold))
            }

            Divider().opacity(0.18)

            VStack(alignment: .leading, spacing: 12) {
                Text("Ansicht")
                    .font(.headline)

                Picker("Ansicht", selection: $displayMode) {
                    Text("Details").tag(TrendDisplayMode.details)
                    Text("Vergleich").tag(TrendDisplayMode.compare)
                    Text("Overlay").tag(TrendDisplayMode.overlay)
                }
                .pickerStyle(.segmented)

                Text(displayMode.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider().opacity(0.18)

            VStack(alignment: .leading, spacing: 12) {
                Text("Sensoren")
                    .font(.headline)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 10)], spacing: 10) {
                    MetricToggleChip(title: "Puls", color: .rlPrimary, isOn: $showHR)
                    MetricToggleChip(title: "SpO₂", color: .rlSecondary, isOn: $showSpO2)
                    MetricToggleChip(title: "Hauttemp.", color: .orange, isOn: $showSkinTemp)
                    MetricToggleChip(title: "Schritte", color: .blue, isOn: $showSteps)
                }
            }

            if displayMode == .details {
                Divider().opacity(0.18)

                Toggle("Min/Max-Band in Detailansicht", isOn: $showRangeBand)
            }
        }
        .padding(18)
        .background(Color.rlCardBG.opacity(0.9))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 6)
    }

    private var detailsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Details")
                .font(.title3.bold())
            Text("Jede Metrik behält ihre eigene Skala. Min/Max bleiben sichtbar und die Kurven werden nicht künstlich auf einen gemeinsamen Bereich gezwungen.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            ForEach(activeMetrics, id: \.self) { metric in
                if let buckets = detailBuckets[metric.toTrendMetric], !buckets.isEmpty {
                    detailChart(metric: metric, buckets: buckets)
                }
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

    private var compareSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Vergleich")
                .font(.title3.bold())
            Text("Gemeinsame Zeitachse, getrennte Skalen. So bleiben Muster sichtbar, ohne unterschiedliche Einheiten irreführend übereinander zu stapeln.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            compareSelectionCard

            VStack(spacing: 14) {
                let metrics = activeMetrics
                ForEach(Array(metrics.enumerated()), id: \.element) { index, metric in
                    if let buckets = compareBuckets[metric.toTrendMetric], !buckets.isEmpty {
                        compareLane(metric: metric, buckets: buckets, showsXAxis: index == metrics.count - 1)
                    }
                }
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

    private var overlaySection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Overlay")
                .font(.title3.bold())
            Text("Relativer Vergleich auf einer gemeinsamen Fläche. Alle aktiven Linien starten bei einem Index von 100, damit Bewegungen über die Zeit sichtbar bleiben, ohne das alte 0…1-Overlay zurückzubringen.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            compareSelectionCard

            overlayChart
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

    private var compareSelectionCard: some View {
        Group {
            if let snapshot = compareSelectionSnapshot {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label(compareTimeFormatter.string(from: snapshot.timestamp), systemImage: "cursorarrow.motionlines.click")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Button("Auswahl lösen") {
                            selectedCompareDate = nil
                        }
                        .font(.caption.weight(.semibold))
                    }

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                        ForEach(snapshot.items) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(item.color)
                                        .frame(width: 8, height: 8)
                                    Text(item.metric.rawValue)
                                        .font(.caption.weight(.semibold))
                                }
                                Text(item.valueText)
                                    .font(.headline)
                                Text(item.detailText)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color.white.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "hand.draw")
                        .font(.title3)
                        .foregroundStyle(Color.rlPrimary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Synchrone Auswahl")
                            .font(.subheadline.weight(.semibold))
                        Text(selectionHelpText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color.white.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
    }

    private func detailChart(metric: MetricType, buckets: [TrendBucket]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(metricColor(metric))
                            .frame(width: 10, height: 10)
                        Text(metric.rawValue)
                            .font(.headline)
                    }
                    Text(metricDescription(metric))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 8) {
                    MetricMiniStat(label: "Min", value: formattedMetricValue(metric: metric, value: displayedMin(metric: metric, buckets: buckets)))
                    MetricMiniStat(label: "Aktuell", value: formattedMetricValue(metric: metric, value: displayValue(metric: metric, bucket: buckets.last ?? buckets[0])))
                    MetricMiniStat(label: "Max", value: formattedMetricValue(metric: metric, value: displayedMax(metric: metric, buckets: buckets)))
                }
            }

            Chart {
                if showRangeBand && metric != .steps {
                    ForEach(buckets) { bucket in
                        AreaMark(
                            x: .value("Zeit", bucket.timestamp),
                            yStart: .value("Min", displayValue(metric: metric, rawValue: bucket.min)),
                            yEnd: .value("Max", displayValue(metric: metric, rawValue: bucket.max))
                        )
                        .interpolationMethod(.linear)
                        .foregroundStyle(metricColor(metric).opacity(0.14))
                    }
                }

                if metric == .steps {
                    ForEach(buckets) { bucket in
                        LineMark(
                            x: .value("Zeit", bucket.timestamp),
                            y: .value(metric.rawValue, displayValue(metric: metric, bucket: bucket))
                        )
                        .interpolationMethod(.linear)
                        .lineStyle(StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(metricColor(metric))
                    }
                } else {
                    ForEach(buckets) { bucket in
                        LineMark(
                            x: .value("Zeit", bucket.timestamp),
                            y: .value(metric.rawValue, displayValue(metric: metric, bucket: bucket))
                        )
                        .interpolationMethod(.linear)
                        .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(metricColor(metric))
                    }
                }
            }
            .frame(height: 220)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine().foregroundStyle(Color.white.opacity(0.05))
                    AxisTick().foregroundStyle(Color.white.opacity(0.16))
                    AxisValueLabel().foregroundStyle(.secondary)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine().foregroundStyle(Color.white.opacity(0.04))
                    AxisTick().foregroundStyle(Color.white.opacity(0.16))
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
        .padding(16)
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(metricColor(metric).opacity(0.12), lineWidth: 1)
        )
    }

    private func compareLane(metric: MetricType, buckets: [TrendBucket], showsXAxis: Bool) -> some View {
        let selectedDate = resolvedCompareSelectionDate(for: [metric])
        let selectedBucket = nearestBucket(to: selectedDate, in: buckets)
        let currentBucket = selectedBucket ?? buckets.last

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(metricColor(metric))
                            .frame(width: 10, height: 10)
                        Text(metric.rawValue)
                            .font(.headline)
                    }
                    Text(rangeCaption(for: metric, buckets: buckets))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(currentBucket.map { formattedMetricValue(metric: metric, value: displayValue(metric: metric, bucket: $0)) } ?? "—")
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
            }

            Chart {
                if let selectedBucket {
                    RuleMark(x: .value("Auswahl", selectedBucket.timestamp))
                        .foregroundStyle(Color.white.opacity(0.2))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                }

                if metric == .steps {
                    ForEach(buckets) { bucket in
                        BarMark(
                            x: .value("Zeit", bucket.timestamp),
                            y: .value("Schritte", displayValue(metric: metric, bucket: bucket))
                        )
                        .foregroundStyle(metricColor(metric).opacity(selectedBucket?.id == bucket.id ? 0.95 : 0.55))
                    }
                } else {
                    ForEach(buckets) { bucket in
                        LineMark(
                            x: .value("Zeit", bucket.timestamp),
                            y: .value(metric.rawValue, displayValue(metric: metric, bucket: bucket))
                        )
                        .interpolationMethod(.linear)
                        .lineStyle(StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(metricColor(metric))
                    }

                    if let selectedBucket {
                        PointMark(
                            x: .value("Zeit", selectedBucket.timestamp),
                            y: .value(metric.rawValue, displayValue(metric: metric, bucket: selectedBucket))
                        )
                        .foregroundStyle(metricColor(metric))
                        .symbolSize(55)
                    }
                }
            }
            .frame(height: 110)
            .chartXSelection(value: $selectedCompareDate)
            .chartYScale(domain: compareDomain(metric: metric, buckets: buckets))
            .chartYAxis(.hidden)
            .chartXAxis {
                if showsXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                        AxisGridLine().foregroundStyle(Color.white.opacity(0.05))
                        AxisTick().foregroundStyle(Color.white.opacity(0.16))
                        AxisValueLabel().foregroundStyle(.secondary)
                    }
                }
            }
            .chartPlotStyle { plotArea in
                plotArea
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(compareLaneBackground(metric))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var overlayChart: some View {
        let series = overlaySeriesData
        let selectionDate = resolvedCompareSelectionDate(for: activeMetrics)

        return VStack(alignment: .leading, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(series) { item in
                        HStack(spacing: 8) {
                            Capsule()
                                .fill(item.color)
                                .frame(width: 16, height: 6)
                            Text(item.metric.rawValue)
                                .font(.caption.weight(.semibold))
                            Text("Basis 100")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                        .padding(.horizontal, 12)
                        .background(Color.white.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
            }

            Chart {
                RuleMark(y: .value("Basis", 100))
                    .foregroundStyle(Color.white.opacity(0.16))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 4]))

                if let selectionDate {
                    RuleMark(x: .value("Auswahl", selectionDate))
                        .foregroundStyle(Color.white.opacity(0.2))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                }

                ForEach(series) { item in
                    overlayMarks(for: item, selectionDate: selectionDate)
                }
            }
            .frame(height: 290)
            .chartXSelection(value: $selectedCompareDate)
            .chartYScale(domain: overlayDomain)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine().foregroundStyle(Color.white.opacity(0.05))
                    AxisTick().foregroundStyle(Color.white.opacity(0.16))
                    AxisValueLabel().foregroundStyle(.secondary)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 5)) { value in
                    AxisGridLine().foregroundStyle(Color.white.opacity(0.04))
                    AxisTick().foregroundStyle(Color.white.opacity(0.16))
                    AxisValueLabel {
                        if let number = value.as(Double.self) {
                            Text("\(Int(number.rounded()))")
                        }
                    }
                    .foregroundStyle(.secondary)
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

            Text("Overlay ist ein Zusatzmodus für Mustervergleich. Die Höhe zeigt hier ein relatives Startniveau, nicht direkt bpm, %, °C oder Schritte.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var emptySelectionCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Wähle mindestens eine Metrik.")
                .font(.headline)
            Text("Nutze die Sensor-Chips oben, um Werte einzublenden.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var availableRangeText: String {
        guard let range = availableRange else { return "Zeitraum wird geladen" }
        return "Verfügbar: \(dateRangeFormatter.string(from: range.start)) – \(dateRangeFormatter.string(from: range.end))"
    }

    private var filteredRangeText: String {
        "\(dateRangeFormatter.string(from: selectedStart)) → \(dateRangeFormatter.string(from: selectedEnd))"
    }

    private var availableDateRange: ClosedRange<Date> {
        if let range = availableRange {
            return range.start...range.end
        }
        return Date.distantPast...Date.distantFuture
    }

    private var selectedRangeDurationText: String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = selectedEnd.timeIntervalSince(selectedStart) >= 86_400 ? [.day, .hour] : [.hour, .minute]
        return formatter.string(from: selectedEnd.timeIntervalSince(selectedStart)) ?? "0m"
    }

    private var currentBucketCount: Int {
        let source = displayMode == .details ? detailBuckets : compareBuckets
        return source.values.reduce(0) { $0 + $1.count }
    }

    private var glassBackground: some View {
        RoundedRectangle(cornerRadius: 28, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.85),
                        Color.rlPrimary.opacity(0.18),
                        Color.black.opacity(0.92)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(.ultraThinMaterial.opacity(0.42))
            )
    }

    private var plotGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color.white.opacity(0.02),
                Color.rlPrimary.opacity(0.06),
                Color.black.opacity(0.2)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private func compareLaneBackground(_ metric: MetricType) -> LinearGradient {
        LinearGradient(
            colors: [
                metricColor(metric).opacity(0.08),
                Color.black.opacity(0.12)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private func metricDescription(_ metric: MetricType) -> String {
        switch metric {
        case .hr, .all:
            return "Eigene Skala für Puls inklusive Min/Max."
        case .spo2:
            return "Sättigungsverlauf ohne künstliche Normierung."
        case .skinTemp:
            return "Temperaturtrend im gewählten Intervall."
        case .steps:
            return "Kumulative Schrittentwicklung innerhalb des Zeitraums."
        }
    }

    private func displayedMin(metric: MetricType, buckets: [TrendBucket]) -> Double {
        buckets.map { displayValue(metric: metric, rawValue: $0.min) }.min() ?? 0
    }

    private func displayedMax(metric: MetricType, buckets: [TrendBucket]) -> Double {
        buckets.map { displayValue(metric: metric, rawValue: $0.max) }.max() ?? 0
    }

    private func compareDomain(metric: MetricType, buckets: [TrendBucket]) -> ClosedRange<Double> {
        let values = buckets.map { displayValue(metric: metric, bucket: $0) }
        guard let minValue = values.min(), let maxValue = values.max() else {
            return 0...1
        }

        if metric == .steps {
            let upper = max(maxValue * 1.15, 10)
            return 0...upper
        }

        if minValue == maxValue {
            let padding = max(abs(minValue) * 0.05, 1)
            return (minValue - padding)...(maxValue + padding)
        }

        let padding = (maxValue - minValue) * 0.12
        return (minValue - padding)...(maxValue + padding)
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
            return app.temperatureUnit == .celsius ? rawValue : rawValue * 9 / 5 + 32
        case .steps:
            return rawValue
        }
    }

    private func formattedMetricValue(metric: MetricType, value: Double) -> String {
        switch metric {
        case .hr, .all:
            return "\(Int(value.rounded())) bpm"
        case .spo2:
            return "\(Int(value.rounded())) %"
        case .skinTemp:
            return String(format: "%.1f %@", value, app.temperatureUnit.rawValue)
        case .steps:
            return "\(Int(value.rounded()).formatted())"
        }
    }

    private func rangeCaption(for metric: MetricType, buckets: [TrendBucket]) -> String {
        let minText = formattedMetricValue(metric: metric, value: displayedMin(metric: metric, buckets: buckets))
        let maxText = formattedMetricValue(metric: metric, value: displayedMax(metric: metric, buckets: buckets))
        return "Min \(minText) • Max \(maxText)"
    }

    private var selectionHelpText: String {
        switch displayMode {
        case .details:
            return "In der Detailansicht bleibt jede Metrik auf ihrer eigenen Skala."
        case .compare:
            return "Ziehe mit dem Finger über einen der Vergleichs-Charts. Alle aktiven Metriken springen dann auf denselben Zeitpunkt."
        case .overlay:
            return "Ziehe mit dem Finger über das Overlay. Alle aktiven Metriken werden am selben Zeitpunkt relativ zur Basis 100 angezeigt."
        }
    }

    private var overlaySeriesData: [TrendOverlaySeries] {
        activeMetrics.compactMap { metric in
            guard let buckets = compareBuckets[metric.toTrendMetric], !buckets.isEmpty else {
                return nil
            }

            return TrendOverlaySeries(
                metric: metric,
                color: metricColor(metric),
                points: overlayPoints(metric: metric, buckets: buckets)
            )
        }
    }

    private var overlayDomain: ClosedRange<Double> {
        let points: [Double] = overlaySeriesData.flatMap { series in
            series.points.map(\.indexValue)
        }

        guard !points.isEmpty else {
            return 80...120
        }

        let minValue = min(points.min() ?? 100, 100)
        let maxValue = max(points.max() ?? 100, 100)

        if minValue == maxValue {
            return (minValue - 10)...(maxValue + 10)
        }

        let padding = max((maxValue - minValue) * 0.08, 6)
        return (minValue - padding)...(maxValue + padding)
    }

    @ChartContentBuilder
    private func overlayMarks(for series: TrendOverlaySeries, selectionDate: Date?) -> some ChartContent {
        ForEach(series.points) { point in
            LineMark(
                x: .value("Zeit", point.timestamp),
                y: .value("Index", point.indexValue),
                series: .value("Metrik", series.metric.rawValue)
            )
            .interpolationMethod(.linear)
            .lineStyle(overlayLineStyle(for: series.metric))
            .foregroundStyle(series.color)
        }

        if let selectedPoint = nearestOverlayPoint(to: selectionDate, in: series.points) {
            PointMark(
                x: .value("Zeit", selectedPoint.timestamp),
                y: .value("Index", selectedPoint.indexValue)
            )
            .symbolSize(55)
            .foregroundStyle(series.color)
        }
    }

    private func overlayLineStyle(for metric: MetricType) -> StrokeStyle {
        StrokeStyle(
            lineWidth: metric == .steps ? 2.0 : 2.4,
            lineCap: .round,
            lineJoin: .round,
            dash: metric == .steps ? [7, 4] : []
        )
    }

    private func overlayPoints(metric: MetricType, buckets: [TrendBucket]) -> [TrendOverlayPoint] {
        guard !buckets.isEmpty else { return [] }

        let values = buckets.map { displayValue(metric: metric, bucket: $0) }
        let baseline = overlayBaseline(metric: metric, values: values)

        return zip(buckets, values).map { bucket, value in
            TrendOverlayPoint(
                timestamp: bucket.timestamp,
                indexValue: (value / baseline) * 100,
                rawValue: value
            )
        }
    }

    private func overlayBaseline(metric: MetricType, values: [Double]) -> Double {
        let candidates: [Double]
        if metric == .steps {
            candidates = values.filter { $0 > 0 }
        } else {
            candidates = values
        }

        let prefix = Array(candidates.prefix(3))
        let baseline = prefix.isEmpty
            ? (values.first ?? 1)
            : prefix.reduce(0, +) / Double(prefix.count)

        return abs(baseline) < 0.001 ? 1 : baseline
    }

    private func nearestOverlayPoint(to date: Date?, in points: [TrendOverlayPoint]) -> TrendOverlayPoint? {
        guard let date else { return nil }
        return points.min(by: { lhs, rhs in
            abs(lhs.timestamp.timeIntervalSince(date)) < abs(rhs.timestamp.timeIntervalSince(date))
        })
    }

    private func rawSamplesForProcessing(samples: [Sample]) -> [RawSample] {
        var output: [RawSample] = []
        output.reserveCapacity(samples.count * 4)
        for sample in samples {
            if let value = sample.heartRateValue {
                output.append(RawSample(timestamp: sample.timestamp, metric: .heartRate, value: Double(value)))
            }
            if let value = sample.spo2Value {
                output.append(RawSample(timestamp: sample.timestamp, metric: .spo2, value: Double(value)))
            }
            if let value = sample.skinTemperatureValue {
                output.append(RawSample(timestamp: sample.timestamp, metric: .skinTemp, value: value))
            }
            if let value = sample.stepsValue {
                output.append(RawSample(timestamp: sample.timestamp, metric: .steps, value: Double(value)))
            }
        }
        return output
    }

    private func nearestBucket(to date: Date?, in buckets: [TrendBucket]) -> TrendBucket? {
        guard let date else { return nil }
        return buckets.min(by: { lhs, rhs in
            abs(lhs.timestamp.timeIntervalSince(date)) < abs(rhs.timestamp.timeIntervalSince(date))
        })
    }

    private func resolvedCompareSelectionDate(for metrics: [MetricType]) -> Date? {
        if let selectedCompareDate {
            return selectedCompareDate
        }

        let source = metrics.compactMap { metric in
            compareBuckets[metric.toTrendMetric]?.last?.timestamp
        }
        return source.max()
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

    private func applyQuickRange(_ preset: TrendQuickRange) {
        guard let range = availableRange else { return }
        switch preset {
        case .all:
            filterStart = range.start
            filterEnd = range.end
        case .hours6, .hours24, .days7:
            let duration = preset.duration ?? 0
            filterEnd = range.end
            filterStart = max(range.start, range.end.addingTimeInterval(-duration))
        }
        selectedCompareDate = nil
    }

    private func exportCSV() {
        let samples = rawFilteredSamples.sorted { $0.timestamp < $1.timestamp }
        guard !samples.isEmpty else {
            exportErrorMessage = "Für den aktuell gewählten Zeitraum gibt es keine Daten."
            return
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let temperatureFormatter = NumberFormatter()
        temperatureFormatter.locale = Locale.current
        temperatureFormatter.minimumFractionDigits = 2
        temperatureFormatter.maximumFractionDigits = 2

        let lines: [String] = samples.map { sample in
            let battery = sample.batteryValue.map(String.init) ?? ""
            let temperature = sample.skinTemperatureValue.flatMap {
                temperatureFormatter.string(from: NSNumber(value: $0))
            } ?? ""
            return [
                csvCell(sample.recordID.map(String.init) ?? ""),
                csvCell(isoFormatter.string(from: sample.timestamp)),
                csvCell(exportDateFormatter.string(from: sample.timestamp)),
                csvCell(exportTimeFormatter.string(from: sample.timestamp)),
                csvCell(sample.heartRateValue.map(String.init) ?? ""),
                csvCell(sample.spo2Value.map(String.init) ?? ""),
                csvCell(temperature),
                csvCell(sample.stepsValue.map(String.init) ?? ""),
                csvCell(battery)
            ].joined(separator: ";")
        }

        let fileName = "ReLife_Trendexport_\(fileNameFormatter.string(from: selectedStart))_bis_\(fileNameFormatter.string(from: selectedEnd)).csv"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)

        let header = [
            "sep=;",
            "Record-ID;Zeitstempel (ISO 8601);Datum;Uhrzeit;Puls (bpm);SpO₂ (%);Hauttemperatur (°C);Schritte gesamt;Batterie (%)"
        ]

        let content = "\u{FEFF}" + (header + lines).joined(separator: "\n")

        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            exportDocument = TrendExportDocument(url: url)
        } catch {
            exportErrorMessage = "Die Exportdatei konnte nicht gespeichert werden: \(error.localizedDescription)"
        }
    }

    private func csvCell(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(escaped)\""
    }
}

private struct TrendExportDocument: Identifiable {
    let id = UUID()
    let url: URL
}

private struct TrendSelectionSnapshot {
    let timestamp: Date
    let items: [TrendSelectionValue]
}

private struct TrendOverlayPoint: Identifiable {
    let timestamp: Date
    let indexValue: Double
    let rawValue: Double

    var id: Date { timestamp }
}

private struct TrendOverlaySeries: Identifiable {
    let metric: MetricType
    let color: Color
    let points: [TrendOverlayPoint]

    var id: MetricType { metric }
}

private struct TrendSelectionValue: Identifiable {
    let metric: MetricType
    let color: Color
    let valueText: String
    let detailText: String

    var id: MetricType { metric }
}

private enum TrendDisplayMode: String, CaseIterable, Identifiable {
    case details
    case compare
    case overlay

    var id: String { rawValue }

    var explanation: String {
        switch self {
        case .details:
            return "Präzise Einzelansicht mit klaren Einheiten, eigener Skala pro Metrik und sichtbarem Min/Max."
        case .compare:
            return "Synchronisierter Vergleich über gemeinsame Zeit. Jede Metrik bleibt in ihrer eigenen Spur, damit Höhen nicht falsch vergleichbar wirken."
        case .overlay:
            return "Relativer Overlay-Modus für Muster über die Zeit. Gut für Bewegungen und Phasen, nicht für direkte Absolutwerte."
        }
    }
}

private enum TrendQuickRange: String, CaseIterable, Identifiable {
    case hours6
    case hours24
    case days7
    case all

    static let presets: [TrendQuickRange] = [.hours6, .hours24, .days7]

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hours6:
            return "6h"
        case .hours24:
            return "24h"
        case .days7:
            return "7T"
        case .all:
            return "Alles"
        }
    }

    var duration: TimeInterval? {
        switch self {
        case .hours6:
            return 6 * 3600
        case .hours24:
            return 24 * 3600
        case .days7:
            return 7 * 24 * 3600
        case .all:
            return nil
        }
    }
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

private struct TrendFactChip: View {
    let icon: String
    let title: String
    let value: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.rlPrimary)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.subheadline.weight(.semibold))
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .background(Color.rlCardBG.opacity(0.8))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct MetricMiniStat: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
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
