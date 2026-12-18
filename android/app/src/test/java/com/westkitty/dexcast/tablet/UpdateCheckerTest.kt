package com.westkitty.dexcast.tablet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class UpdateCheckerTest {
    @Test
    fun versionComparisonHandlesNormalAndMultiDigitVersions() {
        assertTrue(ReleaseUpdate.isNewer("0.9.6", "0.9.5"))
        assertTrue(ReleaseUpdate.isNewer("v0.9.6", "0.9.5"))
        assertTrue(ReleaseUpdate.isNewer("v0.9.10", "v0.9.9"))
        assertTrue(ReleaseUpdate.isNewer("1.0.0", "0.9.99"))
        assertFalse(ReleaseUpdate.isNewer("0.9.5", "0.9.5"))
        assertFalse(ReleaseUpdate.isNewer("v0.9.4", "0.9.5"))
        assertFalse(ReleaseUpdate.isNewer("0.9.9", "0.9.10"))
    }

    @Test
    fun malformedTagsAreIgnored() {
        assertNull(ReleaseUpdate.parseVersion(null))
        assertNull(ReleaseUpdate.parseVersion(""))
        assertNull(ReleaseUpdate.parseVersion("v0.9"))
        assertNull(ReleaseUpdate.parseVersion("0.9.5-beta1"))
        assertNull(ReleaseUpdate.parseVersion("release-2026"))
        assertNull(ReleaseUpdate.parseVersion("v1.2.3.4"))
        assertFalse(ReleaseUpdate.isNewer("v0.9.6-rc1", "0.9.5"))
        assertFalse(ReleaseUpdate.isNewer("0.9.6", "bad"))
    }

    @Test
    fun parsesStandardGitHubLatestReleaseJson() {
        val json = """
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
        """.trimIndent()

        val info = ReleaseUpdate.parseLatestReleaseJson(json)
        assertNotNull(info)
        assertEquals("v0.9.6", info!!.tagName)
        assertEquals("0.9.6", info.version)
        assertEquals("DexCast-Android.apk", info.apkName)
        assertEquals(
            "https://github.com/westkitty/DexCast/releases/download/v0.9.6/DexCast-Android.apk",
            info.apkUrl,
        )
        assertEquals(
            "https://github.com/westkitty/DexCast/releases/download/v0.9.6/SHA256SUMS.txt",
            info.checksumsUrl,
        )
    }

    @Test
    fun ignoresDraftPrereleaseAndNonHttpsAssets() {
        val prereleaseJson = """
        {
          "tag_name": "v0.9.7",
          "prerelease": true,
          "assets": [
            {"name": "DexCast-Android.apk", "browser_download_url": "https://example.com/a.apk"}
          ]
        }
        """.trimIndent()
        assertNull(ReleaseUpdate.parseLatestReleaseJson(prereleaseJson))

        val httpOnlyJson = """
        {
          "tag_name": "v0.9.7",
          "prerelease": false,
          "assets": [
            {"name": "DexCast-Android.apk", "browser_download_url": "http://example.com/a.apk"}
          ]
        }
        """.trimIndent()
        assertNull(ReleaseUpdate.parseLatestReleaseJson(httpOnlyJson))
    }

    @Test
    fun parsesSha256SumsAndComputesHash() {
        val expectedHash = "f949c0fab15536240a69406de1204976622b138b5509b146a87be7c4ee5eca62"
        val sums = """
            15b2e2fc35e179550217ff317d82013b94cb2cbd53aaac12a8041515e7fd03e0  DexCast-macOS-signed.zip
            $expectedHash  DexCast-Android.apk
        """.trimIndent()

        assertEquals(expectedHash, ReleaseUpdate.parseExpectedSha256(sums, "DexCast-Android.apk"))
        assertNull(ReleaseUpdate.parseExpectedSha256(sums, "Missing.apk"))

        // SHA-256 of empty byte array
        assertEquals(
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            ReleaseUpdate.sha256Hex(ByteArray(0)),
        )
    }
}
