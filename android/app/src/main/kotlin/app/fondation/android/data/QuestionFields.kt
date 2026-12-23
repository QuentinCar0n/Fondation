package app.fondation.android.data

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull

/** What the plain question card reads of a `user_input_request`. The form of the approvals area replaces it. */
object QuestionFields {
    fun JsonObject.prompt(): String =
        string("prompt") ?: objects("questions").mapNotNull { it.string("question") }.joinToString("\n").ifEmpty { string("label") ?: string("reason").orEmpty() }

    fun JsonObject.answer(): String? = string("answer")
        ?: objects("answers").flatMap { a -> (a["values"] as? JsonArray).orEmpty() }.mapNotNull { (it as? JsonPrimitive)?.contentOrNull }.joinToString(", ").ifEmpty { null }
}
