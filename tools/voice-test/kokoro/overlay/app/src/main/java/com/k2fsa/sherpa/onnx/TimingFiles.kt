package com.k2fsa.sherpa.onnx

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.os.Binder
import android.os.ParcelFileDescriptor
import java.io.File
import java.io.FileNotFoundException

internal val sessionIdPattern = Regex("[a-z0-9][a-z0-9-]{0,95}")
private val resultName = Regex("${sessionIdPattern.pattern}\\.(csv|log)")
private val modelFiles = setOf(
    "kokoro/model.onnx", "kokoro/model.int8.onnx", "kokoro/voices.bin",
    "kokoro/tokens.txt", "kokoro/lexicon.txt", "joe/model.onnx", "joe/tokens.txt",
    "kokoro-v1/model.onnx", "kokoro-v1/model.int8.onnx", "kokoro-v1/voices.bin",
    "kokoro-v1/tokens.txt", "kokoro-v1/lexicon.txt",
    "fixtures.json",
)

internal fun Context.timingRoot(): File =
    checkNotNull(getExternalFilesDir(null)) { "External app storage is unavailable" }

/**
 * Serves only harness files to adb shell. adbd cannot directly access secondary
 * users' emulated storage; this provider opens the file under the app's user.
 */
class TimingFiles : ContentProvider() {
    override fun onCreate() = true

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        check(Binder.getCallingUid() == 2000) { "adb shell is required" }
        val parts = uri.pathSegments
        val relative = parts.drop(1).joinToString("/")
        val writing = parts.firstOrNull() == "models" && relative in modelFiles && mode == "w"
        val reading = mode == "r" && (
            parts.firstOrNull() == "models" && relative in modelFiles ||
                parts.firstOrNull() == "results" && resultName.matches(relative)
            )
        if (!writing && !reading) throw FileNotFoundException(uri.toString())

        val identity = Binder.clearCallingIdentity()
        try {
            val file = File(requireNotNull(context).timingRoot(), parts.joinToString("/"))
            if (writing) {
                file.parentFile?.mkdirs()
                return ParcelFileDescriptor.open(
                    file,
                    ParcelFileDescriptor.MODE_WRITE_ONLY or ParcelFileDescriptor.MODE_CREATE or
                        ParcelFileDescriptor.MODE_TRUNCATE,
                )
            }
            return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
        } finally {
            Binder.restoreCallingIdentity(identity)
        }
    }

    override fun getType(uri: Uri): String = "application/octet-stream"
    override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
                       selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri = throw UnsupportedOperationException()
    override fun update(uri: Uri, values: ContentValues?, selection: String?,
                        selectionArgs: Array<out String>?): Int = throw UnsupportedOperationException()
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException()
}
