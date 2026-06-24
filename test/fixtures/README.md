# Test fixtures

Small committed COGs used by the `:integration` tests, with expected values
captured from `gdallocationinfo -valonly` (the GDAL oracle). All are EPSG:4326,
LZW, derived from a clip of a LINZ 1 m DEM tile.

| File | Bands | Interleave | Type | Purpose |
|------|-------|-----------|------|---------|
| `dem_single.tif` | 1 | — | Float32 | standard single-band COG |
| `rgb_chunky.tif`  | 3 | PIXEL (PlanarConfiguration=1) | Byte | chunky multi-band |
| `rgb_planar.tif`  | 3 | BAND (PlanarConfiguration=2)  | Byte | planar multi-band |

All three are clipped from the same 400×400 window (`srcwin 4000 3000`) of a
LINZ DEM tile, so they share a geotransform and the window has real terrain
variation (distinct per-pixel values).

## Regenerating

```sh
SRC=92N3L-92LM0.tif   # a LINZ nz-lidar-1m-dem tile

gdal_translate -srcwin 4000 3000 400 400 "$SRC" /tmp/sb_src.tif
gdal_translate /tmp/sb_src.tif dem_single.tif -of COG -co COMPRESS=LZW -co BLOCKSIZE=256

gdaldem color-relief /tmp/sb_src.tif colors.txt /tmp/rgb.tif      # 3-band RGB
gdal_translate /tmp/rgb.tif rgb_chunky.tif -of COG -co COMPRESS=LZW -co BLOCKSIZE=256
gdal_translate /tmp/rgb.tif rgb_planar.tif -of GTiff -co TILED=YES \
  -co BLOCKXSIZE=256 -co BLOCKYSIZE=256 -co COMPRESS=LZW -co INTERLEAVE=BAND
```

`colors.txt` ramps 0→12 m (`-9999 0 0 0`, `0 0 0 128`, `3 0 128 200`,
`5 0 200 80`, `7 200 200 0`, `9 200 80 0`, `12 255 0 0`). Expected values for the
5 oracle pixels are embedded in `test/geo_cog_test.exs` (`@oracle`), captured from
`gdallocationinfo -valonly`.
