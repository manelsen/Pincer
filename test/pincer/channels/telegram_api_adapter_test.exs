defmodule Pincer.Channels.Telegram.RecordingExGramAdapter do
  @moduledoc false
  # Wraps ExGram's test adapter: records the request path (it carries the token) and
  # the HTTP options (timeouts), which `ExGram.Adapter.Test` itself ignores.
  @behaviour ExGram.Adapter

  @impl true
  def request(verb, path, body, opts) do
    send(self(), {:http_request, path, opts})
    ExGram.Adapter.Test.request(verb, path, body, opts)
  end
end

defmodule Pincer.Channels.Telegram.APIAdapterTest do
  # Stubs are per process (ExGram.Adapter.Test's ownership server, started in
  # test_helper.exs), but the HTTP adapter and token are app env.
  use ExUnit.Case, async: false

  alias Pincer.Channels.Telegram.API
  alias Pincer.Channels.Telegram.API.Adapter
  alias Pincer.Channels.Telegram.RecordingExGramAdapter

  @token "123456:TEST-TOKEN"
  @markdown "Uma *ideia* e uma tabela:\n\n| a | b |\n|---|---|\n| 1 | 2 |"

  setup do
    previous_http = Application.fetch_env(:pincer, :telegram_http_adapter)
    previous_token = Application.fetch_env(:pincer, :telegram_token)
    Application.put_env(:pincer, :telegram_http_adapter, RecordingExGramAdapter)
    API.put_token(@token)

    on_exit(fn ->
      restore(:telegram_http_adapter, previous_http)
      restore(:telegram_token, previous_token)
    end)

    ExGram.Adapter.Test.verify_on_exit!(%{})
    :ok
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:pincer, key, value)
  defp restore(key, :error), do: Application.delete_env(:pincer, key)

  defp expect_call(action, response) do
    test_pid = self()

    ExGram.Adapter.Test.expect(action, fn body ->
      send(test_pid, {:body, action, body})
      response
    end)
  end

  defp assert_http(method) do
    assert_received {:http_request, path, opts}
    assert path == "/bot#{@token}/#{method}"
    opts
  end

  defp assert_bounded(opts) do
    for key <- [:receive_timeout, :connect_timeout, :pool_timeout] do
      value = Keyword.fetch!(opts, key)

      assert is_integer(value) and value > 0,
             "#{key} must be a finite timeout, got #{inspect(value)}"
    end

    opts
  end

  describe "the token" do
    test "goes on each call, from Pincer config" do
      expect_call(:delete_webhook, true)

      assert {:ok, true} = Adapter.delete_webhook()
      assert_http("deleteWebhook")
    end

    test "without one, nothing is sent (fail closed)" do
      Application.delete_env(:pincer, :telegram_token)

      assert {:error, _} = Adapter.send_message(42, "oi", [])
      refute_received {:http_request, _, _}
    end

    test "the channel stores it in Pincer config" do
      API.put_token("other-token")
      assert Application.get_env(:pincer, :telegram_token) == "other-token"
    end
  end

  describe "each behaviour callback" do
    test "delete_webhook calls deleteWebhook" do
      expect_call(:delete_webhook, true)

      assert {:ok, true} = Adapter.delete_webhook()
      assert_received {:body, :delete_webhook, body}
      assert body == %{}
      "deleteWebhook" |> assert_http() |> assert_bounded()
    end

    test "get_updates calls getUpdates and waits longer than the long poll" do
      update = %{
        update_id: 10,
        message: %{message_id: 1, date: 0, chat: %{id: 42, type: "private"}, text: "oi"}
      }

      expect_call(:get_updates, [update])

      assert {:ok, [%{update_id: 10, message: %{text: "oi", chat: %{id: 42}}}]} =
               Adapter.get_updates(offset: 7, timeout: 5)

      assert_received {:body, :get_updates, body}
      assert body == %{offset: 7, timeout: 5}

      opts = "getUpdates" |> assert_http() |> assert_bounded()
      assert opts[:receive_timeout] > 5_000
    end

    test "a longer long poll gets a longer receive timeout" do
      expect_call(:get_updates, [])

      assert {:ok, []} = Adapter.get_updates(offset: 1, timeout: 50)
      opts = "getUpdates" |> assert_http() |> assert_bounded()
      assert opts[:receive_timeout] > 50_000
    end

    test "get_file calls getFile" do
      expect_call(:get_file, %{file_id: "abc", file_unique_id: "u", file_path: "voice/a.oga"})

      assert {:ok, %{file_path: "voice/a.oga"}} = Adapter.get_file("abc")
      assert_received {:body, :get_file, body}
      assert body == %{file_id: "abc"}
      "getFile" |> assert_http() |> assert_bounded()
    end

    test "send_message calls sendMessage; reply_to_message_id becomes reply_parameters" do
      expect_call(:send_message, %{message_id: 5, date: 0, chat: %{id: 42, type: "private"}})

      assert {:ok, %{message_id: 5}} =
               Adapter.send_message(42, "<b>oi</b>",
                 parse_mode: "HTML",
                 reply_markup: %{inline_keyboard: [[%{text: "A", callback_data: "a"}]]},
                 reply_to_message_id: 3
               )

      assert_received {:body, :send_message, body}

      assert body == %{
               chat_id: 42,
               text: "<b>oi</b>",
               parse_mode: "HTML",
               reply_markup: %{inline_keyboard: [[%{text: "A", callback_data: "a"}]]},
               reply_parameters: %{message_id: 3}
             }

      "sendMessage" |> assert_http() |> assert_bounded()
    end

    @tag :tmp_dir
    test "send_document uploads a local file as multipart", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "report.txt")
      File.write!(path, "conteúdo")

      expect_call(:send_document, %{message_id: 6, date: 0, chat: %{id: 42, type: "private"}})

      assert {:ok, %{message_id: 6}} = Adapter.send_document(42, path, caption: "o relatório")
      assert_received {:body, :send_document, {:multipart, parts}}
      assert {:file, "document", ^path} = List.keyfind(parts, :file, 0)
      assert {"chat_id", "42"} in parts
      assert {"caption", "o relatório"} in parts

      opts = "sendDocument" |> assert_http() |> assert_bounded()
      assert opts[:receive_timeout] >= 30_000
    end

    test "send_document passes a file_id through" do
      expect_call(:send_document, %{message_id: 6, date: 0, chat: %{id: 42, type: "private"}})

      assert {:ok, _} = Adapter.send_document(42, "BQACAgEAAx0", [])
      assert_received {:body, :send_document, body}
      assert body == %{chat_id: 42, document: "BQACAgEAAx0"}
      "sendDocument" |> assert_http() |> assert_bounded()
    end

    test "edit_message_text calls editMessageText" do
      expect_call(:edit_message_text, true)

      assert {:ok, true} = Adapter.edit_message_text(42, 9, "novo", parse_mode: "HTML")
      assert_received {:body, :edit_message_text, body}
      assert body == %{chat_id: 42, message_id: 9, text: "novo", parse_mode: "HTML"}
      "editMessageText" |> assert_http() |> assert_bounded()
    end

    test "send_rich_message calls sendRichMessage with rich_message.markdown" do
      expect_call(:send_rich_message, %{message_id: 77, date: 0, chat: %{id: 42, type: "private"}})

      assert {:ok, %{message_id: 77}} =
               Adapter.send_rich_message(42, @markdown, reply_to_message_id: 3)

      assert_received {:body, :send_rich_message, body}

      assert body == %{
               chat_id: 42,
               rich_message: %{markdown: @markdown},
               reply_parameters: %{message_id: 3}
             }

      "sendRichMessage" |> assert_http() |> assert_bounded()
    end

    test "edit_message_rich calls editMessageText with rich_message and no text" do
      expect_call(:edit_message_text, true)

      assert {:ok, _} = Adapter.edit_message_rich(42, 9, @markdown, [])
      assert_received {:body, :edit_message_text, body}
      assert body == %{chat_id: 42, message_id: 9, rich_message: %{markdown: @markdown}}
      "editMessageText" |> assert_http() |> assert_bounded()
    end

    test "set_my_commands calls setMyCommands" do
      expect_call(:set_my_commands, true)
      commands = [%{command: "menu", description: "Abre o menu"}]

      assert {:ok, true} = Adapter.set_my_commands(commands, [])
      assert_received {:body, :set_my_commands, body}
      assert body == %{commands: commands}
      "setMyCommands" |> assert_http() |> assert_bounded()
    end
  end
end
