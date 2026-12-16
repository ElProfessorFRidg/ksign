//
//  ASRepository+FastDecode.swift
//  AltSourceKit
//
//  A single-pass parser for AltStore sources that builds the models straight
//  from the bytes. JSONDecoder first builds a map of the whole document, then a
//  key dictionary for every object, resolves generic metadata for every field
//  and constructs an error for every value it rejects; on a 10,000-app source
//  that dominates the load time.
//
//  It reproduces `init(from:)` field by field: the same keys, the same
//  fallbacks and the same lenient (`try?`) fields. Whenever it meets something
//  `init(from:)` would reject, or a shape it does not handle itself, it gives
//  up and the caller decodes with JSONDecoder, so results never differ.
//  Rare, nested shapes (news, permissions, screenshot objects, user info) are
//  handed to JSONDecoder on their own small slice of bytes.
//

import Foundation
import SwiftUI

extension ASRepository {
    /// Decodes with the fast parser and falls back to JSONDecoder.
    public static func decode(from data: Data) throws -> ASRepository {
        if let repository = fastDecode(data) {
            return repository
        }
        return try JSONDecoder().decode(ASRepository.self, from: data)
    }

    /// Returns nil when the document should go through JSONDecoder instead.
    public static func fastDecode(_ data: Data) -> ASRepository? {
        data.withUnsafeBytes { raw -> ASRepository? in
            guard let base = raw.baseAddress, raw.count > 0 else { return nil }
            var parser = _ASFastParser(base: base.assumingMemoryBound(to: UInt8.self), count: raw.count)
            return try? parser.parseRepository()
        }
    }

    init(fastApps apps: [App]) {
        self.apps = apps
    }
}

extension ASRepository.App {
    init(fast: Void) {}
}

extension ASRepository.News {
    init(fastID id: String, title: String) {
        self.id = id
        self.title = title
        self.caption = ""
        self.imageURLs = []
        self.notify = false
    }
}

extension ASRepository.App.Version {
    init(fastVersion version: String) {
        self.version = version
    }
}

/// Thrown to abandon the fast path; never escapes `fastDecode`.
struct _ASFastBail: Error {}

struct _ASFastParser {
    private let base: UnsafePointer<UInt8>
    private let count: Int
    private var i = 0
    private var scratch: [UInt8] = []

    init(base: UnsafePointer<UInt8>, count: Int) {
        self.base = base
        self.count = count
    }

    private typealias Key = (start: Int, length: Int)
    private typealias App = ASRepository.App
    private typealias Version = ASRepository.App.Version

    // MARK: Document

    mutating func parseRepository() throws -> ASRepository {
        var repository = ASRepository(fastApps: [])
        var apps: [App]?
        var featuredApps: [String?]?
        var news: [ASRepository.News]?

        try expect(0x7B) // {
        var first = true
        while let key = try nextKey(&first) {
            if matches(key, "apps") {
                apps = try appsArray()
            } else if matches(key, "name") {
                repository.name = try strictString()
            } else if matches(key, "identifier") {
                repository.id = try strictString()
            } else if matches(key, "subtitle") {
                repository.subtitle = try strictString()
            } else if matches(key, "description") {
                repository.description = try strictString()
            } else if matches(key, "website") {
                repository.website = try strictURL()
            } else if matches(key, "iconURL") {
                repository.iconURL = try strictURL()
            } else if matches(key, "headerURL") {
                repository.headerURL = try strictURL()
            } else if matches(key, "tintColor") {
                repository.tintColor = try strictColor()
            } else if matches(key, "patreonURL") {
                // Same leniency as init(from:): empty or invalid strings become nil.
                if let string = try strictString(), !string.isEmpty {
                    repository.patreonURL = URL(string: string)
                }
            } else if matches(key, "userInfo") {
                repository.userInfo = try sliceDecode(ASRepository.UserInfo.self)
            } else if matches(key, "featuredApps") {
                featuredApps = try strictStringArray()
            } else if matches(key, "news") {
                news = try newsArray()
            } else {
                try skipValue()
            }
        }
        skipWhitespace()
        guard i == count else { throw _ASFastBail() }

        // init(from:) throws "This source does not contain any apps."
        guard let apps, !apps.isEmpty else { throw _ASFastBail() }
        repository.apps = apps
        repository.featuredApps = featuredApps ?? []
        repository.news = news?.map { $0.addingVersionScreenshots(from: apps) } ?? []
        return repository
    }

    // MARK: App

    private mutating func appsArray() throws -> [App]? {
        if consumeNull() { return nil }
        try expect(0x5B) // [
        var apps: [App] = []
        var first = true
        while try nextElement(&first) {
            apps.append(try app())
        }
        return apps
    }

    private mutating func app() throws -> App {
        var app = App(fast: ())
        app.beta = false // `(try? decodeIfPresent(Bool.self)) ?? false`
        try expect(0x7B)
        var first = true
        while let key = try nextKey(&first) {
            switch key.length {
            case 4:
                if matches(key, "name") { app.name = try strictString() }
                else if matches(key, "size") { app.size = try lenientInt64() }
                else if matches(key, "beta") { app.beta = try lenientBool() ?? false }
                else { try skipValue() }
            case 7:
                if matches(key, "version") { app.version = try strictString() }
                else if matches(key, "iconURL") { app._iconURL = try lenientString() }
                else { try skipValue() }
            case 8:
                if matches(key, "subtitle") { app.subtitle = try strictString() }
                else if matches(key, "versions") { app.versions = try versionsArray() }
                else if matches(key, "category") { app.category = try strictString() }
                else { try skipValue() }
            case 9:
                if matches(key, "tintColor") { app.tintColor = try strictColor() }
                else { try skipValue() }
            case 11:
                if matches(key, "description") { app.description = try strictString() }
                else if matches(key, "versionDate") { app.versionDate = try strictDate() }
                else if matches(key, "downloadURL") { app._downloadURL = try lenientString() }
                else if matches(key, "permissions") { app.permissions = try sliceDecode([ASRepository.Permission].self) }
                else if matches(key, "screenshots") { app.screenshots = try lenientSliceDecode(App.Screenshots.self) }
                else { try skipValue() }
            case 13:
                if matches(key, "developerName") { app.developer = try strictString() }
                else if matches(key, "marketplaceID") {
                    // AltStore PAL sources are rejected by init(from:).
                    if let id = try strictString(), !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        throw _ASFastBail()
                    }
                }
                else { try skipValue() }
            case 14:
                if matches(key, "screenshotURLs") { app.screenshotURLs = try strictURLArray() }
                else if matches(key, "appPermissions") { app.appPermissions = try sliceDecode(ASRepository.AppPermissions.self) }
                else { try skipValue() }
            case 16:
                if matches(key, "bundleIdentifier") { app.id = try strictString() }
                else { try skipValue() }
            case 18:
                if matches(key, "versionDescription") { app.versionDescription = try strictString() }
                else { try skipValue() }
            case 20:
                if matches(key, "localizedDescription") { app.localizedDescription = try strictString() }
                else { try skipValue() }
            default:
                try skipValue()
            }
        }
        return app
    }

    private mutating func versionsArray() throws -> [Version]? {
        if consumeNull() { return nil }
        try expect(0x5B)
        var versions: [Version] = []
        var first = true
        while try nextElement(&first) {
            versions.append(try version())
        }
        return versions
    }

    private mutating func version() throws -> Version {
        var version = Version(fastVersion: "")
        var hasVersion = false
        try expect(0x7B)
        var first = true
        while let key = try nextKey(&first) {
            if matches(key, "version") {
                // Required: a missing or null version fails init(from:).
                guard let value = try strictString() else { throw _ASFastBail() }
                version.version = value
                hasVersion = true
            } else if matches(key, "buildVersion") {
                version.build = try strictString()
            } else if matches(key, "date") {
                version.date = try lenientDate()
            } else if matches(key, "localizedDescription") {
                version.localizedDescription = try strictString()
            } else if matches(key, "downloadURL") {
                version.downloadURL = try strictURL()
            } else if matches(key, "size") {
                version.size = try lenientUInt()
            } else if matches(key, "minOSVersion") {
                version.minOSVersion = try strictString().map(OSVersion.init(string:))
            } else if matches(key, "screenshots") {
                version.screenshots = try lenientSliceDecode(App.Screenshots.self)
            } else if matches(key, "screenshotURLs") {
                version.screenshotURLs = try lenient { try $0.strictURLArray() }
            } else {
                try skipValue()
            }
        }
        guard hasVersion else { throw _ASFastBail() }
        return version
    }

    // MARK: News

    private mutating func newsArray() throws -> [ASRepository.News]? {
        if consumeNull() { return nil }
        try expect(0x5B)
        var items: [ASRepository.News] = []
        var first = true
        while try nextElement(&first) {
            items.append(try newsItem())
        }
        return items
    }

    /// A value read now but used only if an earlier key is missing, as with
    /// `decodeIfPresent(a) ?? decode(b)`: its type matters only when used.
    private enum Deferred {
        case missing, null, string(String), other
    }

    private mutating func deferredString() throws -> Deferred {
        if consumeNull() { return .null }
        skipWhitespace()
        guard i < count else { throw _ASFastBail() }
        if base[i] == 0x22 { return .string(try string()) }
        try skipValue()
        return .other
    }

    private mutating func newsItem() throws -> ASRepository.News {
        var identifier: String?
        var idAlias = Deferred.missing
        var title: String?
        var caption: String?
        var description = Deferred.missing
        var tintColor: Color?
        var imageURL: URL?
        var image: URL?
        var bannerURL: URL?
        var galleries: [[URL]?] = [nil, nil, nil, nil] // imageURLs, screenshotURLs, images, screenshots
        var url: URL?
        var appID: String?
        var date: DateParsed?
        var notify = false

        try expect(0x7B)
        var first = true
        while let key = try nextKey(&first) {
            if matches(key, "identifier") { identifier = try strictString() }
            else if matches(key, "id") { idAlias = try deferredString() }
            else if matches(key, "title") {
                guard let value = try strictString() else { throw _ASFastBail() }
                title = value
            }
            else if matches(key, "caption") { caption = try strictString() }
            else if matches(key, "description") { description = try deferredString() }
            else if matches(key, "tintColor") { tintColor = try strictColor() }
            else if matches(key, "imageURL") { imageURL = try lenientURL() }
            else if matches(key, "image") { image = try lenientURL() }
            else if matches(key, "bannerURL") { bannerURL = try lenientURL() }
            else if matches(key, "imageURLs") { galleries[0] = try imageURLList() }
            else if matches(key, "screenshotURLs") { galleries[1] = try imageURLList() }
            else if matches(key, "images") { galleries[2] = try imageURLList() }
            else if matches(key, "screenshots") { galleries[3] = try imageURLList() }
            else if matches(key, "url") { url = try strictURL() }
            else if matches(key, "appID") { appID = try strictString() }
            else if matches(key, "date") { date = try strictDate() }
            else if matches(key, "notify") {
                if consumeNull() { continue }
                skipWhitespace()
                if match("true") { notify = true }
                else if match("false") { notify = false }
                else { throw _ASFastBail() }
            }
            else { try skipValue() }
        }

        // `decodeIfPresent(identifier) ?? decode(id)`
        let id: String
        if let identifier {
            id = identifier
        } else if case .string(let value) = idAlias {
            id = value
        } else {
            throw _ASFastBail()
        }
        guard let title else { throw _ASFastBail() }

        var news = ASRepository.News(fastID: id, title: title)
        // `decodeIfPresent(caption) ?? decodeIfPresent(description) ?? ""`
        if let caption {
            news.caption = caption
        } else {
            switch description {
            case .string(let value): news.caption = value
            case .missing, .null: news.caption = ""
            case .other: throw _ASFastBail()
            }
        }
        news.tintColor = tintColor
        let urls = galleries.lazy.compactMap { $0 }.first ?? []
        news.imageURL = imageURL ?? image ?? bannerURL ?? urls.first
        news.imageURLs = urls
        news.url = url
        // `appID` is `String??`: a missing or null key is the outer nil.
        if let appID { news.appID = .some(appID) }
        news.date = date
        news.notify = notify
        return news
    }

    /// `try? decodeIfPresent(URL.self)`: anything that is not a valid URL is nil.
    private mutating func lenientURL() throws -> URL? {
        try lenientString().flatMap(URL.init(string:))
    }

    /// `decodeImageURLs`: `[URL]`, else `[ImageReference]` (strings or objects
    /// with `url` / `imageURL`), else nil.
    private mutating func imageURLList() throws -> [URL]? {
        skipWhitespace()
        let start = i
        if let urls = try? strictNonNullURLArray() {
            return urls
        }
        i = start
        try skipValue()
        let slice = Data(bytes: base + start, count: i - start)
        return (try? JSONDecoder().decode([ASRepository.News.ImageReference].self, from: slice))?.map(\.url)
    }

    private mutating func strictNonNullURLArray() throws -> [URL] {
        guard let urls = try strictURLArray() else { throw _ASFastBail() }
        return urls
    }

    // MARK: Values

    /// `decodeIfPresent(String.self)`: null is nil, any other type fails.
    private mutating func strictString() throws -> String? {
        if consumeNull() { return nil }
        return try string()
    }

    /// `try? decodeIfPresent(String.self)`: any other type is nil.
    private mutating func lenientString() throws -> String? {
        if consumeNull() { return nil }
        guard i < count else { throw _ASFastBail() }
        if base[i] == 0x22 { return try string() }
        try skipValue()
        return nil
    }

    /// `decodeIfPresent(URL.self)`: a string that is not a URL fails.
    private mutating func strictURL() throws -> URL? {
        guard let string = try strictString() else { return nil }
        guard let url = URL(string: string) else { throw _ASFastBail() }
        return url
    }

    private mutating func strictURLArray() throws -> [URL]? {
        if consumeNull() { return nil }
        try expect(0x5B)
        var urls: [URL] = []
        var first = true
        while try nextElement(&first) {
            guard let url = try strictURL() else { throw _ASFastBail() }
            urls.append(url)
        }
        return urls
    }

    /// `[App.ID]` is `[String?]`: null elements are allowed.
    private mutating func strictStringArray() throws -> [String?]? {
        if consumeNull() { return nil }
        try expect(0x5B)
        var strings: [String?] = []
        var first = true
        while try nextElement(&first) {
            strings.append(try strictString())
        }
        return strings
    }

    private mutating func strictColor() throws -> Color? {
        try strictString().map(Color.init(hex:))
    }

    /// `decodeIfPresent(DateParsed.self)`: an unparsable date fails.
    private mutating func strictDate() throws -> DateParsed? {
        if consumeNull() { return nil }
        skipWhitespace()
        guard i < count else { throw _ASFastBail() }
        if base[i] == 0x22 {
            let raw = try string()
            guard let parsed = DateParsed.parse(raw) else { throw _ASFastBail() }
            return DateParsed(date: parsed.date, rawDate: .string(parsed.trimmed))
        }
        let timestamp = try double()
        return DateParsed(date: Date(timeIntervalSince1970: timestamp), rawDate: .number(timestamp))
    }

    private mutating func lenientDate() throws -> DateParsed? {
        try lenient { try $0.strictDate() }
    }

    private mutating func lenientBool() throws -> Bool? {
        skipWhitespace()
        if match("true") { return true }
        if match("false") { return false }
        try skipValue()
        return nil
    }

    /// `try? Int64` then `try? String` converted with `Int64(_:)`.
    private mutating func lenientInt64() throws -> Int64? {
        skipWhitespace()
        guard i < count else { throw _ASFastBail() }
        let byte = base[i]
        if byte == 0x22 { return Int64(try string()) }
        if byte == 0x2D || (byte >= 0x30 && byte <= 0x39) {
            let (negative, magnitude) = try integer()
            if negative {
                guard magnitude <= UInt64(Int64.max) + 1 else { throw _ASFastBail() }
                return magnitude == UInt64(Int64.max) + 1 ? Int64.min : -Int64(magnitude)
            }
            guard magnitude <= UInt64(Int64.max) else { throw _ASFastBail() }
            return Int64(magnitude)
        }
        try skipValue()
        return nil
    }

    /// `try? UInt` then `try? String` converted with `UInt(_:)`.
    private mutating func lenientUInt() throws -> UInt? {
        skipWhitespace()
        guard i < count else { throw _ASFastBail() }
        let byte = base[i]
        if byte == 0x22 { return UInt(try string()) }
        if byte == 0x2D || (byte >= 0x30 && byte <= 0x39) {
            let (negative, magnitude) = try integer()
            if negative { return magnitude == 0 ? 0 : nil }
            guard magnitude <= UInt64(UInt.max) else { throw _ASFastBail() }
            return UInt(magnitude)
        }
        try skipValue()
        return nil
    }

    /// `decodeIfPresent` of a rare nested type: JSONDecoder on just its bytes.
    private mutating func sliceDecode<T: Decodable>(_ type: T.Type) throws -> T? {
        if consumeNull() { return nil }
        skipWhitespace()
        let start = i
        try skipValue()
        let slice = Data(bytes: base + start, count: i - start)
        return try JSONDecoder().decode(T.self, from: slice)
    }

    private mutating func lenientSliceDecode<T: Decodable>(_ type: T.Type) throws -> T? {
        if consumeNull() { return nil }
        skipWhitespace()
        let start = i
        try skipValue()
        let slice = Data(bytes: base + start, count: i - start)
        return try? JSONDecoder().decode(T.self, from: slice)
    }

    /// Runs a strict reader; if the value has another type, skips it and returns nil.
    private mutating func lenient<T>(_ read: (inout _ASFastParser) throws -> T?) throws -> T? {
        skipWhitespace()
        let start = i
        do {
            return try read(&self)
        } catch {
            i = start
            try skipValue()
            return nil
        }
    }

    // MARK: Strings

    private mutating func string() throws -> String {
        skipWhitespace()
        guard i < count, base[i] == 0x22 else { throw _ASFastBail() }
        i += 1
        let start = i
        var ascii = true
        i = scanString(from: i, ascii: &ascii)
        guard i < count else { throw _ASFastBail() }
        switch base[i] {
        case 0x22:
            let value = try makeString(base + start, i - start, ascii: ascii)
            i += 1
            return value
        case 0x5C:
            return try escapedString(from: start)
        default: // raw control character: invalid JSON
            throw _ASFastBail()
        }
    }

    // MARK: SWAR scanning (8 bytes per step in one 64-bit register)
    //
    // `zeroBytes(x)` flags a byte of `x` that is 0 with its high bit. Borrows can
    // only flag lanes above a real match, so the lowest flag is always exact.

    private static let ones: UInt64 = 0x0101_0101_0101_0101
    private static let highs: UInt64 = 0x8080_8080_8080_8080

    @inline(__always)
    private func load(_ offset: Int) -> UInt64 {
        UInt64(littleEndian: UnsafeRawPointer(base + offset).loadUnaligned(as: UInt64.self))
    }

    @inline(__always)
    private static func zeroBytes(_ x: UInt64) -> UInt64 {
        (x &- ones) & ~x & highs
    }

    @inline(__always)
    private static func equalBytes(_ x: UInt64, _ byte: UInt8) -> UInt64 {
        zeroBytes(x ^ (ones &* UInt64(byte)))
    }

    /// Index of the first `"`, `\\` or control character at or after `from`
    /// (or `count`). Clears `ascii` when a byte >= 0x80 is seen on the way.
    @inline(__always)
    private func scanString(from: Int, ascii: inout Bool) -> Int {
        var j = from
        while j + 8 <= count {
            let word = load(j)
            // Bytes below 0x20: (x - 0x20) borrows, high bit of x clear.
            let special = Self.equalBytes(word, 0x22) | Self.equalBytes(word, 0x5C)
                | ((word &- Self.ones &* 0x20) & ~word & Self.highs)
            if special != 0 {
                let lane = special.trailingZeroBitCount >> 3
                if ascii, word & Self.highs & ((1 &<< (lane << 3)) &- 1) != 0 { ascii = false }
                return j + lane
            }
            if ascii, word & Self.highs != 0 { ascii = false }
            j += 8
        }
        while j < count {
            let byte = base[j]
            if byte == 0x22 || byte == 0x5C || byte < 0x20 { return j }
            if byte >= 0x80 { ascii = false }
            j += 1
        }
        return count
    }

    /// Index of the first `"`, `{`, `}`, `[` or `]` at or after `from` (or `count`).
    @inline(__always)
    private func scanStructure(from: Int) -> Int {
        var j = from
        while j + 8 <= count {
            let word = load(j)
            let special = Self.equalBytes(word, 0x22)
                | Self.equalBytes(word, 0x7B) | Self.equalBytes(word, 0x7D)
                | Self.equalBytes(word, 0x5B) | Self.equalBytes(word, 0x5D)
            if special != 0 { return j + special.trailingZeroBitCount >> 3 }
            j += 8
        }
        while j < count {
            let byte = base[j]
            if byte == 0x22 || byte == 0x7B || byte == 0x7D || byte == 0x5B || byte == 0x5D { return j }
            j += 1
        }
        return count
    }

    private func makeString(_ pointer: UnsafePointer<UInt8>, _ length: Int, ascii: Bool) throws -> String {
        let value = String(decoding: UnsafeBufferPointer(start: pointer, count: length), as: UTF8.self)
        // Invalid UTF-8 is repaired by String(decoding:) but rejected by JSONDecoder.
        if !ascii, value.utf8.count != length { throw _ASFastBail() }
        return value
    }

    private mutating func escapedString(from start: Int) throws -> String {
        scratch.removeAll(keepingCapacity: true)
        scratch.append(contentsOf: UnsafeBufferPointer(start: base + start, count: i - start))
        var ascii = true
        while i < count {
            let byte = base[i]
            if byte == 0x22 {
                i += 1
                return try scratch.withUnsafeBufferPointer { buffer in
                    guard let pointer = buffer.baseAddress else { return "" }
                    return try makeString(pointer, buffer.count, ascii: ascii)
                }
            }
            if byte < 0x20 { throw _ASFastBail() }
            if byte != 0x5C {
                if byte >= 0x80 { ascii = false }
                scratch.append(byte)
                i += 1
                continue
            }
            guard i + 1 < count else { throw _ASFastBail() }
            let escape = base[i + 1]
            i += 2
            switch escape {
            case 0x22: scratch.append(0x22)
            case 0x5C: scratch.append(0x5C)
            case 0x2F: scratch.append(0x2F)
            case 0x62: scratch.append(0x08)
            case 0x66: scratch.append(0x0C)
            case 0x6E: scratch.append(0x0A)
            case 0x72: scratch.append(0x0D)
            case 0x74: scratch.append(0x09)
            case 0x75:
                var scalar = try hex4()
                if (0xD800...0xDBFF).contains(scalar) {
                    guard i + 1 < count, base[i] == 0x5C, base[i + 1] == 0x75 else { throw _ASFastBail() }
                    i += 2
                    let low = try hex4()
                    guard (0xDC00...0xDFFF).contains(low) else { throw _ASFastBail() }
                    scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                } else if (0xDC00...0xDFFF).contains(scalar) {
                    throw _ASFastBail()
                }
                guard let unicode = Unicode.Scalar(scalar) else { throw _ASFastBail() }
                scratch.append(contentsOf: UTF8.encode(unicode)!)
            default:
                throw _ASFastBail()
            }
        }
        throw _ASFastBail()
    }

    private mutating func hex4() throws -> UInt32 {
        guard i + 4 <= count else { throw _ASFastBail() }
        var value: UInt32 = 0
        for _ in 0..<4 {
            let byte = base[i]
            let digit: UInt8
            switch byte {
            case 0x30...0x39: digit = byte - 0x30
            case 0x41...0x46: digit = byte - 0x41 + 10
            case 0x61...0x66: digit = byte - 0x61 + 10
            default: throw _ASFastBail()
            }
            value = value << 4 | UInt32(digit)
            i += 1
        }
        return value
    }

    // MARK: Numbers

    /// A plain JSON integer. Fractions, exponents and overflow go to JSONDecoder.
    private mutating func integer() throws -> (negative: Bool, magnitude: UInt64) {
        var negative = false
        if base[i] == 0x2D {
            negative = true
            i += 1
        }
        let start = i
        var value: UInt64 = 0
        while i < count, base[i] >= 0x30, base[i] <= 0x39 {
            let (multiplied, overflow1) = value.multipliedReportingOverflow(by: 10)
            let (added, overflow2) = multiplied.addingReportingOverflow(UInt64(base[i] - 0x30))
            guard !overflow1, !overflow2 else { throw _ASFastBail() }
            value = added
            i += 1
        }
        let digits = i - start
        guard digits > 0, !(digits > 1 && base[start] == 0x30) else { throw _ASFastBail() }
        if i < count, base[i] == 0x2E || base[i] == 0x65 || base[i] == 0x45 { throw _ASFastBail() }
        return (negative, value)
    }

    private mutating func double() throws -> Double {
        skipWhitespace()
        let start = i
        while i < count {
            let byte = base[i]
            guard (byte >= 0x30 && byte <= 0x39) || byte == 0x2D || byte == 0x2B || byte == 0x2E || byte == 0x65 || byte == 0x45 else { break }
            i += 1
        }
        let text = String(decoding: UnsafeBufferPointer(start: base + start, count: i - start), as: UTF8.self)
        guard !text.isEmpty, let value = Double(text), value.isFinite else { throw _ASFastBail() }
        return value
    }

    // MARK: Structure

    @inline(__always)
    private mutating func skipWhitespace() {
        // Most values follow `:` or `,` directly; indentation runs go 8 bytes at a time.
        guard i < count, Self.isWhitespace(base[i]) else { return }
        i += 1
        while i + 8 <= count {
            let word = load(i)
            let space = Self.exactEqual(word, 0x20) | Self.exactEqual(word, 0x0A)
                | Self.exactEqual(word, 0x0D) | Self.exactEqual(word, 0x09)
            let other = ~space & Self.highs
            if other != 0 {
                i += other.trailingZeroBitCount >> 3
                return
            }
            i += 8
        }
        while i < count, Self.isWhitespace(base[i]) { i += 1 }
    }

    /// High bit set exactly in the bytes equal to `byte` (no borrow between lanes).
    @inline(__always)
    private static func exactEqual(_ x: UInt64, _ byte: UInt8) -> UInt64 {
        let y = x ^ (ones &* UInt64(byte))
        let nonZero = ((y & ~highs) &+ ~highs) | y
        return ~nonZero & highs
    }

    @inline(__always)
    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09
    }

    @inline(__always)
    private mutating func expect(_ byte: UInt8) throws {
        skipWhitespace()
        guard i < count, base[i] == byte else { throw _ASFastBail() }
        i += 1
    }

    private mutating func match(_ literal: StaticString) -> Bool {
        let length = literal.utf8CodeUnitCount
        guard i + length <= count, memcmp(base + i, literal.utf8Start, length) == 0 else { return false }
        // The literal must end there ("nullx" is not null).
        if i + length < count {
            let next = base[i + length]
            if (next >= 0x61 && next <= 0x7A) || (next >= 0x30 && next <= 0x39) { return false }
        }
        i += length
        return true
    }

    private mutating func consumeNull() -> Bool {
        skipWhitespace()
        return match("null")
    }

    @inline(__always)
    private func matches(_ key: Key, _ name: StaticString) -> Bool {
        key.length == name.utf8CodeUnitCount && memcmp(base + key.start, name.utf8Start, key.length) == 0
    }

    /// Next key of an object whose `{` was consumed, or nil at its `}`.
    /// Keys with escapes go to JSONDecoder.
    private mutating func nextKey(_ first: inout Bool) throws -> Key? {
        skipWhitespace()
        guard i < count else { throw _ASFastBail() }
        if base[i] == 0x7D { // `}` right after `{` or after a value
            i += 1
            return nil
        }
        if !first {
            guard base[i] == 0x2C else { throw _ASFastBail() }
            i += 1
            skipWhitespace()
        }
        first = false
        guard i < count, base[i] == 0x22 else { throw _ASFastBail() }
        i += 1
        let start = i
        var ascii = true
        i = scanString(from: i, ascii: &ascii)
        guard i < count, base[i] == 0x22 else { throw _ASFastBail() }
        let key = (start: start, length: i - start)
        i += 1
        try expect(0x3A) // :
        return key
    }

    /// True when another element of an array whose `[` was consumed follows.
    private mutating func nextElement(_ first: inout Bool) throws -> Bool {
        skipWhitespace()
        guard i < count else { throw _ASFastBail() }
        if base[i] == 0x5D {
            i += 1
            return false
        }
        if !first {
            guard base[i] == 0x2C else { throw _ASFastBail() }
            i += 1
        }
        first = false
        return true
    }

    /// Skips any value. Strings are scanned for their closing quote only.
    private mutating func skipValue() throws {
        skipWhitespace()
        guard i < count else { throw _ASFastBail() }
        let byte = base[i]
        if byte == 0x22 {
            try skipString()
            return
        }
        if byte == 0x7B || byte == 0x5B {
            var depth = 0
            while true {
                i = scanStructure(from: i)
                guard i < count else { throw _ASFastBail() }
                let current = base[i]
                if current == 0x22 {
                    try skipString()
                    continue
                }
                if current == 0x7B || current == 0x5B {
                    depth += 1
                } else {
                    depth -= 1
                    if depth == 0 {
                        i += 1
                        return
                    }
                }
                i += 1
            }
        }
        // Number or literal.
        let start = i
        while i < count {
            let current = base[i]
            if current == 0x2C || current == 0x7D || current == 0x5D || current == 0x20 || current == 0x0A || current == 0x0D || current == 0x09 { break }
            i += 1
        }
        guard i > start else { throw _ASFastBail() }
    }

    private mutating func skipString() throws {
        i += 1
        var ascii = true
        while true {
            i = scanString(from: i, ascii: &ascii)
            guard i < count else { throw _ASFastBail() }
            switch base[i] {
            case 0x22:
                i += 1
                return
            case 0x5C:
                i += 2
            default: // raw control character: invalid JSON
                throw _ASFastBail()
            }
        }
    }
}
