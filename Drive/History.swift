import Charts
import SwiftUI

struct History: View {
    let snapshot: Snapshot
    let charging: Bool
    let complete: Bool
    let currentDrive: CurrentDrive?
    @Environment(DriveStore.self) private var store
    @State private var period: HistoryPeriod
    @State private var query: HistoryQuery
    @State private var original: HistoryPeriod?
    @State private var dates = false
    @State private var filtering = false

    init(snapshot: Snapshot, charging: Bool, complete: Bool, initialPeriod: HistoryPeriod = .week,
         focus: HistoryFocus = .all, currentDrive: CurrentDrive? = nil) {
        self.snapshot = snapshot
        self.charging = charging
        self.complete = complete
        self.currentDrive = currentDrive
        _period = State(initialValue: initialPeriod)
        _query = State(initialValue: HistoryQuery(filter: .focus(focus)))
    }

    var body: some View {
        let calendar = snapshot.historyCalendar
        // A pushed list can outlive the report snapshot that opened it.
        let useArchive = complete && (store.isDemo || (snapshot.archiveScope != nil && snapshot.archiveScope == store.archive?.scope))
        let charges = useArchive ? store.archive?.charges : snapshot.charges
        let entries = charging ? (charges ?? []).map(HistoryEntry.charge) : (snapshot.trips ?? []).map(HistoryEntry.trip)
        let span = period.bounds(in: calendar)
        let rows = complete ? query.select(entries, in: span, odometer: snapshot.odometer) : entries
        let days = snapshot.historyDays
        let partial = complete && span.map { $0.clamped(to: days) != $0 } == true
        let unavailable = partial && rows.isEmpty && span?.overlaps(days) == false
        VStack(alignment: .leading, spacing: 14) {
            if !charging, let currentDrive, query.filter == .focus(.all), span?.contains(.now) != false {
                CurrentDriveCard(drive: currentDrive, snapshot: snapshot)
            }
            if complete {
                let totals = rows.reduce(into: Rollup()) { result, row in
                    switch row {
                    case .trip(let trip): result.add(trip)
                    case .charge(let charge): result.add(charge)
                    }
                }
                summary(totals, partial: partial)
                if partial {
                    let dates = HistoryPeriod.covering(days, in: calendar).label(in: calendar)
                    Text(unavailable ? "History available \(dates)" : "Partial period · History available \(dates)")
                        .font(.footnote).foregroundStyle(Color.detailText)
                }
                if let original {
                    Button {
                        period = original
                        self.original = nil
                    } label: {
                        Label("Back to \(original.label(in: calendar))", systemImage: "arrow.uturn.backward")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("history-restore")
                }
                if query.filter != .focus(.all) {
                    Button {
                        query.filter = .focus(.all)
                    } label: {
                        HStack {
                            Text(query.filter.label(in: snapshot)).multilineTextAlignment(.leading)
                            Image(systemName: "xmark.circle.fill")
                        }
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44).contentShape(.rect)
                    }
                    .accessibilityLabel("Remove filter, \(query.filter.label(in: snapshot))")
                    .accessibilityIdentifier("history-clear-filter")
                }
                if !rows.isEmpty {
                    let interval = span ?? lifetime(entries)
                    let bins = HistoryBin.chart(rows, in: interval, calendar: calendar)
                    if bins.contains(where: { $0.sum > 0 }) {
                        HistoryChart(bins: bins, snapshot: snapshot, charging: charging) { bin in
                            if original == nil { original = period }
                            period = .covering(bin.span, in: calendar)
                        }
                        .id(interval)
                    }
                }
                if !unavailable { controls(rows.count) }
            } else {
                Text(charging ? "Recent charges" : "Recent trips")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                Text("Only the most recent records are shown.")
                    .font(.subheadline).foregroundStyle(Color.detailText)
            }

            LazyVStack(alignment: .leading, spacing: 0) {
                if rows.isEmpty && !unavailable {
                    Text(complete ? "No matches. Try a different period or filter." : "No recent records available.")
                        .foregroundStyle(Color.detailText).padding(.vertical, 12)
                }
                ForEach(rows, id: \.key) { entry in
                    NavigationLink {
                        HistoryDetail(snapshot: snapshot, entry: entry)
                    } label: {
                        row(entry)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(charging ? "charge-row" : "trip-row")
                    .overlay(alignment: .top) {
                        if entry.key != rows.first?.key { Divider().padding(.leading, 54) }
                    }
                }
            }
        }
        .padding(.vertical, 12)
        .sheet(isPresented: $dates) {
            HistoryDates(period: Binding(get: { period }, set: { period = $0; original = nil }), calendar: calendar)
        }
        .sheet(isPresented: $filtering) {
            HistoryFilters(snapshot: snapshot, charging: charging, sort: query.sort, filter: $query.filter)
                .coveredWhenInactive()
        }
    }

    private func lifetime(_ entries: [HistoryEntry]) -> Range<Date> {
        let calendar = snapshot.historyCalendar
        let first = entries.lazy.map(\.end).min() ?? .now
        return calendar.startOfDay(for: first)..<calendar.span(.day, containing: max(first, .now)).upperBound
    }

    private func summary(_ totals: Rollup, partial: Bool) -> some View {
        let measured = charging ? totals.addedCharges : totals.measuredTrips
        let count = charging ? totals.charges : totals.trips
        let amount = charging ? totals.added : snapshot.distance(totals.measuredKm)
        let unit = charging ? "kWh" : snapshot.unit
        let reading = Text(quantity(measured == 0 && (count > 0 || partial) ? nil : amount, unit: unit))
            .font(.largeTitle.weight(.semibold)).monospacedDigit().foregroundStyle(Color.primary)
        let picker = Button {
            dates = true
        } label: {
            Label(period.label(in: snapshot.historyCalendar), systemImage: "calendar")
                .font(.subheadline.weight(.medium)).multilineTextAlignment(.leading)
                .foregroundStyle(Color.accentColor)
                .frame(minHeight: 44).contentShape(.rect)
        }
        .accessibilityIdentifier("history-period")
        return VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) { reading.fixedSize(); Spacer(minLength: 8); picker.fixedSize() }
                VStack(alignment: .leading, spacing: 0) { picker; reading }
            }
            if measured < count {
                let coverage = charging ? "Energy recorded" : "Distance measured"
                Text("\(coverage) for \(measured) of \(count)")
            }
            if charging, count > 0 {
                if let cost = totals.cost {
                    Text("\(snapshot.historyCost(cost)) · \(totals.priced) of \(count) priced")
                } else {
                    Text("No recorded costs")
                }
            } else if !charging {
                if let estimated = snapshot.distance(totals.estimatedKm) {
                    Text("Est. \(quantity(estimated, unit: unit)) excluded · \(totals.estimatedTrips) of \(count)")
                }
                if let energy = totals.energyKWh, let consumption = totals.consumptionWhKm {
                    let value = HistoryMetric.consumption.display(consumption, in: snapshot)
                    let rate = quantity(value, unit: "Wh/\(unit)", precision: 0)
                    Text("Est. \(quantity(energy, unit: "kWh")) · \(rate) · \(totals.consumptionTrips) of \(count)")
                }
            }
        }
        .font(.footnote).foregroundStyle(Color.detailText)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func controls(_ count: Int) -> some View {
        let noun = charging ? "charge" : "trip"
        let heading = Text("\(count) \(noun)\(count == 1 ? "" : "s")")
            .font(.headline).accessibilityAddTraits(.isHeader).accessibilityIdentifier("history-count")
        let sort = Menu {
            Picker("Order", selection: $query.ascending) {
                Text("Ascending").tag(true)
                Text("Descending").tag(false)
            }
            Picker("Sort by", selection: $query.sort) {
                ForEach([HistoryMetric.date] + HistoryMetric.metrics(charging: charging), id: \.self) { metric in
                    Text(metric.rawValue).tag(metric)
                }
            }
        } label: {
            Label(query.sort.rawValue, systemImage: query.ascending ? "arrow.up" : "arrow.down")
                .frame(minHeight: 44).contentShape(.rect)
        }
        .accessibilityLabel("Sort by \(query.sort.rawValue), \(query.ascending ? "ascending" : "descending")")
        .accessibilityIdentifier("history-sort")
        let filter = Button {
            filtering = true
        } label: {
            Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
                .padding(.horizontal, 4)
                .frame(minHeight: 44).contentShape(.rect)
        }
        .accessibilityIdentifier("history-filter")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { heading.fixedSize(); Spacer(minLength: 0); sort.fixedSize(); filter.fixedSize() }
            VStack(alignment: .leading, spacing: 0) { heading; sort; filter }
        }
        .font(.subheadline.weight(.medium))
    }

    private func row(_ entry: HistoryEntry) -> some View {
        let charge = entry.charge
        let from = charge?.from, to = charge?.to
        let minutes = entry.minutes
        let amount = entry.trip.flatMap(snapshot.tripDistance) ?? charge?.kWh.map { quantity($0, unit: "kWh") }
        let end = entry.end
        let local = Date.FormatStyle(timeZone: snapshot.timeZone)
        let calendar = snapshot.historyCalendar
        let sameYear = calendar.isDate(end, equalTo: .now, toGranularity: .year)
        let date = local.month(.abbreviated).day()
        let day = end.formatted(sameYear ? date.weekday(.abbreviated) : date.year())
        let dateTime = "\(day) · \(end.formatted(local.hour().minute()))"
        let start = entry.key.start
        let overnight = !calendar.isDate(start, inSameDayAs: end)
        let when = Text(overnight ? "\(start.formatted(date)) → \(dateTime)" : dateTime)
            .foregroundStyle(Color.primary.opacity(0.80)).font(.footnote)
        let value = Text(amount ?? "Unavailable").font(.headline)
        let priceText = charge?.cost.map(snapshot.historyCost)
        let price = Group {
            if let priceText {
                Label(priceText, systemImage: "tag").font(.footnote.weight(.medium)).foregroundStyle(Color.detailText)
            }
        }
        let showSeconds = complete && (query.sort == .duration || query.filter.metric == .duration)
        let elapsed = showSeconds ? (entry.trip?.seconds ?? entry.charge?.seconds).map {
            Duration.seconds($0.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
        } : nil
        let timeText = elapsed ?? duration(minutes)
        let time = Text(timeText).font(.subheadline.weight(.medium))
        let levels = Group {
            if let from, let to {
                Text("\(from)% → \(to)%").font(.footnote).foregroundStyle(Color.primary.opacity(0.80))
            }
        }
        var details = [amount ?? "Unavailable", timeText]
        if let from, let to { details.append("\(from) to \(to) percent") }
        if let priceText { details.append("Cost \(priceText)") }
        let metrics = complete ? rowMetrics(entry) : []
        details.append(contentsOf: metrics)
        return HStack(spacing: 12) {
            if charging {
                ChargeRing(from: from, to: to).frame(width: 42, height: 42)
            } else {
                let hour = calendar.component(.hour, from: end)
                let minute = calendar.component(.minute, from: end)
                ZStack {
                    Circle().fill(Color.accentColor.opacity(0.09))
                    Circle().strokeBorder(Color.accentColor.opacity(0.5), lineWidth: 1.5)
                    Capsule().frame(width: 2.5, height: 12).offset(y: -5)
                        .rotationEffect(.degrees(Double(hour % 12) * 30 + Double(minute) / 2))
                    Capsule().frame(width: 2, height: 17).offset(y: -7.5)
                        .rotationEffect(.degrees(Double(minute) * 6))
                    Circle().frame(width: 4)
                }
                .foregroundStyle(Color.accentColor)
                .frame(width: 42, height: 42).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) { value; price.fixedSize() }
                            when
                        }.fixedSize()
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 4) { time; levels }.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) { value; when; time; levels; price }
                }
                ForEach(metrics, id: \.self) { Text($0).font(.footnote.weight(.medium)) }
            }
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold)).foregroundStyle(Color.detailText).accessibilityHidden(true)
        }
        .padding(.vertical, 12)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(overnight ? "Started \(start.formatted(date)), completed \(dateTime)" : "Completed \(dateTime)")
        .accessibilityValue(details.joined(separator: ", "))
    }

    private func rowMetrics(_ entry: HistoryEntry) -> [String] {
        var metrics = [query.sort]
        if let metric = query.filter.metric, metric != query.sort { metrics.append(metric) }
        return metrics.compactMap { metric in
            if metric == .cost, entry.charge?.cost == nil { return "Cost unavailable" }
            guard ![.date, .distance, .estimatedDistance, .duration, .cost, .added].contains(metric) else { return nil }
            let reading = metric.value(entry).map { metric.display($0, in: snapshot) }
            return metric.rawValue + " " + quantity(reading, unit: metric.unit(snapshot), precision: metric == .rate ? 4 : 1)
        }
    }
}

private struct ChargeRing: View {
    let from: Int?
    let to: Int?

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.09), lineWidth: 4)
            if let to {
                let end = CGFloat(to) / 100
                Circle().trim(from: 0, to: end)
                    .stroke(Color.accentColor.opacity(0.35), lineWidth: 4)
                let start = CGFloat(from ?? to) / 100
                Circle().trim(from: min(start, end), to: end)
                    .stroke(Color.accentColor, lineWidth: 4)
            }
        }
        .padding(2)
        .rotationEffect(.degrees(-90))
        .overlay {
            Image(systemName: "bolt.fill").resizable().scaledToFit().padding(12).foregroundStyle(Color.accentColor)
        }
        .accessibilityHidden(true)
    }
}

extension Snapshot {
    func historyCost(_ value: Double) -> String {
        editCosts == true ? cad(value) : value.formatted(.number.precision(.fractionLength(2...4)))
    }

    func tripDistance(_ trip: Trip) -> String? {
        if let measured = distance(trip.km) { return quantity(measured, unit: unit) }
        return distance(trip.estimatedKm).map { "Est. " + quantity($0, unit: unit) }
    }
}

private func duration(_ minutes: Int) -> String {
    minutes == 0 ? "<1 min" : Duration.seconds(60 * minutes)
        .formatted(.units(allowed: [.hours, .minutes], width: .narrow))
}

struct HistoryDetail: View {
    let snapshot: Snapshot
    let entry: HistoryEntry
    @Environment(DriveStore.self) private var store
    @Environment(\.dynamicTypeSize) private var size
    private typealias Metric = (label: String, value: String, symbol: String)

    var body: some View {
        switch entry {
        case .trip(let trip):
            details(start: trip.start, minutes: trip.minutes, metrics: tripMetrics(trip), trip: trip)
        case .charge(let original):
            let (charge, editable) = original.historyDetail(live: store.reading)
            details(start: charge.start, minutes: charge.minutes, metrics: chargeMetrics(charge, editable: editable),
                    charge: charge, editable: editable)
        }
    }

    private func details(start: Date, minutes: Int, metrics: [Metric], trip: Trip? = nil,
                         charge: Charge? = nil, editable: Bool = false) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                let format = Date.FormatStyle(timeZone: snapshot.timeZone).month(.abbreviated).day().year().hour().minute()
                VStack(alignment: .leading, spacing: 4) {
                    Text("Started \(start.formatted(format))")
                    Text("Completed \((charge?.end ?? entry.end).formatted(format))")
                }
                .font(.subheadline.weight(.medium)).foregroundStyle(Color.detailText)
                if let trip {
                    TripMapView(trip: trip).id(trip.key)
                    highlights(snapshot.tripDistance(trip), label: trip.estimatedKm == nil ? "Distance" : "Est. distance",
                               minutes: minutes)
                } else if let charge {
                    battery(charge)
                    highlights(charge.kWh.map { quantity($0, unit: "kWh", precision: 2) }, label: "Energy added",
                               minutes: minutes)
                    if editable { ChargeCost(charge: charge) }
                    else {
                        Text(snapshot.editCosts == true ? "View only. Costs can be edited on recent charges." : "View only.")
                            .font(.footnote).foregroundStyle(Color.detailText)
                    }
                }
                if !metrics.isEmpty {
                    Divider()
                    let count = size >= .xxLarge ? 1 : 2
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: count),
                              alignment: .leading, spacing: 22) {
                        ForEach(metrics, id: \.label) { metric in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 5) {
                                    Image(systemName: metric.symbol).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                                    Text(metric.label).foregroundStyle(Color.detailText)
                                }
                                .font(.footnote)
                                Text(metric.value).font(.headline).monospacedDigit()
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(metric.label)
                            .accessibilityValue(metric.value)
                        }
                    }
                }
            }
            .padding(20)
        }
        .navigationTitle(trip == nil ? "Charge details" : "Trip details")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func highlights(_ amount: String?, label: String, minutes: Int) -> some View {
        let value = amount.map {
            Text($0).font(.title.weight(.semibold)).accessibilityLabel(label).accessibilityValue($0)
        }
        let time = Label(duration(minutes), systemImage: "clock")
            .font(.title3.weight(.medium)).foregroundStyle(Color.detailText)
            .accessibilityLabel("Duration").accessibilityValue(duration(minutes))
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                if let value { value.fixedSize(); Spacer(minLength: 12) }
                time.fixedSize()
            }
            VStack(alignment: .leading, spacing: 8) { value; time }
        }
        .monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func battery(_ charge: Charge) -> some View {
        if let from = charge.from, let to = charge.to {
            let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) :
                AnyLayout(HStackLayout(spacing: 18))
            layout {
                ChargeRing(from: from, to: to)
                    .frame(width: 72, height: 72)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        Text("\(from)%").foregroundStyle(Color.detailText)
                        Image(systemName: "arrow.right").font(.title3).foregroundStyle(Color.detailText)
                        Text("\(to)%")
                    }.fixedSize()
                    VStack(alignment: .leading) {
                        Text("\(from)%").foregroundStyle(Color.detailText)
                        Image(systemName: "arrow.down").font(.title3).foregroundStyle(Color.detailText)
                        Text("\(to)%")
                    }
                }
                .font(.largeTitle.weight(.semibold)).monospacedDigit()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Battery")
            .accessibilityValue("\(from) to \(to) percent")
        } else if let from = charge.from { metricRow("Starting battery", "\(from)%") }
        else if let to = charge.to { metricRow("Ending battery", "\(to)%") }
    }

    private func tripMetrics(_ trip: Trip) -> [Metric] {
        let distance = snapshot.distance(trip.km)
        let speedUnit = snapshot.unit == "mi" ? "mph" : "km/h"
        var rows: [Metric] = []
        if let speed = snapshot.distance(trip.averageKmH) {
            rows.append(("Average speed", quantity(speed, unit: speedUnit), "speedometer"))
        }
        if let speed = snapshot.distance(trip.maxSpeedKmH) {
            rows.append(("Top speed", quantity(speed, unit: speedUnit, precision: 0), "gauge.with.dots.needle.100percent"))
        }
        if let energy = trip.energyKWh {
            rows.append(("Est. energy used", quantity(energy, unit: "kWh", precision: 2), "bolt.fill"))
            if let distance, trip.hasConsumption {
                rows.append(("Est. consumption", quantity(energy * 1000 / distance, unit: "Wh/\(snapshot.unit)", precision: 0), "leaf"))
            }
        }
        if let up = trip.ascentM { rows.append(("Ascent", elevation(up), "arrow.up.right")) }
        if let down = trip.descentM { rows.append(("Descent", elevation(down), "arrow.down.right")) }
        if let outside = trip.outsideC { rows.append(("Outside", snapshot.temperature(outside), "thermometer.medium")) }
        return rows
    }

    private func chargeMetrics(_ charge: Charge, editable: Bool) -> [Metric] {
        var rows: [Metric] = []
        if let power = charge.averageKW {
            rows.append(("Avg. battery power", quantity(power, unit: "kW"), "bolt.fill"))
        }
        if let used = charge.usedKWh {
            rows.append(("Est. grid energy", quantity(used, unit: "kWh", precision: 2), "powerplug"))
            if let added = charge.kWh, used > 0, (0...used).contains(added) {
                rows.append(("Est. efficiency", (added / used).formatted(.percent.precision(.fractionLength(0...1))), "leaf"))
            }
        }
        if !editable {
            rows.append(("Cost", charge.cost.map(snapshot.historyCost) ?? "Not recorded", "tag"))
        }
        if let range = snapshot.distance(charge.endRangeKm) {
            rows.append(("Ending range", quantity(range, unit: snapshot.unit), "gauge.with.dots.needle.100percent"))
        }
        if let projected = snapshot.distance(HistoryMetric.projected.value(.charge(charge))) {
            rows.append(("Projected range at 100%", quantity(projected, unit: snapshot.unit), "battery.100percent"))
        }
        if !editable, let rate = HistoryMetric.rate.value(.charge(charge)) {
            rows.append(("Grid cost per kWh", quantity(rate, unit: HistoryMetric.rate.unit(snapshot), precision: 4), "tag"))
        }
        if let outside = charge.outsideC { rows.append(("Outside", snapshot.temperature(outside), "thermometer.medium")) }
        return rows
    }

    private func elevation(_ meters: Int) -> String {
        let height = Measurement(value: Double(meters), unit: UnitLength.meters)
        let result = snapshot.unit == "mi" ? height.converted(to: .feet) : height
        return quantity(result.value, unit: result.unit.symbol, precision: 0)
    }

}

extension View {
    // Native menu pickers can clip a wrapped date at accessibility text sizes.
    @ViewBuilder func chartPicker(_ title: String, large: Bool) -> some View {
        if large {
            Menu {
                self.pickerStyle(.inline)
            } label: {
                HStack {
                    Text(title)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44).contentShape(.rect)
            }
        } else {
            self.pickerStyle(.menu).frame(minHeight: 44)
        }
    }

    @ViewBuilder func roomForLabels(large: Bool, start: String) -> some View {
        if large {
            self.chartScrollableAxes(.horizontal)
                .chartXVisibleDomain(length: 4)
                .chartScrollPosition(initialX: start)
        } else {
            self
        }
    }
}

struct HistoryChart: View {
    let bins: [HistoryBin]
    let snapshot: Snapshot
    let charging: Bool
    let select: (HistoryBin) -> Void
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let unit = charging ? "kWh" : snapshot.unit
        let days = snapshot.historyDays
        let names = bins.map { HistoryPeriod.covering($0.span, in: snapshot.historyCalendar).label(in: snapshot.historyCalendar) }
        let step = size.isAccessibilitySize ? 1 : (bins.count + 6) / 7
        let axis = stride(from: 0, to: names.count, by: step).map { names[$0] }
        Chart(bins.indices, id: \.self) { index in
            let bin = bins[index]
            let reading = bin.reading(in: days)
            let value = charging ? reading.amount : snapshot.distance(reading.amount)
            let coverage = bin.missing == 0 ? "" : ", \(bin.missing) missing"
            BarMark(x: .value("Period", names[index]), y: .value(unit, value ?? 0), width: .ratio(0.56))
                .cornerRadius(6)
                .foregroundStyle(Color.accentColor)
                .annotation(position: .top) {
                    if bin.missing > 0 || reading.partial { Text("—").font(.caption).accessibilityHidden(true) }
                }
                .accessibilityLabel(names[index])
                .accessibilityIdentifier("daily-reading")
                .accessibilityValue(quantity(value, unit: unit) + coverage + (reading.partial && value != nil ? ", partial" : ""))
        }
        .chartXAxis {
            AxisMarks(values: axis) { mark in
                if let name = mark.as(String.self), let index = names.firstIndex(of: name) {
                    AxisValueLabel { Text(tick(bins[index])).foregroundStyle(Color.detailText) }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) {
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 4]))
                AxisValueLabel().foregroundStyle(Color.detailText)
            }
        }
        .chartGesture { proxy in
            SpatialTapGesture().onEnded { tap in
                if let key = proxy.value(atX: tap.location.x, as: String.self), let index = names.firstIndex(of: key) {
                    select(bins[index])
                }
            }
        }
        .roomForLabels(large: size.isAccessibilitySize, start: names[max(0, names.count - 4)])
        .frame(height: size.isAccessibilitySize ? 268 : 152)
    }

    private func tick(_ bin: HistoryBin) -> String {
        let style = Date.FormatStyle(timeZone: snapshot.timeZone)
        let date = bin.span.lowerBound
        switch bin.component {
        case .day where bins.count <= 7: return date.formatted(style.weekday(size >= .xLarge ? .narrow : .abbreviated))
        case .day, .weekOfYear: return date.formatted(style.month(.defaultDigits).day())
        case .month: return date.formatted(bins.count <= 12 ? style.month(.abbreviated) : style.month(.defaultDigits).year(.twoDigits))
        default: return date.formatted(style.year())
        }
    }
}

struct HistoryDates: View {
    @Binding var period: HistoryPeriod
    let calendar: Calendar
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size
    @State private var range: Bool
    @State private var through = false
    @State private var first: Date
    @State private var last: Date

    init(period: Binding<HistoryPeriod>, calendar: Calendar) {
        _period = period
        self.calendar = calendar
        let today = calendar.startOfDay(for: .now)
        let span = period.wrappedValue.bounds(in: calendar)
        let start = min(span?.lowerBound ?? today, today)
        let end = min(span.map { calendar.startOfDay(for: $0.upperBound.addingTimeInterval(-1)) } ?? today, today)
        _first = State(initialValue: start)
        _last = State(initialValue: end)
        if case .dates = period.wrappedValue { _range = State(initialValue: start != end) }
        else { _range = State(initialValue: false) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    let layout = size >= .xxLarge ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
                    VStack(spacing: 8) {
                        layout { preset(.today, "today"); preset(.yesterday, "yesterday"); preset(.week, "week") }
                        layout { preset(.month, "month"); preset(.lifetime, "lifetime") }
                    }
                    .buttonStyle(.bordered).font(.subheadline.weight(.medium))
                    Divider()
                    Picker("Selection", selection: $range) {
                        Text("Day").tag(false)
                        Text("Range").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: range) { through = false }
                    if range {
                        layout {
                            endpoint("From", date: first, isEnd: false)
                            endpoint("Through", date: last, isEnd: true)
                        }
                    }
                    let earliest = calendar.startOfDay(for: Date(timeIntervalSince1970: 0))
                    DatePicker("Completion date", selection: selection, in: earliest...Date.now, displayedComponents: .date)
                        .datePickerStyle(.graphical).labelsHidden()
                    Text("Dates use completion time in \(calendar.timeZone.identifier).")
                        .font(.footnote).foregroundStyle(Color.detailText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
            }
            .navigationTitle("Dates").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { apply(.dates(range ? first : last, last)) }
                }
            }
        }
        .environment(\.calendar, calendar)
        .environment(\.timeZone, calendar.timeZone)
        .coveredWhenInactive()
    }

    private func preset(_ value: HistoryPeriod, _ id: String) -> some View {
        Button { apply(value) } label: {
            Text(value.label(in: calendar)).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 34)
        }
        .accessibilityIdentifier("history-" + id)
    }

    private func endpoint(_ label: String, date: Date, isEnd: Bool) -> some View {
        Button {
            through = isEnd
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.caption)
                Text(date.formatted(Date.FormatStyle(timeZone: calendar.timeZone).month(.abbreviated).day().year()))
                    .font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(8)
            .background((isEnd == through ? Color.accentColor : Color.secondary).opacity(0.12),
                        in: .rect(cornerRadius: 10))
        }
        .foregroundStyle(isEnd == through ? Color.accentColor : Color.primary)
        .accessibilityAddTraits(isEnd == through ? .isSelected : [])
    }

    private var selection: Binding<Date> {
        Binding(get: { range && !through ? first : last }, set: { date in
            let day = calendar.startOfDay(for: date)
            if !range {
                first = day
                last = day
            } else if through {
                last = day
                first = min(first, day)
            } else {
                first = day
                // Keep the same calendar month in view when the second endpoint becomes active.
                last = calendar.isDate(day, equalTo: last, toGranularity: .month) ? max(day, last) : day
                through = true
            }
        })
    }

    private func apply(_ value: HistoryPeriod) {
        period = value
        dismiss()
    }
}

private extension HistoryFilter {
    func label(in snapshot: Snapshot) -> String {
        switch self {
        case .focus(.odometer) where snapshot.odometer == nil: return HistoryFocus.missingDistance.rawValue
        case .focus(let focus): return focus.rawValue
        case .limits(let metric, let lower, let upper):
            let low = lower.map { "≥ " + metric.limitText($0, in: snapshot) }
            let high = upper.map { "≤ " + metric.limitText($0, in: snapshot) }
            return [metric.rawValue, low, high, metric.unit(snapshot)].compactMap { $0 }.joined(separator: " ")
        }
    }
}

private extension HistoryMetric {
    func limitText(_ source: Double, in snapshot: Snapshot) -> String {
        display(source, in: snapshot).formatted(.number.grouping(.never).precision(.fractionLength(0...6)))
    }
}

private struct HistoryFilters: View {
    let snapshot: Snapshot
    let charging: Bool
    @Binding var filter: HistoryFilter
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size
    @State private var metric: HistoryMetric
    @State private var minimum = ""
    @State private var maximum = ""

    init(snapshot: Snapshot, charging: Bool, sort: HistoryMetric, filter: Binding<HistoryFilter>) {
        self.snapshot = snapshot
        self.charging = charging
        _filter = filter
        if case .limits(let value, let lower, let upper) = filter.wrappedValue {
            _metric = State(initialValue: value)
            _minimum = State(initialValue: lower.map { value.limitText($0, in: snapshot) } ?? "")
            _maximum = State(initialValue: upper.map { value.limitText($0, in: snapshot) } ?? "")
        } else {
            _metric = State(initialValue: sort == .date ? (charging ? .added : .distance) : sort)
        }
    }

    var body: some View {
        let candidate = HistoryFilter.parse(metric, min: minimum, max: maximum, in: snapshot)
        let choices: [HistoryFocus] = charging ? [.priced, .unpriced, .gridRate, .efficiency, .range]
            : [.consumption, .missingDistance, .missingEnergy]
        NavigationStack {
            Form {
                Section {
                    Picker("Metric", selection: $metric) {
                        ForEach(HistoryMetric.metrics(charging: charging), id: \.self) { value in
                            Text(value.rawValue).tag(value)
                        }
                    }
                    .chartPicker(metric.rawValue, large: size.isAccessibilitySize)
                    .accessibilityIdentifier("filter-metric")
                    .onChange(of: metric) {
                        minimum = ""
                        maximum = ""
                    }
                    input("Minimum", text: $minimum, id: "filter-min")
                    input("Maximum", text: $maximum, id: "filter-max")
                } footer: {
                    if candidate == nil && (!minimum.isEmpty || !maximum.isEmpty) {
                        Text("Use numbers and keep the minimum at or below the maximum.")
                    } else {
                        Text("Set either limit or both. Records without this measurement are excluded.")
                    }
                }
                Section("Quick filters") {
                    ForEach(choices, id: \.self) { focus in
                        Button(focus.rawValue) { apply(.focus(focus)) }
                    }
                }
                if filter != .focus(.all) {
                    Button("Remove filter") { apply(.focus(.all)) }
                }
            }
            .navigationTitle("Filter").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        if let candidate { apply(candidate) }
                    }
                    .disabled(candidate == nil)
                }
            }
        }
    }

    private func input(_ title: String, text: Binding<String>, id: String) -> some View {
        let layout = size >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return layout {
            Text(title)
            HStack {
                TextField("Any", text: text).keyboardType(.numbersAndPunctuation)
                    .multilineTextAlignment(size >= .xxLarge ? .leading : .trailing)
                    .accessibilityLabel(title).accessibilityIdentifier(id)
                Text(metric.unit(snapshot)).foregroundStyle(Color.detailText)
            }
        }
    }

    private func apply(_ value: HistoryFilter) {
        filter = value
        dismiss()
    }
}
