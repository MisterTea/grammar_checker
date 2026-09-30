package com.mistertea.grammarchecker

import android.app.Activity
import android.os.Bundle
import android.widget.EditText
import android.widget.LinearLayout

/** Two plain text fields for the overlay system tests. */
class OverlayFixtureActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // CI emulators boot to the lock screen.
        setShowWhenLocked(true)
        setTurnScreenOn(true)
        val layout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            // Below the overlay bubble, which sits near the top, but still on
            // screen on small displays.
            setPadding(32, (resources.displayMetrics.heightPixels * 0.3).toInt(), 32, 32)
        }
        for (hint in listOf(FIRST_HINT, SECOND_HINT)) {
            layout.addView(EditText(this).apply { this.hint = hint })
        }
        setContentView(layout)
    }

    companion object {
        const val FIRST_HINT = "First field"
        const val SECOND_HINT = "Second field"
    }
}
