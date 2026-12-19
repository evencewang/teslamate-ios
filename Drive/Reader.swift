import Foundation

enum Source: String, Codable, CaseIterable, Sendable {
    case standard, history
}

enum ReadFailure: Error {
    case address, signIn, offline, unavailable, unsupported, multipleVehicles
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

    func request(token: String?) throws -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(contentType, forHTTPHeaderField: "Accept")
        if let token {
            guard token.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil else { throw ReadFailure.signIn }
            request.setValue("CF_Authorization=" + token, forHTTPHeaderField: "Cookie")
        }
        return request
    }

    func fetch(token: String?) async throws -> Snapshot {
        let request = try request(token: token)
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config, delegate: ReadDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            return try await decode(bytes, response: response)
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

    func decode<Body: AsyncSequence>(_ body: Body, response: URLResponse) async throws -> Snapshot
    where Body.Element == UInt8 {
        guard let http = response as? HTTPURLResponse, http.url == url else { throw ReadFailure.unsupported }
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
        let limit = source == .standard ? 1_048_576 : 32_768
        guard http.mimeType == contentType, http.expectedContentLength <= limit else { throw ReadFailure.unsupported }
        var data = Data()
        for try await byte in body {
            guard data.count < limit else { throw ReadFailure.unsupported }
            data.append(byte)
        }
        do {
            return try source == .standard ? StandardDashboard.decode(data) : Snapshot.decode(data)
        } catch StandardDashboard.Failure.multipleVehicles {
            throw ReadFailure.multipleVehicles
        } catch {
            throw ReadFailure.unsupported
        }
    }
}

private final class ReadDelegate: NSObject, URLSessionTaskDelegate {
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
