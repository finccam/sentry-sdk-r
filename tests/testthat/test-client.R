test_that("messages are not sent without a client", {
  expect_identical(sentry_capture_message("import failed", "error", fingerprint = c("import", "failed")), "")
})

test_that("a started client captures messages grouped by a fingerprint", {
  local_sentry_client()

  expect_true(sentry_enabled())
  expect_match(sentry_capture_message("import failed", "error"), "^[0-9a-f-]{36}$")
  expect_match(
    sentry_capture_message("import failed for 19 options", "error", fingerprint = c("import", "failed")),
    "^[0-9a-f-]{36}$"
  )
})

test_that("a forked child treats the client as not started", {
  skip_on_os("windows")
  local_sentry_client()

  child <- parallel::mcparallel(list(
    enabled = sentry_enabled(),
    message = sentry_capture_message("from the child", "error"),
    flushed = sentry_flush(0L),
    header = with_sentry_transaction("child", "task", sentry_trace_header())
  ))
  result <- parallel::mccollect(child)[[1]]

  expect_false(result$enabled)
  expect_identical(result$message, "")
  expect_false(result$flushed)
  expect_match(result$header, "-0$")
  expect_true(sentry_enabled())
})

test_that("a forked child can start its own client", {
  skip_on_os("windows")
  local_sentry_client()

  child <- parallel::mcparallel({
    started <- sentry_initialize(unreachable_dsn, shutdown_timeout_ms = 0L)
    list(started = started, enabled = sentry_enabled())
  })
  result <- parallel::mccollect(child)[[1]]

  expect_true(result$started)
  expect_true(result$enabled)
})
