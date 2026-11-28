## Shared by baseline.R and mirai.R: the files, the queries, a timer.
ext <- function(f) system.file("extdata/autotest", f, package = "xrdbi")
here <- function(f) normalizePath(file.path(
  if (nzchar(Sys.getenv("PROTO_DIR"))) Sys.getenv("PROTO_DIR") else ".", f))
files <- c(trmm  = ext("trmm.nc"),
           two   = ext("two_vars_scale_offset.nc"),
           synth = here("data/synth.nc"))
## name = list(file, statement, cells)
queries <- list(
  single = list("trmm",  "ds.pcp.sel(latitude=-15.125, longitude=-75.125, method='nearest')"),
  small  = list("trmm",  "ds.pcp"),
  small2 = list("two",   "ds.z"),
  step   = list("synth", "ds.tas.isel(time=0)"),                 # 64,800 cells
  large  = list("synth", "ds.tas")                               # 9,331,200 cells (guard 1e7)
)
## median elapsed seconds over `reps` runs (after one warm-up)
tm <- function(expr, reps = 5) {
  e <- substitute(expr); env <- parent.frame()
  eval(e, env)
  median(vapply(seq_len(reps), function(i)
    system.time(eval(e, env))[["elapsed"]], 1))
}
## per-time mean, the kind of reduction that can run next to the data
reduce_time <- function(d) rowsum(d$tas, as.numeric(d$time), reorder = FALSE)[, 1] /
  (nrow(d) / length(unique(d$time)))
reps_for <- function(q) if (q == "large") 3 else 10
