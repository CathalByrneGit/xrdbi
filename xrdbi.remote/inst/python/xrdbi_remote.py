"""Helpers run on xrdbi.remote daemons, next to the data."""
import json, struct
import numpy as np


def warm():
    """Import what the arrays format needs, so first requests are not cold."""
    import pyarrow  # noqa: F401
    return True


def evaluate(ds, stmt):
    """A statement's DataArray. stmt is the pool owner's own statement or one
    compiled by xr_spec_compile(); a Dataset of one variable is unwrapped."""
    import xarray as xr
    obj = eval(stmt, {"ds": ds, "xr": xr})
    if hasattr(obj, "data_vars"):
        if len(obj.data_vars) != 1:
            raise ValueError("expected one variable, got %d" % len(obj.data_vars))
        obj = obj[list(obj.data_vars)[0]]
    return obj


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
    da = evaluate(ds, stmt)
    order = list(da.dims) + [c for c in da.coords if c not in da.dims]
    order = [c for c in order if c in da.coords and da[c].ndim <= 1]
    meta = {"var": da.name, "dims": list(da.dims),
            "shape": [int(n) for n in da.shape], "order": order}
    fr = [json.dumps(meta).encode()]
    fr += [_ipc(c, da[c].values) for c in order]
    fr.append(_ipc(da.name, da.values))
    # bytearray: reticulate converts it to an R raw vector (bytes it does not)
    return bytearray(b"".join(struct.pack("<d", len(f)) + f for f in fr))
