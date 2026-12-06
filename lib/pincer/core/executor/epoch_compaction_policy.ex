defmodule Pincer.Core.Executor.EpochCompactionPolicy do
  @moduledoc """
  Cache-friendly epoch compaction policy for conversation history.

  Instead of mutating or sliding the history on every turn (which invalidates
  provider KV prefix caches), history grows strictly append-only until it
  crosses the `high` watermark, at which point a single epoch compaction
  reduces it to the `low` watermark.
  """

  @default_context_window 128_000
  @default_max_epoch_tokens 64_000
  @default_high_watermark_ratio 0.65
  @default_low_watermark_ratio 0.30
  @min_high_watermark 1_000
  @min_low_watermark 500

  @type watermarks :: %{high: pos_integer(), low: pos_integer()}

  @doc """
  Resolves the effective `context_window` (in tokens) from a provider config map.

  Accepts either atom `:context_window` or string `"context_window"`. Falls back
  to `#{@default_context_window}` when missing or invalid.
  """
  @spec resolve_context_window(map() | nil) :: pos_integer()
  def resolve_context_window(provider_config) when is_map(provider_config) do
    case Map.get(provider_config, :context_window) || Map.get(provider_config, "context_window") do
      window when is_integer(window) and window > 0 -> window
      _ -> @default_context_window
    end
  end

  def resolve_context_window(_), do: @default_context_window

  @doc """
  Returns the effective epoch compaction configuration, merging application env
  `:prompt_cache_epoch` defaults with per-call `opts`.
  """
  @spec config(keyword()) :: %{
          max_epoch_tokens: pos_integer(),
          high_watermark_ratio: float(),
          low_watermark_ratio: float()
        }
  def config(opts \\ []) do
    env = Application.get_env(:pincer, :prompt_cache_epoch, [])

    %{
      max_epoch_tokens:
        Keyword.get(opts, :max_epoch_tokens) ||
          Keyword.get(env, :max_epoch_tokens, @default_max_epoch_tokens),
      high_watermark_ratio:
        Keyword.get(opts, :high_watermark_ratio) ||
          Keyword.get(env, :high_watermark_ratio, @default_high_watermark_ratio),
      low_watermark_ratio:
        Keyword.get(opts, :low_watermark_ratio) ||
          Keyword.get(env, :low_watermark_ratio, @default_low_watermark_ratio)
    }
  end

  @doc """
  Computes `{high, low}` token watermarks for a given `context_window`.

  - `high` is `min(trunc(context_window * high_watermark_ratio), max_epoch_tokens)`,
    scaled by `:safe_limit_scale` (default `1.0`) with a floor of `#{@min_high_watermark}`.
  - `low` is proportional to `high` (`low_watermark_ratio / high_watermark_ratio`),
    with a floor of `#{@min_low_watermark}`.
  """
  @spec watermarks(pos_integer(), keyword()) :: watermarks()
  def watermarks(context_window, opts \\ [])
      when is_integer(context_window) and context_window > 0 do
    cfg = config(opts)
    scale = Keyword.get(opts, :safe_limit_scale, 1.0)

    raw_high = trunc(context_window * cfg.high_watermark_ratio)
    capped_high = min(raw_high, cfg.max_epoch_tokens)
    high = max(trunc(capped_high * scale), @min_high_watermark)

    ratio = cfg.low_watermark_ratio / cfg.high_watermark_ratio
    low = max(trunc(high * ratio), @min_low_watermark)

    %{high: high, low: low}
  end
end
