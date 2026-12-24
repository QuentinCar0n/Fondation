//! What gives the text of a segment (`ChunkTranscribers.swift`).

use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use serde_json::Value;

use super::cloud::{self, Speech, SpeechError, read_transcription, suffix, transcription};
use super::settings::{Available, DictationEngine, DictationLanguage, Settings, SpeechProvider};
use crate::client::FondationClient;
use crate::logic::calls::DaemonCalls;
use crate::logic::fields::Fields;
use crate::logic::{percent, swift};
use crate::transport::{HttpTransport, read_capped};

pub(super) type Heard = Result<(String, Option<DictationLanguage>), SpeechError>;
pub(super) type HeardFuture<'a> = Pin<Box<dyn Future<Output = Heard> + Send + 'a>>;

pub(super) trait Engine: Send + Sync {
    fn transcribe<'a>(&'a self, s: Speech<'a>) -> HeardFuture<'a>;
}

/// In the order in which they are tried.
pub(super) type Engines = Vec<(DictationEngine, Box<dyn Engine>)>;

/// The provider itself, with the key of this device.
struct Provider {
    provider: SpeechProvider,
    model: String,
    key: String,
}

impl Engine for Provider {
    fn transcribe<'a>(&'a self, s: Speech<'a>) -> HeardFuture<'a> {
        let call = transcription(self.provider, &self.key, &self.model, s);
        Box::pin(async move {
            let (status, body) = cloud::send(call).await;
            read_transcription(self.provider, status, &body)
        })
    }
}

/// `POST /api/voice/transcribe` of the machine attached at the start.
struct Machine {
    client: Arc<FondationClient>,
    transport: Arc<HttpTransport>,
    query: Vec<(&'static str, String)>,
}

const TRANSCRIBE: Duration = Duration::from_secs(90);

impl Engine for Machine {
    fn transcribe<'a>(&'a self, s: Speech<'a>) -> HeardFuture<'a> {
        let mut query = self.query.clone();
        query.push(("language", s.language.wire().into()));
        let terms = &s.vocabulary[..s.vocabulary.len().min(100)];
        // In headers: an address would be too long.
        let vocabulary = percent::encode(&Value::from(terms).to_string(), "");
        let prompt = percent::encode(suffix(s.prompt, 400), "");
        let wav = s.wav.to_vec();
        let transport = Arc::clone(&self.transport);
        Box::pin(async move {
            let ask = async move {
                let answer = transport
                    .execute(|http, base| {
                        let mut r = http
                            .post(format!("{base}/api/voice/transcribe"))
                            .query(&query)
                            .timeout(TRANSCRIBE)
                            .header("Content-Type", "audio/wav")
                            .header("X-Fondation-Vocabulary", &vocabulary);
                        if !prompt.is_empty() {
                            r = r.header("X-Fondation-Prompt", &prompt);
                        }
                        Ok(r.body(wav.clone()))
                    })
                    .await?;
                let status = answer.status().as_u16();
                Ok((status, read_capped(answer, 1 << 20).await?.to_vec()))
            };
            let answer = self.client.authed_on(&self.transport, ask).await;
            read_machine(answer.unwrap_or_default())
        })
    }
}

fn read_machine((status, body): (u16, Vec<u8>)) -> Heard {
    match status {
        200 => {}
        401 | 403 | 412 => return Err(SpeechError::RejectedKey),
        s => return Err(SpeechError::Unavailable(s)),
    }
    let v: Value = serde_json::from_slice(&body).map_err(|_| SpeechError::BadResponse)?;
    let text = v["text"].as_str().ok_or(SpeechError::BadResponse)?;
    let language = v["language"].as_str();
    Ok((text.into(), language.and_then(DictationLanguage::from_code)))
}

/// `GET /api/voice/status`.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct MachineVoice {
    /// The recognition of the machine works.
    pub speech: bool,
    /// A Whisper model is there.
    pub model: bool,
    /// Providers whose key it has.
    pub keys: Vec<String>,
}

/// `None`: no machine.
pub(super) async fn machine_voice(c: &dyn DaemonCalls, timeout_ms: u64) -> Option<MachineVoice> {
    let a = c
        .call("GET", "/api/voice/status".into(), None, timeout_ms)
        .await;
    if a.status != 200 {
        return None;
    }
    let o = swift::json_object(&a.body)?;
    let f = Fields(&o);
    let cloud = f.object("cloud")?;
    Some(MachineVoice {
        speech: f.object("apple")?.flag("available")?,
        model: f.object("whisper")?.text("model").is_some() && f.flag("helper")?,
        keys: cloud
            .0
            .iter()
            .filter(|(_, v)| **v == Value::Bool(true))
            .map(|(k, _)| k.clone())
            .collect(),
    })
}

/// What a dictation can use.
pub(super) struct Reach {
    pub client: Arc<FondationClient>,
    pub transport: Option<Arc<HttpTransport>>,
    pub machine: Option<MachineVoice>,
    /// Of the chosen provider, on this device.
    pub key: Option<String>,
    /// The system recognizes speech, and the user allows it.
    pub device: bool,
}

impl Reach {
    fn machine_has_key(&self, s: &Settings) -> bool {
        let m = self.machine.as_ref();
        m.is_some_and(|m| m.keys.iter().any(|k| k == s.provider.wire()))
    }

    pub fn available(&self, s: &Settings) -> Available {
        let m = self.machine.as_ref();
        let model = m.is_some_and(|m| m.model);
        Available {
            device: self.device,
            network: true,
            machine: if s.machine_engine == "apple" {
                m.is_some_and(|m| m.speech)
            } else {
                model
            },
            local_model: model,
            cloud_key: self.key.is_some() || self.machine_has_key(s),
        }
    }

    /// Those of `order` that take segments: all but the one of the device.
    pub fn engines(&self, order: &[DictationEngine], s: &Settings) -> Engines {
        let machine = |query: Vec<(&'static str, String)>| {
            let transport = self.transport.clone()?;
            let client = Arc::clone(&self.client);
            Some(Box::new(Machine {
                client,
                transport,
                query,
            }) as Box<dyn Engine>)
        };
        order
            .iter()
            .filter_map(|kind| {
                let engine = match kind {
                    DictationEngine::Device => None,
                    DictationEngine::Local => machine(vec![("engine", "whisper".into())]),
                    DictationEngine::Machine => machine(vec![("engine", s.machine_engine.clone())]),
                    DictationEngine::Cloud => match &self.key {
                        Some(key) => Some(Box::new(Provider {
                            provider: s.provider,
                            model: s.model.clone(),
                            key: key.clone(),
                        }) as Box<dyn Engine>),
                        None => {
                            let mut query = vec![
                                ("engine", "cloud".into()),
                                ("provider", s.provider.wire().into()),
                            ];
                            if !s.model.is_empty() {
                                query.push(("model", s.model.clone()));
                            }
                            machine(query)
                        }
                    },
                };
                Some((*kind, engine?))
            })
            .collect()
    }
}
