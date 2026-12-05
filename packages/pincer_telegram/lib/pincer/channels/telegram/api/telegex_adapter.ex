defmodule Pincer.Channels.Telegram.API.TelegexAdapter do
  @moduledoc """
  The previous Telegram Bot API implementation, on Telegex, kept as the rollback
  switch until epic E4 of `plans/PRD-exgram.md` removes it:

      config :pincer, :telegram_api, Pincer.Channels.Telegram.API.TelegexAdapter

  Telegex reads the token from its own app env, which
  `Pincer.Channels.Telegram.API.put_token/1` fills.
  """
  @behaviour Pincer.Channels.Telegram.API

  alias Pincer.Channels.Telegram.API
  alias Pincer.Channels.Telegram.Error
  alias Pincer.Channels.Telegram.RichMessage

  @impl true
  def delete_webhook(), do: pincer(Telegex.delete_webhook())

  @impl true
  def get_updates(opts), do: pincer(Telegex.get_updates(opts))

  @impl true
  def get_file(file_id), do: pincer(Telegex.get_file(file_id))

  @impl true
  def send_message(chat_id, text, opts), do: pincer(Telegex.send_message(chat_id, text, opts))

  @impl true
  def send_document(chat_id, document, opts),
    do: pincer(Telegex.send_document(chat_id, document, opts))

  @impl true
  def edit_message_text(chat_id, message_id, text, opts) do
    text
    |> Telegex.edit_message_text(Keyword.merge(opts, chat_id: chat_id, message_id: message_id))
    |> pincer()
  end

  # Telegex 1.8 predates Bot API 10.1, so rich messages go through its
  # generic caller, which keeps its HTTP client and error structs.
  @impl true
  def send_rich_message(chat_id, markdown, opts) do
    "sendRichMessage"
    |> Telegex.Caller.call(RichMessage.send_params(chat_id, markdown, opts))
    |> pincer()
  end

  @impl true
  def edit_message_rich(chat_id, message_id, markdown, opts) do
    "editMessageText"
    |> Telegex.Caller.call(RichMessage.edit_params(chat_id, message_id, markdown, opts))
    |> pincer()
  end

  @impl true
  def set_my_commands(commands, opts \\ []),
    do: pincer(Telegex.set_my_commands(commands, opts))

  @impl true
  def send_chat_action(chat_id, action),
    do: pincer(Telegex.send_chat_action(chat_id, action))

  # D3: no Telegex struct leaves the adapter, neither an error nor a model. Telegex 1.8
  # does not parse the response parameters, so a 429's retry_after comes from its
  # description.
  defp pincer({:error, %Telegex.Error{error_code: code, description: description}}),
    do: {:error, Error.api(code, description)}

  defp pincer({:error, %Telegex.RequestError{reason: reason}}),
    do: {:error, Error.network(reason_text(reason))}

  defp pincer({:ok, result}), do: {:ok, API.plain(result)}
  defp pincer(result), do: result

  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_text(reason), do: inspect(reason)
end
