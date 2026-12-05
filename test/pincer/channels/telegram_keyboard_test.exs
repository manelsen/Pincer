defmodule Telegex.Caller.Adapter.PincerKeyboardFake do
  @moduledoc false
  # Stands in for Telegex's HTTP caller: records the Bot API call, sends nothing.
  @behaviour Telegex.Caller

  @impl true
  def call(method, params, _opts) do
    send(Application.fetch_env!(:pincer, :keyboard_fake_owner), {:bot_api, method, params})
    {:ok, %{message_id: 77, date: 0, chat: %{id: 42, type: "private"}}}
  end
end

defmodule Pincer.Channels.Telegram.KeyboardTest.FakeLLM do
  @moduledoc false
  # Two providers and ten models, so the model picker has two pages.
  @behaviour PincerPorts.LLM

  @impl true
  def list_providers, do: [%{id: "openai", name: "OpenAI"}, %{id: "groq", name: "Groq"}]

  @impl true
  def list_models("openai"), do: Enum.map(1..10, &"gpt-#{&1}")
  def list_models(_), do: []

  @impl true
  def chat_completion(_messages, _opts), do: {:error, :not_used}
  @impl true
  def stream_completion(_messages, _opts), do: {:error, :not_used}
  @impl true
  def generate_embedding(_text, _opts), do: {:error, :not_used}
  @impl true
  def transcribe_audio(_path, _opts), do: {:error, :not_used}
  @impl true
  def provider_config(_provider_id), do: nil
end

defmodule Pincer.Channels.Telegram.KeyboardTest do
  @moduledoc """
  E2-01 of `plans/PRD-exgram.md`: inline keyboards are plain maps in Bot API shape,
  built by `Pincer.Channels.Telegram.Keyboard`, and the `reply_markup` Telegram
  receives is the same as when they were Telegex structs: same `callback_data`, same
  layout. The expected bodies below are what the Telegex structs encoded to.
  """
  use ExUnit.Case, async: false
  import Mox

  alias Pincer.Channels.Telegram.API
  alias Pincer.Channels.Telegram.APIMock
  alias Pincer.Channels.Telegram.Commands
  alias Pincer.Channels.Telegram.Keyboard
  alias Pincer.Channels.Telegram.KeyboardTest.FakeLLM
  alias Pincer.Channels.Telegram.Menu
  alias Pincer.Channels.Telegram.Session

  @chat_id 4242

  @approval %{
    "inline_keyboard" => [
      [
        %{"text" => "✅ Aprovo", "callback_data" => "appr:y"},
        %{"text" => "🔓 Tudo 10min", "callback_data" => "appr:a"},
        %{"text" => "❌ Rejeito", "callback_data" => "appr:n"}
      ]
    ]
  }

  @providers %{
    "inline_keyboard" => [
      [%{"text" => "OpenAI", "callback_data" => "select_provider:openai"}],
      [%{"text" => "Groq", "callback_data" => "select_provider:groq"}]
    ]
  }

  @models_page_1 %{
    "inline_keyboard" =>
      Enum.map(
        1..8,
        &[%{"text" => "gpt-#{&1}", "callback_data" => "select_model:openai:gpt-#{&1}"}]
      ) ++
        [
          [
            %{"text" => "1/2", "callback_data" => "noop"},
            %{"text" => "Next ▶", "callback_data" => "page:openai:2"}
          ],
          [%{"text" => "⬅️ Back", "callback_data" => "back_to_providers"}]
        ]
  }

  setup do
    previous_api = Application.fetch_env(:pincer, :telegram_api)
    previous_llm = Application.fetch_env(:pincer, :llm_adapter)
    Application.put_env(:pincer, :telegram_api, APIMock)
    Application.put_env(:pincer, :llm_adapter, FakeLLM)

    on_exit(fn ->
      restore(:telegram_api, previous_api)
      restore(:llm_adapter, previous_llm)
    end)

    verify_on_exit!()
    :ok
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:pincer, key, value)
  defp restore(key, :error), do: Application.delete_env(:pincer, key)

  # The reply_markup as it goes on the wire.
  defp wire(markup), do: markup |> Jason.encode!() |> Jason.decode!()

  defp capture_send_markup do
    test_pid = self()

    expect(APIMock, :send_message, fn @chat_id, _text, opts ->
      send(test_pid, {:reply_markup, opts[:reply_markup]})
      {:ok, %{message_id: 1}}
    end)
  end

  defp capture_edit_markup do
    test_pid = self()

    expect(APIMock, :edit_message_text, fn @chat_id, 9, _text, opts ->
      send(test_pid, {:reply_markup, opts[:reply_markup]})
      {:ok, %{message_id: 9}}
    end)
  end

  defp refute_library_struct(markup) do
    refute is_struct(markup)

    for row <- markup.inline_keyboard, button <- row do
      refute is_struct(button)
    end
  end

  describe "Keyboard" do
    test "builds an inline keyboard as a plain map in Bot API shape" do
      assert Keyboard.button("A", "a") == %{text: "A", callback_data: "a"}

      assert Keyboard.inline([[Keyboard.button("A", "a")], [%{text: "B", callback_data: "b"}]]) ==
               %{
                 inline_keyboard: [
                   [%{text: "A", callback_data: "a"}],
                   [%{text: "B", callback_data: "b"}]
                 ]
               }
    end

    test "the approval keyboard is one row of the policy's buttons, in order" do
      assert wire(Keyboard.approval([{"Sim", "appr:y"}, {"Não", "appr:n"}])) == %{
               "inline_keyboard" => [
                 [
                   %{"text" => "Sim", "callback_data" => "appr:y"},
                   %{"text" => "Não", "callback_data" => "appr:n"}
                 ]
               ]
             }
    end
  end

  describe "the reply_markup Telegram receives is unchanged" do
    test "approval request" do
      capture_send_markup()

      Session.on_approval_ui("call-1", "rm -rf /tmp/x", %{chat_id: @chat_id})

      assert_received {:reply_markup, markup}
      refute_library_struct(markup)
      assert wire(markup) == @approval
    end

    test "provider menu from /models" do
      capture_send_markup()

      Commands.handle(@chat_id, "/models", "", "private")

      assert_received {:reply_markup, markup}
      refute_library_struct(markup)
      assert wire(markup) == @providers
    end

    test "provider menu from the back button" do
      capture_edit_markup()

      Menu.handle_callback(@chat_id, "private", "back_to_providers", 9)

      assert_received {:reply_markup, markup}
      refute_library_struct(markup)
      assert wire(markup) == @providers
    end

    test "model picker" do
      capture_edit_markup()

      Menu.handle_callback(@chat_id, "private", "select_provider:openai", 9)

      assert_received {:reply_markup, markup}
      refute_library_struct(markup)
      assert wire(markup) == @models_page_1
    end

    # Until E4 removes Telegex: the expected bodies above are what the Telegex structs
    # encoded to, so the change of type changed nothing on the wire.
    test "the expected bodies are what the Telegex structs encoded to" do
      approval_buttons =
        Enum.map(PincerPorts.ChannelPolicy.approval_button_spec(), fn {label, payload} ->
          %Telegex.Type.InlineKeyboardButton{text: label, callback_data: payload}
        end)

      assert wire(%Telegex.Type.InlineKeyboardMarkup{inline_keyboard: [approval_buttons]}) ==
               @approval

      provider_buttons = Menu.build_provider_buttons(FakeLLM.list_providers())

      assert wire(%Telegex.Type.InlineKeyboardMarkup{inline_keyboard: provider_buttons}) ==
               @providers

      model_buttons =
        PincerPorts.UX.build_keyboard(:telegram, "openai", FakeLLM.list_models("openai"), 1, nil)

      assert wire(%Telegex.Type.InlineKeyboardMarkup{inline_keyboard: model_buttons}) ==
               @models_page_1
    end
  end

  describe "both adapters send the plain-map keyboard as is" do
    @markup %{
      inline_keyboard: [
        [
          %{text: "✅ Aprovo", callback_data: "appr:y"},
          %{text: "❌ Rejeito", callback_data: "appr:n"}
        ]
      ]
    }

    test "ExGram adapter" do
      previous_http = Application.fetch_env(:pincer, :telegram_http_adapter)
      previous_token = Application.fetch_env(:pincer, :telegram_token)
      Application.put_env(:pincer, :telegram_http_adapter, ExGram.Adapter.Test)
      API.put_token("123456:TEST-TOKEN")

      on_exit(fn ->
        restore(:telegram_http_adapter, previous_http)
        restore(:telegram_token, previous_token)
      end)

      test_pid = self()

      ExGram.Adapter.Test.expect(:send_message, fn body ->
        send(test_pid, {:body, body})
        %{message_id: 5, date: 0, chat: %{id: @chat_id, type: "private"}}
      end)

      assert {:ok, _} = API.Adapter.send_message(@chat_id, "?", reply_markup: @markup)
      assert_received {:body, body}
      assert wire(body.reply_markup) == wire(@markup)
    end

    test "Telegex adapter (rollback)" do
      previous = Application.fetch_env(:telegex, :caller_adapter)
      Application.put_env(:telegex, :caller_adapter, PincerKeyboardFake)
      Application.put_env(:pincer, :keyboard_fake_owner, self())

      on_exit(fn ->
        Application.delete_env(:pincer, :keyboard_fake_owner)

        case previous do
          {:ok, adapter} -> Application.put_env(:telegex, :caller_adapter, adapter)
          :error -> Application.delete_env(:telegex, :caller_adapter)
        end
      end)

      assert {:ok, _} = API.TelegexAdapter.send_message(@chat_id, "?", reply_markup: @markup)
      assert_received {:bot_api, "sendMessage", params}
      assert wire(params[:reply_markup]) == wire(@markup)

      assert {:ok, _} =
               API.TelegexAdapter.edit_message_text(@chat_id, 9, "?", reply_markup: @markup)

      assert_received {:bot_api, "editMessageText", params}
      assert wire(params[:reply_markup]) == wire(@markup)
    end
  end
end
