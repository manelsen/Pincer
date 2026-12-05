defmodule Telegex.Caller.Adapter.PincerUpdatesFake do
  @moduledoc false
  # Stands in for Telegex's HTTP caller: answers getUpdates with the test's updates.
  @behaviour Telegex.Caller

  @impl true
  def call("getUpdates", _params, _opts),
    do: {:ok, Application.fetch_env!(:pincer, :updates_fake_reply)}
end

defmodule Pincer.Channels.Telegram.UpdateDecodingTest do
  @moduledoc """
  E2-02 of `plans/PRD-exgram.md`: every update fixture under
  `test/fixtures/telegram/` goes through the ExGram adapter's `getUpdates`
  (ExGram decodes it into its model structs) and comes out of the adapter as the
  plain map Telegram sent (D3), so `Update.process/1` produces the same events as
  for the raw payload.
  """
  use ExUnit.Case, async: false
  import Mox

  alias Pincer.Channels.Telegram.API
  alias Pincer.Channels.Telegram.APIMock
  alias Pincer.Channels.Telegram.Media
  alias Pincer.Channels.Telegram.Update

  @fixtures "test/fixtures/telegram"
  @token "123456:TEST-TOKEN"

  # Fields of the fixtures that the Bot API no longer has (`forward_from` and
  # `forward_date` became `forward_origin` in Bot API 7.0), so ExGram's models drop
  # them. Nothing in the channel reads them.
  @removed_from_bot_api [:forward_from, :forward_date]

  setup do
    previous = %{
      telegram_api: Application.fetch_env(:pincer, :telegram_api),
      telegram_http_adapter: Application.fetch_env(:pincer, :telegram_http_adapter),
      telegram_token: Application.fetch_env(:pincer, :telegram_token),
      telegram_channel_config: Application.fetch_env(:pincer, :telegram_channel_config)
    }

    Application.put_env(:pincer, :telegram_http_adapter, ExGram.Adapter.Test)
    API.put_token(@token)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, v} -> Application.put_env(:pincer, key, v)
          :error -> Application.delete_env(:pincer, key)
        end
      end
    end)

    ExGram.Adapter.Test.verify_on_exit!(%{})
    verify_on_exit!()
    :ok
  end

  # Every update the fixtures hold, as Telegram sends it (JSON with atom keys, as
  # ExGram's HTTP adapter decodes it). `getUpdates_Media.json` and the callback
  # queries hold bare messages and callback queries, so they get an update around them.
  defp fixture_updates do
    updates =
      ~w(getUpdates_All getUpdates_Collection getUpdates_EditedMessage
         getUpdates_Interactive getUpdates_MessageReaction)
      |> Enum.flat_map(&List.wrap(read(&1)))

    messages =
      "getUpdates_Media"
      |> read()
      |> Enum.with_index(1)
      |> Enum.map(fn {message, i} -> %{update_id: 900 + i, message: message} end)

    callbacks =
      ~w(callbackQuery_choice_a callbackQuery_choice_b)
      |> Enum.with_index(1)
      |> Enum.map(fn {name, i} -> %{update_id: 950 + i, callback_query: read(name)} end)

    updates ++ messages ++ callbacks
  end

  defp read(name),
    do: Path.join(@fixtures, name <> ".json") |> File.read!() |> Jason.decode!(keys: :atoms)

  defp get_updates_through_exgram(updates) do
    ExGram.Adapter.Test.expect(:get_updates, fn _body -> updates end)
    API.Adapter.get_updates(offset: 0, timeout: 5)
  end

  defp without_removed_fields(%{} = map) when not is_struct(map) do
    map
    |> Map.drop(@removed_from_bot_api)
    |> Map.new(fn {k, v} -> {k, without_removed_fields(v)} end)
  end

  defp without_removed_fields(list) when is_list(list),
    do: Enum.map(list, &without_removed_fields/1)

  defp without_removed_fields(value), do: value

  defp structs_in(%_{} = struct), do: [struct.__struct__]

  defp structs_in(%{} = map), do: Enum.flat_map(Map.values(map), &structs_in/1)
  defp structs_in(list) when is_list(list), do: Enum.flat_map(list, &structs_in/1)
  defp structs_in(_), do: []

  test "the fixtures cover text, photo, voice, audio, document and callback queries" do
    messages = for %{message: m} <- fixture_updates(), do: m

    for kind <- [:text, :photo, :voice, :audio, :document] do
      assert Enum.any?(messages, &Map.has_key?(&1, kind)), "no #{kind} fixture"
    end

    assert Enum.any?(fixture_updates(), &Map.has_key?(&1, :callback_query))
  end

  test "updates come out of the adapter as the plain maps Telegram sent" do
    updates = fixture_updates()

    assert {:ok, decoded} = get_updates_through_exgram(updates)

    assert structs_in(decoded) == []
    assert decoded == without_removed_fields(updates)
  end

  test "the poller's update_id match keeps working" do
    updates = fixture_updates()
    assert {:ok, decoded} = get_updates_through_exgram(updates)

    assert %{update_id: last} = List.last(decoded)
    assert last == List.last(updates).update_id
  end

  test "the Telegex adapter (rollback) hands plain maps too" do
    previous = Application.fetch_env(:telegex, :caller_adapter)
    Application.put_env(:telegex, :caller_adapter, PincerUpdatesFake)
    updates = fixture_updates()
    Application.put_env(:pincer, :updates_fake_reply, updates)

    on_exit(fn ->
      Application.delete_env(:pincer, :updates_fake_reply)

      case previous do
        {:ok, adapter} -> Application.put_env(:telegex, :caller_adapter, adapter)
        :error -> Application.delete_env(:telegex, :caller_adapter)
      end
    end)

    assert {:ok, decoded} = API.TelegexAdapter.get_updates(offset: 0, timeout: 5)
    assert structs_in(decoded) == []
    assert Enum.map(decoded, & &1.update_id) == Enum.map(updates, & &1.update_id)
  end

  test "plain/1 drops nil fields of structs at any depth and keeps other values" do
    assert API.plain([%{a: %URI{host: "h", path: nil}, b: [%URI{port: 1}]}]) ==
             [%{a: %{host: "h"}, b: [%{port: 1}]}]

    assert API.plain(true) == true
    assert API.plain("ok") == "ok"
  end

  describe "Update.process/1 produces the same events" do
    setup do
      Application.put_env(:pincer, :telegram_api, APIMock)
      # DMs denied: every message answers with a notice, deterministically, and no
      # attachment is downloaded.
      Application.put_env(:pincer, :telegram_channel_config, %{
        "dm_policy" => %{"mode" => "disabled"}
      })

      test_pid = self()

      stub(APIMock, :send_message, fn chat_id, text, opts ->
        send(test_pid, {:event, {:send_message, chat_id, text, opts}})
        {:ok, %{message_id: 1}}
      end)

      stub(APIMock, :edit_message_text, fn chat_id, message_id, text, opts ->
        send(test_pid, {:event, {:edit_message_text, chat_id, message_id, text, opts}})
        {:ok, %{message_id: message_id}}
      end)

      stub(APIMock, :send_chat_action, fn chat_id, action ->
        send(test_pid, {:event, {:send_chat_action, chat_id, action}})
        {:ok, true}
      end)

      stub(APIMock, :get_file, fn file_id ->
        send(test_pid, {:event, {:get_file, file_id}})
        {:ok, %{file_id: file_id, file_path: "files/#{file_id}"}}
      end)

      :ok
    end

    defp events_of(fun) do
      fun.()
      collect([])
    end

    defp collect(acc) do
      receive do
        {:event, event} -> collect([event | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    test "for each fixture update" do
      updates = fixture_updates()
      assert {:ok, decoded} = get_updates_through_exgram(updates)

      for {raw, plain} <- Enum.zip(updates, decoded) do
        before = events_of(fn -> assert :ok = Update.process(raw) end)
        now = events_of(fn -> assert :ok = Update.process(plain) end)

        assert now == before, "update #{raw.update_id}: #{inspect(now)} != #{inspect(before)}"
      end
    end

    # Service messages (a pin), contacts, polls and venues are ignored, before and now.
    test "text, media and callback queries do produce events (the comparison is not empty)" do
      updates = fixture_updates()
      assert {:ok, decoded} = get_updates_through_exgram(updates)

      handled =
        for update <- decoded, handled?(update), do: update

      assert length(handled) >= 9

      for update <- handled do
        assert events_of(fn -> Update.process(update) end) != [],
               "update #{update.update_id} produced no event"
      end
    end

    defp handled?(%{callback_query: %{}}), do: true

    defp handled?(%{message: %{} = message}),
      do: Enum.any?([:text, :photo, :document, :voice, :audio], &Map.has_key?(message, &1))

    defp handled?(_), do: false

    test "attachments resolve the same way" do
      updates = fixture_updates()
      assert {:ok, decoded} = get_updates_through_exgram(updates)

      for {%{message: raw}, %{message: plain}} <- Enum.zip(updates, decoded),
          Map.has_key?(raw, :photo) or Map.has_key?(raw, :document) do
        assert Media.has_supported_attachments?(plain) == Media.has_supported_attachments?(raw)

        before = Media.prepare_input_content(raw, APIMock)
        before_events = collect([])
        now = Media.prepare_input_content(plain, APIMock)

        assert now == before
        assert collect([]) == before_events
        assert match?({:ok, _}, now)
      end

      for {%{message: raw}, %{message: plain}} <- Enum.zip(updates, decoded),
          Map.has_key?(raw, :voice) or Map.has_key?(raw, :audio) do
        assert Media.has_supported_attachments?(plain)
        assert Media.has_supported_attachments?(raw)
      end
    end
  end
end
