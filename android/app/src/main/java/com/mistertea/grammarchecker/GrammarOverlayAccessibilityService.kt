package com.mistertea.grammarchecker

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.text.style.StrikethroughSpan
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel

/** Reads and writes the focused field through its accessibility node. */
private class NodeField(val node: AccessibilityNodeInfo) : EditableField {
    override fun currentText(): String? {
        if (!node.refresh() || !node.isEditable || !node.isVisibleToUser || !node.isFocused) return null
        // An empty field reports its hint as its text.
        if (node.isShowingHintText) return ""
        return node.text?.toString()
    }

    override val selectionStart: Int get() = node.textSelectionStart

    override fun replaceText(text: String) {
        if (!node.refresh() || !node.isEditable) return
        val args = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
        }
        node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
    }
}

class GrammarOverlayAccessibilityService : AccessibilityService() {
    companion object {
        private const val OVERLAY_BACKGROUND_COLOR = 0xEEFFFFFF.toInt()
        private const val OVERLAY_CORNER_RADIUS_DP = 16f

        /** The connected service, so tests can wait for it. */
        @Volatile
        var connected: GrammarOverlayAccessibilityService? = null
            private set
    }

    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main)

    private lateinit var windowManager: WindowManager
    private lateinit var session: OverlaySession

    private var bubbleContainer: LinearLayout? = null
    private var grammarButton: Button? = null
    private var suggestionTextView: TextView? = null
    private var applyButton: Button? = null
    private var dismissButton: Button? = null
    private var bubbleParams: WindowManager.LayoutParams? = null

    private var focusedField: NodeField? = null

    override fun onServiceConnected() {
        super.onServiceConnected()
        serviceInfo = serviceInfo.apply {
            flags = flags or AccessibilityServiceInfo.FLAG_REPORT_VIEW_IDS
            flags = flags or AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS
        }

        windowManager = getSystemService(WINDOW_SERVICE) as WindowManager
        session = OverlaySession(
            scope = serviceScope,
            checker = GrammarCheckerEngines.create(applicationContext),
            render = ::render
        )
        ensureBubbleView()
        connected = this
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        val eventType = event?.eventType ?: return
        // Text views skip TYPE_VIEW_TEXT_CHANGED for some writes, such as
        // ACTION_SET_TEXT, but report them as a content change.
        if (eventType == AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED &&
            ((event.contentChangeTypes and AccessibilityEvent.CONTENT_CHANGE_TYPE_TEXT) == 0 ||
                event.source?.let { it.isEditable && it.isFocused } != true)
        ) return
        when (eventType) {
            AccessibilityEvent.TYPE_VIEW_FOCUSED,
            AccessibilityEvent.TYPE_VIEW_TEXT_CHANGED,
            AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED,
            AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED,
            AccessibilityEvent.TYPE_WINDOWS_CHANGED -> {
                val candidate = event.source ?: findFocusedEditable(rootInActiveWindow)
                updateFocusedNode(candidate)
            }
        }
        when (eventType) {
            AccessibilityEvent.TYPE_VIEW_FOCUSED,
            AccessibilityEvent.TYPE_VIEW_TEXT_CHANGED,
            AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED -> session.textChanged()
        }
    }

    override fun onInterrupt() {
    }

    override fun onDestroy() {
        super.onDestroy()
        if (connected === this) connected = null
        if (::session.isInitialized) session.close()
        removeBubble()
        focusedField?.node?.recycle()
        focusedField = null
        serviceScope.cancel()
    }

    private fun ensureBubbleView() {
        if (bubbleContainer != null) return

        val mainButton = Button(this).apply {
            text = "Idle..."
            alpha = 0.95f
            isEnabled = false
        }
        val suggestionText = TextView(this).apply {
            visibility = View.GONE
            textSize = 14f
            setPadding(18, 12, 18, 12)
        }
        val acceptButton = Button(this).apply {
            visibility = View.GONE
            text = "✓"
            contentDescription = "Apply suggestion"
            setOnClickListener { session.applyTapped() }
        }
        val cancelButton = Button(this).apply {
            visibility = View.GONE
            text = "✕"
            contentDescription = "Skip suggestion"
            setOnClickListener { session.skipTapped() }
        }
        val container = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = OVERLAY_CORNER_RADIUS_DP * resources.displayMetrics.density
                setColor(OVERLAY_BACKGROUND_COLOR)
            }
            setPadding(8, 8, 8, 8)
            visibility = View.GONE
            addView(mainButton)
            addView(suggestionText)
            addView(acceptButton)
            addView(cancelButton)
        }

        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = 0
            y = 100
        }

        windowManager.addView(container, params)
        bubbleContainer = container
        grammarButton = mainButton
        suggestionTextView = suggestionText
        applyButton = acceptButton
        dismissButton = cancelButton
        bubbleParams = params
        render(session.state)
    }

    private fun updateFocusedNode(node: AccessibilityNodeInfo?) {
        val newNode = when {
            node?.isEditable == true -> AccessibilityNodeInfo.obtain(node)
            else -> findFocusedEditable(rootInActiveWindow)
        }
        val previous = focusedField
        if (newNode == null || !newNode.isVisibleToUser) {
            newNode?.recycle()
            previous?.node?.recycle()
            focusedField = null
            session.focusChanged(null, isNewField = true)
            return
        }

        val field = NodeField(newNode)
        session.focusChanged(field, isNewField = newNode != previous?.node)
        previous?.node?.recycle()
        focusedField = field

        val params = bubbleParams ?: return
        val bubble = bubbleContainer ?: return
        params.x = 0
        params.y = 300
        windowManager.updateViewLayout(bubble, params)
    }

    private fun render(state: OverlayState) {
        val container = bubbleContainer ?: return
        container.visibility = if (state == OverlayState.Hidden) View.GONE else View.VISIBLE
        grammarButton?.visibility = if (state is OverlayState.Working) View.VISIBLE else View.GONE
        grammarButton?.isEnabled = false
        grammarButton?.text = (state as? OverlayState.Working)?.status ?: "Idle..."
        suggestionTextView?.visibility =
            if (state is OverlayState.Offer || state is OverlayState.Error) View.VISIBLE else View.GONE
        suggestionTextView?.text = when (state) {
            is OverlayState.Offer -> renderPiece(state.piece)
            is OverlayState.Error -> state.message
            else -> ""
        }
        applyButton?.visibility = if (state is OverlayState.Offer) View.VISIBLE else View.GONE
        dismissButton?.visibility =
            if (state is OverlayState.Offer || state is OverlayState.Error) View.VISIBLE else View.GONE
    }

    private fun renderPiece(piece: DiffPiece): CharSequence {
        val builder = SpannableStringBuilder()
        if (piece.leftTrimmed) {
            builder.append("…")
        }
        for (op in piece.previewOps) {
            val start = builder.length
            builder.append(op.text)
            val end = builder.length
            when (op.type) {
                '-' -> {
                    builder.setSpan(
                        StrikethroughSpan(),
                        start,
                        end,
                        Spanned.SPAN_EXCLUSIVE_EXCLUSIVE
                    )
                    builder.setSpan(
                        ForegroundColorSpan(Color.parseColor("#B00020")),
                        start,
                        end,
                        Spanned.SPAN_EXCLUSIVE_EXCLUSIVE
                    )
                }
                '+' -> {
                    builder.setSpan(
                        ForegroundColorSpan(Color.parseColor("#0B8043")),
                        start,
                        end,
                        Spanned.SPAN_EXCLUSIVE_EXCLUSIVE
                    )
                }
            }
        }
        if (piece.rightTrimmed) {
            builder.append("…")
        }
        return builder
    }

    private fun removeBubble() {
        val bubble = bubbleContainer ?: return
        windowManager.removeView(bubble)
        bubbleContainer = null
        grammarButton = null
        suggestionTextView = null
        applyButton = null
        dismissButton = null
        bubbleParams = null
    }

    private fun findFocusedEditable(root: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
        root ?: return null
        val queue = ArrayDeque<AccessibilityNodeInfo>()
        queue.add(root)
        while (queue.isNotEmpty()) {
            val node = queue.removeFirst()
            if (node.isEditable && node.isFocused) {
                return AccessibilityNodeInfo.obtain(node)
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                queue.add(child)
            }
        }
        return null
    }
}
