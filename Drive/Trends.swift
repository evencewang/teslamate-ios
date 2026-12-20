import Charts
import SwiftUI

struct Trends: View {
    let snapshot: Snapshot
    @State private var metric = Metric.distance
    @State private var showDays = false
    @State private var selection: Date?
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric private var chartHeight = 208.0

    private enum Metric: String, CaseIterable {
        case distance = "Distance"
        case charging = "Energy added"
        case usage = "Est. consumption"
        case range = "Est. full range"
        case cost = "Known cost"

        var hasDays: Bool { self == .distance || self == .charging }
        var isRate: Bool { self == .usage || self == .range }
    }

    private struct Point {
        let date: Date
        let label: String
        let amount: Double?
        let segment: Int
    }

    private var hasMonths: Bool { snapshot.months?.isEmpty == false }
    private var daily: Bool { metric.hasDays && (showDays || !hasMonths) }
    private var format: Date.FormatStyle { Date.FormatStyle(timeZone: snapshot.timeZone) }

    var body: some View {
        let points = samples()
        VStack(alignment: .leading, spacing: 18) {
            if !hasMonths {
                Text("Update the history add-on to see monthly trends.")
                    .font(.subheadline).foregroundStyle(Color.detailText)
            }
            if let point = points.first(where: { $0.date == selection }) ?? points.last {
                controls
                reading(point, in: points)
                if points.contains(where: { $0.amount != nil }) {
                    chart(points, selected: point)
                }
                explanation(point)
                summary(daily ? nil : snapshot.months?.first { $0.month == point.date })
            } else {
                Text("No readings available.").foregroundStyle(Color.detailText)
                summary(nil)
            }
        }
        .padding(.vertical, 12)
        .onChange(of: daily) { selection = nil }
        .onChange(of: hasMonths) { if !hasMonths { metric = .distance } }
    }

    private var controls: some View {
        let metrics = Picker("Metric", selection: $metric) {
            ForEach(Metric.allCases.filter { hasMonths || $0.hasDays }, id: \.self) { option in
                Text(option.rawValue).tag(option)
            }
        }
        .chartPicker(metric.rawValue, large: size.isAccessibilitySize).accessibilityIdentifier("trend-metric")
        let intervals = Picker("Period", selection: $showDays) {
            Text("12 months").tag(false)
            Text("7 days").tag(true)
        }
        let period = Group {
            if hasMonths && metric.hasDays && snapshot.week?.isEmpty == false {
                if size.isAccessibilitySize {
                    intervals.chartPicker(daily ? "7 days" : "12 months", large: true)
                } else {
                    intervals.pickerStyle(.segmented)
                }
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack { metrics.fixedSize(); Spacer(); period.fixedSize() }
            VStack(alignment: .leading, spacing: 4) { metrics; period }
        }
    }

    private func amount(_ month: Month) -> Double? {
        switch metric {
        case .distance: snapshot.distance(month.km)
        case .charging: month.addedKWh
        case .usage: month.consumptionWhKm.map { $0 * (snapshot.unit == "mi" ? 1.609344 : 1) }
        case .range: snapshot.distance(month.projectedRangeKm)
        case .cost: month.priced > 0 ? month.cost : nil
        }
    }

    private func display(_ amount: Double?) -> String {
        guard let amount else { return "No reading" }
        switch metric {
        case .distance, .range: return quantity(amount, unit: snapshot.unit, precision: daily ? 1 : 0)
        case .charging: return quantity(amount, unit: "kWh")
        case .usage: return quantity(amount, unit: "Wh/\(snapshot.unit)", precision: 0)
        case .cost: return snapshot.editCosts == true ? cad(amount) : amount.formatted(.number.precision(.fractionLength(2)))
        }
    }

    private func samples() -> [Point] {
        guard let end = daily ? snapshot.week?.last?.day : snapshot.months?.last?.month else { return [] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = snapshot.timeZone
        let component: Calendar.Component = daily ? .day : .month
        let style = daily ? format.weekday(.abbreviated).month(.abbreviated).day() : format.month(.abbreviated).year()
        var segment = 0
        return (daily ? -6...0 : -11...0).compactMap { offset in
            guard let date = calendar.date(byAdding: component, value: offset, to: end) else { return nil }
            let value: Double?
            if daily {
                let day = snapshot.week?.first { $0.day == date }
                value = metric == .charging ? day?.kWh : snapshot.distance(day?.km)
            } else {
                value = snapshot.months?.first { $0.month == date }.flatMap(amount)
            }
            // A missing observation breaks the line, even if both neighboring months have data.
            if value == nil { segment += 1 }
            return Point(date: date, label: date.formatted(style), amount: value, segment: segment)
        }
    }

    private func reading(_ point: Point, in points: [Point]) -> some View {
        let value = Text(display(point.amount)).font(.largeTitle.weight(.semibold)).monospacedDigit()
        let date = Picker(daily ? "Day" : "Month", selection: Binding(
            get: { point.date }, set: { selection = $0 }
        )) {
            ForEach(points.reversed(), id: \.date) { entry in Text(entry.label).tag(entry.date) }
        }
        .chartPicker(point.label, large: size.isAccessibilitySize).accessibilityIdentifier("trend-date")
        return VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) { value.fixedSize(); Spacer(); date.fixedSize() }
                VStack(alignment: .leading, spacing: 0) { value; date }
            }
            if let current = point.amount, let previous = points.last(where: { $0.date < point.date }),
               let amount = previous.amount {
                let change = display(abs(current - amount))
                let same = change == display(0)
                let direction = current > amount ? "Up" : "Down"
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: same ? "equal" : current > amount ? "arrow.up.right" : "arrow.down.right")
                        .foregroundStyle(Color.accentColor)
                    Text(same ? "Similar to \(previous.label)" : "\(change) \(current > amount ? "more" : "less") than \(previous.label)")
                }
                .font(.subheadline).monospacedDigit().foregroundStyle(Color.detailText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(same ? "Similar to \(previous.label)" : "\(direction) \(change) from \(previous.label)")
                .accessibilityValue("Previously \(display(amount))")
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("trend-change")
            }
        }
    }

    private func chart(_ points: [Point], selected: Point) -> some View {
        let step = size.isAccessibilitySize || daily ? 1 : 2
        let labels = points.indices.filter { ($0 - points.count + 1) % step == 0 }.map { points[$0].label }
        return Chart(points, id: \.date) { point in
            if let value = point.amount {
                let x = PlottableValue.value(daily ? "Day" : "Month", point.label)
                let y = PlottableValue.value(metric.rawValue, value)
                let active = selected.date == point.date
                if metric.isRate || value == 0 {
                    if metric.isRate {
                        LineMark(x: x, y: y, series: .value("Segment", point.segment))
                            .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                            .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                    }
                    PointMark(x: x, y: y).symbolSize(active ? 90 : 28)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityLabel(point.label).accessibilityValue(display(value))
                        .accessibilityIdentifier(daily ? "daily-reading" : "monthly-reading")
                } else {
                    BarMark(x: x, y: y, width: .ratio(0.6)).cornerRadius(5)
                        .foregroundStyle(Color.accentColor.opacity(active ? 1 : 0.55))
                        .accessibilityLabel(point.label).accessibilityValue(display(value))
                        .accessibilityIdentifier(daily ? "daily-reading" : "monthly-reading")
                }
            }
        }
        .chartXScale(domain: points.map(\.label))
        .chartYScale(domain: .automatic(includesZero: !metric.isRate))
        .chartXAxis {
            AxisMarks(values: labels) { axis in
                if let label = axis.as(String.self), let point = points.first(where: { $0.label == label }) {
                    AxisValueLabel {
                        let short = size.isAccessibilitySize
                        Text(point.date.formatted(daily ? format.weekday(short ? .narrow : .abbreviated)
                                                  : format.month(short ? .narrow : .abbreviated)))
                            .foregroundStyle(Color.detailText)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) {
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 4]))
                AxisValueLabel().foregroundStyle(Color.detailText)
            }
        }
        .chartGesture { proxy in
            SpatialTapGesture().onEnded { tap in
                let label = proxy.value(atX: tap.location.x, as: String.self)
                if let tapped = points.first(where: { $0.label == label }) { selection = tapped.date }
            }
        }
        .roomForLabels(large: size.isAccessibilitySize, start: points[max(0, points.count - 4)].label)
        .frame(height: min(290, chartHeight))
    }

    @ViewBuilder private func explanation(_ point: Point) -> some View {
        Group {
            switch metric {
            case .range: Text("Estimated range at 100% from charges ending at 50% or higher.")
            case .usage: Text("Based on trips with both distance and energy readings.")
            case .cost: Text("Includes priced charges only.")
            case .charging:
                if !daily, let used = snapshot.months?.first(where: { $0.month == point.date })?.usedKWh {
                    Text("Est. grid energy · \(quantity(used, unit: "kWh"))")
                }
            case .distance: EmptyView()
            }
        }
        .font(.footnote).foregroundStyle(Color.detailText)
    }

    @ViewBuilder private func summary(_ month: Month?) -> some View {
        if let month {
            statistics(month.month.formatted(format.month(.wide).year()), trips: month.trips, charges: month.charges,
                       km: month.km, added: month.addedKWh, cost: month.cost, priced: month.priced)
        }
        if let totals = snapshot.totals {
            statistics("All time", trips: totals.trips, charges: totals.charges, km: totals.km,
                       added: totals.addedKWh, cost: totals.cost, priced: totals.priced, since: totals.since)
        }
    }

    private func statistics(_ title: String, trips: Int, charges: Int, km: Double?, added: Double?,
                            cost: Double?, priced: Int, since: Date? = nil) -> some View {
        let layout = size >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) :
            AnyLayout(HStackLayout(alignment: .top, spacing: 16))
        return VStack(alignment: .leading, spacing: 14) {
            Divider()
            let heading = Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            if let since {
                let start = Text("Since \(since.formatted(format.month(.abbreviated).day().year()))")
                    .font(.footnote).foregroundStyle(Color.detailText)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) { heading.fixedSize(); Spacer(); start.fixedSize() }
                    VStack(alignment: .leading, spacing: 4) { heading; start }
                }
            } else {
                heading
            }
            layout {
                activity(trips, trips == 1 ? "trip" : "trips", symbol: "steeringwheel",
                         reading: snapshot.distance(km).map { quantity($0, unit: snapshot.unit) })
                activity(charges, charges == 1 ? "charge" : "charges", symbol: "bolt.fill",
                         reading: added.map { quantity($0, unit: "kWh") })
            }
            if charges > 0 {
                HStack(spacing: 12) {
                    ZStack {
                        Circle().stroke(Color.primary.opacity(0.09), lineWidth: 3)
                        Circle().trim(from: 0, to: CGFloat(priced) / CGFloat(charges))
                            .stroke(Color.accentColor, lineWidth: 3).rotationEffect(.degrees(-90))
                        Image(systemName: "tag.fill").font(.system(size: 14)).foregroundStyle(Color.accentColor)
                    }
                    .frame(width: 34, height: 34).padding(2).accessibilityHidden(true)
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            price(cost, priced: priced).fixedSize()
                            Spacer(minLength: 8)
                            coverage(priced, of: charges).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            price(cost, priced: priced)
                            coverage(priced, of: charges)
                        }
                    }
                }
                .padding(12)
                .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    private func activity(_ count: Int, _ name: String, symbol: String, reading: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                Text("\(count.formatted()) \(name)").foregroundStyle(Color.detailText)
            }
            .font(.subheadline)
            if let reading { Text(reading).font(.title3.weight(.semibold)).monospacedDigit() }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func price(_ cost: Double?, priced: Int) -> some View {
        if priced > 0, let cost {
            let total = snapshot.editCosts == true ? cad(cost) : cost.formatted(.number.precision(.fractionLength(2)))
            Text(total).font(.headline).monospacedDigit()
                .accessibilityLabel("Known cost").accessibilityValue(total)
        }
    }

    private func coverage(_ priced: Int, of charges: Int) -> some View {
        Text("\(priced.formatted()) of \(charges.formatted()) priced")
            .font(.subheadline).foregroundStyle(Color.detailText)
    }
}
