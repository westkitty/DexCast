import XCTest
@testable import DexMirrorProtocol

final class ReleaseUpdateTests: XCTestCase {
    func testVersionComparison() {
        XCTAssertTrue(ReleaseUpdate.isNewer("0.9.6", than: "0.9.5"))
        XCTAssertTrue(ReleaseUpdate.isNewer("v0.9.6", than: "0.9.5"))
        XCTAssertTrue(ReleaseUpdate.isNewer("v0.9.10", than: "v0.9.9"))
        XCTAssertTrue(ReleaseUpdate.isNewer("1.0.0", than: "0.9.99"))
        XCTAssertFalse(ReleaseUpdate.isNewer("0.9.5", than: "0.9.5"))
        XCTAssertFalse(ReleaseUpdate.isNewer("v0.9.4", than: "0.9.5"))
        XCTAssertFalse(ReleaseUpdate.isNewer("0.9.9", than: "0.9.10"))
    }

    func testMalformedTagsAreIgnored() {
        XCTAssertNil(SemVer(""))
        XCTAssertNil(SemVer("v0.9"))
        XCTAssertNil(SemVer("0.9.5-beta1"))
        XCTAssertNil(SemVer("v1.2.3.4"))
        XCTAssertNil(SemVer("not-a-version"))
        XCTAssertFalse(ReleaseUpdate.isNewer("v0.9.6-rc1", than: "0.9.5"))
        XCTAssertFalse(ReleaseUpdate.isNewer("0.9.6", than: "invalid"))
    }

    func testParsesGitHubReleaseJson() {
        let json = """
        {
          "tag_name": "v0.9.6",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/westkitty/DexCast/releases/tag/v0.9.6",
          "assets": [
            {
              "name": "DexCast-macOS-signed.zip",
              "browser_download_url": "https://github.com/westkitty/DexCast/releases/download/v0.9.6/DexCast-macOS-signed.zip"
            },
            {
              "name": "DexCast-Android.apk",
              "browser_download_url": "https://github.com/westkitty/DexCast/releases/download/v0.9.6/DexCast-Android.apk"
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/westkitty/DexCast/releases/download/v0.9.6/SHA256SUMS.txt"
            }
          ]
        }
        """.data(using: .utf8)!

        let release = ReleaseUpdate.parseLatestRelease(data: json)
        XCTAssertNotNil(release)
        XCTAssertEqual(release?.tagName, "v0.9.6")
        XCTAssertEqual(release?.version, "0.9.6")
        XCTAssertEqual(release?.macAssetName, "DexCast-macOS-signed.zip")
        XCTAssertEqual(release?.macAssetURL?.absoluteString, "https://github.com/westkitty/DexCast/releases/download/v0.9.6/DexCast-macOS-signed.zip")
        XCTAssertEqual(release?.androidAssetName, "DexCast-Android.apk")
        XCTAssertEqual(release?.checksumsURL?.absoluteString, "https://github.com/westkitty/DexCast/releases/download/v0.9.6/SHA256SUMS.txt")
    }

    func testIgnoresPrereleaseAndDraft() {
        let prerelease = #"{"tag_name":"v0.9.7","prerelease":true,"assets":[]}"#.data(using: .utf8)!
        let draft = #"{"tag_name":"v0.9.7","draft":true,"assets":[]}"#.data(using: .utf8)!
        XCTAssertNil(ReleaseUpdate.parseLatestRelease(data: prerelease))
        XCTAssertNil(ReleaseUpdate.parseLatestRelease(data: draft))
    }

    func testParseSHA256Sums() {
        let sums = """
        15b2e2fc35e179550217ff317d82013b94cb2cbd53aaac12a8041515e7fd03e0  DexCast-macOS-signed.zip
        f949c0fab15536240a69406de1204976622b138b5509b146a87be7c4ee5eca62 *DexCast-Android.apk
        """
        XCTAssertEqual(
            ReleaseUpdate.parseSHA256Sums(sums, for: "DexCast-macOS-signed.zip"),
            "15b2e2fc35e179550217ff317d82013b94cb2cbd53aaac12a8041515e7fd03e0"
        )
        XCTAssertEqual(
            ReleaseUpdate.parseSHA256Sums(sums, for: "DexCast-Android.apk"),
            "f949c0fab15536240a69406de1204976622b138b5509b146a87be7c4ee5eca62"
        )
        XCTAssertNil(ReleaseUpdate.parseSHA256Sums(sums, for: "Other.zip"))
    }
}
