import Foundation

/// Pure Foundation GitHub release parsing, semantic version comparison, and SHA-256 manifest parsing.
/// Shared between DexMirrorProtocol (tested on Linux & macOS via swift test) and DexCast.app.
public struct SemVer: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let body = trimmed.hasPrefix("v") ? String(trimmed.dropFirst()) : trimmed
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        for p in parts {
            guard !p.isEmpty, p.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        }
        guard let maj = Int(parts[0]), let min = Int(parts[1]), let pat = Int(parts[2]) else {
            return nil
        }
        self.major = maj
        self.minor = min
        self.patch = pat
    }

    public static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }

    public var description: String { "\(major).\(minor).\(patch)" }
}

public struct GitHubRelease: Equatable, Sendable {
    public let tagName: String
    public let version: String
    public let htmlURL: URL?
    public let macAssetName: String?
    public let macAssetURL: URL?
    public let androidAssetName: String?
    public let androidAssetURL: URL?
    public let checksumsURL: URL?

    public init(
        tagName: String,
        version: String,
        htmlURL: URL?,
        macAssetName: String?,
        macAssetURL: URL?,
        androidAssetName: String?,
        androidAssetURL: URL?,
        checksumsURL: URL?
    ) {
        self.tagName = tagName
        self.version = version
        self.htmlURL = htmlURL
        self.macAssetName = macAssetName
        self.macAssetURL = macAssetURL
        self.androidAssetName = androidAssetName
        self.androidAssetURL = androidAssetURL
        self.checksumsURL = checksumsURL
    }
}

public enum ReleaseUpdate {
    public static let latestReleaseAPI = URL(string: "https://api.github.com/repos/westkitty/DexCast/releases/latest")!

    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let cand = SemVer(candidate), let cur = SemVer(current) else { return false }
        return cand > cur
    }

    private struct RawAsset: Decodable {
        let name: String
        let browser_download_url: String
    }

    private struct RawRelease: Decodable {
        let tag_name: String
        let draft: Bool?
        let prerelease: Bool?
        let html_url: String?
        let assets: [RawAsset]?
    }

    public static func parseLatestRelease(data: Data) -> GitHubRelease? {
        guard let raw = try? JSONDecoder().decode(RawRelease.self, from: data) else { return nil }
        if raw.draft == true || raw.prerelease == true { return nil }
        let trimmedTag = raw.tag_name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = SemVer(trimmedTag) else { return nil }

        let assets = raw.assets ?? []
        var exactMac: (String, URL)?
        var fallbackMac: (String, URL)?
        var exactAndroid: (String, URL)?
        var fallbackAndroid: (String, URL)?
        var exactSums: URL?
        var fallbackSums: URL?

        for asset in assets {
            let name = asset.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty,
                  let url = URL(string: asset.browser_download_url),
                  url.scheme?.lowercased() == "https" else {
                continue
            }
            if name == "DexCast-macOS-signed.zip" {
                exactMac = (name, url)
            } else if name.hasPrefix("DexCast-macOS"), name.hasSuffix(".zip"), fallbackMac == nil {
                fallbackMac = (name, url)
            } else if name == "DexCast-Android.apk" {
                exactAndroid = (name, url)
            } else if name.hasSuffix(".apk"), fallbackAndroid == nil {
                fallbackAndroid = (name, url)
            } else if name == "SHA256SUMS.txt" {
                exactSums = url
            } else if (name.hasSuffix(".sha256") || name.hasSuffix(".sha256.txt")), fallbackSums == nil {
                fallbackSums = url
            }
        }

        let mac = exactMac ?? fallbackMac
        let android = exactAndroid ?? fallbackAndroid
        let htmlURL = raw.html_url.flatMap { URL(string: $0) }.flatMap { $0.scheme?.lowercased() == "https" ? $0 : nil }

        return GitHubRelease(
            tagName: trimmedTag.hasPrefix("v") ? trimmedTag : "v\(parsed.description)",
            version: parsed.description,
            htmlURL: htmlURL,
            macAssetName: mac?.0,
            macAssetURL: mac?.1,
            androidAssetName: android?.0,
            androidAssetURL: android?.1,
            checksumsURL: exactSums ?? fallbackSums
        )
    }

    public static func parseSHA256Sums(_ text: String, for filename: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            guard let ws = line.firstIndex(where: { $0.isWhitespace }) else { continue }
            let digest = String(line[..<ws]).lowercased()
            let rest = line[ws...].trimmingCharacters(in: .whitespaces)
            let name = rest.hasPrefix("*") ? String(rest.dropFirst()) : rest
            guard name == filename,
                  digest.count == 64,
                  digest.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) else {
                continue
            }
            return digest
        }
        return nil
    }
}
