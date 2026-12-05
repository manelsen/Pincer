defmodule Pincer.Channels.Telegram.Transport do
  @moduledoc """
  Outbound Telegram Bot API delivery transport.

  Handles sending messages (with semantic chunking and HTML-to-plain fallback),
  editing messages (with length truncation and parse-error fallback), and
  sending local documents.

  With `rich: true` the text goes first as a Telegram rich message
  (`sendRichMessage`, Bot API 10.1) carrying the raw Markdown. When Telegram
  refuses it (`Pincer.Channels.Telegram.RichMessage.fallback?/1`), the same
  text goes through the HTML path, which keeps its own plain-text fallback.
  """

  require Logger

  alias Pincer.Channels.Shared.Chunking
  alias Pincer.Channels.Telegram.Error
  alias Pincer.Channels.Telegram.Formatter
  alias Pincer.Channels.Telegram.RichMessage

  # Telegram's text limit is 4096; the HTML path chunks (send) and truncates
  # (edit) below it. A rich message goes only when it fits here, so a refused
  # one always fits the HTML fallback in one piece.
  @max_message_chars 4000
  @chunk_delay_ms 100
  @too_long_descriptions ["Bad Request: message is too long", "Bad Request: text is too long"]
  @not_modified "Bad Request: message is not modified"

  @doc """
  Returns the configured Telegram API client module.
  """
  @spec api_client() :: module()
  def api_client do
    Application.get_env(:pincer, :telegram_api, Pincer.Channels.Telegram.API.Adapter)
  end

  @doc """
  Sends a text message to a Telegram chat.

  Formats Markdown/HTML unless `skip_formatting: true` is passed in `opts`.
  Automatically splits oversized messages using `Pincer.Channels.Shared.Chunking`
  and falls back to plain text if Telegram rejects HTML entities.

  With `rich: true` (and no `skip_formatting`), the text goes first as a rich
  message; see the module documentation.
  """
  @spec send_message(String.t() | integer(), String.t(), keyword()) ::
          {:ok, integer() | any()} | {:error, any()}
  def send_message(chat_id, text, opts \\ []) do
    {rich?, opts} = Keyword.pop(opts, :rich, false)

    cond do
      Keyword.get(opts, :skip_formatting, false) ->
        do_send_message(chat_id, text, Keyword.delete(opts, :parse_mode))

      rich? ->
        send_rich(chat_id, text, opts)

      true ->
        send_html(chat_id, text, opts)
    end
  end

  @doc """
  Updates an existing Telegram message.

  With `rich: true` (and no `skip_formatting`), the edit goes first as a rich
  message; see the module documentation.
  """
  @spec update_message(String.t() | integer(), integer(), String.t(), keyword()) ::
          :ok | {:error, any()}
  def update_message(chat_id, message_id, text, opts \\ []) do
    {rich?, opts} = Keyword.pop(opts, :rich, false)

    cond do
      Keyword.get(opts, :skip_formatting, false) ->
        edit_plain(chat_id, message_id, text, Keyword.delete(opts, :parse_mode))

      rich? ->
        edit_rich(chat_id, message_id, text, opts)

      true ->
        edit_html(chat_id, message_id, Formatter.prepare_html(text, opts))
    end
  end

  @doc """
  Sends a local file as a document to a Telegram chat.
  """
  @spec send_document(String.t() | integer(), String.t(), keyword()) :: :ok | {:error, any()}
  def send_document(chat_id, file_path, opts \\ []) do
    caption_opts =
      case Keyword.get(opts, :caption) do
        caption when is_binary(caption) and caption != "" -> [caption: caption]
        _ -> []
      end

    case api_client().send_document(chat_id, file_path, caption_opts) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp send_html(chat_id, text, opts) do
    html_text = Formatter.prepare_html(text, opts)
    do_send_message(chat_id, html_text, Keyword.put(opts, :parse_mode, "HTML"))
  end

  defp send_rich(chat_id, text, opts) do
    markdown = Formatter.prepare_markdown(text, opts)

    if String.length(markdown) > @max_message_chars do
      send_html(chat_id, text, opts)
    else
      case api_client().send_rich_message(chat_id, markdown, rich_opts(opts)) do
        {:ok, %{message_id: mid}} ->
          {:ok, mid}

        {:ok, result} ->
          {:ok, result}

        {:error, reason} ->
          if RichMessage.fallback?(reason) do
            Logger.warning(
              "Telegram refused the rich message. Falling back to HTML. Error: #{describe(reason)}"
            )

            send_html(chat_id, text, opts)
          else
            Logger.error("Telegram terminal failure sending rich message: #{describe(reason)}")
            {:error, error_reason(reason)}
          end
      end
    end
  end

  defp edit_rich(chat_id, message_id, text, opts) do
    markdown = Formatter.prepare_markdown(text, opts)

    if String.length(markdown) > @max_message_chars do
      edit_html(chat_id, message_id, Formatter.prepare_html(text, opts))
    else
      case api_client().edit_message_rich(chat_id, message_id, markdown, rich_opts(opts)) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          cond do
            RichMessage.not_modified?(reason) ->
              :ok

            RichMessage.fallback?(reason) ->
              edit_rich_fallback(chat_id, message_id, text, opts, reason)

            true ->
              {:error, error_reason(reason)}
          end
      end
    end
  end

  defp edit_rich_fallback(chat_id, message_id, text, opts, reason) do
    Logger.warning(
      "Telegram refused the rich edit. Falling back to HTML. Error: #{describe(reason)}"
    )

    edit_html(chat_id, message_id, Formatter.prepare_html(text, opts))
  end

  defp rich_opts(opts),
    do: Keyword.drop(opts, [:parse_mode, :skip_formatting, :skip_reasoning_strip])

  # Telegram's refusals become their description; anything else (a network or
  # client error) goes back as it is.
  defp error_reason(%Error{code: code, description: desc}) when is_integer(code), do: desc
  defp error_reason(reason), do: reason

  defp describe(%Error{description: desc}), do: desc
  defp describe(reason), do: inspect(reason)

  defp do_send_message(chat_id, text, opts) do
    case api_client().send_message(chat_id, text, opts) do
      {:ok, %{message_id: mid}} ->
        {:ok, mid}

      {:error, %Error{code: code, description: desc}}
      when is_integer(code) and desc in @too_long_descriptions ->
        send_chunked(chat_id, text, opts)

      {:error, %Error{code: code, description: desc}} when is_integer(code) ->
        handle_send_error(chat_id, text, opts, desc)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp send_chunked(chat_id, text, opts) do
    Logger.warning("Telegram message too long. Splitting into semantic chunks...")

    case Chunking.split(text, @max_message_chars, strategy: :lines) do
      [] ->
        {:error, :empty_message}

      [first | rest] ->
        case do_send_message(chat_id, first, opts) do
          {:ok, mid} ->
            Enum.each(rest, fn chunk ->
              Process.sleep(@chunk_delay_ms)
              do_send_message(chat_id, chunk, opts)
            end)

            {:ok, mid}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp handle_send_error(chat_id, text, opts, desc) do
    if Keyword.has_key?(opts, :parse_mode) and Formatter.parse_error?(desc) do
      Logger.warning("Telegram HTML parsing failed. Falling back to plain text. Error: #{desc}")
      plain_text = Formatter.html_to_plain_text(text)
      do_send_message(chat_id, plain_text, Keyword.delete(opts, :parse_mode))
    else
      Logger.error("Telegram terminal failure sending message: #{desc}")
      {:error, desc}
    end
  end

  defp edit_plain(chat_id, message_id, text, opts) do
    case api_client().edit_message_text(chat_id, message_id, text, opts) do
      {:ok, _} -> :ok
      {:error, %Error{description: @not_modified}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp edit_html(chat_id, message_id, html_text) do
    case api_client().edit_message_text(chat_id, message_id, html_text, parse_mode: "HTML") do
      {:ok, _} ->
        :ok

      {:error, %Error{description: @not_modified}} ->
        :ok

      {:error, %Error{code: code, description: desc}}
      when is_integer(code) and desc in @too_long_descriptions ->
        edit_html_retry_truncated(chat_id, message_id, Formatter.truncate_html(html_text))

      {:error, %Error{code: code, description: desc}} when is_integer(code) ->
        handle_edit_error(chat_id, message_id, html_text, desc)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp edit_html_retry_truncated(chat_id, message_id, truncated) do
    case api_client().edit_message_text(chat_id, message_id, truncated, parse_mode: "HTML") do
      {:ok, _} -> :ok
      {:error, %Error{description: @not_modified}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp handle_edit_error(chat_id, message_id, html_text, desc) do
    if Formatter.parse_error?(desc) do
      Logger.warning(
        "Telegram HTML update failed. Falling back to plain text update. Error: #{desc}"
      )

      plain_text = Formatter.html_to_plain_text(html_text)
      edit_plain(chat_id, message_id, plain_text, [])
    else
      {:error, desc}
    end
  end
end
