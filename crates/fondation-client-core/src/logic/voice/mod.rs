//! VOICE: dictation and read aloud (`FondationSpeech`, `HostedSpeech.swift`, `ReadAloudBar.swift`,
//! `VoiceController`). The app opens the microphone, runs the speech recognition and the voices of
//! the system, and plays sound; the rest is here: cutting the audio, the engines and their
//! fallbacks, the text, the journal that never loses a word, and what the user is told.

pub mod aloud;
mod audio;
pub mod cloud;
pub mod dictation;
mod engine;
pub mod journal;
pub mod microphone;
pub mod segments;
pub mod settings;
pub mod take;
#[cfg(test)]
mod tests;
pub mod text;
pub mod wave;
