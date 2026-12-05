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
  alias Pincer.Channels.Telegram.Error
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

    # E2-04: one update ExGram's models cannot decode must not fail the whole batch
    # (the poller would stay on that offset forever). getUpdates comes back raw.
    test "get_updates returns updates ExGram's models would reject, as Telegram sent them" do
      updates = [
        %{
          update_id: 20,
          message_reaction: %{
            chat: %{id: 42, type: "private"},
            message_id: 3,
            date: 1,
            old_reaction: [],
            new_reaction: [%{type: "a_reaction_type_from_a_future_bot_api", x: 1}]
          }
        },
        %{
          update_id: 21,
          callback_query: %{
            id: 12_345_678,
            from: %{id: 1, is_bot: false, first_name: "A"},
            chat_instance: "1",
            data: "show_menu",
            message: %{message_id: 1, date: 1, chat: %{id: 42, type: "private"}}
          }
        },
        %{
          update_id: 22,
          message: %{
            message_id: 2,
            date: 1,
            chat: %{id: 42, type: "private"},
            text: "oi",
            forward_date: 1,
            a_field_from_a_future_bot_api: %{y: 2}
          }
        }
      ]

      expect_call(:get_updates, updates)

      assert Adapter.get_updates(offset: 20, timeout: 5) == {:ok, updates}
      "getUpdates" |> assert_http() |> assert_bounded()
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

    test "send_chat_action calls sendChatAction" do
      expect_call(:send_chat_action, true)

      assert {:ok, true} = Adapter.send_chat_action(42, "typing")
      assert_received {:body, :send_chat_action, body}
      assert body == %{chat_id: 42, action: "typing"}
      "sendChatAction" |> assert_http() |> assert_bounded()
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

  describe "errors become Pincer's Telegram.Error (D3)" do
    test "an API error keeps its code and description" do
      ExGram.Adapter.Test.stub_error(:send_message, %ExGram.Error{
        code: 400,
        message: "Bad Request: message is too long",
        metadata: %{parameters: []}
      })

      assert {:error,
              %Error{
                code: 400,
                description: "Bad Request: message is too long",
                retry_after: nil
              }} =
               Adapter.send_message(42, "oi", [])
    end

    test "a 429 carries retry_after from the response parameters" do
      ExGram.Adapter.Test.stub_error(:edit_message_text, %ExGram.Error{
        code: 429,
        message: "Too Many Requests: retry after 7",
        metadata: %{parameters: %{retry_after: 7}}
      })

      assert {:error, %Error{code: 429, retry_after: 7}} =
               Adapter.edit_message_text(42, 9, "novo", [])
    end

    test "a 429 without parameters reads retry_after from the description" do
      ExGram.Adapter.Test.stub_error(:send_rich_message, %ExGram.Error{
        code: 429,
        message: "Too Many Requests: retry after 12",
        metadata: %{parameters: []}
      })

      assert {:error, %Error{code: 429, retry_after: 12}} =
               Adapter.send_rich_message(42, @markdown, [])
    end

    test "a transport failure is a network error, never a Telegram refusal" do
      ExGram.Adapter.Test.stub_error(:get_updates, %ExGram.Error{
        code: %Req.TransportError{reason: :timeout},
        message: "Request failed with exception: timeout"
      })

      assert {:error, %Error{code: :network, description: "timeout", retry_after: nil}} =
               Adapter.get_updates(offset: 1, timeout: 5)
    end

    test "a failure inside the client is a client error" do
      ExGram.Adapter.Test.stub_error(:get_file, %ExGram.Error{message: "something local"})

      assert {:error, %Error{code: :client, description: "something local"}} =
               Adapter.get_file("abc")
    end

    test "a missing token is a client error and sends nothing" do
      Application.delete_env(:pincer, :telegram_token)

      assert {:error, %Error{code: :client}} = Adapter.delete_webhook()
      refute_received {:http_request, _, _}
    end
  end
end
