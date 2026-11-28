vars <- list(tas = c("time", "lat", "lon"), pcp = c("time", "lat", "lon"))
status <- function(expr) tryCatch({ expr; 200L }, xr_remote_bad = function(e) e$status)

test_that("valid specs compile with xr_query()", {
  expect_equal(xr_spec_compile(list(var = "tas"), vars), xrdbi::xr_query(vars = "tas"))
  s <- xr_spec("d", "tas", sel = list(lat = c(5, -5)), isel = list(time = 0))
  expect_equal(xr_spec_compile(s, vars),
               xrdbi::xr_query(vars = "tas", sel = list(lat = c(5, -5)), isel = list(time = 0L)))
  s <- xr_spec("d", "tas", sel = list(time = as.POSIXct("2020-01-02", tz = "UTC")))
  expect_equal(s$sel$time, "2020-01-02T00:00:00")
  expect_match(xr_spec_compile(s, vars), "2020-01-02T00:00:00", fixed = TRUE)
  expect_match(xr_spec_compile(list(var = "tas", sel = list(lat = 1), method = "nearest"), vars),
               "method='nearest'", fixed = TRUE)
})

test_that("anything else is refused with a status", {
  expect_equal(status(xr_spec_compile(list(var = "nope"), vars)), 400L)
  expect_equal(status(xr_spec_compile(list(var = "tas'] + __import__('os')"), vars)), 400L)
  expect_equal(status(xr_spec_compile(list(var = "tas", isel = list(`time=0); x(` = 0)), vars)), 400L)
  expect_equal(status(xr_spec_compile(list(var = "tas", sel = list(time = "2020-01-01'); x('")), vars)), 400L)
  expect_equal(status(xr_spec_compile(list(var = "tas", sel = list(lat = c(1, 2, 3))), vars)), 400L)
  expect_equal(status(xr_spec_compile(list(var = "tas", isel = list(time = -1)), vars)), 400L)
  expect_equal(status(xr_spec_compile(list(var = "tas", isel = list(time = 1.5)), vars)), 400L)
  expect_equal(status(xr_spec_compile(list(var = "tas", method = "pad"), vars)), 400L)
  expect_equal(status(xr_spec_compile(list(var = "tas", tail = ".values"), vars)), 400L)
  expect_equal(status(xr_spec_compile("ds.tas", vars)), 400L)
})
