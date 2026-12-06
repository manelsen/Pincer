defmodule Pincer.LLM.Providers.Anthropic do
  @moduledoc """
  Adapter for Anthropic (Claude) API.

  Particularities:
  - Native Anthropic endpoint (`https://api.anthropic.com/v1/messages`).
  - System prompt is a top-level field, not inside `messages`.
  - Requires `x-api-key` and `anthropic-version`.
  - Messages must alternate strictly between `user` and `assistant`.
  """
  @behaviour PincerPorts.LLM.Provider

  require Logger
  alias PincerPorts.LLM.RawResponseLogger

  @timeout 300_000
  @default_models [
    "claude-sonnet-5-5",
    "claude-opus-5-5",
    "claude-fable-5-2",
    "claude-haiku-5-5"
  ]

  @impl true
  def chat_completion(messages, model, config, tools) do
    api_key = config[:api_key]
    base_url = config[:base_url] || "https://api.anthropic.com/v1/messages"
    version = config[:anthropic_version] || "2023-06-01"

    if api_key in [nil, ""] do
      Logger.warning("Incomplete provider configuration for Anthropic. Using MOCK mode.")

      {:ok,
       %{"role" => "assistant", "content" => "[MOCK] Hello! Configure your Anthropic API Key."},
       nil}
    else
      body = build_request_body(messages, model, tools, config)

      headers = [
        {"x-api-key", api_key},
        {"anthropic-version", version},
        {"content-type", "application/json"}
      ]

      case Req.post(base_url,
             json: body,
             headers: headers,
             receive_timeout: @timeout,
             retry: :safe_transient
           ) do
        {:ok, response} ->
          RawResponseLogger.log_response("anthropic", response.status, response.body)
          handle_response(response)

        {:error, reason} ->
          Logger.error("LLM request error in Anthropic adapter: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  @doc false
  @spec build_request_body([map()], String.t(), [map()], map()) :: map()
  def build_request_body(messages, model, tools, config) do
    prompt_caching? = prompt_caching_enabled?(config)

    # 1. Extract System prompt (Anthropic requires it at the root)
    {system_messages, chat_messages} =
      Enum.split_with(messages, fn %{"role" => r} -> r == "system" end)

    system_prompt = Enum.map_join(system_messages, "\n\n", & &1["content"])

    chat_messages =
      if prompt_caching?, do: mark_rolling_history_breakpoint(chat_messages), else: chat_messages

    # 2. Format Body
    body = %{
      model: model,
      messages: chat_messages
    }

    budget =
      case config[:thinking_level] do
        "low" -> 4_000
        "medium" -> 10_000
        "high" -> 20_000
        _ -> nil
      end

    body =
      if budget do
        Map.put(body, :thinking, %{type: "enabled", budget_tokens: budget})
      else
        body
      end

    max_tokens = max(config[:max_tokens] || 4096, (budget || 0) + 1)
    body = Map.put(body, :max_tokens, max_tokens)

    body =
      cond do
        system_prompt == "" ->
          body

        prompt_caching? ->
          Map.put(body, :system, [
            %{type: "text", text: system_prompt, cache_control: %{type: "ephemeral"}}
          ])

        true ->
          Map.put(body, :system, system_prompt)
      end

    # 3. Format Tools (mark last tool with cache_control when prompt caching is enabled)
    body =
      if Enum.empty?(tools) do
        body
      else
        anthropic_tools =
          Enum.map(tools, fn %{"function" => f} ->
            %{
              name: f["name"],
              description: f["description"] || "",
              input_schema: f["parameters"] || %{type: "object", properties: %{}}
            }
          end)

        anthropic_tools =
          if prompt_caching? do
            List.update_at(
              anthropic_tools,
              -1,
              &Map.put(&1, :cache_control, %{type: "ephemeral"})
            )
          else
            anthropic_tools
          end

        Map.put(body, :tools, anthropic_tools)
      end

    if is_map_key(config, :temperature),
      do: Map.put(body, :temperature, config[:temperature]),
      else: body
  end

  defp prompt_caching_enabled?(config) when is_map(config) do
    Map.get(config, :prompt_caching, Map.get(config, "prompt_caching", true)) != false
  end

  defp prompt_caching_enabled?(_), do: true

  defp mark_rolling_history_breakpoint(chat_messages) when length(chat_messages) < 2,
    do: chat_messages

  defp mark_rolling_history_breakpoint(chat_messages) do
    # Find the latest stable message before the current turn's tail message with non-empty content
    last_idx = length(chat_messages) - 1

    target_idx =
      chat_messages
      |> Enum.with_index()
      |> Enum.take(last_idx)
      |> Enum.reverse()
      |> Enum.find_value(fn {msg, idx} ->
        if markable_content?(msg["content"]), do: idx, else: nil
      end)

    case target_idx do
      nil ->
        chat_messages

      idx ->
        List.update_at(chat_messages, idx, &attach_cache_control/1)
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
  def stream_completion(messages, model, config, tools) do
    # Anthropic streaming is not wired yet in this adapter.
    # Fallback to single-shot completion and emit one stream chunk.
    case chat_completion(messages, model, config, tools) do
      {:ok, %{"content" => content}, usage} ->
        {:ok, [%{"choices" => [%{"delta" => %{"content" => content || ""}}]}], usage}

      {:ok, _other, usage} ->
        {:ok, [%{"choices" => [%{"delta" => %{"content" => ""}}]}], usage}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def list_models(config) do
    api_key = config[:api_key]
    version = config[:anthropic_version] || "2023-06-01"
    base_url = config[:base_url] || "https://api.anthropic.com/v1/messages"
    models_url = config[:models_url] || String.replace(base_url, ~r{/messages$}, "/models")

    if api_key in [nil, ""] do
      {:ok, @default_models}
    else
      case Req.get(models_url,
             headers: [{"x-api-key", api_key}, {"anthropic-version", version}],
             receive_timeout: 10_000
           ) do
        {:ok, %{status: 200, body: %{"data" => data}}} when is_list(data) ->
          models =
            data
            |> Enum.map(& &1["id"])
            |> Enum.filter(&(is_binary(&1) and &1 != ""))

          {:ok, if(models == [], do: @default_models, else: models)}

        _ ->
          {:ok, @default_models}
      end
    end
  end

  @impl true
  def transcribe_audio(_file_path, _model, _config), do: {:error, :not_implemented}
  @impl true
  def generate_embedding(_text, _model, _config), do: {:error, :not_implemented}

  defp handle_response(%Req.Response{status: 200, body: body}) do
    # Translate Anthropic response back to OpenAI Message format
    content_blocks = body["content"] || []

    text_content =
      content_blocks
      |> Enum.filter(&(&1["type"] == "text"))
      |> Enum.map(& &1["text"])
      |> Enum.join("")

    tool_uses =
      content_blocks
      |> Enum.filter(&(&1["type"] == "tool_use"))
      |> Enum.map(fn tu ->
        %{
          "id" => tu["id"],
          "type" => "function",
          "function" => %{
            "name" => tu["name"],
            "arguments" => Jason.encode!(tu["input"])
          }
        }
      end)

    message = %{"role" => "assistant", "content" => text_content}

    message =
      if Enum.empty?(tool_uses), do: message, else: Map.put(message, "tool_calls", tool_uses)

    usage = body["usage"]

    {:ok, message, usage}
  end

  defp handle_response(%Req.Response{status: status, body: body}) do
    error_msg = inspect(body)
    Logger.error("HTTP Error from Anthropic (#{status}): #{error_msg}")
    {:error, {:http_error, status, error_msg}}
  end
end
