# Nothing listens on port 9 (discard), so the transport drops what it sends.
unreachable_dsn <- "https://public@127.0.0.1:9/1"

# The Rust SDK only keeps a current span while a client is started.
local_sentry_client <- function(env = parent.frame()) {
  stopifnot(sentry_initialize(unreachable_dsn, shutdown_timeout_ms = 0L))
  withr::defer(sentry_close(0L), envir = env)
}
