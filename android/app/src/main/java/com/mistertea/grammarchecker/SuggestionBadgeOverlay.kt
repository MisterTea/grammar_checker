package com.mistertea.grammarchecker

import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.text.style.StrikethroughSpan
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView

/** [piece]'s preview: removed text struck through in red, added text in green. */
fun renderPiece(piece: DiffPiece): CharSequence {
    val builder = SpannableStringBuilder()
    if (piece.leftTrimmed) builder.append("…")
    for (op in piece.previewOps) {
        val start = builder.length
        builder.append(op.text)
        val end = builder.length
        when (op.type) {
            '-' -> {
                builder.setSpan(StrikethroughSpan(), start, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                builder.setSpan(ForegroundColorSpan(REMOVED_COLOR), start, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            }
            '+' -> builder.setSpan(ForegroundColorSpan(ADDED_COLOR), start, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        }
    }
    if (piece.rightTrimmed) builder.append("…")
    return builder
}

private val REMOVED_COLOR = Color.parseColor("#B00020")
private val ADDED_COLOR = Color.parseColor("#0B8043")

/**
 * The overlay without the debug flag: a small "!" badge by the focused field
 * while it has suggestions, which opens a list where each one can be applied
 * or dismissed, and closes back to the badge.
 */
class SuggestionBadgeOverlay(
    private val context: Context,
    private val windowManager: WindowManager,
    private val onApply: (DiffPiece) -> Unit,
    private val onSkip: (DiffPiece) -> Unit
) {
    private val density = context.resources.displayMetrics.density
    private fun dp(value: Int): Int = (value * density).toInt()

    private val countView = TextView(context).apply {
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 10f)
        setTypeface(typeface, Typeface.BOLD)
        setTextColor(BADGE_COLOR)
        gravity = Gravity.CENTER
        minWidth = dp(16)
        setPadding(dp(3), 0, dp(3), 0)
        background = rounded(Color.WHITE, dp(8).toFloat(), stroke = BADGE_COLOR)
    }

    private val badge = FrameLayout(context).apply {
        contentDescription = SHOW_SUGGESTIONS
        isClickable = true
        setOnClickListener { expanded = true; refresh() }
        addView(
            TextView(context).apply {
                text = "!"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f)
                setTypeface(typeface, Typeface.BOLD)
                setTextColor(Color.WHITE)
                gravity = Gravity.CENTER
                background = GradientDrawable().apply {
                    shape = GradientDrawable.OVAL
                    setColor(BADGE_COLOR)
                }
            },
            // Room above and to the right for the count.
            FrameLayout.LayoutParams(dp(BADGE_DP), dp(BADGE_DP), Gravity.BOTTOM or Gravity.START)
                .apply { topMargin = dp(8); marginEnd = dp(8) }
        )
        addView(
            countView,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, dp(16), Gravity.TOP or Gravity.END
            )
        )
    }

    private val title = TextView(context).apply {
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
        setTypeface(typeface, Typeface.BOLD)
        setTextColor(TEXT_COLOR)
    }

    private val rows = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }

    private val panel = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        background = rounded(Color.WHITE, dp(16).toFloat(), stroke = BORDER_COLOR)
        setPadding(dp(16), dp(12), dp(8), dp(8))
        addView(
            LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                addView(title, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
                addView(iconButton("Close", CLOSE_SUGGESTIONS, TEXT_COLOR, CHIP_COLOR) {
                    expanded = false
                    refresh()
                })
            }
        )
        addView(
            ScrollView(context).apply { addView(rows) },
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        )
    }

    private val badgeParams = overlayParams()
    private val panelParams = overlayParams()
    private var badgeShown = false
    private var panelShown = false

    private var pieces: List<DiffPiece> = emptyList()
    private var anchor = Rect()
    private var screen = Rect()
    var expanded = false
        private set

    /** Shows [pieces] for the field at [field] on a [display]-sized screen, or hides with none. */
    fun show(pieces: List<DiffPiece>, field: Rect, display: Rect) {
        this.pieces = pieces
        anchor = Rect(field)
        screen = Rect(display)
        if (pieces.isEmpty()) expanded = false
        refresh()
    }

    fun hide() = show(emptyList(), anchor, screen)

    /** Follows the field when it moves, such as when the keyboard opens. */
    fun move(field: Rect) {
        if (field == anchor) return
        anchor = Rect(field)
        refresh()
    }

    fun remove() {
        if (badgeShown) windowManager.removeView(badge)
        if (panelShown) windowManager.removeView(panel)
        badgeShown = false
        panelShown = false
    }

    private fun refresh() {
        val visible = pieces.isNotEmpty()
        setShown(badge, badgeParams, visible && !expanded, badgeShown) { badgeShown = it }
        setShown(panel, panelParams, visible && expanded, panelShown) { panelShown = it }
        if (visible && !expanded) {
            countView.text = pieces.size.toString()
            countView.visibility = if (pieces.size > 1) View.VISIBLE else View.GONE
            badge.contentDescription = "$SHOW_SUGGESTIONS (${pieces.size})"
            placeBadge()
        }
        if (visible && expanded) {
            title.text = if (pieces.size == 1) "1 suggestion" else "${pieces.size} suggestions"
            rows.removeAllViews()
            pieces.forEachIndexed { index, piece ->
                if (index > 0) rows.addView(divider())
                rows.addView(row(piece))
            }
            placePanel()
        }
    }

    private fun placeBadge() {
        val size = dp(BADGE_DP + 8)
        badgeParams.gravity = Gravity.TOP or Gravity.START
        badgeParams.x = (anchor.right - size).coerceIn(0, maxOf(0, screen.width() - size))
        val above = anchor.top - size - dp(2)
        badgeParams.y = if (above >= screen.top + dp(24)) above else anchor.bottom + dp(2)
        windowManager.updateViewLayout(badge, badgeParams)
    }

    /** Above the field when it sits low on the screen, otherwise below it. */
    private fun placePanel() {
        val margin = dp(12)
        panelParams.width = screen.width() - 2 * margin
        panelParams.x = margin
        if (anchor.centerY() > screen.centerY()) {
            panelParams.gravity = Gravity.BOTTOM or Gravity.START
            panelParams.y = screen.bottom - anchor.top + dp(8)
        } else {
            panelParams.gravity = Gravity.TOP or Gravity.START
            panelParams.y = anchor.bottom + dp(8)
        }
        val list = (panel.getChildAt(1) as ScrollView)
        val maxList = dp(MAX_LIST_DP)
        list.layoutParams = list.layoutParams.apply {
            rows.measure(
                View.MeasureSpec.makeMeasureSpec(panelParams.width - dp(24), View.MeasureSpec.AT_MOST),
                View.MeasureSpec.UNSPECIFIED
            )
            height = if (rows.measuredHeight > maxList) maxList else ViewGroup.LayoutParams.WRAP_CONTENT
        }
        windowManager.updateViewLayout(panel, panelParams)
    }

    private fun divider(): View = View(context).apply {
        setBackgroundColor(BORDER_COLOR)
        layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, maxOf(1, dp(1) / 2))
    }

    private fun row(piece: DiffPiece): View = LinearLayout(context).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        setPadding(0, dp(8), 0, dp(8))
        addView(
            TextView(context).apply {
                text = renderPiece(piece)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
                setTextColor(TEXT_COLOR)
            },
            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        )
        addView(iconButton("✓", APPLY_SUGGESTION, Color.WHITE, ADDED_COLOR) { onApply(piece) })
        addView(iconButton("✕", SKIP_SUGGESTION, TEXT_COLOR, CHIP_COLOR) { onSkip(piece) })
    }

    private fun iconButton(
        label: String,
        description: String,
        textColor: Int,
        fill: Int,
        onClick: () -> Unit
    ): View = TextView(context).apply {
        text = label
        contentDescription = description
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
        setTypeface(typeface, Typeface.BOLD)
        setTextColor(textColor)
        gravity = Gravity.CENTER
        minWidth = dp(40)
        minHeight = dp(36)
        setPadding(dp(10), 0, dp(10), 0)
        background = rounded(fill, dp(18).toFloat())
        isClickable = true
        setOnClickListener { onClick() }
        layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT, dp(36)
        ).apply { marginStart = dp(8) }
    }

    private fun setShown(
        view: View,
        params: WindowManager.LayoutParams,
        shown: Boolean,
        current: Boolean,
        update: (Boolean) -> Unit
    ) {
        if (shown == current) return
        if (shown) windowManager.addView(view, params) else windowManager.removeView(view)
        update(shown)
    }

    private fun overlayParams() = WindowManager.LayoutParams(
        WindowManager.LayoutParams.WRAP_CONTENT,
        WindowManager.LayoutParams.WRAP_CONTENT,
        WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
        PixelFormat.TRANSLUCENT
    )

    private fun rounded(fill: Int, radius: Float, stroke: Int? = null) = GradientDrawable().apply {
        shape = GradientDrawable.RECTANGLE
        cornerRadius = radius
        setColor(fill)
        stroke?.let { setStroke(dp(1), it) }
    }

    companion object {
        const val SHOW_SUGGESTIONS = "Show suggestions"
        const val CLOSE_SUGGESTIONS = "Close suggestions"
        const val APPLY_SUGGESTION = "Apply suggestion"
        const val SKIP_SUGGESTION = "Skip suggestion"
        private const val BADGE_DP = 30
        private const val MAX_LIST_DP = 280
        private val BADGE_COLOR = Color.parseColor("#E5484D")
        private val TEXT_COLOR = Color.parseColor("#1F2328")
        private val CHIP_COLOR = Color.parseColor("#EEF0F2")
        private val BORDER_COLOR = Color.parseColor("#DDE1E5")
    }
}
