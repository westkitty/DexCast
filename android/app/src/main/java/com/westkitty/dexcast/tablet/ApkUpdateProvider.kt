package com.westkitty.dexcast.tablet

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.File
import java.io.FileNotFoundException

/**
 * Serves downloaded update APKs from cacheDir/updates/ to Android's package installer
 * without adding external library dependencies.
 */
class ApkUpdateProvider : ContentProvider() {
    override fun onCreate(): Boolean = true

    override fun getType(uri: Uri): String = APK_MIME

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? {
        val file = resolveSafeApk(uri) ?: return null
        val cols = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val cursor = MatrixCursor(cols, 1)
        val row = arrayOfNulls<Any>(cols.size)
        cols.forEachIndexed { i, col ->
            row[i] = when (col) {
                OpenableColumns.DISPLAY_NAME -> file.name
                OpenableColumns.SIZE -> file.length()
                else -> null
            }
        }
        cursor.addRow(row)
        return cursor
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw SecurityException("Read-only provider")
        val file = resolveSafeApk(uri) ?: throw FileNotFoundException("APK not found: $uri")
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0

    private fun resolveSafeApk(uri: Uri): File? {
        val ctx = context ?: return null
        val name = uri.lastPathSegment ?: return null
        if (name.contains('/') || name.contains("\\") || name.contains("..") || !name.endsWith(".apk")) {
            return null
        }
        val dir = updatesDir(ctx).canonicalFile
        val target = File(dir, name).canonicalFile
        if (target.parentFile != dir || !target.isFile) return null
        return target
    }

    companion object {
        const val APK_MIME = "application/vnd.android.package-archive"

        fun updatesDir(context: Context): File = File(context.cacheDir, "updates").apply { mkdirs() }

        fun uriFor(context: Context, apkFile: File): Uri =
            Uri.Builder()
                .scheme("content")
                .authority("${context.packageName}.updateprovider")
                .appendPath(apkFile.name)
                .build()
    }
}
