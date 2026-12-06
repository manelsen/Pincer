defmodule Pincer.LLM.Providers.OpenRouter do
  @moduledoc """
  Adapter for OpenRouter API.

  Particularities:
  - Strongly compatible with OpenAI (`https://openrouter.ai/api/v1/chat/completions`).
  - Requires `HTTP-Referer` and `X-Title` headers for application ranking.
  """
  use Pincer.LLM.Providers.OpenAICompat,
    base_url: "https://openrouter.ai/api/v1/chat/completions",
    embedding: true

  @default_prompt_cache_models ["anthropic/"]

  @impl true
  def chat_completion(messages, model, config, tools) do
    config = normalize_config(config)
    messages = apply_prompt_cache_breakpoints(messages, model, config)
    Pincer.LLM.Providers.OpenAICompat.chat_completion(messages, model, config, tools)
  end

  @impl true
  def stream_completion(messages, model, config, tools) do
    config = normalize_config(config)
    messages = apply_prompt_cache_breakpoints(messages, model, config)
    Pincer.LLM.Providers.OpenAICompat.stream_completion(messages, model, config, tools)
  end

  @doc false
  @spec apply_prompt_cache_breakpoints([map()], String.t(), map()) :: [map()]
  def apply_prompt_cache_breakpoints(messages, model, config)
      when is_list(messages) and is_binary(model) and is_map(config) do
    if prompt_caching_enabled?(config) and model_allowlisted?(model, config) do
      messages
      |> mark_system_breakpoint()
      |> mark_rolling_history_breakpoint()
    else
      messages
    end
  end

  def apply_prompt_cache_breakpoints(messages, _model, _config), do: messages

  defp prompt_caching_enabled?(config) do
    Map.get(config, :prompt_caching, Map.get(config, "prompt_caching", true)) != false
  end

  defp model_allowlisted?(model, config) do
    prefixes =
      Map.get(
        config,
        :prompt_cache_models,
        Map.get(config, "prompt_cache_models", @default_prompt_cache_models)
      )

    is_list(prefixes) and
      Enum.any?(prefixes, fn prefix ->
        is_binary(prefix) and String.starts_with?(model, prefix)
      end)
  end

  defp mark_system_breakpoint([%{"role" => "system"} = sys | rest]) do
    if markable_content?(sys["content"]) do
      [attach_cache_control(sys) | rest]
    else
      [sys | rest]
    end
  end

  defp mark_system_breakpoint(messages), do: messages

  defp mark_rolling_history_breakpoint(messages) do
    {system_prefix, chat_messages} =
      case messages do
        [%{"role" => "system"} = sys | rest] -> {[sys], rest}
        other -> {[], other}
      end

    if length(chat_messages) < 2 do
      messages
    else
      last_idx = length(chat_messages) - 1

      target_idx =
        chat_messages
        |> Enum.with_index()
        |> Enum.take(last_idx)
        |> Enum.reverse()
        |> Enum.find_value(fn {msg, idx} ->
          if markable_content?(msg["content"]), do: idx, else: nil
        end)

      updated_chat =
        case target_idx do
          nil -> chat_messages
          idx -> List.update_at(chat_messages, idx, &attach_cache_control/1)
        end

      system_prefix ++ updated_chat
    end
  end

  defp markable_content?(content) when is_binary(content), do: content != ""
  defp markable_content?(content) when is_list(content), do: content != []
  defp markable_content?(_), do: false

  defp attach_cache_control(%{"content" => content} = msg) when is_binary(content) do
    Map.put(msg, "content", [
      %{"type" => "text", "text" => content, "cache_control" => %{"type" => "ephemeral"}}
    ])
  end

  defp attach_cache_control(%{"content" => blocks} = msg)
       when is_list(blocks) and blocks != [] do
    updated =
      List.update_at(blocks, -1, fn
        block when is_map(block) -> Map.put(block, "cache_control", %{"type" => "ephemeral"})
        other -> other
      end)

    Map.put(msg, "content", updated)
  end

  defp attach_cache_control(msg), do: msg

  @impl true
  def list_models(config) do
    # OpenRouter has a public metadata API for models
    url = "https://openrouter.ai/api/v1/models"
    headers = [{"HTTP-Referer", "https://github.com/Pincer/pincer"}, {"X-Title", "Pincer"}]

    case Req.get(url, headers: headers, receive_timeout: 10_000) do
      {:ok, %{status: 200, body: %{"data" => data}}} when is_list(data) ->
        # Detect free models by checking pricing
        models =
          data
          |> Enum.map(fn m ->
            id = m["id"]
            pricing = m["pricing"] || %{}
            is_free = pricing["prompt"] == "0" and pricing["completion"] == "0"
            {id, is_free}
          end)
          # Free first
          |> Enum.sort_by(fn {_, free} -> not free end)
          |> Enum.map(fn {id, free} ->
            if free, do: "#{id} (FREE)", else: id
          end)

        {:ok, models}

      _ ->
        # Fallback to generic if metadata fails
        Pincer.LLM.Providers.OpenAICompat.list_models(normalize_config(config))
    end
  end

  @doc false
  def normalize_config(config) do
    config = super(config)

    # Inject application headers required by OpenRouter
    existing_headers = config[:headers] || []

    openrouter_headers = [
      {"HTTP-Referer", "https://github.com/Pincer/pincer"},
      {"X-Title", "Pincer"}
    ]

    Map.put(config, :headers, existing_headers ++ openrouter_headers)
  end
end
