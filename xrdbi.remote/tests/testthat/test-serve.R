test_that("server answers identically and refuses what it should", {
  skip_if_no_xarray()
  skip_if_not_installed("processx")
  f <- chunked_nc()
  port <- 18000L + sample.int(1000, 1)
  script <- tempfile(fileext = ".R")
  writeLines(sprintf(paste0(
    "xrdbi.remote::xr_serve(list(d = list(dsn = '%s'), strict = list(dsn = '%s', max_cells = 1000)),",
    " url = 'http://127.0.0.1:%d', n = 2L, token = 'tok')"), f, f, port), script)
  srv <- processx::process$new(file.path(R.home("bin"), "Rscript"), script)
  on.exit(srv$kill())
  r <- xr_remote(sprintf("http://127.0.0.1:%d", port), token = "tok")
  for (i in 1:200) {
    if (tryCatch({ xr_remote_datasets(r); TRUE }, error = function(e) FALSE)) break
    Sys.sleep(0.1)
  }
  expect_named(xr_remote_datasets(r), c("d", "strict"))
  con <- DBI::dbConnect(xrdbi::xarray(), f)
  vars <- list(tas = c("time", "lat", "lon"))
  for (s in list(list(), list(isel = list(time = 2)),
                 list(sel = list(lat = c(5, -5)), isel = list(time = c(1, 4))),
                 list(sel = list(time = as.POSIXct("2020-01-05", tz = "UTC"))),
                 list(sel = list(lat = 0.4, lon = 3.3), method = "nearest"))) {
    want <- DBI::dbGetQuery(con, xr_spec_compile(do.call(xr_spec, c(list("d", "tas"), s)), vars))
    expect_identical(do.call(xr_remote_get, c(list(r, "d", "tas"), s)), want)
    expect_identical(do.call(xr_remote_get, c(list(r, "d", "tas", format = "rows"), s)), want)
  }
  st <- function(expr) tryCatch({ expr; 200L }, xr_remote_http_error = function(e) e$status)
  expect_equal(st(xr_remote_get(xr_remote(r$url), "d", "tas")), 401L)
  expect_equal(st(xr_remote_get(r, "/etc/passwd", "tas")), 404L)
  expect_equal(st(xr_remote_get(r, "d", "tas'];import os")), 400L)
  expect_equal(st(xr_remote_get(r, "strict", "tas")), 413L)
  expect_equal(st(xr_remote_get(r, "strict", "tas", isel = list(time = 0))), 200L)
})
