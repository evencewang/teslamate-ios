import XCTest
@testable import Drive

final class VaultTests: XCTestCase {
    func testOnlyTheSummarySurvivesAndDisconnectClearsIt() throws {
        let vault = Vault(account: UUID().uuidString)
        defer { try? vault.delete() }
        XCTAssertNil(try vault.load())
        let demo = Snapshot.demo()
        var saved = Connection(host: "cars.example.com", source: .history,
                               token: "demo", expires: .now.addingTimeInterval(3600))
        saved.update(with: demo, at: .now)
        XCTAssertEqual(saved.summary, demo.summary)
        saved.summary = demo
        try vault.save(saved)
        let restored = try XCTUnwrap(vault.load())
        XCTAssertEqual(restored.summary, demo.summary)
        XCTAssertEqual(restored.validToken, "demo")
        saved.expires = nil
        XCTAssertEqual(saved.validToken, "demo")
        try vault.save(saved)
        XCTAssertNil(try vault.load()?.token)
        saved.expires = .distantPast
        try vault.save(saved)
        XCTAssertNil(try vault.load()?.token)
        try vault.delete()
        XCTAssertNil(try vault.load())
    }

    @MainActor func testSwitchingAndOfflineRestore() async throws {
        let vault = Vault(account: UUID().uuidString)
        defer { try? vault.delete() }
        let sample = Snapshot.demo()
        let store = DriveStore(vault: vault) { reader, _ in
            guard reader.source == .standard else { throw ReadFailure.unsupported }
            return sample.summary
        }
        store.address = "cars.example.com"
        await store.refresh(interactive: true)
        XCTAssertEqual(store.reading, sample.summary)
        await store.refresh(switchingTo: .history)
        XCTAssertEqual(store.source, .standard)
        XCTAssertEqual(try vault.load()?.source, .standard)
        XCTAssertNotNil(store.message)

        let updated = DriveStore(vault: vault) { reader, _ in
            XCTAssertEqual(reader.source, .history)
            return sample
        }
        await updated.refresh(switchingTo: .history)
        XCTAssertEqual(updated.source, .history)
        XCTAssertEqual(updated.reading, sample)
        XCTAssertEqual(try vault.load()?.summary, sample.summary)
        let offline = DriveStore(vault: vault) { _, _ in throw ReadFailure.offline }
        await offline.resume()
        XCTAssertEqual(offline.source, .history)
        XCTAssertEqual(offline.reading, sample.summary)
        XCTAssertNotNil(offline.message)
        offline.disconnect()
        XCTAssertNil(try vault.load())
    }

    @MainActor func testExpiredSessionAndCancelledSignInPreserveTheNotice() async throws {
        let vault = Vault(account: UUID().uuidString)
        defer { try? vault.delete() }
        let saved = Connection(host: "cars.example.com", source: .standard,
                               token: "synthetic", expires: .now.addingTimeInterval(3600),
                               summary: Snapshot.demo().summary, checkedAt: .now)
        try vault.save(saved)
        let store = DriveStore(vault: vault) { _, _ in throw ReadFailure.signIn }
        await store.resume()
        XCTAssertTrue(store.needsSignIn)
        XCTAssertNil(store.signInURL)
        XCTAssertNil(try vault.load()?.token)
        await store.refresh(interactive: true)
        XCTAssertEqual(store.signInURL?.host(), "cars.example.com")
        store.signInURL = nil
        XCTAssertNotNil(store.message)
        XCTAssertTrue(store.needsSignIn)
        XCTAssertNotNil(store.reading)
    }

    @MainActor func testDemoLeavesNoSavedConnection() throws {
        let vault = Vault(account: UUID().uuidString)
        let store = DriveStore(vault: vault)
        store.demo()
        XCTAssertTrue(store.isDemo)
        XCTAssertEqual(store.reading?.battery, 74)
        XCTAssertNil(try vault.load())
        store.disconnect()
        XCTAssertNil(store.reading)
        XCTAssertNil(try vault.load())
    }
}
