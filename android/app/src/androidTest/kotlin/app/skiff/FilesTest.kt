package app.skiff

import android.content.ContentProvider
import android.content.ContentResolver
import android.content.ContentValues
import android.content.pm.ProviderInfo
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File

/** An app that lists every size as 0, and its columns in an order of its own. */
class OddFiles : ContentProvider() {
    override fun onCreate() = true
    override fun query(uri: Uri, columns: Array<out String>?, filter: String?, values: Array<out String>?, order: String?) =
        MatrixCursor(arrayOf("_id", OpenableColumns.SIZE, OpenableColumns.DISPLAY_NAME)).apply { addRow(arrayOf(7L, 0L, "Report.pdf")) }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        val bytes = ByteArray(40_000)
        if (uri.lastPathSegment == "saved") return ParcelFileDescriptor.open(File(context!!.cacheDir, "odd").apply { writeBytes(bytes) }, ParcelFileDescriptor.MODE_READ_ONLY)
        return openPipeHelper(uri, "application/pdf", null, bytes) { out, _, _, _, all -> ParcelFileDescriptor.AutoCloseOutputStream(out).use { it.write(all) } }
    }

    override fun getType(uri: Uri) = "application/pdf"
    override fun insert(uri: Uri, values: ContentValues?) = null
    override fun delete(uri: Uri, filter: String?, values: Array<out String>?) = 0
    override fun update(uri: Uri, new: ContentValues?, filter: String?, values: Array<out String>?) = 0
}

@RunWith(AndroidJUnit4::class)
class FilesTest {
    private val files = OddFiles().apply { attachInfo(InstrumentationRegistry.getInstrumentation().targetContext, ProviderInfo().apply { authority = "odd" }) }
    private fun describe(kind: String) = FileSender({ _, _ -> true }, { 0 }).describe(ContentResolver.wrap(files), Uri.parse("content://odd/$kind"))

    @Test fun aSavedFileTellsItsOwnSize() = assertEquals("Report.pdf" to 40_000L, describe("saved"))
    @Test fun aStreamIsCounted() = assertEquals("Report.pdf" to 40_000L, describe("stream"))
}
