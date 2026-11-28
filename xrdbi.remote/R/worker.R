## Functions that run on daemons. Every task carries the connection spec,
## and the daemon opens (or reuses) its connection from it, so a daemon
## that restarts or joins the pool later needs no setup step. The cache
## lives in this namespace: mirai clears a daemon's global environment
## between tasks, but loaded namespaces persist.
.cache <- new.env(parent = emptyenv())

new_spec <- function(dsn, args = list(), py_require = NULL,
                     python = Sys.getenv("RETICULATE_PYTHON")) {
  spec <- list(dsn = dsn, args = args, py_require = py_require, python = python)
  spec$key <- rlang::hash(spec)
  spec
}

worker_con <- function(spec) {
  con <- .cache[[spec$key]]
  if (is.null(con) || !DBI::dbIsValid(con)) {
    if (nzchar(spec$python %||% "")) Sys.setenv(RETICULATE_PYTHON = spec$python)
    if (length(spec$py_require)) reticulate::py_require(spec$py_require)
    args <- spec$args
    ## Python dicts don't survive serialisation: storage_options travels
    ## as a named R list and becomes a dict here
    if (is.list(args$storage_options))
      args$storage_options <- do.call(reticulate::dict, args$storage_options)
    con <- do.call(DBI::dbConnect, c(list(xrdbi::xarray(), spec$dsn), args))
    assign(spec$key, con, envir = .cache)
  }
  con
}

worker_py <- function() {
  if (is.null(.cache$.py))
    .cache$.py <- reticulate::import_from_path(
      "xrdbi_remote", system.file("python", package = "xrdbi.remote"))
  .cache$.py
}

## errors come back as values, so the host can tell a guard refusal or a
## bad selection from a crashed daemon
worker_call <- function(kind, spec, ...) {
  tryCatch(switch(kind,
    warm   = { worker_con(spec); if (isTRUE(list(...)$py)) worker_py()$warm(); Sys.getpid() },
    query  = worker_query(spec, ...),
    plan   = worker_plan(spec, ...),
    schema = worker_schema(spec),
    rows_ipc = arrow_ipc(worker_query(spec, ...)),
    arrays = worker_arrays(spec, ...),
    stop("unknown task ", kind)),
  error = function(e) structure(list(message = conditionMessage(e),
    guard = grepl("guard", conditionMessage(e))), class = "xr_worker_error"))
}

worker_query <- function(spec, statement, params = NULL,
                         max_cells = 1e7, force = FALSE) {
  con <- worker_con(spec)
  if (is.null(params)) DBI::dbGetQuery(con, statement, max_cells = max_cells, force = force)
  else DBI::dbGetQuery(con, statement, params = params, max_cells = max_cells, force = force)
}

worker_schema <- function(spec) {
  con <- worker_con(spec)
  list(vars = reticulate::py_to_r(worker_py()$schema(xrdbi::xr_dataset(con))),
       sizes = DBI::dbGetInfo(con)$sizes)
}

worker_arrays <- function(spec, statement, max_cells = 1e7, force = FALSE) {
  con <- worker_con(spec); py <- worker_py(); ds <- xrdbi::xr_dataset(con)
  n <- py$shape(ds, statement)$size
  if (!isTRUE(force) && is.finite(max_cells) && n > max_cells)
    stop(sprintf("materializing %s cells exceeds the guard (%s)",
                 format(n, big.mark = ",", scientific = FALSE), format(max_cells, big.mark = ",", scientific = FALSE)), call. = FALSE)
  py$arrays(ds, statement)
}

## Split plan: block boundaries in positions of the selection's first
## dimension, aligned to storage chunks. xr_chunks() reports store
## positions and how many cells of each chunk the selection reads; the
## positions per chunk along the first dimension follow from those counts.
## Splitting the result by position is correct whatever the alignment.
worker_plan <- function(spec, statement, blocks) {
  con <- worker_con(spec)
  sh <- reticulate::py_to_r(worker_py()$shape(xrdbi::xr_dataset(con), statement))
  if (!length(sh$dims)) return(list(dim = NULL, size = sh$size))
  d0 <- sh$dims[[1]]; n0 <- sh$sizes[[1]]
  ch <- xrdbi::xr_chunks(con, statement, force = TRUE)
  col <- paste0(d0, "_chunk")
  per <- if (col %in% names(ch) && "selected" %in% names(ch)) {
    s <- tapply(ch$selected, ch[[col]], sum)
    s <- s[order(as.numeric(names(s)))]; s <- s[s > 0]
    round(s * n0 / sum(s))
  } else rep(1, n0)
  if (sum(per) != n0) per <- rep(1, n0)       # irregular selection: by position
  ends <- cumsum(per); starts <- ends - per
  g <- ceiling(seq_along(per) * min(blocks, length(per)) / length(per))
  list(dim = d0, size = sh$size, n_chunks = length(per),
       blocks = data.frame(a = as.integer(tapply(starts, g, min)),
                           b = as.integer(tapply(ends, g, max))))
}

worker_block <- function(a, b, spec, statement, dim, reduce = NULL,
                         max_cells = 1e7, force = FALSE) {
  stmt <- sprintf("(%s).isel({%s: slice(%d, %d)})", statement, py_quote(dim), a, b)
  d <- worker_query(spec, stmt, max_cells = max_cells, force = force)
  if (is.null(reduce)) d else reduce(d)
}

py_quote <- function(x) paste0("'", gsub("(['\\\\])", "\\\\\\1", x), "'")

## via a temp file: 2.5x faster than growing a rawConnection
arrow_ipc <- function(df) {
  f <- tempfile(fileext = ".arrows"); on.exit(unlink(f))
  nanoarrow::write_nanoarrow(df, f)
  readBin(f, "raw", file.size(f))
}

`%||%` <- function(x, y) if (is.null(x)) y else x
