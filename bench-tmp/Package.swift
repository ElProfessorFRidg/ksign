// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "srv", platforms: [.macOS(.v12)], dependencies: [
 .package(url: "https://github.com/vapor/vapor", exact: "4.104.0"),
 .package(url: "https://github.com/apple/swift-nio.git", exact: "2.83.0"),
 .package(url: "https://github.com/apple/swift-nio-ssl.git", exact: "2.32.0"),
 .package(url: "https://github.com/apple/swift-nio-http2.git", exact: "1.36.0"),
], targets: [.executableTarget(name: "srv", dependencies: [.product(name: "Vapor", package: "vapor"), .product(name: "NIOSSL", package: "swift-nio-ssl")]), .executableTarget(name: "client")])
