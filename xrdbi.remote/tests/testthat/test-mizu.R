test_that("mizu results are identical to in-session xrdbi", {
  skip_if_no_xarray(); skip_if_no_mizu()
  f <- chunked_nc()
  con <- DBI::dbConnect(xrdbi::xarray(), f)
  m <- xr_mizu(f, n = 2)
  on.exit(xr_mizu_close(m))
  expect_length(unique(m$pids), 2)
  for (s in c("ds.tas", "ds.tas.isel(time=3)", "ds.tas.isel(time=slice(2, 9), lat=slice(3, 11))",
              "ds.tas.sel(lat=0.5, lon=10.5, method='nearest')", "ds[['tas']].isel(lon=0)")) {
    want <- DBI::dbGetQuery(con, s)
    expect_identical(xr_mizu_query(m, s), want)
    expect_identical(xr_mizu_split(m, s), want)
    expect_identical(xr_mizu_split(m, s, blocks = 5), want)
  }
  a <- xr_mizu_arrays(m, "ds.tas")
  expect_equal(a$shape, c(12, 20, 30))
  expect_length(a$values, 7200)
  expect_s3_class(a$coords$time, "POSIXct")
})

test_that("mizu guards and errors", {
  skip_if_no_mizu()
  f <- chunked_nc()
  m <- xr_mizu(f, n = 1)
  on.exit(xr_mizu_close(m))
  expect_error(xr_mizu_query(m, "ds.tas", max_cells = 100), "exceeds the guard")
  expect_error(xr_mizu_split(m, "ds.tas", max_cells = 100), "exceeds the guard")
  expect_error(xr_mizu_query(m, "ds.nope"), "nope")
  expect_identical(nrow(xr_mizu_query(m, "ds.tas", max_cells = 100, force = TRUE)), 7200L)
})
