package com.powergray.powergray

import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.SharedPreferences
import android.graphics.Color
import android.widget.RemoteViews
import es.antonborri.home_widget.HomeWidgetLaunchIntent
import es.antonborri.home_widget.HomeWidgetProvider

/** Home-screen widget: battery %, solar, load, battery power, grid. Data comes from the Flutter side. */
class PowerWidget : HomeWidgetProvider() {
    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
        widgetData: SharedPreferences,
    ) {
        fun str(k: String, d: String = "--") = widgetData.getString(k, null) ?: d
        fun color(k: String) = try { Color.parseColor(str(k, "#9AA4B2")) } catch (e: Exception) { Color.WHITE }

        for (id in appWidgetIds) {
            val v = RemoteViews(context.packageName, R.layout.power_widget).apply {
                setTextViewText(R.id.soc, str("soc"))
                setTextColor(R.id.soc, color("socColor"))
                setTextViewText(R.id.pv, str("pv"))
                setTextViewText(R.id.load, str("load"))
                setTextViewText(R.id.batt, str("batt"))
                setTextViewText(R.id.grid, str("grid", "Grid ?"))
                setTextColor(R.id.grid, color("gridColor"))
                setTextViewText(R.id.mode, str("mode", "Open the app once to start"))
                setTextViewText(R.id.updated, str("updated", ""))
                setOnClickPendingIntent(
                    R.id.root,
                    HomeWidgetLaunchIntent.getActivity(context, MainActivity::class.java),
                )
            }
            appWidgetManager.updateAppWidget(id, v)
        }
    }
}
