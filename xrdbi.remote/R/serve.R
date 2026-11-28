#' Serve a registry of datasets over HTTP
#'
#' A nanonext [nanonext::http_server()] front end over a pool of mirai
#' daemons. Clients name a dataset by its registry ID (never a path) and
#' send a structured selection ([xr_spec()]); the server validates it with
#' [xr_spec_compile()], applies the dataset's size guard, and dispatches
#' the read to a free daemon. The server process itself never starts
#' Python: schemas come from the daemons at startup, and requests wait on
#' daemons without blocking the event loop, so requests run concurrently.
#'
#' Endpoints:
#' * `GET /datasets`: JSON, each dataset's variables, their dimensions,
#'   and the dimension sizes
#' * `POST /arrays`: the selection's 1-D coordinates and values as
#'   length-prefixed Arrow IPC frames, encoded next to the data (see
#'   [xr_arrays_to_rows()]); much smaller than rows
#' * `POST /query`: the long-form rows as one Arrow IPC stream
#'
#' Status codes: 401 (token), 404 (dataset), 400 (anything invalid), 413
#' (guard or body size), 502 (a daemon failed).
#'
#' @param registry named list of datasets: each a list with `dsn`, and
#'   optionally `args` (a list of `dbConnect()` arguments), `max_cells`
#'   (default 1e7) and `py_require`
#' @param url where to listen, e.g. `"http://127.0.0.1:8080"`; use
#'   `https://` with `tls`
#' @param n number of daemons
#' @param token bearer token clients must send; `NULL` for none (only
#'   sensible on localhost)
#' @param tls a [nanonext::tls_config()] for HTTPS
#' @param daemons extra arguments to [mirai::daemons()]
#' @param block serve until interrupted (default), or start and return
#' @param max_body largest request body accepted, in bytes
#' @param trace log each request's receipt, completion on a daemon, and
#'   reply, with timestamps
#' @return with `block = FALSE`, a list with `url` and `close()`
#' @export
xr_serve <- function(registry, url = "http://127.0.0.1:8080", n = 2L,
                     token = NULL, tls = NULL, daemons = list(), block = TRUE,
                     max_body = 65536L, trace = FALSE) {
  t0 <- Sys.time()
  tr <- function(...) if (trace) message(sprintf("[%8.3f] ", as.numeric(Sys.time() - t0, units = "secs")), ...)
  stopifnot(is.list(registry), length(registry) > 0, !is.null(names(registry)))
  specs <- lapply(registry, function(d)
    new_spec(d$dsn, d$args %||% list(), d$py_require))
  limits <- lapply(registry, function(d) d$max_cells %||% 1e7)
  profile <- sprintf("xrdbi-serve-%d", sample.int(1e6, 1))
  do.call(mirai::daemons, utils::modifyList(list(n = n, .compute = profile), daemons))
  ## warm every daemon: open each dataset and import the helpers, or the
  ## first concurrent requests pay for it (about 2 s per cold daemon)
  lapply(mirai::everywhere(lapply(specs, function(s)
    xrdbi.remote:::worker_call("warm", s, py = TRUE)), specs = specs,
    .compute = profile)[], function(r) lapply(r, unwrap))
  schemas <- lapply(specs, function(s) unwrap(mirai::mirai(
    xrdbi.remote:::worker_call("schema", s), s = s, .compute = profile)[]))

  compile <- function(req) {
    if (!is.null(token) && !identical(unname(req$headers["Authorization"]),
                                      paste("Bearer", token))) bad(401L, "unauthorized")
    if (length(req$body) > max_body) bad(413L, "request body too large")
    s <- tryCatch(jsonlite::fromJSON(rawToChar(req$body), simplifyVector = TRUE),
                  error = function(e) bad(400L, "the body is not JSON"))
    id <- s$dataset
    if (!is.character(id) || length(id) != 1L || !id %in% names(specs))
      bad(404L, "unknown dataset")
    list(id = id, statement = xr_spec_compile(s, schemas[[id]]$vars))
  }
  reply <- function(conn, status, body, type = "text/plain") {
    conn$set_status(status); conn$set_header("Content-Type", type)
    conn$send(if (is.character(body)) charToRaw(body) else body); conn$close()
  }
  ## validate in the server, read on a daemon, poll with later so the
  ## event loop keeps serving other requests meanwhile
  dispatch <- function(kind, type) function(conn, req) {
    q <- tryCatch(compile(req), xr_remote_bad = function(e) e)
    if (inherits(q, "xr_remote_bad")) return(reply(conn, q$status, conditionMessage(q)))
    tr("recv ", conn$id, " ", kind)
    m <- mirai::mirai(xrdbi.remote:::worker_call(kind, spec, statement, max_cells = max_cells),
                      spec = specs[[q$id]], statement = q$statement, kind = kind,
                      max_cells = limits[[q$id]], .compute = profile)
    poll <- function() {
      if (mirai::unresolved(m)) return(later::later(poll, 0.002))
      x <- m$data
      tr("done ", conn$id)
      on.exit(tr("sent ", conn$id))
      if (inherits(x, "xr_worker_error"))
        reply(conn, if (x$guard) 413L else 400L, x$message)
      else if (mirai::is_mirai_error(x) || mirai::is_error_value(x))
        reply(conn, 502L, "a worker failed")
      else reply(conn, 200L, x, type)
    }
    poll()
  }
  datasets <- jsonlite::toJSON(schemas, auto_unbox = TRUE)
  srv <- nanonext::http_server(url, tls = tls, handlers = list(
    nanonext::handler("/datasets", function(req)
      list(status = 200L, headers = c("Content-Type" = "application/json"),
           body = datasets)),
    nanonext::handler_stream("/arrays", dispatch("arrays", "application/octet-stream"),
                             method = "POST"),
    nanonext::handler_stream("/query", dispatch("rows_ipc",
                             "application/vnd.apache.arrow.stream"), method = "POST")))
  close <- function() { srv$close(); mirai::daemons(0L, .compute = profile); invisible(TRUE) }
  if (!block) { srv$start(); return(list(url = url, server = srv, close = close)) }
  on.exit(mirai::daemons(0L, .compute = profile))
  srv$serve()
}
