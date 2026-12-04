package com.example.signage_stb_app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.PowerManager
import android.util.Log

/**
 * BroadcastReceiver triggered when the Android STB / TV boots up
 * after being powered off or rebooted.
 *
 * Automatically launches MainActivity so the digital signage
 * resumes playback without requiring manual interaction.
 */
class BootReceiver : BroadcastReceiver() {

    companion object {
        private const val TAG = "SignageBootReceiver"
        const val NOTIFICATION_ID = 1001
        const val CHANNEL_ID = "signage_boot_autostart_channel"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action
        Log.i(TAG, "Boot broadcast received with action: $action")

        val validBootActions = setOf(
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_LOCKED_BOOT_COMPLETED,
            Intent.ACTION_REBOOT,
            "android.intent.action.QUICKBOOT_POWERON",
            "com.htc.intent.action.QUICKBOOT_POWERON"
        )

        if (action in validBootActions) {
            Log.i(TAG, "Initiating auto-restart of Digital Signage...")

            // Temporarily acquire a WakeLock to keep CPU awake while activity starts
            try {
                val powerManager = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
                val wakeLock = powerManager?.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    "SignageApp:BootWakeLock"
                )
                wakeLock?.acquire(10000) // 10 seconds max, safely auto-releases
            } catch (e: Exception) {
                Log.w(TAG, "Could not acquire WakeLock: ${e.message}")
            }

            // Create the launch Intent targeting MainActivity
            val launchIntent = context.packageManager.getLaunchIntentForPackage(context.packageName)
                ?: Intent(context, MainActivity::class.java)

            launchIntent.apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP)
                addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
                putExtra("auto_started_on_boot", true)
            }

            // 1. Direct Activity Launch:
            // Standard approach that works on Android TV, STB ROMs, and Android 9 and below
            try {
                context.startActivity(launchIntent)
                Log.i(TAG, "Signage MainActivity launched successfully via startActivity")
            } catch (e: Exception) {
                Log.e(TAG, "Direct startActivity encountered exception: ${e.message}", e)
            }

            // 2. Full-Screen Intent Fallback for Android 10+ (API 29+):
            // On devices enforcing Background Activity Launch (BAL) restrictions,
            // a high-priority full-screen intent immediately displays the activity on screen.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                try {
                    val notificationManager =
                        context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager

                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && notificationManager != null) {
                        val channel = NotificationChannel(
                            CHANNEL_ID,
                            "Digital Signage Auto-Start",
                            NotificationManager.IMPORTANCE_HIGH
                        ).apply {
                            description = "Automatically launches Digital Signage upon device power-on"
                            setSound(null, null)
                            enableVibration(false)
                        }
                        notificationManager.createNotificationChannel(channel)
                    }

                    val pendingIntentFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                    } else {
                        PendingIntent.FLAG_UPDATE_CURRENT
                    }

                    val pendingIntent = PendingIntent.getActivity(
                        context,
                        0,
                        launchIntent,
                        pendingIntentFlags
                    )

                    val notificationBuilder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        Notification.Builder(context, CHANNEL_ID)
                    } else {
                        @Suppress("DEPRECATION")
                        Notification.Builder(context)
                    }

                    val appIcon = context.applicationInfo.icon.let {
                        if (it != 0) it else android.R.drawable.ic_media_play
                    }

                    val notification = notificationBuilder
                        .setSmallIcon(appIcon)
                        .setContentTitle("Digital Signage")
                        .setContentText("Auto-starting signage playback...")
                        .setFullScreenIntent(pendingIntent, true)
                        .setAutoCancel(true)
                        .build()

                    notificationManager?.notify(NOTIFICATION_ID, notification)
                    Log.i(TAG, "Full-screen launch notification posted successfully")
                } catch (e: Exception) {
                    Log.e(TAG, "Failed to post full-screen notification fallback: ${e.message}", e)
                }
            }
        }
    }
}
