//! `dsearch` engine library.
//!
//! The CLI binary is a thin wrapper around this crate. Desktop frontends (for
//! example the Tauri app under `ui/`) link against it directly instead of
//! shelling out to the binary.

pub mod adapters;
pub mod api;
pub mod application;
pub mod cli;
pub mod config;
pub mod domain;
pub mod error;
pub mod ipc;
pub mod platform;
pub mod ports;
