// SPDX-License-Identifier: MIT

//! The C ABI declared in `include/oxtun_engine.h`.
//!
//! Every entry point tolerates null arguments and contains panics: unwinding
//! into Swift would be undefined behaviour.

use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard};

use crate::engine::Engine;
use crate::logger;

/// Opaque to C. The pointer is a registry key and is never dereferenced, so
/// a stale or forged handle is an error rather than a use-after-free.
#[repr(C)]
pub struct OxtunEngine {
    _opaque: [u8; 0],
}

static ENGINES: LazyLock<Mutex<HashMap<usize, Arc<Engine>>>> = LazyLock::new(Mutex::default);
// Starts well away from null and never repeats, so handles are not reused.
static NEXT_HANDLE: AtomicUsize = AtomicUsize::new(0x1000);

const VERSION: &CStr = match CStr::from_bytes_with_nul(
    concat!(
        "oxtun-engine ",
        env!("CARGO_PKG_VERSION"),
        " (gotatun 0.11.0)\0"
    )
    .as_bytes(),
) {
    Ok(version) => version,
    Err(_) => panic!("version string contains a NUL"),
};

fn engines() -> MutexGuard<'static, HashMap<usize, Arc<Engine>>> {
    ENGINES.lock().unwrap_or_else(|e| e.into_inner())
}

fn lookup(handle: *mut OxtunEngine) -> Option<Arc<Engine>> {
    engines().get(&(handle as usize)).cloned()
}

/// Run `body`, turning a panic into `fallback`.
fn guarded<T>(fallback: T, body: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(body)).unwrap_or(fallback)
}

/// `guarded` for the calls that report a message.
fn guarded_result<T>(body: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    guarded(Err("internal error (panic) in the engine".into()), body)
}

fn to_c_string(text: &str) -> *mut c_char {
    let bytes: Vec<u8> = text.bytes().filter(|&b| b != 0).collect();
    CString::new(bytes).map_or(ptr::null_mut(), CString::into_raw)
}

/// # Safety
/// `error_out` must be null or valid for writing one pointer.
unsafe fn set_error(error_out: *mut *mut c_char, message: &str) {
    if !error_out.is_null() {
        // SAFETY: guaranteed by the caller.
        unsafe { *error_out = to_c_string(message) };
    }
}

/// # Safety
/// `text` must be null or a NUL-terminated string valid for the call.
unsafe fn borrow_str<'a>(text: *const c_char, what: &str) -> Result<&'a str, String> {
    if text.is_null() {
        return Err(format!("{what} is NULL"));
    }
    // SAFETY: guaranteed by the caller.
    unsafe { CStr::from_ptr(text) }
        .to_str()
        .map_err(|_| format!("{what} is not valid UTF-8"))
}

/// Run `operation` on the engine behind `handle`, containing panics.
fn with_engine<T>(
    handle: *mut OxtunEngine,
    operation: impl FnOnce(&Engine) -> Result<T, String>,
) -> Result<T, String> {
    let outcome = guarded_result(|| {
        let engine = lookup(handle).ok_or("engine handle is NULL or has been stopped")?;
        operation(&engine)
    });
    if let Err(message) = &outcome {
        tracing::error!("{message}");
    }
    outcome
}

fn status(outcome: &Result<(), String>) -> i32 {
    if outcome.is_ok() { 0 } else { -1 }
}

/// Install the process-wide log sink.
///
/// # Safety
/// `callback` must be null or a function that may be called from any thread
/// with `context` for the rest of the process.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn oxtun_set_logger(
    callback: Option<logger::LogFn>,
    context: *mut c_void,
    max_level: i32,
) {
    guarded((), || logger::set(callback, context, max_level));
}

/// A static version string; must not be freed.
#[unsafe(no_mangle)]
pub extern "C" fn oxtun_version() -> *const c_char {
    VERSION.as_ptr()
}

/// Start a WireGuard device on `tun_fd`.
///
/// # Safety
/// `config_json` must be null or a NUL-terminated string; `error_out` must be
/// null or valid for writing one pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn oxtun_start(
    config_json: *const c_char,
    tun_fd: i32,
    error_out: *mut *mut c_char,
) -> *mut OxtunEngine {
    if !error_out.is_null() {
        // SAFETY: guaranteed by the caller.
        unsafe { *error_out = ptr::null_mut() };
    }
    let outcome = guarded_result(|| {
        logger::install();
        // SAFETY: guaranteed by the caller.
        let config = unsafe { borrow_str(config_json, "config_json") }?;
        let engine = Arc::new(Engine::start(config, tun_fd)?);
        let handle = NEXT_HANDLE.fetch_add(0x10, Ordering::Relaxed);
        engines().insert(handle, engine);
        Ok(handle)
    });
    match outcome {
        Ok(handle) => handle as *mut OxtunEngine,
        Err(message) => {
            tracing::error!("oxtun_start failed: {message}");
            // SAFETY: guaranteed by the caller.
            unsafe { set_error(error_out, &message) };
            ptr::null_mut()
        }
    }
}

/// Apply a full `EngineConfig`, keeping the sessions of unchanged peers.
///
/// # Safety
/// `config_json` must be null or a NUL-terminated string; `error_out` must be
/// null or valid for writing one pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn oxtun_reconfigure(
    engine: *mut OxtunEngine,
    config_json: *const c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    if !error_out.is_null() {
        // SAFETY: guaranteed by the caller.
        unsafe { *error_out = ptr::null_mut() };
    }
    let outcome = with_engine(engine, |engine| {
        // SAFETY: guaranteed by the caller.
        let config = unsafe { borrow_str(config_json, "config_json") }?;
        engine.reconfigure(config)
    });
    let (status, message) = match &outcome {
        Ok(None) => (0, None),
        Ok(Some(message)) => (1, Some(message)),
        Err(message) => (-1, Some(message)),
    };
    if let Some(message) = message {
        // SAFETY: guaranteed by the caller.
        unsafe { set_error(error_out, message) };
    }
    status
}

/// Statistics as an `EngineStats` document, or null if the engine has stopped.
#[unsafe(no_mangle)]
pub extern "C" fn oxtun_stats_json(engine: *mut OxtunEngine) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        lookup(engine)
            .and_then(|engine| engine.stats_json())
            .map_or(ptr::null_mut(), |stats| to_c_string(&stats))
    })
}

/// Rebind the UDP sockets and handshake again with every peer.
#[unsafe(no_mangle)]
pub extern "C" fn oxtun_rebind(engine: *mut OxtunEngine) -> i32 {
    status(&with_engine(engine, Engine::rebind))
}

/// Stop all tunnel activity but keep the configuration.
#[unsafe(no_mangle)]
pub extern "C" fn oxtun_suspend(engine: *mut OxtunEngine) -> i32 {
    status(&with_engine(engine, Engine::suspend))
}

/// Undo `oxtun_suspend` and handshake again.
#[unsafe(no_mangle)]
pub extern "C" fn oxtun_resume(engine: *mut OxtunEngine) -> i32 {
    status(&with_engine(engine, Engine::resume))
}

/// Stop the device and release the handle.
#[unsafe(no_mangle)]
pub extern "C" fn oxtun_stop(engine: *mut OxtunEngine) {
    guarded((), || {
        let removed = engines().remove(&(engine as usize));
        if let Some(engine) = removed {
            // Waits for a call still running on another thread, then stops.
            engine.stop();
        }
    });
}

/// Release a string returned by this library.
///
/// # Safety
/// `string` must be null or a pointer returned by this library that has not
/// been freed yet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn oxtun_string_free(string: *mut c_char) {
    if !string.is_null() {
        // SAFETY: guaranteed by the caller; the string came from
        // `CString::into_raw`.
        drop(unsafe { CString::from_raw(string) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn take(string: *mut c_char) -> String {
        assert!(!string.is_null());
        let text = unsafe { CStr::from_ptr(string) }
            .to_str()
            .unwrap()
            .to_owned();
        unsafe { oxtun_string_free(string) };
        text
    }

    #[test]
    fn version_names_the_pinned_gotatun() {
        let version = unsafe { CStr::from_ptr(oxtun_version()) }.to_str().unwrap();
        assert_eq!(
            version,
            format!(
                "oxtun-engine {} (gotatun 0.11.0)",
                env!("CARGO_PKG_VERSION")
            )
        );
        // The literal above must follow the lock file.
        let lock = include_str!("../Cargo.lock");
        assert!(lock.contains("name = \"gotatun\"\nversion = \"0.11.0\""));
    }

    #[test]
    fn null_arguments_are_errors_not_crashes() {
        let _turn = logger::sink_turn();
        unsafe {
            let none: *mut OxtunEngine = ptr::null_mut();
            oxtun_set_logger(None, ptr::null_mut(), 4);
            oxtun_string_free(ptr::null_mut());
            oxtun_stop(none);
            assert!(oxtun_stats_json(none).is_null());
            assert_eq!(oxtun_rebind(none), -1);
            assert_eq!(oxtun_suspend(none), -1);
            assert_eq!(oxtun_resume(none), -1);
            assert_eq!(oxtun_reconfigure(none, ptr::null(), ptr::null_mut()), -1);
            assert!(oxtun_start(ptr::null(), -1, ptr::null_mut()).is_null());

            let mut error: *mut c_char = ptr::null_mut();
            assert!(oxtun_start(ptr::null(), 0, &mut error).is_null());
            assert_eq!(take(error), "config_json is NULL");

            let mut error: *mut c_char = ptr::null_mut();
            assert_eq!(oxtun_reconfigure(none, c"{}".as_ptr(), &mut error), -1);
            assert_eq!(take(error), "engine handle is NULL or has been stopped");

            // A handle that was never issued is rejected the same way.
            let forged = 0xdead_beef_usize as *mut OxtunEngine;
            assert!(oxtun_stats_json(forged).is_null());
            assert_eq!(oxtun_rebind(forged), -1);
            oxtun_stop(forged);
        }
    }

    #[test]
    fn start_reports_precise_errors() {
        let start = |config: &CStr, fd: i32| unsafe {
            let mut error = ptr::null_mut();
            assert!(oxtun_start(config.as_ptr(), fd, &mut error).is_null());
            take(error)
        };
        assert!(start(c"not json", 0).starts_with("config is not valid JSON"));
        assert_eq!(start(c"{}", 0), "private_key: missing");

        let valid = c"{\"private_key\":\"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=\"}";
        assert_eq!(start(valid, -1), "tun_fd -1 is not a file descriptor");
        assert!(start(valid, 1_000_000).starts_with("tun_fd 1000000 cannot be used"));

        let invalid_utf8 = c"\xff\xfe";
        assert_eq!(start(invalid_utf8, 0), "config_json is not valid UTF-8");
    }

    #[test]
    fn panics_do_not_cross_the_boundary() {
        assert_eq!(guarded(7, || panic!("contained")), 7);
    }
}
