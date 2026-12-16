// Checks Ksign/Backend/Downloads/ChunkedDownloader.swift against a local server
// (scripts/download_check_server.py): every scenario must produce the exact file.
// Usage: download-checks <served file> <base URL>
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
enum DownloadChecks {
	static func main() async {
		let expected = try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
		let base = CommandLine.arguments[2]
		var failures = 0

		for scenario in ["fast", "slow", "drop"] {
			let started = Date()
			guard let probe = await ChunkedDownloader.probe(url: URL(string: "\(base)/\(scenario)/file")!) else {
				print("FAIL \(scenario): probe refused a server with ranges")
				failures += 1
				continue
			}
			let result: Result<URL, Error> = await withCheckedContinuation { continuation in
				let downloader = ChunkedDownloader(probe: probe)
				downloader.onCompletion = { continuation.resume(returning: $0) }
				downloader.start()
			}
			switch result {
			case .success(let url):
				let same = (try? Data(contentsOf: url)) == expected
				try? FileManager.default.removeItem(at: url)
				print("\(same ? "ok  " : "FAIL") \(scenario): \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
				if !same { failures += 1 }
			case .failure(let error):
				print("FAIL \(scenario): \(error)")
				failures += 1
			}
		}

		// A server without ranges is left to the normal download.
		if await ChunkedDownloader.probe(url: URL(string: "\(base)/norange/file")!) != nil {
			print("FAIL norange: probe accepted a server without ranges")
			failures += 1
		}

		if failures > 0 {
			print("\(failures) download check(s) failed")
			exit(1)
		}
		print("Download checks passed (parallel lanes, slow lanes, dropped connections, no ranges)")
	}
}
