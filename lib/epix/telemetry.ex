defmodule Epix.Telemetry do
  @moduledoc """
  The `:telemetry` events epix emits.

  Spans emit `:start`, `:stop` and `:exception` events in the usual
  `:telemetry.span/3` form: `system_time` on start, `duration` on stop and
  exception, both with `monotonic_time`.

  | Event | Measurements | Metadata |
  | --- | --- | --- |
  | `[:epix, :run, *]` (span) | | `step`, then on stop `outcome` (`:ok`, `:error`), `stop_reason`, `steps` |
  | `[:epix, :model, *]` (span, one per request) | on stop `input_tokens`, `output_tokens` when reported | `step`, `attempt`, then on stop `outcome` (`:ok`, `:error`, `:cancelled`), `finish_reason` |
  | `[:epix, :tool, *]` (span) | | `step`, `tool`, `call_id`, then on stop `ran` |
  | `[:epix, :lua, *]` (span, one per sandbox run) | | `kind` (`:eval`, `:run_tool`), then on stop `outcome` (`:ok`, `:error`, `:timeout`, `:cancelled`, `:exited`) |
  | `[:epix, :retry]` | `delay_ms` | `step`, `attempt`, `max` |
  | `[:epix, :compaction]` | `before`, `after` (estimated tokens) | `step`, `reason` (`:threshold`, `:overflow`), `outcome` (`:ok`, `:error`, `:no_gain`) |

  The run's `:telemetry_metadata` option (`Epix.Runner.run/4`; `Epix.Session`
  puts its `session_id` there) is merged into the metadata of every event of a
  run. `[:epix, :lua, *]` comes from the sandbox, which serves runs of any
  session, so it carries no run metadata.

  Metadata holds ids, names, counts and outcomes only: never prompts, Lua
  source, arguments or results, which a handler shipping events elsewhere would
  otherwise leak.

  Attach handlers with `:telemetry.attach/4` or `:telemetry.attach_many/4`;
  `events/0` lists every event name for the latter.
  """

  @spans [[:epix, :run], [:epix, :model], [:epix, :tool], [:epix, :lua]]
  @events [[:epix, :retry], [:epix, :compaction]]

  @doc "Every event name epix emits, the span phases included."
  @spec events() :: [[atom()]]
  def events() do
    for(span <- @spans, phase <- [:start, :stop, :exception], do: span ++ [phase]) ++ @events
  end

  @doc false
  # A span whose function returns `{result, extra_measurements, stop_metadata}`.
  @spec span([atom()], map(), (-> {term(), map(), map()})) :: term()
  def span(name, metadata, fun) do
    :telemetry.span(name, metadata, fn ->
      {result, measurements, stop} = fun.()
      {result, measurements, Map.merge(metadata, stop)}
    end)
  end

  @doc false
  @spec event([atom()], map(), map()) :: :ok
  def event(name, measurements, metadata), do: :telemetry.execute(name, measurements, metadata)
end
