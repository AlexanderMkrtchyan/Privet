package com.privet.privet

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import com.google.firebase.messaging.RemoteMessage

/**
 * Same C2DM broadcast Flutter's messaging plugin listens to. While the
 * process is alive, FCM/Flutter often skip the OS banner — post ours when
 * the activity is not visible (minimized, other app, lock screen).
 */
class MessagePushReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        MessageNotifier.ensureChannel(context)
        val extras = intent.extras ?: return
        val message = try {
            RemoteMessage(extras)
        } catch (_: Exception) {
            return
        }
        MessageNotifier.showIfUiHidden(context, message)
    }
}
