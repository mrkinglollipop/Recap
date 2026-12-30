import SwiftUI
import Charts

/// The chart as one SwiftUI view (flow 4): the title, then a Swift Charts chart of the spec's type, series
/// by `foregroundStyle(by:)`. The x axis is categorical in spec order. Fixed 390 × 260 pt, light colour
/// scheme, opaque white background. A pie draws the first series only.
struct MadeChartView: View {
    static let size = CGSize(width: 390, height: 260)
    let title: String
    let spec: ChartSpec

    /// The x values in spec order, first appearance across the series.
    private var categories: [String] {
        var seen = Set<String>(), ordered: [String] = []
        for series in spec.series { for point in series.points where seen.insert(point.x).inserted { ordered.append(point.x) } }
        return ordered
    }
    private var labelledCategories: [String] {
        // Up to about eight labels fit across 390 pt; with more, every n-th one is labelled.
        let step = max(1, Int((Double(categories.count) / 8).rounded(.up)))
        return categories.enumerated().filter { $0.offset % step == 0 }.map(\.element)
    }
    private var xName: String { spec.xLabel.isEmpty ? "X" : spec.xLabel }
    private var yName: String { spec.yLabel.isEmpty ? "Y" : spec.yLabel }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.black).lineLimit(2)
            chart.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(12)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color.white)
        .environment(\.colorScheme, .light)
    }

    @ViewBuilder private var chart: some View {
        if spec.type == .pie {
            Chart {
                ForEach(Array((spec.series.first?.points ?? []).enumerated()), id: \.offset) { _, point in
                    SectorMark(angle: .value(yName, point.y)).foregroundStyle(by: .value(xName, point.x))
                }
            }
        } else {
            let axes = Chart {
                ForEach(Array(spec.series.enumerated()), id: \.offset) { _, series in
                    ForEach(Array(series.points.enumerated()), id: \.offset) { _, point in
                        mark(series: series.name, point: point)
                    }
                }
            }
            .chartXScale(domain: categories)
            .chartXAxis { AxisMarks(values: labelledCategories) }
            if spec.xLabel.isEmpty && spec.yLabel.isEmpty { axes }
            else if spec.yLabel.isEmpty { axes.chartXAxisLabel(spec.xLabel) }
            else if spec.xLabel.isEmpty { axes.chartYAxisLabel(spec.yLabel) }
            else { axes.chartXAxisLabel(spec.xLabel).chartYAxisLabel(spec.yLabel) }
        }
    }

    @ChartContentBuilder private func mark(series: String, point: ChartSpec.Point) -> some ChartContent {
        switch spec.type {
        case .bar, .pie:
            BarMark(x: .value(xName, point.x), y: .value(yName, point.y))
                .foregroundStyle(by: .value("Series", series)).position(by: .value("Series", series))
        case .line:
            LineMark(x: .value(xName, point.x), y: .value(yName, point.y), series: .value("Series", series))
                .foregroundStyle(by: .value("Series", series))
        case .point:
            PointMark(x: .value(xName, point.x), y: .value(yName, point.y)).foregroundStyle(by: .value("Series", series))
        case .area:
            AreaMark(x: .value(xName, point.x), y: .value(yName, point.y), series: .value("Series", series))
                .foregroundStyle(by: .value("Series", series))
        }
    }
}
