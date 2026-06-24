defmodule GeoCogTest do
  use ExUnit.Case, async: true

  describe "lonlat_to_webmercator/2" do
    test "origin maps to (0, 0)" do
      assert {x, y} = GeoCog.lonlat_to_webmercator(0.0, 0.0)
      assert_in_delta x, 0.0, 1.0e-6
      assert_in_delta y, 0.0, 1.0e-6
    end

    test "180 degrees lon maps to the Web Mercator world edge" do
      {x, _} = GeoCog.lonlat_to_webmercator(180.0, 0.0)
      assert_in_delta x, 20_037_508.34, 1.0
    end

    test "latitude is symmetric about the equator" do
      {_, yn} = GeoCog.lonlat_to_webmercator(10.0, 30.0)
      {_, ys} = GeoCog.lonlat_to_webmercator(10.0, -30.0)
      assert_in_delta yn, -ys, 1.0e-6
    end
  end

  describe "GeoCog.Native.open/1" do
    test "returns an error on non-TIFF bytes (no crash)" do
      assert {:error, _} = GeoCog.Native.open(:binary.copy(<<0>>, 64))
    end
  end

  describe "reading a local file (dev path, no network)" do
    @dem Path.join([__DIR__, "fixtures", "dem_single.tif"])

    test "GeoCog.open + value_at_lonlat works on a bare filesystem path" do
      assert {:ok, cog} = GeoCog.open(@dem)
      assert {:ok, v} = GeoCog.value_at_lonlat(cog, 168.27052674, -46.36924274)
      assert_in_delta v, 2.05272937, 0.001
    end

    test "also accepts a file:// URL" do
      assert {:ok, cog} = GeoCog.open("file://" <> @dem)
      assert {:ok, v} = GeoCog.value_at_lonlat(cog, 168.27052674, -46.36924274)
      assert_in_delta v, 2.05272937, 0.001
    end

    test "a missing file returns an error tuple, not a crash" do
      assert {:error, {:file_error, :enoent}} = GeoCog.open("/no/such/file.tif")
    end
  end

  describe "configurable input CRS" do
    @dem Path.join([__DIR__, "fixtures", "dem_single.tif"])
    @lon 168.27052674
    @lat -46.36924274
    @val 2.05272937

    test "same point via 3857 (default) and 4326 agree" do
      assert {:ok, cog} = GeoCog.open(@dem)
      {x, y} = GeoCog.lonlat_to_webmercator(@lon, @lat)

      assert {:ok, v3857} = GeoCog.value_at(cog, x, y)
      assert {:ok, v4326} = GeoCog.value_at(cog, @lon, @lat, input_epsg: 4326)
      assert {:ok, vll} = GeoCog.value_at_lonlat(cog, @lon, @lat)

      for v <- [v3857, v4326, vll], do: assert_in_delta(v, @val, 0.001)
    end

    test ":input_epsg at open sets the default query CRS" do
      assert {:ok, cog} = GeoCog.open(@dem, input_epsg: 4326)
      # Coordinates are now treated as lon/lat, no per-call override needed.
      assert {:ok, v} = GeoCog.value_at(cog, @lon, @lat)
      assert_in_delta v, @val, 0.001
    end

    test "an unsupported source EPSG returns an error" do
      assert {:ok, cog} = GeoCog.open(@dem)
      assert {:error, {:locate_failed, _}} = GeoCog.value_at(cog, 1.0, 2.0, input_epsg: 99_999)
    end
  end

  # ---- integration: committed COG fixtures vs GDAL oracle ----------------
  #
  # Fixtures in test/fixtures were produced with GDAL (see test/fixtures/README);
  # expected values were captured from `gdallocationinfo -valonly`. These tests
  # are self-contained (no network, no external files).
  @fixtures Path.join(__DIR__, "fixtures")

  # Helper: open a fixture and read the value at (lon, lat) for `band`, doing the
  # locate -> slice tile -> decode dance directly against the NIF (no HTTP).
  defp open_fixture(name) do
    bytes = File.read!(Path.join(@fixtures, name))
    {:ok, meta} = GeoCog.Native.open(bytes)
    {bytes, meta}
  end

  defp fixture_value(bytes, meta, lon, lat, band) do
    {x, y} = GeoCog.lonlat_to_webmercator(lon, lat)

    case GeoCog.Native.locate(meta, x, y, band, 3857) do
      {:ok, {off, len, idx}} ->
        GeoCog.Native.decode(meta, :binary.part(bytes, off, len), idx, band)

      other ->
        other
    end
  end

  # Oracle: 5 pixels of the (matching) DEM/RGB fixtures, captured from
  # `gdallocationinfo -valonly`. Values are distinct per pixel, so these exercise
  # spatial indexing as well as band indexing. {lon, lat, dem, [r, g, b]}.
  @oracle [
    {168.27052674, -46.36924274, 2.05272937, [0, 88, 177]},
    {168.27155662, -46.36986062, 1.94327545, [0, 83, 175]},
    {168.27227753, -46.37068446, 1.76499200, [0, 75, 170]},
    {168.27310144, -46.37171427, 1.93505085, [0, 83, 174]},
    {168.27382235, -46.36944870, 1.35359097, [0, 58, 160]}
  ]

  describe "single-band COG fixture (Float32, EPSG:4326)" do
    @describetag :integration

    test "value at each pixel matches gdallocationinfo" do
      {bytes, meta} = open_fixture("dem_single.tif")
      assert GeoCog.Native.band_count(meta) == 1

      for {lon, lat, dem, _rgb} <- @oracle do
        assert {:ok, v} = fixture_value(bytes, meta, lon, lat, 0)
        assert_in_delta v, dem, 0.001
      end
    end

    test "out-of-bounds coordinate is reported" do
      {_bytes, meta} = open_fixture("dem_single.tif")
      {x, y} = GeoCog.lonlat_to_webmercator(0.0, 0.0)
      assert GeoCog.Native.locate(meta, x, y, 0, 3857) == :out_of_bounds
    end
  end

  describe "multi-band COG fixtures vs GDAL oracle (chunky + planar)" do
    @describetag :integration

    for fixture <- ["rgb_chunky.tif", "rgb_planar.tif"] do
      test "#{fixture}: every band at every pixel matches the oracle" do
        {bytes, meta} = open_fixture(unquote(fixture))
        assert GeoCog.Native.band_count(meta) == 3

        for {lon, lat, _dem, rgb} <- @oracle,
            {expected, band} <- Enum.with_index(rgb) do
          assert {:ok, value} = fixture_value(bytes, meta, lon, lat, band)

          assert value == expected,
                 "#{unquote(fixture)} @ (#{lon},#{lat}) band #{band}: " <>
                   "got #{value}, expected #{expected}"
        end
      end
    end
  end

  # ---- external: live LINZ nz-elevation S3 bucket ------------------------
  @s3_tile "https://nz-elevation.s3.ap-southeast-2.amazonaws.com/southland/southland_2020-2023/dem_1m/2193/CB08_10000_0104.tiff"
  @s3_collection "https://nz-elevation.s3.ap-southeast-2.amazonaws.com/southland/southland_2020-2023/dem_1m/2193/collection.json"

  describe "live LERC COG over S3 range requests" do
    @describetag :external

    test "reads a plausible elevation via lon/lat" do
      assert {:ok, cog} = GeoCog.open(@s3_tile)
      assert {:ok, v} = GeoCog.value_at_lonlat(cog, 167.93, -44.65)
      assert v > -1.0 and v < 1400.0
    end

    test "STAC routing selects the covering sheet" do
      assert {:ok, index} = GeoCog.Stac.build_index(@s3_collection, limit: 40)
      assert [url | _] = GeoCog.Stac.route(index, 167.9145, -44.6584)
      assert String.ends_with?(url, "CB08_10000_0104.tiff")
    end
  end
end
