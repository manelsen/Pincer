defmodule Pincer.Core.Executor.EpochCompactionPolicy do
  @moduledoc """
  Cache-friendly epoch compaction policy for conversation history.

  Instead of mutating or sliding the history on every turn (which invalidates
  provider KV prefix caches), history grows strictly append-only until it
  crosses the `high` watermark, at which point a single epoch compaction
  reduces it to the `low` watermark.
  """

  alias Pincer.Core.Executor.Pruner
  alias Pincer.Utils.Tokenizer

  @default_context_window 128_000
  @default_max_epoch_tokens 64_000
  @default_high_watermark_ratio 0.65
  @default_low_watermark_ratio 0.30
  @min_high_watermark 1_000
  @min_low_watermark 500
  @turn_context_regex ~r/\A<turn_context>\n.*?\n<\/turn_context>\n\n/s

  @type watermarks :: %{high: pos_integer(), low: pos_integer()}
  @type outcome :: {:unchanged | :compacted, [map()]}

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

  @doc """
  Applies epoch compaction to `history`.

  - When `safe_limit_scale >= 1.0` and estimated tokens `<= high`, returns
    `{:unchanged, history}` without touching any message.
  - Otherwise, prunes old tool outputs via `Pruner.prune/2`, strips old
    `<turn_context>` blocks from non-tail user messages, and trims the oldest
    non-system messages until estimated tokens `<= low`, returning
    `{:compacted, compacted}`.
  """
  @spec apply([map()], keyword()) :: outcome()
  def apply(history, opts \\ [])
  def apply([], _opts), do: {:unchanged, []}

  def apply(history, opts) when is_list(history) do
    context_window = Keyword.get(opts, :context_window, @default_context_window)
    scale = Keyword.get(opts, :safe_limit_scale, 1.0)
    %{high: high, low: low} = watermarks(context_window, opts)

    total_tokens = estimate_history(history)
    force? = is_number(scale) and scale < 1.0

    if not force? and total_tokens <= high do
      {:unchanged, history}
    else
      target_low =
        if force? do
          min(low, max(trunc(total_tokens * scale), @min_low_watermark))
        else
          low
        end

      compacted = compact(history, target_low)
      {:compacted, compacted}
    end
  end

  defp compact(history, low_watermark) do
    {system_prefix, rest} = split_system(history)

    cleaned =
      rest
      |> Pruner.prune()
      |> strip_old_turn_contexts()

    system_tokens = estimate_history(system_prefix)
    rest_budget = max(low_watermark - system_tokens, 250)
    trimmed = take_tail_within_budget(cleaned, rest_budget)

    system_prefix ++ trimmed
  end

  defp split_system([%{"role" => "system"} = sys | rest]), do: {[sys], rest}
  defp split_system(history), do: {[], history}

  defp strip_old_turn_contexts(messages) do
    last_user_idx =
      messages
      |> Enum.with_index()
      |> Enum.reverse()
      |> Enum.find_value(fn {msg, idx} ->
        if is_map(msg) and msg["role"] == "user", do: idx, else: nil
      end)

    messages
    |> Enum.with_index()
    |> Enum.map(fn {msg, idx} ->
      if is_map(msg) and msg["role"] == "user" and idx != last_user_idx do
        strip_turn_context(msg)
      else
        msg
      end
    end)
  end

  defp strip_turn_context(%{"content" => content} = msg) when is_binary(content) do
    Map.put(msg, "content", Regex.replace(@turn_context_regex, content, ""))
  end

  defp strip_turn_context(msg), do: msg

  defp take_tail_within_budget(messages, budget) do
    {kept, _tokens} =
      messages
      |> Enum.reverse()
      |> Enum.reduce_while({[], 0}, fn msg, {acc, acc_tokens} ->
        new_total = acc_tokens + Tokenizer.estimate(msg)

        if new_total <= budget or acc == [] do
          {:cont, {[msg | acc], new_total}}
        else
          {:halt, {acc, acc_tokens}}
        end
      end)

    kept
  end

  defp estimate_history(messages) do
    Enum.reduce(messages, 0, fn msg, acc -> acc + Tokenizer.estimate(msg) end)
  end
end
