defmodule GeoCog.Stac do
  @moduledoc """
  Spatial routing for multi-sheet COG datasets via their STAC catalog.

  Datasets like LINZ's `nz-elevation` bucket are split into hundreds of map-sheet
  COGs. To read a value at a coordinate you must first pick the sheet that covers
  it. This module builds a bbox index from a STAC `collection.json` (each item
  carries a WGS84 `bbox` and the `.tiff` asset href) and routes a lon/lat point
  to the covering tile URL(s).

  The index is moderately expensive to build (one HTTP fetch per item), so build
  it once and reuse it:

      {:ok, index} = GeoCog.Stac.build_index(collection_url)
      [url | _] = GeoCog.Stac.route(index, 167.9145, -44.6584)
      {:ok, cog} = GeoCog.open(url)
      GeoCog.value_at_lonlat(cog, 167.9145, -44.6584)
  """

  @type bbox :: {float(), float(), float(), float()}
  @type entry :: %{bbox: bbox(), url: String.t()}
  @type index :: [entry()]

  @doc """
  Build a bbox index from a STAC `collection.json` URL.

  Options:
    * `:max_concurrency` — parallel item fetches (default 16)
    * `:limit` — only index the first N items (for testing)
    * `:req_options` — extra options for `Req.get/2`
  """
  @spec build_index(String.t(), keyword()) :: {:ok, index()} | {:error, term()}
  def build_index(collection_url, opts \\ []) do
    req_opts = Keyword.get(opts, :req_options, [])
    conc = Keyword.get(opts, :max_concurrency, 16)

    with {:ok, collection} <- get_json(collection_url, req_opts) do
      item_urls =
        collection
        |> Map.get("links", [])
        |> Enum.filter(&(&1["rel"] == "item"))
        |> Enum.map(&resolve(collection_url, &1["href"]))
        |> maybe_limit(opts[:limit])

      entries =
        item_urls
        |> Task.async_stream(&item_entry(&1, req_opts),
          max_concurrency: conc,
          timeout: 30_000,
          on_timeout: :kill_task
        )
        |> Enum.flat_map(fn
          {:ok, {:ok, entry}} -> [entry]
          _ -> []
        end)

      {:ok, entries}
    end
  end

  @doc """
  Like `build_index/2`, but memoizes the index in `GeoCog.Cache` keyed by
  `collection_url`, so repeated routing against the same collection skips the
  (expensive, one-fetch-per-item) rebuild.
  """
  @spec cached_index(String.t(), keyword()) :: {:ok, index()} | {:error, term()}
  def cached_index(collection_url, opts \\ []) do
    GeoCog.Cache.fetch({:stac_index, collection_url}, fn -> build_index(collection_url, opts) end)
  end

  @doc """
  Return the URLs of all tiles whose bbox contains the WGS84 `lon`/`lat` point
  (usually one; tiles can overlap at edges).
  """
  @spec route(index(), number(), number()) :: [String.t()]
  def route(index, lon, lat) do
    for %{bbox: {w, s, e, n}, url: url} <- index,
        lon >= w and lon <= e and lat >= s and lat <= n,
        do: url
  end

  @doc """
  Convenience: route to the covering tile, open it, and read the value at a
  WGS84 lon/lat. Returns the same shape as `GeoCog.value_at_lonlat/4`, or
  `:no_tile` when no sheet covers the point.
  """
  @spec value_at_lonlat(index(), number(), number(), keyword()) ::
          {:ok, number()} | :nodata | :out_of_bounds | :no_tile | {:error, term()}
  def value_at_lonlat(index, lon, lat, opts \\ []) do
    case route(index, lon, lat) do
      [] ->
        :no_tile

      [url | _] ->
        with {:ok, cog} <- GeoCog.open(url, opts) do
          GeoCog.value_at_lonlat(cog, lon, lat, opts)
        end
    end
  end

  # ---- internals ----------------------------------------------------------

  defp item_entry(item_url, req_opts) do
    with {:ok, item} <- get_json(item_url, req_opts),
         [w, s, e, n] <- item["bbox"],
         href when is_binary(href) <- asset_href(item) do
      {:ok, %{bbox: {w / 1, s / 1, e / 1, n / 1}, url: resolve(item_url, href)}}
    else
      _ -> {:error, {:bad_item, item_url}}
    end
  end

  defp asset_href(item) do
    item
    |> Map.get("assets", %{})
    |> Map.values()
    |> Enum.find_value(fn a ->
      href = a["href"]
      if is_binary(href) and String.ends_with?(href, [".tif", ".tiff"]), do: href
    end)
  end

  defp get_json(url, req_opts) do
    # Inherits global :geo_cog, :req_options (auth, adapter, …) via GeoCog.ReqClient.
    case GeoCog.ReqClient.get(url, nil, [req_opts]) do
      {:ok, body} when is_map(body) -> {:ok, body}
      {:ok, body} when is_binary(body) -> Jason.decode(body)
      {:error, reason} -> {:error, reason}
    end
  end

  # Resolve a relative STAC href ("./x.json", "x.tiff") against a base URL.
  defp resolve(base_url, href) do
    if String.starts_with?(href, "http") do
      href
    else
      base_dir(base_url) <> String.replace_prefix(href, "./", "")
    end
  end

  defp base_dir(url) do
    case String.split(url, "/") do
      parts when length(parts) > 1 -> parts |> Enum.drop(-1) |> Enum.join("/") |> Kernel.<>("/")
      _ -> url
    end
  end

  defp maybe_limit(list, nil), do: list
  defp maybe_limit(list, n) when is_integer(n), do: Enum.take(list, n)
end
