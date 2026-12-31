package com.connective.app

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.widget.RemoteViews

class ConnectionWidget : AppWidgetProvider() {
    companion object {
        @Volatile var connected = false
            private set
        private var server = ""
        fun refresh(context: Context, active: Boolean, name: String = "") {
            connected = active
            server = if (active) name else ""
            val manager = AppWidgetManager.getInstance(context)
            val ids = manager.getAppWidgetIds(ComponentName(context, ConnectionWidget::class.java))
            ConnectionWidget().onUpdate(context, manager, ids)
            TileService.requestListeningState(context, ComponentName(context, ConnectiveTile::class.java))
        }
    }
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        val views = RemoteViews(context.packageName, R.layout.connection_widget)
        views.setTextViewText(R.id.widget_status, if (connected) "Connective · Connected" else "Connective · Offline")
        views.setTextViewText(R.id.widget_server, server.ifEmpty { if (connected) "Open Connective" else "Tap to connect" })
        views.setOnClickPendingIntent(R.id.widget_body, PendingIntent.getActivity(context, 0,
            Intent().setClassName(context, "${context.packageName}.WidgetLaunch"), PendingIntent.FLAG_IMMUTABLE))
        manager.updateAppWidget(ids, views)
    }
}

class ConnectiveTile : TileService() {
    override fun onStartListening() {
        super.onStartListening()
        qsTile?.apply {
            state = if (ConnectionWidget.connected) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
            updateTile()
        }
    }
    @Suppress("DEPRECATION")
    override fun onClick() {
        super.onClick()
        unlockAndRun {
            val mode = MobilePolicy.prefs(this).getString("tile", "toggle")
            if (mode == "toggle" && ConnectionWidget.connected && ConnectiveVpnService.instance != null) {
                startService(Intent(this, ConnectiveVpnService::class.java).setAction(ConnectiveVpnService.ACTION_STOP))
            } else {
                MainActivity.connectFromTile = mode == "toggle"
                val open = Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                if (mode == "servers") open.action = "com.connective.app.SERVERS"
                if (mode == "open") open.action = "com.connective.app.OPEN"
                if (Build.VERSION.SDK_INT >= 34) startActivityAndCollapse(PendingIntent.getActivity(this, 1, open, PendingIntent.FLAG_IMMUTABLE))
                else startActivityAndCollapse(open)
            }
        }
    }
}
