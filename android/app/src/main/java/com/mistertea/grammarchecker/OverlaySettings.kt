package com.mistertea.grammarchecker

import android.content.Context
import android.content.SharedPreferences

/**
 * The overlay's debug flag. Off, the overlay only shows a badge when there are
 * suggestions; on, it also shows each check's status and one suggestion at a time.
 */
object OverlaySettings {
    private const val PREFERENCES = "overlay"
    const val DEBUG_KEY = "debug"

    fun preferences(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)

    fun isDebug(context: Context): Boolean = preferences(context).getBoolean(DEBUG_KEY, false)

    fun setDebug(context: Context, enabled: Boolean) {
        preferences(context).edit().putBoolean(DEBUG_KEY, enabled).apply()
    }
}
