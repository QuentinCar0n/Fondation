//! Choices of a dictation: language, engines and their order, vocabulary, microphones
//! (`DictationModel.swift`, `MicrophonePreference.swift`, `MacMicrophoneOrder.swift`).

use crate::logic::machine_words::words;
use std::collections::HashSet;

use super::audio::Chunk;
use crate::logic::state::DeviceState;
use crate::logic::swift;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DictationLanguage {
    Auto,
    Fr,
    En,
}

impl DictationLanguage {
    pub(super) fn wire(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Fr => "fr",
            Self::En => "en",
        }
    }

    pub(super) fn from_wire(s: &str) -> Option<Self> {
        Some(match s {
            "auto" => Self::Auto,
            "fr" => Self::Fr,
            "en" => Self::En,
            _ => return None,
        })
    }

    /// `None`: the engine finds it.
    pub(super) fn iso(self) -> Option<&'static str> {
        (self != Self::Auto).then(|| self.wire())
    }

    /// "fr-CA", "french", "eng" of an engine.
    pub(super) fn from_code(code: &str) -> Option<Self> {
        let c = code.to_lowercase();
        if c.starts_with("fr") {
            Some(Self::Fr)
        } else if c.starts_with("en") {
            Some(Self::En)
        } else {
            None
        }
    }
}

/// "Auto", "Français", "English".
#[uniffi::export]
pub fn dictation_language_label(language: DictationLanguage) -> String {
    match language {
        DictationLanguage::Auto => "Auto",
        DictationLanguage::Fr => "Français",
        DictationLanguage::En => "English",
    }
    .into()
}

/// The language for a recognizer that needs one: "fr-FR" or "en-US". `last_detected`: the
/// setting `dictation.lastDetected`; `preferred`: the languages of the device, in order.
#[uniffi::export]
pub fn dictation_locale(
    choice: DictationLanguage,
    last_detected: Option<DictationLanguage>,
    preferred: Vec<String>,
) -> String {
    let first = |id: &String| {
        let id = id.to_lowercase();
        let code = id.split(['-', '_']).next().unwrap_or("");
        DictationLanguage::from_wire(code).filter(|l| *l != DictationLanguage::Auto)
    };
    let explicit = [Some(choice), last_detected]
        .into_iter()
        .flatten()
        .find(|l| *l != DictationLanguage::Auto);
    match explicit.or_else(|| preferred.iter().find_map(first)) {
        Some(DictationLanguage::Fr) => "fr-FR",
        _ => "en-US",
    }
    .into()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum DictationEngine {
    /// The recognition of the system ("apple" in the settings, on every device).
    Device,
    /// The machine, for a phone.
    Machine,
    Cloud,
    /// The Whisper model of the machine.
    Local,
}

impl DictationEngine {
    pub(super) fn wire(self) -> &'static str {
        match self {
            Self::Device => "apple",
            Self::Machine => "mac",
            Self::Cloud => "cloud",
            Self::Local => "local",
        }
    }

    fn from_wire(s: &str) -> Option<Self> {
        [Self::Device, Self::Machine, Self::Cloud, Self::Local]
            .into_iter()
            .find(|e| e.wire() == s)
    }

    pub(super) fn label(self) -> String {
        words(match self {
            Self::Device => "Speech on this device",
            Self::Machine => "Mac",
            Self::Cloud => "Cloud provider",
            Self::Local => "Local model",
        })
    }
}

#[uniffi::export]
pub fn dictation_engine_label(engine: DictationEngine) -> String {
    engine.label()
}

/// What can be used now.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(super) struct Available {
    pub device: bool,
    pub network: bool,
    pub machine: bool,
    pub local_model: bool,
    pub cloud_key: bool,
}

/// The chosen engine, then the others that can be used; the one of the device is the last resort.
pub(super) fn engine_order(preferred: DictationEngine, a: Available) -> Vec<DictationEngine> {
    use DictationEngine::{Cloud, Device, Local, Machine};
    let order: &[_] = match preferred {
        Device => &[Device, Local],
        Machine => &[Machine, Device],
        Cloud => &[Cloud, Local, Machine, Device],
        Local => &[Local, Machine, Device],
    };
    let usable = |e: &DictationEngine| match e {
        Device => a.device,
        Machine => a.machine,
        Local => a.local_model,
        Cloud => a.network && a.cloud_key,
    };
    order.iter().copied().filter(usable).collect()
}

/// Providers of transcription, with the key of the user.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SpeechProvider {
    Openai,
    Groq,
    Deepgram,
    Elevenlabs,
    Xai,
    Openrouter,
}

pub(super) const PROVIDERS: [SpeechProvider; 6] = [
    SpeechProvider::Openai,
    SpeechProvider::Groq,
    SpeechProvider::Deepgram,
    SpeechProvider::Elevenlabs,
    SpeechProvider::Xai,
    SpeechProvider::Openrouter,
];

impl SpeechProvider {
    pub(super) fn wire(self) -> &'static str {
        match self {
            Self::Openai => "openai",
            Self::Groq => "groq",
            Self::Deepgram => "deepgram",
            Self::Elevenlabs => "elevenlabs",
            Self::Xai => "xai",
            Self::Openrouter => "openrouter",
        }
    }

    pub(super) fn default_model(self) -> &'static str {
        match self {
            Self::Openai => "gpt-transcribe",
            Self::Groq => "whisper-large-v3-turbo",
            Self::Deepgram => "nova-3",
            Self::Elevenlabs => "scribe_v3",
            Self::Xai => "grok-voice-transcribe-2.0",
            Self::Openrouter => "google/gemini-2.5-flash",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SpeechProviderInfo {
    pub provider: SpeechProvider,
    /// Value of the setting `dictation.cloudProvider`.
    pub id: String,
    pub label: String,
    pub default_model: String,
}

#[uniffi::export]
pub fn speech_providers() -> Vec<SpeechProviderInfo> {
    let label = |p| match p {
        SpeechProvider::Openai => "OpenAI",
        SpeechProvider::Groq => "Groq (Whisper)",
        SpeechProvider::Deepgram => "Deepgram",
        SpeechProvider::Elevenlabs => "ElevenLabs Scribe",
        SpeechProvider::Xai => "Grok Voice",
        SpeechProvider::Openrouter => "OpenRouter",
    };
    PROVIDERS
        .map(|p| SpeechProviderInfo {
            provider: p,
            id: p.wire().into(),
            label: label(p).into(),
            default_model: p.default_model().into(),
        })
        .into()
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct Settings {
    pub engine: DictationEngine,
    pub language: DictationLanguage,
    /// The terms of the user, then ours.
    pub vocabulary: Vec<String>,
    pub remove_fillers: bool,
    pub provider: SpeechProvider,
    /// Empty: the one of the provider.
    pub model: String,
    /// Engine of the machine: `whisper` or `apple`.
    pub machine_engine: String,
    pub skip_silence: bool,
}

impl Settings {
    pub fn load(s: &DeviceState) -> Self {
        let text = |key| s.pref_str(key).unwrap_or_default();
        let provider = text("dictation.cloudProvider");
        Settings {
            engine: DictationEngine::from_wire(&text("dictation.engine"))
                .unwrap_or(DictationEngine::Device),
            language: DictationLanguage::from_wire(&text("dictation.language"))
                .unwrap_or(DictationLanguage::Auto),
            vocabulary: vocabulary(&text("dictation.vocabulary")),
            remove_fillers: s.pref_bool("dictation.removeFillers").unwrap_or(false),
            provider: PROVIDERS
                .into_iter()
                .find(|p| p.wire() == provider)
                .unwrap_or(SpeechProvider::Openai),
            model: text("dictation.cloudModel"),
            machine_engine: s
                .pref_str("dictation.macEngine")
                .unwrap_or_else(|| "whisper".into()),
            skip_silence: s.pref_bool("pref.voice.silenceFiltering").unwrap_or(true),
        }
    }

    /// Whether a segment goes to the engines.
    pub fn sends(&self, c: &Chunk) -> bool {
        c.has_speech || !self.skip_silence
    }
}

const MAX_TERMS: usize = 100;

/// The terms of the setting `dictation.vocabulary`: cut at commas, semicolons and lines, 50
/// characters each and 100 at most, one of each whatever its case.
#[uniffi::export]
pub fn dictation_vocabulary(text: String) -> Vec<String> {
    let mut seen = HashSet::new();
    text.split([',', '\n', ';'])
        .map(|t| t.split_whitespace().collect::<Vec<_>>().join(" "))
        .filter(|t| !t.is_empty() && swift::count(t) <= 50 && seen.insert(t.to_lowercase()))
        .take(MAX_TERMS)
        .collect()
}

/// Always given to the engines, after the terms of the user.
const TERMS: [&str; 18] = [
    "SwiftUI",
    "Xcode",
    "Rust",
    "cargo",
    "GitHub",
    "pull request",
    "commit",
    "TypeScript",
    "JSON",
    "API",
    "iOS",
    "macOS",
    "daemon",
    "Keychain",
    "workspace",
    "refactor",
    "async",
    "await",
];

pub(super) fn vocabulary(user: &str) -> Vec<String> {
    let mut seen = HashSet::new();
    dictation_vocabulary(user.into())
        .into_iter()
        .chain(TERMS.map(String::from))
        .filter(|t| seen.insert(t.to_lowercase()))
        .take(MAX_TERMS)
        .collect()
}

/// Stands for every microphone that is not in the list, of the device apart.
const OTHER: &str = "Other";

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MicrophoneInput {
    pub name: String,
    /// The one of the device.
    pub built_in: bool,
}

/// The microphone of a phone: the first connected one of the user's order, in which "Other" is
/// any outer one without a rank. `None`: the system chooses.
#[uniffi::export]
pub fn pick_microphone(
    available: Vec<MicrophoneInput>,
    order: Vec<String>,
    forgotten: Vec<String>,
) -> Option<String> {
    if order.is_empty() {
        return None;
    }
    let mut ranked: Vec<&str> = order
        .iter()
        .filter(|o| *o == OTHER || !forgotten.contains(o))
        .map(String::as_str)
        .collect();
    if !ranked.contains(&OTHER) {
        ranked.push(OTHER);
    }
    let matches = |entry: &str, i: &MicrophoneInput| {
        if entry == OTHER {
            !i.built_in && !ranked.contains(&i.name.as_str())
        } else {
            i.name == entry
        }
    };
    ranked
        .iter()
        .find_map(|entry| available.iter().find(|i| matches(entry, i)))
        .map(|i| i.name.clone())
}

/// The microphone of a computer. `order`: the setting `pref.voice.micOrder`, a JSON list of
/// device ids and of "system". `None`: the one of the system.
#[uniffi::export]
pub fn pick_computer_microphone(order: String, connected: Vec<String>) -> Option<String> {
    let order: Vec<String> = serde_json::from_str(&order).unwrap_or_default();
    order
        .into_iter()
        .find(|id| id == "system" || connected.contains(id))
        .filter(|id| id != "system")
}
