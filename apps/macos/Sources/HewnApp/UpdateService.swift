import Foundation

struct GitHubHTTPResponse: Sendable {
    let statusCode: Int
    let data: Data
    let etag: String?
    let lastModified: String?
}

/// Minimal, privacy-respecting HTTP client for update metadata.
/// Only JSON/XML metadata is fetched here; the signed app archive is downloaded and
/// verified by Sparkle, never by this client.
@MainActor
final class UpdateMetadataService {
    let endpoints: UpdateEndpoints
    private let session: URLSession
    private let userAgent: String
    private static let maximumMetadataBytes = 2_000_000

    init(endpoints: UpdateEndpoints, currentVersion: String) {
        self.endpoints = endpoints
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
        self.userAgent = "Afterquill/\(currentVersion)"
    }

    func fetchWorkerRelease() async throws -> GitHubRelease {
        let (data, response) = try await get(
            endpoints.workerReleaseURL,
            headers: ["Accept": "application/json"]
        )
        try requireSuccess(response)
        do {
            return try JSONDecoder().decode(GitHubRelease.self, from: data)
        } catch {
            throw UpdateFailure.invalidResponse
        }
    }

    func fetchWorkerAppcast() async throws -> Data {
        try await fetchAppcast(url: endpoints.workerAppcastURL)
    }

    func fetchAppcast(url: URL) async throws -> Data {
        let (data, response) = try await get(
            url,
            headers: ["Accept": "application/rss+xml, application/xml, text/xml, */*;q=0.1"]
        )
        try requireSuccess(response)
        return data
    }

    func fetchGitHubReleases(conditionalHeaders: [String: String]) async throws -> GitHubHTTPResponse {
        var headers: [String: String] = [
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        ]
        for (key, value) in conditionalHeaders {
            headers[key] = value
        }
        let (data, response) = try await get(endpoints.githubReleasesAPIURL, headers: headers)
        let etag = response.value(forHTTPHeaderField: "ETag")
        let lastModified = response.value(forHTTPHeaderField: "Last-Modified")

        if response.statusCode == 304 {
            return GitHubHTTPResponse(
                statusCode: 304,
                data: Data(),
                etag: etag,
                lastModified: lastModified
            )
        }
        if response.statusCode == 403 || response.statusCode == 429 {
            throw UpdateFailure.rateLimited
        }
        guard (200..<300).contains(response.statusCode) else {
            throw UpdateFailure.httpStatus(response.statusCode)
        }
        return GitHubHTTPResponse(
            statusCode: response.statusCode,
            data: data,
            etag: etag,
            lastModified: lastModified
        )
    }

    private func requireSuccess(_ response: HTTPURLResponse) throws {
        if response.statusCode == 403 || response.statusCode == 429 {
            throw UpdateFailure.rateLimited
        }
        guard (200..<300).contains(response.statusCode) else {
            throw UpdateFailure.httpStatus(response.statusCode)
        }
    }

    private func get(
        _ url: URL,
        headers: [String: String]
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 15
        )
        request.httpMethod = "GET"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let result: (Data, URLResponse)
        do {
            result = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            switch error.code {
            case .cancelled:
                throw CancellationError()
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .networkConnectionLost:
                throw UpdateFailure.offline
            case .timedOut:
                throw UpdateFailure.timedOut
            default:
                throw UpdateFailure.network
            }
        } catch {
            throw UpdateFailure.network
        }

        guard let http = result.1 as? HTTPURLResponse else {
            throw UpdateFailure.invalidResponse
        }
        guard result.0.count <= Self.maximumMetadataBytes else {
            throw UpdateFailure.invalidResponse
        }
        return (result.0, http)
    }
}
