## Client for nanonext/server.R: same queries as the baseline, as JSON
## selections over HTTP, Arrow IPC back. Starts its own servers.
## Run from proto/:  Rscript nanonext/client.R  ->  data/nanonext.rds
suppressPackageStartupMessages(library(nanonext))
source("common.R")
base <- readRDS("data/baseline.rds")
token <- "s3cret-for-the-experiment"
start <- function(port, tls_dir = "") {
  t0 <- Sys.time()
  p <- processx::process$new("Rscript", "nanonext/server.R", stdout = "", stderr = "",
    env = c("current", PORT = port, TOKEN = token, TLS_DIR = tls_dir))
  tls <- NULL; url <- sprintf("http://127.0.0.1:%s", port)
  if (nzchar(tls_dir)) url <- sub("http", "https", url)
  repeat {
    if (nzchar(tls_dir) && is.null(tls) && file.exists(f <- file.path(tls_dir, "client_cert.rds")))
      tls <- tls_config(client = readRDS(f))
    if (!nzchar(tls_dir) || !is.null(tls)) {
      r <- ncurl(paste0(url, "/datasets"), tls = tls, timeout = 500)
      if (identical(r$status, 200L)) break
    }
    Sys.sleep(0.1)
  }
  list(p = p, url = url, tls = tls, startup = as.numeric(Sys.time() - t0, units = "secs"))
}
post <- function(srv, spec, path = "/query", auth = TRUE, body = NULL)
  ncurl(paste0(srv$url, path), convert = FALSE, method = "POST", tls = srv$tls,
    headers = c("Content-Type" = "application/json",
                if (auth) c(Authorization = paste("Bearer", token))),
    data = if (is.null(body)) jsonlite::toJSON(spec, auto_unbox = TRUE, digits = NA) else body)
check <- function(r) if (!identical(r$status, 200L))
  stop("HTTP ", format(r$status), ": ", if (is.raw(r$data)) rawToChar(r$data) else format(r$data), call. = FALSE)
rows <- function(r) {
  check(r)
  as.data.frame(nanoarrow::read_nanoarrow(r$data))
}
split_frames <- function(x) {  # [8-byte length][payload] ...
  out <- list(); i <- 1L
  while (i <= length(x)) {
    n <- readBin(x[i:(i + 7L)], "double", endian = "little"); i <- i + 8L
    out[[length(out) + 1L]] <- x[i:(i + n - 1L)]; i <- i + n
  }
  out
}
ipc_df <- function(b) as.data.frame(nanoarrow::read_nanoarrow(b))
frames <- function(r) vctrs::vec_rbind(!!!lapply(split_frames(r$data), ipc_df))
## arrays format -> rows, built with rep() as xrdbi builds them
arrays_rows <- function(r) {
  check(r)
  fr <- split_frames(r$data); m <- jsonlite::fromJSON(rawToChar(fr[[1]]))
  shape <- as.numeric(m$shape); n <- prod(shape); out <- list()
  for (k in seq_along(m$order)) {
    nm <- m$order[k]; v <- ipc_df(fr[[k + 1L]])[[1]]; i <- match(nm, m$dims)
    out[[nm]] <- if (is.na(i)) rep(v, n) else
      rep(rep(v, each = prod(shape[-seq_len(i)])), times = prod(shape[seq_len(i - 1)]))
  }
  out[[m$var]] <- ipc_df(fr[[length(fr)]])[[1]]
  as.data.frame(out, check.names = FALSE)
}
specs <- list(
  single = list(dataset = "trmm", var = "pcp", method = "nearest",
                sel = list(latitude = -15.125, longitude = -75.125)),
  small  = list(dataset = "trmm", var = "pcp"),
  small2 = list(dataset = "two", var = "z"),
  step   = list(dataset = "synth", var = "tas", isel = list(time = 0)),
  large  = list(dataset = "synth", var = "tas"))

srv <- start(8080); tim <- c(startup = srv$startup); ok <- list()
for (q in names(specs)) {
  ok[[q]] <- identical(rows(post(srv, specs[[q]])), base$res[[q]])
  tim[[q]] <- tm(rows(post(srv, specs[[q]])), reps_for(q))
}
for (q in names(specs)) ok[[paste0(q, "_arrays")]] <-
  identical(arrays_rows(post(srv, specs[[q]], "/arrays")), base$res[[q]])
tim[["single_arrays"]] <- tm(arrays_rows(post(srv, specs$single, "/arrays")), 10)
tim[["large_arrays"]] <- tm(arrays_rows(post(srv, specs$large, "/arrays")), 3)
mb_arrays <- length(post(srv, specs$large, "/arrays")$data) / 1e6
ok[["large_stream"]] <- identical(frames(post(srv, specs$large, "/stream")), base$res$large)
tim[["large_stream"]] <- tm(frames(post(srv, specs$large, "/stream")), 3)
tim[["large_wire_only"]] <- tm(post(srv, specs$large), 3)       # no Arrow decode
mb <- length(post(srv, specs$large)$data) / 1e6
## 16 one-step requests: one after another vs all in flight at once
steps <- lapply(as.integer(seq(0, 143, length.out = 16)), function(i)
  list(dataset = "synth", var = "tas", isel = list(time = i)))
tim[["16_steps_seq"]] <- tm(lapply(steps, function(s) rows(post(srv, s))), 5)
tim[["16_steps_aio"]] <- tm(lapply(collect_aio(lapply(steps, function(s)
  ncurl_aio(paste0(srv$url, "/query"), convert = FALSE, method = "POST",
    headers = c("Content-Type" = "application/json", Authorization = paste("Bearer", token)),
    data = jsonlite::toJSON(s, auto_unbox = TRUE)))), nanoarrow::read_nanoarrow), 5)

## refusals: expected status for each hostile or oversized request
st <- function(...) post(srv, ...)$status
refusals <- c(
  no_token        = st(specs$small, auth = FALSE),
  path_as_dataset = st(list(dataset = "/etc/passwd", var = "x")),
  var_injection   = st(list(dataset = "trmm", var = "pcp'].__class__; __import__('os').system('id') #")),
  dim_injection   = st(list(dataset = "trmm", var = "pcp", isel = setNames(list(0), "time=0); print(1"))),
  sel_injection   = st(list(dataset = "synth", var = "tas", sel = list(time = "2020-01-01'); x('"))),
  bad_method      = st(list(dataset = "trmm", var = "pcp", method = "nearest');x('")),
  not_json        = st(body = "ds.pcp"),
  over_guard      = st(list(dataset = "synth_strict", var = "tas")),
  over_guard_arrays = st(list(dataset = "synth_strict", var = "tas"), "/arrays"),
  under_guard     = st(list(dataset = "synth_strict", var = "tas", isel = list(time = c(0, 10)))))
srv$p$kill()

## the same large request over TLS (self-signed cert)
dir.create(td <- tempfile()); tsrv <- start(8443, td)
ok[["large_tls"]] <- identical(rows(post(tsrv, specs$large)), base$res$large)
tim[["large_arrays_tls"]] <- tm(arrays_rows(post(tsrv, specs$large, "/arrays")), 3)
tim[["large_tls"]] <- tm(rows(post(tsrv, specs$large)), 3)
tsrv$p$kill()

print(round(tim, 4)); print(unlist(ok)); print(refusals)
cat(sprintf("large response: %.0f MB as rows, %.0f MB as arrays\n", mb, mb_arrays))
saveRDS(list(tim = tim, ok = ok, refusals = refusals, mb = mb, mb_arrays = mb_arrays),
        "data/nanonext.rds")
