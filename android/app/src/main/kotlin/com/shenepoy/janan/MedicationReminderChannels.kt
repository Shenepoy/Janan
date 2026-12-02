package com.shenepoy.janan

import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.os.Handler
import android.os.Looper
import com.dexterous.flutterlocalnotifications.FlutterLocalNotificationsPlugin
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec

internal fun configureMedicationReminderChannels(
    context: Context,
    engine: FlutterEngine,
    queue: BinaryMessenger.TaskQueue,
) {
    val messenger = engine.dartExecutor.binaryMessenger
    val notifications = engine.plugins.get(FlutterLocalNotificationsPlugin::class.java)
        as? FlutterLocalNotificationsPlugin
    if (notifications != null) {
        val mainHandler = Handler(Looper.getMainLooper())
        MethodChannel(
            messenger,
            "dexterous.com/flutter/local_notifications",
            StandardMethodCodec.INSTANCE,
            queue,
        ).setMethodCallHandler(
            ReminderNotificationHandler(notifications) { action -> mainHandler.post { action() } },
        )
    }

    MethodChannel(
        messenger,
        "com.shenepoy.janan/medication_widget",
        StandardMethodCodec.INSTANCE,
        queue,
    ).setMethodCallHandler { call, result ->
        if (call.method == "update") {
            val summary = call.argument<String>("summary") ?: "[]"
            context.getSharedPreferences("medication_widget", Context.MODE_PRIVATE)
                .edit()
                .putString("summary", summary)
                .apply()
            val manager = AppWidgetManager.getInstance(context)
            val provider = ComponentName(context, MedicationHomeWidgetProvider::class.java)
            MedicationHomeWidgetProvider().onUpdate(context, manager, manager.getAppWidgetIds(provider))
            result.success(null)
        } else {
            result.notImplemented()
        }
    }
}
