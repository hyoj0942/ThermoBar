import Foundation

/// The parts of a GitHub release that the in-app updater trusts, and the checks on them.
public struct ReleaseInfo: Equatable, Sendable {
    public let version: String      // "0.4.1", from the tag "v0.4.1"
    public let zip: URL             // ThermoBar-<version>.zip
    public let checksum: URL        // ThermoBar-<version>.zip.sha256
    public let page: URL

    public var zipName: String { "ThermoBar-\(version).zip" }

    public init(version: String, zip: URL, checksum: URL, page: URL) {
        self.version = version
        self.zip = zip
        self.checksum = checksum
        self.page = page
    }

    /// Parses `GET /repos/<repository>/releases/latest`. Returns nil for drafts, prereleases, a tag
    /// that is not a plain version, or assets that are missing or served from anywhere but this
    /// repository's release downloads.
    public static func parse(_ json: Data, repository: String) -> ReleaseInfo? {
        struct Asset: Decodable { let name: String; let browser_download_url: String }
        struct Release: Decodable {
            let tag_name: String
            let html_url: String
            let draft: Bool?
            let prerelease: Bool?
            let assets: [Asset]
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: json),
              release.draft != true, release.prerelease != true else { return nil }
        let version = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
        guard components(version) != nil else { return nil }
        let prefix = "https://github.com/\(repository)/releases/download/"
        func asset(_ name: String) -> URL? {
            guard let found = release.assets.first(where: { $0.name == name }),
                  found.browser_download_url.hasPrefix(prefix) else { return nil }
            return URL(string: found.browser_download_url)
        }
        let zipName = "ThermoBar-\(version).zip"
        guard let zip = asset(zipName), let checksum = asset(zipName + ".sha256"),
              let page = URL(string: release.html_url) else { return nil }
        return ReleaseInfo(version: version, zip: zip, checksum: checksum, page: page)
    }

    /// "1.2.10" > "1.2.9"; missing parts count as 0. False if either is not a plain dotted version.
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let a = components(candidate), let b = components(current) else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// The hex digest for `fileName` in a `shasum -a 256` output ("<hex>  <name>"), lowercased.
    public static func expectedDigest(in checksumFile: String, for fileName: String) -> String? {
        for line in checksumFile.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2 else { continue }
            let name = fields.last.map { $0.hasPrefix("*") ? String($0.dropFirst()) : String($0) }
            let hex = fields[0].lowercased()
            if name == fileName, hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) { return hex }
        }
        return nil
    }

    private static func components(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(part) else { return nil }
            numbers.append(n)
        }
        return numbers
    }
}
