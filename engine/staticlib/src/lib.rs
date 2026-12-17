// SPDX-License-Identifier: MIT

//! Packages `oxtun-engine` as the static library `liboxtun_engine.a`.
//!
//! The `#[no_mangle]` functions of the engine crate are exported from this
//! archive; the re-export only makes the dependency explicit.

pub use engine::ffi::*;
