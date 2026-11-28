# pymizu channel peer (spawned by client.R via mizu_py_launcher()).
# Holds the xarray Datasets for the life of the channel. Requests are
# parameterised (validated variable/dim names, numbers), never raw Python.
import numpy as np, pandas as pd, xarray as xr, pymizu
dss = {}

def select(req):
    ds = dss[str(req["key"])]
    var = str(req["var"])
    if var not in ds.data_vars:
        raise KeyError(f"no variable {var!r}")
    da = ds[var]
    sel, isel = req.get("sel") or {}, req.get("isel") or {}
    for d in [*sel, *isel]:
        if d not in da.dims:
            raise KeyError(f"no dimension {d!r} on {var!r}")
    ix = {d: (int(v[0]) if len(v) == 1 else slice(int(v[0]), int(v[1])))
          for d, v in ((d, np.atleast_1d(v)) for d, v in isel.items())}
    da = da.isel(ix)
    if sel:
        da = da.sel({d: float(np.atleast_1d(v)[0]) for d, v in sel.items()},
                    method=req.get("method"))
    return da

def arrays(da):
    # dims then other coords, as xarray's long form orders them; values
    # flat in C order, as float64 so the large block crosses as one view
    others = [c for c in da.coords if c not in da.dims]
    return {"var": da.name, "dims": list(da.dims), "shape": list(da.shape),
            "order": list(da.dims) + others,
            "coords": {c: da[c].values.reshape(-1) for c in [*da.dims, *others]
                       if c in da.coords},
            "values": np.ascontiguousarray(da.values, dtype="float64").reshape(-1)}

while True:
    req = ch.recv(600)
    if pymizu.is_sentinel(req):
        break
    try:
        op = str(req["op"])
        if op == "open":
            dss[str(req["key"])] = xr.open_dataset(str(req["path"]))
            out = {"ok": True}
        elif op == "arrays":
            out = arrays(select(req))
        elif op == "frame":   # pandas long form, to compare types
            da = select(req)
            out = da.to_dataframe().reset_index()
        else:
            raise ValueError(f"unknown op {op!r}")
    except Exception as e:
        out = {"error": f"{type(e).__name__}: {e}"}
    ch.send(out)
