//! SETTINGS: stored keys, themes and accent math, and the rules of the settings pages.

pub mod accent;
pub mod follow_up;
pub mod github_app;
pub mod import;
pub mod kv_sync;
pub mod launch;
pub mod mobile_home;
pub mod mobile_shell;
pub mod page_notes;
pub mod pages;
pub mod policy;
pub mod prefs;
pub mod provider_rows;
pub mod providers;
pub mod registry;
mod registry_apps;
mod registry_machine;
mod registry_shared;
pub mod row_layout;
pub mod scoped;
pub mod search_terms;
pub mod server_settings;
pub mod sidebar_rows;
pub mod storage_notice;
pub mod theme;
pub mod theme_files;
pub mod title_model;
pub mod tool_calls;

pub use registry::{
    SettingAccess, SettingPlatform, SettingScope, SettingSpec, SettingStorage, SettingType,
    SettingValue,
};
