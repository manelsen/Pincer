defmodule Telegex.Caller.Adapter.PincerRichMessageFake do
  @moduledoc false
  # Stands in for Telegex's HTTP caller: records the Bot API call, sends nothing.
  @behaviour Telegex.Caller

  @impl true
  def call(method, params, _opts) do
    send(Application.fetch_env!(:pincer, :rich_message_fake_owner), {:bot_api, method, params})
    Application.get_env(:pincer, :rich_message_fake_reply, {:ok, %{message_id: 77}})
  end
end

defmodule Pincer.Channels.Telegram.RichMessageTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  import Mox

  alias Pincer.Channels.Telegram.APIMock
  alias Pincer.Channels.Telegram.Error
  alias Pincer.Channels.Telegram.RichMessage
  alias Pincer.Channels.Telegram.Transport

  @markdown "Uma *ideia* e uma tabela:\n\n| a | b |\n|---|---|\n| 1 | 2 |"

  setup do
    previous_api = Application.fetch_env(:pincer, :telegram_api)
    Application.put_env(:pincer, :telegram_api, APIMock)

    on_exit(fn ->
      case previous_api do
        {:ok, adapter} -> Application.put_env(:pincer, :telegram_api, adapter)
        :error -> Application.delete_env(:pincer, :telegram_api)
      end
    end)

    verify_on_exit!()
    :ok
  end

  defp api_error(code, description),
    do: {:error, %Error{code: code, description: description}}

  describe "fallback?/1" do
    test "only a refusal of the request itself falls back to HTML" do
      assert RichMessage.fallback?(%Error{
               code: 400,
               description: "Bad Request: can't parse rich message"
             })

      # A Bot API server that predates rich messages does not know the method.
      assert RichMessage.fallback?(%Error{code: 404, description: "Not Found"})
    end

    test "an edit that changes nothing does not fall back, or the HTML edit strips formatting" do
      refute RichMessage.fallback?(%Error{
               code: 400,
               description: "Bad Request: message is not modified: specified new message content"
             })
    end

    test "auth, permission and rate-limit errors do not fall back" do
      refute RichMessage.fallback?(%Error{code: 401, description: "Unauthorized"})

      refute RichMessage.fallback?(%Error{
               code: 403,
               description: "Forbidden: bot was blocked by the user"
             })

      refute RichMessage.fallback?(%Error{
               code: 429,
               description: "Too Many Requests: retry after 3"
             })
    end

    test "a failure that may have reached Telegram does not fall back (no duplicates)" do
      refute RichMessage.fallback?(%Error{code: :network, description: "timeout"})
      refute RichMessage.fallback?(%Error{code: :network, description: "socket closed"})
      refute RichMessage.fallback?(%Error{code: :client, description: "bad parameters"})
      refute RichMessage.fallback?(:econnrefused)
    end
  end

  describe "not_modified?/1" do
    test "only a 400 \"message is not modified\" is an unchanged edit" do
      assert RichMessage.not_modified?(%Error{
               code: 400,
               description: "Bad Request: message is not modified: specified new message content"
             })

      refute RichMessage.not_modified?(%Error{
               code: 400,
               description: "Bad Request: can't parse rich message"
             })

      refute RichMessage.not_modified?(%Error{code: 400, description: nil})
      refute RichMessage.not_modified?(%Error{code: :network, description: "timeout"})
    end
  end

  describe "send_params/3 and edit_params/4" do
    test "send carries the markdown in rich_message and the reply in reply_parameters" do
      markup = %{inline_keyboard: []}

      params =
        RichMessage.send_params(42, @markdown,
          reply_to_message_id: 7,
          message_thread_id: 3,
          disable_notification: true,
          protect_content: true,
          reply_markup: markup,
          parse_mode: "HTML",
          skip_reasoning_strip: true
        )

      assert params[:chat_id] == 42
      assert params[:rich_message] == %{markdown: @markdown}
      assert params[:reply_parameters] == %{message_id: 7}
      assert params[:message_thread_id] == 3
      assert params[:disable_notification] == true
      assert params[:protect_content] == true
      assert params[:reply_markup] == markup
      refute Keyword.has_key?(params, :reply_to_message_id)
      refute Keyword.has_key?(params, :parse_mode)
      refute Keyword.has_key?(params, :text)
      refute Keyword.has_key?(params, :skip_reasoning_strip)
    end

    test "edit carries the markdown in rich_message and no text" do
      params = RichMessage.edit_params(42, 9, @markdown, parse_mode: "HTML")

      assert params[:chat_id] == 42
      assert params[:message_id] == 9
      assert params[:rich_message] == %{markdown: @markdown}
      refute Keyword.has_key?(params, :text)
      refute Keyword.has_key?(params, :parse_mode)
    end
  end

  describe "Transport.send_message/3 with rich: true" do
    test "a reply goes as a rich message with the raw Markdown" do
      APIMock
      |> expect(:send_rich_message, fn 42, markdown, opts ->
        assert markdown == @markdown
        refute Keyword.has_key?(opts, :parse_mode)
        {:ok, %{message_id: 10}}
      end)

      assert {:ok, 10} = Transport.send_message(42, @markdown, rich: true)
    end

    test "hidden reasoning is stripped from the Markdown" do
      APIMock
      |> expect(:send_rich_message, fn 42, "Visible", _opts -> {:ok, %{message_id: 11}} end)

      assert {:ok, 11} =
               Transport.send_message(42, "<thinking>secret</thinking>\n\nVisible", rich: true)
    end

    test "a refused rich message (400) goes again through the HTML path" do
      APIMock
      |> expect(:send_rich_message, fn 42, _markdown, _opts ->
        api_error(400, "Bad Request: can't parse rich message")
      end)
      |> expect(:send_message, fn 42, html, opts ->
        assert opts[:parse_mode] == "HTML"
        refute Keyword.has_key?(opts, :rich)
        assert html =~ "<i>ideia</i>"
        {:ok, %{message_id: 12}}
      end)

      capture_log(fn ->
        assert {:ok, 12} = Transport.send_message(42, @markdown, rich: true)
      end)
    end

    test "a Bot API server without rich messages (404) goes through the HTML path" do
      APIMock
      |> expect(:send_rich_message, fn 42, _markdown, _opts -> api_error(404, "Not Found") end)
      |> expect(:send_message, fn 42, _html, opts ->
        assert opts[:parse_mode] == "HTML"
        {:ok, %{message_id: 13}}
      end)

      capture_log(fn ->
        assert {:ok, 13} = Transport.send_message(42, "**oi**", rich: true)
      end)
    end

    test "the HTML to plain-text fallback still works behind the rich fallback" do
      APIMock
      |> expect(:send_rich_message, fn 42, _markdown, _opts ->
        api_error(400, "Bad Request: can't parse rich message")
      end)
      |> expect(:send_message, fn 42, _html, opts ->
        assert opts[:parse_mode] == "HTML"
        api_error(400, "Bad Request: can't parse entities")
      end)
      |> expect(:send_message, fn 42, plain, opts ->
        refute Keyword.has_key?(opts, :parse_mode)
        assert plain =~ "oi"
        {:ok, %{message_id: 14}}
      end)

      capture_log(fn ->
        assert {:ok, 14} = Transport.send_message(42, "**oi**", rich: true)
      end)
    end

    test "a blocked bot (403), a bad token (401) and a rate limit (429) are not retried" do
      for {code, desc} <- [
            {403, "Forbidden: bot was blocked by the user"},
            {401, "Unauthorized"},
            {429, "Too Many Requests: retry after 3"}
          ] do
        APIMock
        |> expect(:send_rich_message, fn 42, _markdown, _opts -> api_error(code, desc) end)

        capture_log(fn ->
          assert {:error, ^desc} = Transport.send_message(42, "oi", rich: true)
        end)
      end
    end

    test "a timeout is not retried, since the message may already have arrived" do
      APIMock
      |> expect(:send_rich_message, fn 42, _markdown, _opts ->
        {:error, %Error{code: :network, description: "timeout"}}
      end)

      capture_log(fn ->
        assert {:error, %Error{code: :network, description: "timeout"}} =
                 Transport.send_message(42, "oi", rich: true)
      end)
    end

    test "a reply over the Telegram text limit keeps the HTML path and its chunking" do
      long = String.duplicate("a", 4201)

      APIMock
      |> expect(:send_message, fn 42, ^long, opts ->
        assert opts[:parse_mode] == "HTML"
        api_error(400, "Bad Request: message is too long")
      end)
      |> expect(:send_message, fn 42, chunk, _opts ->
        assert String.length(chunk) == 4000
        {:ok, %{message_id: 15}}
      end)
      |> expect(:send_message, fn 42, chunk, _opts ->
        assert String.length(chunk) == 201
        {:ok, %{message_id: 16}}
      end)

      capture_log(fn ->
        assert {:ok, 15} = Transport.send_message(42, long, rich: true)
      end)
    end

    test "a reply the HTML path would chunk skips the rich attempt" do
      # 4000 < 4050 <= 4096: if Telegram refused it as rich, the HTML
      # fallback would split it in two messages.
      long = String.duplicate("a", 4050)

      APIMock
      |> expect(:send_message, fn 42, ^long, opts ->
        assert opts[:parse_mode] == "HTML"
        {:ok, %{message_id: 18}}
      end)

      assert {:ok, 18} = Transport.send_message(42, long, rich: true)
    end

    test "without rich: true the HTML path is unchanged" do
      APIMock
      |> expect(:send_message, fn 42, "<b>oi</b>", opts ->
        assert opts[:parse_mode] == "HTML"
        {:ok, %{message_id: 17}}
      end)

      assert {:ok, 17} = Transport.send_message(42, "**oi**")
    end
  end

  describe "Transport.update_message/4 with rich: true" do
    test "an edit goes as a rich message" do
      APIMock
      |> expect(:edit_message_rich, fn 42, 5, markdown, _opts ->
        assert markdown == @markdown
        {:ok, %{message_id: 5}}
      end)

      assert :ok = Transport.update_message(42, 5, @markdown, rich: true)
    end

    test "a refused rich edit falls back to an HTML edit" do
      APIMock
      |> expect(:edit_message_rich, fn 42, 5, _markdown, _opts ->
        api_error(400, "Bad Request: can't parse rich message")
      end)
      |> expect(:edit_message_text, fn 42, 5, html, opts ->
        assert opts[:parse_mode] == "HTML"
        assert html =~ "<i>ideia</i>"
        {:ok, %{}}
      end)

      capture_log(fn ->
        assert :ok = Transport.update_message(42, 5, @markdown, rich: true)
      end)
    end

    test "an unchanged rich edit is ok and never falls back" do
      APIMock
      |> expect(:edit_message_rich, fn 42, 5, _markdown, _opts ->
        api_error(400, "Bad Request: message is not modified: specified new message content")
      end)

      assert :ok = Transport.update_message(42, 5, @markdown, rich: true)
    end

    test "a rate-limited or timed-out rich edit is not retried" do
      APIMock
      |> expect(:edit_message_rich, fn 42, 5, _markdown, _opts ->
        api_error(429, "Too Many Requests: retry after 3")
      end)
      |> expect(:edit_message_rich, fn 42, 5, _markdown, _opts ->
        {:error, %Error{code: :network, description: "timeout"}}
      end)

      capture_log(fn ->
        assert {:error, "Too Many Requests: retry after 3"} =
                 Transport.update_message(42, 5, "oi", rich: true)

        assert {:error, %Error{code: :network, description: "timeout"}} =
                 Transport.update_message(42, 5, "oi", rich: true)
      end)
    end

    test "an edit over the Telegram text limit keeps the HTML truncation path" do
      APIMock
      |> expect(:edit_message_text, fn 42, 5, _html, _opts ->
        api_error(400, "Bad Request: message is too long")
      end)
      |> expect(:edit_message_text, fn 42, 5, truncated, opts ->
        assert opts[:parse_mode] == "HTML"
        assert truncated =~ "(truncated)"
        {:ok, %{}}
      end)

      assert :ok = Transport.update_message(42, 5, String.duplicate("x", 4500), rich: true)
    end

    test "an edit the HTML path would truncate skips the rich attempt" do
      long = String.duplicate("x", 4050)

      APIMock
      |> expect(:edit_message_text, fn 42, 5, ^long, opts ->
        assert opts[:parse_mode] == "HTML"
        {:ok, %{}}
      end)

      assert :ok = Transport.update_message(42, 5, long, rich: true)
    end
  end

  describe "API.TelegexAdapter (the rollback adapter)" do
    setup do
      previous = Application.fetch_env(:telegex, :caller_adapter)
      Application.put_env(:telegex, :caller_adapter, PincerRichMessageFake)
      Application.put_env(:pincer, :rich_message_fake_owner, self())

      on_exit(fn ->
        Application.delete_env(:pincer, :rich_message_fake_owner)
        Application.delete_env(:pincer, :rich_message_fake_reply)

        case previous do
          {:ok, adapter} -> Application.put_env(:telegex, :caller_adapter, adapter)
          :error -> Application.delete_env(:telegex, :caller_adapter)
        end
      end)
    end

    test "send_rich_message calls sendRichMessage with rich_message.markdown" do
      assert {:ok, %{message_id: 77}} =
               Pincer.Channels.Telegram.API.TelegexAdapter.send_rich_message(42, @markdown,
                 reply_to_message_id: 3
               )

      assert_received {:bot_api, "sendRichMessage", params}
      assert params[:rich_message] == %{markdown: @markdown}
      assert params[:reply_parameters] == %{message_id: 3}
    end

    test "edit_message_rich calls editMessageText with rich_message and no text" do
      assert {:ok, _} =
               Pincer.Channels.Telegram.API.TelegexAdapter.edit_message_rich(42, 9, @markdown, [])

      assert_received {:bot_api, "editMessageText", params}
      assert params[:message_id] == 9
      assert params[:rich_message] == %{markdown: @markdown}
      refute Keyword.has_key?(params, :text)
    end

    test "send_chat_action is part of the rollback adapter too" do
      assert function_exported?(Pincer.Channels.Telegram.API.TelegexAdapter, :send_chat_action, 2)
    end

    test "Telegex errors become Pincer's Telegram.Error (D3)" do
      Application.put_env(
        :pincer,
        :rich_message_fake_reply,
        {:error,
         %Telegex.Error{error_code: 400, description: "Bad Request: can't parse rich message"}}
      )

      assert {:error, %Error{code: 400, description: "Bad Request: can't parse rich message"}} =
               Pincer.Channels.Telegram.API.TelegexAdapter.send_rich_message(42, @markdown, [])

      Application.put_env(
        :pincer,
        :rich_message_fake_reply,
        {:error, %Telegex.Error{error_code: 429, description: "Too Many Requests: retry after 7"}}
      )

      assert {:error, %Error{code: 429, retry_after: 7}} =
               Pincer.Channels.Telegram.API.TelegexAdapter.edit_message_rich(42, 9, @markdown, [])

      Application.put_env(
        :pincer,
        :rich_message_fake_reply,
        {:error, %Telegex.RequestError{reason: :timeout}}
      )

      assert {:error, %Error{code: :network, description: "timeout"}} =
               Pincer.Channels.Telegram.API.TelegexAdapter.send_rich_message(42, @markdown, [])
    end
  end
end
