## mirai transport prototype: each daemon loads xrdbi, opens the files
## once, and answers dbGetQuery() calls. xrdbi itself is unchanged.
## Run from proto/ after baseline.R:  Rscript mirai.R  ->  data/mirai.rds
suppressPackageStartupMessages(library(mirai))
source("common.R")
base <- readRDS("data/baseline.rds")
## run `f(file, stmt)` on one daemon (whichever is free)
on_daemon <- function(file, stmt)
  mirai(dbGetQuery(.GlobalEnv$cons[[file]], stmt), file = file, stmt = stmt)[]
## split the large selection by storage chunk (xr_chunks, metadata only,
## planned on a daemon) into n contiguous time blocks
plan_blocks <- function(n) {
  ## return plain columns: the wk geometry column arrives corrupt in a
  ## session that has not loaded wk
  ch <- mirai(xr_chunks(.GlobalEnv$cons$synth, s)[c("time_start", "time_stop")],
              s = queries$large[[2]])[]
  g <- ceiling(seq_len(nrow(ch)) * n / nrow(ch))
  data.frame(a = as.integer(tapply(ch$time_start, g, min)),
             b = as.integer(tapply(ch$time_stop, g, max)))
}
block_stmt <- "ds.tas.isel(time=slice(%d, %d))"
## vctrs::vec_rbind: identical to do.call(rbind, .) here, ~5x faster
par_large <- function(blocks) vctrs::vec_rbind(!!!mirai_map(blocks, function(a, b)
  dbGetQuery(.GlobalEnv$cons$synth, sprintf(block_stmt, a, b)),
  block_stmt = block_stmt)[.stop])
par_reduce <- function(blocks) unlist(mirai_map(blocks, function(a, b)
  reduce_time(dbGetQuery(.GlobalEnv$cons$synth, sprintf(block_stmt, a, b))),
  block_stmt = block_stmt)[.stop])
same <- function(x, y) isTRUE(identical(x, y))

out <- list()
for (n in c(1, 2, 4)) {
  t_up <- system.time({
    daemons(n)
    pids <- everywhere({
      suppressPackageStartupMessages({ library(DBI); library(xrdbi) })
      .GlobalEnv$cons <- lapply(files, function(f) dbConnect(xarray(), f))
      .GlobalEnv$reduce_time <- reduce_time
      c(r = Sys.getpid(), py = reticulate::import("os")$getpid())
    }, files = files, reduce_time = reduce_time)[.stop]
  })[["elapsed"]]
  tim <- c(startup = t_up); ok <- c()
  for (q in names(queries)) {
    qq <- queries[[q]]
    ok[[q]] <- same(on_daemon(qq[[1]], qq[[2]]), base$res[[q]])
    tim[[q]] <- tm(on_daemon(qq[[1]], qq[[2]]), reps_for(q))
  }
  ## transport only: the large frame already built on every daemon
  everywhere(.GlobalEnv$big <- dbGetQuery(.GlobalEnv$cons$synth, s),
             s = queries$large[[2]])[.stop]
  tim[["large_transfer_only"]] <- tm(mirai(.GlobalEnv$big)[], 3)
  everywhere(rm(big, envir = .GlobalEnv))[]
  ## 16 independent one-step queries, sequential in session vs fanned out
  steps <- sprintf("ds.tas.isel(time=%d)", as.integer(seq(0, 143, length.out = 16)))
  tim[["16_steps"]] <- tm(mirai_map(steps, function(s)
    nrow(dbGetQuery(.GlobalEnv$cons$synth, s)))[.stop], 5)
  ## split the large slab across daemons by chunk, row-bind in session
  blocks <- plan_blocks(n)
  ok[["large_split"]] <- same(par_large(blocks), base$res$large)
  tim[["large_split"]] <- tm(par_large(blocks), 3)
  ## reduce next to the data: daemons return a value per time step
  ok[["large_reduce"]] <- same(par_reduce(blocks), base$res$large_reduce)
  tim[["large_reduce"]] <- tm(par_reduce(blocks), 3)
  daemons(0)
  out[[as.character(n)]] <- list(tim = tim, ok = ok, pids = pids)
  cat(sprintf("n=%d  distinct R/Python pids: %d/%d\n", n,
              length(unique(sapply(pids, `[`, "r"))),
              length(unique(sapply(pids, `[`, "py")))))
  print(round(tim, 4)); print(unlist(ok))
}
saveRDS(out, "data/mirai.rds")
