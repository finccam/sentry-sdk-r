#' Initialize the global Sentry client.
#' @export
sentry_initialize <- function(
  dsn,
  environment = NULL,
  release = NULL,
  debug = FALSE,
  shutdown_timeout_ms = 2000L,
  traces_sample_rate = 1,
  enable_logs = FALSE
) {
  sentry_init(
    dsn = dsn,
    environment = environment,
    release = release,
    debug = debug,
    shutdown_timeout_ms = as.integer(shutdown_timeout_ms),
    traces_sample_rate = as.numeric(traces_sample_rate),
    enable_logs = isTRUE(enable_logs)
  )
}

#' Capture a Sentry message at the requested level.
#'
#' Events are grouped by their message. Pass `fingerprint` when the message changes from one
#' occurrence to the next, for example because it lists instruments or dates; events with the same
#' fingerprint are grouped into one issue.
#' @param fingerprint `NULL` or a character vector.
#' @export
sentry_capture_message <- function(message, level, fingerprint = NULL) {
  sentry_capture_message_with_fingerprint(message, level, fingerprint)
}

#' The `sentry-trace` header that continues the trace of `span` in another process or service.
#'
#' Pass it to the other side as `sentry_trace` of `with_sentry_transaction()`. Returns `NULL` when
#' there is no span.
#' @export
sentry_trace_header <- function(span = sentry_current_span()) {
  if (is.null(span)) {
    return(NULL)
  }

  sentry_span_trace_header(span)
}

sentry_has_namespace <- function(package) {
  requireNamespace(package, quietly = TRUE)
}

sentry_lgr_appender_class <- local({
  appenderClass <- NULL

  function() {
    if (!is.null(appenderClass)) {
      return(appenderClass)
    }

    if (!sentry_has_namespace("lgr")) {
      return(NULL)
    }

    appenderClass <<- R6::R6Class(
      "SentryAppender",
      inherit = lgr::Appender,
      public = list(
        initialize = function(threshold = NA_integer_) {
          super$initialize(
            threshold = threshold,
            layout = lgr::LayoutFormat$new(fmt = "%m")
          )
        },
        append = function(event) {
          if (!sentry_enabled() || !sentry_logs_enabled()) {
            return(invisible(NULL))
          }

          nEvents <- max(
            length(event$msg),
            length(event$level_name),
            length(event$logger),
            length(event$caller)
          )

          for (index in seq_len(nEvents)) {
            sentry_capture_log(
              level = sentry_lgr_event_value(event$level_name, index),
              message = sentry_lgr_event_value(event$msg, index),
              logger = sentry_lgr_event_value(event$logger, index),
              caller = sentry_lgr_event_value(event$caller, index)
            )
          }

          invisible(NULL)
        }
      ),
      active = list(
        destination = function() "Sentry Logs"
      )
    )

    appenderClass
  }
})

sentry_lgr_event_value <- function(value, index) {
  if (length(value) == 0) {
    return(NULL)
  }

  if (length(value) == 1) {
    value <- value[[1]]
  } else {
    value <- value[[index]]
  }

  if (is.null(value) || length(value) == 0 || is.na(value)) {
    return(NULL)
  }

  as.character(value)
}

#' Create an `lgr` appender that forwards logs to Sentry.
#' @export
sentry_lgr_appender <- function(threshold = NA_integer_) {
  appenderClass <- sentry_lgr_appender_class()
  if (is.null(appenderClass)) {
    return(invisible(NULL))
  }

  appenderClass$new(threshold = threshold)
}

#' Attach the Sentry `lgr` appender to a logger.
#' @export
sentry_attach_lgr <- function(logger = NULL, name = "sentry", threshold = NA_integer_) {
  if (!sentry_has_namespace("lgr")) {
    return(invisible(FALSE))
  }

  if (is.null(logger)) {
    logger <- lgr::get_logger()
  }

  if (!inherits(logger, "Logger")) {
    return(invisible(FALSE))
  }

  existingAppender <- logger$appenders[[name]]
  if (inherits(existingAppender, "SentryAppender")) {
    return(invisible(TRUE))
  }

  if (!is.null(existingAppender)) {
    logger$remove_appender(name)
  }

  appender <- sentry_lgr_appender(threshold = threshold)
  if (is.null(appender)) {
    return(invisible(FALSE))
  }

  logger$add_appender(appender, name = name)
  invisible(TRUE)
}

sentry_plumber_default_transaction_name <- function(req) {
  paste(req$REQUEST_METHOD, req$PATH_INFO)
}

sentry_plumber_state <- function(req) {
  if (is.null(req$.internal$sentrySdkState)) {
    req$.internal$sentrySdkState <- new.env(parent = emptyenv())
  }

  req$.internal$sentrySdkState
}

sentry_plumber_finalize <- function(req, res, flush_timeout_ms) {
  if (is.null(req$.internal)) {
    return(invisible(FALSE))
  }

  state <- sentry_plumber_state(req)
  if (isTRUE(state$finished) || is.null(state$transaction)) {
    return(invisible(FALSE))
  }

  state$finished <- TRUE
  sentry_span_set_http_status(state$transaction, as.integer(res$status))
  sentry_clear_current_span()
  sentry_span_finish(state$transaction)
  sentry_flush(flush_timeout_ms)
  invisible(TRUE)
}

sentry_plumber_default_error_handler <- function(req, res, error) {
  print(error)

  res$serializer <- plumber::serializer_unboxed_json()

  if (res$status == 200L) {
    res$status <- 500L
    payload <- list(error = "500 - Internal server error")
  } else {
    payload <- list(error = "Internal error")
  }

  if (is.function(req$pr$getDebug) && isTRUE(req$pr$getDebug())) {
    payload$message <- as.character(error)
  }

  payload
}

#' Instrument a plumber router with Sentry request tracing.
#'
#' Each request runs in a transaction that continues an inbound `sentry-trace` header. The
#' transaction is the current span while the request runs, so `with_sentry_span()` calls in the
#' endpoint become its children. When the response is serialized, the transaction gets the response
#' status code and a span status mapped from it, unless the endpoint set a status itself. An error
#' that reaches plumber's error handler is captured and sets the status `internal_error`.
#'
#' plumber must handle one request at a time: the current span is one per process, so endpoints
#' that return promises would see each other's spans.
#' @export
sentry_plumber_instrument <- function(
  pr,
  transaction_namer = NULL,
  flush_timeout_ms = 2000L,
  error_handler = NULL
) {
  if (!requireNamespace("plumber", quietly = TRUE)) {
    stop("Package 'plumber' must be installed to instrument plumber routers.")
  }

  if (is.null(transaction_namer)) {
    transaction_namer <- sentry_plumber_default_transaction_name
  }
  if (is.null(error_handler)) {
    error_handler <- sentry_plumber_default_error_handler
  }

  flush_timeout_ms <- as.integer(flush_timeout_ms)

  plumber::pr_hook(pr, "preroute", function(data, req, res) {
    if (!sentry_enabled()) {
      return(invisible(NULL))
    }

    state <- sentry_plumber_state(req)
    state$finished <- FALSE
    transaction_name <- tryCatch(
      transaction_namer(req),
      error = function(error) sentry_plumber_default_transaction_name(req)
    )
    if (!is.character(transaction_name) || length(transaction_name) != 1 || !nzchar(transaction_name)) {
      transaction_name <- sentry_plumber_default_transaction_name(req)
    }

    state$transaction <- sentry_transaction_start(
      name = transaction_name,
      op = "http.server",
      sentry_trace = req$HTTP_SENTRY_TRACE
    )
    sentry_set_current_span(state$transaction)
    invisible(NULL)
  })

  plumber::pr_hook(pr, "postserialize", function(data, req, res, value) {
    if (sentry_enabled()) {
      sentry_plumber_finalize(req, res, flush_timeout_ms)
    }

    value
  })

  plumber::pr_set_error(pr, function(req, res, error) {
    if (sentry_enabled()) {
      sentry_capture_message(
        paste(req$REQUEST_METHOD, req$PATH_INFO, conditionMessage(error), sep = " "),
        "error"
      )
      state <- sentry_plumber_state(req)
      if (!is.null(state$transaction)) {
        sentry_span_set_status(state$transaction, "internal_error")
      }
      sentry_plumber_finalize(req, res, flush_timeout_ms)
    }

    error_handler(req, res, error)
  })

  pr
}

#' Run code inside a Sentry transaction.
#'
#' The transaction is the current span while `code` runs, so `with_sentry_span()` calls inside it
#' become its children. Afterwards the span that was current before is current again. An error in
#' `code` is captured, sets the status `internal_error` and is raised again.
#' @param sentry_trace A `sentry-trace` header to continue, for example from `sentry_trace_header()`
#'   in the process that started this one.
#' @export
with_sentry_transaction <- function(name, op, code, sentry_trace = NULL) {
  expr <- substitute(code)
  previous <- sentry_current_span()
  transaction <- sentry_transaction_start(name = name, op = op, sentry_trace = sentry_trace)
  sentry_set_current_span(transaction)

  on.exit({
    sentry_restore_current_span(previous)
    sentry_span_finish(transaction)
    sentry_flush(2000L)
  }, add = TRUE)

  withCallingHandlers(
    eval.parent(expr),
    error = function(e) {
      sentry_span_set_status(transaction, "internal_error")
      sentry_capture_message(conditionMessage(e), "error")
    }
  )
}

#' Run code inside a child span of the current span.
#'
#' Without a current span, for example when Sentry is not started or no transaction runs, `code`
#' runs unchanged. Code that may run with or without Sentry can therefore always use it. An error in
#' `code` sets the status `internal_error` on the span and is raised again.
#' @param parent The span to start the child from. Defaults to the current span.
#' @export
with_sentry_span <- function(op, description, code, parent = sentry_current_span()) {
  expr <- substitute(code)
  if (is.null(parent)) {
    return(eval.parent(expr))
  }

  span <- sentry_span_start_child(parent = parent, op = op, description = description)
  sentry_set_current_span(span)

  on.exit({
    sentry_set_current_span(parent)
    sentry_span_finish(span)
  }, add = TRUE)

  withCallingHandlers(
    eval.parent(expr),
    error = function(e) sentry_span_set_status(span, "internal_error")
  )
}

sentry_restore_current_span <- function(span) {
  if (is.null(span)) {
    sentry_clear_current_span()
  } else {
    sentry_set_current_span(span)
  }
}
