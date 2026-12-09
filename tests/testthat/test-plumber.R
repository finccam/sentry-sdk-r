test_that("a finished request gets the response status code", {
  recorded <- NULL
  local_mocked_bindings(
    sentry_span_set_http_status = function(span, status_code) recorded <<- status_code,
    sentry_flush = function(timeout_ms) TRUE
  )
  req <- new.env()
  req$.internal <- new.env()
  state <- sentry_plumber_state(req)
  state$transaction <- sentry_transaction_start("POST /data/task/run", "http.server", NULL)

  expect_true(sentry_plumber_finalize(req, list(status = 400), 0L))
  expect_identical(recorded, 400L)
  expect_false(sentry_plumber_finalize(req, list(status = 400), 0L))
})
