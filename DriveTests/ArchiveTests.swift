import XCTest
@testable import Drive

final class ArchiveTests: XCTestCase {
    private static func page(offset: Int, total: Int = 520, version: Character = "a") -> HistoryPage {
        let end = min(offset + 256, total)
        let trips = (offset..<end).map {
            Trip(start: Date(timeIntervalSince1970: 1_710_000_000 - Double($0) * 3600), minutes: 10,
                 km: 3, id: $0 + 1, energyKWh: 0.6, seconds: 600)
        }
        return HistoryPage(zone: "UTC", scope: "sample", version: String(repeating: String(version), count: 64), total: total,
                           offset: offset, next: end < total ? end : nil, trips: trips, charges: [])
    }

    func testAllPagesAtOneRevisionAndReuse() async throws {
        let all = try await Archive.load(zone: "UTC", scope: "sample", cad: true, checked: .now) { Self.page(offset: $0) }
        XCTAssertEqual(all.trips.count, 520)
        XCTAssertEqual(all.trips.last?.id, 520)
        let later = Date()
        let cached = try await Archive.load(zone: "UTC", scope: "sample", cad: true, checked: later, previous: all) { offset in
            XCTAssertEqual(offset, 0)
            return Self.page(offset: offset)
        }
        XCTAssertEqual(cached.checked, later)
        XCTAssertEqual(cached.trips, all.trips)
        let empty = try await Archive.load(zone: "UTC", scope: "sample", cad: true, checked: later) {
            Self.page(offset: $0, total: 0)
        }
        XCTAssertTrue(empty.trips.isEmpty)
    }

    func testRejectInterleavedOrIncompleteData() async {
        for issue in 0...7 {
            do {
                _ = try await Archive.load(zone: "UTC", scope: "sample", cad: false, checked: .now) { offset in
                    let p = Self.page(offset: offset, version: issue == 0 && offset > 0 ? "b" : "a")
                    var trips = p.trips
                    if issue == 2 { trips[0].id = 1 }
                    if issue == 3 { trips[0].seconds = nil }
                    if issue == 6 { trips[0].estimatedKm = 1 }
                    return HistoryPage(zone: issue == 4 ? "Asia/Tokyo" : "UTC", scope: issue == 7 ? "changed" : "sample", version: p.version,
                                       total: issue == 1 && offset > 0 ? 516 : p.total,
                                       offset: offset, next: issue == 5 ? nil : p.next, trips: trips, charges: [])
                }
                XCTFail("Accepted bad page \(issue)")
            } catch { XCTAssertTrue(error is ReadFailure) }
        }
    }

    func testWireContract() throws {
        let reader = try Reader(address: "cars.example.org", source: .history)
        let request = try reader.historyRequest(offset: 256, token: "fixture")
        XCTAssertEqual(request.url, reader.url)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Drive-Archive"), "256")
        XCTAssertNil(request.httpBody)
        XCTAssertThrowsError(try reader.historyRequest(offset: 1, token: "fixture"))
        XCTAssertThrowsError(try reader.historyRequest(offset: 0, token: nil))
        XCTAssertThrowsError(try Reader(address: reader.host, source: .standard).historyRequest(offset: 0, token: "fixture"))
        let stamp = String(repeating: "a", count: 64)
        let json = """
            {"zone":"UTC","offset":0,"next":null,"version":"\(stamp)","scope":"\(stamp)","total":1,"trips":[],
             "charges":[{"id":7,"start":1710000000.125,"minutes":10,"seconds":600,"kWh":3.5,"from":12,"to":56,"endRangeKm":300.4}]}
            """
        let result = try HistoryPage.decode(Data(json.utf8))
        XCTAssertEqual(result.charges.first?.endRangeKm, 300.4)
        XCTAssertEqual(result.charges.first?.end.timeIntervalSince1970, 1710000600.125)
        for bad in [json.replacingOccurrences(of: stamp, with: "abc"),
                    json.replacingOccurrences(of: "UTC", with: "no-time-zone"), "{}"] {
            XCTAssertThrowsError(try HistoryPage.decode(Data(bad.utf8)))
        }
    }

    @MainActor func testRevocationWinsOverPendingRefresh() async throws {
        let vault = Vault(account: UUID().uuidString)
        defer { try? vault.delete() }
        let account = Connection(host: "cars.example.org", source: .history, token: "fixture",
                                 expires: .now.addingTimeInterval(3600), summary: Snapshot.demo().summary, checkedAt: .now)
        try vault.save(account)
        weak var target: DriveStore?
        let store = DriveStore(vault: vault) { _, token in
            target?.rejectedSession(try XCTUnwrap(token))
            return Snapshot.demo()
        }
        target = store
        let generation = store.sessionID
        store.rejectedSession("different")
        XCTAssertEqual(store.sessionID, generation)
        await store.refresh()
        XCTAssertTrue(store.needsSignIn)
        XCTAssertNotEqual(store.sessionID, generation)
        XCTAssertNil(store.connection?.token)
        XCTAssertNil(store.reading?.trips)
        XCTAssertNil(try vault.load()?.token)
    }

    @MainActor func testOfflineHistoryDiscardedWhenEnabledCarChanges() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = HistoryFile(directory: folder)
        let vault = Vault(account: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder); try? vault.delete() }
        let snapshot = Snapshot.demo()
        let key = Archive.newKey()
        try file.save(Archive.sample(snapshot), key: key)
        try vault.save(Connection(host: "cars.example.org", source: .history, token: "fixture",
                                  expires: .now.addingTimeInterval(3600), summary: snapshot.summary,
                                  checkedAt: .now, historyKey: key))
        let store = DriveStore(vault: vault, historyFile: file) { _, _ in
            var other = snapshot
            other.hasArchive = true
            other.archiveScope = String(repeating: "d", count: 64)
            return other
        }
        XCTAssertNotNil(store.history)
        await store.refresh()
        XCTAssertNil(store.history)
        XCTAssertNil(try vault.load()?.historyKey)
        XCTAssertThrowsError(try file.load(key: key))
    }

    @MainActor func testOfflineHistoryRetainsAutomaticTemperatureWithoutLiveReadings() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = HistoryFile(directory: folder)
        let key = Archive.newKey()
        var live = Snapshot.demo()
        live.vehicle?.temperatureUnit = "F"
        var copy = Archive.sample(live)
        copy.temperatureUnit = live.vehicle?.temperatureUnit
        try file.save(copy, key: key)
        let history = try file.load(key: key).applying(to: live.summary)
        XCTAssertEqual(history.temperature(1), quantity(33.8, unit: "°F"))
        XCTAssertNil(history.vehicle?.outsideC)
        XCTAssertNil(history.vehicle?.locked)
        XCTAssertNil(history.summary.vehicle)
        XCTAssertEqual(history.displaying(distance: "", temperature: "C", pressure: "").temperature(1), quantity(1, unit: "°C"))
    }

    @MainActor func testOfflineIsOptInEncryptedAndClearedOnExpiry() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = HistoryFile(directory: folder)
        let vault = Vault(account: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder); try? vault.delete() }
        let snapshot = Snapshot.demo()
        let copy = Archive.sample(snapshot)
        let key = Archive.newKey()
        try file.save(copy, key: key)
        XCTAssertThrowsError(try file.load(key: Archive.newKey()))
        XCTAssertEqual(try file.load(key: key).trips.count, copy.trips.count)
        XCTAssertTrue(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        var account = Connection(host: "cars.example.org", source: .history, token: "fixture",
                                 expires: .now.addingTimeInterval(3600), summary: snapshot.summary, checkedAt: .now)
        try vault.save(account)
        XCTAssertNil(DriveStore(vault: vault, historyFile: file).history)
        account.historyKey = key
        try vault.save(account)
        let store = DriveStore(vault: vault, historyFile: file) { _, _ in throw ReadFailure.signIn }
        XCTAssertEqual(store.history?.charges?.count, copy.charges.count)
        XCTAssertNil(store.reading?.charges)
        XCTAssertNil(store.reading?.editCosts)
        await store.resume()
        XCTAssertNil(store.history)
        XCTAssertNil(try vault.load()?.historyKey)
        XCTAssertThrowsError(try file.load(key: key))
    }
}
