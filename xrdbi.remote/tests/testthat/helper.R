has_xarray <- function() {
  ok <- tryCatch(reticulate::py_module_available("xarray") &&
                 reticulate::py_module_available("pyarrow"), error = function(e) FALSE)
  isTRUE(ok)
}
skip_if_no_xarray <- function() skip_if_not(has_xarray(), "needs Python with xarray and pyarrow")

## a small netCDF with one chunk per time step: 12 x 20 x 30
chunked_nc <- function() {
  f <- tempfile(fileext = ".nc")
  reticulate::py_run_string(sprintf("
import numpy as np, pandas as pd, xarray as xr
rng = np.random.default_rng(1)
ds = xr.Dataset({'tas': (('time', 'lat', 'lon'), rng.normal(280, 5, (12, 20, 30)).astype('float32'))},
  coords={'time': pd.date_range('2020-01-01', periods=12, freq='D'),
          'lat': np.linspace(9.5, -9.5, 20), 'lon': np.linspace(0.5, 29.5, 30)})
ds.to_netcdf(r'%s', encoding={'tas': {'chunksizes': (1, 20, 30)}})
", f))
  f
}

has_pymizu <- function() {
  requireNamespace("mizu", quietly = TRUE) && nzchar(Sys.which("python3")) &&
    identical(suppressWarnings(system2("python3", c("-c", shQuote("import pymizu, xarray")),
                                       stdout = FALSE, stderr = FALSE)), 0L)
}
skip_if_no_mizu <- function() skip_if_not(has_pymizu(), "needs mizu and python3 with pymizu and xarray")
