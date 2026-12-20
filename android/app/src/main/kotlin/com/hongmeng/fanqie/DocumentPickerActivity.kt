package com.hongmeng.fanqie

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Log
import android.view.WindowManager
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

/**
 * Launches system document/image pickers from a dedicated `standard` Activity so
 * `MainActivity`'s `singleTask` launchMode (required for Android PiP) cannot
 * cause OEM ROMs or DocumentsUI to drop `startActivityForResult` callbacks with
 * premature `RESULT_CANCELED`.
 */
internal object DocumentPickerBridge {
    private const val TAG = "DocumentPicker"
    const val RESULT_LAUNCH_FAILED = Activity.RESULT_FIRST_USER + 1

    data class Request(
        val intents: List<Intent>,
        val chooserTitle: String?,
        val grantFlags: Int,
        val persistable: Boolean,
        val onResult: (Outcome) -> Unit,
    )

    data class Outcome(
        val resultCode: Int,
        val data: Intent?,
        val persistedUris: Set<Uri> = emptySet(),
        private val releaseAction: () -> Unit = {},
    ) {
        private var released = false

        fun release() {
            if (released) return
            released = true
            releaseAction()
        }
    }

    private val nextToken = AtomicInteger(1)
    private val pending = ConcurrentHashMap<Int, Request>()

    private fun postToMain(action: () -> Unit) {
        val onMain = runCatching { Looper.myLooper() == Looper.getMainLooper() }.getOrDefault(true)
        if (onMain) {
            action()
        } else {
            Handler(Looper.getMainLooper()).post(action)
        }
    }

    fun launch(
        activity: Activity,
        intents: List<Intent>,
        chooserTitle: String? = null,
        grantFlags: Int = Intent.FLAG_GRANT_READ_URI_PERMISSION,
        persistable: Boolean = false,
        onResult: (Outcome) -> Unit,
    ): Int {
        val token = nextToken.getAndIncrement()
        pending[token] = Request(
            intents = intents,
            chooserTitle = chooserTitle,
            grantFlags = grantFlags,
            persistable = persistable,
            onResult = onResult,
        )
        val proxy = Intent(activity, DocumentPickerActivity::class.java).apply {
            putExtra(DocumentPickerActivity.EXTRA_TOKEN, token)
        }
        try {
            activity.startActivity(proxy)
        } catch (error: Throwable) {
            pending.remove(token)
            Log.w(TAG, "Failed to launch DocumentPickerActivity: ${error.javaClass.simpleName}")
            throw error
        }
        return token
    }

    fun cancel(token: Int?) {
        if (token == null) return
        pending.remove(token)
    }

    internal fun peek(token: Int): Request? = pending[token]

    internal fun complete(
        token: Int,
        resultCode: Int,
        data: Intent?,
        persistedUris: Set<Uri> = emptySet(),
        releaseAction: () -> Unit = {},
    ) {
        val request = pending.remove(token)
        if (request == null) {
            releaseAction()
            return
        }
        val outcome = Outcome(
            resultCode = resultCode,
            data = data,
            persistedUris = persistedUris,
            releaseAction = { postToMain(releaseAction) },
        )
        try {
            request.onResult(outcome)
        } catch (error: Throwable) {
            outcome.release()
            throw error
        }
    }

    /**
     * Reads a single picked URI across standard `data.data`, `data.clipData`
     * (used by some OEM galleries/file managers even for single picks), and
     * `Intent.EXTRA_STREAM`.
     */
    fun extractSingleUri(data: Intent?): Uri? {
        if (data == null) return null
        data.data?.let { return it }
        val clip = data.clipData
        if (clip != null) {
            for (i in 0 until clip.itemCount) {
                clip.getItemAt(i)?.uri?.let { return it }
            }
        }
        return readExtraStreamUri(data)
    }

    /**
     * Reads one or more picked URIs from `clipData`, `data.data`, and
     * `Intent.EXTRA_STREAM`, preserving order without duplicates.
     */
    fun extractMultipleUris(data: Intent?): List<Uri> {
        if (data == null) return emptyList()
        val seen = LinkedHashSet<Uri>()
        val clip = data.clipData
        if (clip != null) {
            for (i in 0 until clip.itemCount) {
                clip.getItemAt(i)?.uri?.let { seen.add(it) }
            }
        }
        if (seen.isEmpty()) {
            data.data?.let { seen.add(it) }
        }
        if (seen.isEmpty()) {
            readExtraStreamUri(data)?.let { seen.add(it) }
        }
        return seen.toList()
    }

    @Suppress("DEPRECATION")
    private fun readExtraStreamUri(data: Intent): Uri? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            runCatching { data.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java) }.getOrNull()
        } else {
            runCatching { data.getParcelableExtra<Uri>(Intent.EXTRA_STREAM) }.getOrNull()
        }

    fun buildImagePickerIntents(): List<Intent> {
        val imageMimes = arrayOf(
            "image/*",
            "image/jpeg",
            "image/png",
            "image/webp",
            "image/gif",
            "image/bmp",
            "image/heic",
            "image/heif",
        )
        // Prefer ACTION_GET_CONTENT for one-time image import: it lets OEM
        // galleries and file managers handle image selection on customized
        // e-ink ROMs where SAF DocumentsUI rejects or drops `image/*` clicks.
        val getContent = Intent(Intent.ACTION_GET_CONTENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "image/*"
            putExtra(Intent.EXTRA_MIME_TYPES, imageMimes)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        // Fallback to SAF with `*/*` + EXTRA_MIME_TYPES including octet-stream
        // so images whose provider omits or misreports MIME stay selectable.
        val openDocument = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_MIME_TYPES, imageMimes + "application/octet-stream")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val legacyPick = Intent(
            Intent.ACTION_PICK,
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
        ).apply {
            type = "image/*"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        return listOf(getContent, openDocument, legacyPick)
    }

    fun buildFontPickerIntents(): List<Intent> {
        val fontMimes = arrayOf(
            "font/ttf",
            "font/otf",
            "font/collection",
            "application/x-font-ttf",
            "application/x-font-opentype",
            "application/font-sfnt",
            "application/octet-stream",
        )
        val openDocument = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_MIME_TYPES, fontMimes)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val getContent = Intent(Intent.ACTION_GET_CONTENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        return listOf(openDocument, getContent)
    }

    fun buildBookPickerIntents(multiple: Boolean, folder: Boolean): List<Intent> {
        if (folder) {
            return listOf(
                Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                    addFlags(
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or
                            Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                            Intent.FLAG_GRANT_PREFIX_URI_PERMISSION,
                    )
                },
            )
        }
        val bookMimes = arrayOf(
            "text/plain",
            "application/epub+zip",
            "application/pdf",
            "application/x-mobipocket-ebook",
            "application/vnd.amazon.ebook",
            "application/zip",
            "application/octet-stream",
        )
        val openDocument = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_MIME_TYPES, bookMimes)
            if (multiple) putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
            )
        }
        val getContent = Intent(Intent.ACTION_GET_CONTENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            if (multiple) putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        return listOf(openDocument, getContent)
    }

    fun buildBackupPickerIntents(
        saving: Boolean,
        savingZip: Boolean,
        exporting: Boolean,
        requestedName: String?,
    ): List<Intent> {
        if (saving) {
            val zipRegex = Regex("[a-zA-Z0-9_.-]{1,100}\\.zip")
            val jsonRegex = Regex("[a-zA-Z0-9_.-]{1,100}\\.json")
            val name = requestedName
                ?.takeIf { it.matches(if (savingZip) zipRegex else jsonRegex) }
                ?: if (exporting) "fqapp-fanqie-capture.zip" else "fqapp-backup.json"
            val create = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = if (savingZip) "application/zip" else "application/json"
                putExtra(Intent.EXTRA_TITLE, name)
                addFlags(
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                        Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
            }
            return listOf(create)
        }
        val openMimes = arrayOf(
            "application/json",
            "text/json",
            "text/plain",
            "application/zip",
            "application/x-zip-compressed",
            "font/ttf",
            "font/otf",
            "font/sfnt",
            "application/x-font-ttf",
            "application/x-font-otf",
            "application/font-sfnt",
            "application/octet-stream",
        )
        val openDocument = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_MIME_TYPES, openMimes)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val getContent = Intent(Intent.ACTION_GET_CONTENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        return listOf(openDocument, getContent)
    }

    @Suppress("DEPRECATION")
    internal fun countResolvableHandlers(context: Context, intent: Intent): Int = runCatching {
        val pm = context.packageManager
        val list = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.queryIntentActivities(intent, PackageManager.ResolveInfoFlags.of(0L))
        } else {
            pm.queryIntentActivities(intent, 0)
        }
        list.size
    }.getOrDefault(0)
}

class DocumentPickerActivity : Activity() {
    private var token = INVALID_TOKEN
    private var delivered = false
    private var launched = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Stay invisible and never steal taps from MainActivity while finishing I/O.
        window.addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE)
        token = savedInstanceState?.getInt(STATE_TOKEN, INVALID_TOKEN)
            ?: intent.getIntExtra(EXTRA_TOKEN, INVALID_TOKEN)
        launched = savedInstanceState?.getBoolean(STATE_LAUNCHED, false) ?: false

        val request = DocumentPickerBridge.peek(token)
        if (token == INVALID_TOKEN || request == null) {
            delivered = true
            finish()
            return
        }
        if (!launched) {
            launched = true
            launchFirstAvailable(request)
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putInt(STATE_TOKEN, token)
        outState.putBoolean(STATE_LAUNCHED, launched)
    }

    private fun launchFirstAvailable(request: DocumentPickerBridge.Request) {
        val candidates = request.intents
        // First pass: prefer an intent with confirmed resolvable handlers. If
        // multiple handlers exist and a chooser title is requested, wrap it in
        // a chooser so users on e-ink OEM ROMs can pick Gallery or File Manager.
        for (candidate in candidates) {
            val count = DocumentPickerBridge.countResolvableHandlers(this, candidate)
            if (count <= 0) continue
            val target = if (count > 1 && !request.chooserTitle.isNullOrEmpty() &&
                candidate.action == Intent.ACTION_GET_CONTENT
            ) {
                Intent.createChooser(candidate, request.chooserTitle)
            } else {
                candidate
            }
            if (tryLaunch(target)) return
        }
        // Second pass: even if Package Visibility hid handlers, attempt each
        // candidate directly before giving up.
        for (candidate in candidates) {
            if (tryLaunch(candidate)) return
        }
        Log.w(TAG, "No activity available for document picker request token=$token")
        delivered = true
        DocumentPickerBridge.complete(
            token = token,
            resultCode = DocumentPickerBridge.RESULT_LAUNCH_FAILED,
            data = null,
        ) {
            if (!isFinishing) finish()
        }
    }

    @Suppress("DEPRECATION")
    private fun tryLaunch(target: Intent): Boolean = try {
        startActivityForResult(target, PICK_REQUEST)
        true
    } catch (_: ActivityNotFoundException) {
        false
    } catch (error: SecurityException) {
        Log.w(TAG, "Picker intent rejected (${target.action}): ${error.javaClass.simpleName}")
        false
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != PICK_REQUEST || delivered) return
        delivered = true
        val request = DocumentPickerBridge.peek(token)
        val persisted = mutableSetOf<Uri>()
        if (resultCode == RESULT_OK && data != null && request != null) {
            val modeFlags = request.grantFlags and
                (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            val alreadyPersisted = if (request.persistable && modeFlags != 0) {
                runCatching {
                    contentResolver.persistedUriPermissions.map { it.uri }.toSet()
                }.getOrDefault(emptySet())
            } else {
                emptySet()
            }
            val uris = DocumentPickerBridge.extractMultipleUris(data)
            for (uri in uris) {
                if (uri.scheme != "content" || modeFlags == 0) continue
                if (request.persistable) {
                    val took = runCatching {
                        contentResolver.takePersistableUriPermission(uri, modeFlags)
                        true
                    }.getOrDefault(false)
                    if (took && uri !in alreadyPersisted) {
                        persisted.add(uri)
                    }
                }
                runCatching {
                    applicationContext.grantUriPermission(packageName, uri, modeFlags)
                }
            }
            if (uris.isEmpty()) {
                Log.w(TAG, "Picker returned RESULT_OK without URI (action=${data.action})")
            }
        } else if (resultCode != RESULT_OK) {
            Log.d(TAG, "Picker finished with resultCode=$resultCode (token=$token)")
        }
        DocumentPickerBridge.complete(
            token = token,
            resultCode = resultCode,
            data = data,
            persistedUris = persisted,
        ) {
            if (!isFinishing) {
                finish()
                @Suppress("DEPRECATION")
                overridePendingTransition(0, 0)
            }
        }
    }

    override fun onDestroy() {
        if (isFinishing && !delivered && token != INVALID_TOKEN) {
            delivered = true
            DocumentPickerBridge.complete(
                token = token,
                resultCode = RESULT_CANCELED,
                data = null,
            )
        }
        super.onDestroy()
    }

    companion object {
        private const val TAG = "DocumentPickerActivity"
        private const val PICK_REQUEST = 0x4690
        private const val INVALID_TOKEN = -1
        const val EXTRA_TOKEN = "fqapp.document_picker.token"
        private const val STATE_TOKEN = "token"
        private const val STATE_LAUNCHED = "launched"
    }
}
