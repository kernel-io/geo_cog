# GeoCog

Read single pixel values from **Cloud-Optimized GeoTIFFs** over HTTP **range
requests**, addressed by a **Web Mercator (EPSG:3857)** coordinate — from Elixir,
**without bundling GDAL or PROJ**.

All HTTP I/O lives in Elixir (`Req`). A small pure-Rust Rustler NIF
(`native/geo_cog`) does the CPU work — header parsing, reprojection, and tile
decode — on dirty schedulers, never touching the network:

| Crate | Role |
|-------|------|
| [`tiff`](https://crates.io/crates/tiff) | TIFF/COG metadata + LZW/Deflate decode |
| [`lerc-rs`](https://crates.io/crates/lerc-rs) | pure-Rust LERC decode |
| [`proj4rs`](https://crates.io/crates/proj4rs) | 3857 → raster CRS reprojection (no `proj.db`) |

No GDAL, PROJ, `proj.db`, tokio, or HTTP stack in the native build.

## Usage

```elixir
# Read one COG directly (LINZ nz-elevation, LERC, EPSG:2193):
url = "https://nz-elevation.s3.ap-southeast-2.amazonaws.com/" <>
      "southland/southland_2020-2023/dem_1m/2193/CB08_10000_0104.tiff"

{:ok, cog} = GeoCog.open(url)               # range-reads + parses the header once
GeoCog.value_at_lonlat(cog, 167.93, -44.65) #=> {:ok, 570.42}   (metres)

# Local files work too (great for dev) — bare path or file:// URL. Reads use
# :file.pread/3, the same seek+read range model as HTTP, so the whole file is
# never loaded:
{:ok, cog} = GeoCog.open("/data/fuel_types.cog.tif")
{:ok, cog} = GeoCog.open("file:///data/fuel_types.cog.tif")
GeoCog.value_at(cog, x3857, y3857)           #=> {:ok, number} | :nodata | :out_of_bounds

# Query CRS is configurable (raster CRS is always auto-detected from the file):
{:ok, cog} = GeoCog.open(url, input_epsg: 4326)   # query in lon/lat from now on
GeoCog.value_at(cog, 167.93, -44.65)              # ↑ degrees
GeoCog.value_at(cog, e, n, input_epsg: 2193)      # …or override per call (NZTM)

# Multi-band rasters (RGB, multispectral):
GeoCog.band_count(cog)                       #=> 3
GeoCog.value_at(cog, x3857, y3857, band: 1)  #=> {:ok, 171}      (one band)
GeoCog.values_at(cog, x3857, y3857)          #=> {:ok, [35, 171, 96]}  (all bands)
```

For multi-sheet datasets, route via the STAC catalog:

```elixir
coll = "https://nz-elevation.s3.ap-southeast-2.amazonaws.com/" <>
       "southland/southland_2020-2023/dem_1m/2193/collection.json"

{:ok, index} = GeoCog.Stac.build_index(coll)          # one HTTP fetch per sheet
GeoCog.Stac.value_at_lonlat(index, 167.9145, -44.6584) #=> {:ok, -0.5}
```

## Caching

A supervised, ETS-backed read-through cache (`GeoCog.Cache`, started by the app's
supervision tree) memoizes the expensive, immutable bits. `open_cached/2` skips
re-fetching a header; `GeoCog.Stac.cached_index/2` skips rebuilding a STAC index:

```elixir
{:ok, cog}   = GeoCog.open_cached(url)             # header fetched once per URL
{:ok, index} = GeoCog.Stac.cached_index(coll)      # index built once per collection
```

The cache table is `:public` + `read_concurrency`, so lookups read directly from
the calling process and never bottleneck on the owning GenServer. Entries expire
after a TTL (default 1 day), configurable with:

```elixir
config :geo_cog, cache_ttl_ms: 24 * 60 * 60 * 1000
```

## Configuring Req (auth, adapters, …)

All HTTP goes through `GeoCog.ReqClient`, which merges `Req` options in three layers
(later wins): global `config :geo_cog, :req_options` → options passed to `open/2`
(remembered on the struct) → per-call `:req_options`. Anything `Req` accepts works
in any layer.

```elixir
# Global — applies to header, tile, and STAC fetches.
# AWS SigV4 auth for a private bucket (Req has built-in support):
config :geo_cog, req_options: [
  aws_sigv4: [
    access_key_id: System.fetch_env!("AWS_ACCESS_KEY_ID"),
    secret_access_key: System.fetch_env!("AWS_SECRET_ACCESS_KEY"),
    service: "s3",
    region: "ap-southeast-2"
  ]
]

# Per-open (remembered for later value_at calls): custom Finch pool, headers, …
{:ok, cog} = GeoCog.open(url, req_options: [finch: MyApp.Finch])

# Per-call override (e.g. swap the adapter / plug in tests):
GeoCog.value_at(cog, x, y, req_options: [adapter: &MyAdapter.run/1])
```

## Supported inputs

* **CRS**: the **raster's** CRS is detected from the file; the **query**
  coordinate's CRS defaults to EPSG:3857 and is configurable via `:input_epsg`
  (per `open/2` or per call). Either may be any EPSG code resolvable by `proj4rs`
  from its embedded EPSG table (`crs-definitions`) — projected or geographic
  (geographic expects degrees). Datum shifts use in-code Helmert transforms (no
  grid files); accuracy is within a pixel for typical use. Codes outside `u16`
  (e.g. ESRI `102xxx`) or projection families `proj4rs` lacks return an error.
* **Codecs**: LERC (plain LERC2), LZW, Deflate, uncompressed. TIFF predictors 1–2.
* **Layout**: tiled COGs (classic TIFF and BigTIFF).
* **Bands**: single- and multi-band, both chunky (`PlanarConfiguration=1`) and
  planar (`=2`) interleave.
* Sparse tiles (GDAL all-nodata, offset 0) short-circuit to `:nodata` with no fetch.

## Preparing source rasters (striped → tiled COG)

This reader needs **tiled** COGs. Some source rasters ship as classic *striped*
GeoTIFFs (one row per block) and must be re-tiled first. GDAL is used here only
as a one-time, offline data-prep tool — never in the runtime.

The CSIRO bushfire fuel-type map (`data/…release 2.tif`) is a striped
50000×45000 Int32 LZW raster in EPSG:3577 (GDA94 / Australian Albers). Convert it
to a tiled COG:

```sh
gdal_translate \
  "data/Bushfire fuel classification fuel types map release 2.tif" \
  data/fuel_types.cog.tif \
  -of COG \
  -co COMPRESS=LZW \
  -co PREDICTOR=2 \
  -co BLOCKSIZE=512 \
  -co OVERVIEWS=AUTO \
  -co BIGTIFF=YES \
  -co NUM_THREADS=ALL_CPUS
```

* `COMPRESS=LZW` + `PREDICTOR=2` — lossless; horizontal differencing helps
  integer rasters. (Keep it lossless — never JPEG/WebP for classification data.)
* `BLOCKSIZE=512` — 512×512 internal tiles (the COG default).
* `OVERVIEWS=AUTO` — adds the downsampled pyramids that make zoomed-out reads cheap.
* `BIGTIFF=YES` — the ~9 GB uncompressed size can exceed the 4 GB classic-TIFF
  limit; the reader handles BigTIFF (8-byte offsets).

Verify it's tiled (expect `Block=512x512`) and has overviews:

```sh
gdalinfo data/fuel_types.cog.tif | grep -E 'Block=|COMPRESSION|Overviews'
```

The output COG is in EPSG:3577, which `proj4rs` reprojects to from 3857 — so it's
directly readable: `GeoCog.open("…/fuel_types.cog.tif")`.

## Tests

```sh
mix test                      # unit tests (no network)
mix test --only integration   # local LZW raster vs gdallocationinfo oracle
mix test --only external      # live LINZ nz-elevation S3 bucket (LERC + STAC)
```

## Not yet implemented

* Floating-point predictor (TIFF predictor 3).
* `rustler_precompiled` packaging for toolchain-free deploys.
