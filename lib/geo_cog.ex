defmodule GeoCog do
  @moduledoc """
  Read single pixel values from Cloud-Optimized GeoTIFFs over HTTP range
  requests, addressed by a coordinate in a configurable CRS (EPSG:3857 by
  default; see `:input_epsg`).

  All HTTP I/O happens here via `Req`; the heavy lifting (header parsing,
  reprojection, tile decode) is delegated to the `GeoCog.Native` Rustler NIF.

      {:ok, cog} = GeoCog.open("https://nz-elevation.s3.ap-southeast-2.amazonaws.com/.../tile.tiff")
      GeoCog.value_at_lonlat(cog, 168.27, -46.37)
      #=> {:ok, 12.34}

  ## Configuring Req (auth, adapter, …)

  Every request goes through `GeoCog.ReqClient`, which merges, in order (later
  wins): the global `config :geo_cog, :req_options`, the `:req_options` passed to
  `open/2` (remembered on the returned struct), then any per-call `:req_options`.
  Use this for private buckets, custom transports, retries, etc.:

      # AWS SigV4 auth for a private S3 bucket (Req has built-in support):
      config :geo_cog, req_options: [
        aws_sigv4: [access_key_id: "…", secret_access_key: "…", service: "s3", region: "ap-southeast-2"]
      ]

      # Per-open override (a custom Finch pool, extra headers, a test plug):
      GeoCog.open(url, req_options: [finch: MyFinch, headers: [{"x-trace", "1"}]])
  """

  @enforce_keys [:url, :meta]
  defstruct [:url, :meta, req_options: [], input_epsg: 3857]

  @type t :: %__MODULE__{
          url: String.t(),
          meta: GeoCog.Native.meta(),
          req_options: keyword(),
          input_epsg: pos_integer()
        }

  # Initial header window; widened automatically if the NIF reports it's short.
  @default_header_bytes 512 * 1024
  @max_header_bytes 16 * 1024 * 1024
  # EPSG that `value_at/4` coordinates are interpreted in unless overridden.
  @default_input_epsg 3857

  @doc """
  Open a COG at `url`, fetching and parsing just its header.

  Options:
    * `:header_bytes` — initial header window size (default #{@default_header_bytes})
    * `:input_epsg` — EPSG the coordinates passed to `value_at/4` are in
      (default #{@default_input_epsg}, Web Mercator). The raster's own CRS is
      detected from the file; this only sets the *query* coordinate system.
    * `:req_options`  — `Req` options for this and all later calls on the returned
      struct (merged over `config :geo_cog, :req_options`). See the module docs.
  """
  @spec open(String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def open(url, opts \\ []) do
    want = Keyword.get(opts, :header_bytes, @default_header_bytes)
    req_opts = Keyword.get(opts, :req_options, [])
    input_epsg = Keyword.get(opts, :input_epsg, @default_input_epsg)
    do_open(url, want, req_opts, input_epsg)
  end

  @doc """
  Like `open/2`, but memoizes the opened struct in `GeoCog.Cache` keyed by `url`
  (COG headers are immutable), so repeated opens skip the network round-trip.

  Keyed by URL only — assumes the same access config per URL (set auth globally
  via `config :geo_cog, :req_options`). Use `open/2` directly if you need per-open
  isolation.
  """
  @spec open_cached(String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def open_cached(url, opts \\ []) do
    GeoCog.Cache.fetch({:geo_cog, url}, fn -> open(url, opts) end)
  end

  defp do_open(_url, want, _req_opts, _epsg) when want > @max_header_bytes,
    do: {:error, :header_too_large}

  defp do_open(url, want, req_opts, input_epsg) do
    with {:ok, bytes} <- GeoCog.ReqClient.get(url, {0, want - 1}, [req_opts]) do
      case GeoCog.Native.open(bytes) do
        {:ok, meta} ->
          {:ok, %__MODULE__{url: url, meta: meta, req_options: req_opts, input_epsg: input_epsg}}

        {:need_bytes, n} ->
          do_open(url, max(n, want * 2), req_opts, input_epsg)

        {:error, reason} ->
          {:error, {:open_failed, reason}}
      end
    end
  end

  @doc "Number of bands (samples per pixel)."
  @spec band_count(t()) :: non_neg_integer()
  def band_count(%__MODULE__{} = cog), do: GeoCog.Native.band_count(cog.meta)

  @doc """
  Read the pixel value at a coordinate `(x, y)`.

  Coordinates are interpreted in the COG's `:input_epsg` (set at `open/2`,
  default EPSG:3857) unless overridden per call.

  Options:
    * `:band` — 0-indexed band to read (default 0)
    * `:input_epsg` — override the EPSG these coordinates are in for this call
      (geographic CRSs expect degrees, e.g. `4326` → `(lon, lat)`)

  Returns `{:ok, number}`, `:nodata`, `:out_of_bounds`, or `{:error, reason}`.
  """
  @spec value_at(t(), number(), number(), keyword()) ::
          {:ok, number()} | :nodata | :out_of_bounds | {:error, term()}
  def value_at(%__MODULE__{} = cog, x, y, opts \\ []) do
    band = Keyword.get(opts, :band, 0)
    epsg = Keyword.get(opts, :input_epsg, cog.input_epsg)

    case GeoCog.Native.locate(cog.meta, x / 1, y / 1, band, epsg) do
      {:ok, {offset, len, pixel_index}} ->
        with {:ok, tile} <- get_tile(cog, offset, len, opts) do
          decode_tile(cog, tile, pixel_index, band)
        end

      :nodata ->
        :nodata

      :out_of_bounds ->
        :out_of_bounds

      {:error, reason} ->
        {:error, {:locate_failed, reason}}
    end
  end

  @doc """
  Read every band's value at a coordinate (interpreted like `value_at/4`),
  returning `{:ok, [b0, b1, ...]}`. Fetches each distinct tile once (one request
  for chunky rasters, one per band for planar). Returns `:nodata`/`:out_of_bounds`
  if the first band reports them, or `{:error, reason}`.
  """
  @spec values_at(t(), number(), number(), keyword()) ::
          {:ok, [number()]} | :nodata | :out_of_bounds | {:error, term()}
  def values_at(%__MODULE__{} = cog, x, y, opts \\ []) do
    bands = band_count(cog)

    0..(bands - 1)
    |> Enum.reduce_while({:ok, [], %{}}, fn band, {:ok, acc, cache} ->
      case fetch_band(cog, x / 1, y / 1, band, cache, opts) do
        {:ok, value, cache} -> {:cont, {:ok, [value | acc], cache}}
        other -> {:halt, other}
      end
    end)
    |> case do
      {:ok, values, _cache} -> {:ok, Enum.reverse(values)}
      other -> other
    end
  end

  defp fetch_band(cog, x, y, band, cache, opts) do
    epsg = Keyword.get(opts, :input_epsg, cog.input_epsg)

    case GeoCog.Native.locate(cog.meta, x, y, band, epsg) do
      {:ok, {offset, len, pixel_index}} ->
        with {:ok, tile, cache} <- cached_get_tile(cog, offset, len, cache, opts) do
          with_cache(decode_tile(cog, tile, pixel_index, band), cache)
        end

      :nodata ->
        :nodata

      :out_of_bounds ->
        :out_of_bounds

      {:error, reason} ->
        {:error, {:locate_failed, reason}}
    end
  end

  # Decode a fetched tile, normalizing the NIF result for callers.
  defp decode_tile(cog, tile, pixel_index, band) do
    case GeoCog.Native.decode(cog.meta, tile, pixel_index, band) do
      {:ok, value} -> {:ok, value}
      :nodata -> :nodata
      {:error, reason} -> {:error, {:decode_failed, reason}}
    end
  end

  defp with_cache({:ok, value}, cache), do: {:ok, value, cache}
  defp with_cache(other, _cache), do: other

  defp cached_get_tile(cog, offset, len, cache, opts) do
    case cache do
      %{^offset => tile} ->
        {:ok, tile, cache}

      _ ->
        with {:ok, tile} <- get_tile(cog, offset, len, opts) do
          {:ok, tile, Map.put(cache, offset, tile)}
        end
    end
  end

  @doc """
  Read the pixel value at a WGS84 lon/lat (degrees).

  Equivalent to `value_at/4` with `input_epsg: 4326` — the lon/lat is reprojected
  straight to the raster CRS (no intermediate Web Mercator step).
  """
  @spec value_at_lonlat(t(), number(), number(), keyword()) ::
          {:ok, number()} | :nodata | :out_of_bounds | {:error, term()}
  def value_at_lonlat(%__MODULE__{} = cog, lon, lat, opts \\ []) do
    value_at(cog, lon, lat, Keyword.put(opts, :input_epsg, 4326))
  end

  @doc "Convert WGS84 lon/lat degrees to Web Mercator (EPSG:3857) meters."
  @spec lonlat_to_webmercator(number(), number()) :: {float(), float()}
  def lonlat_to_webmercator(lon, lat) do
    r = 6_378_137.0
    x = r * (lon * :math.pi() / 180.0)
    y = r * :math.log(:math.tan(:math.pi() / 4.0 + lat * :math.pi() / 360.0))
    {x, y}
  end

  # ---- HTTP ---------------------------------------------------------------

  # Range-fetch one tile, layering per-call :req_options over the struct's
  # (captured at open) over the global config.
  defp get_tile(cog, offset, len, opts) do
    layers = [cog.req_options, Keyword.get(opts, :req_options, [])]
    GeoCog.ReqClient.get(cog.url, {offset, offset + len - 1}, layers)
  end
end
