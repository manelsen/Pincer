defmodule Pincer.Channels.Telegram.API.TelegexAdapter do
  @moduledoc """
  The previous Telegram Bot API implementation, on Telegex, kept as the rollback
  switch until epic E4 of `plans/PRD-exgram.md` removes it:

      config :pincer, :telegram_api, Pincer.Channels.Telegram.API.TelegexAdapter

  Telegex reads the token from its own app env, which
  `Pincer.Channels.Telegram.API.put_token/1` fills.
  """
  @behaviour Pincer.Channels.Telegram.API

  alias Pincer.Channels.Telegram.RichMessage

  @impl true
  def delete_webhook(), do: Telegex.delete_webhook()

  @impl true
  def get_updates(opts), do: Telegex.get_updates(opts)

  @impl true
  def get_file(file_id), do: Telegex.get_file(file_id)

  @impl true
  def send_message(chat_id, text, opts), do: Telegex.send_message(chat_id, text, opts)

  @impl true
  def send_document(chat_id, document, opts),
    do: Telegex.send_document(chat_id, document, opts)

  @impl true
  def edit_message_text(chat_id, message_id, text, opts) do
    Telegex.edit_message_text(text, Keyword.merge(opts, chat_id: chat_id, message_id: message_id))
  end

  # Telegex 1.8 predates Bot API 10.1, so rich messages go through its
  # generic caller, which keeps its HTTP client and error structs.
  @impl true
  def send_rich_message(chat_id, markdown, opts) do
    Telegex.Caller.call("sendRichMessage", RichMessage.send_params(chat_id, markdown, opts))
  end

  @impl true
  def edit_message_rich(chat_id, message_id, markdown, opts) do
    Telegex.Caller.call(
      "editMessageText",
      RichMessage.edit_params(chat_id, message_id, markdown, opts)
    )
  end

  @impl true
  def set_my_commands(commands, opts \\ []), do: Telegex.set_my_commands(commands, opts)
end
