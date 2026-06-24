defmodule GeoCog.ReqClientTest do
  # async: false — these tests mutate the global :geo_cog, :req_options app env.
  use ExUnit.Case, async: false

  @fixture Path.join([__DIR__, "fixtures", "dem_single.tif"])
  # First @oracle pixel from geo_cog_test.exs.
  @oracle_lon 168.27052674
  @oracle_lat -46.36924274
  @oracle_value 2.05272937
  @url "https://example.invalid/dem.tif"

  # A Req adapter that serves a local file honoring the Range header. Lets us
  # drive the whole HTTP pipeline offline and prove adapter/config swapping.
  defp file_adapter(path, capture \\ nil) do
    fn request ->
      if capture, do: send(capture, {:req_headers, request.headers})
      bytes = File.read!(path)
      {first, last} = range(request, byte_size(bytes))
      body = binary_part(bytes, first, last - first + 1)
      {request, %Req.Response{status: 206, headers: %{}, body: body}}
    end
  end

  defp range(request, size) do
    case Req.Request.get_header(request, "range") do
      ["bytes=" <> spec | _] ->
        [f, l] = String.split(spec, "-")
        {String.to_integer(f), min(String.to_integer(l), size - 1)}

      _ ->
        {0, size - 1}
    end
  end

  describe "resolve/1 precedence (global < instance < per-call)" do
    setup do
      Application.put_env(:geo_cog, :req_options, source: :global, shared: :global)
      on_exit(fn -> Application.delete_env(:geo_cog, :req_options) end)
    end

    test "later layers win; global fills the rest" do
      resolved = GeoCog.ReqClient.resolve([[shared: :instance, only_inst: 1], [shared: :call]])
      assert resolved[:source] == :global
      assert resolved[:only_inst] == 1
      assert resolved[:shared] == :call
    end
  end

  describe "global config + adapter swap, offline" do
    test "value_at flows through a Req adapter set in app env (no network)" do
      Application.put_env(:geo_cog, :req_options, adapter: file_adapter(@fixture))
      on_exit(fn -> Application.delete_env(:geo_cog, :req_options) end)

      assert {:ok, cog} = GeoCog.open(@url)
      assert {:ok, v} = GeoCog.value_at_lonlat(cog, @oracle_lon, @oracle_lat)
      assert_in_delta v, @oracle_value, 0.001
    end

    test "per-call :req_options override the instance options" do
      # Instance (from open) serves the fixture; per-call forces an error.
      assert {:ok, cog} = GeoCog.open(@url, req_options: [adapter: file_adapter(@fixture)])
      bad = [adapter: fn req -> {req, %Req.Response{status: 503, body: ""}} end, retry: false]

      assert {:error, {:http_status, 503}} =
               GeoCog.value_at_lonlat(cog, @oracle_lon, @oracle_lat, req_options: bad)
    end

    test "configured Req options (e.g. auth headers) reach the request" do
      Application.put_env(:geo_cog, :req_options,
        adapter: file_adapter(@fixture, self()),
        headers: [{"authorization", "Bearer test-token"}]
      )

      on_exit(fn -> Application.delete_env(:geo_cog, :req_options) end)

      assert {:ok, _cog} = GeoCog.open(@url)
      assert_received {:req_headers, headers}

      assert Req.Request.get_header(%Req.Request{headers: headers}, "authorization") ==
               ["Bearer test-token"]
    end
  end
end
