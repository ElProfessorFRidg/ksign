import Vapor
import NIOSSL
// args: file port tls(0/1) versions(1|12) chunkKB
let a = CommandLine.arguments
let app = Application(Environment(name: "production", arguments: ["srv"]))
app.threadPool = .init(numberOfThreads: 1)
if a[3] == "1" {
	app.http.server.configuration.tlsConfiguration = try TLSConfiguration.makeServerConfiguration(
		certificateChain: NIOSSLCertificate.fromPEMFile("crt.pem").map { .certificate($0) },
		privateKey: .privateKey(try NIOSSLPrivateKey(file: "key.pem", format: .pem)))
	// As Ksign does: tlsConfiguration set after init. supportVersions was fixed in init.
	if a[4] == "12" { app.http.server.configuration.supportVersions = [.one, .two] }
}
print("versions", app.http.server.configuration.supportVersions)
app.http.server.configuration.address = .hostname("127.0.0.1", port: Int(a[2])!)
app.http.server.configuration.tcpNoDelay = true
app.get("*") { req -> Response in
	if a.count > 6 {
		return PayloadSender.response(for: req, path: a[1], chunkSize: Int(a[5])! * 1024, progress: { p in
			if a[6] == "v" { print("progress", p) }
		}, completion: { r in
			FileHandle.standardError.write("[new] \(req.method) \(req.version) \((try? r.get())??.summary ?? String(describing: r))\n".data(using: .utf8)!)
		})
	}
	let t = Date()
	return req.fileio.streamFile(at: a[1], chunkSize: Int(a[5])! * 1024) { r in
		FileHandle.standardError.write("[old] \(req.version) \(r) \(Date().timeIntervalSince(t))\n".data(using: .utf8)!)
	}
}
try app.server.start()
RunLoop.main.run()
