## mizu transport prototype: R host, one pymizu Python peer holding the
## Datasets, shared-memory channel between them. Run from proto/:
##   Rscript mizu/client.R   ->  data/mizu.rds
suppressPackageStartupMessages(library(mizu))
source("common.R")
base <- readRDS("data/baseline.rds")
ask <- function(...) {
  mizu_send(ch, list(...)); r <- mizu_recv(ch, timeout = 120)
  if (is.list(r) && !is.null(r$error)) stop(r$error, call. = FALSE)
  r
}
## rows built in R from the arrays, the way xrdbi does (rep() over coords)
rows <- function(r) {
  shape <- as.numeric(r$shape); n <- prod(shape); out <- list()
  for (nm in r$order) {
    v <- r$coords[[nm]]; i <- match(nm, r$dims)
    out[[nm]] <- if (is.na(i)) rep(v, n) else
      rep(rep(v, each = prod(shape[-seq_len(i)])), times = prod(shape[seq_len(i - 1)]))
  }
  out[[r$var]] <- r$values
  as.data.frame(out, check.names = FALSE)
}
## the baseline queries as parameterised requests (no Python source)
reqs <- list(
  single = list(key = "trmm", var = "pcp", method = "nearest",
                sel = list(latitude = -15.125, longitude = -75.125)),
  small  = list(key = "trmm",  var = "pcp"),
  small2 = list(key = "two",   var = "z"),
  step   = list(key = "synth", var = "tas", isel = list(time = 0L)),
  large  = list(key = "synth", var = "tas"))
get <- function(q, op = "arrays") do.call(ask, c(list(op = op), reqs[[q]]))

t_up <- system.time({
  ch <- mizu_channel(paste(readLines("mizu/worker.py"), collapse = "\n"),
                     launcher = mizu_py_launcher())
  for (k in names(files)) ask(op = "open", key = k, path = files[[k]])
})[["elapsed"]]
tim <- c(startup = t_up); ok <- list(); diffs <- list()
for (q in names(reqs)) {
  d <- rows(get(q)); b <- base$res[[q]]
  ok[[q]] <- identical(d, b)
  if (!ok[[q]]) diffs[[q]] <- all.equal(d, b)
  tim[[q]] <- tm(rows(get(q)), reps_for(q))
}
tim[["large_arrays_only"]] <- tm(get("large"), 3)   # no row building
## pandas long form across the channel: which types survive?
fr <- get("single", "frame"); fr_large <- get("large", "frame")
tim[["large_frame"]] <- tm(get("large", "frame"), 3)
mizu_close(ch)
print(round(tim, 4)); print(unlist(ok)); print(diffs)
cat("frame mode, single:\n"); str(fr); str(attributes(fr$time))
cat("frame mode identical to baseline (large):", identical(fr_large, base$res$large), "\n")
print(all.equal(fr_large, base$res$large))
saveRDS(list(tim = tim, ok = ok, diffs = diffs), "data/mizu.rds")
