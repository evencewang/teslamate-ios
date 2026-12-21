import XCTest
@testable import Drive

final class CurrentDriveTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_740_000_000)
    private let scope = String(repeating: "b", count: 64)
    private let active = #"{"status":"active","ageSeconds":5,"elapsedSeconds":125,"speedKmH":0,"distanceKm":1.4,"batteryDrop":-1,"energySource":"rated","energyDistanceKm":1.3,"energyKWh":0.2,"consumptionWhKm":153.8}"#

    private func progress(_ object: String) throws -> CurrentDrive? {
        try CurrentDrive.decode(Data("{\"currentDrive\":\(object)}".utf8), requestedAt: now)
    }

    func testObservationExpiresIndependentlyOfRecordedProgress() throws {
        let drive = try XCTUnwrap(progress(active))
        XCTAssertEqual(drive.speedKmH, 0)
        XCTAssertEqual(drive.batteryDrop, -1)
        XCTAssertEqual(drive.energyDistanceKm, 1.3)
        XCTAssertEqual(drive.status(at: now.addingTimeInterval(54.999)), .active)
        XCTAssertEqual(drive.status(at: now.addingTimeInterval(55)), .stale)
        XCTAssertEqual(drive.age(at: now.addingTimeInterval(90)), 95)
        XCTAssertEqual(drive.elapsedSeconds, 125)
        XCTAssertEqual(drive.status(at: now.addingTimeInterval(-6)), .unknown)
        XCTAssertNil(try progress("null"))
        XCTAssertEqual(try progress(#"{"status":"stale","ageSeconds":60}"#)?.reported, .stale)
        XCTAssertEqual(try progress(#"{"status":"ambiguous"}"#)?.reported, .ambiguous)
        XCTAssertEqual(try progress(#"{"status":"unknown"}"#)?.reported, .unknown)
        let first = try XCTUnwrap(progress(#"{"status":"active","ageSeconds":0,"elapsedSeconds":0}"#))
        XCTAssertNil(first.distanceKm)
        XCTAssertNil(first.speedKmH)
        XCTAssertNil(first.energyKWh)
    }

    func testRejectsContradictoryPrivateOrMalformedFields() {
        for value in [
            #"{}"#, #"{"status":"active"}"#, #"{"status":"active","ageSeconds":60}"#,
            #"{"status":"unknown","driveId":1}"#, #"{"status":"ambiguous","speedKmH":0}"#,
            #"{"status":"stale","ageSeconds":55}"#, #"{"status":"stale","ageSeconds":60,"distanceKm":2}"#,
            #"{"status":"active","ageSeconds":0,"position":{}}"#,
            #"{"status":"active","ageSeconds":0,"date":0}"#,
            #"{"status":"active","ageSeconds":0,"batteryDrop":-101}"#,
            #"{"status":"active","ageSeconds":0,"speedKmH":501}"#,
            #"{"status":"active","ageSeconds":0,"energyKWh":123}"#,
            active.replacingOccurrences(of: "1.3", with: "1.1"),
            active.replacingOccurrences(of: "1.3", with: "2.1")
        ] { XCTAssertThrowsError(try progress(value)) }
        for body in ["{}", #"{"currentDrive":null,"id":42}"#] {
            XCTAssertThrowsError(try CurrentDrive.decode(Data(body.utf8), requestedAt: now))
        }
    }

    func testMotionNeedsIndependentCoverageAndAllowsRecoveryAboveDischarge() throws {
        let data = #"{"status":"active","ageSeconds":2,"elapsedSeconds":120,"distanceKm":1.5,"speedKmH":0,"energyKWh":-0.3,"consumptionWhKm":-200,"energyDistanceKm":1.5,"energySource":"power","regen":{"energyKWh":0.6,"dischargeKWh":0.3,"sharePercent":200,"coveragePercent":100},"acceleration":{"hardEvents":12,"meanMps2":5,"peakMps2":5,"p95Mps2":5},"braking":{"hardEvents":12,"meanMps2":5,"peakMps2":5,"p95Mps2":5},"accelerationCoverage":100}"#
        let observed = try XCTUnwrap(progress(data))
        XCTAssertEqual(observed.regen?.sharePercent, 200)
        XCTAssertEqual(observed.consumptionWhKm, -200)
        XCTAssertEqual(observed.acceleration?.p95Mps2, 5)
        XCTAssertEqual(observed.braking?.hardEvents, 12)
        let partial = data.replacingOccurrences(of: #""consumptionWhKm":-200,"energyDistanceKm":1.5,"#, with: "")
            .replacingOccurrences(of: #""coveragePercent":100"#, with: #""coveragePercent":90"#)
        XCTAssertNil(try progress(partial)?.consumptionWhKm)
        XCTAssertEqual(try progress(partial)?.energyKWh, -0.3)
        let steady = #"{"status":"active","ageSeconds":0,"elapsedSeconds":60,"distanceKm":0.5,"accelerationCoverage":90,"acceleration":{"hardEvents":0},"braking":{"hardEvents":0}}"#
        XCTAssertEqual(try progress(steady)?.acceleration?.hardEvents, 0)
        XCTAssertNil(try progress(steady)?.acceleration?.peakMps2)
        XCTAssertNil(try progress(steady)?.regen)
        for pair in [("elapsedSeconds\":120", "elapsedSeconds\":59"), ("dischargeKWh\":0.3", "dischargeKWh\":0.09"),
                     ("coveragePercent\":100", "coveragePercent\":99.99"), ("accelerationCoverage\":100", "accelerationCoverage\":89.99"),
                     ("p95Mps2\":5", "p95Mps2\":7"), ("-0.3", "-1.2"), ("hardEvents\":12", "carId\":12")] {
            XCTAssertThrowsError(try progress(data.replacingOccurrences(of: pair.0, with: pair.1)))
        }
    }

    func testProgressRequiresVerifiedHistoryAndHasNoWriteHeaders() async throws {
        let reader = try Reader(address: "car.example.org", source: .history)
        let request = try reader.progressRequest(token: "example", scope: scope)
        XCTAssertEqual(request.url, reader.url)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "CF_Authorization=example")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Drive-Progress"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Drive-Scope"), scope)
        for key in ["Authorization", "X-Drive-Cost", "X-Drive-Report", "X-Drive-Consumption", "X-Drive-Archive"] {
            XCTAssertNil(request.value(forHTTPHeaderField: key))
        }
        XCTAssertThrowsError(try reader.progressRequest(token: nil, scope: scope))
        XCTAssertThrowsError(try reader.progressRequest(token: "example", scope: "invalid"))
        let standard = try Reader(address: reader.host, source: .standard)
        XCTAssertThrowsError(try standard.progressRequest(token: "example", scope: scope))
        let payload = "{\"currentDrive\":\(active)}"
        for (scopeHeader, capability, size, valid) in [(scope,"1",0,true), (scope,"0",0,false),
                                                        (String(repeating: "a", count: 64),"1",0,false), (scope,"1",2048,false)] {
            let headers = ["Content-Type":"application/json","X-Drive-Progress":capability,"X-Drive-Scope":scopeHeader]
            let response = try XCTUnwrap(HTTPURLResponse(url: reader.url, statusCode: 200, httpVersion: nil, headerFields: headers))
            let body = payload + String(repeating: " ", count: size)
            let bytes = AsyncStream<UInt8> { stream in
                for b in body.utf8 { stream.yield(b) }
                stream.finish()
            }
            do {
                let result = try await reader.decodeProgress(bytes, response: response, scope: scope, requestedAt: now)
                XCTAssertTrue(valid)
                XCTAssertEqual(result, try progress(active))
            } catch ReadFailure.unsupported { XCTAssertEqual(size, 2048) }
            catch ReadFailure.progressDisabled { XCTAssertFalse(valid); XCTAssertEqual(size, 0) }
        }
    }

    func testOptionalProgressDenialRediscoveryAndActualLoginExpiry() async throws {
        let reader = try Reader(address: "car.example.org", source: .history)
        for code in [200, 401, 403, 409] {
            let response = try XCTUnwrap(HTTPURLResponse(url: reader.url, statusCode: code, httpVersion: nil,
                                                          headerFields: ["Content-Type": "application/json"]))
            let bytes = AsyncStream<UInt8> { $0.finish() }
            do {
                _ = try await reader.decodeProgress(bytes, response: response, scope: scope, requestedAt: now)
                XCTFail("Unverified response")
            } catch ReadFailure.signIn { XCTAssertEqual(code, 401) }
            catch ReadFailure.progressDisabled { XCTAssertNotEqual(code, 401) }
        }
    }

    @MainActor func testProgressRollbackLeavesOwnerHistoryAndSessionIntact() async throws {
        let vault = Vault(account: UUID().uuidString)
        defer { try? vault.delete() }
        var snapshot = Snapshot.demo()
        snapshot.hasArchive = true
        snapshot.hasCurrentDrive = true
        snapshot.archiveScope = scope
        let key = Archive.newKey()
        try vault.save(Connection(host: "car.example.org", source: .history, token: "example",
                                  expires: .now.addingTimeInterval(600), historyKey: key, reportScope: scope))
        var calls = 0
        let store = DriveStore(vault: vault) { _, _ in calls += 1; return snapshot }
        await store.refresh()
        await store.refreshProgress { _, _, _ in try self.progress(self.active) }
        XCTAssertNotNil(store.reading?.currentDrive)
        await store.refreshProgress { _, _, _ in throw ReadFailure.progressDisabled }
        await store.refreshProgress { _, _, _ in XCTFail("repeated disabled request"); return nil }
        XCTAssertEqual(calls, 2)
        XCTAssertNil(store.reading?.currentDrive)
        XCTAssertNil(store.reading?.hasCurrentDrive)
        XCTAssertEqual(store.connection?.validToken, "example")
        XCTAssertEqual(try vault.load()?.historyKey, key)
        await store.refresh()
        await store.refreshProgress { _, _, _ in throw ReadFailure.signIn }
        XCTAssertTrue(store.needsSignIn)
        XCTAssertNil(store.connection?.validToken)
        XCTAssertNil(store.connection?.historyKey)
    }

    @MainActor func testOnlyClosureRefreshesCompletedActivityAndNoProgressIsSaved() async throws {
        let vault = Vault(account: UUID().uuidString)
        defer { try? vault.delete() }
        var snapshot = Snapshot.demo()
        snapshot.hasArchive = true
        snapshot.hasCurrentDrive = true
        snapshot.archiveScope = scope
        let drive = try XCTUnwrap(progress(active))
        try vault.save(Connection(host: "car.example.org", source: .history, token: "example",
                                  expires: .now.addingTimeInterval(500)))
        var calls = 0
        let store = DriveStore(vault: vault) { _, _ in
            calls += 1
            if calls == 2 { throw ReadFailure.offline }
            if calls == 3 { snapshot.trips?.insert(Trip(start: .now.addingTimeInterval(-125), minutes: 2, km: 1.4), at: 0) }
            return snapshot
        }
        await store.refresh()
        let completed = snapshot.trips?.count
        let before = store.checkedAt
        await store.refreshProgress { _, _, scope in
            XCTAssertEqual(scope, self.scope)
            return drive
        }
        XCTAssertEqual(store.reading?.currentDrive, drive)
        XCTAssertEqual(store.reading?.trips?.count, completed)
        XCTAssertEqual(before, store.checkedAt)
        let reading = try XCTUnwrap(store.reading)
        let copy = Archive.sample(snapshot)
        XCTAssertNil(copy.applying(to: reading).currentDrive)
        XCTAssertNil(reading.summary.currentDrive)
        XCTAssertNil(reading.summary.hasCurrentDrive)
        XCTAssertNil(try vault.load()?.summary?.currentDrive)
        await store.refreshProgress { _, _, _ in throw ReadFailure.offline }
        XCTAssertEqual(store.reading?.currentDrive, drive)
        XCTAssertEqual(calls, 1)
        await store.refreshProgress { _, _, _ in nil }
        XCTAssertNil(store.reading?.currentDrive)
        XCTAssertEqual(store.reading?.trips?.count, completed)
        XCTAssertEqual(calls, 2)
        await store.refreshProgress { _, _, _ in nil }
        XCTAssertEqual(store.reading?.trips?.count, (completed ?? 0) + 1)
        await store.refreshProgress { _, _, _ in nil }
        XCTAssertEqual(calls, 3)
        await store.refreshProgress { _, _, _ in
            store.disconnect()
            return drive
        }
        XCTAssertNil(store.reading)
        XCTAssertNil(store.connection)
    }
}
