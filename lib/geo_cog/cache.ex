defmodule GeoCog.Cache do
  @moduledoc """
  Supervised, ETS-backed read-through cache shared across the app, with a TTL.

  Opening a COG costs a network round-trip + header parse, and building a STAC
  index costs hundreds of fetches — but both are derived from immutable remote
  data, so they cache well. Entries expire after a TTL (default 1 day) so a
  long-lived process eventually re-reads upstream data.

  Design (per OTP conventions): the GenServer's only job is to **own** the ETS
  table so it lives as long as the supervision tree. The table is `:public` with
  `read_concurrency`, so the hot path — `fetch/2` lookups — reads directly from
  any process and never serializes through the GenServer. The (slow) compute
  function in `fetch/2` runs in the **caller**, never in a server callback, so a
  slow network open can't block the cache.

  Expiry is lazy on read (an expired entry reads as a miss) and a periodic sweep
  reclaims entries that are never read again. Configure the TTL with:

      config :geo_cog, cache_ttl_ms: 24 * 60 * 60 * 1000

  Concurrent misses for the same key may each run the compute function; the work
  is idempotent so the last write wins. Only `{:ok, value}` results are cached.
  """
  use GenServer

  @table :cog_cache
  @default_ttl_ms 24 * 60 * 60 * 1000
  @max_sweep_interval_ms 60 * 60 * 1000

  # ---- client API ---------------------------------------------------------

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Return the cached value for `key`, or compute it with `fun` (a 0-arity function
  returning `{:ok, value}` or an error), caching only `{:ok, value}`.
  """
  @spec fetch(term(), (-> {:ok, value} | error)) :: {:ok, value} | error
        when value: term(), error: term()
  def fetch(key, fun) do
    case get(key) do
      {:ok, _value} = hit ->
        hit

      :miss ->
        case fun.() do
          {:ok, value} ->
            put(key, value)
            {:ok, value}

          other ->
            other
        end
    end
  end

  @doc """
  Look up `key`; returns `{:ok, value}` or `:miss` (also `:miss` if the entry has
  expired, which drops it lazily).

  Assumes the cache (and its ETS table) is running under the supervision tree —
  if it isn't, this raises, which is the correct signal for a setup error.
  """
  @spec get(term()) :: {:ok, term()} | :miss
  def get(key) do
    case :ets.lookup(@table, key) do
      [{^key, value, expires_at}] ->
        if expires_at > now() do
          {:ok, value}
        else
          :ets.delete(@table, key)
          :miss
        end

      [] ->
        :miss
    end
  end

  @doc "Insert or overwrite `key`, expiring after the configured TTL."
  @spec put(term(), term()) :: :ok
  def put(key, value) do
    :ets.insert(@table, {key, value, now() + ttl_ms()})
    :ok
  end

  @doc "Drop `key`."
  @spec delete(term()) :: :ok
  def delete(key) do
    :ets.delete(@table, key)
    :ok
  end

  @doc "Empty the cache."
  @spec clear() :: :ok
  def clear do
    :ets.delete_all_objects(@table)
    :ok
  end

  @doc "Number of cached entries (may include expired-but-not-yet-swept ones)."
  @spec size() :: non_neg_integer()
  def size, do: :ets.info(@table, :size)

  # ---- server -------------------------------------------------------------

  @impl true
  def init(_opts) do
    table = :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    schedule_sweep()
    {:ok, %{table: table}}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep_expired()
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep do
    Process.send_after(self(), :sweep, min(ttl_ms(), @max_sweep_interval_ms))
  end

  # Delete every entry whose expiry is at or before now.
  defp sweep_expired do
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now()}], [true]}])
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp ttl_ms, do: Application.get_env(:geo_cog, :cache_ttl_ms, @default_ttl_ms)
end
