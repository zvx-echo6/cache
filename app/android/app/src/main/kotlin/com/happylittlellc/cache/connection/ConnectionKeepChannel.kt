package com.happylittlellc.cache.connection

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** The app's `co.cache/connection_keep` channel: `start` and `stop` for [ConnectionKeepService]. */
object ConnectionKeepChannel {
    const val CHANNEL = "co.cache/connection_keep"

    fun attach(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> result.success(ConnectionKeepService.start(app))
                "stop" -> {
                    ConnectionKeepService.stop(app)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }
}
