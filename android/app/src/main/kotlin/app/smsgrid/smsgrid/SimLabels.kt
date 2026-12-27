package app.smsgrid.smsgrid

import android.content.Context

/**
 * Human labels for SIM subscription ids: "SIM 1", "SIM 2".
 *
 * Android's subscription ids are opaque integers assigned in no guaranteed order.
 * The first id seen on this phone becomes SIM 1, the second SIM 2, and the
 * mapping is persisted so labels never swap after a reboot.
 */
object SimLabels {
    private const val PREFS = "smsgrid_sim_labels"

    @Synchronized
    fun labelFor(context: Context, subscriptionId: Int): String? {
        if (subscriptionId < 0) return null
        val prefs = context.applicationContext
            .getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val key = "sim_$subscriptionId"
        prefs.getString(key, null)?.let { return it }
        val count = prefs.all.keys.count { it.startsWith("sim_") }
        val label = "SIM ${count + 1}"
        prefs.edit().putString(key, label).apply()
        return label
    }
}
