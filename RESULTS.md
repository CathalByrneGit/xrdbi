# xrdbi transports experiment: results

Can xrdbi queries run somewhere other than the main R session, with the
DBI interface unchanged? On one machine, yes. Three prototypes returned
results `identical()` to plain reticulate for every query tested:
**mirai** daemons, **mizu** shared memory, and a **nanonext** HTTP server
that takes structured, validated requests. The same held against cloud
data (ERA5 zarr on Google Cloud). The mirai and nanonext pieces are now
a small companion package, [`xrdbi.remote/`](xrdbi.remote/), with 70
passing tests. The package now has a mizu transport as well. xrdbi's package code was not modified.

## Setup

| | |
|---|---|
| Machine | 4 vCPU Intel Xeon @ 2.30 GHz, 15 GB RAM, Ubuntu 24.04 (cloud container) |
| R | 4.3.3 |
| R packages | xrdbi 0.0.1.9038 (commit `b0a5157`), DBI 1.3.0, dplyr 1.2.1, reticulate 1.47.0, mirai 2.7.4, nanonext 1.10.4, mizu 0.1.1, vctrs 0.7.3, nanoarrow 0.9.0, later 1.4.8, jsonlite 2.0.0, processx 3.10.0 |
| Python | 3.13.18; xarray 2026.9.0, netCDF4 1.7.5.1.post1, numpy 2.5.3, pandas 3.0.5, pymizu 0.1.1, pyarrow 26.0.1, zarr 3.4.2, gcsfs 2026.10.1 |
| Python env | system Python, `RETICULATE_PYTHON=/usr/local/bin/python3` in `~/.Renviron` (so each daemon picks up the same interpreter) |

### Data and queries

The bundled fixtures are tiny (the largest variable has 1,600 cells), so
`proto/make_synth.py` writes `proto/data/synth.nc`. It is a deterministic
float32 `tas` variable of size 144 × 180 × 360, which is 9,331,200 cells,
just under xrdbi's default 10-million-cell size guard. It is stored with
one chunk per time step. The file is generated, not committed.

| name | file | statement | rows |
|---|---|---|---|
| `single` | trmm.nc | `ds.pcp.sel(latitude=-15.125, longitude=-75.125, method='nearest')` | 1 |
| `small` | trmm.nc | `ds.pcp` | 1,600 |
| `small2` | two_vars_scale_offset.nc | `ds.z` | 441 |
| `step` | synth.nc | `ds.tas.isel(time=0)` | 64,800 |
| `large` | synth.nc | `ds.tas` | 9,331,200 |

### How to run

```sh
cd proto
python3 make_synth.py         # writes data/synth.nc
Rscript baseline.R            # writes data/baseline.rds (the reference results)
Rscript mirai.R               # n = 1, 2, 4 daemons; checks identical() against the baseline
Rscript mizu/client.R         # one pymizu peer; checks identical() against the baseline
Rscript nanonext/client.R     # starts nanonext/server.R (HTTP, then HTTPS) and queries it
Rscript cloud.R               # ERA5 on Google Cloud: in session vs mirai n = 1, 2, 4, 8 (~4 GB download)
R CMD INSTALL ../xrdbi.remote && Rscript remote_bench.R   # the package: pool, server, cloud server (~2 GB)
Rscript mizu_bench.R          # the package's mizu transport (local file)
```

## Timings

The figures are median elapsed seconds: 10 repeats for small queries and
3 for large ones, each after a warm-up run. Every query returns a full
`data.frame` in the main session unless the row says otherwise.

| | reticulate (baseline) | mirai n=1 | mirai n=2 | mirai n=4 | mizu (1 peer) |
|---|---|---|---|---|---|
| startup ¹ | 0.47 cold / 0.016 warm | 1.86 | 1.99 | 2.17 | 0.40 |
| `single` | 0.007 | 0.008 | 0.007 | 0.007 | 0.002 ⁴ |
| `small` | 0.006 | 0.008 | 0.008 | 0.007 | 0.002 ⁴ |
| `small2` | 0.005 | 0.006 | 0.005 | 0.006 | 0.001 ⁴ |
| `step` (64,800 rows) | 0.008 | 0.013 | 0.011 | 0.012 | 0.003 ⁴ |
| `large` (9.3M rows), one worker | **0.368** | 1.107 | 0.984 | 1.011 | **0.359** ⁴ |
| `large`, split by chunk across daemons ² | n/a | 1.241 | 0.756 | 0.607 | n/a |
| `large`, transfer only ³ | n/a | 0.483 | 0.423 | 0.510 | 0.036 (arrays only) |
| `large`, per-time mean (144 values) | 0.856 | 0.985 | 0.527 | **0.347** | n/a |
| 16 independent `step` queries | 0.101 | 0.125 | 0.062 | **0.044** | n/a |

¹ Baseline cold: the first `dbConnect()` in a fresh R session, including
reticulate starting Python. Baseline warm: later connects. mirai: the
time for `daemons(n)` plus `everywhere()` to load xrdbi and open all
three files on every daemon. mizu: spawning the Python peer and opening
the three files.
² `xr_chunks()` runs on a daemon to plan the split (metadata only). Its
144 time chunks are grouped into n contiguous blocks, each daemon runs
`ds.tas.isel(time=slice(a, b))`, and the main session binds the parts
with `vctrs::vec_rbind()`.
³ The 9.3M-row frame (299 MB serialised) is already built on the daemon,
so this times only the return trip. For mizu, it is the raw coordinate
and value arrays, which arrive as shared-memory views.
⁴ The mizu client does **not** go through xrdbi (see "What broke /
caveats"). Its per-query numbers measure the transport plus a 15-line
row builder. They do not include xrdbi's statement evaluation, guard or
type mapping.

### Reading the numbers

- **Results are identical.** Every query returned output `identical()`
  to the baseline at n = 1, 2 and 4, including the split and the
  reduced versions. This covers column order, POSIXct with
  `tzone = "UTC"`, doubles from float32, and compact row names.
- **Round trips are cheap.** mirai adds about 1–5 ms per query, which is
  negligible for interactive use.
- **Shipping big results is the cost.** On mirai, the 9.3M-row result
  takes 3× longer than in-session (1.0 s vs 0.37 s). About 0.45 s of
  that is serialising 299 MB across the socket (roughly 650 MB/s), and
  the rest is building the frame on the daemon and allocating it again
  in the main session. Splitting across 4 daemons reduces this to
  0.61 s, but it stays slower than in-session because the transfer and
  bind are serial in the main session.
- **mirai helps when work stays on the daemon.** A reduction run where
  the data is read, with each daemon returning one number per time step,
  is 2.5× faster at n = 4 (0.86 s to 0.35 s). Concurrent independent
  queries are 2.3× faster (0.10 s to 0.044 s). There are only 4 cores
  here, so n = 4 is the ceiling.
- **mizu removes the transfer cost.** Moving the 9.3M values and
  coordinates takes 0.036 s, versus about 0.48 s with mirai, because
  they arrive as zero-copy ALTREP views of shared pages. Building rows
  from those arrays in R gives 0.36 s, the same as in-session reticulate.
  Small requests round-trip in about 1–2 ms.

## What worked

- **mirai, with no change to xrdbi.** Each daemon runs
  `library(xrdbi)`, opens its connections once inside `everywhere()`,
  and keeps them in its global environment. After that, a query is just
  `mirai(dbGetQuery(.GlobalEnv$cons[[file]], stmt), ...)`. Each daemon
  has its own R process and its own embedded Python: n distinct R pids
  and n distinct Python pids were confirmed.
- **Chunk-aligned splitting with `xr_chunks()`.** The storage chunk map
  is a natural way to partition a selection. Planning the split on a
  daemon means the main session never needs Python.
- **mizu, R host with a Python peer.** A 53-line pymizu peer
  (`proto/mizu/worker.py`) holds the open Datasets for the life of the
  channel and answers parameterised requests shaped like
  `xr_query(vars, sel, isel, method)`. Variable and dimension names are
  validated against the Dataset, and no Python source is ever sent.
- **mizu types.** No type changes were seen in this test set. POSIXct
  arrives with `tzone = "UTC"`, numeric coordinates arrive as doubles,
  and named lists and dicts map both ways. Even mizu's "frame" mode,
  where pandas `to_dataframe().reset_index()` is sent whole, came back
  `identical()` to xrdbi's output, though at 0.60 s for the large slab.

## What broke / gotchas

### mirai: worker state

- **`everywhere()` does not persist plain assignments.** Writing
  `cons <- ...` inside `everywhere()` assigns into a local evaluation
  environment, and later mirai calls fail with `object 'cons' not
  found`. You have to write `.GlobalEnv$cons <- ...`. Exports passed
  through `everywhere(..., files = files)` do persist.
- **State is per daemon, and the dispatcher has no affinity.** Every
  daemon must hold the same connections, because any daemon may get any
  task. A daemon that restarts or joins later needs the setup again, and
  xrdbi has no hook for that. A transport should own the setup and
  reconnection, for example by re-running `everywhere()` and checking a
  per-daemon "connections ready" flag.
- **Connections do not survive serialisation, and fail silently.** When
  `everywhere()` returned the `cons` list, the main session received
  `<XarrayConnection> DISCONNECTED` handles: an environment with a null
  Python pointer, and no error. Results must stay plain data, and a
  connection should never be the value of a mirai call.

### mirai: serialisation and memory

- **R serialisation is the bottleneck for bulk rows.** It is about
  650 MB/s here. A 9.3M-row result exists twice during the transfer
  (once on the daemon, once in the main session), so with 4 daemons
  memory peaks at roughly 5× the result size.
- **Classed columns need their package in the main session.**
  `xr_chunks()`'s `geometry` column (`wk::rct`) arrived corrupt in a
  main session without wk loaded ("corrupt data frame"). The prototype
  returns only plain columns from daemons.
- **Binding parts can be expensive.** `do.call(rbind, parts)` took
  0.75 s for 4 parts of 9.3M rows in total. `vctrs::vec_rbind()` took
  0.15 s and produced an identical result.

### Python environment per daemon

- Each daemon starts its own Python through reticulate. Locally,
  `RETICULATE_PYTHON` in `~/.Renviron` made all daemons use the same
  interpreter.
- With xrdbi's `py_require()` and no configured Python, each daemon
  would provision through uv on first load. Shared caches should make
  this cheap but were not tested here.
- On remote or HPC daemons, the Python environment must exist on every
  node. Putting `RETICULATE_PYTHON` or `py_require()` in the daemon's
  startup is part of the transport's job.
- Daemon startup is about 2 s: Rscript, xrdbi, Python and three opens.
  Daemons start in parallel, so this barely grows with n. It is a
  one-time cost per pool, not per query.

### Security

- The mirai prototype sends Python statement strings to daemons. This
  is acceptable only because mirai daemons already execute arbitrary R
  for whoever controls the host: same user, same trust. It is not a
  model for anything network-facing.
- The mizu peer shows the safer shape: a structured request that is
  validated against the Dataset before anything is evaluated.

### mizu: what broke / caveats

- **The client bypasses xrdbi.** xrdbi has no seam where the Python
  side can be swapped, so `proto/mizu/client.R` re-implements a small
  part of it: a structured selection, and rows built with `rep()` the
  way xrdbi's renderer builds them. There is no guard, no dplyr and no
  `dbFetch(n)`. A real integration needs xrdbi's renderer to accept
  arrays from a transport. That is the main design ask.
- The peer casts values to float64 before sending, so the large block
  crosses as one plain-vector view. Sending float32 directly was not
  tested; pymizu's dtype matrix says unsigned integers widen.
- mizu documents declined types, which did not occur here:
  POSIXlt, character matrices, S4 objects, named character vectors,
  nested, decimal, date64 and time Arrow columns. A transport would
  need a fallback for non-portable coordinates, such as cftime objects
  or string coordinates with attributes.
- The received values are views of shared pages. Their lifetime is tied
  to the channel, which was not stress-tested.
- Parallel mizu (a `mizu_pool()` of Python workers) and a mizu ↔ mirai
  combination were not tried.

## nanonext: an HTTP server over structured requests

This was originally planned as design notes only, but was built at the
user's request. `proto/nanonext/server.R` is a separate R process. It
holds xrdbi connections and serves them with nanonext's `http_server()`.
`proto/nanonext/client.R` starts it and queries it with `ncurl()`.

**What the client sends.** Clients never send Python, and never send a
path. They POST JSON in the shape of `xr_query()`:

```json
{"dataset": "trmm", "var": "pcp",
 "sel": {"latitude": -15.125, "longitude": -75.125}, "method": "nearest"}
```

**What the server checks before reading anything:**

- a bearer token (401 if missing);
- the dataset ID against a server-side registry (404 if unknown);
- the variable against the Dataset's data variables, and each dimension
  against that variable's dimensions;
- the values by type: one or two finite numbers, ISO times or
  non-negative integers;
- `method`, which must be `"nearest"`;
- a body limit of 64 KB.

The statement is then compiled by xrdbi's own `xr_query()`, and the
cell guard is applied **server-side, per dataset**. The registry has a
`synth_strict` entry, the same file with a 1M-cell limit.

**Endpoints:**

| endpoint | what it returns |
|---|---|
| `POST /query` | the long-form rows, as one Arrow IPC stream (nanoarrow) |
| `POST /arrays` | the selection's coordinates and values as separate Arrow IPC frames, encoded by pyarrow next to the data; the client builds rows with `rep()`, as xrdbi does |
| `POST /stream` | rows in chunk-aligned blocks (16 storage chunks per frame, planned with `xr_chunks()`) over chunked transfer encoding (`handler_stream()`), so the server never holds the whole result |
| `GET /datasets` | the schema: dims and variables per dataset |

### Timings

All on loopback (127.0.0.1), median elapsed seconds, two runs agreed
within about 10%. The baseline is in-session reticulate.

| | reticulate | `/query` (rows) | `/arrays` | `/stream` |
|---|---|---|---|---|
| server startup (Rscript, xrdbi, Python, 4 opens) | 0.47 | 2.1 | n/a | n/a |
| `single` | 0.007 | 0.021 | **0.007** | n/a |
| `small` / `small2` | 0.006 / 0.005 | 0.017 / 0.016 | n/a | n/a |
| `step` (64,800 rows) | 0.008 | 0.033 | n/a | n/a |
| `large` (9.3M rows) | **0.368** | 2.60 | **0.81** | 4.8–5.6 |
| `large` bytes on the wire | n/a | 299 MB | **37 MB** | 299 MB in 9 frames |
| `large` over HTTPS (self-signed TLS) | n/a | 4.6 | 1.21 | n/a |
| 16 one-step requests, one at a time / all in flight (`ncurl_aio`) | 0.10 (in session) | 0.33 / 0.22 | n/a | n/a |

**Correct results:** all 12 checks were `identical()` to the baseline:
5 queries × 2 formats, plus `/stream` and TLS.

**Refusals:** every request below was refused before any data was read.

| request | status |
|---|---|
| no token | 401 |
| `/etc/passwd` as the dataset | 404 |
| injection through the variable name | 400 |
| injection through a dimension name | 400 |
| injection through an ISO time value | 400 |
| injection through `method` | 400 |
| a raw statement (`ds.pcp`) as the body | 400 |
| whole variable on `synth_strict` | 413 on both `/query` and `/arrays` |
| first 10 steps on `synth_strict` (648,000 cells, under the limit) | 200 |

### Reading the numbers

- **Bytes dominate, so send arrays, not rows.** The long form repeats
  every coordinate on every row. The 9.3M-row answer is 299 MB as rows
  but 37 MB as arrays: float32 values plus three short coordinate
  vectors. `/arrays` is 3.2× faster than `/query` (0.81 s vs 2.6 s),
  within about 2× of in-session reticulate, over a real protocol.
- **Where the 2.6 s for rows goes:**
  - about 0.37 s: xrdbi building the frame;
  - about 0.68 s: Arrow encoding;
  - about 0.7 s: HTTP transfer;
  - about 0.4 s: decoding in the client;
  - the rest: copies.
- **TLS costs scale with bytes.** It adds about 2 s on 299 MB and
  0.4 s on 37 MB, which is another reason to send arrays.
- **Per-request overhead is 10–25 ms for rows** (xrdbi, a temp file for
  Arrow, and HTTP), and about 1 ms for `/arrays` on a single value.
- **The server is single-threaded.** It runs R's event loop, so
  concurrent requests queue: 16 requests in flight were only 1.5×
  faster than sequential, and that gain came from overlapping the
  client's decoding. Putting mirai daemons behind the HTTP front end
  would fix this, and fits the transport idea: nanonext as the
  network-facing layer, mirai as the workers.
- **The chunk-aligned stream works and is correct, but is slow here**
  (about 5 s). Each block is a separate query and encode, and the client
  waits for the whole body. `ncurl()` doesn't hand over frames as they
  arrive. Its value is bounded server memory and early first bytes, not
  speed. A WebSocket or an incremental reader would make it useful
  client-side.

### Gotchas

- **Lazy evaluation hid the error statuses.** My 401 and 404 errors were
  raised while R lazily evaluated an argument inside `dbGetQuery()`'s S4
  dispatch. That re-wraps the condition as "error in evaluating the
  argument 'conn'…", losing its class, so everything became 400. Forcing
  the validated spec before any DBI call fixed it.
- **reticulate does not convert Python `bytes` to an R raw vector.** It
  stays a Python object, and the response body went out empty, with no
  error. Returning a `bytearray` converts (about 0.24 s per 100 MB).
- **Encoding Arrow into a growing `rawConnection` is slow.** It took
  1.66 s for 299 MB. Writing to a temp file and reading it back took
  0.68 s and gave the same bytes.
- **Nanosecond timestamps trigger warnings.** Arrow `timestamp[ns]`
  values read into R give "may have incurred loss of precision"
  warnings. Sending microseconds when that is lossless keeps the values
  exact with no warning.
- **Classed values can't cross HTTP.** The JSON request is the whole
  contract, and anything classed (POSIXct, factors) must become a
  documented wire type. Here, times are ISO strings in requests and
  Arrow `timestamp[us, UTC]` in responses.
- **The response header shows the compiled statement.** The server sets
  `X-Xrdbi-Statement` to the compiled statement. That helps debugging,
  but a production server might not want to reveal it.

### Security notes, beyond the prototype

The prototype shows the core rule holds: no client text reaches Python
except as validated names and typed values. A real deployment would
still need:

- per-client quotas on cells, bytes and requests;
- request timeouts, since a slow cloud read ties up the single thread;
- TLS with real certificates;
- logging of the compiled statements;
- running the server as an unprivileged user with read-only data.

Accepting `tail` (arbitrary method chains) or dplyr-compiled
statements over the network would break the rule. dplyr would need to
compile to the JSON spec instead.

## Cloud: ARCO ERA5 zarr on Google Cloud

`proto/cloud.R` reads the public ERA5 store anonymously. This is the
same store as xrdbi's README example: 1,323,648 hourly global chunks
of 2.3 MB each, compressed with blosc/lz4. The test reads a box over
Tasmania for 48 hours of 2020. That is 48 chunk fetches (112 MB) for
only 17,136 rows, so the work is all reading.

| 48-hour box, median of 5 | time |
|---|---|
| in session, zarr default (10 chunk fetches in flight) | 0.41 s |
| in session, `zarr.config` `async.concurrency` = 40 | 0.29 s |
| mirai n = 1 / 2 / 4 / 8, split by `xr_chunks()` | 0.41 / 0.25 / 0.23 / 0.24 s |
| one global hour (1M rows, 1 chunk): in session vs mirai | 0.08 vs 0.14 s |

All 13 results were `identical()` to in session, including the split
rows, the reductions and the single hour.

**What this means:**

- **Parallel reading already happens inside one process.** zarr 3
  fetches chunks asynchronously, 10 at a time by default, so in-session
  xrdbi was not reading chunks one by one. I had predicted daemons would
  help considerably here; the gain is real but modest, about 1.8×.
- **Tuning one setting gets part of the way.** Raising zarr's
  concurrency to 40 in a single session gives 1.4×.
- **The gain stops at about 4 daemons,** at roughly 490 MB/s of
  compressed chunks. That is the container's network or decompression
  limit, not mirai's.
- **Where daemons should help more** (not measured here): decoding or
  compute heavy enough to keep one Python process busy, a store that
  throttles per connection, or daemons running in the cloud region next
  to the data.
- Daemon startup is slower against the cloud (3.5–6.8 s): each daemon
  opens the store's metadata itself.

## The companion package: xrdbi.remote

[`xrdbi.remote/`](xrdbi.remote/) turns the mirai and nanonext prototypes
into a package. See its README for usage.

- **`xr_pool()`, `xr_pool_query()`, `xr_pool_split()`**: daemons with
  their own connections.
  - Every task carries the connection spec, and a daemon opens the
    connection lazily and caches it in the package namespace, which
    survives mirai's cleanup between tasks. This fixes the "worker
    state" gotchas: no `everywhere()` step is needed, and a daemon that
    restarts or joins later just works.
  - The split plans block boundaries from `xr_chunks()`'s per-chunk
    `selected` counts. `xr_chunks()` reports store positions, not
    positions within the selection, so they are converted.
  - The guard covers the whole selection when rows come back, and each
    block when they are reduced on the daemons.
- **`xr_serve()`**: the nanonext front end over a pool, serving a
  registry. The server process never starts Python: validation uses
  schemas fetched from the daemons at startup. Requests are dispatched
  to daemons and polled with `later`, so the event loop keeps serving.
- **`xr_remote()`, `xr_remote_get()`**: the client. `"arrays"` format
  by default, with rows built locally.
- **`xr_mizu()`, `xr_mizu_query()`, `xr_mizu_arrays()`,
  `xr_mizu_split()`**: the mizu transport, described below.
- **Tests.** 70 testthat expectations pass: specs and refusals without
  Python; pool, split, guard and server results `identical()` to
  in-session xrdbi. `R CMD check` gives one NOTE, the deliberate
  `:::` calls, and one WARNING from the container's missing
  `en_US.UTF-8` locale.

### Package benchmarks (`proto/remote_bench.R`)

| | n = 1 | n = 2 | n = 4 |
|---|---|---|---|
| `xr_pool_query`, 64,800 rows | 0.012 | 0.012 | 0.012 |
| `xr_pool_split`, 9.3M rows back (in session: 0.37) | 1.28 | 0.94 | 0.74 |
| `xr_pool_split` with a daemon-side reduction (in session: 0.86) | 1.09 | 0.69 | **0.39** |

The split now costs about 0.1 s more than the prototype, for planning on
a daemon. All results are `identical()`, including a subset selection
split against in-session.

| `xr_serve`, concurrent requests | 1 daemon | 4 daemons |
|---|---|---|
| local 9.3M-cell `/arrays` (37 MB): 1 request / 4 at once | 0.56 / 1.19 | 0.59 / 1.06 |
| local 64,800-cell step: 1 request / 16 at once | 0.010 / 0.056 | 0.008 / 0.036 |
| **ERA5 24-hour box: 1 request / 4 at once** (in session, 1 request: 0.20) | 0.19 / 0.77 | 0.18 / **0.38** |

An ERA5 box fetched through the client was `identical()` to in-session
`dbGetQuery()`.

**What this means:**

- **The server adds nothing per request on cloud data.** One ERA5 box
  takes 0.18 s through the server, against 0.20 s in session.
- **Daemons behind the server help when reading dominates.** 4
  concurrent ERA5 requests are 2× faster with 4 daemons.
- **They don't help when results are large and reads are cheap.** With
  4 concurrent 37 MB local responses, the time goes into moving bytes
  through the single server process: receiving each result from a
  daemon, then sending it over HTTP. A trace showed requests dispatched
  together and daemons working in parallel. The pool alone, without
  HTTP, did scale (4 jobs: 0.92 s to 0.42 s).
- Removing that limit would take several front-end processes, or
  daemons writing responses directly, which nanonext doesn't offer for
  HTTP today.

### mizu transport (`proto/mizu_bench.R`)

**How it works.** `xr_mizu()` starts a mizu pool of pymizu Python
workers. Tasks are `mizu_call(.source = ...)` calls into the package's
Python helper.

- Each worker opens the Dataset with xarray on its first task and caches
  it in a module global, keyed by the connection spec. This is the same
  lazy design as the mirai pool, and works because a worker's Python
  process survives between tasks.
- Results are dicts of numpy arrays. Values travel as float64, so they
  arrive in R as numeric vectors from shared memory.
- The host R session never starts Python. Unlike the earlier mizu
  prototype, the row building is the package's shared `render_rows()`.

| local file, median seconds | in session (reticulate) | mizu n = 1 | mizu n = 4 |
|---|---|---|---|
| startup | 0.47 | 0.98 | 1.06 |
| 64,800-row step | 0.008 | 0.005 | 0.005 |
| 9.3M values + coordinates, arrays only | n/a | **0.040** | 0.139 ¹ |
| 9.3M rows | 0.37 | 0.38 | 0.36 |
| 9.3M rows, split into blocks | n/a | 0.45 | 0.41 |
| 16 one-step selections, arrays: one after another / submitted together | 0.10 (rows, in session) | 0.025 / 0.020 | 0.032 / **0.010** |

¹ The arrays-only figure varied between 0.04 and 0.14 s across runs;
the workers' pages may or may not already be resident.

All 9 results were `identical()` to the baseline, including the split.

**What this means:**

- **The fastest way to move a big selection into R on one machine.**
  The 9.3M values arrive in 0.04 s, against 0.48 s through mirai
  serialisation and 0.81 s through HTTP arrays.
- **Rows still cost what they cost.** Building 9.3M rows takes the same
  time as in session (about 0.37 s), so mizu pays off when the consumer
  wants arrays (rasters, numerical work), not rows.
- **Splitting doesn't help on fast local reads.** Row building dominates
  there. Many small requests across workers are 3× faster than
  submitting them one at a time, and 10× faster than in-session.
- **mizu bypasses xrdbi on the workers.** That means no parameters, no
  dplyr and no `xr_chunks()` alignment for the split, which cuts evenly.
  An xrdbi that exported its renderer and accepted arrays from a
  transport would close this gap.

### Gotchas found while building it

- **Column order depends on Dataset vs DataArray.** xarray's long form
  puts a Dataset's variable *before* its non-dimension coordinates, and
  a DataArray's value last. `ds[['tas']].isel(lon=0)` (a Dataset with a
  scalar `lon`) failed the identity test until the arrays format
  recorded which kind the statement returned. The fix covers both the
  mizu transport and the server's `/arrays` endpoint, which had the same
  latent bug.
- **Absent arguments aren't bound in `mizu_call(.source = ...)`.** It
  binds named arguments as names in a fresh namespace, so an optional
  argument left out (an R `NULL`) is simply undefined. The source reads
  them with `globals().get()`.
- **mizu delivers Python lists of strings and nested scalars as R
  lists,** so names and shapes are `unlist()`ed on arrival.

- **Cold daemons cost about 2 s each on their first request.** The
  first version of `xr_serve()` warmed only the daemon that read the
  schemas, so the first concurrent requests on the other daemons took
  2.5–3 s each, which looked like a concurrency bug. `xr_serve()` now
  warms every daemon with `everywhere()`, including the pyarrow import.
- **`handler_stream()` is about 2× slower than `handler()` for large
  bodies** (0.17 s vs 0.08 s for 37 MB). It is still the only way to
  reply after a daemon finishes without blocking the event loop.
- **Connection specs travel as R values.** Python objects such as
  `reticulate::dict()` do not survive serialisation to a daemon, so
  `storage_options` is passed as a named list and converted on the
  daemon.

## Files

- `proto/common.R`: files, queries and the timer, shared by the scripts.
- `proto/baseline.R`: plain reticulate (22 lines).
- `proto/mirai.R`: the mirai prototype (71 lines).
- `proto/mizu/worker.py` and `proto/mizu/client.R`: the mizu prototype
  (53 + 54 lines).
- `proto/nanonext/server.R` and `proto/nanonext/client.R`: the nanonext
  HTTP prototype (about 145 + 110 lines, over the ~100-line target
  because of validation, three response formats and the tests).
- `proto/make_synth.py`: writes the near-guard test file.
- `proto/cloud.R`: ERA5 on Google Cloud, in session vs mirai daemons.
- `proto/remote_bench.R`: benchmarks for the xrdbi.remote package.
- `proto/mizu_bench.R`: benchmarks for the package's mizu transport.
- `xrdbi.remote/`: the companion package (R/, inst/python/, tests/).
