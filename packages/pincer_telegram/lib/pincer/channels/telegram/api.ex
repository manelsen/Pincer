defmodule Pincer.Channels.Telegram.API do
  @moduledoc """
  Behavior for Telegram API interactions via Telegex.
  """
  @callback delete_webhook() :: {:ok, boolean()} | {:error, any()}
  @callback get_updates(opts :: keyword()) :: {:ok, [map()]} | {:error, any()}
  @callback get_file(file_id :: String.t()) :: {:ok, map()} | {:error, any()}
  @callback send_message(chat_id :: integer() | String.t(), text :: String.t(), opts :: keyword()) ::
              {:ok, any()} | {:error, any()}
  @callback send_document(
              chat_id :: integer() | String.t(),
              document :: Telegex.Type.InputFile.t() | String.t(),
              opts :: keyword()
            ) :: {:ok, any()} | {:error, any()}
  @callback edit_message_text(
              chat_id :: integer() | String.t(),
              message_id :: integer(),
              text :: String.t(),
              opts :: keyword()
            ) :: {:ok, any()} | {:error, any()}
  @callback send_rich_message(
              chat_id :: integer() | String.t(),
              markdown :: String.t(),
              opts :: keyword()
            ) :: {:ok, any()} | {:error, any()}
  @callback edit_message_rich(
              chat_id :: integer() | String.t(),
              message_id :: integer(),
              markdown :: String.t(),
              opts :: keyword()
            ) :: {:ok, any()} | {:error, any()}
  @callback set_my_commands(commands :: [map()], opts :: keyword()) ::
              {:ok, boolean()} | {:error, any()}
end

defmodule Pincer.Channels.Telegram.API.Adapter do
  @moduledoc """
  Real implementation of Telegram API using Telegex.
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
