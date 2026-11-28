# xrdbi transports experiment: results

Can xrdbi queries run somewhere other than the main R session, with the
DBI interface unchanged? On one machine, yes. Two prototypes, one using
**mirai** daemons and one using **mizu** shared memory, returned results
`identical()` to plain reticulate for every query tested. xrdbi's
package code was not modified.

## Setup

| | |
|---|---|
| Machine | 4 vCPU Intel Xeon @ 2.30 GHz, 15 GB RAM, Ubuntu 24.04 (cloud container) |
| R | 4.3.3 |
| R packages | xrdbi 0.0.1.9038 (commit `b0a5157`), DBI 1.3.0, dplyr 1.2.1, reticulate 1.47.0, mirai 2.7.4, nanonext 1.10.4, mizu 0.1.1, vctrs 0.7.3 |
| Python | 3.13.18; xarray 2026.9.0, netCDF4 1.7.5.1.post1, numpy 2.5.3, pandas 3.0.5, pymizu 0.1.1 |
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

## NNG / HTTP (design notes only, not built)

- A nanonext `http_server()` (or pynng on the Python side) exposes
  datasets by ID, never by path:
  - `GET /datasets`
  - `GET /datasets/{id}` for the schema: the output of `dbListTables`
    and `dbListFields`
  - `POST /datasets/{id}/query` with
    `{var, sel: {dim: value | [lo, hi]}, isel, method}`, which is
    `xr_query()` without `tail`.
- The server validates every name against the Dataset and every value
  by type. It sizes the request with xrdbi's guard **server-side**
  before reading, and returns either an Arrow IPC stream or the raw
  arrays (values plus 1-D coordinates, so the client builds rows as
  xrdbi does). Long reads can stream chunk by chunk over SSE or
  WebSocket, aligned to `xr_chunks()`.
- The server needs TLS, authentication, per-client cell and time quotas,
  and a timeout. dplyr verbs are compiled to the structured spec on the
  client and never to source code.

## Files

- `proto/common.R`: files, queries and the timer, shared by the scripts.
- `proto/baseline.R`: plain reticulate (22 lines).
- `proto/mirai.R`: the mirai prototype (71 lines).
- `proto/mizu/worker.py` and `proto/mizu/client.R`: the mizu prototype
  (53 + 54 lines).
- `proto/make_synth.py`: writes the near-guard test file.
