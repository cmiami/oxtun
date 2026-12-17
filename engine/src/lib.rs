// SPDX-License-Identifier: MIT

//! Oxtun's WireGuard engine.
//!
//! A thin C ABI (see `include/oxtun_engine.h`) around Mullvad's GotaTun:
//! the Swift packet tunnel extension hands over a utun file descriptor and a
//! JSON configuration, and everything on the packet path stays in Rust.

pub mod config;
mod engine;
pub mod ffi;
mod health;
mod logger;
mod udp;
pub mod utun;

pub use ffi::*;
