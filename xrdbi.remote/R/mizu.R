#' A same-machine Python pool over shared memory (mizu)
#'
#' `xr_mizu()` starts a [mizu](https://github.com/shikokuchuo/mizu) pool
#' of Python workers (pymizu). Each worker opens the dataset with xarray
#' the first time it gets a task and keeps it open. Results come back over
#' shared memory: coordinates and values arrive in R as zero-copy views,
#' and the rows are built here, as xrdbi builds them. This R session never
#' starts Python itself, and xrdbi is not involved on the workers.
#'
#' Same machine only: there is no network in a mizu pool. Statements are
#' the pool owner's own Python, with the same trust as a local xrdbi
#' connection, and must evaluate to one variable.
#'
#' mizu and pymizu are experimental, so the mizu package is only
#' suggested; workers need Python with pymizu, numpy and xarray.
#'
#' @param dsn what `xarray.open_dataset()` opens on each worker
#' @param n number of Python workers
#' @param ... keyword arguments for `open_dataset()`, as R values, e.g.
#'   `engine = "zarr", storage_options = list(token = "anon")`
#' @param python the workers' interpreter; default `python3` on the PATH
#' @param warm open the dataset on every worker now (default `TRUE`)
#' @return an `xr_mizu`
#' @export
xr_mizu <- function(dsn, n = 1L, ..., python = NULL, warm = TRUE) {
  rlang::check_installed("mizu", "for the mizu transport")
  kwargs <- list(...)
  key <- rlang::hash(list(dsn, kwargs))
  pool <- mizu::mizu_pool(n, launcher = mizu::mizu_py_launcher(python = python))
  m <- structure(list(pool = pool, n = n, dsn = dsn, kwargs = kwargs, key = key,
                      path = system.file("python", package = "xrdbi.remote")),
                 class = "xr_mizu")
  if (warm) {
    ## each warm task holds its worker briefly, so the others take one too
    tasks <- lapply(seq_len(n), function(i) mizu_task_submit(m, "warm"))
    m$pids <- unlist(lapply(tasks, mizu_task_collect))
  }
  m
}

#' @rdname xr_mizu
#' @param m an `xr_mizu`
#' @export
xr_mizu_close <- function(m) {
  mizu::mizu_pool_stop(m$pool)
  invisible(TRUE)
}

#' @export
print.xr_mizu <- function(x, ...) {
  cat("<xr_mizu>", x$n, "Python workers over shared memory\n  dsn:", x$dsn, "\n")
  invisible(x)
}

#' Query a mizu pool
#'
#' `xr_mizu_query()` returns rows, identical to `dbGetQuery()` on an
#' xrdbi connection to the same data. `xr_mizu_arrays()` returns the
#' arrays themselves: `coords` (1-D coordinates) and `values` (flat, C
#' order), which arrive as zero-copy views of shared memory. That is the
#' cheapest way to move a large selection into R. `xr_mizu_split()`
#' splits the selection's first dimension into blocks, one task each,
#' concatenates the arrays, and builds the rows once.
#'
#' The size guard is checked on the worker, before the read.
#'
#' @param m an `xr_mizu`
#' @param statement a Python expression over `ds` giving one variable
#' @param max_cells,force the size guard, as for xrdbi
#' @return `xr_mizu_query()`, `xr_mizu_split()`: a data frame.
#'   `xr_mizu_arrays()`: a list with `var`, `dims`, `shape`, `order`,
#'   `coords` and `values`.
#' @export
xr_mizu_query <- function(m, statement, max_cells = getOption("xrdbi.max_cells", 1e7),
                          force = FALSE) {
  a <- xr_mizu_arrays(m, statement, max_cells, force)
  render_rows(a$var, a$dims, a$shape, a$order, a$coords, a$values)
}

#' @rdname xr_mizu_query
#' @export
xr_mizu_arrays <- function(m, statement, max_cells = getOption("xrdbi.max_cells", 1e7),
                           force = FALSE) {
  tidy_arrays(mizu_task_collect(mizu_task_submit(m, "arrays", statement, max_cells, force)))
}

#' @rdname xr_mizu_query
#' @param blocks number of blocks (default: the pool's size)
#' @export
xr_mizu_split <- function(m, statement, blocks = m$n,
                          max_cells = getOption("xrdbi.max_cells", 1e7), force = FALSE) {
  sh <- mizu_task_collect(mizu_task_submit(m, "shape", statement))
  size <- as.numeric(sh$size)
  if (!isTRUE(force) && is.finite(max_cells) && size > max_cells)
    stop(sprintf("materializing %s cells exceeds the guard (%s)",
                 format(size, big.mark = ",", scientific = FALSE),
                 format(max_cells, big.mark = ",", scientific = FALSE)), call. = FALSE)
  dims <- unlist(sh$dims)
  if (!length(dims)) return(xr_mizu_query(m, statement, max_cells, force))
  n0 <- as.integer(unlist(sh$sizes)[1]); k <- max(1L, min(blocks, n0))
  cuts <- unique(round(seq(0, n0, length.out = k + 1L)))
  stmts <- sprintf("(%s).isel({%s: slice(%d, %d)})", statement, py_quote(dims[1]),
                   as.integer(cuts[-length(cuts)]), as.integer(cuts[-1]))
  tasks <- lapply(stmts, function(s) mizu_task_submit(m, "arrays", s, Inf, TRUE))
  parts <- lapply(lapply(tasks, mizu_task_collect), tidy_arrays)
  a <- parts[[1]]
  a$coords[[dims[1]]] <- vctrs::vec_c(!!!lapply(parts, function(p) p$coords[[dims[1]]]))
  a$values <- vctrs::vec_c(!!!lapply(parts, `[[`, "values"))
  a$shape[1] <- n0
  render_rows(a$var, a$dims, a$shape, a$order, a$coords, a$values)
}

mizu_task_submit <- function(m, op, statement = NULL, max_cells = NULL, force = FALSE) {
  src <- paste0("import sys\n",
                "sys.path.insert(0, path) if path not in sys.path else None\n",
                "import xrdbi_remote\n",
                "g = globals()\n",   # optional arguments may be absent
                "xrdbi_remote.mizu_task(op, key, dsn, g.get('kwargs'), g.get('stmt'),",
                " g.get('max_cells'), g.get('force', False))")
  args <- list(.source = src, path = m$path, op = op, key = m$key, dsn = m$dsn,
               kwargs = if (length(m$kwargs)) m$kwargs, stmt = statement,
               max_cells = if (is.finite(max_cells %||% Inf)) max_cells,
               force = isTRUE(force))
  mizu::mizu_submit_call(m$pool, do.call(mizu::mizu_call, args[!vapply(args, is.null, TRUE)]))
}

mizu_task_collect <- function(t) tryCatch(mizu::mizu_collect(t), error = function(e) {
  msg <- sub("^.*?(ValueError|KeyError|AttributeError|TypeError|NameError|IndexError)",
             "\\1", conditionMessage(e))
  stop(msg, call. = FALSE)
})

## Python lists of strings arrive as lists; scalars may arrive as length-1
## lists. Names and shapes become plain vectors; arrays stay as they came.
tidy_arrays <- function(a) {
  a$var <- unlist(a$var); a$dims <- unlist(a$dims); a$order <- unlist(a$order)
  a$shape <- as.numeric(unlist(a$shape))
  a
}
