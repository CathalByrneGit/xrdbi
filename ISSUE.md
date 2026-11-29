<!-- Draft issue for mdsumner/xrdbi. Not posted. -->

# Pluggable transports: run queries somewhere other than the R session

## Summary

Today xrdbi reaches xarray in exactly one way: reticulate embeds Python
in the R session. I prototyped three alternatives (code linked below) to
see whether the DBI and dplyr interface could stay the same while the
xarray work runs elsewhere:

- **mirai** daemons, with xrdbi used as it is today;
- **mizu**, a shared-memory channel to a pymizu Python peer;
- **nanonext**, an HTTP server (`http_server()`) that takes structured,
  validated selections and returns Arrow.

All three returned results `identical()` to plain reticulate for every query
tested, including against the ARCO ERA5 zarr store on Google Cloud. I've
also packaged the mirai and nanonext pieces as a small companion
package, xrdbi.remote, with tests, to show what the proposal looks like
in practice. This issue proposes making the transport a pluggable layer, and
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

On ERA5 in the cloud (a 48-hour box over Tasmania: 48 chunk fetches of
2.3 MB each, 17,136 rows back):

| | time |
|---|---|
| in session | 0.41 s |
| in session, zarr `async.concurrency` = 40 | 0.29 s |
| mirai n = 4 | 0.23 s |

zarr 3 already fetches chunks concurrently inside one process, so
daemons give a modest 1.8× here. The gain levels off at about 490 MB/s.
Bigger wins need heavier per-chunk work, or daemons placed next to the
data.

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

## Evidence: nanonext HTTP over structured selections

A separate R process holds the xrdbi connections and serves them with
nanonext's `http_server()`.

**What crosses the wire.** Clients POST JSON shaped like `xr_query()`:
`{dataset, var, sel, isel, method}`. Datasets are IDs in a server-side
registry, never paths.

**What the server does before reading:**

- checks a bearer token;
- validates the variable and dimension names against the Dataset, and
  every value by type;
- compiles the statement with `xr_query()` (no client text ever reaches
  Python);
- applies the cell guard server-side, with a limit per dataset.

Every hostile request in the test set was refused before any data was
read: a missing token (401), a path given as the dataset (404),
injections through the variable, dimension, value and `method` (400), a
raw statement as the body (400), and over-guard reads (413).

Over loopback, all responses were `identical()` to reticulate, including
over HTTPS:

| 9.3M-row slab | time | bytes |
|---|---|---|
| reticulate, in session | 0.37 s | n/a |
| `/query`: long-form rows as Arrow IPC | 2.6 s | 299 MB |
| `/arrays`: coordinates and values as Arrow, rows built client-side with `rep()` | **0.81 s** | **37 MB** |
| `/arrays` over TLS | 1.2 s | 37 MB |
| `/stream`: chunk-aligned blocks over chunked transfer encoding | about 5 s | 299 MB |

Small requests take 7–30 ms. Two lessons:

- **Over a network, bytes are everything.** The long form repeats every
  coordinate per row, so shipping arrays and building rows on the
  client, as xrdbi already does in-session, is 8× smaller and 3×
  faster. That makes `arrays(selection)` the right transport primitive.
- **One server process can't read concurrently by itself.** Putting
  mirai workers behind the nanonext front end fixes that. In the
  companion package, 4 concurrent ERA5 requests are 2× faster with 4
  daemons (0.77 s to 0.38 s), and a single request costs the same as in
  session (0.18 s vs 0.20 s).
- **Large local responses still queue** in the single front-end
  process, so concurrency pays off where reading dominates, not where
  moving bytes does.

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
4. **NNG/HTTP**: a nanonext `http_server()` front end, prototyped here,
   that only accepts structured selections. It could be backed by mirai
   workers for concurrency.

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

The reticulate, mizu and nanonext (Arrow) paths agreed exactly here.
Over HTTP the wire types need defining: ISO strings for times in
requests, and Arrow `timestamp[us, UTC]` in responses. Nanosecond
timestamps trigger precision warnings in R. Edge cases still to check:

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
from `xr_chunks()` fits naturally. The nanonext prototype streams
chunk-aligned Arrow blocks with `handler_stream()`. It is correct and
bounds server memory, but the client still waited for the whole body,
so the next step is a WebSocket or an incremental reader.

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

A working draft of (b) is in `xrdbi.remote/` on the experiment branch:

- `xr_pool()`, `xr_pool_query()` and `xr_pool_split()`: daemons that
  open their connection lazily from a spec carried by every task, so
  there is no setup step and reconnects need no special handling;
- `xr_serve()`: a nanonext front end over the pool, with a registry,
  validation and per-dataset guards;
- `xr_remote_get()`: the client;
- `xr_mizu()`: a same-machine pool of Python workers over shared memory.
  9.3M values arrive in R in about 0.04 s, and rows are identical to
  `dbGetQuery()`.

Its only workaround for missing upstream pieces is a copy of the
arrays-to-rows renderer.

## Next steps (if there's interest)

1. Export or refactor the array-to-rows renderer so it can consume
   arrays from any source.
2. Review the mirai transport, already drafted in xrdbi.remote: a pool,
   lazy per-daemon connections, and chunk-split fetch and reduce.
3. Review the mizu transport, drafted in xrdbi.remote. Its gaps would
   close if xrdbi accepted arrays from a transport: today mizu workers
   use xarray directly, without xrdbi's parameters, dplyr or chunk
   maps.
4. The NNG/HTTP transport, drafted in xrdbi.remote with `/arrays` as
   the default response and mirai workers behind it, still needs:
   - quotas and timeouts;
   - dplyr compiling to the JSON spec;
   - a DBI driver over the client, so `dbConnect(xr_remote_driver(), url)`
     works.

   Compare it with being an xpublish client.

Prototype code, timings and versions: `proto/` and `RESULTS.md` on the
experiment branch.
