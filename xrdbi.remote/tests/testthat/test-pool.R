test_that("pool results are identical to in-session xrdbi", {
  skip_if_no_xarray()
  f <- chunked_nc()
  con <- DBI::dbConnect(xrdbi::xarray(), f)
  p <- xr_pool(f, n = 2)
  on.exit(xr_pool_close(p))
  expect_length(unique(p$pids), 2)
  for (s in c("ds.tas", "ds.tas.isel(time=3)", "ds.tas.isel(time=slice(2, 9), lat=slice(3, 11))",
              "ds.tas.sel(lat=0.5, lon=10.5, method='nearest')")) {
    expect_identical(xr_pool_query(p, s), DBI::dbGetQuery(con, s))
    expect_identical(xr_pool_split(p, s), DBI::dbGetQuery(con, s))
  }
  ## more blocks than daemons, and more than chunks
  expect_identical(xr_pool_split(p, "ds.tas", blocks = 5), DBI::dbGetQuery(con, "ds.tas"))
  expect_identical(xr_pool_split(p, "ds.tas", blocks = 50), DBI::dbGetQuery(con, "ds.tas"))
  m <- xr_pool_split(p, "ds.tas", reduce = function(d) tapply(d$tas, d$time, mean),
                     combine = function(x) unlist(unname(x)))
  d <- DBI::dbGetQuery(con, "ds.tas")
  expect_equal(unname(m), unname(c(tapply(d$tas, d$time, mean))))
})

test_that("guards and errors come back from daemons", {
  skip_if_no_xarray()
  f <- chunked_nc()
  p <- xr_pool(f, n = 2)
  on.exit(xr_pool_close(p))
  expect_error(xr_pool_split(p, "ds.tas", max_cells = 100), "exceeds the guard")
  expect_error(xr_pool_query(p, "ds.tas", max_cells = 100), "guard")
  expect_error(xr_pool_query(p, "ds.nope"), "nope")
  ## reduced splits guard each block, not the whole
  expect_length(xr_pool_split(p, "ds.tas", reduce = nrow, max_cells = 600 * 6), 2)
})
