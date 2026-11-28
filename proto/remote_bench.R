## Benchmarks for the xrdbi.remote package (install it first:
## R CMD INSTALL xrdbi.remote). Run from proto/:  Rscript remote_bench.R
## 1. xr_pool / xr_pool_split against in-session xrdbi (local file)
## 2. xr_serve with 1 vs 4 daemons: concurrent requests, local and cloud
suppressPackageStartupMessages({ library(DBI); library(xrdbi); library(xrdbi.remote) })
source("common.R")
base <- readRDS("data/baseline.rds")
med <- function(f, k = 3) { f(); median(replicate(k, system.time(f())[["elapsed"]])) }
out <- list(ok = list())

## 1. pool ------------------------------------------------------------
for (n in c(1, 2, 4)) {
  p <- xr_pool(files[["synth"]], n = n)
  red <- function(d) rowsum(d$tas, as.numeric(d$time), reorder = FALSE)[, 1] /
    (nrow(d) / length(unique(d$time)))
  out$ok[[paste0("split_n", n)]] <- identical(xr_pool_split(p, "ds.tas"), base$res$large)
  out$ok[[paste0("reduce_n", n)]] <- identical(
    xr_pool_split(p, "ds.tas", reduce = red, combine = unlist), base$res$large_reduce)
  out$pool[[paste0("n", n)]] <- c(
    query_step = med(function() xr_pool_query(p, queries$step[[2]]), 10),
    split_rows = med(function() xr_pool_split(p, "ds.tas")),
    split_reduce = med(function() xr_pool_split(p, "ds.tas", reduce = red, combine = unlist)))
  xr_pool_close(p)
}
## the same subset split against in-session
con <- dbConnect(xarray(), files[["synth"]])
sub <- "ds.tas.isel(time=slice(7, 50), latitude=slice(10, 60))"
p <- xr_pool(files[["synth"]], n = 4)
out$ok$split_subset <- identical(xr_pool_split(p, sub), dbGetQuery(con, sub))
xr_pool_close(p)

## 2. server ----------------------------------------------------------
serve <- function(reg_code, port, n) {
  f <- tempfile(fileext = ".R")
  writeLines(c("library(xrdbi.remote); source('common.R')",
    sprintf("xr_serve(%s, url = 'http://127.0.0.1:%d', n = %dL, token = 'tok')",
            reg_code, port, n)), f)
  p <- processx::process$new("Rscript", f, stdout = "", stderr = "")
  r <- xr_remote(sprintf("http://127.0.0.1:%d", port), token = "tok")
  for (i in 1:300) {
    if (tryCatch({ xr_remote_datasets(r); TRUE }, error = function(e) FALSE)) break
    if (!p$is_alive()) stop("server died"); Sys.sleep(0.2)
  }
  list(p = p, r = r)
}
fire <- function(r, specs, path = "/arrays") invisible(nanonext::collect_aio(lapply(specs, function(s)
  nanonext::ncurl_aio(paste0(r$url, path), convert = FALSE, method = "POST",
    headers = c(Authorization = "Bearer tok"),
    data = jsonlite::toJSON(s, auto_unbox = TRUE, digits = NA)))))

local_reg <- "list(synth = list(dsn = files[['synth']]))"
era_reg <- paste0("list(era = list(dsn = 'gs://gcp-public-data-arco-era5/ar/",
  "full_37-1h-0p25deg-chunk-1.zarr-v3', args = list(engine = 'zarr', ",
  "storage_options = list(token = 'anon')), py_require = c('zarr', 'gcsfs')))")
t2020 <- 1051896L
## 24 hours over Tasmania: 24 global chunks read, 8,568 rows back
box <- function(day) xr_spec("era", "2m_temperature",
  sel = list(latitude = c(-40, -44), longitude = c(144, 149)),
  isel = list(time = c(t2020 + 24L * day, t2020 + 24L * (day + 1L))))
for (n in c(1, 4)) {
  s <- serve(local_reg, 8200 + n, n)
  big <- list(xr_spec("synth", "tas")); step <- list(xr_spec("synth", "tas", isel = list(time = 3)))
  out$serve_local[[paste0("n", n)]] <- c(
    big_1 = med(function() fire(s$r, big)), big_4 = med(function() fire(s$r, rep(big, 4))),
    step_1 = med(function() fire(s$r, step), 10), step_16 = med(function() fire(s$r, rep(step, 16))))
  s$p$kill()
  s <- serve(era_reg, 8210 + n, n)
  if (n == 1) {   # correctness against in-session, through the client
    e <- dbConnect(xarray(), "gs://gcp-public-data-arco-era5/ar/full_37-1h-0p25deg-chunk-1.zarr-v3",
                   engine = "zarr", storage_options = reticulate::dict(token = "anon"))
    sp <- box(0); stmt <- xr_spec_compile(sp, list(`2m_temperature` = c("time", "latitude", "longitude")))
    out$ok$era_box <- identical(xr_remote_get(s$r, "era", "2m_temperature", sel = sp$sel,
                                              isel = sp$isel), dbGetQuery(e, stmt))
    out$era_session_box <- med(function() dbGetQuery(e, stmt))
  }
  out$serve_era[[paste0("n", n)]] <- c(
    box_1 = med(function() fire(s$r, list(box(0)))),
    box_4 = med(function() fire(s$r, lapply(1:4, box))))
  s$p$kill()
}
str(out)
saveRDS(out, "data/remote_bench.rds")
