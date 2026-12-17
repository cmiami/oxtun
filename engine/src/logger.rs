// SPDX-License-Identifier: MIT

//! Forwards `tracing` events (ours and GotaTun's) to the C log callback.
//!
//! A process can install a global `tracing` subscriber only once, so the
//! subscriber is fixed and the sink behind it is what `oxtun_set_logger`
//! swaps.
//!
//! Every line crosses into the host, some of them from the packet path, so
//! identical lines at info level and above are collapsed: the first one goes
//! through, repeats within `REPEAT_WINDOW` are counted, and the count is
//! reported when the window ends.

use std::collections::HashMap;
use std::ffi::{CString, c_char, c_void};
use std::fmt::{self, Write as _};
use std::sync::atomic::{AtomicI32, AtomicU64, Ordering};
use std::sync::{LazyLock, Mutex, Once, RwLock};
use std::time::{Duration, Instant};

use tracing::field::{Field, Visit};
use tracing::span::{Attributes, Id, Record};
use tracing::{Event, Level, Metadata, Subscriber};

pub type LogFn = unsafe extern "C" fn(context: *mut c_void, level: i32, message: *const c_char);

const LEVEL_ERROR: i32 = 0;
const LEVEL_WARN: i32 = 1;
const LEVEL_INFO: i32 = 2;
const LEVEL_TRACE: i32 = 4;
const DISABLED: i32 = -1;

/// How long repeats of a line are counted instead of forwarded.
pub const REPEAT_WINDOW: Duration = Duration::from_secs(30);
/// Distinct lines remembered at once; beyond this, lines pass unmerged.
const REPEAT_CAPACITY: usize = 256;

#[derive(Clone, Copy)]
struct Sink {
    callback: LogFn,
    /// The caller's context pointer; only ever handed back to the callback.
    context: usize,
}

static SINK: RwLock<Option<Sink>> = RwLock::new(None);
static MAX_LEVEL: AtomicI32 = AtomicI32::new(DISABLED);
static INSTALL: Once = Once::new();
static REPEATS: LazyLock<Mutex<HashMap<String, Repeat>>> = LazyLock::new(Mutex::default);
/// Panics on the engine's own threads; see `engine_panics`.
static ENGINE_PANICS: AtomicU64 = AtomicU64::new(0);
static ENGINE_PANICKED: tokio::sync::Notify = tokio::sync::Notify::const_new();

/// The engine runtime's thread name, which the panic hook looks for.
pub const ENGINE_THREAD: &str = "oxtun-engine";

struct Repeat {
    level: i32,
    since: Instant,
    suppressed: u64,
}

/// Replace the log sink. `None` (or a negative level) turns logging off.
pub fn set(callback: Option<LogFn>, context: *mut c_void, max_level: i32) {
    let sink = callback.map(|callback| Sink {
        callback,
        context: context as usize,
    });
    let level = if sink.is_some() {
        max_level.min(LEVEL_TRACE)
    } else {
        DISABLED
    };

    *SINK.write().unwrap_or_else(|e| e.into_inner()) = sink;
    MAX_LEVEL.store(level.max(DISABLED), Ordering::Relaxed);

    install();
    // Call sites cache whether they are enabled; the level just changed.
    tracing::callsite::rebuild_interest_cache();
}

/// Install the forwarding subscriber as the process default, once.
pub fn install() {
    INSTALL.call_once(|| {
        // Fails only if the host process installed its own subscriber first,
        // in which case that one keeps receiving the events.
        let _ = tracing::subscriber::set_global_default(Forwarder);

        // catch_unwind keeps a panic from crossing into the host but loses
        // what it said. The message and location are code, not data: nothing
        // in this crate or GotaTun formats key material (their key types have
        // no Debug output). The line goes whole to the sink, whose host
        // redacts it; release builds print nothing to stderr, past the host.
        let previous = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            if std::thread::current().name() == Some(ENGINE_THREAD) {
                ENGINE_PANICS.fetch_add(1, Ordering::Relaxed);
                ENGINE_PANICKED.notify_waiters();
            }
            let payload = info.payload();
            let message = payload
                .downcast_ref::<&str>()
                .copied()
                .or_else(|| payload.downcast_ref::<String>().map(String::as_str))
                .unwrap_or("(no message)");
            let mut text = format!("oxtun_engine: panic: {message}");
            if let Some(location) = info.location() {
                let _ = write!(text, " at {}:{}", location.file(), location.line());
            }
            emit(LEVEL_ERROR, text);
            if cfg!(debug_assertions) {
                previous(info);
            }
        }));
    });
}

/// How many panics have happened on engine runtime threads. A panic there
/// may have ended one of the device's tasks without anybody noticing.
pub fn engine_panics() -> u64 {
    ENGINE_PANICS.load(Ordering::Relaxed)
}

/// Resolves at the next panic on an engine runtime thread.
pub async fn engine_panicked() {
    ENGINE_PANICKED.notified().await;
}

/// Hand one finished line to the sink.
fn emit(level: i32, text: String) {
    let sink = *SINK.read().unwrap_or_else(|e| e.into_inner());
    let Some(sink) = sink else { return };
    if level > MAX_LEVEL.load(Ordering::Relaxed) {
        return;
    }
    // A NUL would truncate the message on the C side.
    let bytes: Vec<u8> = text
        .into_bytes()
        .into_iter()
        .map(|b| if b == 0 { b' ' } else { b })
        .collect();
    let line = CString::new(bytes).unwrap_or_default();
    // SAFETY: the callback and context were supplied together through
    // `oxtun_set_logger`, whose contract is that they stay valid for the
    // life of the process and may be used from any thread.
    unsafe { (sink.callback)(sink.context as *mut c_void, level, line.as_ptr()) };
}

fn repeat_summary(text: &str, repeat: &Repeat) -> String {
    format!(
        "{text} (repeated {} more times in {} s)",
        repeat.suppressed,
        REPEAT_WINDOW.as_secs()
    )
}

/// Forward `text`, unless the same line already went out within the window.
fn emit_merged(level: i32, text: String, now: Instant) {
    let mut summary = None;
    {
        let mut repeats = REPEATS.lock().unwrap_or_else(|e| e.into_inner());
        let room = repeats.len() < REPEAT_CAPACITY;
        match repeats.get_mut(&text) {
            Some(repeat) if now.duration_since(repeat.since) < REPEAT_WINDOW => {
                repeat.suppressed += 1;
                return;
            }
            Some(repeat) => {
                if repeat.suppressed > 0 {
                    summary = Some(repeat_summary(&text, repeat));
                }
                *repeat = Repeat {
                    level,
                    since: now,
                    suppressed: 0,
                };
            }
            None if room => {
                repeats.insert(
                    text.clone(),
                    Repeat {
                        level,
                        since: now,
                        suppressed: 0,
                    },
                );
            }
            None => {}
        }
    }
    // The sink is called without the lock held.
    if let Some(summary) = summary {
        emit(level, summary);
    }
    emit(level, text);
}

/// Report the repeat counts of windows that have ended, and forget them.
/// A flood that simply stops would otherwise never get its count.
pub fn flush_repeats() {
    flush_repeats_at(Instant::now());
}

fn flush_repeats_at(now: Instant) {
    let mut summaries = Vec::new();
    {
        let mut repeats = REPEATS.lock().unwrap_or_else(|e| e.into_inner());
        repeats.retain(|text, repeat| {
            let ended = now.duration_since(repeat.since) >= REPEAT_WINDOW;
            if ended && repeat.suppressed > 0 {
                summaries.push((repeat.level, repeat_summary(text, repeat)));
            }
            !ended
        });
    }
    for (level, summary) in summaries {
        emit(level, summary);
    }
}

/// The sink is process-wide, so unit tests that install one take turns.
#[cfg(test)]
pub fn sink_turn() -> std::sync::MutexGuard<'static, ()> {
    static TURN: Mutex<()> = Mutex::new(());
    TURN.lock().unwrap_or_else(|e| e.into_inner())
}

/// Lets a hot path log a recurring failure at most once per `REPEAT_WINDOW`
/// without formatting anything in between.
pub struct Throttle {
    started: Instant,
    /// Milliseconds after `started` at which the next line may go out.
    next: AtomicU64,
    suppressed: AtomicU64,
}

impl Throttle {
    pub fn new() -> Self {
        Self {
            started: Instant::now(),
            next: AtomicU64::new(0),
            suppressed: AtomicU64::new(0),
        }
    }

    /// `Some(n)` if the caller should log now, where `n` failures went
    /// unreported since the last line.
    pub fn pass(&self) -> Option<u64> {
        let now = self.started.elapsed().as_millis() as u64;
        let next = self.next.load(Ordering::Relaxed);
        let window = REPEAT_WINDOW.as_millis() as u64;
        if now >= next
            && self
                .next
                .compare_exchange(next, now + window, Ordering::Relaxed, Ordering::Relaxed)
                .is_ok()
        {
            Some(self.suppressed.swap(0, Ordering::Relaxed))
        } else {
            self.suppressed.fetch_add(1, Ordering::Relaxed);
            None
        }
    }

    /// Forget the current window, so the next failure is logged at once.
    pub fn reset(&self) {
        self.next.store(0, Ordering::Relaxed);
        self.suppressed.store(0, Ordering::Relaxed);
    }
}

pub fn level_number(level: &Level) -> i32 {
    match *level {
        Level::ERROR => 0,
        Level::WARN => 1,
        Level::INFO => 2,
        Level::DEBUG => 3,
        Level::TRACE => 4,
    }
}

struct Forwarder;

impl Subscriber for Forwarder {
    fn enabled(&self, metadata: &Metadata<'_>) -> bool {
        // Spans carry no message of their own; skipping them keeps GotaTun's
        // instrumented hot paths free.
        metadata.is_event() && level_number(metadata.level()) <= MAX_LEVEL.load(Ordering::Relaxed)
    }

    fn new_span(&self, _: &Attributes<'_>) -> Id {
        Id::from_u64(1)
    }

    fn record(&self, _: &Id, _: &Record<'_>) {}

    fn record_follows_from(&self, _: &Id, _: &Id) {}

    fn enter(&self, _: &Id) {}

    fn exit(&self, _: &Id) {}

    fn event(&self, event: &Event<'_>) {
        let metadata = event.metadata();
        let mut line = Line::new(metadata.target());
        event.record(&mut line);
        let mut level = level_number(metadata.level());

        // GotaTun reports every packet for a peer without an endpoint as an
        // error. It is a configuration state, not a fault.
        if level == LEVEL_ERROR && line.text == "gotatun::device: No endpoint" {
            level = LEVEL_WARN;
            line.text = "gotatun::device: dropping packets for a peer that has no endpoint".into();
        }

        let text = line.into_text();
        if level <= LEVEL_INFO {
            emit_merged(level, text, Instant::now());
        } else {
            // Debug and trace are asked for to see timing; keep every line.
            emit(level, text);
        }
    }
}

/// Renders an event as `target: message key=value ...`.
struct Line {
    text: String,
    fields: String,
}

impl Line {
    fn new(target: &str) -> Self {
        Self {
            text: format!("{target}: "),
            fields: String::new(),
        }
    }

    fn into_text(mut self) -> String {
        self.text.push_str(&self.fields);
        self.text
    }
}

impl Visit for Line {
    fn record_debug(&mut self, field: &Field, value: &dyn fmt::Debug) {
        if field.name() == "message" {
            let _ = write!(self.text, "{value:?}");
        } else {
            let _ = write!(self.fields, " {}={value:?}", field.name());
        }
    }

    fn record_str(&mut self, field: &Field, value: &str) {
        if field.name() == "message" {
            self.text.push_str(value);
        } else {
            let _ = write!(self.fields, " {}={value}", field.name());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn levels_map_to_the_header_numbers() {
        assert_eq!(level_number(&Level::ERROR), 0);
        assert_eq!(level_number(&Level::WARN), 1);
        assert_eq!(level_number(&Level::INFO), 2);
        assert_eq!(level_number(&Level::DEBUG), 3);
        assert_eq!(level_number(&Level::TRACE), 4);
    }

    static SEEN: Mutex<Vec<(i32, String)>> = Mutex::new(Vec::new());

    unsafe extern "C" fn collect(_: *mut c_void, level: i32, message: *const c_char) {
        let text = unsafe { std::ffi::CStr::from_ptr(message) }
            .to_string_lossy()
            .into_owned();
        SEEN.lock().unwrap().push((level, text));
    }

    fn seen(marker: &str) -> Vec<(i32, String)> {
        let seen = SEEN.lock().unwrap();
        seen.iter()
            .filter(|(_, l)| l.contains(marker))
            .cloned()
            .collect()
    }

    #[test]
    fn nul_bytes_do_not_truncate() {
        let _turn = sink_turn();
        set(Some(collect), std::ptr::null_mut(), LEVEL_TRACE);
        emit(LEVEL_INFO, "nul-test a\0b".into());
        assert_eq!(seen("nul-test"), [(LEVEL_INFO, "nul-test a b".to_owned())]);
    }

    #[test]
    fn repeated_lines_are_counted_not_forwarded() {
        let _turn = sink_turn();
        set(Some(collect), std::ptr::null_mut(), LEVEL_TRACE);
        let start = Instant::now();
        for _ in 0..200 {
            emit_merged(LEVEL_WARN, "flood-test same line".into(), start);
        }
        emit_merged(LEVEL_WARN, "flood-test other line".into(), start);
        assert_eq!(seen("flood-test").len(), 2);

        // Nothing is reported while the window is open.
        flush_repeats_at(start + REPEAT_WINDOW / 2);
        assert_eq!(seen("flood-test").len(), 2);

        // The next occurrence after the window carries the count.
        emit_merged(
            LEVEL_WARN,
            "flood-test same line".into(),
            start + REPEAT_WINDOW,
        );
        let lines = seen("flood-test");
        assert_eq!(lines.len(), 4);
        assert_eq!(
            lines[2],
            (
                LEVEL_WARN,
                "flood-test same line (repeated 199 more times in 30 s)".into()
            )
        );

        // A flood that stops is reported by the flush, once.
        emit_merged(
            LEVEL_WARN,
            "flood-test same line".into(),
            start + REPEAT_WINDOW,
        );
        flush_repeats_at(start + REPEAT_WINDOW * 2);
        flush_repeats_at(start + REPEAT_WINDOW * 3);
        let lines = seen("flood-test");
        assert_eq!(lines.len(), 5);
        assert!(lines[4].1.ends_with("(repeated 1 more times in 30 s)"));
    }

    #[test]
    fn throttle_passes_once_per_window() {
        let throttle = Throttle::new();
        assert_eq!(throttle.pass(), Some(0));
        assert_eq!(throttle.pass(), None);
        assert_eq!(throttle.pass(), None);
        throttle.next.store(0, Ordering::Relaxed);
        assert_eq!(throttle.pass(), Some(2));
        throttle.reset();
        assert_eq!(throttle.pass(), Some(0));
    }

    #[test]
    fn panics_are_logged_with_their_message_and_place() {
        let _turn = sink_turn();
        set(Some(collect), std::ptr::null_mut(), LEVEL_TRACE);
        let before = engine_panics();
        let outcome = std::thread::Builder::new()
            .name(ENGINE_THREAD.into())
            .spawn(|| panic!("hook-test {}", 42))
            .unwrap()
            .join();
        assert!(outcome.is_err());
        assert_eq!(engine_panics(), before + 1);
        let lines = seen("hook-test");
        assert_eq!(lines.len(), 1);
        assert_eq!(lines[0].0, LEVEL_ERROR);
        assert!(
            lines[0]
                .1
                .starts_with("oxtun_engine: panic: hook-test 42 at ")
        );
        assert!(lines[0].1.contains("logger.rs:"));
    }
}
