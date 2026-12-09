# A `sentry-trace` header is `<trace id>-<span id>[-<sampled>]`.
trace_id_of <- function(header) strsplit(header, "-", fixed = TRUE)[[1]][[1]]
span_id_of <- function(header) strsplit(header, "-", fixed = TRUE)[[1]][[2]]
