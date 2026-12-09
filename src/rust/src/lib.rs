use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, SystemTime};

use extendr_api::prelude::*;
use sentry::protocol::{Log, LogAttribute, LogLevel, Map, SpanStatus, Value};
use sentry::{
    ClientInitGuard, ClientOptions, Hub, Level, Scope, TransactionContext, TransactionOrSpan,
};

static SENTRY_GUARD: OnceLock<Mutex<Option<ClientInitGuard>>> = OnceLock::new();
static SENTRY_LOGS_ENABLED: AtomicBool = AtomicBool::new(false);
/// The process that started the client. 0 while no client was started.
static SENTRY_INIT_PID: AtomicU32 = AtomicU32::new(0);

#[extendr]
#[derive(Clone)]
struct SentrySpan(TransactionOrSpan);

fn sentry_guard() -> &'static Mutex<Option<ClientInitGuard>> {
    SENTRY_GUARD.get_or_init(|| Mutex::new(None))
}

/// Whether this process started the client.
///
/// A forked child (`parallel::mclapply`, `parallel::mcparallel`) inherits the client, but not its
/// transport thread and not the state of its locks. Sending, flushing or closing from the child can
/// block until the shutdown timeout or deadlock, so the child treats the client as not started.
fn in_init_process() -> bool {
    SENTRY_INIT_PID.load(Ordering::Relaxed) == std::process::id()
}

fn parse_level(level: &str) -> Level {
    match level.to_ascii_lowercase().as_str() {
        "debug" => Level::Debug,
        "info" => Level::Info,
        "warning" | "warn" => Level::Warning,
        "error" => Level::Error,
        "fatal" => Level::Fatal,
        _ => Level::Info,
    }
}

fn parse_log_level(level: &str) -> LogLevel {
    match level.to_ascii_lowercase().as_str() {
        "trace" => LogLevel::Trace,
        "debug" => LogLevel::Debug,
        "info" => LogLevel::Info,
        "warning" | "warn" => LogLevel::Warn,
        "error" => LogLevel::Error,
        "fatal" => LogLevel::Fatal,
        _ => LogLevel::Info,
    }
}

fn non_empty_string(value: Option<String>) -> Option<String> {
    value.and_then(|value| {
        let trimmed = value.trim();
        if trimmed.is_empty() {
            None
        } else {
            Some(trimmed.to_owned())
        }
    })
}

/// Initialize the global Sentry client.
#[extendr]
fn sentry_init(
    dsn: &str,
    environment: Option<String>,
    release: Option<String>,
    debug: bool,
    shutdown_timeout_ms: i32,
    traces_sample_rate: f64,
    enable_logs: bool,
) -> bool {
    let mut options = ClientOptions::default();
    options.environment = environment.map(Into::into);
    options.release = release.map(Into::into);
    options.debug = debug;
    options.shutdown_timeout = Duration::from_millis(shutdown_timeout_ms.max(0) as u64);
    options.traces_sample_rate = traces_sample_rate as f32;
    options.enable_logs = enable_logs;

    let mut guard_slot = sentry_guard().lock().unwrap();
    if let Some(guard) = guard_slot.take() {
        if in_init_process() {
            guard.close(None);
        } else {
            // Closing the client a forked child inherited waits for a transport thread that does not
            // exist in the child. The child starts its own client instead.
            std::mem::forget(guard);
        }
    }

    let guard = sentry::init((dsn, options));
    let enabled = guard.is_enabled();
    SENTRY_LOGS_ENABLED.store(enabled && enable_logs, Ordering::Relaxed);
    SENTRY_INIT_PID.store(std::process::id(), Ordering::Relaxed);
    *guard_slot = Some(guard);
    enabled
}

/// Report whether the global Sentry client is enabled.
#[extendr]
fn sentry_enabled() -> bool {
    if !in_init_process() {
        return false;
    }
    sentry_guard()
        .lock()
        .unwrap()
        .as_ref()
        .map(ClientInitGuard::is_enabled)
        .unwrap_or(false)
}

/// Report whether the global Sentry client is enabled for structured logs.
#[extendr]
fn sentry_logs_enabled() -> bool {
    sentry_enabled() && SENTRY_LOGS_ENABLED.load(Ordering::Relaxed)
}

/// Capture a Sentry message at the requested level, grouped by `fingerprint` when given.
#[extendr]
fn sentry_capture_message_with_fingerprint(
    message: &str,
    level: &str,
    fingerprint: Nullable<Strings>,
) -> String {
    if !in_init_process() {
        return String::new();
    }
    let level = parse_level(level);
    match fingerprint {
        Nullable::Null => sentry::capture_message(message, level).to_string(),
        Nullable::NotNull(fingerprint) => {
            let parts: Vec<&str> = fingerprint.iter().map(|part| part.as_ref()).collect();
            sentry::with_scope(
                |scope| scope.set_fingerprint(Some(&parts)),
                || sentry::capture_message(message, level),
            )
            .to_string()
        }
    }
}

/// Capture a structured Sentry log.
#[extendr]
fn sentry_capture_log(
    level: &str,
    message: &str,
    logger: Option<String>,
    caller: Option<String>,
) -> bool {
    if !sentry_logs_enabled() {
        return false;
    }

    let mut attributes = Map::new();

    if let Some(logger) = non_empty_string(logger) {
        attributes.insert("logger.name".to_owned(), LogAttribute(Value::from(logger)));
    }

    if let Some(caller) = non_empty_string(caller) {
        attributes.insert(
            "code.function".to_owned(),
            LogAttribute(Value::from(caller)),
        );
    }

    let log = Log {
        level: parse_log_level(level),
        body: message.to_owned(),
        trace_id: None,
        timestamp: SystemTime::now(),
        severity_number: None,
        attributes,
    };

    Hub::current().capture_log(log);
    true
}

/// Flush pending Sentry envelopes.
#[extendr]
fn sentry_flush(timeout_ms: Option<i32>) -> bool {
    if !in_init_process() {
        return false;
    }
    let timeout = timeout_ms.map(|ms| Duration::from_millis(ms.max(0) as u64));
    sentry_guard()
        .lock()
        .unwrap()
        .as_ref()
        .map(|guard| guard.flush(timeout))
        .unwrap_or(false)
}

/// Close the global Sentry client.
#[extendr]
fn sentry_close(timeout_ms: Option<i32>) -> bool {
    if !in_init_process() {
        return false;
    }
    let timeout = timeout_ms.map(|ms| Duration::from_millis(ms.max(0) as u64));
    let mut guard_slot = sentry_guard().lock().unwrap();
    SENTRY_LOGS_ENABLED.store(false, Ordering::Relaxed);
    guard_slot
        .take()
        .map(|guard| guard.close(timeout))
        .unwrap_or(false)
}

/// Start a transaction, optionally continuing an inbound `sentry-trace` header.
#[extendr]
fn sentry_transaction_start(name: &str, op: &str, sentry_trace: Option<String>) -> SentrySpan {
    let ctx = match sentry_trace.as_deref().filter(|trace| !trace.is_empty()) {
        Some(trace) => TransactionContext::continue_from_headers(name, op, [("sentry-trace", trace)]),
        None => TransactionContext::new(name, op),
    };

    if in_init_process() {
        SentrySpan(sentry::start_transaction(ctx).into())
    } else {
        // A hub without a client starts an unsampled transaction that is never sent.
        let hub = Hub::new(None, Arc::new(Scope::default()));
        SentrySpan(hub.start_transaction(ctx).into())
    }
}

/// Start a child span from an existing transaction or span.
#[extendr]
fn sentry_span_start_child(parent: &SentrySpan, op: &str, description: &str) -> SentrySpan {
    SentrySpan(parent.0.start_child(op, description).into())
}

/// Set the active span on the current Sentry scope.
#[extendr]
fn sentry_set_current_span(span: &SentrySpan) {
    sentry::configure_scope(|scope| scope.set_span(Some(span.0.clone())));
}

/// Clear the active span from the current Sentry scope.
#[extendr]
fn sentry_clear_current_span() {
    sentry::configure_scope(|scope| scope.set_span(None));
}

/// The span on the current scope, or `NULL` when there is none.
///
/// Without a started client there is never a current span: the Rust SDK only changes the scope
/// while a client is bound. The scope belongs to the thread's hub, as in the Rust SDK. R runs on one thread, so this is the
/// span of the work the process runs now. It is only right while the process runs one piece of work
/// at a time: code that interleaves work through `later` or `promises` sees whichever span was set last.
/// @export
#[extendr]
fn sentry_current_span() -> Nullable<SentrySpan> {
    match sentry::configure_scope(|scope| scope.get_span()) {
        Some(span) => Nullable::NotNull(SentrySpan(span)),
        None => Nullable::Null,
    }
}

/// Set the status of a span or transaction.
///
/// `status` is a Sentry span status such as `ok`, `invalid_argument` or `internal_error`.
/// @export
#[extendr]
fn sentry_span_set_status(span: &SentrySpan, status: &str) -> extendr_api::Result<()> {
    let status: SpanStatus = status
        .parse()
        .map_err(|_| Error::Other(format!("Unknown Sentry span status '{status}'.")))?;
    span.0.set_status(status);
    Ok(())
}

/// Set the status of a span or transaction from an HTTP response status code.
///
/// Records the code as `http.response.status_code` and sets the span status unless one is set
/// already, with the mapping of sentry-tower.
#[extendr]
fn sentry_span_set_http_status(span: &SentrySpan, status_code: i32) {
    span.0
        .set_data("http.response.status_code", Value::from(status_code));
    if span.0.get_status().is_none() {
        span.0.set_status(map_http_status(status_code));
    }
}

/// Attach a value to a span or transaction.
///
/// `value` is a single string, number or logical.
/// @export
#[extendr]
fn sentry_span_set_data(span: &SentrySpan, key: &str, value: Robj) -> extendr_api::Result<()> {
    span.0.set_data(key, robj_to_value(&value)?);
    Ok(())
}

/// The `sentry-trace` header that continues the trace of a span in another process or service.
#[extendr]
fn sentry_span_trace_header(span: &SentrySpan) -> String {
    span.0
        .iter_headers()
        .find(|(name, _)| *name == "sentry-trace")
        .map(|(_, value)| value)
        .expect("the Rust SDK always yields a sentry-trace header")
}

/// Finish a transaction or span.
#[extendr]
fn sentry_span_finish(span: &SentrySpan) {
    match span.0.clone() {
        TransactionOrSpan::Transaction(transaction) => transaction.finish(),
        TransactionOrSpan::Span(child_span) => child_span.finish(),
    }
}

/// The mapping of sentry-tower (`sentry-tower/src/http.rs`).
fn map_http_status(status_code: i32) -> SpanStatus {
    match status_code {
        401 => SpanStatus::Unauthenticated,
        403 => SpanStatus::PermissionDenied,
        404 => SpanStatus::NotFound,
        429 => SpanStatus::ResourceExhausted,
        400..=499 => SpanStatus::InvalidArgument,
        501 => SpanStatus::Unimplemented,
        503 => SpanStatus::Unavailable,
        500..=599 => SpanStatus::InternalError,
        200..=299 => SpanStatus::Ok,
        _ => SpanStatus::UnknownError,
    }
}

fn robj_to_value(value: &Robj) -> extendr_api::Result<Value> {
    if value.len() != 1 {
        return Err(Error::Other(format!(
            "A Sentry span value must have length 1, not {}.",
            value.len()
        )));
    }
    if value.is_na() {
        return Err(Error::Other("A Sentry span value must not be NA.".to_owned()));
    }
    match value.rtype() {
        Rtype::Strings => Ok(Value::from(value.as_str().expect("a string of length 1"))),
        Rtype::Integers => Ok(Value::from(value.as_integer().expect("an integer of length 1"))),
        Rtype::Doubles => Ok(Value::from(value.as_real().expect("a double of length 1"))),
        Rtype::Logicals => Ok(Value::from(value.as_bool().expect("a logical of length 1"))),
        rtype => Err(Error::Other(format!(
            "A Sentry span value must be a string, number or logical, not {rtype:?}."
        ))),
    }
}

extendr_module! {
    mod sentry_sdk;
    fn sentry_init;
    fn sentry_enabled;
    fn sentry_logs_enabled;
    fn sentry_capture_message_with_fingerprint;
    fn sentry_capture_log;
    fn sentry_flush;
    fn sentry_close;
    fn sentry_transaction_start;
    fn sentry_span_start_child;
    fn sentry_set_current_span;
    fn sentry_clear_current_span;
    fn sentry_current_span;
    fn sentry_span_set_status;
    fn sentry_span_set_http_status;
    fn sentry_span_set_data;
    fn sentry_span_trace_header;
    fn sentry_span_finish;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn transaction() -> SentrySpan {
        let hub = Hub::new(None, Arc::new(Scope::default()));
        SentrySpan(
            hub.start_transaction(TransactionContext::new("POST /data/task/run", "http.server"))
                .into(),
        )
    }

    #[test]
    fn http_status_codes_map_like_sentry_tower() {
        assert_eq!(map_http_status(200), SpanStatus::Ok);
        assert_eq!(map_http_status(400), SpanStatus::InvalidArgument);
        assert_eq!(map_http_status(401), SpanStatus::Unauthenticated);
        assert_eq!(map_http_status(404), SpanStatus::NotFound);
        assert_eq!(map_http_status(409), SpanStatus::InvalidArgument);
        assert_eq!(map_http_status(500), SpanStatus::InternalError);
        assert_eq!(map_http_status(503), SpanStatus::Unavailable);
        assert_eq!(map_http_status(302), SpanStatus::UnknownError);
    }

    #[test]
    fn the_http_status_does_not_replace_a_status_set_before() {
        let span = transaction();
        span.0.set_status(SpanStatus::InternalError);

        sentry_span_set_http_status(&span, 400);

        assert_eq!(span.0.get_status(), Some(SpanStatus::InternalError));
    }

    #[test]
    fn the_http_status_sets_the_status_of_a_span_without_one() {
        let span = transaction();

        sentry_span_set_http_status(&span, 400);

        assert_eq!(span.0.get_status(), Some(SpanStatus::InvalidArgument));
    }
}
