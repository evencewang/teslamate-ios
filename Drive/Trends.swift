import Charts
import SwiftUI

enum TrendMetric: String, CaseIterable {
    case distance = "Distance"
    case charging = "Energy added"
    case usage = "Est. consumption"
    case range = "Est. full range"
    case cost = "Known cost"
    case rate = "Grid cost per kWh"
    case efficiency = "Est. charging efficiency"

    var hasDays: Bool { self == .distance || self == .charging }
    var isRate: Bool { self == .usage || self == .range || self == .rate || self == .efficiency }
    var chargingSession: Bool { self != .distance && self != .usage }

    var focus: HistoryFocus {
        switch self {
        case .distance, .charging: .all
        case .usage: .consumption
        case .range: .range
        case .cost: .priced
        case .rate: .gridRate
        case .efficiency: .efficiency
        }
    }

    func value(_ data: Rollup) -> Double? {
        switch self {
        case .distance: data.measuredTrips > 0 ? data.measuredKm : data.km
        case .charging: data.addedCharges > 0 ? data.added : data.addedKWh
        case .usage: data.consumptionWhKm
        case .range: data.projectedRangeKm
        case .cost: data.cost
        case .rate: data.costPerKWh
        case .efficiency: data.efficiency
        }
    }

    func samples(_ data: Rollup) -> Int {
        switch self {
        case .distance: data.measuredTrips
        case .charging: data.addedCharges
        case .usage: data.consumptionTrips
        case .range: data.rangeCharges
        case .cost: data.priced
        case .rate: data.rateCharges
        case .efficiency: data.efficiencyCharges
        }
    }

    func covered(_ data: Rollup) -> Bool {
        samples(data) == (chargingSession ? data.charges : data.trips)
    }

    func display(_ amount: Double?, in snapshot: Snapshot, daily: Bool = false, change: Bool = false) -> String {
        guard let amount else { return "No reading" }
        switch self {
        case .distance, .range:
            return quantity(snapshot.distance(amount), unit: snapshot.unit, precision: daily || self == .range ? 1 : 0)
        case .charging: return quantity(amount, unit: "kWh")
        case .usage:
            return quantity(HistoryMetric.consumption.display(amount, in: snapshot), unit: "Wh/\(snapshot.unit)", precision: 0)
        case .cost:
            return snapshot.editCosts == true ? cad(amount) : amount.formatted(.number.precision(.fractionLength(2)))
        case .rate:
            return quantity(amount, unit: HistoryMetric.rate.unit(snapshot), precision: 4)
        case .efficiency:
            if change { return quantity(100 * amount, unit: "percentage points") }
            return amount.formatted(.percent.precision(.fractionLength(0...1)))
        }
    }
}

struct Trends: View {
    let snapshot: Snapshot
    let complete: Bool
    @State private var metric = TrendMetric.distance
    @State private var showDays = false
    @State private var selection: Date?
    @State private var page = 0
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric private var chartHeight = 208.0

    private struct Point {
        let span: Range<Date>
        let label: String
        let amount: Double?
        let segment: Int
        let data: Rollup?
        let covered: Bool
        var date: Date { span.lowerBound }
    }

    private var hasMonths: Bool { complete || snapshot.months?.isEmpty == false }
    private var daily: Bool { (complete || metric.hasDays) && (showDays || !hasMonths) }
    private var calendar: Calendar { snapshot.historyCalendar }
    private var format: Date.FormatStyle { Date.FormatStyle(timeZone: snapshot.timeZone) }
    private var today: Date { snapshot.week?.last?.day ?? calendar.startOfDay(for: .now) }

    var body: some View {
        let series = samples()
        let points = Array(series.dropFirst())
        let latest = points.last { $0.span.upperBound <= today && $0.date >= (snapshot.totals?.since ?? .distantPast) }
        VStack(alignment: .leading, spacing: 16) {
            if !hasMonths {
                Text("Update the history add-on to see monthly trends.")
                    .font(.subheadline).foregroundStyle(Color.detailText)
            }
            if let point = points.first(where: { $0.date == selection }) ?? latest ?? points.last {
                controls
                reading(point, points: points, previous: series.last { $0.date < point.date })
                if points.contains(where: { $0.amount != nil }) {
                    chart(points, selected: point)
                }
                if complete, let first = points.first, let last = points.last {
                    pages(first, last)
                }
                explanation(point)
                summary(point)
            } else {
                Text("No readings available.").foregroundStyle(Color.detailText)
            }
        }
        .padding(.vertical, 12)
        .onChange(of: daily) { move(to: 0) }
        .onChange(of: complete) {
            move(to: 0)
            if !complete && (metric == .rate || metric == .efficiency) { metric = .distance }
        }
        .onChange(of: hasMonths) { if !hasMonths { metric = .distance } }
    }

    private var controls: some View {
        let metrics = Picker("Metric", selection: $metric) {
            ForEach(TrendMetric.allCases.filter {
                complete || ($0.hasDays || (hasMonths && $0 != .rate && $0 != .efficiency))
            }, id: \.self) { option in
                Text(option.rawValue).tag(option)
            }
        }
        .chartPicker(metric.rawValue, large: size.isAccessibilitySize).accessibilityIdentifier("trend-metric")
        let intervals = Picker("Period", selection: $showDays) {
            Text("12 months").tag(false)
            Text("7 days").tag(true)
        }
        let period = Group {
            if complete || (hasMonths && metric.hasDays && snapshot.week?.isEmpty == false) {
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

    private func move(to page: Int) {
        self.page = page
        selection = nil
    }

    private func period(_ point: Point) -> HistoryPeriod {
        let end = min(point.span.upperBound, calendar.span(.day, containing: today).upperBound)
        return .covering(point.date..<end, in: calendar)
    }

    @ViewBuilder private func pages(_ first: Point, _ last: Point) -> some View {
        let older = snapshot.totals?.since.map { $0 < first.date } == true
        if older || page > 0 {
            HStack {
                Button { move(to: page + 1) } label: {
                    Image(systemName: "chevron.backward").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Older \(daily ? "days" : "months")").disabled(!older)
                Spacer()
                Text("\(first.label) – \(last.label)").multilineTextAlignment(.center)
                    .font(.footnote).foregroundStyle(Color.detailText)
                Spacer()
                Button { move(to: page - 1) } label: {
                    Image(systemName: "chevron.forward").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Newer \(daily ? "days" : "months")").disabled(page == 0)
            }
        }
    }

    private func display(_ amount: Double?) -> String {
        metric.display(amount, in: snapshot, daily: daily)
    }

    private func legacyAmount(_ month: Month) -> Double? {
        switch metric {
        case .distance: month.km
        case .charging: month.addedKWh
        case .usage: month.consumptionWhKm
        case .range: month.projectedRangeKm
        case .cost: month.priced > 0 ? month.cost : nil
        case .rate, .efficiency: nil
        }
    }

    private func samples() -> [Point] {
        let unit: Calendar.Component = daily ? .day : .month
        let count = daily ? 7 : 12
        // The extra bucket supplies the comparison for the first visible reading.
        let spans = (-count...0).map { calendar.span(unit, containing: today, offset: $0 - count * page) }
        let series = complete ? Rollup.series(spans, trips: snapshot.trips ?? [], charges: snapshot.charges ?? []) : nil
        let dayStyle = format.weekday(.abbreviated).month(.abbreviated).day()
        let style = daily ? (page > 0 ? dayStyle.year() : dayStyle) : format.month(.abbreviated).year()
        var segment = 0
        return spans.enumerated().map { index, span in
            let date = span.lowerBound
            let beforeHistory = snapshot.totals?.since.map { span.upperBound <= $0 } == true
            let data = beforeHistory ? nil : series?[index]
            let value: Double?
            let covered: Bool
            if beforeHistory {
                value = nil
                covered = false
            } else if let data {
                value = metric.value(data)
                covered = metric.covered(data)
            } else if daily {
                let day = snapshot.week?.first { $0.day == date }
                value = metric == .charging ? day?.kWh : day?.km
                covered = true
            } else {
                let month = snapshot.months?.first { $0.month == date }
                value = month.flatMap(legacyAmount)
                covered = metric.hasDays || (metric == .cost && month?.priced == month?.charges)
            }
            if value == nil { segment += 1 }
            return Point(span: span, label: date.formatted(style), amount: value, segment: segment,
                         data: data, covered: covered)
        }
    }

    private func reading(_ point: Point, points: [Point], previous: Point?) -> some View {
        let value = Text(display(point.amount)).font(.largeTitle.weight(.semibold)).monospacedDigit()
        let amount = Group {
            if let data = point.data, point.amount != nil, metric.samples(data) > 0 {
                NavigationLink {
                    sessions(metric.chargingSession, in: period(point), focus: metric.focus)
                } label: {
                    HStack { value; Image(systemName: "chevron.forward").font(.callout.weight(.semibold)) }
                        .frame(minHeight: 44).fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.plain)
                .accessibilityHint(metric.chargingSession ? "Shows contributing charges." : "Shows contributing trips.")
                .accessibilityIdentifier("trend-reading")
            } else { value }
        }
        let date = Picker(daily ? "Day" : "Month", selection: Binding(
            get: { point.date }, set: { selection = $0 }
        )) {
            ForEach(points.reversed(), id: \.date) { entry in Text(entry.label).tag(entry.date) }
        }
        .chartPicker(point.label, large: size.isAccessibilitySize).accessibilityIdentifier("trend-date")
        return VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) { amount.fixedSize(); Spacer(); date.fixedSize() }
                VStack(alignment: .leading, spacing: 0) { amount; date }
            }
            if !point.covered, metric.hasDays, let data = point.data, point.amount != nil {
                Text(metric.chargingSession
                     ? "Partial total · \(data.addedCharges) of \(data.charges) charges"
                     : "Measured distance · \(data.measuredTrips) of \(data.trips) trips")
                    .font(.subheadline).foregroundStyle(Color.detailText)
            }
            if point.span.upperBound > today {
                Text(daily ? "Partial day" : "Month to date").font(.subheadline).foregroundStyle(Color.detailText)
            } else if let since = snapshot.totals?.since, point.span.contains(since), point.date < since {
                Text("Recording began \(since.formatted(format.month(.abbreviated).day().year())).")
                    .font(.subheadline).foregroundStyle(Color.detailText)
            } else if let current = point.amount, let previous, let prior = previous.amount,
                      point.covered, previous.covered,
                      calendar.canCompare(point.span, previous.span, since: snapshot.totals?.since, through: today) {
                let change = metric.display(abs(current - prior), in: snapshot, daily: daily, change: true)
                let same = change == metric.display(0, in: snapshot, daily: daily, change: true)
                let direction = current > prior ? "Up" : "Down"
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: same ? "equal" : current > prior ? "arrow.up.right" : "arrow.down.right")
                        .foregroundStyle(Color.accentColor)
                    Text(same ? "Similar to \(previous.label)" : "\(change) \(current > prior ? "more" : "less") than \(previous.label)")
                }
                .font(.subheadline).monospacedDigit().foregroundStyle(Color.detailText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(same ? "Similar to \(previous.label)" : "\(direction) \(change) from \(previous.label)")
                .accessibilityValue("Previously \(display(prior))")
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("trend-change")
            }
        }
    }

    private func plotted(_ value: Double) -> Double {
        switch metric {
        case .distance, .range: snapshot.distance(value) ?? value
        case .usage: HistoryMetric.consumption.display(value, in: snapshot)
        case .efficiency: 100 * value
        default: value
        }
    }

    private func chart(_ points: [Point], selected: Point) -> some View {
        let step = size.isAccessibilitySize || daily ? 1 : 2
        let labels = points.indices.filter { ($0 - points.count + 1) % step == 0 }.map { points[$0].label }
        return Chart(points, id: \.date) { point in
            if let value = point.amount {
                let x = PlottableValue.value(daily ? "Day" : "Month", point.label)
                let y = PlottableValue.value(metric.rawValue, plotted(value))
                let active = selected.date == point.date
                if metric.isRate || value == 0 {
                    if metric.isRate {
                        LineMark(x: x, y: y, series: .value("Segment", point.segment))
                            .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                            .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                    }
                    PointMark(x: x, y: y).symbolSize(active ? 90 : 28)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityLabel(point.label).accessibilityValue(point.covered ? display(value) : "Partial, \(display(value))")
                        .accessibilityIdentifier(daily ? "daily-reading" : "monthly-reading")
                } else {
                    BarMark(x: x, y: y, width: .ratio(0.6)).cornerRadius(5)
                        .foregroundStyle(Color.accentColor.opacity(active ? 1 : 0.55))
                        .accessibilityLabel(point.label).accessibilityValue(point.covered ? display(value) : "Partial, \(display(value))")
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
        if metric != .distance || !point.covered {
            VStack(alignment: .leading, spacing: 4) {
                switch metric {
                case .range: Text("Estimated range at 100% from charges ending at 50% or higher.")
                case .usage: Text("Based on trips with both distance and energy readings.")
                case .cost: Text("Includes priced charges only.")
                case .rate: Text("Known cost divided by estimated grid energy for the same charges.")
                case .efficiency: Text("Battery energy added as a share of estimated grid energy for the same charges.")
                case .charging:
                    if let used = point.data?.usedKWh ?? snapshot.months?.first(where: { !daily && $0.month == point.date })?.usedKWh {
                        Text("Est. grid energy · \(quantity(used, unit: "kWh"))")
                    }
                case .distance: EmptyView()
                }
                if let data = point.data, !metric.hasDays || point.amount == nil {
                    let count = metric.samples(data)
                    Text(metric.chargingSession ? "\(count) of \(data.charges) charges" : "\(count) of \(data.trips) trips")
                } else if let since = snapshot.totals?.since, point.span.upperBound <= since {
                    Text("Before recording began.")
                }
            }
            .font(.footnote).foregroundStyle(Color.detailText)
        }
    }

    @ViewBuilder private func summary(_ point: Point) -> some View {
        let all = complete ? Rollup(trips: snapshot.trips ?? [], charges: snapshot.charges ?? []) : nil
        if let data = point.data {
            statistics(point.label, trips: data.trips, charges: data.charges, km: data.km, added: data.addedKWh,
                       cost: data.cost, priced: data.priced, data: data, period: period(point))
        } else if !complete, !daily, let month = snapshot.months?.first(where: { $0.month == point.date }) {
            statistics(month.month.formatted(format.month(.wide).year()), trips: month.trips, charges: month.charges,
                       km: month.km, added: month.addedKWh, cost: month.cost, priced: month.priced)
        }
        if let totals = all?.totals(since: snapshot.totals?.since) ?? snapshot.totals {
            statistics("All time", trips: totals.trips, charges: totals.charges, km: totals.km,
                       added: totals.addedKWh, cost: totals.cost, priced: totals.priced,
                       since: totals.since, data: all, period: complete ? .lifetime : nil)
        }
        if let all, all.trips > 0 || all.charges > 0 {
            Divider()
            VStack(spacing: 4) {
                NavigationLink { CompareDates(snapshot: snapshot) } label: {
                    link("Compare dates", icon: "calendar")
                }
                .accessibilityIdentifier("trend-compare")
                if all.trips > 0 {
                    NavigationLink { PatternView(snapshot: snapshot) } label: {
                        link("Driving patterns", icon: "chart.bar.xaxis")
                    }
                    .accessibilityIdentifier("trend-patterns")
                }
                NavigationLink { Records(snapshot: snapshot) } label: {
                    link("Personal records", icon: "trophy")
                }
                .accessibilityIdentifier("trend-records")
                DisclosureGroup {
                    coverageDetails(all)
                } label: {
                    Label("Data coverage", systemImage: "checklist").frame(minHeight: 44)
                }
            }
        }
    }

    private func link(_ title: String, icon: String) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(Color.detailText)
        }
        .frame(minHeight: 44).contentShape(.rect)
    }

    private func sessions(_ charging: Bool, in period: HistoryPeriod, focus: HistoryFocus = .all) -> some View {
        ScrollView {
            History(snapshot: snapshot, charging: charging, complete: complete, initialPeriod: period, focus: focus)
                .padding(.horizontal, 20)
        }
        .background(Color.driveCanvas.ignoresSafeArea())
        .navigationTitle(charging ? "Charges" : "Trips")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func coverageDetails(_ all: Rollup) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            metricRow("Measured distance", "\(all.measuredTrips) of \(all.trips) trips")
            if let estimate = all.estimatedKm {
                metricRow("Est. distance in gaps", quantity(snapshot.distance(estimate), unit: snapshot.unit))
            }
            if all.measuredTrips < all.trips {
                NavigationLink("Trips missing measured distance") {
                    sessions(false, in: .lifetime, focus: .missingDistance)
                }.frame(minHeight: 44)
            }
            metricRow("Energy added", "\(all.addedCharges) of \(all.charges) charges")
            metricRow("Grid energy", "\(all.gridCharges) of \(all.charges) charges")
            ForEach([TrendMetric.usage, .efficiency, .rate, .range], id: \.self) { metric in
                let count = metric.samples(all)
                let label = metric.chargingSession ? "\(count) of \(all.charges) charges" : "\(count) of \(all.trips) trips"
                if let reading = metric.value(all) {
                    NavigationLink {
                        sessions(metric.chargingSession, in: .lifetime, focus: metric.focus)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            metricRow(metric.rawValue, metric.display(reading, in: snapshot))
                            Text(label).font(.footnote)
                        }
                        .frame(minHeight: 44).contentShape(.rect)
                    }
                    .multilineTextAlignment(.leading)
                } else {
                    metricRow(metric.rawValue, label)
                }
            }
            if all.priced < all.charges {
                NavigationLink("Charges missing cost (\(all.charges - all.priced))") {
                    sessions(true, in: .lifetime, focus: .unpriced)
                }.frame(minHeight: 44)
            }
        }
        .font(.subheadline).padding(.vertical, 10)
    }

    private func statistics(_ title: String, trips: Int, charges: Int, km: Double?, added: Double?,
                            cost: Double?, priced: Int, since: Date? = nil, data: Rollup? = nil,
                            period: HistoryPeriod? = nil) -> some View {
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
                         reading: snapshot.distance(km).map { quantity($0, unit: snapshot.unit) }, period: period, charging: false)
                activity(charges, charges == 1 ? "charge" : "charges", symbol: "bolt.fill",
                         reading: added.map { quantity($0, unit: "kWh") }, period: period, charging: true)
            }
            if let data, km == nil || added == nil {
                VStack(alignment: .leading, spacing: 4) {
                    if km == nil, data.measuredTrips > 0 {
                        Text("\(quantity(snapshot.distance(data.measuredKm), unit: snapshot.unit)) measured across \(data.measuredTrips) of \(trips) trips")
                    } else if km == nil {
                        Text("No measured trip distances.")
                    }
                    if added == nil, data.addedCharges > 0 {
                        Text("\(quantity(data.added, unit: "kWh")) recorded across \(data.addedCharges) of \(charges) charges")
                    } else if added == nil {
                        Text("No battery energy readings.")
                    }
                }
                .font(.footnote).foregroundStyle(Color.detailText)
            }
            if charges > 0 {
                let card = HStack(spacing: 12) {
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
                if let period {
                    NavigationLink {
                        sessions(true, in: period, focus: priced == 0 ? .unpriced : .priced)
                    } label: { card }
                    .buttonStyle(.plain)
                    .accessibilityHint(priced == 0 ? "Shows unpriced charges." : "Shows priced charges.")
                } else { card }
            }
        }
    }

    private func activity(_ count: Int, _ name: String, symbol: String, reading: String?,
                          period: HistoryPeriod?, charging: Bool) -> some View {
        let row = VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                Text("\(count.formatted()) \(name)").foregroundStyle(Color.detailText)
                if period != nil, count > 0 {
                    Image(systemName: "chevron.forward").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                }
            }
            .font(.subheadline)
            Text(reading ?? "Incomplete").font(.title3.weight(.semibold)).monospacedDigit()
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        return Group {
            if let period, count > 0 {
                NavigationLink { sessions(charging, in: period) } label: { row }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier((period == .lifetime ? "trend-all-" : "trend-") + (charging ? "charges" : "trips"))
            } else { row }
        }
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

struct TrendComparison {
    let values: (selected: Rollup, baseline: Rollup)?
    let comparable: Bool
    let notice: String?

    init(snapshot: Snapshot, selected: HistoryPeriod, baseline: HistoryPeriod, now: Date = .now) {
        let calendar = snapshot.historyCalendar
        let first = selected.bounds(in: calendar, now: now)
        let second = baseline.bounds(in: calendar, now: now)
        let spans = [first, second].compactMap { $0 }
        let latest = calendar.span(.day, containing: min(snapshot.week?.last?.day ?? now, now))
        let style = Date.FormatStyle(timeZone: snapshot.timeZone).month(.abbreviated).day().year()
        // The last saved day may be incomplete. Dates after it have no coverage at all.
        if spans.contains(where: { $0.upperBound > latest.upperBound }) {
            values = nil
            comparable = false
            notice = "History ends on \(latest.lowerBound.formatted(style)). Choose earlier dates or refresh history."
            return
        }
        if let since = snapshot.totals?.since, spans.contains(where: { $0.lowerBound < calendar.startOfDay(for: since) }) {
            values = nil
            comparable = false
            notice = "History starts on \(since.formatted(style)). Choose later dates."
            return
        }
        let trips = snapshot.trips ?? [], charges = snapshot.charges ?? []
        values = (Rollup(trips: trips, charges: charges, in: first), Rollup(trips: trips, charges: charges, in: second))
        if let first, let second {
            comparable = calendar.canCompare(first, second, since: snapshot.totals?.since, through: latest.lowerBound)
        } else {
            comparable = false
        }
        if spans.contains(where: { $0.upperBound > latest.lowerBound }) {
            notice = "Readings for \(latest.lowerBound.formatted(style)) are partial. Choose complete days to see changes."
        } else {
            notice = comparable ? nil : "Changes require separate, complete periods. Choose equal numbers of days, two full months or two full years."
        }
    }
}

private struct CompareDates: View {
    private enum Choice: String, Identifiable {
        case selected = "Selected", baseline = "Baseline"
        var id: Self { self }
    }

    let snapshot: Snapshot
    @State private var selected: HistoryPeriod
    @State private var baseline: HistoryPeriod
    @State private var editing: Choice?

    init(snapshot: Snapshot) {
        self.snapshot = snapshot
        let calendar = snapshot.historyCalendar
        let cutoff = calendar.startOfDay(for: min(snapshot.week?.last?.day ?? .now, .now))
        let start = calendar.span(.day, containing: cutoff, offset: -7).lowerBound
        let earlier = calendar.span(.day, containing: cutoff, offset: -14).lowerBound
        _selected = State(initialValue: .covering(start..<cutoff, in: calendar))
        _baseline = State(initialValue: .covering(earlier..<start, in: calendar))
    }

    var body: some View {
        let comparison = TrendComparison(snapshot: snapshot, selected: selected, baseline: baseline)
        List {
            Section {
                dateButton(.selected, period: selected)
                dateButton(.baseline, period: baseline)
            } footer: {
                if let notice = comparison.notice { Text(notice).accessibilityIdentifier("trend-coverage-notice") }
            }
            if let values = comparison.values {
                readings(values.selected, values.baseline, comparable: comparison.comparable)
            }
        }
        .navigationTitle("Compare dates")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { choice in
            HistoryDates(period: choice == .baseline ? $baseline : $selected, calendar: snapshot.historyCalendar)
        }
    }

    private func readings(_ current: Rollup, _ prior: Rollup, comparable: Bool) -> some View {
        Section {
            metricRow("Trips", "\(current.trips) vs \(prior.trips)")
            metricRow("Charges", "\(current.charges) vs \(prior.charges)")
            ForEach(TrendMetric.allCases, id: \.self) { metric in
                let a = metric.value(current), b = metric.value(prior)
                if a != nil || b != nil {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(metric.rawValue).font(.headline)
                        Text("\(metric.display(a, in: snapshot, daily: true)) vs \(metric.display(b, in: snapshot, daily: true))")
                            .monospacedDigit()
                        if comparable, let a, let b, metric.covered(current), metric.covered(prior) {
                            let delta = metric.display(abs(a - b), in: snapshot, daily: true, change: true)
                            let zero = metric.display(0, in: snapshot, daily: true, change: true)
                            Text(delta == zero ? "No change" : "\(a > b ? "Up" : "Down") \(delta)")
                                .font(.subheadline).foregroundStyle(Color.detailText)
                        } else if !metric.covered(current) || !metric.covered(prior) {
                            Text("\(coverage(metric, current)) vs \(coverage(metric, prior))")
                                .font(.subheadline).foregroundStyle(Color.detailText)
                        }
                    }
                    .padding(.vertical, 4).accessibilityElement(children: .combine)
                }
            }
        } header: {
            Text("Selected vs baseline")
        } footer: {
            Text("Only readings with full coverage show a change. Estimated distances are excluded.")
        }
    }

    private func dateButton(_ choice: Choice, period: HistoryPeriod) -> some View {
        Button {
            editing = choice
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(choice.rawValue).font(.subheadline).foregroundStyle(Color.detailText)
                Text(period.label(in: snapshot.historyCalendar))
            }
            .frame(minHeight: 44).multilineTextAlignment(.leading)
        }
        .accessibilityIdentifier(choice == .baseline ? "trend-baseline" : "trend-selected")
    }

    private func coverage(_ metric: TrendMetric, _ data: Rollup) -> String {
        let count = metric.chargingSession ? data.charges : data.trips
        return "\(metric.samples(data)) of \(count) \(metric.chargingSession ? "charges" : "trips")"
    }
}

private struct PatternView: View {
    let snapshot: Snapshot

    var body: some View {
        let calendar = snapshot.historyCalendar
        let groups = DrivingPatterns(trips: snapshot.trips ?? [], calendar: calendar)
        let temperatures = DrivingPatterns.temperatures.map(snapshot.temperature)
        let lengths = DrivingPatterns.distances.map { quantity(snapshot.distance($0), unit: snapshot.unit) }
        List {
            Section {
                patterns(groups.temperature, labels: labels(temperatures))
            } header: {
                Text("Outside temperature")
            } footer: {
                Text("Estimated consumption across all recorded trips with measured distance, energy and temperature. Routes and driving conditions may differ.")
            }
            Section {
                patterns(groups.distance, labels: labels(lengths))
            } header: {
                Text("Trip length")
            } footer: {
                Text("Each group divides total estimated energy by total measured distance for the same trips.")
            }
            Section {
                let days = (0..<7).map { calendar.weekdaySymbols[(calendar.firstWeekday + $0 - 1) % 7] }
                patterns(groups.weekday, labels: days, weekday: true)
            } header: {
                Text("Distance by weekday")
            } footer: {
                Text("Measured distance by the day each trip ended in \(snapshot.timeZone.identifier).")
            }
        }
        .navigationTitle("Driving patterns")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func labels(_ boundaries: [String]) -> [String] {
        guard let first = boundaries.first, let last = boundaries.last else { return [] }
        let inner = zip(boundaries, boundaries.dropFirst()).map { "\($0) to <\($1)" }
        return ["Below \(first)"] + inner + ["\(last) and above"]
    }

    @ViewBuilder private func patterns(_ values: [Rollup], labels: [String], weekday: Bool = false) -> some View {
        let amounts = values.map { weekday ? $0.measuredKm : $0.consumptionWhKm }
        let maximum = amounts.compactMap { $0 }.max() ?? 0
        if values.allSatisfy({ $0.trips == 0 }) {
            Text("No matching trips.").foregroundStyle(Color.detailText)
        } else {
            ForEach(values.indices, id: \.self) { index in
                let data = values[index]
                let count = weekday ? data.measuredTrips : data.consumptionTrips
                let value = count > 0 ? amounts[index] : nil
                let reading = (weekday ? TrendMetric.distance : .usage).display(value, in: snapshot, daily: true)
                VStack(alignment: .leading, spacing: 5) {
                    metricRow(labels[index], reading)
                    if let value, maximum > 0 {
                        ProgressView(value: value, total: maximum).accessibilityHidden(true)
                    }
                    Text(count == data.trips ? "\(count) \(count == 1 ? "trip" : "trips")" : "\(count) of \(data.trips) trips")
                        .font(.caption).foregroundStyle(Color.detailText)
                }
                .padding(.vertical, 4).accessibilityElement(children: .combine)
            }
        }
    }
}

private struct Records: View {
    let snapshot: Snapshot

    var body: some View {
        let trips = snapshot.trips ?? [], charges = snapshot.charges ?? []
        let farthest = trips.max { ($0.km ?? 0) < ($1.km ?? 0) }
        let longest = trips.max { duration($0) < duration($1) }
        let largest = charges.max { ($0.kWh ?? 0) < ($1.kWh ?? 0) }
        let fastest = charges.max { ($0.averageKW ?? 0) < ($1.averageKW ?? 0) }
        List {
            if let trip = farthest, let km = trip.km, km > 0 {
                record("Farthest trip", quantity(snapshot.distance(km), unit: snapshot.unit), .trip(trip))
            }
            if let trip = longest, duration(trip) > 0 {
                let time = Duration.seconds(duration(trip)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
                record("Longest drive", time, .trip(trip))
            }
            if let session = largest, let added = session.kWh, added > 0 {
                record("Most energy added", quantity(added, unit: "kWh"), .charge(session))
            }
            if let session = fastest, let power = session.averageKW, power > 0 {
                record("Highest average battery power", quantity(power, unit: "kW"), .charge(session))
            }
            if (farthest?.km ?? 0) == 0, (longest.map(duration) ?? 0) == 0, (largest?.kWh ?? 0) == 0 {
                Text("No distance, driving time or charging readings yet.").foregroundStyle(Color.detailText)
            }
        }
        .navigationTitle("Personal records")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func duration(_ trip: Trip) -> Double { trip.seconds ?? Double(trip.minutes) * 60 }

    private func record(_ name: String, _ reading: String, _ entry: HistoryEntry) -> some View {
        NavigationLink {
            HistoryDetail(snapshot: snapshot, entry: entry)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(name).font(.subheadline).foregroundStyle(Color.detailText)
                Text(reading).font(.title2.weight(.semibold)).monospacedDigit()
                Text(entry.end.formatted(Date.FormatStyle(timeZone: snapshot.timeZone).month(.abbreviated).day().year()))
                    .font(.footnote).foregroundStyle(Color.detailText)
            }
            .padding(.vertical, 6)
        }
        .accessibilityIdentifier(entry.trip == nil ? "trend-record-charge" : "trend-record-trip")
    }
}
