defmodule GeoCog.CacheTest do
  # async: false — shares the singleton GeoCog.Cache table and the :geo_cog app env.
  use ExUnit.Case, async: false

  @fixture Path.join([__DIR__, "fixtures", "dem_single.tif"])
  @url "https://example.invalid/dem.tif"

  setup do
    GeoCog.Cache.clear()
    on_exit(&GeoCog.Cache.clear/0)
  end

  describe "fetch/2 read-through" do
    test "computes once, then serves the cached value" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)
      compute = fn -> Agent.update(counter, &(&1 + 1)) && {:ok, :value} end

      assert {:ok, :value} = GeoCog.Cache.fetch(:k, compute)
      assert {:ok, :value} = GeoCog.Cache.fetch(:k, compute)
      assert Agent.get(counter, & &1) == 1
    end

    test "does not cache non-:ok results" do
      assert {:error, :boom} = GeoCog.Cache.fetch(:e, fn -> {:error, :boom} end)
      assert GeoCog.Cache.get(:e) == :miss
    end
  end

  describe "ttl expiry" do
    setup do
      Application.put_env(:geo_cog, :cache_ttl_ms, 50)
      on_exit(fn -> Application.delete_env(:geo_cog, :cache_ttl_ms) end)
    end

    test "entries expire after the configured ttl" do
      assert :ok = GeoCog.Cache.put(:t, 1)
      assert {:ok, 1} = GeoCog.Cache.get(:t)
      Process.sleep(80)
      assert :miss = GeoCog.Cache.get(:t)
    end

    test "fetch recomputes after expiry" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)
      compute = fn -> Agent.update(counter, &(&1 + 1)) && {:ok, :value} end

      assert {:ok, :value} = GeoCog.Cache.fetch(:tf, compute)
      Process.sleep(80)
      assert {:ok, :value} = GeoCog.Cache.fetch(:tf, compute)
      assert Agent.get(counter, & &1) == 2
    end
  end

  describe "get / put / delete / clear" do
    test "round-trips and removes entries" do
      assert :miss = GeoCog.Cache.get(:a)
      assert :ok = GeoCog.Cache.put(:a, 1)
      assert {:ok, 1} = GeoCog.Cache.get(:a)
      assert :ok = GeoCog.Cache.delete(:a)
      assert :miss = GeoCog.Cache.get(:a)
    end
  end

  describe "open_cached/2 (offline)" do
    test "fetches the header only once across repeated opens" do
      parent = self()
      Application.put_env(:geo_cog, :req_options, adapter: counting_adapter(@fixture, parent))
      on_exit(fn -> Application.delete_env(:geo_cog, :req_options) end)

      assert {:ok, cog1} = GeoCog.open_cached(@url)
      assert {:ok, cog2} = GeoCog.open_cached(@url)
      assert cog1 == cog2

      # Exactly one network fetch happened.
      assert_received :fetched
      refute_received :fetched
    end
  end

  # A Req adapter that serves the fixture (honoring Range) and signals each call.
  defp counting_adapter(path, parent) do
    fn request ->
      send(parent, :fetched)
      bytes = File.read!(path)

      {first, last} =
        case Req.Request.get_header(request, "range") do
          ["bytes=" <> spec | _] ->
            [f, l] = String.split(spec, "-")
            {String.to_integer(f), min(String.to_integer(l), byte_size(bytes) - 1)}

          _ ->
            {0, byte_size(bytes) - 1}
        end

      {request, %Req.Response{status: 206, headers: %{}, body: binary_part(bytes, first, last - first + 1)}}
    end
  end
end
