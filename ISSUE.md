<!-- Draft issue for mdsumner/xrdbi. Not posted. -->

# Pluggable transports: run queries somewhere other than the R session

## Summary

Today xrdbi reaches xarray in exactly one way: reticulate embeds Python
in the R session. I prototyped two alternatives (code linked below) to
see whether the DBI and dplyr interface could stay the same while the
xarray work runs elsewhere:

- **mirai** daemons, with xrdbi used as it is today;
- **mizu**, a shared-memory channel to a pymizu Python peer.

Both returned results `identical()` to plain reticulate for every query
tested. This issue proposes making the transport a pluggable layer, and
asks whether that layer belongs inside xrdbi or in a companion package.

## Evidence: mirai, with no change to xrdbi

Each daemon loads xrdbi and opens its connections once in `everywhere()`.
After that, a query is `mirai(dbGetQuery(.GlobalEnv$con, stmt))`. This
was tested on 4 vCPUs, with a 9.3M-cell float32 netCDF that sits just
under the size guard, plus the bundled `trmm.nc` and
`two_vars_scale_offset.nc`. Times are median elapsed seconds:

| | reticulate | mirai n=1 | n=2 | n=4 |
|---|---|---|---|---|
| single value / 1,600 cells | 0.007 / 0.006 | 0.008 / 0.008 | 0.007 / 0.008 | 0.007 / 0.007 |
| 9.3M rows back to the session, one daemon | 0.37 | 1.11 | 0.98 | 1.01 |
| 9.3M rows split by `xr_chunks()` across daemons | n/a | 1.24 | 0.76 | 0.61 |
| per-time mean computed on the daemons | 0.86 | 0.99 | 0.53 | **0.35** |
| 16 independent one-step queries | 0.10 | 0.13 | 0.06 | **0.044** |
| pool startup (one-time) | 0.47 | 1.9 | 2.0 | 2.2 |

What the numbers show:

- Results are `identical()` at every n, including column order, POSIXct
  in UTC, and row names.
- mirai adds about 1–5 ms per query.
- Shipping millions of rows back to the session is the cost. R
  serialisation of the 299 MB frame takes about 0.45 s.
- mirai helps when the work stays near the data (reductions) and when
  there is concurrency (many queries, several users, HPC or cloud nodes
  close to the store).
- `xr_chunks()` turned out to be a useful partitioner: plan on a
  daemon, run blocks of chunks, then bind with `vctrs::vec_rbind()`.

## Evidence: mizu (R host, Python peer, shared memory)

A 53-line pymizu peer holds the Datasets and answers parameterised
requests shaped like `xr_query(vars, sel, isel, method)`. Coordinates
and values come back as zero-copy views:

- moving the 9.3M values plus coordinates takes **0.036 s**, compared
  with about 0.48 s through mirai serialisation;
- rows built in R from those views take 0.36 s, the same as reticulate;
- small requests round-trip in about 1–2 ms.

There were no type changes on this test set: POSIXct arrives in UTC and
doubles stay doubles. The catch is that the client had to re-implement
the row building, because xrdbi has no seam where the Python side can be
swapped. That seam is the main ask of this issue.

## Proposal

A small transport interface that the connection holds. Roughly, it
would provide:

- `open(dsn, ...)`
- `schema()`: dims, variables, coordinates, dtypes
- `size(selection)`: for the guard
- `arrays(selection)`: values plus coordinates
- `chunks(selection)`
- `close()`

The renderer that already builds rows with `rep()` from arrays would
stay in R and be shared by all transports. The transports could be:

1. **reticulate** (the default, as today);
2. **mirai**: a pool of daemons, each with its own reticulate
   connection;
3. **mizu**: a same-machine Python peer or pool returning zero-copy
   arrays and Arrow;
4. **NNG/HTTP**: a nanonext `http_server()` or pynng service. This is
   for later, and it only accepts structured selections.

The selection that crosses a transport should be the structured spec
(`vars`, `sel`, `isel`, `method`), which `xr_query()` already takes and
which dplyr already compiles to. That way only the reticulate transport
ever evaluates free-form Python.

## Things to decide

### Security

A statement is arbitrary Python, so raw statements must never cross a
network. mirai is acceptable for raw statements only because a mirai
daemon already runs arbitrary R for its owner. A network transport
should:

- take only the structured spec, with names validated against the
  Dataset and values validated by type;
- enforce the cell guard server-side;
- add TLS, authentication, quotas and timeouts.

The `tail` argument and free statements would stay local only.

### Worker state

Connections live per worker and are not serialisable. A connection
returned from a daemon arrives silently `DISCONNECTED`. Plain
assignments in mirai's `everywhere()` don't persist, so state must be
written to `.GlobalEnv` explicitly. A transport has to own the setup,
the reconnect when a daemon restarts or joins, and a check that each
worker is ready.

### Python environment per worker

Each mirai daemon starts its own Python. Remote nodes need the
environment provisioned (`RETICULATE_PYTHON`, or `py_require()` and uv)
as part of daemon startup.

### Types

The reticulate and mizu paths agreed exactly here. Edge cases still to
check:

- cftime and non-standard calendars;
- string, bytes and object coordinates;
- 2-D coordinates;
- float32 sent directly rather than cast to float64;
- mizu's declined types (POSIXlt, nested and decimal Arrow columns).

Classed result columns need their package loaded in the session: the
`wk::rct` geometry column arrived corrupt without wk.

### Streaming

The design notes already list "streaming fetch aligned to chunks" as
future work. Transports make this more pressing, because a remote fetch
of 10M rows is dominated by transfer. `dbFetch(n)` over chunk blocks
from `xr_chunks()` fits naturally.

### Overlap with existing tools

- **xpublish** already serves xarray Datasets over HTTP, with zarr and
  OPeNDAP-style plugins.
- **OPeNDAP/THREDDS** and **TiTiler** (tiles and COG-style raster
  access) cover remote access.

An NNG/HTTP transport could be a *client* of xpublish's zarr endpoint
rather than a new server. The niche that is new here is the DBI and
dplyr semantics, the size guard, and R-side rendering, not the serving
itself.

### Scope

There are two options:

- **(a)** a transport interface in xrdbi, with reticulate built in and
  the others in suggested packages;
- **(b)** a companion package (for example, `xrdbi.remote`) that
  provides mirai, mizu and NNG transports on top of an exported xrdbi
  renderer.

I lean towards (b): xrdbi keeps one hard dependency on reticulate and
exports the array-to-rows renderer plus the guard.

## Next steps (if there's interest)

1. Export or refactor the array-to-rows renderer so it can consume
   arrays from any source.
2. Write a mirai transport as a thin wrapper: a pool, setup and
   reconnect, and chunk-split fetch.
3. Write a mizu transport: a pymizu worker and a `mizu_pool()` for
   parallel reads.
4. Design notes, then a prototype, for an NNG/HTTP transport over the
   structured spec, or as an xpublish client.

Prototype code, timings and versions: `proto/` and `RESULTS.md` on the
experiment branch.
