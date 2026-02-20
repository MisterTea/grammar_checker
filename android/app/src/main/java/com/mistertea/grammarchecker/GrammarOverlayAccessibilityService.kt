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
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class GrammarOverlayAccessibilityService : AccessibilityService() {
    companion object {
        private const val OVERLAY_BACKGROUND_COLOR = 0xEEFFFFFF.toInt()
        private const val OVERLAY_CORNER_RADIUS_DP = 16f
        private const val IDLE_DEBOUNCE_MS = 2_000L
        private const val DIFF_CONTEXT_MARGIN = 6
    }

    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main)

    private lateinit var windowManager: WindowManager
    private lateinit var checker: MediaPipeGrammarChecker

    private var bubbleContainer: LinearLayout? = null
    private var grammarButton: Button? = null
    private var suggestionTextView: TextView? = null
    private var applyButton: Button? = null
    private var dismissButton: Button? = null
    private var bubbleParams: WindowManager.LayoutParams? = null

    private var focusedEditableNode: AccessibilityNodeInfo? = null
    private var checkerInitialized = false
    private var isWorking = false
    private var currentOriginalText: String? = null
    private var pendingSuggestionJob: Job? = null
    private var lastCheckedInput: String? = null
    private var diffSession: PiecewiseDiffSession? = null

    override fun onServiceConnected() {
        super.onServiceConnected()
        serviceInfo = serviceInfo.apply {
            flags = flags or AccessibilityServiceInfo.FLAG_REPORT_VIEW_IDS
            flags = flags or AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS
        }

        windowManager = getSystemService(WINDOW_SERVICE) as WindowManager
        checker = MediaPipeGrammarChecker(applicationContext)
        ensureBubbleView()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        val eventType = event?.eventType ?: return
        when (eventType) {
            AccessibilityEvent.TYPE_VIEW_FOCUSED,
            AccessibilityEvent.TYPE_VIEW_TEXT_CHANGED,
            AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED,
            AccessibilityEvent.TYPE_WINDOWS_CHANGED -> {
                val candidate = event.source ?: findFocusedEditable(rootInActiveWindow)
                updateFocusedNode(candidate)
            }
        }
        when (eventType) {
            AccessibilityEvent.TYPE_VIEW_FOCUSED,
            AccessibilityEvent.TYPE_VIEW_TEXT_CHANGED -> scheduleAutoSuggestion()
        }
    }

    override fun onInterrupt() {
    }

    override fun onDestroy() {
        super.onDestroy()
        pendingSuggestionJob?.cancel()
        removeBubble()
        focusedEditableNode?.recycle()
        focusedEditableNode = null
        checker.close()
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
            setOnClickListener {
                applyCurrentPiece()
            }
        }
        val cancelButton = Button(this).apply {
            visibility = View.GONE
            text = "✕"
            setOnClickListener { skipCurrentPiece() }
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
        showCollapsedState()
    }

    private fun updateFocusedNode(node: AccessibilityNodeInfo?) {
        val newNode = when {
            node?.isEditable == true -> AccessibilityNodeInfo.obtain(node)
            else -> findFocusedEditable(rootInActiveWindow)
        }

        if (newNode == null) {
            pendingSuggestionJob?.cancel()
            isWorking = false
            focusedEditableNode?.recycle()
            focusedEditableNode = null
            lastCheckedInput = null
            showCollapsedState()
            bubbleContainer?.visibility = View.GONE
            return
        }
        if (!newNode.isVisibleToUser) {
            newNode.recycle()
            pendingSuggestionJob?.cancel()
            isWorking = false
            focusedEditableNode?.recycle()
            focusedEditableNode = null
            lastCheckedInput = null
            showCollapsedState()
            bubbleContainer?.visibility = View.GONE
            return
        }

        focusedEditableNode?.recycle()
        focusedEditableNode = newNode

        val params = bubbleParams ?: return
        val bubble = bubbleContainer ?: return
        params.x = 0
        params.y = 300
        windowManager.updateViewLayout(bubble, params)
    }

    private fun scheduleAutoSuggestion() {
        if (isWorking) return
        val node = focusedEditableNode
        if (!hasFocusedEditableText(node)) {
            pendingSuggestionJob?.cancel()
            showCollapsedState()
            return
        }
        if (shouldSuppressCheck(node)) {
            pendingSuggestionJob?.cancel()
            showCollapsedState()
            return
        }
        val latestText = node?.text?.toString()?.trim().orEmpty()
        if (latestText.isBlank()) {
            pendingSuggestionJob?.cancel()
            showCollapsedState()
            return
        }

        val session = diffSession
        if (session != null && session.hasCurrentPiece() && latestText != session.workingText) {
            showCollapsedState()
        }

        if (latestText == lastCheckedInput && (session == null || !session.hasCurrentPiece())) {
            return
        }

        showWorkingState(formatWorkingStatus("Waiting...", node))
        pendingSuggestionJob?.cancel()
        pendingSuggestionJob = serviceScope.launch {
            delay(IDLE_DEBOUNCE_MS)
            val currentNode = focusedEditableNode
            if (!hasFocusedEditableText(currentNode)) {
                showCollapsedState()
                return@launch
            }
            if (shouldSuppressCheck(currentNode)) {
                showCollapsedState()
                return@launch
            }
            val originalText = currentNode?.text?.toString()?.trim().orEmpty()
            if (originalText.isBlank()) {
                showCollapsedState()
                return@launch
            }
            if (originalText == lastCheckedInput) {
                showCollapsedState()
                return@launch
            }

            isWorking = true
            currentOriginalText = originalText
            showWorkingState(formatWorkingStatus("Checking...", currentNode))

            val result = withContext(Dispatchers.IO) {
                if (!checkerInitialized) {
                    checkerInitialized = checker.initIfNeeded().isSuccess
                }
                if (!checkerInitialized) {
                    return@withContext Result.failure<String>(
                        IllegalStateException("Failed to initialize MediaPipe model")
                    )
                }
                checker.checkGrammar(originalText)
            }

            isWorking = false
            lastCheckedInput = originalText
            grammarButton?.isEnabled = false
            if (!hasFocusedEditableText(focusedEditableNode)) {
                showCollapsedState()
                return@launch
            }

            if (result.isSuccess) {
                val suggestion = result.getOrDefault("").trim()
                if (suggestion.isNotBlank() && suggestion != originalText) {
                    showInlineSuggestion(originalText, suggestion, canApply = true)
                } else {
                    grammarButton?.text = "No changes"
                    showCollapsedState()
                }
            } else {
                showInlineSuggestion(
                    originalText,
                    "Error: ${result.exceptionOrNull()?.message ?: "Unknown error"}",
                    canApply = false
                )
            }
        }
    }

    private fun showInlineSuggestion(original: String, suggestion: String, canApply: Boolean) {
        currentOriginalText = original
        if (!canApply) {
            diffSession = null
            bubbleContainer?.visibility = View.VISIBLE
            grammarButton?.visibility = View.GONE
            suggestionTextView?.text = suggestion
            suggestionTextView?.visibility = View.VISIBLE
            applyButton?.visibility = View.GONE
            dismissButton?.visibility = View.VISIBLE
            return
        }

        diffSession = PiecewiseDiffSession(
            original = original,
            suggestion = suggestion,
            contextMargin = DIFF_CONTEXT_MARGIN
        )

        if (diffSession?.hasCurrentPiece() != true) {
            showCollapsedState()
            return
        }
        showCurrentPiece()
    }

    private fun showCollapsedState() {
        currentOriginalText = null
        diffSession = null
        bubbleContainer?.visibility = View.GONE
        grammarButton?.visibility = View.GONE
        grammarButton?.text = "Idle..."
        grammarButton?.isEnabled = false
        suggestionTextView?.visibility = View.GONE
        applyButton?.visibility = View.GONE
        dismissButton?.visibility = View.GONE
    }

    private fun showWorkingState(status: String) {
        if (!hasFocusedEditableText(focusedEditableNode)) {
            showCollapsedState()
            return
        }
        diffSession = null
        bubbleContainer?.visibility = View.VISIBLE
        grammarButton?.visibility = View.VISIBLE
        grammarButton?.text = status
        grammarButton?.isEnabled = false
        suggestionTextView?.visibility = View.GONE
        applyButton?.visibility = View.GONE
        dismissButton?.visibility = View.GONE
    }

    private fun formatWorkingStatus(status: String, node: AccessibilityNodeInfo?): String {
        val rawText = node?.text?.toString() ?: "<null>"
        return "$status _${rawText}_"
    }

    private fun hasFocusedEditableText(node: AccessibilityNodeInfo?): Boolean {
        val target = node ?: return false
        if (!target.refresh() || !target.isEditable || !target.isVisibleToUser || !target.isFocused) {
            return false
        }
        return !target.text?.toString()?.trim().isNullOrBlank()
    }

    private fun shouldSuppressCheck(node: AccessibilityNodeInfo?): Boolean {
        val target = node ?: return true
        val cursorAtBeginning = target.textSelectionStart == 0
        return cursorAtBeginning
    }

    private fun applySuggestion(suggestion: String) {
        val target = focusedEditableNode?.takeIf { it.refresh() && it.isEditable }
            ?: findFocusedEditable(rootInActiveWindow)
            ?: return

        val args = Bundle().apply {
            putCharSequence(
                AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                suggestion
            )
        }
        target.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        lastCheckedInput = suggestion
    }

    private fun showCurrentPiece() {
        val piece = diffSession?.currentPiece()
        if (piece == null) {
            showCollapsedState()
            return
        }
        bubbleContainer?.visibility = View.VISIBLE
        grammarButton?.visibility = View.GONE
        suggestionTextView?.text = renderPiece(piece)
        suggestionTextView?.visibility = View.VISIBLE
        applyButton?.visibility = View.VISIBLE
        dismissButton?.visibility = View.VISIBLE
    }

    private fun applyCurrentPiece() {
        val session = diffSession ?: run {
            showCollapsedState()
            return
        }
        val updated = session.applyCurrentPiece() ?: run {
            showCollapsedState()
            return
        }
        applySuggestion(updated)
        if (!session.hasCurrentPiece()) {
            showCollapsedState()
        } else {
            showCurrentPiece()
        }
    }

    private fun skipCurrentPiece() {
        val session = diffSession ?: run {
            showCollapsedState()
            return
        }
        session.skipCurrentPiece()
        if (!session.hasCurrentPiece()) {
            showCollapsedState()
        } else {
            showCurrentPiece()
        }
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
