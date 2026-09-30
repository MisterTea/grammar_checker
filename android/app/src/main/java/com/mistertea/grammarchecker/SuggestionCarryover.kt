package com.mistertea.grammarchecker

/** A replacement of [source] at [start] in the text it was computed for. */
data class TextEdit(val start: Int, val source: String, val replacement: String) {
    val end: Int get() = start + source.length
}

/** Keeps pending edits across field changes that don't touch them. */
object SuggestionCarryover {
    private class Change(val oldStart: Int, val oldEnd: Int, val removed: String, val inserted: String)

    /**
     * Moves [edits] from [old] to [new]. The texts are diffed word by word, so
     * changes in several places are handled; edits a change touched,
     * including words it extended, are dropped and later ones are shifted.
     */
    fun carry(edits: List<TextEdit>, old: String, new: String): List<TextEdit> {
        if (old == new || edits.isEmpty()) return edits
        val changes = changes(old, new)
        return edits.mapNotNull { edit ->
            var delta = 0
            for (change in changes) {
                val before = edit.end < change.oldStart || (edit.end == change.oldStart &&
                    !isWordChar(change.removed.firstOrNull()) && !isWordChar(change.inserted.firstOrNull()))
                if (before) break
                val after = edit.start > change.oldEnd || (edit.start == change.oldEnd &&
                    !isWordChar(change.removed.lastOrNull()) && !isWordChar(change.inserted.lastOrNull()))
                if (!after) return@mapNotNull null
                delta += change.inserted.length - change.removed.length
            }
            edit.copy(start = edit.start + delta).takeIf {
                it.end <= new.length && new.substring(it.start, it.end) == it.source
            }
        }
    }

    /** Adds [fresh] edits that don't overlap any [kept] one. */
    fun merge(kept: List<TextEdit>, fresh: List<TextEdit>): List<TextEdit> {
        fun span(edit: TextEdit) = edit.start until maxOf(edit.end, edit.start + 1)
        val occupied = kept.map(::span).toMutableList()
        val merged = kept.toMutableList()
        for (edit in fresh) {
            val range = span(edit)
            if (occupied.none { it.first <= range.last && range.first <= it.last }) {
                occupied += range
                merged += edit
            }
        }
        return merged.sortedBy { it.start }
    }

    fun applyAll(text: String, edits: List<TextEdit>): String {
        var revised = text
        edits.sortedByDescending { it.start }.forEach { edit ->
            revised = revised.replaceRange(edit.start, edit.end, edit.replacement)
        }
        return revised
    }

    /** Edits that turn [text] into [revised]. */
    fun editsBetween(text: String, revised: String): List<TextEdit> =
        changes(text, revised).map { TextEdit(it.oldStart, it.removed, it.inserted) }

    private fun changes(old: String, new: String): List<Change> {
        val changes = mutableListOf<Change>()
        var position = 0
        var removed = StringBuilder()
        var inserted = StringBuilder()
        var start = 0
        fun flush() {
            if (removed.isNotEmpty() || inserted.isNotEmpty()) {
                changes += Change(start, start + removed.length, removed.toString(), inserted.toString())
            }
            removed = StringBuilder()
            inserted = StringBuilder()
        }
        for (op in PiecewiseDiffSession.buildCompactOps(old, new)) {
            when (op.type) {
                '=' -> {
                    flush()
                    position += op.text.length
                    start = position
                }
                '-' -> {
                    removed.append(op.text)
                    position += op.text.length
                }
                '+' -> inserted.append(op.text)
            }
        }
        flush()
        return changes
    }

    private fun isWordChar(char: Char?): Boolean = char != null && (char.isLetterOrDigit() || char.isSurrogate())
}
