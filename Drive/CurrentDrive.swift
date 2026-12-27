import Foundation

/// Provisional measurements belong only to the current, authenticated reading.
struct CurrentDrive: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable { case active, stale, ambiguous, unknown }

    let reported: Status
    var sampleAge: Int?
    var requestedAt: Date = .now
    var observedAt: Date? { sampleAge.map { requestedAt.addingTimeInterval(-Double($0)) } }
    var elapsedSeconds: Int?
    var distanceKm: Double?
    var speedKmH: Double?
    var batteryDrop: Int?
    var energyKWh: Double?
    var consumptionWhKm: Double?
    var energyDistanceKm: Double?
    var energySource: String?
    var regen: Regeneration?
    var acceleration: Motion?
    var braking: Motion?
    var accelerationCoverage: Double?

    struct Regeneration: Codable, Equatable, Sendable {
        let energyKWh, dischargeKWh: Double
        let sharePercent: Double?
        let coveragePercent: Double
    }

    struct Motion: Codable, Equatable, Sendable {
        let hardEvents: Int
        let meanMps2, peakMps2, p95Mps2: Double?
    }

    func age(at now: Date) -> Int? {
        guard let observedAt else { return nil }
        return Int(max(0, now.timeIntervalSince(observedAt)))
    }

    func status(at now: Date) -> Status {
        guard reported == .active, let observedAt else { return reported }
        guard now >= observedAt else { return .unknown }
        return now.timeIntervalSince(observedAt) < 60 ? .active : .stale
    }

    private struct Response: Decodable {
        let drive: CurrentDrive?
        init(from decoder: Decoder) throws {
            var fields = try ReportFields(decoder)
            drive = try fields.read("currentDrive")
            guard fields.done else { throw ReadFailure.unsupported }
        }
    }

    static func decode(_ data: Data, requestedAt: Date) throws -> Self? {
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw ReadFailure.unsupported
        }
        guard var drive = response.drive else { return nil }
        // Include transit time conservatively. A delayed reply cannot restart the freshness window.
        drive.requestedAt = requestedAt
        return drive
    }
}

extension CurrentDrive {
    init(from decoder: Decoder) throws {
        var fields = try ReportFields(decoder)
        reported = try fields.read("status")
        if reported == .active || reported == .stale {
            let seconds: Int = try fields.read("ageSeconds")
            guard (0...Int(Int32.max)).contains(seconds), (seconds < 60) == (reported == .active)
            else { throw ReadFailure.unsupported }
            sampleAge = seconds
        }
        if reported == .active {
            elapsedSeconds = try fields.optional("elapsedSeconds")
            distanceKm = try fields.optional("distanceKm")
            speedKmH = try fields.optional("speedKmH")
            batteryDrop = try fields.optional("batteryDrop")
            energyKWh = try fields.optional("energyKWh")
            consumptionWhKm = try fields.optional("consumptionWhKm")
            energyDistanceKm = try fields.optional("energyDistanceKm")
            energySource = try fields.optional("energySource")
            guard (0...Int(Int32.max)).contains(elapsedSeconds ?? 0),
                  (0...100_000_000).contains(distanceKm ?? 0), distanceKm == nil || elapsedSeconds != nil,
                  (0...500).contains(speedKmH ?? 0), (-100...100).contains(batteryDrop ?? 0)
            else { throw ReadFailure.unsupported }
            regen = try fields.optional("regen")
            acceleration = try fields.optional("acceleration")
            braking = try fields.optional("braking")
            accelerationCoverage = try fields.optional("accelerationCoverage")
            guard (acceleration == nil) == (braking == nil),
                  (acceleration == nil) == (accelerationCoverage == nil),
                  (90...100).contains(accelerationCoverage ?? 100),
                  (regen == nil && acceleration == nil) || ((elapsedSeconds ?? 0) >= 60 && (distanceKm ?? 0) >= 0.5),
                  validEnergy else { throw ReadFailure.unsupported }
        }
        guard fields.done else { throw ReadFailure.unsupported }
    }
}

private extension CurrentDrive {
    var validEnergy: Bool {
        guard let energySource else {
            return energyKWh == nil && consumptionWhKm == nil && energyDistanceKm == nil && regen == nil
        }
        guard let distanceKm, let energyKWh, abs(energyKWh) <= 100_000, abs(consumptionWhKm ?? 0) <= 100_000_000
        else { return false }
        switch energySource {
        case "rated":
            guard let covered = energyDistanceKm, let consumptionWhKm else { return false }
            // SQL uses unrounded odometers. Each published distance is rounded to the nearest metre.
            return energyKWh >= 0 && consumptionWhKm >= 0 && covered >= 1
                && covered <= distanceKm && covered + 0.001 >= distanceKm * 0.9
        case "power":
            guard let regen, abs(energyKWh - (regen.dischargeKWh - regen.energyKWh)) <= 0.0005011 else { return false }
            if regen.coveragePercent < 100 { return consumptionWhKm == nil && energyDistanceKm == nil }
            return energyDistanceKm == distanceKm && (consumptionWhKm == nil || distanceKm >= 1)
        default: return false
        }
    }
}

extension CurrentDrive.Regeneration {
    init(from decoder: Decoder) throws {
        var fields = try ReportFields(decoder)
        energyKWh = try fields.read("energyKWh")
        dischargeKWh = try fields.read("dischargeKWh")
        sharePercent = try fields.optional("sharePercent")
        coveragePercent = try fields.read("coveragePercent")
        guard fields.done, (0...100_000).contains(energyKWh), (0...100_000).contains(dischargeKWh),
              (90...100).contains(coveragePercent), (coveragePercent * 100).rounded() / 100 == coveragePercent,
              (0...100_000_000).contains(sharePercent ?? 0), sharePercent == nil || dischargeKWh >= 0.1
        else { throw ReadFailure.unsupported }
    }
}

extension CurrentDrive.Motion {
    init(from decoder: Decoder) throws {
        var fields = try ReportFields(decoder)
        hardEvents = try fields.read("hardEvents")
        meanMps2 = try fields.optional("meanMps2")
        peakMps2 = try fields.optional("peakMps2")
        p95Mps2 = try fields.optional("p95Mps2")
        guard fields.done, (0...100_000).contains(hardEvents),
              (meanMps2 == nil) == (peakMps2 == nil), p95Mps2 == nil || peakMps2 != nil,
              (0...278).contains(peakMps2 ?? 0), (0...(peakMps2 ?? 0)).contains(meanMps2 ?? 0),
              (0...(peakMps2 ?? 0)).contains(p95Mps2 ?? 0)
        else { throw ReadFailure.unsupported }
    }
}

extension Reader {
    func progressRequest(token: String?, scope: String) throws -> URLRequest {
        guard source == .history, let token else { throw ReadFailure.signIn }
        guard scope.wholeMatch(of: /[a-f0-9]{64}/) != nil else { throw ReadFailure.unsupported }
        var request = try request(token: token)
        request.setValue("1", forHTTPHeaderField: "X-Drive-Progress")
        request.setValue(scope, forHTTPHeaderField: "X-Drive-Scope")
        return request
    }

    func currentDrive(token: String, scope: String) async throws -> CurrentDrive? {
        let start = Date()
        return try await perform(progressRequest(token: token, scope: scope), token: token) { bytes, response in
            try await decodeProgress(bytes, response: response, scope: scope, requestedAt: start)
        }
    }

    func decodeProgress<Body: AsyncSequence>(_ bytes: Body, response: URLResponse, scope: String,
                                              requestedAt: Date) async throws -> CurrentDrive? where Body.Element == UInt8 {
        // A server rollback can answer a progress request with a normal dashboard or a feature denial.
        if let http = response as? HTTPURLResponse, http.url == url,
           http.statusCode == 403 || http.statusCode == 409 ||
           (http.statusCode == 200 && (http.value(forHTTPHeaderField: "X-Drive-Progress") != "1" ||
                                       http.value(forHTTPHeaderField: "X-Drive-Scope") != scope)) {
            throw ReadFailure.progressDisabled
        }
        let data = try await read(bytes, response: response, expected: url, type: "application/json", limit: 2048)
        return try CurrentDrive.decode(data, requestedAt: requestedAt)
    }
}
