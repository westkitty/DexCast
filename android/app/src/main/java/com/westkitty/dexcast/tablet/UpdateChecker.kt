package com.westkitty.dexcast.tablet

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.Executors

/**
 * Pure, JVM-unit-testable GitHub release parsing, version comparison, and SHA-256 verification.
 */
object ReleaseUpdate {
    const val LATEST_RELEASE_API = "https://api.github.com/repos/westkitty/DexCast/releases/latest"
    private val SEMVER_REGEX = Regex("""^v?(\d+)\.(\d+)\.(\d+)$""")
    private val HEX64_REGEX = Regex("^[0-9a-fA-F]{64}$")

    data class SemVer(val major: Int, val minor: Int, val patch: Int) : Comparable<SemVer> {
        override fun compareTo(other: SemVer): Int {
            if (major != other.major) return major.compareTo(other.major)
            if (minor != other.minor) return minor.compareTo(other.minor)
            return patch.compareTo(other.patch)
        }

        override fun toString(): String = "$major.$minor.$patch"
    }

    data class ReleaseInfo(
        val tagName: String,
        val version: String,
        val apkName: String,
        val apkUrl: String,
        val checksumsUrl: String?,
        val htmlUrl: String,
    )

    fun parseVersion(raw: String?): SemVer? {
        val text = raw?.trim() ?: return null
        val match = SEMVER_REGEX.matchEntire(text) ?: return null
        val major = match.groupValues[1].toIntOrNull() ?: return null
        val minor = match.groupValues[2].toIntOrNull() ?: return null
        val patch = match.groupValues[3].toIntOrNull() ?: return null
        return SemVer(major, minor, patch)
    }

    fun isNewer(candidate: String?, current: String?): Boolean {
        val cand = parseVersion(candidate) ?: return false
        val cur = parseVersion(current) ?: return false
        return cand > cur
    }

    fun parseLatestReleaseJson(rawJson: String): ReleaseInfo? {
        val obj = try { JSONObject(rawJson) } catch (_: Exception) { return null }
        if (obj.optBoolean("draft", false) || obj.optBoolean("prerelease", false)) return null

        val tagName = obj.optString("tag_name", "").trim()
        val parsed = parseVersion(tagName) ?: return null
        val htmlUrl = obj.optString("html_url", "").trim()
        val assets = obj.optJSONArray("assets") ?: return null

        var exactApk: Pair<String, String>? = null
        var fallbackDexCastApk: Pair<String, String>? = null
        var fallbackAnyApk: Pair<String, String>? = null
        var exactSums: String? = null
        var fallbackSums: String? = null

        for (i in 0 until assets.length()) {
            val asset = assets.optJSONObject(i) ?: continue
            val name = asset.optString("name", "").trim()
            val url = asset.optString("browser_download_url", "").trim()
            if (name.isEmpty() || !url.startsWith("https://")) continue

            when {
                name == "DexCast-Android.apk" -> exactApk = name to url
                name.startsWith("DexCast-Android") && name.endsWith(".apk") && fallbackDexCastApk == null ->
                    fallbackDexCastApk = name to url
                name.endsWith(".apk") && fallbackAnyApk == null ->
                    fallbackAnyApk = name to url
                name == "SHA256SUMS.txt" -> exactSums = url
                (name.endsWith(".sha256") || name.endsWith(".sha256.txt")) && fallbackSums == null ->
                    fallbackSums = url
            }
        }

        val chosenApk = exactApk ?: fallbackDexCastApk ?: fallbackAnyApk ?: return null
        return ReleaseInfo(
            tagName = if (tagName.startsWith("v")) tagName else "v$parsed",
            version = parsed.toString(),
            apkName = chosenApk.first,
            apkUrl = chosenApk.second,
            checksumsUrl = exactSums ?: fallbackSums,
            htmlUrl = htmlUrl,
        )
    }

    fun parseExpectedSha256(sumsText: String, assetName: String): String? {
        for (rawLine in sumsText.lineSequence()) {
            val line = rawLine.trim()
            if (line.isEmpty()) continue
            val splitIdx = line.indexOfFirst { it.isWhitespace() }
            if (splitIdx <= 0) continue
            val digest = line.substring(0, splitIdx).trim()
            val name = line.substring(splitIdx).trim().removePrefix("*")
            if (name == assetName && HEX64_REGEX.matches(digest)) {
                return digest.lowercase()
            }
        }
        return null
    }

    fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return digest.joinToString("") { "%02x".format(it) }
    }

    fun sha256Hex(file: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(64 * 1024)
        FileInputStream(file).use { input ->
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                md.update(buf, 0, n)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }
}

/**
 * Background GitHub Releases update checker & one-tap APK downloader/installer for Android.
 * Fail-silent when offline; throttled via SharedPreferences so it never nags.
 */
object UpdateChecker {
    private const val PREFS = "dexcast_update_check"
    private const val KEY_LAST_CHECK_MS = "last_check_ms"
    private const val KEY_CACHED_JSON = "cached_json"
    private const val CHECK_INTERVAL_MS = 6L * 60L * 60L * 1000L // 6 hours
    private const val MAX_APK_BYTES = 128L * 1024L * 1024L

    private val executor = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    fun checkForUpdate(
        context: Context,
        currentVersion: String = BuildConfig.VERSION_NAME,
        force: Boolean = false,
        onResult: (ReleaseUpdate.ReleaseInfo?) -> Unit,
    ) {
        val appCtx = context.applicationContext
        executor.execute {
            val release = try {
                val prefs = appCtx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                val now = System.currentTimeMillis()
                val last = prefs.getLong(KEY_LAST_CHECK_MS, 0L)
                val cached = prefs.getString(KEY_CACHED_JSON, null)

                val json = if (!force && cached != null && (now - last) in 0 until CHECK_INTERVAL_MS) {
                    cached
                } else {
                    val fetched = fetchText(ReleaseUpdate.LATEST_RELEASE_API, currentVersion, maxBytes = 256 * 1024)
                    if (fetched != null) {
                        prefs.edit()
                            .putLong(KEY_LAST_CHECK_MS, now)
                            .putString(KEY_CACHED_JSON, fetched)
                            .apply()
                    }
                    fetched ?: cached
                }

                val parsed = json?.let { ReleaseUpdate.parseLatestReleaseJson(it) }
                if (parsed != null && ReleaseUpdate.isNewer(parsed.version, currentVersion)) parsed else null
            } catch (_: Exception) {
                null
            }
            main.post { onResult(release) }
        }
    }

    fun downloadAndInstall(
        activity: Activity,
        release: ReleaseUpdate.ReleaseInfo,
        onProgress: (String) -> Unit,
        onError: (String) -> Unit,
    ) {
        val appCtx = activity.applicationContext
        executor.execute {
            try {
                main.post { onProgress("Downloading ${release.tagName}…") }
                val dir = ApkUpdateProvider.updatesDir(appCtx)
                // Clean old cached APKs so cache stays small.
                dir.listFiles()?.forEach { if (it.name.endsWith(".apk") || it.name.endsWith(".tmp")) it.delete() }

                val tempFile = File(dir, "DexCast-Android-${release.version}.apk.tmp")
                val finalFile = File(dir, "DexCast-Android-${release.version}.apk")
                downloadFile(release.apkUrl, tempFile, BuildConfig.VERSION_NAME)

                if (release.checksumsUrl != null) {
                    main.post { onProgress("Verifying ${release.tagName}…") }
                    val sums = fetchText(release.checksumsUrl, BuildConfig.VERSION_NAME, maxBytes = 64 * 1024)
                        ?: throw IllegalStateException("Could not download release checksums.")
                    val expected = ReleaseUpdate.parseExpectedSha256(sums, release.apkName)
                        ?: throw IllegalStateException("Release checksum missing for ${release.apkName}.")
                    val actual = ReleaseUpdate.sha256Hex(tempFile)
                    if (actual != expected) {
                        tempFile.delete()
                        throw IllegalStateException("APK checksum mismatch.")
                    }
                }

                if (finalFile.exists()) finalFile.delete()
                if (!tempFile.renameTo(finalFile)) {
                    tempFile.copyTo(finalFile, overwrite = true)
                    tempFile.delete()
                }

                val uri = ApkUpdateProvider.uriFor(appCtx, finalFile)
                val installIntent = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, ApkUpdateProvider.APK_MIME)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                main.post {
                    try {
                        activity.startActivity(installIntent)
                        onProgress("Installer opened for ${release.tagName}")
                    } catch (e: Exception) {
                        onError("Could not open Android installer: ${e.message ?: "unknown error"}")
                    }
                }
            } catch (e: Exception) {
                main.post { onError(e.message ?: "Update download failed") }
            }
        }
    }

    private fun fetchText(urlString: String, version: String, maxBytes: Int): String? {
        val conn = (URL(urlString).openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            connectTimeout = 8_000
            readTimeout = 8_000
            instanceFollowRedirects = true
            setRequestProperty("Accept", "application/vnd.github+json")
            setRequestProperty("User-Agent", "DexCast-Android/$version")
        }
        return try {
            if (conn.responseCode != HttpURLConnection.HTTP_OK) return null
            conn.inputStream.use { stream ->
                val buf = ByteArray(8 * 1024)
                val out = java.io.ByteArrayOutputStream()
                var total = 0
                while (true) {
                    val n = stream.read(buf)
                    if (n <= 0) break
                    total += n
                    if (total > maxBytes) return null
                    out.write(buf, 0, n)
                }
                out.toString(Charsets.UTF_8.name())
            }
        } finally {
            conn.disconnect()
        }
    }

    private fun downloadFile(urlString: String, dest: File, version: String) {
        val conn = (URL(urlString).openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            connectTimeout = 15_000
            readTimeout = 30_000
            instanceFollowRedirects = true
            setRequestProperty("User-Agent", "DexCast-Android/$version")
        }
        try {
            if (conn.responseCode != HttpURLConnection.HTTP_OK) {
                throw IllegalStateException("Download failed (HTTP ${conn.responseCode}).")
            }
            var total = 0L
            conn.inputStream.use { input ->
                FileOutputStream(dest).use { output ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        total += n
                        if (total > MAX_APK_BYTES) {
                            throw IllegalStateException("Downloaded APK exceeds size limit.")
                        }
                        output.write(buf, 0, n)
                    }
                }
            }
            if (total == 0L) throw IllegalStateException("Downloaded APK was empty.")
        } finally {
            conn.disconnect()
        }
    }
}
