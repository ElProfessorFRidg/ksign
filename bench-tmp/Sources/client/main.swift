import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
// Downloads a URL n times the way a system service would, at utility priority.
final class Client: NSObject, URLSessionDataDelegate {
	var bytes = 0, calls = 0, start = Date()
	let done = DispatchSemaphore(value: 0)
	func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { bytes += data.count; calls += 1 }
	func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		let t = Date().timeIntervalSince(start)
		print(String(format: "%.0f MB %.2f s %.0f MB/s, %d calls of %.0f KB%@", Double(bytes) / 1e6, t, Double(bytes) / 1e6 / t, calls, Double(bytes) / Double(max(calls, 1)) / 1024, error.map { " ERROR \($0)" } ?? ""))
		done.signal()
	}
	func urlSession(_ s: URLSession, didReceive c: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
		#if canImport(Darwin)
		if let trust = c.protectionSpace.serverTrust { return completionHandler(.useCredential, URLCredential(trust: trust)) }
		#endif
		completionHandler(.performDefaultHandling, nil)
	}
}
for _ in 0..<Int(CommandLine.arguments[2])! {
	let client = Client()
	let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1; queue.qualityOfService = .utility
	let session = URLSession(configuration: .ephemeral, delegate: client, delegateQueue: queue)
	DispatchQueue.global(qos: .utility).async {
		client.start = Date()
		session.dataTask(with: URL(string: CommandLine.arguments[1])!).resume()
	}
	client.done.wait()
	session.finishTasksAndInvalidate()
}
