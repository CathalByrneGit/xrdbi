## Benchmarks for the mizu transport in xrdbi.remote (local file).
## Run from proto/ after baseline.R:  Rscript mizu_bench.R  ->  data/mizu_bench.rds
suppressPackageStartupMessages(library(xrdbi.remote))
source("common.R")
base <- readRDS("data/baseline.rds")
med <- function(f, k = 5) { f(); median(replicate(k, system.time(f())[["elapsed"]])) }
steps <- sprintf("ds.tas.isel(time=%d)", as.integer(seq(0, 143, length.out = 16)))
out <- list(ok = list(), tim = list())
for (n in c(1, 4)) {
  st <- system.time(m <- xr_mizu(files[["synth"]], n = n))[["elapsed"]]
  out$ok[[paste0("query_n", n)]] <- identical(xr_mizu_query(m, "ds.tas"), base$res$large)
  out$ok[[paste0("split_n", n)]] <- identical(xr_mizu_split(m, "ds.tas"), base$res$large)
  out$ok[[paste0("step_n", n)]] <- identical(xr_mizu_query(m, steps[1]), base$res$step)
  out$tim[[paste0("n", n)]] <- c(
    startup = st,
    step = med(function() xr_mizu_query(m, steps[1]), 20),
    large_arrays = med(function() xr_mizu_arrays(m, "ds.tas")),
    large_rows = med(function() xr_mizu_query(m, "ds.tas")),
    large_split = med(function() xr_mizu_split(m, "ds.tas")),
    steps16_seq = med(function() lapply(steps, function(s) xr_mizu_arrays(m, s))),
    steps16_par = med(function() lapply(lapply(steps, function(s)
      xrdbi.remote:::mizu_task_submit(m, "arrays", s, 1e7, FALSE)),
      xrdbi.remote:::mizu_task_collect)))
  xr_mizu_close(m)
}
for (q in c("single", "small")) {
  m <- xr_mizu(files[["trmm"]], n = 1)
  out$ok[[q]] <- identical(xr_mizu_query(m, queries[[q]][[2]]), base$res[[q]])
  xr_mizu_close(m)
}
m <- xr_mizu(files[["two"]], n = 1)
out$ok$small2 <- identical(xr_mizu_query(m, queries$small2[[2]]), base$res$small2)
xr_mizu_close(m)
print(lapply(out$tim, round, 4)); print(unlist(out$ok))
saveRDS(out, "data/mizu_bench.rds")
