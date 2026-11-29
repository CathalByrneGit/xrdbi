"""Helpers run on xrdbi.remote daemons, next to the data."""
import json, struct
import numpy as np


def warm():
    """Import what the arrays format needs, so first requests are not cold."""
    import pyarrow  # noqa: F401
    return True


def evaluate(ds, stmt, with_kind=False):
    """A statement's DataArray. stmt is the pool owner's own statement or one
    compiled by xr_spec_compile(); a Dataset of one variable is unwrapped.
    with_kind=True also says whether it was a Dataset, which changes the
    long form's column order (xarray puts a Dataset's variables before its
    non-dimension coordinates, and a DataArray's value last)."""
    import xarray as xr
    obj = eval(stmt, {"ds": ds, "xr": xr})
    was_dataset = hasattr(obj, "data_vars")
    if was_dataset:
        if len(obj.data_vars) != 1:
            raise ValueError("expected one variable, got %d" % len(obj.data_vars))
        obj = obj[list(obj.data_vars)[0]]
    return (obj, was_dataset) if with_kind else obj


def _order(da, was_dataset):
    """Column order of the long form, the variable's own name included."""
    others = [c for c in da.coords if c not in da.dims and da[c].ndim <= 1]
    dims = [d for d in da.dims if d in da.coords]
    name = str(da.name)
    return dims + ([name] + others if was_dataset else others + [name])


def shape(ds, stmt):
    da = evaluate(ds, stmt)
    return {"dims": list(da.dims), "sizes": [int(n) for n in da.shape],
            "size": int(da.size)}


def schema(ds):
    """What a validator needs: data variables and each one's dimensions."""
    return {v: list(ds[v].dims) for v in ds.data_vars}


def _ipc(name, v):
    import pyarrow as pa
    a = pa.array(np.asarray(v).reshape(-1))
    if a.type == pa.null():
        a = a.cast(pa.float64())
    if np.asarray(v).dtype.kind == "M":   # microseconds when lossless
        try:
            a = a.cast(pa.timestamp("us", tz="UTC"))
        except pa.ArrowInvalid:
            a = a.cast(pa.timestamp("ns", tz="UTC"))
    t = pa.table({name: a})
    sink = pa.BufferOutputStream()
    with pa.ipc.new_stream(sink, t.schema) as w:
        w.write_table(t)
    return sink.getvalue().to_pybytes()


def arrays(ds, stmt):
    """Frames [JSON meta, Arrow IPC per coordinate, Arrow IPC of the values],
    each prefixed by its length as a little-endian double. Rows are built by
    the client (xr_arrays_to_rows), as xrdbi builds them."""
    da, was_dataset = evaluate(ds, stmt, with_kind=True)
    order = _order(da, was_dataset)
    meta = {"var": str(da.name), "dims": list(da.dims),
            "shape": [int(n) for n in da.shape], "order": order}
    fr = [json.dumps(meta).encode()]
    fr += [_ipc(c, da[c].values) for c in order if c != meta["var"]]
    fr.append(_ipc(da.name, da.values))
    # bytearray: reticulate converts it to an R raw vector (bytes it does not)
    return bytearray(b"".join(struct.pack("<d", len(f)) + f for f in fr))


# ---- mizu workers -------------------------------------------------------
# A mizu pool's Python workers keep their process between tasks, so open
# Datasets are cached here, keyed by the connection spec, and opened
# lazily by whichever worker gets a task: no setup step per worker.
_open = {}


def _dataset(key, dsn, kwargs):
    ds = _open.get(key)
    if ds is None:
        import xarray as xr
        ds = xr.open_dataset(dsn, **dict(kwargs or {}))
        _open[key] = ds
    return ds


def raw_arrays(da, was_dataset=False):
    """The selection as plain arrays for mizu: 1-D coordinates and the
    values, flat in C order. Floats cross as float64 and small integers as
    int32, so R reads them as double and integer views without copying."""
    order = _order(da, was_dataset)
    v = np.asarray(da.values)
    if v.dtype.kind == "f" or v.dtype.itemsize > 4:
        v = v.astype("float64", copy=False)
    elif v.dtype.kind in "iub":
        v = v.astype("int32", copy=False)
    return {"var": str(da.name), "dims": [str(d) for d in da.dims],
            "shape": [int(n) for n in da.shape], "order": [str(c) for c in order],
            "coords": {c: np.ascontiguousarray(da[c].values).reshape(-1)
                       for c in order if c != str(da.name)},
            "values": np.ascontiguousarray(v).reshape(-1)}


def mizu_task(op, key, dsn, kwargs, stmt=None, max_cells=None, force=False):
    import os
    ds = _dataset(key, dsn, kwargs)
    if op == "warm":
        import time
        time.sleep(0.3)        # hold this worker so the others take a warm task too
        return os.getpid()
    if op == "shape":
        return shape(ds, stmt)
    if op == "arrays":
        da, was_dataset = evaluate(ds, stmt, with_kind=True)
        if not force and max_cells is not None and da.size > max_cells:
            raise ValueError("materializing %s cells exceeds the guard (%s)"
                             % (format(int(da.size), ","), format(int(max_cells), ",")))
        return raw_arrays(da, was_dataset)
    raise ValueError("unknown op %r" % op)
