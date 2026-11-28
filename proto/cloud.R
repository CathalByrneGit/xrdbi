## Cloud test: ARCO ERA5 zarr on Google Cloud (anonymous), in session vs
## mirai daemons. Every hour of the store is one global chunk, so a small
## box over many hours is read-bound: many chunk fetches, few rows back.
## Run from proto/:  Rscript cloud.R  ->  data/cloud.rds
suppressPackageStartupMessages({ library(DBI); library(xrdbi); library(mirai) })
era <- "gs://gcp-public-data-arco-era5/ar/full_37-1h-0p25deg-chunk-1.zarr-v3"
open_era <- function() {
  reticulate::py_require(c("zarr", "gcsfs"))
  dbConnect(xarray(), era, engine = "zarr",
            storage_options = reticulate::dict(token = "anon"))
}
v <- "ds['2m_temperature']"
hrs <- 48L   # 2020-01-01T00 .. 2020-01-02T23: 48 chunks
qs <- list(
  box  = sprintf("%s.isel(time=slice(%d, %d)).sel(latitude=slice(-40, -44), longitude=slice(144, 149))",
                 v, 1051896L, 1051896L + hrs),            # Tasmania, 357 cells/hour
  hour = sprintf("%s.isel(time=%d)", v, 1051896L))        # one global hour, 1,038,240 cells
tm <- function(expr, reps = 5) { e <- substitute(expr); env <- parent.frame(); eval(e, env)
  median(vapply(seq_len(reps), function(i) system.time(eval(e, env))[["elapsed"]], 1)) }
t0 <- system.time(con <- open_era())[["elapsed"]]
stopifnot(dbGetQuery(con, sprintf("%s.isel(time=1051896)", v))$time[1] ==
          as.POSIXct("2020-01-01", tz = "UTC"))       # index 1051896 is 2020-01-01T00
base <- lapply(qs, function(s) dbGetQuery(con, s)); ok <- list()
## zarr fetches chunks concurrently inside one process (async.concurrency,
## default 10): time the session at the default and at 40
zcfg <- function(k) invisible(reticulate::import("zarr")$config$set(reticulate::dict(`async.concurrency` = k)))
tim <- list(session = c(open = t0, box = tm(dbGetQuery(con, qs$box)),
                        hour = tm(dbGetQuery(con, qs$hour))))
zcfg(40L)
ok[["box_session_c40"]] <- identical(dbGetQuery(con, qs$box), base$box)
tim$session_c40 <- c(box = tm(dbGetQuery(con, qs$box)))
zcfg(10L)
## daemons: split the box by storage chunk (xr_chunks, metadata only)
blocks_for <- function(n) {
  ch <- xr_chunks(con, qs$box)
  g <- ceiling(seq_len(nrow(ch)) * n / nrow(ch))
  ## time_start/stop may be store positions or selection positions
  off <- if (min(ch$time_start) < 1051896) 1051896L else 0L
  stopifnot(nrow(ch) == hrs)
  data.frame(a = as.integer(tapply(ch$time_start, g, min)) + off,
             b = as.integer(tapply(ch$time_stop, g, max)) + off)
}
box_stmt <- sub("slice\\(1051896, 1051944\\)", "slice(%d, %d)", qs$box)
run_split <- function(blocks, f) mirai_map(blocks, function(a, b)
  f(dbGetQuery(.GlobalEnv$con, sprintf(box_stmt, a, b))), box_stmt = box_stmt, f = f)[.stop]
for (n in c(1, 2, 4, 8)) {
  t_up <- system.time({
    daemons(n)
    everywhere({ suppressPackageStartupMessages({ library(DBI); library(xrdbi) })
                 .GlobalEnv$con <- open_era(); NULL }, open_era = open_era, era = era)[.stop]
  })[["elapsed"]]
  b <- blocks_for(n)
  rows <- function() vctrs::vec_rbind(!!!run_split(b, identity))
  means <- function() unlist(run_split(b, function(d) {
    k <- length(unique(d$time)); colMeans(matrix(d[["2m_temperature"]], ncol = k)) }))
  ok[[paste0("box_n", n)]] <- identical(rows(), base$box)
  ok[[paste0("mean_n", n)]] <- isTRUE(all.equal(means(),
    colMeans(matrix(base$box[["2m_temperature"]], ncol = hrs)), tolerance = 0))
  hour1 <- function() mirai(dbGetQuery(.GlobalEnv$con, s), s = qs$hour)[]
  ok[[paste0("hour_n", n)]] <- identical(hour1(), base$hour)
  tim[[paste0("mirai", n)]] <- c(open = t_up, box = tm(rows()), hour = tm(hour1()))
  daemons(0)
  cat("n =", n, "\n"); print(round(tim[[paste0("mirai", n)]], 3))
}
print(lapply(tim[c("session", "session_c40")], round, 3)); print(unlist(ok))
saveRDS(list(tim = tim, ok = ok, rows = sapply(base, nrow)), "data/cloud.rds")
