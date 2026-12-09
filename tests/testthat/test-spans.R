inbound_trace <- "0123456789abcdef0123456789abcdef-0123456789abcdef-1"

test_that("without a started client there is never a current span and spans only run their code", {
  with_sentry_transaction("job", "task", {
    expect_null(sentry_current_span())
    expect_null(sentry_trace_header())
    expect_identical(with_sentry_span("db", "SELECT 1", 41 + 1), 42)
  })
})

test_that("there is no current span outside a transaction", {
  local_sentry_client()

  expect_null(sentry_current_span())
  expect_identical(with_sentry_span("db", "SELECT 1", 41 + 1), 42)
})

test_that("a transaction is the current span while its code runs and continues the inbound trace", {
  local_sentry_client()

  header <- with_sentry_transaction("job", "task", sentry_trace_header(), sentry_trace = inbound_trace)

  expect_identical(trace_id_of(header), trace_id_of(inbound_trace))
  expect_null(sentry_current_span())
})

test_that("a span is a child of the current span and the parent is current again afterwards", {
  local_sentry_client()

  with_sentry_transaction("job", "task", sentry_trace = inbound_trace, {
    transaction_header <- sentry_trace_header()
    child_header <- with_sentry_span("db", "SELECT 1", sentry_trace_header())

    expect_identical(trace_id_of(child_header), trace_id_of(transaction_header))
    expect_false(span_id_of(child_header) == span_id_of(transaction_header))
    expect_identical(sentry_trace_header(), transaction_header)
  })
})

test_that("an error in a span is raised and the parent is current again afterwards", {
  local_sentry_client()

  with_sentry_transaction("job", "task", {
    transaction_header <- sentry_trace_header()

    expect_error(with_sentry_span("db", "SELECT 1", stop("query failed")), "query failed")
    expect_identical(sentry_trace_header(), transaction_header)
  })
})

test_that("an error in a transaction is raised and no span is current afterwards", {
  local_sentry_client()

  expect_error(with_sentry_transaction("job", "task", stop("job failed")), "job failed")
  expect_null(sentry_current_span())
})

test_that("the trace header of a span continues its trace in another transaction", {
  local_sentry_client()

  with_sentry_transaction("job", "task", sentry_trace = inbound_trace, {
    header <- sentry_trace_header()
    worker_header <- with_sentry_transaction("worker", "task", sentry_trace_header(), sentry_trace = header)

    expect_identical(trace_id_of(worker_header), trace_id_of(inbound_trace))
  })
})

test_that("span statuses are Sentry's status names", {
  local_sentry_client()

  with_sentry_transaction("job", "task", {
    span <- sentry_current_span()

    expect_silent(sentry_span_set_status(span, "invalid_argument"))
    expect_error(sentry_span_set_status(span, "broken"), "Unknown Sentry span status 'broken'")
  })
})

test_that("span data is a single string, number or logical", {
  local_sentry_client()

  with_sentry_transaction("job", "task", {
    span <- sentry_current_span()

    expect_silent(sentry_span_set_data(span, "db.system", "mssql"))
    expect_silent(sentry_span_set_data(span, "db.rows", 3L))
    expect_silent(sentry_span_set_data(span, "duration", 1.5))
    expect_silent(sentry_span_set_data(span, "cached", TRUE))
    expect_error(sentry_span_set_data(span, "ids", c(1L, 2L)), "length 1")
    expect_error(sentry_span_set_data(span, "id", NA_integer_), "NA")
    expect_error(sentry_span_set_data(span, "rows", list(1)), "string, number or logical")
  })
})
