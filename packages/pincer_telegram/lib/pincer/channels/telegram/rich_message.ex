defmodule Pincer.Channels.Telegram.RichMessage do
  @moduledoc """
  Telegram Rich Messages (Bot API 10.1) helpers.

  An agent reply goes to Telegram as `sendRichMessage` (or `editMessageText`
  with `rich_message`), carrying the agent's Markdown in
  `rich_message.markdown`. Telegram renders it: headings, lists, tables,
  code, strike-through.

  This module builds the Bot API parameters and decides when a failed rich
  message may go again through the HTML path (`fallback?/1`) or already
  shows the reply (`not_modified?/1`).
  """

  @send_passthrough [
    :message_thread_id,
    :disable_notification,
    :protect_content,
    :reply_markup,
    :reply_parameters,
    :business_connection_id
  ]

  @edit_passthrough [:reply_markup, :business_connection_id]

  @doc """
  Whether a failed rich message should go again through the HTML path.

  Only when Telegram answered and refused the request itself: a 400, or a 404
  from a Bot API server that predates rich messages. A 400 "message is not
  modified" is not retried, or the HTML edit would strip the formatting.
  Timeouts and network errors are not retried (the message may already have
  arrived, and resending would duplicate it), nor are 401, 403 or 429.
  """
  @spec fallback?(term()) :: boolean()
  def fallback?(%Telegex.Error{error_code: 400} = error), do: not not_modified?(error)
  def fallback?(%Telegex.Error{error_code: 404}), do: true
  def fallback?(_error), do: false

  @doc """
  Whether Telegram refused an edit because it changes nothing (a 400
  "message is not modified"). Such an edit already shows the reply, so it
  counts as delivered.
  """
  @spec not_modified?(term()) :: boolean()
  def not_modified?(%Telegex.Error{error_code: 400, description: description})
      when is_binary(description),
      do: String.contains?(description, "message is not modified")

  def not_modified?(_error), do: false

  @doc """
  Builds the `sendRichMessage` parameters.

  `reply_to_message_id` becomes `reply_parameters: %{message_id: id}`, since
  the method has no `reply_to_message_id`. Formatting options such as
  `parse_mode` are dropped.
  """
  @spec send_params(integer() | String.t(), String.t(), keyword()) :: keyword()
  def send_params(chat_id, markdown, opts) when is_binary(markdown) and is_list(opts) do
    reply =
      case Keyword.get(opts, :reply_to_message_id) do
        id when is_integer(id) -> [reply_parameters: %{message_id: id}]
        _ -> []
      end

    [chat_id: chat_id, rich_message: rich_message(markdown)] ++
      Keyword.take(opts, @send_passthrough) ++ reply
  end

  @doc """
  Builds the `editMessageText` parameters for a rich edit (no `text`).
  """
  @spec edit_params(integer() | String.t(), integer(), String.t(), keyword()) :: keyword()
  def edit_params(chat_id, message_id, markdown, opts)
      when is_binary(markdown) and is_list(opts) do
    [chat_id: chat_id, message_id: message_id, rich_message: rich_message(markdown)] ++
      Keyword.take(opts, @edit_passthrough)
  end

  defp rich_message(markdown), do: %{markdown: markdown}
end
