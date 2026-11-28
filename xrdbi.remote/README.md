# xrdbi.remote (experimental)

xrdbi.remote is a companion to [xrdbi](https://github.com/mdsumner/xrdbi)
that runs its queries away from the main R session. xrdbi is unchanged
and is used as a dependency.

The package has three parts:

- **`xr_pool()`**: a pool of [mirai](https://mirai.r-lib.org) daemons,
  each holding its own xrdbi connection.
  - `xr_pool_query()` runs a statement on a free daemon.
  - `xr_pool_split()` splits a selection across the pool along storage
    chunks and returns either rows or reductions computed on the
    daemons.
- **`xr_serve()`**: a [nanonext](https://nanonext.r-lib.org) HTTP front
  end over a pool, serving a registry of datasets. Clients send
  structured selections and never Python. The server validates them,
  applies each dataset's size guard, and answers in Arrow IPC.
- **`xr_remote()`** and **`xr_remote_get()`**: the client. It returns
  the same data frame `dbGetQuery()` would.

It came out of a transports experiment. Measurements are in
[`RESULTS.md`](../RESULTS.md) and the proposal is in
[`ISSUE.md`](../ISSUE.md).

## A pool

```r
library(xrdbi.remote)
p <- xr_pool("data/synth.nc", n = 4)

xr_pool_query(p, "ds.tas.isel(time=0)")          # one daemon
rows <- xr_pool_split(p, "ds.tas")               # blocks of chunks, bound in order
means <- xr_pool_split(p, "ds.tas",              # reduce next to the data
  reduce = function(d) tapply(d$tas, d$time, mean),
  combine = function(x) unlist(unname(x)))
xr_pool_close(p)
```

**Cloud data.** For cloud data, pass the connection arguments as R
values. Each daemon declares its own Python packages:

```r
p <- xr_pool("gs://gcp-public-data-arco-era5/ar/full_37-1h-0p25deg-chunk-1.zarr-v3",
             n = 4, engine = "zarr", storage_options = list(token = "anon"),
             py_require = c("zarr", "gcsfs"))
```

**How connections reach the daemons.** Every task carries the
connection spec, and a daemon opens the connection on its first task and
keeps it after that. A daemon that restarts, or joins through
`daemons = list(url = ..., remote = ...)`, needs no setup step.
Connections never leave the daemons.

## A server and a client

```r
## server process
xr_serve(list(
    synth = list(dsn = "data/synth.nc"),
    era = list(dsn = "gs://.../full_37-1h-0p25deg-chunk-1.zarr-v3",
               args = list(engine = "zarr", storage_options = list(token = "anon")),
               py_require = c("zarr", "gcsfs"), max_cells = 5e6)),
  url = "http://127.0.0.1:8080", n = 4, token = Sys.getenv("XRDBI_TOKEN"))

## client
r <- xr_remote("http://127.0.0.1:8080", token = Sys.getenv("XRDBI_TOKEN"))
xr_remote_datasets(r)
xr_remote_get(r, "era", "2m_temperature",
  sel = list(latitude = c(-40, -44), longitude = c(144, 149),
             time = as.POSIXct(c("2020-01-01", "2020-01-02"), tz = "UTC")))
```

**What a request can carry.** A request is
`{dataset, var, sel, isel, method}`, the shape of `xrdbi::xr_query()`
without `tail`:

- `dataset` is a registry ID, never a path;
- the variable and dimension names are checked against the dataset;
- `sel` values are numbers or ISO times, and `isel` values are
  non-negative integers;
- `method` can only be `"nearest"`.

**What the server does with it.** It compiles the statement with
`xr_query()`, so no client text reaches Python.

**Status codes:**

| status | meaning |
|---|---|
| 401 | missing or wrong token |
| 404 | unknown dataset |
| 400 | anything invalid |
| 413 | over the size guard |
| 502 | a daemon failed |

**Response formats:**

- `"arrays"` (the default): coordinates and values, with rows built on
  the client. It is about 8× smaller than rows.
- `"rows"`: the long form, one Arrow IPC stream.

## Limits and status

**Experimental.** The API will change.

**The server is one R process.** Reads run concurrently on the daemons,
but every response passes through the server's event loop. Concurrency
pays off when reading dominates (cloud stores, slow decoding). It
doesn't when the cost is moving large results. In the benchmarks:

- 4 concurrent ERA5 requests: 2× faster with 4 daemons;
- 4 concurrent 37 MB local responses: no gain.

**Duplicated row building.** `xr_arrays_to_rows()` copies xrdbi's
row-building logic, because xrdbi does not export it. Exporting it from
xrdbi is the one upstream change this package would like.

**Python on every daemon.** Every daemon needs Python with xarray, and
pyarrow as well for the server's arrays format.

**The `:::` calls are deliberate.** Code sent to daemons calls this
package's internals by namespace, so the package must be installed
wherever daemons run. `R CMD check` reports this as a NOTE.
