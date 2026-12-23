package app.fondation.android.data

import android.content.Context
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import app.fondation.android.ui.thread.Reading
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import uniffi.fondation_client_core.spokenReply

/**
 * Reads replies aloud with the voice of the system. One text at a time, for the whole app. The
 * hosted voices and the settings of the voice belong to the voice area, which can take this over.
 */
class ReadAloud(private val context: Context) {
    private val _state = MutableStateFlow<Reading?>(null)
    val state: StateFlow<Reading?> = _state.asStateFlow()

    private var engine: TextToSpeech? = null
    private var pieces: List<String> = emptyList()
    /** The piece being said and the place in it, to go on after a pause. */
    @Volatile private var piece = 0
    @Volatile private var place = 0
    @Volatile private var from = 0

    /** False: nothing to read, or no voice on this phone. The same text again stops it. */
    fun speak(text: String, itemId: String?, store: SettingsStore): Boolean {
        if (_state.value?.text == text) { stop(); return true }
        val spoken = spokenReply(text, store.bool("pref.readAloud.skipCode")) ?: return false
        stop()
        pieces = split(spoken)
        piece = 0; place = 0
        _state.value = Reading(text, itemId, preparing = true)
        start(store.double("pref.readAloud.speed").takeIf { it > 0 } ?: 1.0, store.text("pref.readAloud.voice"))
        return true
    }

    private fun start(speed: Double, voice: String) {
        val ready = engine
        if (ready != null) { say(ready, speed, voice); return }
        lateinit var made: TextToSpeech
        made = TextToSpeech(context) { status ->
            if (status != TextToSpeech.SUCCESS) { _state.value = null; return@TextToSpeech }
            engine = made
            made.setOnUtteranceProgressListener(progress)
            if (_state.value != null) say(made, speed, voice)
        }
    }

    private fun say(tts: TextToSpeech, speed: Double, voice: String) {
        tts.setSpeechRate(speed.toFloat())
        if (voice.isNotEmpty()) tts.voices?.firstOrNull { it.name == voice }?.let { tts.voice = it }
        from = place
        for (i in piece until pieces.size) {
            val text = if (i == piece) pieces[i].substring(from.coerceAtMost(pieces[i].length)) else pieces[i]
            tts.speak(text, if (i == piece) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD, null, "$i")
        }
    }

    private val progress = object : UtteranceProgressListener() {
        override fun onStart(id: String) { piece = id.toInt(); _state.update { it?.copy(preparing = false) } }
        override fun onRangeStart(id: String, start: Int, end: Int, frame: Int) { place = (if (id.toInt() == piece) from else 0) + start }
        override fun onDone(id: String) { from = 0; place = 0; if (id.toInt() == pieces.lastIndex) _state.value = null }
        @Deprecated("Deprecated in Java") override fun onError(id: String) { _state.value = null }
    }

    /** At the word being said: [resume] goes on from there. */
    fun pause() { if (_state.value == null) return; engine?.stop(); _state.update { it?.copy(paused = true) } }
    fun resume(store: SettingsStore) {
        if (_state.value?.paused != true) return
        _state.update { it?.copy(paused = false) }
        start(store.double("pref.readAloud.speed").takeIf { it > 0 } ?: 1.0, store.text("pref.readAloud.voice"))
    }

    fun stop() { engine?.stop(); pieces = emptyList(); _state.value = null }

    internal companion object {
        /** The engine refuses a long text: cut at the ends of lines, then of sentences. */
        fun split(text: String, limit: Int = 3_500): List<String> {
            val out = ArrayList<String>()
            var rest = text
            while (rest.length > limit) {
                val cut = rest.lastIndexOf('\n', limit).takeIf { it > limit / 4 } ?: rest.lastIndexOf(". ", limit).takeIf { it > limit / 4 } ?: rest.lastIndexOf(' ', limit).takeIf { it > 0 } ?: limit
                out += rest.substring(0, cut + 1)
                rest = rest.substring(cut + 1)
            }
            if (rest.isNotBlank()) out += rest
            return out
        }
    }
}
