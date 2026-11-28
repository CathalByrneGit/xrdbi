## nanonext HTTP front end for xrdbi. Clients send a structured selection
## as JSON; it is validated against the Dataset, compiled by xrdbi's own
## xr_query() (never a client-supplied statement) and answered as Arrow
## IPC. Run from proto/:  PORT=8080 TOKEN=... Rscript nanonext/server.R
## Env: PORT, TOKEN (bearer), TLS_DIR (if set: serve https with a fresh
## self-signed cert, client cert written there).
suppressPackageStartupMessages({ library(DBI); library(xrdbi); library(nanonext) })
source("common.R")
## the registry: clients name a dataset id, never a path; per-dataset guard
reg <- list(trmm = list(path = files[["trmm"]], max_cells = 1e7),
            two  = list(path = files[["two"]], max_cells = 1e7),
            synth = list(path = files[["synth"]], max_cells = 1e7),
            synth_strict = list(path = files[["synth"]], max_cells = 1e6))
cons <- lapply(reg, function(d) dbConnect(xarray(), d$path))
token <- Sys.getenv("TOKEN")

bad <- function(status, msg) structure(class = c("bad", "error", "condition"),
  list(status = status, message = msg, call = NULL))
fail <- function(status, ...) stop(bad(status, paste0(...)))
iso <- "^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}(:[0-9]{2})?)?$"
## a sel value: 1 or 2 finite numbers, or 1 or 2 ISO times (-> POSIXct, UTC)
check_sel <- function(v, d) {
  if (is.numeric(v) && length(v) %in% 1:2 && all(is.finite(v))) return(as.numeric(v))
  if (is.character(v) && length(v) %in% 1:2 && all(grepl(iso, v)))
    return(as.POSIXct(sub("T", " ", v), tz = "UTC"))
  fail(400L, "sel$", d, ": give 1 or 2 numbers or ISO times")
}
check_isel <- function(v, d) {
  if (is.numeric(v) && length(v) %in% 1:2 && all(v >= 0 & v == round(v) & v < 2^31))
    return(as.integer(v))
  fail(400L, "isel$", d, ": give 1 or 2 non-negative integers")
}
## JSON spec -> (connection, statement, guard), or a 4xx
compile_spec <- function(req) {
  if (nzchar(token) && !identical(unname(req$headers["Authorization"]),
                                  paste("Bearer", token))) fail(401L, "unauthorized")
  if (length(req$body) > 65536L) fail(413L, "request too large")
  s <- tryCatch(jsonlite::fromJSON(rawToChar(req$body), simplifyVector = TRUE),
                error = function(e) fail(400L, "body is not JSON"))
  id <- s$dataset
  if (!is.character(id) || length(id) != 1L || !id %in% names(reg))
    fail(404L, "unknown dataset")
  con <- cons[[id]]
  var <- s$var
  if (!is.character(var) || length(var) != 1L || !var %in% dbGetInfo(con)$tables)
    fail(400L, "unknown variable")
  dims <- unlist(reticulate::py_to_r(xr_dataset(con)[[var]]$dims))
  for (k in c(names(s$sel), names(s$isel))) if (!k %in% dims) fail(400L, "unknown dimension")
  sel <- if (length(s$sel)) Map(check_sel, s$sel, names(s$sel))
  isel <- if (length(s$isel)) Map(check_isel, s$isel, names(s$isel))
  method <- s$method
  if (!is.null(method) && !identical(method, "nearest")) fail(400L, "method must be 'nearest'")
  list(con = con, max_cells = reg[[id]]$max_cells,
       stmt = xr_query(vars = var, sel = sel, isel = isel, method = method))
}
## via a temp file: 2.5x faster than growing a rawConnection
arrow_ipc <- function(df) {
  f <- tempfile(fileext = ".arrows"); on.exit(unlink(f))
  nanoarrow::write_nanoarrow(df, f); readBin(f, "raw", file.size(f))
}
## arrays format: frames of [JSON meta, one Arrow IPC per coordinate,
## the values in their stored dtype]; the client builds rows with rep(),
## as xrdbi does. Encoded with pyarrow next to the data. `stmt` is
## always server-compiled by xr_query(), never client text.
reticulate::py_run_string("
import json, struct, numpy as np, pyarrow as pa
def _ipc(name, v):
    a = pa.array(v.reshape(-1))
    if v.dtype.kind == 'M':   # microseconds when lossless: R reads them exactly
        try: a = a.cast(pa.timestamp('us', tz='UTC'))
        except pa.ArrowInvalid: a = a.cast(pa.timestamp('ns', tz='UTC'))
    t = pa.table({name: a}); sink = pa.BufferOutputStream()
    with pa.ipc.new_stream(sink, t.schema) as w: w.write_table(t)
    return sink.getvalue().to_pybytes()
def xrdbi_size(ds, stmt): return int(eval(stmt, {'ds': ds}).size)
def xrdbi_arrays(ds, stmt):
    da = eval(stmt, {'ds': ds})
    da = da[list(da.data_vars)[0]] if hasattr(da, 'data_vars') else da
    order = list(da.dims) + [c for c in da.coords if c not in da.dims]
    order = [c for c in order if c in da.coords]
    meta = {'var': da.name, 'dims': list(da.dims), 'shape': list(da.shape), 'order': order}
    fr = [json.dumps(meta).encode()] + [_ipc(c, da[c].values) for c in order] + [_ipc(da.name, da.values)]
    # bytearray, not bytes: reticulate converts it to an R raw vector
    return bytearray(b''.join(struct.pack('<d', len(f)) + f for f in fr))
")
py <- reticulate::py
## force the spec before f(): evaluated lazily inside dbGetQuery()'s S4
## dispatch, its errors would be re-wrapped and lose their status
answer <- function(req, f) tryCatch({ q <- compile_spec(req); f(q) }, error = function(e) {
  if (inherits(e, "bad")) return(list(status = e$status, body = conditionMessage(e)))
  ## xrdbi's guard and selection errors are the client's problem; say so
  ## briefly, without a traceback
  list(status = if (grepl("guard", conditionMessage(e))) 413L else 400L,
       body = conditionMessage(e))
})

h_query <- handler("/query", method = "POST", function(req) answer(req, function(q) {
  df <- dbGetQuery(q$con, q$stmt, max_cells = q$max_cells)
  list(status = 200L, headers = c("Content-Type" = "application/vnd.apache.arrow.stream",
       "X-Xrdbi-Statement" = q$stmt), body = arrow_ipc(df))
}))
h_arrays <- handler("/arrays", method = "POST", function(req) answer(req, function(q) {
  ds <- xr_dataset(q$con)
  n <- py$xrdbi_size(ds, q$stmt)
  if (n > q$max_cells) fail(413L, sprintf("%.0f cells exceeds the guard (%.0f)", n, q$max_cells))
  list(status = 200L, headers = c("Content-Type" = "application/octet-stream"),
       body = py$xrdbi_arrays(ds, q$stmt))
}))
## chunk-aligned streaming: one Arrow IPC stream per block of storage
## chunks along the first dimension, each prefixed by its length (8 bytes)
h_stream <- handler_stream("/stream", method = "POST", function(conn, req) {
  r <- answer(req, function(q) {
    res <- dbSendQuery(q$con, q$stmt); on.exit(dbClearResult(res))
    ch <- xr_chunks(res); d0 <- names(ch)[grep("_start$", names(ch))[1]]
    st <- sort(unique(ch[[d0]])); dim0 <- sub("_start$", "", d0)
    stops <- c(st[-1], max(ch[[paste0(dim0, "_stop")]]))
    blocks <- split(seq_along(st), ceiling(seq_along(st) / 16))   # 16 chunks per frame
    conn$set_header("Content-Type", "application/octet-stream")
    for (b in blocks) {
      stmt <- sprintf("(%s).isel(%s=slice(%d, %d))", q$stmt, dim0,
                      as.integer(st[min(b)]), as.integer(stops[max(b)]))
      body <- arrow_ipc(dbGetQuery(q$con, stmt, max_cells = q$max_cells))
      conn$send(c(writeBin(as.double(length(body)), raw(), endian = "little"), body))
    }
    NULL
  })
  if (!is.null(r)) { conn$set_status(r$status); conn$send(charToRaw(r$body)) }
  conn$close()
})
h_list <- handler("/datasets", function(req)
  list(status = 200L, headers = c("Content-Type" = "application/json"),
       body = jsonlite::toJSON(lapply(cons, function(con) list(
         dims = dbGetInfo(con)$sizes, vars = dbGetInfo(con)$tables)), auto_unbox = TRUE)))

tls <- NULL; proto <- "http"
if (nzchar(Sys.getenv("TLS_DIR"))) {
  cert <- write_cert(cn = "127.0.0.1")
  saveRDS(cert$client, file.path(Sys.getenv("TLS_DIR"), "client_cert.rds"))
  tls <- tls_config(server = cert$server); proto <- "https"
}
srv <- http_server(sprintf("%s://127.0.0.1:%s", proto, Sys.getenv("PORT", "8080")),
                   handlers = list(h_query, h_arrays, h_stream, h_list), tls = tls)
message("serving ", srv$url)
srv$serve()
