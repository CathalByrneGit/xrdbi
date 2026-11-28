## Baseline: xrdbi as is, reticulate in the main R session.
## Rscript proto/baseline.R  ->  proto/data/baseline.rds
suppressPackageStartupMessages({ library(DBI); library(xrdbi) })
source("common.R")
cons <- lapply(files, function(f) dbConnect(xarray(), f))
t_open <- tm({ c0 <- dbConnect(xarray(), files[["synth"]]); dbDisconnect(c0) })
res <- list(); tim <- c(open = t_open)
for (q in names(queries)) {
  qq <- queries[[q]]
  res[[q]] <- dbGetQuery(cons[[qq[[1]]]], qq[[2]])
  tim[[q]] <- tm(dbGetQuery(cons[[qq[[1]]]], qq[[2]]), reps_for(q))
}
## an in-session reduction for comparison with the daemon-side one
tim[["large_reduce"]] <- tm({
  d <- dbGetQuery(cons$synth, queries$large[[2]]); reduce_time(d)
}, 3)
steps <- sprintf("ds.tas.isel(time=%d)", as.integer(seq(0, 143, length.out = 16)))
tim[["16_steps"]] <- tm(lapply(steps, function(s) nrow(dbGetQuery(cons$synth, s))), 5)
str(lapply(res, dim))
print(round(tim, 4))
res$large_reduce <- reduce_time(res$large)
saveRDS(list(res = res, tim = tim), "data/baseline.rds")
