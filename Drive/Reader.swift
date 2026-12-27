import Foundation

enum Source: String, Codable, CaseIterable, Sendable {
    case standard, history
}

enum ReadFailure: Error {
    case address, signIn, offline, unavailable, unsupported, multipleVehicles, progressDisabled
}

enum CostFailure: Error {
    case conflict, signIn, unconfirmed, unavailable
}

struct TrackPoint: Equatable, Sendable {
    let latitude: Double
    let longitude: Double
}

private extension TrackPoint {
    init?(lat: String?, lon: String?) {
        guard let lat, let lon, let latitude = Double(lat), let longitude = Double(lon),
              latitude.isFinite, (-90...90).contains(latitude),
              longitude.isFinite, (-180...180).contains(longitude) else { return nil }
        self.init(latitude: latitude, longitude: longitude)
    }
}

struct Reader: Sendable {
    let host: String
    let source: Source
    let url: URL

    init(address: String, source: Source) throws {
        guard address.utf8.count <= 266, address.utf8.allSatisfy({ $0 < 128 }),
              let match = address.lowercased().wholeMatch(of: /(?:https:\/\/)?([a-z0-9.-]+)(?::443)?\/?/)
        else { throw ReadFailure.address }
        let domain = String(match.1)
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        let path = source == .standard ? "/?locale=en" : "/mobile/v1/snapshot"
        guard domain.count <= 253, labels.count > 1,
              labels.last?.wholeMatch(of: /[a-z]{2,63}/) != nil,
              labels.allSatisfy({ (1...63).contains($0.count) && $0.first != "-" && $0.last != "-" }),
              let endpoint = URL(string: "https://" + domain + path), endpoint.host() == domain
        else { throw ReadFailure.address }
        host = domain
        self.source = source
        url = endpoint
    }

    private var contentType: String { source == .standard ? "text/html" : "application/json" }

    private func routeURL(_ id: Int) throws -> URL {
        guard source == .history, (1...Int(Int32.max)).contains(id),
              let endpoint = URL(string: "https://\(host)/drive/\(id)/gpx")
        else { throw ReadFailure.unsupported }
        return endpoint
    }

    func request(token: String?, tripID: Int? = nil) throws -> URLRequest {
        let endpoint = try tripID.map(routeURL) ?? url
        if tripID != nil && token == nil { throw ReadFailure.signIn }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        // TeslaMate routes its XML export through the HTML browser pipeline.
        request.setValue(tripID == nil ? contentType : "application/xml, text/html", forHTTPHeaderField: "Accept")
        if let token, !token.hasPrefix(AtriumLogin.prefix) {
            guard token.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil else { throw ReadFailure.signIn }
            request.setValue("CF_Authorization=" + token, forHTTPHeaderField: "Cookie")
        }
        return request
    }

    func fetch(token: String?) async throws -> Snapshot {
        try await perform(request(token: token), token: token, decode: decode)
    }

    func costRequest(_ charge: Charge, cents: Int, token: String?) throws -> URLRequest {
        guard source == .history, let token else { throw CostFailure.signIn }
        guard let id = charge.id, (1...Int(Int32.max)).contains(id), (0...999_999).contains(cents),
              charge.start.timeIntervalSince1970 > 0, charge.start.timeIntervalSinceNow < 300,
              charge.hasWholeCentCost, (-100_000_000...100_000_000).contains(charge.cost ?? 0) else { throw CostFailure.unavailable }
        var patch = try request(token: token)
        patch.httpMethod = "PATCH"
        patch.setValue("application/json", forHTTPHeaderField: "Content-Type")
        patch.setValue("CAD", forHTTPHeaderField: "X-Drive-Cost")
        let previous: Any = charge.cost.map { Int64(($0 * 100).rounded()) as Any } ?? NSNull()
        patch.httpBody = try JSONSerialization.data(withJSONObject: [
            "chargeID": id, "startMicros": Int64((charge.start.timeIntervalSince1970 * 1_000_000).rounded()),
            "previousCents": previous, "totalCents": cents
        ])
        return patch
    }

    func saveCost(_ charge: Charge, cents: Int, token: String?) async throws {
        let patch = try costRequest(charge, cents: cents, token: token)
        do { try await perform(patch, token: token) { _, response in try confirmCost(response) } }
        catch ReadFailure.signIn { throw CostFailure.signIn }
        catch is ReadFailure { throw CostFailure.unavailable }
        catch is MobileFailure { throw CostFailure.unavailable }
    }

    func confirmCost(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.url == url else { throw CostFailure.unconfirmed }
        switch http.statusCode {
        case 204: return
        case 409: throw CostFailure.conflict
        case 302, 401, 403: throw CostFailure.signIn
        case 400, 404, 405: throw CostFailure.unavailable
        default: throw CostFailure.unconfirmed
        }
    }

    func route(tripID: Int, token: String?) async throws -> [TrackPoint] {
        try await perform(request(token: token, tripID: tripID), token: token) { bytes, response in
            try await decodeRoute(bytes, response: response, tripID: tripID)
        }
    }

    func lastPosition(token: String?) async throws -> TrackPoint? {
        guard let token else { throw ReadFailure.signIn }
        let dashboard = try Reader(address: host, source: .standard)
        return try await dashboard.perform(dashboard.request(token: token), token: token, decode: dashboard.decodePosition)
    }

    func perform<Value>(_ original: URLRequest, token: String?,
                        decode: (URLSession.AsyncBytes, URLResponse) async throws -> Value) async throws -> Value {
        if let token, token.hasPrefix(AtriumLogin.prefix) {
            return try await AtriumSession.shared.authorized(original, handle: token, host: AtriumHosts.configured?.mobile) {
                try await transmit($0, decode: decode)
            }
        }
        return try await transmit(original, decode: decode)
    }

    func trialSnapshot(_ grant: AtriumGrant) async throws -> Snapshot {
        guard host == AtriumHosts.configured?.mobile, source == .history else { throw LoginFailure.connection }
        var trial = try request(token: nil)
        trial.setValue("Bearer " + grant.access, forHTTPHeaderField: "Authorization")
        return try await transmit(trial, decode: decode)
    }

    private func transmit<Value>(_ request: URLRequest,
                                 decode: (URLSession.AsyncBytes, URLResponse) async throws -> Value) async throws -> Value {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = request.httpMethod == "POST" ? 32 : 25
        let session = URLSession(configuration: config, delegate: ReadDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            if request.value(forHTTPHeaderField: "Authorization") != nil, response.url == request.url,
               (response as? HTTPURLResponse)?.statusCode == 401 { throw MobileFailure.rejected }
            return try await decode(bytes, response)
        } catch let failure as MobileFailure { throw failure }
        catch let failure as ReportFailure {
            throw failure
        } catch let failure as CostFailure {
            throw failure
        } catch where request.httpMethod == "PATCH" {
            // A dropped response does not establish whether the database committed the update.
            throw CostFailure.unconfirmed
        } catch let failure as ReadFailure {
            throw failure
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                throw ReadFailure.offline
            case .userAuthenticationRequired, .userCancelledAuthentication:
                throw ReadFailure.signIn
            default: throw ReadFailure.unavailable
            }
        } catch {
            throw ReadFailure.unavailable
        }
    }

    func read<Body: AsyncSequence>(_ body: Body, response: URLResponse, expected: URL,
                                           type: String, limit: Int) async throws -> Data where Body.Element == UInt8 {
        guard let http = response as? HTTPURLResponse, http.url == expected else { throw ReadFailure.unsupported }
        switch http.statusCode {
        case 200: break
        case 401, 403: throw ReadFailure.signIn
        case 302:
            var policy = AccessPolicy(resource: url)
            guard let location = http.value(forHTTPHeaderField: "Location"),
                  policy.destination(url, method: "GET") == .resource,
                  policy.destination(URL(string: location), method: "GET") == .issuer
            else { throw ReadFailure.unsupported }
            throw ReadFailure.signIn
        case 300..<500: throw ReadFailure.unsupported
        default: throw ReadFailure.unavailable
        }
        guard http.mimeType == type, http.expectedContentLength <= limit else { throw ReadFailure.unsupported }
        var data = Data()
        for try await byte in body {
            guard data.count < limit else { throw ReadFailure.unsupported }
            data.append(byte)
        }
        return data
    }

    func decodeRoute<Body: AsyncSequence>(_ body: Body, response: URLResponse, tripID: Int) async throws -> [TrackPoint]
    where Body.Element == UInt8 {
        let data = try await read(body, response: response, expected: routeURL(tripID),
                                  type: "application/xml", limit: 16 * 1_048_576)
        return try GPX().parse(data)
    }

    func decode<Body: AsyncSequence>(_ body: Body, response: URLResponse) async throws -> Snapshot
    where Body.Element == UInt8 {
        var result = try snapshot(await read(body, response: response, expected: url, type: contentType,
                                             limit: source == .standard ? 1_048_576 : 32_768))
        if source == .history, let http = response as? HTTPURLResponse {
            if http.value(forHTTPHeaderField: "X-Drive-Cost") == "CAD" { result.editCosts = true }
            if http.value(forHTTPHeaderField: "X-Drive-Archive") == "1",
               let scope = http.value(forHTTPHeaderField: "X-Drive-Scope"), scope.wholeMatch(of: /[a-f0-9]{64}/) != nil {
                result.archiveScope = scope
                result.hasArchive = true
                if http.value(forHTTPHeaderField: "X-Drive-Progress") == "1" { result.hasCurrentDrive = true }
                if http.value(forHTTPHeaderField: "X-Drive-Consumption") == "1" { result.hasReports = true }
                if http.value(forHTTPHeaderField: "X-Drive-Saved") == "1" { result.hasSavedReports = true }
                if http.value(forHTTPHeaderField: "X-Drive-Advice") == "1" {
                    result.hasAdvice = true
                    if http.value(forHTTPHeaderField: "X-Drive-Analysis") == "1" {
                        result.hasAnalysis = true
                        if http.value(forHTTPHeaderField: "X-Drive-Reanalyze") == "1" { result.canReanalyze = true }
                    }
                }
            }
        }
        return result
    }

    func decodePosition<Body: AsyncSequence>(_ body: Body, response: URLResponse) async throws -> TrackPoint?
    where Body.Element == UInt8 {
        guard source == .standard else { throw ReadFailure.unsupported }
        let data = try await read(body, response: response, expected: url, type: contentType, limit: 1_048_576)
        _ = try snapshot(data) // Apply the same single-vehicle and dashboard checks before reading the hidden field.
        let html = String(decoding: data, as: UTF8.self)
        let inputs = html.matches(of: /<input\b[^<>]*\sid=["']position_[0-9]+["'][^<>]*>/)
        guard inputs.count <= 1 else { throw ReadFailure.multipleVehicles }
        guard let input = inputs.first,
              let value = input.output.firstMatch(of: /\svalue=["']([^"']*)["']/) else { return nil }
        let parts = value.1.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw ReadFailure.unsupported }
        if parts[0].isEmpty && parts[1].isEmpty { return nil }
        guard let point = TrackPoint(lat: String(parts[0]), lon: String(parts[1])) else { throw ReadFailure.unsupported }
        return point
    }

    private func snapshot(_ data: Data) throws -> Snapshot {
        do {
            return try source == .standard ? StandardDashboard.decode(data) : Snapshot.decode(data)
        } catch StandardDashboard.Failure.multipleVehicles {
            throw ReadFailure.multipleVehicles
        } catch {
            throw ReadFailure.unsupported
        }
    }
}

private final class GPX: NSObject, XMLParserDelegate {
    private var path: [String] = []
    private var foundSegment = false
    private var points: [TrackPoint] = []

    func parse(_ data: Data) throws -> [TrackPoint] {
        // TeslaMate emits UTF-8 without a DTD. Reject declarations before XMLParser can expand entities.
        guard !data.contains(0), data.range(of: Data("<!".utf8)) == nil,
              String(data: data, encoding: .utf8) != nil else { throw ReadFailure.unsupported }
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = self
        guard parser.parse(), parser.parserError == nil, foundSegment, path.isEmpty else { throw ReadFailure.unsupported }
        let limit = 2_048
        guard points.count > limit, let first = points.first, let last = points.last else { return points }

        // Keep the bend furthest from each bucket's chord, plus the actual endpoints.
        var route = [first]
        let width = Int(ceil(Double(points.count - 2) / Double(limit - 2)))
        for start in stride(from: 1, to: points.count - 1, by: width) {
            let end = min(start + width, points.count - 1)
            let a = route[route.count - 1], b = points[end]
            func area(_ p: TrackPoint) -> Double {
                abs((p.latitude - a.latitude) * (b.longitude - a.longitude)
                    - (p.longitude - a.longitude) * (b.latitude - a.latitude))
            }
            if let bend = points[start..<end].max(by: { area($0) < area($1) }) { route.append(bend) }
        }
        route.append(last)
        return route
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String]) {
        switch (path.last, elementName) {
        case (nil, "gpx"), ("gpx", "trk"), ("trk", "name"), ("trkpt", "ele"), ("trkpt", "time"): break
        case ("trk", "trkseg") where !foundSegment: foundSegment = true
        case ("trkseg", "trkpt"):
            guard let point = TrackPoint(lat: attributes["lat"], lon: attributes["lon"]) else {
                parser.abortParsing()
                return
            }
            points.append(point)
        default: parser.abortParsing(); return
        }
        path.append(elementName)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        path.removeLast()
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        parser.abortParsing()
    }
}

final class ReadDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let trust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        return (trust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}
