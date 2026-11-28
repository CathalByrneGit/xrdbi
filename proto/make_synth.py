"""Write proto/data/synth.nc: a larger netCDF than the bundled fixtures,
so a slab near xrdbi's 1e7-cell guard can be timed. Deterministic.
144 daily steps x 180 lat x 360 lon = 9,331,200 cells, chunked one
time step per chunk (like ERA5's 'one hour of the globe')."""
import sys, numpy as np, pandas as pd, xarray as xr
out = sys.argv[1] if len(sys.argv) > 1 else "data/synth.nc"
nt, ny, nx = 144, 180, 360
rng = np.random.default_rng(42)
lat = np.linspace(89.5, -89.5, ny)            # north to south, like ERA5
lon = np.linspace(-179.5, 179.5, nx)
time = pd.date_range("2020-01-01", periods=nt, freq="D")
base = 288 - 30 * np.abs(np.sin(np.deg2rad(lat)))[:, None] + 0 * lon
tas = (base[None] + 5 * np.sin(np.arange(nt) / 10)[:, None, None]
       + rng.normal(0, 1, (nt, ny, nx))).astype("float32")
ds = xr.Dataset({"tas": (("time", "latitude", "longitude"), tas,
                         {"units": "K"})},
                coords={"time": time, "latitude": lat, "longitude": lon})
enc = {"tas": {"chunksizes": (1, ny, nx), "zlib": True, "complevel": 1}}
ds.to_netcdf(out, encoding=enc)
print(out, ds.tas.shape, ds.tas.size)
