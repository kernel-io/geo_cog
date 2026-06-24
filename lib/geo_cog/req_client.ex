defmodule GeoCog.ReqClient do
  @moduledoc """
  Centralized HTTP for `GeoCog`/`GeoCog.Stac`, so every request shares one place to
  configure `Req`.

  Options are resolved in layers, later overriding earlier:

    1. `Application.get_env(:geo_cog, :req_options, [])` — global config
    2. per-instance options captured at `GeoCog.open/2`
    3. per-call `:req_options`

  Anything `Req` understands can go in any layer — `aws_sigv4:` (AWS auth for
  private buckets), `finch:`/`adapter:`/`plug:` (swap the transport), `retry:`,
  `connect_options:`, extra `headers:`, etc.

      config :geo_cog, req_options: [
        aws_sigv4: [
          access_key_id: System.fetch_env!("AWS_ACCESS_KEY_ID"),
          secret_access_key: System.fetch_env!("AWS_SECRET_ACCESS_KEY"),
          service: "s3",
          region: "ap-southeast-2"
        ]
      ]
  """

  @doc """
  Resolve the effective `Req` options from `layers` (a list of keyword lists,
  later overriding earlier) merged on top of the global `:geo_cog, :req_options`.
  """
  @spec resolve([keyword() | nil]) :: keyword()
  def resolve(layers) do
    Enum.reduce([global() | layers], [], fn layer, acc -> Keyword.merge(acc, layer || []) end)
  end

  @doc """
  Fetch bytes from `url`. `range` is `{first_byte, last_byte}` for a ranged read
  or `nil` for a whole-object/JSON fetch.

  `url` may be an `http(s)://` URL (fetched via `Req`, with `layers` merged via
  `resolve/1`) **or a local file** — either `file:///abs/path` or a bare
  filesystem path. Local files are range-read with `:file.pread/3`, which makes
  them a first-class dev/test source with no server. `layers` are ignored for
  local reads.

  Returns `{:ok, body}` (HTTP status 200/206), otherwise `{:error, reason}`.
  """
  @spec get(String.t(), {non_neg_integer(), non_neg_integer()} | nil, [keyword() | nil]) ::
          {:ok, term()} | {:error, term()}
  def get(url, range, layers) do
    if local?(url) do
      local_get(local_path(url), range)
    else
      http_get(url, range, layers)
    end
  end

  defp http_get(url, range, layers) do
    opts = layers |> resolve() |> put_range_header(range)

    case Req.get(url, opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in [200, 206] ->
        {:ok, body}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, {:http_error, reason}}
    end
  end

  # ---- local files --------------------------------------------------------

  defp local?(url), do: not String.starts_with?(url, ["http://", "https://"])

  defp local_path("file://" <> path), do: path
  defp local_path(path), do: path

  defp local_get(path, nil) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, {:file_error, reason}}
    end
  end

  defp local_get(path, {first, last}) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, fd} ->
        result = :file.pread(fd, first, last - first + 1)
        File.close(fd)

        case result do
          {:ok, data} -> {:ok, data}
          :eof -> {:error, {:file_error, :eof}}
          {:error, reason} -> {:error, {:file_error, reason}}
        end

      {:error, reason} ->
        {:error, {:file_error, reason}}
    end
  end

  defp global, do: Application.get_env(:geo_cog, :req_options, [])

  # Merge a Range header into any user-supplied :headers without emitting a
  # duplicate :headers key (Req accepts a list of tuples or a map).
  defp put_range_header(opts, nil), do: opts

  defp put_range_header(opts, {first, last}) do
    range = {"range", "bytes=#{first}-#{last}"}
    existing = opts |> Keyword.get(:headers, []) |> to_header_list()
    Keyword.put(opts, :headers, existing ++ [range])
  end

  defp to_header_list(headers) when is_map(headers), do: Map.to_list(headers)
  defp to_header_list(headers) when is_list(headers), do: headers
end
