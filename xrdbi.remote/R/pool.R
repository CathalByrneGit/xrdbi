#' A pool of daemons, each holding an xrdbi connection
#'
#' `xr_pool()` starts mirai daemons under their own compute profile. Each
#' daemon opens the dataset from a connection spec that travels with
#' every task, and keeps the connection for later tasks, so a daemon that
#' restarts or joins later opens it on its first task. Results are plain
#' data frames; connections never leave the daemons.
#'
#' @param dsn what `dbConnect(xarray(), dsn, ...)` opens on each daemon
#' @param n number of local daemons
#' @param ... further arguments to `dbConnect()` on the daemons, e.g.
#'   `engine = "zarr"`. Give `storage_options` as a named R list: it
#'   becomes a Python dict on the daemon.
#' @param py_require Python packages each daemon declares with
#'   `reticulate::py_require()` before connecting, e.g. `c("zarr", "gcsfs")`
#' @param python interpreter for the daemons (sets `RETICULATE_PYTHON`
#'   there); defaults to this session's setting
#' @param daemons extra arguments to [mirai::daemons()], e.g. `url` and
#'   `remote` for daemons on other machines
#' @param warm open the connection on every daemon now (default `TRUE`)
#' @return an `xr_pool`
#' @export
xr_pool <- function(dsn, n = 2L, ..., py_require = NULL,
                    python = Sys.getenv("RETICULATE_PYTHON"),
                    daemons = list(), warm = TRUE) {
  spec <- new_spec(dsn, list(...), py_require, python)
  profile <- sprintf("xrdbi-%s-%d", substr(spec$key, 1, 8), sample.int(1e6, 1))
  do.call(mirai::daemons, utils::modifyList(list(n = n, .compute = profile), daemons))
  pool <- structure(list(spec = spec, n = n, profile = profile), class = "xr_pool")
  if (warm) {
    pids <- mirai::everywhere(xrdbi.remote:::worker_call("warm", spec),
                              spec = spec, .compute = profile)[]
    lapply(pids, unwrap)
    pool$pids <- unlist(pids)
  }
  pool
}

#' @rdname xr_pool
#' @param pool an `xr_pool`
#' @export
xr_pool_close <- function(pool) {
  mirai::daemons(0L, .compute = pool$profile)
  invisible(TRUE)
}

#' @export
print.xr_pool <- function(x, ...) {
  cat("<xr_pool>", x$n, "daemons, profile", x$profile, "\n")
  cat("  dsn:", x$spec$dsn, "\n")
  invisible(x)
}

#' Run a query on one daemon of a pool
#'
#' The same as `dbGetQuery()` on a connection, run by whichever daemon is
#' free. The size guard applies on the daemon.
#'
#' @param pool an `xr_pool`
#' @param statement a Python expression over `ds`, as for xrdbi
#' @param params named list of values for the statement, as for xrdbi
#' @param max_cells,force the size guard, as for xrdbi
#' @return a data frame
#' @export
xr_pool_query <- function(pool, statement, params = NULL,
                          max_cells = getOption("xrdbi.max_cells", 1e7),
                          force = FALSE) {
  unwrap(mirai::mirai(xrdbi.remote:::worker_call("query", spec, statement, params,
                                                 max_cells, force),
    spec = pool$spec, statement = statement, params = params,
    max_cells = max_cells, force = force, .compute = pool$profile)[])
}

#' Split a selection across a pool by storage chunk
#'
#' One daemon plans the split: block boundaries along the selection's
#' first dimension, aligned to the storage chunks `xr_chunks()` reports.
#' Each block runs on a daemon as `(statement).isel({dim: slice(a, b)})`.
#' Without `reduce`, the blocks' rows come back and are bound in order,
#' identical to running the statement whole. With `reduce`, each daemon
#' applies it to its block's rows and only the reduced values come back.
#'
#' The guard covers what is materialized: the whole selection when rows
#' come back, each block when they are reduced on the daemons.
#'
#' @inheritParams xr_pool_query
#' @param reduce optional `function(rows)` run on the daemon per block
#' @param combine how to combine reduced blocks, e.g. `unlist` or
#'   `function(x) vctrs::vec_rbind(!!!x)`; by default a list
#' @param blocks number of blocks (default: the pool's size)
#' @return a data frame, or the combined reductions
#' @export
xr_pool_split <- function(pool, statement, reduce = NULL, combine = NULL,
                          blocks = pool$n,
                          max_cells = getOption("xrdbi.max_cells", 1e7),
                          force = FALSE) {
  plan <- unwrap(mirai::mirai(xrdbi.remote:::worker_call("plan", spec, statement, blocks),
    spec = pool$spec, statement = statement, blocks = blocks,
    .compute = pool$profile)[])
  if (is.null(reduce) && !isTRUE(force) && is.finite(max_cells) && plan$size > max_cells)
    stop(sprintf(paste0("materializing %s cells exceeds the guard (%s); select less, ",
                        "reduce on the daemons, or use force = TRUE"),
                 format(plan$size, big.mark = ",", scientific = FALSE), format(max_cells, big.mark = ",", scientific = FALSE)),
         call. = FALSE)
  if (is.null(plan$dim))
    return(xr_pool_query(pool, statement, max_cells = max_cells, force = force))
  res <- mirai::mirai_map(plan$blocks, xrdbi.remote:::worker_block,
    .args = list(spec = pool$spec, statement = statement, dim = plan$dim,
                 reduce = reduce,
                 max_cells = if (is.null(reduce)) Inf else max_cells,
                 force = force),
    .compute = pool$profile)[]
  res <- lapply(res, unwrap)
  if (is.null(reduce)) return(vctrs::vec_rbind(!!!res))
  if (is.null(combine)) res else combine(res)
}

## a daemon's answer, or an error that says where it came from
unwrap <- function(x) {
  if (inherits(x, "xr_worker_error")) stop(x$message, call. = FALSE)
  if (mirai::is_mirai_error(x)) stop("on a daemon: ", paste(x), call. = FALSE)
  if (mirai::is_error_value(x)) stop("daemon unreachable: ", paste(x), call. = FALSE)
  x
}
