//! Bubble's Linux host. The protocol modules mirror `BubbleKit`; both sides
//! are held to `docs/vectors.json`.
pub mod client;
pub mod code;
pub mod audio;
pub mod camera;
pub mod capture;
pub mod clipboard;
pub mod desktop;
pub mod display;
pub mod fec;
pub mod files;
pub mod gamepad;
pub mod keys;
pub mod media;
pub mod messages;
pub mod noise;
pub mod place;
pub mod server;
pub mod shell;
pub mod udp;
pub mod video;
#[cfg(feature = "app")]
pub mod view;
