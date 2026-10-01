package com.mistertea.grammarchecker

data class DiffOp(val type: Char, val text: String)

data class DiffPiece(
    val originalStart: Int,
    val originalEnd: Int,
    val replacement: String,
    val previewOps: List<DiffOp>,
    val leftTrimmed: Boolean,
    val rightTrimmed: Boolean
)

class PiecewiseDiffSession private constructor(
    original: String,
    val pieces: List<DiffPiece>
) {
    /** Pieces for the diff between [original] and [suggestion]. */
    constructor(
        original: String,
        suggestion: String,
        contextMargin: Int = 3,
        maxEditChars: Int = 20
    ) : this(original, buildDiffPieces(original, suggestion, contextMargin, maxEditChars))

    var workingText: String = original
        private set

    /** Indexes into [pieces] that are neither applied nor skipped, in order. */
    private val pending = pieces.indices.toMutableList()
    private val applied = mutableSetOf<Int>()

    fun hasCurrentPiece(): Boolean = pending.isNotEmpty()

    fun currentPiece(): DiffPiece? = pending.firstOrNull()?.let(pieces::get)

    /** The pieces not yet applied or skipped, in text order. */
    fun pendingPieces(): List<DiffPiece> = pending.map(pieces::get)

    fun applyCurrentPiece(): String? = currentPiece()?.let(::apply)

    fun skipCurrentPiece() {
        currentPiece()?.let(::skip)
    }

    /** Applies [piece] if it is pending; returns the new [workingText], or null. */
    fun apply(piece: DiffPiece): String? {
        val index = pendingIndexOf(piece) ?: return null
        val delta = deltaBefore(piece)
        val start = (piece.originalStart + delta).coerceIn(0, workingText.length)
        val end = (piece.originalEnd + delta).coerceIn(start, workingText.length)
        workingText = buildString {
            append(workingText.substring(0, start))
            append(piece.replacement)
            append(workingText.substring(end))
        }
        pending.remove(index)
        applied += index
        return workingText
    }

    fun skip(piece: DiffPiece) {
        pendingIndexOf(piece)?.let(pending::remove)
    }

    /** [piece], if pending, as an edit on [workingText]. */
    fun editFor(piece: DiffPiece): TextEdit? {
        pendingIndexOf(piece) ?: return null
        val start = piece.originalStart + deltaBefore(piece)
        return TextEdit(start, workingText.substring(start, start + piece.originalEnd - piece.originalStart), piece.replacement)
    }

    /** Pieces not yet applied or skipped, as edits on [workingText]. */
    fun remainingEdits(): List<TextEdit> = pendingPieces().mapNotNull(::editFor)

    private fun pendingIndexOf(piece: DiffPiece): Int? =
        pending.firstOrNull { pieces[it] == piece }

    /** How much the applied pieces before [piece] moved it. */
    private fun deltaBefore(piece: DiffPiece): Int = applied
        .map(pieces::get)
        .filter { it.originalStart < piece.originalStart }
        .sumOf { it.replacement.length - (it.originalEnd - it.originalStart) }

    companion object {
        /**
         * One piece per edit, so each piece is a change the model proposed;
         * re-diffing the revised text can pair unrelated words instead.
         * [edits] must not overlap.
         */
        fun fromEdits(
            original: String,
            edits: List<TextEdit>,
            contextMargin: Int = 3,
            maxEditChars: Int = 20
        ): PiecewiseDiffSession {
            val pieces = edits.sortedBy { it.start }.mapNotNull { edit ->
                val ops = buildCompactOps(edit.source, edit.replacement)
                if (ops.filter { it.type != '=' }.sumOf { it.text.length } > maxEditChars) return@mapNotNull null
                val left = original.substring(0, edit.start).takeLast(contextMargin)
                val right = original.substring(edit.end).take(contextMargin)
                DiffPiece(
                    originalStart = edit.start,
                    originalEnd = edit.end,
                    replacement = edit.replacement,
                    previewOps = listOfNotNull(left.takeIf { it.isNotEmpty() }?.let { DiffOp('=', it) }) +
                        ops +
                        listOfNotNull(right.takeIf { it.isNotEmpty() }?.let { DiffOp('=', it) }),
                    leftTrimmed = edit.start > contextMargin,
                    rightTrimmed = original.length - edit.end > contextMargin
                )
            }
            return PiecewiseDiffSession(original, pieces)
        }

        /** Words (with apostrophes), whitespace runs, and single other characters. */
        private val TOKEN = Regex("""[\p{L}\p{N}'’]+|\s+|.""")

        private fun tokenize(text: String): List<String> =
            TOKEN.findAll(text).map { it.value }.toList()

        /**
         * Diffs whole tokens so a changed word is one piece ("Their" ->
         * "They're"), not scattered character edits.
         */
        fun buildCompactOps(original: String, suggestion: String): List<DiffOp> {
            val ops = mutableListOf<DiffOp>()
            val a = tokenize(original)
            val b = tokenize(suggestion)
            val m = a.size
            val n = b.size
            val lcs = Array(m + 1) { IntArray(n + 1) }

            for (i in m - 1 downTo 0) {
                for (j in n - 1 downTo 0) {
                    lcs[i][j] = if (a[i] == b[j]) {
                        lcs[i + 1][j + 1] + 1
                    } else {
                        maxOf(lcs[i + 1][j], lcs[i][j + 1])
                    }
                }
            }

            var i = 0
            var j = 0
            while (i < m && j < n) {
                when {
                    a[i] == b[j] -> {
                        ops.add(DiffOp('=', a[i]))
                        i += 1
                        j += 1
                    }
                    lcs[i + 1][j] >= lcs[i][j + 1] -> {
                        ops.add(DiffOp('-', a[i]))
                        i += 1
                    }
                    else -> {
                        ops.add(DiffOp('+', b[j]))
                        j += 1
                    }
                }
            }
            while (i < m) {
                ops.add(DiffOp('-', a[i]))
                i += 1
            }
            while (j < n) {
                ops.add(DiffOp('+', b[j]))
                j += 1
            }

            val compactOps = mutableListOf<DiffOp>()
            for (op in ops) {
                val prev = compactOps.lastOrNull()
                if (prev != null && prev.type == op.type) {
                    compactOps[compactOps.lastIndex] = DiffOp(prev.type, prev.text + op.text)
                } else {
                    compactOps.add(op)
                }
            }
            return compactOps
        }

        fun buildDiffPieces(
            original: String,
            suggestion: String,
            contextMargin: Int,
            maxEditChars: Int = Int.MAX_VALUE
        ): List<DiffPiece> {
            val compactOps = buildCompactOps(original, suggestion)
            if (compactOps.none { it.type != '=' }) {
                return emptyList()
            }

            val pieces = mutableListOf<DiffPiece>()
            var originalCursor = 0
            var index = 0
            while (index < compactOps.size) {
                val op = compactOps[index]
                if (op.type == '=') {
                    originalCursor += op.text.length
                    index += 1
                    continue
                }

                val editStartIndex = index
                val editStartOriginal = originalCursor
                val replacement = StringBuilder()
                while (index < compactOps.size && compactOps[index].type != '=') {
                    val editOp = compactOps[index]
                    when (editOp.type) {
                        '-' -> originalCursor += editOp.text.length
                        '+' -> replacement.append(editOp.text)
                    }
                    index += 1
                }
                val editEndIndex = index - 1
                val editEndOriginal = originalCursor

                val leftEq = compactOps.getOrNull(editStartIndex - 1)?.takeIf { it.type == '=' }?.text.orEmpty()
                val rightEq = compactOps.getOrNull(editEndIndex + 1)?.takeIf { it.type == '=' }?.text.orEmpty()
                val leftContext = leftEq.takeLast(contextMargin)
                val rightContext = rightEq.take(contextMargin)

                val previewOps = mutableListOf<DiffOp>()
                if (leftContext.isNotEmpty()) {
                    previewOps.add(DiffOp('=', leftContext))
                }
                for (opIndex in editStartIndex..editEndIndex) {
                    previewOps.add(compactOps[opIndex])
                }
                if (rightContext.isNotEmpty()) {
                    previewOps.add(DiffOp('=', rightContext))
                }

                val replacementText = replacement.toString()
                val removedLength = editEndOriginal - editStartOriginal
                val editSize = removedLength + replacementText.length
                if (editSize <= maxEditChars) {
                    pieces.add(
                        DiffPiece(
                            originalStart = editStartOriginal,
                            originalEnd = editEndOriginal,
                            replacement = replacementText,
                            previewOps = previewOps,
                            leftTrimmed = editStartIndex - 1 > 0 || leftEq.length > contextMargin,
                            rightTrimmed = editEndIndex + 1 < compactOps.lastIndex || rightEq.length > contextMargin
                        )
                    )
                }
            }

            return pieces
        }
    }
}
