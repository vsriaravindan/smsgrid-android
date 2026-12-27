package app.smsgrid.smsgrid

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.widget.RemoteViews

/**
 * Home-screen widget for the live one-time code.
 *
 * Flutter writes the soonest-expiring live code to SharedPreferences whenever a
 * sync or arriving SMS changes the set. The widget only reads that snapshot and
 * renders it, so it needs no Flutter engine and no database access of its own.
 * When nothing is live it says so and opens the app on tap.
 */
class OtpWidgetProvider : AppWidgetProvider() {

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        push(context)
    }

    companion object {
        private const val PREFS = "smsgrid_widget"
        private const val KEY_CODE = "code"
        private const val KEY_SENDER = "sender"
        private const val KEY_PURPOSE = "purpose"
        private const val KEY_EXPIRES = "expires_at"

        fun update(
            context: Context,
            code: String,
            sender: String,
            purpose: String,
            expiresAt: Long,
        ) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putString(KEY_CODE, code)
                .putString(KEY_SENDER, sender)
                .putString(KEY_PURPOSE, purpose)
                .putLong(KEY_EXPIRES, expiresAt)
                .apply()
            push(context)
        }

        fun push(context: Context) {
            val manager = AppWidgetManager.getInstance(context) ?: return
            val ids = manager.getAppWidgetIds(
                ComponentName(context, OtpWidgetProvider::class.java)
            )
            if (ids.isEmpty()) return
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val code = prefs.getString(KEY_CODE, "").orEmpty()
            val sender = prefs.getString(KEY_SENDER, "").orEmpty()
            val purpose = prefs.getString(KEY_PURPOSE, "").orEmpty()
            val expiresAt = prefs.getLong(KEY_EXPIRES, 0L)
            val live = code.isNotEmpty() && expiresAt > System.currentTimeMillis()

            val views = RemoteViews(context.packageName, R.layout.sms_widget)
            if (live) {
                views.setTextViewText(R.id.widget_code, code)
                val minutes = ((expiresAt - System.currentTimeMillis()) / 60000.0)
                    .let { if (it < 1) 1 else it.toInt() }
                val who = listOf(sender, purpose).filter { it.isNotBlank() }.joinToString(" · ")
                views.setTextViewText(
                    R.id.widget_meta,
                    if (who.isEmpty()) "Valid for $minutes min" else "$who · ${minutes}m left",
                )
            } else {
                views.setTextViewText(R.id.widget_code, "No active code")
                views.setTextViewText(R.id.widget_meta, "Tap to open SMSGrid")
            }
            val open = PendingIntent.getActivity(
                context,
                0,
                Intent(context, MainActivity::class.java).apply {
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
                },
                PendingIntent.FLAG_UPDATE_CURRENT or
                    if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.M)
                        PendingIntent.FLAG_IMMUTABLE else 0,
            )
            views.setOnClickPendingIntent(R.id.widget_root, open)
            for (id in ids) manager.updateAppWidget(id, views)
        }
    }
}
