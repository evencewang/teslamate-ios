import SwiftUI
import UserNotifications

enum ReportPeriod: String, CaseIterable, Identifiable, Sendable {
    case week, month, year
    var id: String { "drive.consumption." + rawValue }

    var title: String {
        switch self { case .week: "Weekly"; case .month: "Monthly"; case .year: "Annual" }
    }

    var component: Calendar.Component {
        switch self { case .week: .weekOfYear; case .month: .month; case .year: .year }
    }

    func interval(in calendar: Calendar, asOf date: Date, prior: Int = 1) -> Range<Date> {
        let start = calendar.span(component, containing: date).lowerBound
        return calendar.span(component, containing: start, offset: -prior)
    }

    func schedule(in zone: TimeZone) -> DateComponents {
        var parts = DateComponents()
        parts.calendar = Calendar(identifier: .gregorian)
        parts.timeZone = zone
        parts.minute = 0
        switch self {
        case .week: parts.weekday = 2; parts.hour = 8
        case .month: parts.day = 1; parts.hour = 9
        case .year: parts.month = 1; parts.day = 1; parts.hour = 10
        }
        return parts
    }

    func notification(in zone: TimeZone) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "\(title) driving report"
        content.body = "Open Atrium Drive to review consumption and charging."
        let trigger = UNCalendarNotificationTrigger(dateMatching: schedule(in: zone), repeats: true)
        return UNNotificationRequest(identifier: id, content: content, trigger: trigger)
    }
}

struct ReportLink: Hashable, Identifiable {
    let id = UUID()
    let period: ReportPeriod
    let asOf: Date
    var saved = false
}

final class ReportAlerts: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate, ObservableObject {
    @Published var pending: ReportLink?

    func takeReport(connection: Connection?, historyScope: String?) -> ReportLink? {
        guard let pending else { return nil }
        guard let connection, connection.source == .history, let scope = connection.reportScope else {
            self.pending = nil
            return nil
        }
        guard connection.validToken != nil, historyScope == scope else { return nil }
        self.pending = nil
        return pending
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             didReceive response: UNNotificationResponse) async {
        let notification = response.notification
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let period = ReportPeriod.allCases.first(where: { $0.id == notification.request.identifier }) else { return }
        let link = ReportLink(period: period, asOf: notification.date)
        await MainActor.run { self.pending = link }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    static func clear() {
        let ids = ReportPeriod.allCases.map(\.id)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }
}

struct ReportPreferences: View {
    @Environment(DriveStore.self) private var store
    @Environment(\.scenePhase) private var phase
    @State private var enabled: Set<String> = []
    @State private var busy = false
    @State private var denied = false
    @State private var failed = false
    let zone: TimeZone

    var body: some View {
        Section {
            ForEach(ReportPeriod.allCases) { period in
                Toggle(period.title, isOn: Binding(
                    get: { enabled.contains(period.id) },
                    set: { value in Task { await set(period, enabled: value) } }
                ))
                .disabled(busy || (store.reading?.hasArchive != true && !enabled.contains(period.id)))
            }
            if denied {
                Link("Allow alerts in iPhone Settings", destination: URL(string: UIApplication.openNotificationSettingsURLString)!)
            }
            if failed {
                Text("Couldn’t schedule this reminder. Try again.").foregroundStyle(Color.vehicleWarning)
            }
        } header: {
            Text("Report notifications")
        } footer: {
            Text("Monday at 8 AM, the first of each month at 9 AM and January 1 at 10 AM (\(zone.identifier)). Reminders continue if sign-in expires. Open the report after signing in. No readings appear on the lock screen.")
        }
        .task(id: phase) {
            guard phase == .active else { return }
            let center = UNUserNotificationCenter.current()
            denied = await center.notificationSettings().authorizationStatus == .denied
            enabled = Set(await center.pendingNotificationRequests().map(\.identifier))
        }
    }

    private func set(_ period: ReportPeriod, enabled value: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        failed = false
        let center = UNUserNotificationCenter.current()
        if !value {
            center.removePendingNotificationRequests(withIdentifiers: [period.id])
            center.removeDeliveredNotifications(withIdentifiers: [period.id])
            enabled.remove(period.id)
            return
        }
        do {
            guard try await center.requestAuthorization(options: [.alert]) else { denied = true; return }
            guard store.connection?.source == .history, store.connection?.validToken != nil,
                  store.reading?.hasArchive == true else { return }
            try await center.add(period.notification(in: zone))
            guard store.connection?.source == .history, store.connection?.validToken != nil,
                  store.reading?.hasArchive == true else { ReportAlerts.clear(); return }
            denied = false
            enabled.insert(period.id)
        } catch { failed = true }
    }
}
