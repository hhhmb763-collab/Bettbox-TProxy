package com.appshub.bettbox.receivers

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log
import com.appshub.bettbox.ColdStart
import com.appshub.bettbox.rootproxy.RootProxyManager

class BootReceiver : BroadcastReceiver() {
    companion object {
        private const val TAG = "BootReceiver"
        private const val PREFS_NAME = "FlutterSharedPreferences"
        private const val AUTO_LAUNCH_KEY = "flutter.autoLaunch"
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED) return

        Log.d(TAG, "Device boot completed, checking autoLaunch setting")

        runCatching {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val autoLaunch = prefs.getBoolean(AUTO_LAUNCH_KEY, false)

            if (RootProxyManager.isTransparentModeEnabled()) {
                // Transparent proxy autostart is handled by
                // /data/adb/service.d/bettbox.sh; starting the VPN cold
                // path too would double-start the proxy.
                Log.d(TAG, "Transparent proxy mode, skipping VPN boot path")
                return@runCatching
            }

            if (autoLaunch) {
                Log.d(TAG, "AutoLaunch enabled, triggering silent background boot")
                val pending = goAsync()
                ColdStart.boot(pending::finish)
            } else {
                Log.d(TAG, "AutoLaunch disabled, skipping background boot")
            }
        }.onFailure { Log.e(TAG, "Error in BootReceiver", it) }
    }
}
