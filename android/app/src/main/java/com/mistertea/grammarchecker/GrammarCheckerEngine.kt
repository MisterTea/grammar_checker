package com.mistertea.grammarchecker

interface GrammarCheckerEngine {
    val name: String
    fun initIfNeeded(): Result<Unit>
    fun checkGrammar(text: String): Result<String>
    fun close()

    fun buildPrompt(text: String): String {
        return """
            You are a grammar, punctuation, and spelling checker.
            Return the corrected text only. Do not add explanations.
            Make the minimal changes to the text to correct any grammar, punctuation, and spelling errors.
            The text may be incomplete, so please refrain from suggesting/making any changes beyond the end of the text.
            It's not necessary to have a period at the end of the text.

            Original text:
            $text

            Corrected text:
            """.trimIndent()
    }
}
