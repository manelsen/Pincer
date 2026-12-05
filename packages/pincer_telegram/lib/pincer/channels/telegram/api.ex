defmodule Pincer.Channels.Telegram.API do
  @moduledoc """
  The Telegram Bot API, as the channel uses it.

  `Pincer.Channels.Telegram.API.Adapter` implements it on ExGram. The previous
  implementation, on Telegex, stays as `Pincer.Channels.Telegram.API.TelegexAdapter`
  until epic E4 of `plans/PRD-exgram.md`, so rolling back is a config change:

      config :pincer, :telegram_api, Pincer.Channels.Telegram.API.TelegexAdapter

  The bot token is Pincer config (`put_token/1`), and the ExGram adapter passes it on
  each call (D4). A failed call returns `{:error, %Pincer.Channels.Telegram.Error{}}`,
  never a library struct (D3).

  A successful call returns what Telegram sent as plain maps with atom keys, in Bot
  API shape, without the fields Telegram left out (`plain/1`): updates, messages and
  files reach the channel as maps, never as a library's model structs (D3, E2-02).
  """
  @callback delete_webhook() :: {:ok, boolean()} | {:error, any()}
  @callback get_updates(opts :: keyword()) :: {:ok, [map()]} | {:error, any()}
  @callback get_file(file_id :: String.t()) :: {:ok, map()} | {:error, any()}
  @callback send_message(chat_id :: integer() | String.t(), text :: String.t(), opts :: keyword()) ::
              {:ok, any()} | {:error, any()}
  @callback send_document(
              chat_id :: integer() | String.t(),
              document :: String.t(),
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
  @callback send_chat_action(chat_id :: integer() | String.t(), action :: String.t()) ::
              {:ok, boolean()} | {:error, any()}

  @doc """
  Turns a client library's result into plain Bot API maps: every struct becomes a
  map without its `nil` fields (the fields Telegram did not send), at any depth.
  Anything else is returned as is.
  """
  @spec plain(term()) :: term()
  def plain(%_{} = struct), do: struct |> Map.from_struct() |> plain()

  def plain(%{} = map) do
    for {key, value} <- map, not is_nil(value), into: %{}, do: {key, plain(value)}
  end

  def plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  def plain(value), do: value

  @doc """
  Stores the bot token in Pincer config, where the adapters read it.

  Media download reads it from here too (D4). Until E4 removes the Telegex adapter,
  the token is also put in Telegex's app env, which only that rollback adapter reads.
  """
  @spec put_token(String.t()) :: :ok
  def put_token(token) when is_binary(token) do
    Application.put_env(:pincer, :telegram_token, token)
    Application.put_env(:telegex, :token, token)
  end

  @doc """
  The bot token from Pincer config, or `nil` when the channel has none.
  """
  @spec token() :: String.t() | nil
  def token do
    case Application.get_env(:pincer, :telegram_token) do
      token when is_binary(token) and token != "" -> token
      _ -> nil
    end
  end
end

defmodule Pincer.Channels.Telegram.API.Adapter do
  @moduledoc """
  The Telegram Bot API on ExGram, used as a client only (D1): Pincer keeps its own
  poller, offset and supervision.

  HTTP goes through `ExGram.Adapter.Req` (D2). Each call carries the token from
  Pincer config (D4); without one, nothing is sent.

  ## Timeouts (D6)

  No call waits without a bound:

    * connect: 10 s; checking a connection out of the pool: 5 s;
    * `getUpdates`: the long-poll `timeout` (seconds) plus 10 s, so the HTTP
      receive always outlasts Telegram's own wait (the poller asks for 5 s, so 15 s);
    * `sendDocument` (an upload): 120 s;
    * every other call: 30 s.

  Parameters are not type-checked by ExGram (`check_params: false`): the channel
  builds its own reply markups as maps, and Telegram validates the request.

  ## getUpdates is read raw (E2-04)

  ExGram decodes every answer into its models, and the decoding is strict: one update
  with a value its models do not know (a new reaction type, a field of an unexpected
  type) fails the whole batch. The poller would then stay on that offset and the bot
  would hear nothing until a library upgrade. So `get_updates/1` calls the HTTP
  adapter itself (`c:ExGram.Adapter.request/4`, the same adapter, token and timeouts)
  and returns the updates as Telegram sent them, JSON with atom keys. ExGram offers no
  call that skips its model decoding, and the channel reads plain maps anyway (D3).
  """
  @behaviour Pincer.Channels.Telegram.API

  alias Pincer.Channels.Telegram.API
  alias Pincer.Channels.Telegram.Error
  alias Pincer.Channels.Telegram.RichMessage

  @connect_timeout 10_000
  @pool_timeout 5_000
  @receive_timeout 30_000
  @upload_receive_timeout 120_000
  @long_poll_margin 10_000

  @impl true
  def delete_webhook do
    request(@receive_timeout, &ExGram.delete_webhook/1)
  end

  @impl true
  def get_updates(opts) do
    long_poll_ms = Keyword.get(opts, :timeout, 0) * 1_000
    params = for {key, value} <- opts, not is_nil(value), into: %{}, do: {key, value}

    raw_request("getUpdates", params, long_poll_ms + @long_poll_margin)
  end

  @impl true
  def get_file(file_id) do
    request(@receive_timeout, &ExGram.get_file(file_id, &1))
  end

  @impl true
  def send_message(chat_id, text, opts) do
    request(@receive_timeout, &ExGram.send_message(chat_id, text, reply_opts(opts) ++ &1))
  end

  @impl true
  def send_document(chat_id, document, opts) do
    document = if File.regular?(document), do: {:file, document}, else: document

    request(@upload_receive_timeout, &ExGram.send_document(chat_id, document, opts ++ &1))
  end

  @impl true
  def edit_message_text(chat_id, message_id, text, opts) do
    params = Keyword.merge(opts, chat_id: chat_id, message_id: message_id, text: text)

    request(@receive_timeout, &ExGram.edit_message_text(params ++ &1))
  end

  @impl true
  def send_rich_message(chat_id, markdown, opts) do
    params = RichMessage.send_params(chat_id, markdown, opts)
    {rich_message, params} = Keyword.pop!(params, :rich_message)
    params = Keyword.delete(params, :chat_id)

    request(@receive_timeout, &ExGram.send_rich_message(chat_id, rich_message, params ++ &1))
  end

  @impl true
  def edit_message_rich(chat_id, message_id, markdown, opts) do
    params = RichMessage.edit_params(chat_id, message_id, markdown, opts)

    request(@receive_timeout, &ExGram.edit_message_text(params ++ &1))
  end

  @impl true
  def set_my_commands(commands, opts \\ []) do
    request(@receive_timeout, &ExGram.set_my_commands(commands, opts ++ &1))
  end

  @impl true
  def send_chat_action(chat_id, action) do
    request(@receive_timeout, &ExGram.send_chat_action(chat_id, action, &1))
  end

  # Runs `call` with the options every ExGram call carries, or sends nothing when the
  # channel has no token (ExGram would otherwise fall back to its own app env).
  defp request(receive_timeout, call) do
    with_token(fn token ->
      call.(
        token: token,
        adapter: http_adapter(),
        check_params: false,
        adapter_opts: adapter_opts(receive_timeout)
      )
    end)
  end

  # A Bot API call through the HTTP adapter alone, without ExGram's model decoding:
  # the result is the decoded JSON (see "getUpdates is read raw").
  defp raw_request(method, params, receive_timeout) do
    with_token(fn token ->
      http_adapter().request(
        :post,
        "/bot#{token}/#{method}",
        params,
        adapter_opts(receive_timeout)
      )
    end)
  end

  defp with_token(call) do
    case API.token() do
      nil -> {:error, Error.client("no Telegram bot token configured")}
      token -> token |> call.() |> to_pincer_error()
    end
  end

  defp adapter_opts(receive_timeout) do
    [
      connect_timeout: @connect_timeout,
      pool_timeout: @pool_timeout,
      receive_timeout: receive_timeout
    ]
  end

  # D3: no ExGram struct leaves the adapter, neither an error nor a model.
  defp to_pincer_error({:error, %ExGram.Error{} = error}), do: {:error, pincer_error(error)}
  defp to_pincer_error({:ok, result}), do: {:ok, API.plain(result)}
  defp to_pincer_error(result), do: result

  # Telegram answered and refused the request.
  defp pincer_error(%ExGram.Error{code: code, message: message, metadata: metadata})
       when is_integer(code),
       do: Error.api(code, message, retry_after(metadata))

  # The request failed on the way or back (ExGram.Adapter.Req puts the exception, such
  # as a `Req.TransportError`, in `code`; or the answer was not a Bot API response).
  defp pincer_error(%ExGram.Error{code: exception}) when is_exception(exception),
    do: Error.network(Exception.message(exception))

  defp pincer_error(%ExGram.Error{code: code, message: message}) when not is_nil(code),
    do: Error.network(text(message))

  # ExGram refused it before sending.
  defp pincer_error(%ExGram.Error{message: message}), do: Error.client(text(message))

  defp retry_after(%{parameters: parameters}), do: retry_after(parameters)
  defp retry_after([parameters | _]), do: retry_after(parameters)
  defp retry_after(%{retry_after: seconds}) when is_integer(seconds), do: seconds
  defp retry_after(_), do: nil

  defp text(message) when is_binary(message), do: message
  defp text(message), do: inspect(message)

  defp http_adapter, do: Application.get_env(:pincer, :telegram_http_adapter, ExGram.Adapter.Req)

  # sendMessage has no `reply_to_message_id` since Bot API 7.0, and ExGram drops
  # unknown options, so a reply goes as `reply_parameters`.
  defp reply_opts(opts) do
    case Keyword.pop(opts, :reply_to_message_id) do
      {nil, opts} -> opts
      {message_id, opts} -> Keyword.put_new(opts, :reply_parameters, %{message_id: message_id})
    end
  end
end
