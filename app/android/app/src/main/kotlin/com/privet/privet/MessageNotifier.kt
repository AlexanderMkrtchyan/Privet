package com.privet.privet

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.util.Log
import androidx.core.app.NotificationCompat
import com.google.firebase.messaging.RemoteMessage
import java.io.File
import java.util.concurrent.ConcurrentHashMap

/**
 * Chat heads-up notifications.
 *
 * FCM + Flutter often treat a still-alive process (or a paused activity behind
 * the lock screen) as "foreground" and skip the OS banner. [showIfUiHidden]
 * posts whenever [MainActivity] is not started — minimized, another app, or
 * lock screen over Privet.
 *
 * Channel sound: HyperOS rejects `android.resource://` and cannot play
 * app-private `file://` tones (falls back to the phone default). We publish
 * the ogg into MediaStore Notifications and point the channel at that
 * `content://media/…` URI. Channel id is versioned because HyperOS restores
 * sound/attrs when the same id is deleted + recreated.
 */
object MessageNotifier {
    // v3: MediaStore content URI (v2's private file:// played as phone default).
    const val CHANNEL_ID = "privet_messages_v3"
    private val LEGACY_CHANNEL_IDS = arrayOf("privet_messages", "privet_messages_v2")
    private const val PREFS = "privet_message_channel"
    private const val KEY_BUMPED = "bumped_high_v1"
    private const val KEY_SOUND_ID = "channel_sound_id"
    private const val FLUTTER_PREFS = "FlutterSharedPreferences"
    private const val FLUTTER_SOUND_KEY = "flutter.privet_message_sound_id"
    private const val DEFAULT_SOUND_ID = "classic"
    private val shownIds = ConcurrentHashMap.newKeySet<String>()

    private val knownSoundIds = setOf(
        "classic",
        "soft_rise",
        "glass_ping",
        "marimba",
        "crystal",
        "soft_drop",
        "warm_knock",
        "beep",
        "chirp",
        "crystal_phone",
        "fade_in",
        "frog",
        "harp",
        "moment",
        "wind_chime",
    )

    fun resolveSoundId(context: Context): String {
        val raw = context
            .getSharedPreferences(FLUTTER_PREFS, Context.MODE_PRIVATE)
            .getString(FLUTTER_SOUND_KEY, null)
            ?.trim()
            .orEmpty()
        return if (raw.isNotEmpty() && knownSoundIds.contains(raw)) raw else DEFAULT_SOUND_ID
    }

    fun messageSoundUri(context: Context, soundId: String = resolveSoundId(context)): Uri {
        val id = if (knownSoundIds.contains(soundId)) soundId else DEFAULT_SOUND_ID
        return mediaStoreToneUri(context, id)
            ?: run {
                val file = ensureToneFile(context, id)
                if (file != null) Uri.fromFile(file) else resourceSoundUri(context, id)
            }
    }

    private fun resourceSoundUri(context: Context, soundId: String): Uri {
        val resId = rawResId(context, soundId)
        return Uri.parse("android.resource://${context.packageName}/$resId")
    }

    private fun rawResId(context: Context, soundId: String): Int {
        val name = "msg_${if (knownSoundIds.contains(soundId)) soundId else DEFAULT_SOUND_ID}"
        val id = context.resources.getIdentifier(name, "raw", context.packageName)
        if (id != 0) return id
        return context.resources.getIdentifier("msg_classic", "raw", context.packageName)
    }

    private fun ensureToneFile(context: Context, soundId: String): File? {
        val resId = rawResId(context, soundId)
        if (resId == 0) return null
        val dir = context.getExternalFilesDir(Environment.DIRECTORY_NOTIFICATIONS)
            ?: context.getExternalFilesDir(null)
            ?: context.filesDir
        val out = File(dir, "msg_$soundId.ogg")
        val expected = try {
            context.resources.openRawResourceFd(resId).use { it.declaredLength }
        } catch (_: Exception) {
            -1L
        }
        if (out.isFile && out.length() > 0L && (expected < 0L || out.length() == expected)) {
            return out
        }
        return try {
            out.parentFile?.mkdirs()
            context.resources.openRawResource(resId).use { input ->
                out.outputStream().use { input.copyTo(it) }
            }
            out.takeIf { it.isFile && it.length() > 0L }
        } catch (e: Exception) {
            Log.w("PrivetMsg", "tone file copy failed for $soundId: $e")
            null
        }
    }

    /**
     * Publish the tone into MediaStore so NotificationManager (system UID)
     * can play it. App-private file:// URIs are set on the channel but HyperOS
     * falls back to the phone default when actually playing.
     */
    private fun mediaStoreToneUri(context: Context, soundId: String): Uri? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        val resId = rawResId(context, soundId)
        if (resId == 0) return null
        val displayName = "privet_msg_$soundId.ogg"
        val resolver = context.contentResolver
        val collection = MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        try {
            resolver.query(
                collection,
                arrayOf(MediaStore.Audio.Media._ID),
                "${MediaStore.Audio.Media.DISPLAY_NAME}=?",
                arrayOf(displayName),
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val id = cursor.getLong(0)
                    return Uri.withAppendedPath(collection, id.toString())
                }
            }
        } catch (e: Exception) {
            Log.w("PrivetMsg", "mediaStore query failed: $e")
        }

        val values = ContentValues().apply {
            put(MediaStore.Audio.Media.DISPLAY_NAME, displayName)
            put(MediaStore.Audio.Media.MIME_TYPE, "audio/ogg")
            put(MediaStore.Audio.Media.IS_NOTIFICATION, 1)
            put(MediaStore.Audio.Media.IS_PENDING, 1)
            put(
                MediaStore.Audio.Media.RELATIVE_PATH,
                "${Environment.DIRECTORY_NOTIFICATIONS}/Privet",
            )
        }
        return try {
            val uri = resolver.insert(collection, values) ?: return null
            resolver.openOutputStream(uri)?.use { out ->
                context.resources.openRawResource(resId).use { it.copyTo(out) }
            } ?: run {
                resolver.delete(uri, null, null)
                return null
            }
            values.clear()
            values.put(MediaStore.Audio.Media.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
            Log.i("PrivetMsg", "mediaStore tone $soundId → $uri")
            uri
        } catch (e: Exception) {
            Log.w("PrivetMsg", "mediaStore insert failed for $soundId: $e")
            null
        }
    }

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val wantSound = resolveSoundId(context)
        val wantUri = messageSoundUri(context, wantSound)
        for (legacy in LEGACY_CHANNEL_IDS) {
            if (nm.getNotificationChannel(legacy) != null) {
                nm.deleteNotificationChannel(legacy)
            }
        }
        val existing = nm.getNotificationChannel(CHANNEL_ID)
        val needsImportanceBump = existing != null &&
            existing.importance < NotificationManager.IMPORTANCE_HIGH &&
            !prefs.getBoolean(KEY_BUMPED, false)
        val appliedSound = prefs.getString(KEY_SOUND_ID, null)
        val liveUri = existing?.sound
        val soundUriMismatch = existing != null && !isPrivetToneUri(liveUri, wantUri)
        val needsSoundBump =
            existing != null && (appliedSound != wantSound || soundUriMismatch)
        if (needsImportanceBump || needsSoundBump) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                for (active in nm.activeNotifications) {
                    if (active.notification.channelId == CHANNEL_ID) {
                        nm.cancel(active.tag, active.id)
                    }
                }
            }
            nm.deleteNotificationChannel(CHANNEL_ID)
            Log.i(
                "PrivetMsg",
                "recreate $CHANNEL_ID sound=$wantSound live=$liveUri want=$wantUri",
            )
        }
        if (nm.getNotificationChannel(CHANNEL_ID) == null) {
            val attrs = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Messages",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "New chat messages"
                enableVibration(true)
                setShowBadge(true)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                setSound(wantUri, attrs)
            }
            nm.createNotificationChannel(channel)
            val created = nm.getNotificationChannel(CHANNEL_ID)?.sound
            if (!isPrivetToneUri(created, wantUri)) {
                Log.w(
                    "PrivetMsg",
                    "channel sound did not stick (got=$created want=$wantUri)",
                )
            } else {
                Log.i("PrivetMsg", "channel $CHANNEL_ID sound ok: $created")
            }
        }
        prefs.edit()
            .putBoolean(KEY_BUMPED, true)
            .putString(KEY_SOUND_ID, wantSound)
            .apply()
    }

    private fun isPrivetToneUri(live: Uri?, want: Uri): Boolean {
        if (live == null) return false
        val liveStr = live.toString()
        if (liveStr == want.toString()) return true
        if (liveStr.contains("settings/system/notification_sound")) return false
        val systemNotif = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
        if (live == systemNotif) return false
        // MediaStore content://media/…/audio/media/<id>
        if (live.scheme == "content" && liveStr.contains("audio/media")) return true
        if (live.scheme == "file" && liveStr.contains("/msg_") && liveStr.endsWith(".ogg")) {
            return true
        }
        val pkg = want.host ?: want.authority
        if (pkg != null && liveStr.startsWith("android.resource://$pkg")) return true
        return false
    }

    /**
     * Post a heads-up whenever Privet's activity is not visible. Covers
     * minimized, another app on top, and lock-screen-over-open-app — the
     * cases where FCM/Flutter swallow the OS banner.
     */
    fun showIfSwallowed(context: Context, message: RemoteMessage) {
        showIfUiHidden(context, message)
    }

    fun showIfUiHidden(context: Context, message: RemoteMessage) {
        val data = message.data
        if (data["type"] == "call.incoming") return
        if (MainActivity.isInForeground) return
        val key = message.messageId
            ?: data["messageId"]?.takeIf { it.isNotEmpty() }
            ?: "${data["conversationId"]}:${message.sentTime}"
        if (key.isEmpty() || key == ":0") return
        if (!shownIds.add(key)) return
        if (shownIds.size > 64) shownIds.clear()
        show(context, message)
    }

    private fun show(context: Context, message: RemoteMessage) {
        ensureChannel(context)
        val data = message.data
        val title = message.notification?.title
            ?: data["title"]?.takeIf { it.isNotEmpty() }
            ?: "Privet"
        val body = message.notification?.body
            ?: data["body"]?.takeIf { it.isNotEmpty() }
            ?: "New message"
        val conversationId = data["conversationId"] ?: ""
        val tag = if (conversationId.isNotEmpty()) "chat:$conversationId" else "chat:privet"
        val id = tag.hashCode() and 0x7fffffff
        val payload = encodePayload(data)

        val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)
            ?: Intent(context, MainActivity::class.java)
        launch.action = "SELECT_NOTIFICATION"
        launch.putExtra("notificationId", id)
        launch.putExtra("notificationTag", tag)
        launch.putExtra("payload", payload)
        launch.addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_REORDER_TO_FRONT,
        )
        val content = PendingIntent.getActivity(
            context,
            id,
            launch,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_privet)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setAutoCancel(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(content)

        try {
            builder.setLargeIcon(
                BitmapFactory.decodeResource(context.resources, R.drawable.ic_privet_logo),
            )
        } catch (_: Exception) {
        }

        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (conversationId.isNotEmpty() && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            for (active in nm.activeNotifications) {
                if (active.tag == conversationId) nm.cancel(active.tag, active.id)
            }
        }
        nm.notify(tag, id, builder.build())
    }

    private fun encodePayload(data: Map<String, String>): String {
        val parts = ArrayList<String>()
        fun add(key: String) {
            val value = data[key] ?: return
            if (value.isEmpty() || value.contains('|') || value.contains('=')) return
            parts.add("$key=$value")
        }
        val type = data["type"]?.takeIf { it.isNotEmpty() } ?: "message"
        parts.add("type=$type")
        add("conversationId")
        add("messageId")
        add("taskId")
        return parts.joinToString("|")
    }
}
