defmodule PincerPorts.Structs.Usage do
  @moduledoc """
  Normalized token usage accounting struct across LLM providers, Executor,
  session preferences, and channel adapters.
  """

  defstruct prompt_tokens: 0,
            completion_tokens: 0,
            total_tokens: 0,
            cache_read_tokens: 0,
            cache_creation_tokens: 0

  @type t :: %__MODULE__{
          prompt_tokens: non_neg_integer(),
          completion_tokens: non_neg_integer(),
          total_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_creation_tokens: non_neg_integer()
        }

  @doc """
  Builds a `%Usage{}` struct from a map, keyword list, existing struct, or `nil`.
  """
  @spec new(t() | map() | keyword() | nil) :: t()
  def new(attrs \\ %{})
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> normalize()
  def new(attrs), do: normalize(attrs)

  @doc """
  Normalizes raw provider/persisted usage payloads into `%Usage{}`.
  Returns a zeroed `%Usage{}` for `nil` or non-map inputs.
  """
  @spec normalize(term()) :: t()
  def normalize(%__MODULE__{} = usage) do
    prompt = non_neg_int(usage.prompt_tokens)
    completion = non_neg_int(usage.completion_tokens)
    cache_read = non_neg_int(usage.cache_read_tokens)
    cache_creation = non_neg_int(usage.cache_creation_tokens)
    raw_total = non_neg_int(usage.total_tokens)
    total = if raw_total > 0, do: max(raw_total, prompt + completion), else: prompt + completion

    %__MODULE__{
      prompt_tokens: prompt,
      completion_tokens: completion,
      total_tokens: total,
      cache_read_tokens: cache_read,
      cache_creation_tokens: cache_creation
    }
  end

  def normalize(raw) when is_map(raw) do
    raw_prompt =
      raw
      |> read_any([:prompt_tokens, "prompt_tokens", :input_tokens, "input_tokens"])
      |> non_neg_int()

    completion =
      raw
      |> read_any([:completion_tokens, "completion_tokens", :output_tokens, "output_tokens"])
      |> non_neg_int()

    cache_read = extract_cache_read(raw)
    cache_creation = extract_cache_creation(raw)

    prompt =
      if anthropic_style?(raw) do
        raw_prompt + cache_read + cache_creation
      else
        max(raw_prompt, cache_read)
      end

    raw_total =
      raw
      |> read_any([:total_tokens, "total_tokens"])
      |> non_neg_int()

    total = if raw_total > 0, do: max(raw_total, prompt + completion), else: prompt + completion

    %__MODULE__{
      prompt_tokens: prompt,
      completion_tokens: completion,
      total_tokens: total,
      cache_read_tokens: cache_read,
      cache_creation_tokens: cache_creation
    }
  end

  def normalize(_other), do: %__MODULE__{}

  @doc """
  Normalizes raw usage into `%Usage{}`, preserving `nil` when no accounting was supplied.
  """
  @spec normalize_optional(term()) :: t() | nil
  def normalize_optional(nil), do: nil
  def normalize_optional(raw), do: normalize(raw)

  @doc """
  Sums two `%Usage{}` structs.
  """
  @spec add(t(), t()) :: t()
  def add(%__MODULE__{} = a, %__MODULE__{} = b) do
    prompt = a.prompt_tokens + b.prompt_tokens
    completion = a.completion_tokens + b.completion_tokens
    total = max(prompt + completion, a.total_tokens + b.total_tokens)
    cache_read = a.cache_read_tokens + b.cache_read_tokens
    cache_creation = a.cache_creation_tokens + b.cache_creation_tokens

    %__MODULE__{
      prompt_tokens: prompt,
      completion_tokens: completion,
      total_tokens: total,
      cache_read_tokens: cache_read,
      cache_creation_tokens: cache_creation
    }
  end

  @doc """
  Converts `%Usage{}` to a canonical string-keyed map for JSON serialization.
  """
  @spec to_map(t()) :: %{String.t() => non_neg_integer()}
  def to_map(%__MODULE__{} = usage) do
    %{
      "prompt_tokens" => usage.prompt_tokens,
      "completion_tokens" => usage.completion_tokens,
      "total_tokens" => usage.total_tokens,
      "cache_read_tokens" => usage.cache_read_tokens,
      "cache_creation_tokens" => usage.cache_creation_tokens
    }
  end

  @doc """
  Returns the prefix cache hit ratio in `[0.0, 1.0]` for `usage`.
  """
  @spec cache_hit_ratio(t()) :: float()
  def cache_hit_ratio(%__MODULE__{prompt_tokens: prompt, cache_read_tokens: cached})
      when is_integer(prompt) and prompt > 0 and is_integer(cached) and cached > 0 do
    min(1.0, cached / prompt)
  end

  def cache_hit_ratio(%__MODULE__{}), do: 0.0

  @doc """
  Returns the rounded prefix cache hit percentage (`0..100`) for `usage`.
  """
  @spec cache_hit_percent(t()) :: non_neg_integer()
  def cache_hit_percent(%__MODULE__{} = usage) do
    usage
    |> cache_hit_ratio()
    |> Kernel.*(100)
    |> round()
  end

  defp anthropic_style?(raw) do
    has_any_key?(raw, [:input_tokens, "input_tokens"]) and
      not has_any_key?(raw, [:prompt_tokens, "prompt_tokens"])
  end

  defp has_any_key?(map, keys), do: Enum.any?(keys, &Map.has_key?(map, &1))

  defp extract_cache_read(raw) do
    direct =
      read_any(raw, [
        :cache_read_tokens,
        "cache_read_tokens",
        :cache_read_input_tokens,
        "cache_read_input_tokens",
        :cached_tokens,
        "cached_tokens",
        :prompt_cache_hit_tokens,
        "prompt_cache_hit_tokens",
        :cached_content_token_count,
        "cached_content_token_count"
      ])

    nested =
      if is_nil(direct) do
        details =
          read_any(raw, [
            :prompt_tokens_details,
            "prompt_tokens_details",
            :input_tokens_details,
            "input_tokens_details"
          ])

        if is_map(details) do
          read_any(details, [:cached_tokens, "cached_tokens"])
        end
      else
        direct
      end

    non_neg_int(nested)
  end

  defp extract_cache_creation(raw) do
    raw
    |> read_any([
      :cache_creation_tokens,
      "cache_creation_tokens",
      :cache_creation_input_tokens,
      "cache_creation_input_tokens"
    ])
    |> non_neg_int()
  end

  defp read_any(_map, []), do: nil

  defp read_any(map, [key | rest]) do
    case Map.get(map, key) do
      nil -> read_any(map, rest)
      val -> val
    end
  end

  defp non_neg_int(val) when is_integer(val), do: max(val, 0)
  defp non_neg_int(val) when is_float(val), do: max(trunc(val), 0)

  defp non_neg_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {int, ""} -> max(int, 0)
      _ -> 0
    end
  end

  defp non_neg_int(_), do: 0
end
