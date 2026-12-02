package com.shenepoy.janan

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/** Replans medication alarms using the same Dart code as the foreground app. */
class MedicationReminderRefreshJob : JobService() {
    private var engine: FlutterEngine? = null
    private var activeJob: JobParameters? = null
    private val main = Handler(Looper.getMainLooper())

    override fun onStartJob(params: JobParameters): Boolean {
        activeJob = params
        main.post {
            if (activeJob === params) startReminders(params)
        }
        return true
    }

    private fun startReminders(params: JobParameters) {
        try {
            val worker = FlutterEngine(applicationContext)
            engine = worker
            val messenger = worker.dartExecutor.binaryMessenger
            configureMedicationReminderChannels(
                applicationContext, worker, messenger.makeBackgroundTaskQueue(),
            )
            MethodChannel(messenger, "com.shenepoy.janan/medication_reminder_job")
                .setMethodCallHandler { call, result ->
                    if (call.method != "finished") {
                        result.notImplemented()
                    } else {
                        result.success(null)
                        val success = call.arguments == true
                        main.post { finish(params, retry = !success) }
                    }
                }
            val bundle = FlutterInjector.instance().flutterLoader().findAppBundlePath()
            worker.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(
                    bundle,
                    "package:blood_pressure_app/features/medications/medication_reminder_background.dart",
                    "runMedicationReminderRefresh",
                ),
            )
        } catch (error: RuntimeException) {
            Log.e(TAG, "Unable to start medication reminder refresh", error)
            finish(params, retry = true)
        }
    }

    private fun finish(params: JobParameters, retry: Boolean) {
        if (activeJob !== params) return
        stopWorker()
        jobFinished(params, retry)
    }

    override fun onStopJob(params: JobParameters): Boolean {
        if (activeJob?.jobId == params.jobId) stopWorker()
        return true
    }

    override fun onDestroy() {
        stopWorker()
        super.onDestroy()
    }

    private fun stopWorker() {
        activeJob = null
        engine?.destroy()
        engine = null
    }

    companion object {
        private const val TAG = "MedicationReminderJob"
        private const val JOB_ID = 4102

        fun schedule(context: Context) {
            val scheduler = context.getSystemService(JobScheduler::class.java)
            val service = ComponentName(context, MedicationReminderRefreshJob::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                scheduler.schedule(JobInfo.Builder(JOB_ID, service).setExpedited(true).build()) ==
                    JobScheduler.RESULT_SUCCESS
            ) return
            val job = JobInfo.Builder(JOB_ID, service).setOverrideDeadline(0).build()
            if (scheduler.schedule(job) != JobScheduler.RESULT_SUCCESS) {
                Log.w(TAG, "Unable to enqueue medication reminder refresh")
            }
        }
    }
}
