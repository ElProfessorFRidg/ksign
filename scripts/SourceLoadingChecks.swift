import Foundation
import SwiftUI

// The checks exercise JSON and networking, independent of UIKit color rendering.
extension Color: Decodable {
    public init(from decoder: Decoder) throws {
        _ = try decoder.singleValueContainer().decode(String.self)
        self = .clear
    }
}
extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

struct Payload: Decodable, Sendable { let value: String }

final class FixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        if path == "/slow" { return } // Cancelled by the test.
        let body: String
        switch path {
        case "/missing": body = "{}"
        case "/type": body = #"{"value":42}"#
        case "/corrupt": body = "{"
        default: body = #"{"value":"ready"}"#
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: path == "/http-error" ? 503 : 200,
            httpVersion: nil, headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct SourceLoadingChecks {
    static func main() async throws {
        let fixture = #"""
        {
          "apps": [{
            "name": "Example", "bundleIdentifier": "example.app",
            "versions": [
              {"version":"1.0","buildVersion":"2","date":"2026-11-16T12:00:00Z",
               "downloadURL":"https://github.com/example/app/releases/download/v1.0%2Bbuild.2/app.ipa",
               "screenshots":["https://example.com/new.png"]},
              {"version":"1.0","buildVersion":"1","date":"2026-11-15T12:00:00Z",
               "downloadURL":"https://github.com/example/app/releases/download/v1.0%2Bbuild.1/app.ipa",
               "screenshots":{"iphone":[{"imageURL":"https://example.com/old.png"}]}}
            ]
          }],
          "news": [
            {"identifier":"old","title":"Old release","caption":"","appID":"example.app",
             "imageURL":"https://example.com/banner.png",
             "url":"https://github.com/example/app/releases/tag/v1.0%2Bbuild.1"},
            {"identifier":"download","title":"New release","caption":"","appID":"example.app",
             "url":"https://github.com/example/app/releases/download/v1.0%2Bbuild.2/app.ipa"},
            {"identifier":"dated","title":"Dated release","caption":"","appID":"example.app",
             "date":"2026-11-15T12:00:00Z"},
            {"identifier":"explicit","title":"Own gallery","caption":"","appID":"example.app",
             "imageURLs":["https://example.com/own.png"],
             "url":"https://github.com/example/app/releases/tag/v1.0%2Bbuild.1"},
            {"identifier":"unrelated","title":"Other news","caption":"","appID":"example.app",
             "url":"https://example.com/other"}
          ]
        }
        """#
        let repository = try JSONDecoder().decode(ASRepository.self, from: Data(fixture.utf8))
        let news = repository.news!
        precondition(news[0].allImageURLs.map(\.lastPathComponent) == ["banner.png", "old.png"])
        precondition(news[1].allImageURLs.map(\.lastPathComponent) == ["new.png"])
        precondition(news[2].allImageURLs.map(\.lastPathComponent) == ["old.png"])
        precondition(news[3].allImageURLs.map(\.lastPathComponent) == ["own.png"])
        precondition(news[4].allImageURLs.isEmpty)
        precondition(repository.apps[0].currentScreenshotURLs.map(\.lastPathComponent) == ["new.png"])
        // Fast date path must match the formatters it replaces.
        let dateCases: [(String, TimeInterval)] = [
            ("2026-12-16", 1_797_379_200),
            ("2026-12-16T10:20:30Z", 1_797_379_200 + 37_230),
            ("2026-12-16T10:20:30.250Z", 1_797_379_200 + 37_230.25),
            ("2026-12-16T10:20:30+07:00", 1_797_379_200 + 37_230 - 25_200),
            ("2026-12-16T10:20:30-0500", 1_797_379_200 + 37_230 + 18_000),
            ("2026-12-16 10:20:30", 1_797_379_200 + 37_230),
            ("2026-12-16T10:20", 1_797_379_200 + 37_200),
            ("2024-02-29T00:00:00.123456+00:00", 1_709_164_800.123456),
            ("1999-01-01", 915_148_800),
        ]
        for (raw, expected) in dateCases {
            let json = Data("\"\(raw)\"".utf8)
            let parsed = try JSONDecoder().decode(DateParsed.self, from: json).date.timeIntervalSince1970
            precondition(abs(parsed - expected) < 0.001, "Date \(raw) parsed as \(parsed), expected \(expected)")
            precondition(DateParsed.parseCommonDate(raw) != nil, "Fast path skipped \(raw)")
        }
        for raw in ["Tue, 01 Dec 2026 10:00:00 GMT", "2026-12-16T999:00:00+00:00", "1700000000"] {
            precondition(DateParsed.parseCommonDate(raw) == nil, "Fast path accepted \(raw)")
        }
        _ = try JSONDecoder().decode(DateParsed.self, from: Data("\"Tue, 01 Dec 2026 10:00:00 GMT\"".utf8))

        // A 10,000-app source (like AppTesters) must decode quickly.
        let bigApps = (0..<10_000).map { index in
            #"{"name":"App \#(index)","bundleIdentifier":"app.\#(index)","developerName":"Dev","version":"1.0","versionDate":"2026-12-\#(index % 28 + 1 < 10 ? "0" : "")\#(index % 28 + 1)","downloadURL":"https://example.com/\#(index).ipa","localizedDescription":"Description","iconURL":"https://example.com/\#(index).png","size":1000}"#
        }.joined(separator: ",")
        let bigSource = Data((#"{"name":"Big","apps":["# + bigApps + "]}").utf8)
        let startedAt = Date()
        let big = try JSONDecoder().decode(ASRepository.self, from: bigSource)
        let elapsed = Date().timeIntervalSince(startedAt)
        precondition(big.apps.count == 10_000 && big.apps.allSatisfy { $0.versionDate != nil })
        print("Large source: 10,000 apps decoded in \(Int(elapsed * 1000)) ms.")

        print("Release galleries: exact build, tag/download URL, timestamp, explicit gallery and unmatched news passed.")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = NBFetchService(session: session)
        let value: Payload = try await service.fetch(from: URL(string: "https://fixture.invalid/valid")!)
        precondition(value.value == "ready")

        // Raw bodies are kept on disk by the app and decoded again on next launch.
        let raw = try await service.fetchData(from: URL(string: "https://fixture.invalid/valid")!)
        let fromSnapshot: Payload = try NBFetchService.decode(from: raw)
        precondition(fromSnapshot.value == "ready")
        do {
            _ = try await service.fetchData(from: URL(string: "https://fixture.invalid/http-error")!)
            preconditionFailure("HTTP error body was accepted")
        } catch NBFetchService.NBFetchServiceError.httpError(let status) {
            precondition(status == 503)
        }
        print("Snapshots: raw body download, re-decode and HTTP error rejection passed.")

        for path in ["missing", "type", "corrupt", "http-error"] {
            let finished = DispatchSemaphore(value: 0)
            service.fetch(from: URL(string: "https://fixture.invalid/\(path)")!) { (result: Result<Payload, Error>) in
                guard case .failure = result else { preconditionFailure("Expected failure: \(path)") }
                finished.signal()
            }
            precondition(finished.wait(timeout: .now() + 3) == .success, "Request hung for \(path)")
        }
        let cancelled = Task { () throws -> Payload in
            try await service.fetch(from: URL(string: "https://fixture.invalid/slow")!)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            preconditionFailure("Cancellation did not propagate")
        } catch let error as URLError {
            precondition(error.code == .cancelled)
        }
        print("Networking: valid JSON, missing keys, wrong types, corrupt JSON, HTTP errors and cancellation passed.")
    }
}

