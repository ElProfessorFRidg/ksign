//
//  Repository.swift
//  Feather
//
//  Created by Lakhan Lothiyi on 19/04/2025.
//

import Foundation
import SwiftUI

// Evidently, every repo is silly, they all have slightly different formats :c
// only altstore repo (ofc) has the correct format.
// we're going to use a defensive approach and try to parse many repos.

// MARK: - Repository

public struct ASRepository: Sendable, Decodable, Hashable, Identifiable {
    // Core data
    public var id: String?
    public var name: String?

    // descriptive fields
    public var subtitle: String?
    public var description: String?
    public var website: URL?
    public var iconURL: URL?
    public var headerURL: URL?
    public var tintColor: Color?

    // special fields
    public var patreonURL: URL?
    public var userInfo: UserInfo?

    // apps, news etc.
    public var apps: [App]
    public var featuredApps: [App.ID]?
    public var news: [News]?

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id)
        self.name = try container.decodeIfPresent(String.self, forKey: .name)

        self.subtitle = try container.decodeIfPresent(
            String.self,
            forKey: .subtitle
        )
        self.description = try container.decodeIfPresent(
            String.self,
            forKey: .description
        )
        self.website = try container.decodeIfPresent(URL.self, forKey: .website)
        self.iconURL = try container.decodeIfPresent(
            URL.self,
            forKey: .iconURL
        )
        self.headerURL = try container.decodeIfPresent(
            URL.self,
            forKey: .headerURL
        )
        self.tintColor =
            try container.decodeIfPresent(Color.self, forKey: .tintColor)

        let patreonString = try container.decodeIfPresent(String.self, forKey: .patreonURL)
        
        // another case of inconsistent altstore stuff
        if
            let string = patreonString,
            !string.isEmpty,
            let url = URL(string: string)
        {
            self.patreonURL = url
        } else {
            self.patreonURL = nil
        }

        self.userInfo = try container.decodeIfPresent(
            UserInfo.self,
            forKey: .userInfo
        )

        let decodedApps = try container.decodeIfPresent([App].self, forKey: .apps)
        guard
            let apps = decodedApps,
            !apps.isEmpty
        else {
            throw NSError(
                domain: "FeatherSources",
                code: 44521,
                userInfo: [
                    NSLocalizedDescriptionKey: "This source does not contain any apps."
                ]
            )
        }
        
        self.apps = apps
        self.featuredApps =
            try container.decodeIfPresent([App.ID].self, forKey: .featuredApps) ?? []
        self.news = try container.decodeIfPresent([News].self, forKey: .news)?.map {
            $0.addingVersionScreenshots(from: apps)
        } ?? []
    }

    public enum CodingKeys: String, CodingKey {
        case id = "identifier"
        case name,
             subtitle,
             description,
             website,
             patreonURL,
             userInfo,
             iconURL,
             headerURL,
             tintColor,
             apps,
             featuredApps,
             news
    }
    
    public var currentIconURL: URL? {
        iconURL ?? apps.first?.iconURL
    }

    //    func encode(to encoder: any Encoder) throws {
    //        var container = encoder.container(keyedBy: CodingKeys.self)
    //        try container.encode(id, forKey: .id)
    //        try container.encode(name, forKey: .name)
    //
    //        try container.encodeIfPresent(subtitle, forKey: .subtitle)
    //        try container.encodeIfPresent(description, forKey: .description)
    //        try container.encodeIfPresent(website, forKey: .website)
    //
    //        try container.encodeIfPresent(patreonURL, forKey: .patreonURL)
    //        try container.encodeIfPresent(userInfo, forKey: .userInfo)
    //
    //        try container.encodeIfPresent(apps, forKey: .apps)
    //        try container.encodeIfPresent(featuredApps, forKey: .featuredApps)
    //        try container.encodeIfPresent(news, forKey: .news)
    //    }
}

// MARK: - App

extension ASRepository {
    public struct App: Sendable, Decodable, Hashable, Identifiable {
        public var uuid = UUID()
        
        public var id: String?
        public var name: String?

        public var subtitle: String?
        public var description: String?

        public var developer: String?

        public var versions: [Version]?

        public var version: String?

        public var versionDate: DateParsed?

        public var versionDescription: String?

        // Kept as text and parsed on access: a source can list 10,000+ apps but only
        // the visible rows need their URLs. Parsing them all was 20% of the decode.
        var _downloadURL: String?
        var _iconURL: String?

        public var downloadURL: URL? {
            get { _downloadURL.flatMap(URL.init(string:)) }
            set { _downloadURL = newValue?.absoluteString }
        }

        public var localizedDescription: String?

        public var iconURL: URL? {
            get { _iconURL.flatMap(URL.init(string:)) }
            set { _iconURL = newValue?.absoluteString }
        }

        public var tintColor: Color?

        public var size: Int64?

        public var category: String?

        public var beta: Bool?

        public var permissions: [Permission]?

        public var appPermissions: AppPermissions?

        public var screenshots: Screenshots?

        public var screenshotURLs: [URL]?
        
        public var currentScreenshotURLs: [URL] {
            if let urls = currentAppVersion?.currentScreenshotURLs, !urls.isEmpty {
                return urls
            }
            let direct = screenshotURLs ?? []
            let nested = (screenshots?.iPhone ?? []) + (screenshots?.iPad ?? [])
            return direct + nested.filter { !direct.contains($0) }
        }
        
        public var marketplaceID: String?

        public struct Screenshots: Decodable, Hashable, Sendable {
            public var iPhone: [URL]?
            public var iPad: [URL]?

            public init(from decoder: any Decoder) throws {
                if let values = try? decoder.singleValueContainer().decode([URL].self) {
                    self.iPhone = values
                    self.iPad = []
                    return
                }
                if let values = try? decoder.singleValueContainer().decode([ScreenshotReference].self) {
                    self.iPhone = values.map(\.url)
                    self.iPad = []
                    return
                }

                let container = try decoder.container(keyedBy: CodingKeys.self)
                self.iPhone = Self.decodeURLs(from: container, forKey: .iPhone)
                self.iPad = Self.decodeURLs(from: container, forKey: .iPad)
            }

            private static func decodeURLs(
                from container: KeyedDecodingContainer<CodingKeys>,
                forKey key: CodingKeys
            ) -> [URL] {
                (try? container.decode([URL].self, forKey: key))
                    ?? (try? container.decode([ScreenshotReference].self, forKey: key).map(\.url))
                    ?? []
            }

            private struct ScreenshotReference: Decodable, Hashable, Sendable {
                let url: URL

                init(from decoder: any Decoder) throws {
                    if let value = try? decoder.singleValueContainer().decode(URL.self) {
                        self.url = value
                        return
                    }

                    let container = try decoder.container(keyedBy: ReferenceKeys.self)
                    self.url = try container.decodeIfPresent(URL.self, forKey: .url)
                        ?? container.decode(URL.self, forKey: .imageURL)
                }

                private enum ReferenceKeys: String, CodingKey {
                    case url, imageURL
                }
            }

            public enum CodingKeys: String, CodingKey {
                case iPhone = "iphone"
                case iPad = "ipad"
            }
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try container.decodeIfPresent(String.self, forKey: .id)
            self.name = try container.decodeIfPresent(String.self, forKey: .name)

            self.subtitle = try container.decodeIfPresent(
                String.self,
                forKey: .subtitle
            )
            self.description = try container.decodeIfPresent(
                String.self,
                forKey: .description
            )

            self.developer = try container.decodeIfPresent(String.self, forKey: .developer)

            self.versions = try container.decodeIfPresent(
                [Version].self,
                forKey: .versions
            )

            self.version = try container.decodeIfPresent(
                String.self,
                forKey: .version
            )

            self.versionDate = try container.decodeIfPresent(
                DateParsed.self,
                forKey: .versionDate
            )

            self.versionDescription = try container.decodeIfPresent(
                String.self,
                forKey: .versionDescription
            )

            self._downloadURL = try? container.decodeIfPresent(String.self, forKey: .downloadURL)

            self.localizedDescription =
                try container.decodeIfPresent(
                    String.self,
                    forKey: .localizedDescription
                )

            self._iconURL = try? container.decodeIfPresent(String.self, forKey: .iconURL)

            self.tintColor =
                try container.decodeIfPresent(Color.self, forKey: .tintColor)

            self.size =
                (try? container.decodeIfPresent(Int64.self, forKey: .size))
                ?? (try? container.decodeIfPresent(String.self, forKey: .size))
                .flatMap { Int64($0) }

            self.category = try container.decodeIfPresent(
                String.self,
                forKey: .category
            )

            self.beta =
                (try? container.decodeIfPresent(Bool.self, forKey: .beta)) ?? false

            self.permissions = try container.decodeIfPresent(
                [Permission].self,
                forKey: .permissions
            )
            self.appPermissions = try container.decodeIfPresent(
                AppPermissions.self,
                forKey: .appPermissions
            )

            self.screenshots = try? container.decodeIfPresent(
                Screenshots.self,
                forKey: .screenshots
            )

            self.screenshotURLs =
                try container.decodeIfPresent([URL].self, forKey: .screenshotURLs)
            
            if
                let marketplaceID = try container.decodeIfPresent(String.self, forKey: .marketplaceID),
                !marketplaceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                throw NSError(
                    domain: "FeatherSources",
                    code: 112789, userInfo: [NSLocalizedDescriptionKey: "AltStore PAL repositories aren't supported: \(id ?? "")"]
                )
            }
        }

        //        func encode(to encoder: any Encoder) throws {
        //            var container = encoder.container(keyedBy: CodingKeys.self)
        //            try container.encode(id, forKey: .id)
        //            try container.encode(name, forKey: .name)
        //
        //            try container.encodeIfPresent(subtitle, forKey: .subtitle)
        //            try container.encodeIfPresent(description, forKey: .description)
        //
        //            try container.encode(developer, forKey: .developer)
        //
        //            try container.encode(versions, forKey: .versions)
        //
        //            try container.encode(version, forKey: .version)
        //
        //            try container.encode(versionDate, forKey: .versionDate)
        //
        //            try container.encodeIfPresent(versionDescription, forKey: .versionDescription)
        //
        //            try container.encode(downloadURL, forKey: .downloadURL)
        //
        //            try container.encode(localizedDescription, forKey: .localizedDescription)
        //
        //            try container.encode(iconURL, forKey: .iconURL)
        //
        //            try container.encodeIfPresent(tintColor, forKey: .tintColor)
        //
        //            if let size = size {
        //                try container.encode(size, forKey: .size)
        //            }
        //
        //            try container.encode(category, forKey: .category)
        //            try container.encode(beta, forKey: .beta)
        //
        //            // try container.encode(permissions, forKey: .permissions)
        //            // try container.encode(appPermissions, forKey: .appPermissions)
        //
        //            try container.encode(screenshots, forKey: .screenshots)
        //        }

        public enum CodingKeys: String, CodingKey {
            case id = "bundleIdentifier"
            case name, subtitle, description
            case developer = "developerName"
            case versions, version, versionDate, versionDescription, downloadURL,
                localizedDescription, iconURL, tintColor, size, category, beta
            case permissions, appPermissions
            case screenshots, screenshotURLs
            case marketplaceID
        }
        
        public var currentAppVersion: Version? {
            versions?.first
        }
        
        public var currentName: String {
            var name = name ?? "Unknown"
            // additional check for blank names
            if name.isEmpty { name = "Unknown" }
            
            if let id, id.hasSuffix("Beta") {
                name += " (BETA)"
            }
            
            return name
        }
        
        public var currentVersion: String? {
            currentAppVersion?.version ?? version
        }
        
        public var currentDownloadUrl: URL? {
            currentAppVersion?.downloadURL ?? downloadURL
        }
        
        public var currentDate: DateParsed? {
            currentAppVersion?.date ?? versionDate
        }
        
        public var currentDescription: String? {
            subtitle ?? localizedDescription
        }
        
        // "UNIQUE" hahaha
        public var currentUniqueId: String {
            "\(id ?? uuid.uuidString).\(downloadURL?.absoluteString ?? uuid.uuidString)"
        }

        public struct Version: Decodable, Hashable, Identifiable, Comparable, Sendable {
            public var id: String { version + (build ?? "") }
            public var version: String
            public var build: String?
            public var date: DateParsed?
            public var localizedDescription: String?
            public var downloadURL: URL?
            public var size: UInt?
            public var minOSVersion: OSVersion?
            public var screenshots: Screenshots?
            public var screenshotURLs: [URL]?

            public var currentScreenshotURLs: [URL] {
                var seen = Set<URL>()
                return ((screenshotURLs ?? []) + (screenshots?.iPhone ?? []) + (screenshots?.iPad ?? []))
                    .filter { seen.insert($0).inserted }
            }

            public init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                self.version = try container.decode(String.self, forKey: .version)
                self.build = try container.decodeIfPresent(
                    String.self,
                    forKey: .build
                )
                self.date = try? container.decodeIfPresent(
                    DateParsed.self,
                    forKey: .date
                )
                self.localizedDescription =
                    try container.decodeIfPresent(
                        String.self,
                        forKey: .localizedDescription
                    )
                self.downloadURL = try container.decodeIfPresent(
                    URL.self,
                    forKey: .downloadURL
                )
                self.size =
                    (try? container.decodeIfPresent(UInt.self, forKey: .size))
                    ?? (try? container.decodeIfPresent(String.self, forKey: .size))
                    .flatMap { UInt($0) }
                self.minOSVersion = try container.decodeIfPresent(
                    OSVersion.self,
                    forKey: .minOSVersion
                )
                self.screenshots = try? container.decodeIfPresent(Screenshots.self, forKey: .screenshots)
                self.screenshotURLs = try? container.decodeIfPresent([URL].self, forKey: .screenshotURLs)
            }

            static public func < (lhs: Self, rhs: Self) -> Bool {
                // compare id
                lhs.id < rhs.id
            }

            public enum CodingKeys: String, CodingKey {
                case version
                case build = "buildVersion"
                case date, localizedDescription, downloadURL, size, minOSVersion
                case screenshots, screenshotURLs
            }
        }
    }
}

// MARK: - News

extension ASRepository {
    public struct News: Sendable, Decodable, Hashable, Identifiable {
        public var id: String
        public var title: String
        public var caption: String
        public var tintColor: Color?
        public var imageURL: URL?
        public var imageURLs: [URL]
        public var url: URL?
        public var appID: App.ID?
        public var date: DateParsed?
        public var notify: Bool

        public var allImageURLs: [URL] {
            var seen = Set<URL>()
            return ([imageURL].compactMap { $0 } + imageURLs).filter { seen.insert($0).inserted }
        }

        /// A news banner can be followed by the screenshots of its exact release.
        /// Matching a release URL or timestamp prevents old news showing the latest app's images.
        func addingVersionScreenshots(from apps: [App]) -> Self {
            guard imageURLs.isEmpty, let appID, let app = apps.first(where: { $0.id == appID }) else {
                return self
            }
            let versions = app.versions ?? []
            let release = Self.releaseIdentifier(url)
            let matchingRelease = versions.first {
                guard let url, let downloadURL = $0.downloadURL else { return false }
                return url == downloadURL || (release != nil && release == Self.releaseIdentifier(downloadURL))
            }
            let matchingDate = versions.first {
                guard let date = date?.date, let versionDate = $0.date?.date else { return false }
                return date == versionDate
            }
            var result = self
            if let version = matchingRelease ?? matchingDate {
                result.imageURLs = version.currentScreenshotURLs
            } else if let date = date?.date, date == app.currentDate?.date {
                result.imageURLs = app.currentScreenshotURLs
            }
            return result
        }

        private static func releaseIdentifier(_ url: URL?) -> String? {
            guard let url, let host = url.host else { return nil }
            let parts = url.pathComponents
            guard let index = parts.firstIndex(of: "releases"), parts.count > index + 2,
                  parts[index + 1] == "tag" || parts[index + 1] == "download" else { return nil }
            return host + parts[...index].joined(separator: "/") + "/" + parts[index + 2]
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try container.decodeIfPresent(String.self, forKey: .id)
                ?? container.decode(String.self, forKey: .idAlias)
            self.title = try container.decode(String.self, forKey: .title)
            self.caption = try container.decodeIfPresent(String.self, forKey: .caption)
                ?? container.decodeIfPresent(String.self, forKey: .description)
                ?? ""
            self.tintColor = try container.decodeIfPresent(
                Color.self,
                forKey: .tintColor
            )

            let imageURL = (try? container.decodeIfPresent(URL.self, forKey: .imageURL))
                ?? (try? container.decodeIfPresent(URL.self, forKey: .image))
                ?? (try? container.decodeIfPresent(URL.self, forKey: .bannerURL))
            let imageURLs = Self.decodeImageURLs(from: container, forKey: .imageURLs)
                ?? Self.decodeImageURLs(from: container, forKey: .screenshotURLs)
                ?? Self.decodeImageURLs(from: container, forKey: .images)
                ?? Self.decodeImageURLs(from: container, forKey: .screenshots)
                ?? []
            self.imageURL = imageURL ?? imageURLs.first
            self.imageURLs = imageURLs
            self.url = try container.decodeIfPresent(URL.self, forKey: .url)
            self.appID = try container.decodeIfPresent(App.ID.self, forKey: .appID)
            self.date = try container.decodeIfPresent(DateParsed.self, forKey: .date)
            self.notify =
                try container.decodeIfPresent(Bool.self, forKey: .notify) ?? false
        }

        private static func decodeImageURLs(
            from container: KeyedDecodingContainer<CodingKeys>,
            forKey key: CodingKeys
        ) -> [URL]? {
            if let urls = try? container.decode([URL].self, forKey: key) {
                return urls
            }
            if let references = try? container.decode([ImageReference].self, forKey: key) {
                return references.map(\.url)
            }
            return nil
        }

        struct ImageReference: Decodable {
            let url: URL

            init(from decoder: any Decoder) throws {
                if let value = try? decoder.singleValueContainer().decode(URL.self) {
                    self.url = value
                    return
                }

                let container = try decoder.container(keyedBy: ImageReferenceKeys.self)
                self.url = try container.decodeIfPresent(URL.self, forKey: .url)
                    ?? container.decode(URL.self, forKey: .imageURL)
            }
        }

        private enum ImageReferenceKeys: String, CodingKey {
            case url, imageURL
        }

        public enum CodingKeys: String, CodingKey {
            case id = "identifier"
            case idAlias = "id"
            case title, caption, description, tintColor, imageURL, image, bannerURL
            case imageURLs, screenshotURLs, images, screenshots
            case url, appID, date, notify
        }
    }
}

extension ASRepository {
    public struct Permission: Decodable, Hashable, Sendable {
        public var type: String
        public var usageDescription: String
    }
}

extension ASRepository {
    public struct AppPermissions: Decodable, Hashable, Sendable {
        public var entitlements: [Entitlement]?
        public var privacy: [Privacy]?

        public struct Entitlement: Decodable, Hashable, Sendable {
            public var name: String

            public init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                self.name = try container.decode(String.self)
            }
        }

        public struct Privacy: Decodable, Hashable, Sendable {
            public var name: String
            public var usageDescription: String
        }

        public struct PrivacyDictionary: Decodable, Hashable, Sendable {
            private var _permissions: [String: String]
            
            public var privacyArray: [Privacy] {
                _permissions.map { Privacy(name: $0.key, usageDescription: $0.value) }
            }
            
            public init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                self._permissions = try container.decode([String: String].self)
            }
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.entitlements = try? container.decodeIfPresent(
                [Entitlement].self,
                forKey: .entitlements
            )
            // some people are silly and are using empty dictionaries instead of empty arrays so lets ignore decoding errors
            self.privacy = try? container.decodeIfPresent(
                [Privacy].self,
                forKey: .privacy
            )
            // lets not ignore the silly people
            if self.privacy == nil {
                if let privacyDict = try? container.decodeIfPresent(
                    PrivacyDictionary.self,
                    forKey: .privacy
                ) {
                    self.privacy = privacyDict.privacyArray
                }
            }
        }

        public enum CodingKeys: String, CodingKey {
            case entitlements
            case privacy
        }
    }
}

extension ASRepository {
    public struct UserInfo: Decodable, Hashable, Sendable {
        public var patreonAccessToken: String?
    }
}

// MARK: - DateParsed

// everyone keeps using different formats for dates, even altstore

// taken from meret
public struct DateParsed: Codable, Equatable, Hashable, Comparable, Sendable {
    public let date: Date
    public let rawDate: RawDate
    
    public enum RawDate: Decodable, Hashable, Sendable {
        case number(Double)
        case string(String)
    }
    
    // ISO8601 formatters (more accurate for machine-generated dates)
    private static let isoFormatters: [ISO8601DateFormatter] = [
        {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }(),
        {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter
        }()
    ]
    
    // legacy formatters
    private static let formatters: [DateFormatter] = {
        let locale = Locale(identifier: "en_US_POSIX")
        let tz = TimeZone(secondsFromGMT: 0)
        
        return [
            "yyyy-MM-dd'T'HH:mm:ss.SSSZ",
            "yyyy-MM-dd'T'HH:mm:ssZ",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd",
            "EEE, dd MMM yyyy HH:mm:ss zzz", // RFC1123
            "EEE MMM dd HH:mm:ss Z yyyy",    // Twitter
            "yyyy-MM-dd HH:mm:ss",
        ].map {
            let formatter = DateFormatter()
            formatter.dateFormat = $0
            formatter.locale = locale
            formatter.timeZone = tz
            return formatter
        }
    }()
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        
        // prevent nil
        if container.decodeNil() {
            throw DecodingError.valueNotFound(
                Date.self,
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "Found nil for date. Mark the date optional."
                )
            )
        }
        
        // Strings first: almost every source uses them, and a failed decode
        // builds an error, which cost more than parsing the date itself.
        guard let rawString = try? container.decode(String.self) else {
            // timestamp (e.g., 1699999999.0)
            let timestamp = try container.decode(Double.self)
            self.date = Date(timeIntervalSince1970: timestamp)
            self.rawDate = .number(timestamp)
            return
        }
        
        guard let parsed = Self.parse(rawString) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Failed to decode date from: \(rawString)"
            )
        }
        self.date = parsed.date
        self.rawDate = .string(parsed.trimmed)
    }
    
    init(date: Date, rawDate: RawDate) {
        self.date = date
        self.rawDate = rawDate
    }
    
    /// Shared by `init(from:)` and the fast source parser.
    static func parse(_ rawString: String) -> (date: Date, trimmed: String)? {
        let dateString = Self.isTrimmed(rawString)
            ? rawString
            : rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        
        // Fast path for the ISO-like dates almost every source uses. Large sources
        // have thousands of dates and the formatters below cost far more per date.
        if let date = Self.parseCommonDate(dateString) {
            return (date, dateString)
        }
        
        // ISO8601 formatters
        for formatter in Self.isoFormatters {
            if let date = formatter.date(from: dateString) {
                return (date, dateString)
            }
        }
        
        // legacy formatters
        for formatter in Self.formatters {
            if let date = formatter.date(from: dateString) {
                return (date, dateString)
            }
        }
        
        // numeric timestamp string
        if let timestamp = Double(dateString) {
            return (Date(timeIntervalSince1970: timestamp), dateString)
        }
        return nil
    }
    
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(date)
    }
    
    /// Avoids `trimmingCharacters` (a CharacterSet scan) for the usual clean value.
    private static func isTrimmed(_ string: String) -> Bool {
        guard let first = string.utf8.first, let last = string.utf8.last else { return true }
        return first > 32 && first < 128 && last > 32 && last < 128
    }
    
    /// Parses `yyyy-MM-dd`, optionally followed by `T` or a space, `HH:mm`,
    /// `:ss`, a fraction and `Z`, `±HH:mm` or `±HHmm`. Without a zone the date is
    /// UTC, like the formatters. Anything else returns nil and uses the formatters.
    static func parseCommonDate(_ string: String) -> Date? {
        var string = string
        return string.withUTF8 { parseCommonDate(bytes: $0) }
    }
    
    private static func parseCommonDate<C: RandomAccessCollection>(bytes: C) -> Date? where C.Element == UInt8, C.Index == Int {
        let start = bytes.startIndex
        let count = bytes.count
        func at(_ offset: Int) -> UInt8? { offset < count ? bytes[start + offset] : nil }
        func number(_ offset: Int, _ length: Int) -> Int? {
            guard offset + length <= count else { return nil }
            var value = 0
            for index in offset..<(offset + length) {
                let byte = bytes[start + index]
                guard byte >= 48, byte <= 57 else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }
        
        guard
            let year = number(0, 4), at(4) == 45,
            let month = number(5, 2), at(7) == 45,
            let day = number(8, 2),
            (1...12).contains(month), (1...31).contains(day)
        else { return nil }
        
        var hour = 0, minute = 0, second = 0
        var fraction = 0.0
        var offsetSeconds = 0
        var position = 10
        
        if position < count {
            guard at(position) == 84 || at(position) == 32, // "T" or " "
                  let h = number(position + 1, 2), at(position + 3) == 58,
                  let m = number(position + 4, 2),
                  h < 24, m < 60
            else { return nil }
            hour = h
            minute = m
            position += 6
            
            if at(position) == 58 { // ":"
                guard let s = number(position + 1, 2), s <= 60 else { return nil }
                second = s
                position += 3
                
                if at(position) == 46 { // "."
                    position += 1
                    var scale = 0.1
                    let fractionStart = position
                    while let byte = at(position), byte >= 48, byte <= 57 {
                        fraction += Double(byte - 48) * scale
                        scale /= 10
                        position += 1
                    }
                    guard position > fractionStart else { return nil }
                }
            }
            
            if let sign = at(position) {
                if sign == 90 || sign == 122 { // "Z" / "z"
                    position += 1
                } else if sign == 43 || sign == 45 { // "+" / "-"
                    guard let zoneHour = number(position + 1, 2) else { return nil }
                    var zoneMinute = 0
                    if at(position + 3) == 58 {
                        guard let value = number(position + 4, 2) else { return nil }
                        zoneMinute = value
                        position += 6
                    } else if let value = number(position + 3, 2) {
                        zoneMinute = value
                        position += 5
                    } else {
                        position += 3
                    }
                    guard zoneHour < 24, zoneMinute < 60 else { return nil }
                    offsetSeconds = (zoneHour * 3600 + zoneMinute * 60) * (sign == 45 ? -1 : 1)
                } else {
                    return nil
                }
            }
            guard position == count else { return nil }
        }
        
        // Days since 1970-01-01 in the proleptic Gregorian calendar.
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        
        let seconds = days * 86_400 + hour * 3600 + minute * 60 + second - offsetSeconds
        return Date(timeIntervalSince1970: Double(seconds) + fraction)
    }
    
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.date == rhs.date
    }
    
    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.date < rhs.date
    }
}


public struct OSVersion: Decodable, Hashable, CustomStringConvertible, Sendable {
    public var description: String {
        return "\(majorVersion).\(minorVersion).\(patchVersion)"
    }

    public var majorVersion: UInt
    public var minorVersion: UInt
    public var patchVersion: UInt

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(string: try container.decode(String.self))
    }

    init(string versionString: String) {
        let components = versionString.split(separator: ".").compactMap { UInt($0) }

        self.majorVersion = components[safe: 0] ?? 0
        self.minorVersion = components[safe: 1] ?? 0
        self.patchVersion = components[safe: 2] ?? 0
    }
}

