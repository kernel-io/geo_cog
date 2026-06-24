// geo_cog — pure-compute NIF for reading pixel values from COG tiles.
//
// All HTTP I/O (range requests) happens in Elixir. This crate only:
//   * open/1   — parse a COG header (bytes) into a reusable CogMeta resource
//   * locate/5 — reproject a coord (in a caller-given source EPSG), find the
//                covering tile's byte range + in-tile pixel (sparse -> :nodata)
//   * decode/4 — decode a single tile's bytes (LERC / LZW / Deflate / none) and
//                return the pixel value
//
// Functions run on DirtyCpu schedulers and never panic across the FFI boundary.

use rustler::{Binary, NifTaggedEnum, NifUntaggedEnum, Resource, ResourceArc};
use std::io::{Cursor, Read};
use tiff::decoder::Decoder;
use tiff::tags::Tag;

mod atoms {
    rustler::atoms! { ok, error, nodata, need_bytes, out_of_bounds }
}

// TIFF compression codes
const COMPRESSION_NONE: u16 = 1;
const COMPRESSION_LZW: u16 = 5;
const COMPRESSION_DEFLATE: u16 = 8;
const COMPRESSION_ADOBE_DEFLATE: u16 = 32946;
const COMPRESSION_LERC: u16 = 34887;

/// Parsed COG metadata, held as an opaque resource handle in Elixir and reused
/// across many `locate`/`decode` calls for the same file.
pub struct CogMeta {
    width: u32,
    height: u32,
    tile_width: u32,
    tile_height: u32,
    tiles_across: u32,
    tiles_per_band: u32, // tiles_across * tiles_down (per band, for planar layout)
    compression: u16,
    predictor: u16,
    bits_per_sample: u16,
    sample_format: u16,     // 1=uint, 2=int, 3=float
    samples_per_pixel: u16, // number of bands
    planar_config: u16,     // 1=chunky (interleaved), 2=planar (separate planes)
    tile_offsets: Vec<u64>,
    tile_byte_counts: Vec<u64>,
    // North-up affine geotransform: world = origin + pixel * scale
    origin_x: f64,
    origin_y: f64,
    scale_x: f64,
    scale_y: f64,
    nodata: Option<f64>,
    target_is_geographic: bool,
    proj_dst: proj4rs::Proj,
}

#[rustler::resource_impl]
impl Resource for CogMeta {}

// ---- return types --------------------------------------------------------

#[derive(NifTaggedEnum)]
enum OpenResult {
    Ok(ResourceArc<CogMeta>),
    NeedBytes(u64),
    Error(String),
}

#[derive(NifTaggedEnum)]
enum LocateResult {
    Ok((u64, u64, u64)), // {tile_byte_offset, tile_byte_len, pixel_index_in_tile}
    Nodata,
    OutOfBounds,
    Error(String),
}

#[derive(NifUntaggedEnum)]
enum PixelValue {
    Int(i64),
    Float(f64),
}

#[derive(NifTaggedEnum)]
enum DecodeResult {
    Ok(PixelValue),
    Nodata,
    Error(String),
}

// ---- CRS resolution ------------------------------------------------------
//
// CRS definitions come from the full embedded EPSG table (proj4rs'
// `crs-definitions` feature), so any EPSG code proj4rs can build is supported —
// not just a curated list. Datum shifts use proj4rs' in-code Helmert transforms
// (no grid files); for grid-only datums the result is still within a pixel for
// typical use. Codes outside u16 (e.g. ESRI 102xxx) or projection families
// proj4rs doesn't implement are reported as unsupported.

/// Build a proj4rs projection from an EPSG code via the embedded EPSG table.
fn proj_for_epsg(epsg: u32) -> Result<proj4rs::Proj, MetaErr> {
    let code: u16 = epsg
        .try_into()
        .map_err(|_| MetaErr::Other(format!("EPSG {epsg} out of range")))?;
    proj4rs::Proj::from_epsg_code(code)
        .map_err(|_| MetaErr::Other(format!("unsupported EPSG {epsg}")))
}

/// Pull a projected (3072) or geographic (2048) EPSG code out of the
/// GeoKeyDirectory tag's u16 records.
fn epsg_from_geokeys(dir: &[u16]) -> Option<u32> {
    if dir.len() < 4 {
        return None;
    }
    let num_keys = dir[3] as usize;
    let mut projected = None;
    let mut geographic = None;
    for i in 0..num_keys {
        let base = 4 + i * 4;
        if base + 3 >= dir.len() {
            break;
        }
        let key_id = dir[base];
        let location = dir[base + 1];
        let value = dir[base + 3];
        if location == 0 && value != 0 && value != 32767 {
            match key_id {
                3072 => projected = Some(value as u32),
                2048 => geographic = Some(value as u32),
                _ => {}
            }
        }
    }
    projected.or(geographic)
}

// ---- open ----------------------------------------------------------------

enum MetaErr {
    /// The header window was too short (a tag's data lay past the buffer).
    NeedMore,
    Other(String),
}

impl From<tiff::TiffError> for MetaErr {
    fn from(e: tiff::TiffError) -> Self {
        match &e {
            tiff::TiffError::IoError(io) if io.kind() == std::io::ErrorKind::UnexpectedEof => {
                MetaErr::NeedMore
            }
            _ => MetaErr::Other(format!("{e:?}")),
        }
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn open(header: Binary) -> OpenResult {
    let bytes = header.as_slice();
    match parse_meta(bytes) {
        Ok(meta) => OpenResult::Ok(ResourceArc::new(meta)),
        Err(MetaErr::NeedMore) => OpenResult::NeedBytes((bytes.len() as u64) * 2),
        Err(MetaErr::Other(s)) => OpenResult::Error(s),
    }
}

fn parse_meta(bytes: &[u8]) -> Result<CogMeta, MetaErr> {
    let mut dec = Decoder::new(Cursor::new(bytes))?;

    let (width, height) = dec.dimensions()?;
    let tile_width = dec.get_tag_u32(Tag::TileWidth)?;
    let tile_height = dec.get_tag_u32(Tag::TileLength)?;
    let compression = dec.get_tag_u32(Tag::Compression)? as u16;
    let predictor = dec.get_tag_u32(Tag::Predictor).unwrap_or(1) as u16;
    // BitsPerSample / SampleFormat are per-band vectors; bands are assumed
    // homogeneous, so take the first entry.
    let bits_per_sample = dec
        .get_tag_u32_vec(Tag::BitsPerSample)
        .ok()
        .and_then(|v| v.first().copied())
        .ok_or(MetaErr::Other("no BitsPerSample".into()))? as u16;
    let sample_format = dec
        .get_tag_u32_vec(Tag::SampleFormat)
        .ok()
        .and_then(|v| v.first().copied())
        .unwrap_or(1) as u16;
    let samples_per_pixel = dec.get_tag_u32(Tag::SamplesPerPixel).unwrap_or(1) as u16;
    let planar_config = dec.get_tag_u32(Tag::PlanarConfiguration).unwrap_or(1) as u16;

    let tile_offsets = dec.get_tag_u64_vec(Tag::TileOffsets)?;
    let tile_byte_counts = dec.get_tag_u64_vec(Tag::TileByteCounts)?;

    let tiles_across = width.div_ceil(tile_width);
    let tiles_per_band = tiles_across * height.div_ceil(tile_height);

    // Geotransform: prefer ModelPixelScale + ModelTiepoint (north-up).
    let scale = dec.get_tag_f64_vec(Tag::ModelPixelScaleTag).ok();
    let tie = dec.get_tag_f64_vec(Tag::ModelTiepointTag).ok();
    let (origin_x, origin_y, scale_x, scale_y) = match (scale, tie) {
        (Some(s), Some(t)) if s.len() >= 2 && t.len() >= 6 => {
            let origin_x = t[3] - t[0] * s[0];
            let origin_y = t[4] + t[1] * s[1];
            (origin_x, origin_y, s[0], s[1])
        }
        _ => {
            // Fall back to a full 4x4 ModelTransformation (axis-aligned only).
            let m = dec
                .get_tag_f64_vec(Tag::ModelTransformationTag)
                .map_err(|_| MetaErr::Other("no geotransform tags".into()))?;
            if m.len() < 16 {
                return Err(MetaErr::Other("bad ModelTransformation".into()));
            }
            (m[3], m[7], m[0], -m[5])
        }
    };

    let nodata = dec
        .get_tag_ascii_string(Tag::GdalNodata)
        .ok()
        .and_then(|s| s.trim().parse::<f64>().ok());

    let geokeys = dec
        .get_tag_u16_vec(Tag::GeoKeyDirectoryTag)
        .map_err(|_| MetaErr::Other("no GeoKeyDirectory".into()))?;
    let epsg =
        epsg_from_geokeys(&geokeys).ok_or_else(|| MetaErr::Other("no EPSG in GeoKeys".into()))?;

    let proj_dst = proj_for_epsg(epsg)?;
    // proj4rs emits radians for geographic CRSs; the geotransform is in degrees.
    let target_is_geographic = proj_dst.is_latlong();

    Ok(CogMeta {
        width,
        height,
        tile_width,
        tile_height,
        tiles_across,
        tiles_per_band,
        compression,
        predictor,
        bits_per_sample,
        sample_format,
        samples_per_pixel,
        planar_config,
        tile_offsets,
        tile_byte_counts,
        origin_x,
        origin_y,
        scale_x,
        scale_y,
        nodata,
        target_is_geographic,
        proj_dst,
    })
}

// ---- locate --------------------------------------------------------------

#[rustler::nif]
fn band_count(meta: ResourceArc<CogMeta>) -> u32 {
    meta.samples_per_pixel as u32
}

#[rustler::nif(schedule = "DirtyCpu")]
fn locate(meta: ResourceArc<CogMeta>, x: f64, y: f64, band: u32, src_epsg: u32) -> LocateResult {
    if band >= meta.samples_per_pixel as u32 {
        return LocateResult::OutOfBounds;
    }
    // Build the source projection from the caller's EPSG (e.g. 3857, 4326, …).
    let proj_src = match proj_for_epsg(src_epsg) {
        Ok(p) => p,
        Err(MetaErr::Other(s)) => return LocateResult::Error(s),
        Err(MetaErr::NeedMore) => return LocateResult::Error("bad source EPSG".into()),
    };
    // proj4rs expects geographic inputs in radians; callers pass degrees.
    let (ix, iy) = if proj_src.is_latlong() {
        (x.to_radians(), y.to_radians())
    } else {
        (x, y)
    };

    // Reproject source CRS -> raster CRS.
    let (mut wx, mut wy) = match proj4rs::adaptors::transform_xy(&proj_src, &meta.proj_dst, ix, iy)
    {
        Ok(p) => p,
        Err(e) => return LocateResult::Error(format!("transform: {e:?}")),
    };
    if meta.target_is_geographic {
        // proj4rs returns radians for geographic CRSs; geotransform is in degrees.
        wx = wx.to_degrees();
        wy = wy.to_degrees();
    }

    // Inverse geotransform -> pixel col/row.
    let colf = (wx - meta.origin_x) / meta.scale_x;
    let rowf = (meta.origin_y - wy) / meta.scale_y;
    if !colf.is_finite() || !rowf.is_finite() || colf < 0.0 || rowf < 0.0 {
        return LocateResult::OutOfBounds;
    }
    let col = colf as u32;
    let row = rowf as u32;
    if col >= meta.width || row >= meta.height {
        return LocateResult::OutOfBounds;
    }

    let tile_col = col / meta.tile_width;
    let tile_row = row / meta.tile_height;
    let spatial_idx = tile_row * meta.tiles_across + tile_col;
    // Planar (PlanarConfiguration=2) stores each band as a separate tile plane,
    // band-major; chunky (=1) interleaves bands within one tile.
    let idx = if meta.planar_config == 2 {
        (band * meta.tiles_per_band + spatial_idx) as usize
    } else {
        spatial_idx as usize
    };
    if idx >= meta.tile_offsets.len() || idx >= meta.tile_byte_counts.len() {
        return LocateResult::OutOfBounds;
    }

    let offset = meta.tile_offsets[idx];
    let len = meta.tile_byte_counts[idx];
    // Sparse tile (GDAL encodes all-nodata tiles as offset/length 0).
    if offset == 0 || len == 0 {
        return LocateResult::Nodata;
    }

    let in_col = col % meta.tile_width;
    let in_row = row % meta.tile_height;
    let pixel_index = (in_row * meta.tile_width + in_col) as u64;

    LocateResult::Ok((offset, len, pixel_index))
}

// ---- decode --------------------------------------------------------------

#[rustler::nif(schedule = "DirtyCpu")]
fn decode(meta: ResourceArc<CogMeta>, tile: Binary, pixel_index: u64, band: u32) -> DecodeResult {
    if band >= meta.samples_per_pixel as u32 {
        return DecodeResult::Error(format!("band {band} out of range"));
    }
    let bytes = tile.as_slice();
    let idx = pixel_index as usize;
    match meta.compression {
        COMPRESSION_LERC => decode_lerc(&meta, bytes, idx, band),
        COMPRESSION_NONE | COMPRESSION_LZW | COMPRESSION_DEFLATE | COMPRESSION_ADOBE_DEFLATE => {
            decode_codec(&meta, bytes, idx, band)
        }
        other => DecodeResult::Error(format!("unsupported compression {other}")),
    }
}

fn decode_lerc(meta: &CogMeta, bytes: &[u8], idx: usize, band: u32) -> DecodeResult {
    let img = match lerc::decode(bytes) {
        Ok(i) => i,
        Err(e) => return DecodeResult::Error(format!("lerc: {e:?}")),
    };
    let band_idx = band as usize;
    // Multi-band LERC blobs store bands sequentially; planar/single-band blobs
    // (the common GDAL case) have one band, so band 0 maps straight through.
    let flat = if img.bands > 1 {
        band_idx * (img.width as usize) * (img.height as usize) + idx
    } else {
        idx
    };
    let mask = img
        .valid_masks
        .get(band_idx)
        .or_else(|| img.valid_masks.first());
    if let Some(m) = mask {
        let mask_idx = if img.bands > 1 { idx } else { flat };
        if !m.is_valid(mask_idx) {
            return DecodeResult::Nodata;
        }
    }
    let val = match sample_at(&img.data, flat) {
        Some(v) => v,
        None => return DecodeResult::Error("lerc pixel index out of range".into()),
    };
    finalize(meta, val)
}

fn sample_at(data: &lerc::SampleData, idx: usize) -> Option<PixelValue> {
    use lerc::SampleData::*;
    Some(match data {
        I8(v) => PixelValue::Int(*v.get(idx)? as i64),
        U8(v) => PixelValue::Int(*v.get(idx)? as i64),
        I16(v) => PixelValue::Int(*v.get(idx)? as i64),
        U16(v) => PixelValue::Int(*v.get(idx)? as i64),
        I32(v) => PixelValue::Int(*v.get(idx)? as i64),
        U32(v) => PixelValue::Int(*v.get(idx)? as i64),
        F32(v) => PixelValue::Float(*v.get(idx)? as f64),
        F64(v) => PixelValue::Float(*v.get(idx)?),
    })
}

fn decode_codec(meta: &CogMeta, bytes: &[u8], idx: usize, band: u32) -> DecodeResult {
    let bytes_per_sample = (meta.bits_per_sample / 8) as usize;
    // In a planar tile each plane holds a single band; in a chunky tile the bands
    // are interleaved per pixel.
    let (tile_spp, band_in_pixel) = if meta.planar_config == 2 {
        (1usize, 0usize)
    } else {
        (meta.samples_per_pixel as usize, band as usize)
    };
    let expected =
        (meta.tile_width as usize) * (meta.tile_height as usize) * tile_spp * bytes_per_sample;

    let mut raw = match meta.compression {
        COMPRESSION_NONE => bytes.to_vec(),
        COMPRESSION_LZW => {
            let mut d = weezl::decode::Decoder::with_tiff_size_switch(weezl::BitOrder::Msb, 8);
            match d.decode(bytes) {
                Ok(v) => v,
                Err(e) => return DecodeResult::Error(format!("lzw: {e:?}")),
            }
        }
        COMPRESSION_DEFLATE | COMPRESSION_ADOBE_DEFLATE => {
            let mut out = Vec::with_capacity(expected);
            let mut z = flate2::read::ZlibDecoder::new(bytes);
            if let Err(e) = z.read_to_end(&mut out) {
                return DecodeResult::Error(format!("inflate: {e:?}"));
            }
            out
        }
        other => return DecodeResult::Error(format!("unsupported compression {other}")),
    };

    if raw.len() < expected {
        return DecodeResult::Error(format!("tile short: {} < {}", raw.len(), expected));
    }

    // Horizontal differencing predictor (integer samples only).
    if meta.predictor == 2 {
        unpredict_horizontal(
            &mut raw,
            meta.tile_width as usize,
            meta.tile_height as usize,
            tile_spp,
            meta.bits_per_sample,
        );
    } else if meta.predictor == 3 {
        return DecodeResult::Error("floating-point predictor (3) not supported".into());
    }

    // Byte offset of the requested band's sample within the (decoded) tile.
    let byte_off = (idx * tile_spp + band_in_pixel) * bytes_per_sample;
    let val = match read_sample(&raw, byte_off, meta.sample_format, meta.bits_per_sample) {
        Some(v) => v,
        None => return DecodeResult::Error("pixel index out of range".into()),
    };
    finalize(meta, val)
}

/// Undo horizontal differencing (TIFF predictor 2) in place, per row & channel.
fn unpredict_horizontal(raw: &mut [u8], width: usize, height: usize, spp: usize, bits: u16) {
    let row_samples = width * spp;
    match bits {
        8 => {
            for r in 0..height {
                let base = r * row_samples;
                for i in spp..row_samples {
                    raw[base + i] = raw[base + i].wrapping_add(raw[base + i - spp]);
                }
            }
        }
        16 => {
            for r in 0..height {
                let base = r * row_samples * 2;
                for i in spp..row_samples {
                    let p = base + i * 2;
                    let prev = u16::from_le_bytes([raw[p - spp * 2], raw[p - spp * 2 + 1]]);
                    let cur = u16::from_le_bytes([raw[p], raw[p + 1]]);
                    raw[p..p + 2].copy_from_slice(&cur.wrapping_add(prev).to_le_bytes());
                }
            }
        }
        32 => {
            for r in 0..height {
                let base = r * row_samples * 4;
                for i in spp..row_samples {
                    let p = base + i * 4;
                    let prev = u32::from_le_bytes([
                        raw[p - spp * 4],
                        raw[p - spp * 4 + 1],
                        raw[p - spp * 4 + 2],
                        raw[p - spp * 4 + 3],
                    ]);
                    let cur = u32::from_le_bytes([raw[p], raw[p + 1], raw[p + 2], raw[p + 3]]);
                    raw[p..p + 4].copy_from_slice(&cur.wrapping_add(prev).to_le_bytes());
                }
            }
        }
        _ => {}
    }
}

/// Read one numeric sample from raw little-endian tile bytes.
fn read_sample(raw: &[u8], off: usize, sample_format: u16, bits: u16) -> Option<PixelValue> {
    let n = (bits / 8) as usize;
    let s = raw.get(off..off + n)?;
    Some(match (sample_format, bits) {
        // float
        (3, 32) => PixelValue::Float(f32::from_le_bytes(s.try_into().ok()?) as f64),
        (3, 64) => PixelValue::Float(f64::from_le_bytes(s.try_into().ok()?)),
        // signed int
        (2, 8) => PixelValue::Int(s[0] as i8 as i64),
        (2, 16) => PixelValue::Int(i16::from_le_bytes(s.try_into().ok()?) as i64),
        (2, 32) => PixelValue::Int(i32::from_le_bytes(s.try_into().ok()?) as i64),
        // unsigned int (default)
        (_, 8) => PixelValue::Int(s[0] as i64),
        (_, 16) => PixelValue::Int(u16::from_le_bytes(s.try_into().ok()?) as i64),
        (_, 32) => PixelValue::Int(u32::from_le_bytes(s.try_into().ok()?) as i64),
        _ => return None,
    })
}

/// Apply the nodata sentinel, otherwise return the value.
fn finalize(meta: &CogMeta, val: PixelValue) -> DecodeResult {
    if let Some(nd) = meta.nodata {
        let as_f = match val {
            PixelValue::Int(i) => i as f64,
            PixelValue::Float(f) => f,
        };
        if (as_f - nd).abs() <= f64::EPSILON.max(nd.abs() * 1e-9) {
            return DecodeResult::Nodata;
        }
    }
    DecodeResult::Ok(val)
}

rustler::init!("Elixir.GeoCog.Native");
