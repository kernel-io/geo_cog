defmodule GeoCog.Native do
  @moduledoc """
  Rustler NIF bindings for the `geo_cog` crate.

  Pure-compute functions: parse a COG header, locate the tile/byte-range for a
  coordinate in a caller-given CRS, and decode a single tile's bytes into a
  value. All HTTP I/O lives in Elixir (see `GeoCog`); this module never touches
  the network.
  """
  use Rustler, otp_app: :geo_cog, crate: :geo_cog

  @typedoc "Opaque handle to parsed COG metadata (a Rust resource)."
  @opaque meta :: reference()

  @doc """
  Parse a COG header from `header_bytes`.

  Returns `{:ok, meta}`, `{:need_bytes, n}` if the header window was too small
  (caller should re-fetch `n` bytes and retry), or `{:error, reason}`.
  """
  @spec open(binary()) :: {:ok, meta} | {:need_bytes, non_neg_integer()} | {:error, String.t()}
  def open(_header_bytes), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Number of bands (samples per pixel) in the raster."
  @spec band_count(meta) :: non_neg_integer()
  def band_count(_meta), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Locate the tile byte range + in-tile pixel for a coordinate `(x, y)` given in
  `src_epsg` (e.g. 3857 metres, or 4326 degrees) and a 0-indexed `band`. The
  source projection is built per call from `src_epsg`. Returns
  `{:ok, {offset, len, pixel_index}}`, `:nodata` (sparse tile), `:out_of_bounds`,
  or `{:error, reason}`.

  For planar rasters the byte range depends on the band; for chunky rasters all
  bands share a tile and `band` only matters in `decode/4`.
  """
  @spec locate(meta, float(), float(), non_neg_integer(), non_neg_integer()) ::
          {:ok, {non_neg_integer(), non_neg_integer(), non_neg_integer()}}
          | :nodata
          | :out_of_bounds
          | {:error, String.t()}
  def locate(_meta, _x, _y, _band, _src_epsg), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Decode a single tile's `tile_bytes` and return the value at `pixel_index` for
  the 0-indexed `band`. Returns `{:ok, number}`, `:nodata`, or `{:error, reason}`.
  """
  @spec decode(meta, binary(), non_neg_integer(), non_neg_integer()) ::
          {:ok, number()} | :nodata | {:error, String.t()}
  def decode(_meta, _tile_bytes, _pixel_index, _band), do: :erlang.nif_error(:nif_not_loaded)
end
