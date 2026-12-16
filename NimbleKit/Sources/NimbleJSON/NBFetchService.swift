//
//  NBFetchService.swift
//  NimbleJSON
//

import Foundation

/// Reuses connections and HTTP validators across source requests.
public final class NBFetchService: @unchecked Sendable {
    public enum NBFetchServiceError: Error, LocalizedError {
        case invalidURL
        case networkError(Error)
        case httpError(Int)
        case noData
        case parsingError(String)

        public var errorDescription: String? {
            switch self {
            case .invalidURL: return "The URL is invalid."
            case .networkError(let error): return "Network error: \(error.localizedDescription)"
            case .httpError(let status): return "The server returned HTTP \(status)."
            case .noData: return "No data received."
            case .parsingError(let detail): return "Failed to parse data: \(detail)"
            }
        }
    }

    private let session: URLSession

    public init(session: URLSession) {
        self.session = session
    }

    /// One session for every `NBFetchService()`. Views used to create a service
    /// (and so a URLSession with its own cache) on every SwiftUI rebuild; a session
    /// lives until it is invalidated, so each one leaked.
    private static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(
            memoryCapacity: 4 * 1024 * 1024,
            diskCapacity: 32 * 1024 * 1024,
            diskPath: "KsignSourceResponses"
        )
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: configuration)
    }()

    /// Sources keep their own copy on disk and revalidate it with ETag /
    /// Last-Modified, so this session has no URL cache (no second copy).
    private static let uncachedSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        configuration.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: configuration)
    }()

    public init() {
        session = Self.sharedSession
    }

    /// A service for callers that cache responses themselves.
    public static func uncached() -> NBFetchService {
        NBFetchService(session: uncachedSession)
    }

    /// HTTP validators of a response, kept to revalidate it later.
    public struct Validators: Codable, Sendable, Equatable {
        public var etag: String?
        public var lastModified: String?

        public init(etag: String? = nil, lastModified: String? = nil) {
            self.etag = etag
            self.lastModified = lastModified
        }

        public var isEmpty: Bool { etag == nil && lastModified == nil }
    }

    public enum ConditionalResult: Sendable {
        /// 304: the copy the caller holds is current. No body was transferred.
        case notModified
        case modified(Data, Validators)
    }

    /// GET with If-None-Match / If-Modified-Since when validators are given.
    public func fetchConditional(from url: URL, validators: Validators?) async throws -> ConditionalResult {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        if let etag = validators?.etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = validators?.lastModified {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        if http?.statusCode == 304, validators?.isEmpty == false {
            return .notModified
        }
        try Self.validate(data, response: response)
        return .modified(data, Validators(
            etag: http?.value(forHTTPHeaderField: "ETag"),
            lastModified: http?.value(forHTTPHeaderField: "Last-Modified")
        ))
    }

    private func request(for url: URL, refresh: Bool) -> URLRequest {
        URLRequest(
            url: url,
            cachePolicy: refresh ? .reloadRevalidatingCacheData : .useProtocolCachePolicy,
            timeoutInterval: 30
        )
    }

    private static func validate(_ data: Data, response: URLResponse?) throws {
        if let response = response as? HTTPURLResponse, !(200..<300).contains(response.statusCode) {
            throw NBFetchServiceError.httpError(response.statusCode)
        }
        guard !data.isEmpty else { throw NBFetchServiceError.noData }
    }

    /// Decodes JSON already in memory, e.g. a copy saved on disk by the caller.
    public static func decode<T: Decodable>(_ type: T.Type = T.self, from data: Data) throws -> T {
        guard !data.isEmpty else { throw NBFetchServiceError.noData }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw NBFetchServiceError.parsingError(String(describing: error))
        }
    }

    private func decode<T: Decodable>(_ data: Data, response: URLResponse?) throws -> T {
        try Self.validate(data, response: response)
        return try Self.decode(T.self, from: data)
    }

    /// Downloads and validates the raw body so callers can keep a copy of it.
    public func fetchData(from url: URL, refresh: Bool = false) async throws -> Data {
        let (data, response) = try await session.data(for: request(for: url, refresh: refresh))
        try Self.validate(data, response: response)
        return data
    }

    public func fetch<T: Decodable & Sendable>(from url: URL, refresh: Bool = false) async throws -> T {
        let (data, response) = try await session.data(for: request(for: url, refresh: refresh))
        return try decode(data, response: response)
    }

    public func fetch<T: Decodable>(
        from urlString: String,
        completion: @escaping @Sendable (Result<T, Error>) -> Void
    ) {
        guard let url = URL(string: urlString) else {
            completion(.failure(NBFetchServiceError.invalidURL))
            return
        }
        fetch(from: url, completion: completion)
    }

    public func fetch<T: Decodable>(
        from url: URL,
        completion: @escaping @Sendable (Result<T, Error>) -> Void
    ) {
        session.dataTask(with: request(for: url, refresh: false)) { [self] data, response, error in
            if let error {
                completion(.failure(NBFetchServiceError.networkError(error)))
                return
            }
            guard let data else {
                completion(.failure(NBFetchServiceError.noData))
                return
            }
            // Missing keys, invalid types and corrupt JSON must all finish the request.
            // The previous decoder catch could leave callers waiting forever.
            do {
                completion(.success(try decode(data, response: response)))
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }
}

