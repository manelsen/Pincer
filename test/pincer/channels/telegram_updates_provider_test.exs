defmodule Pincer.Channels.Telegram.UpdatesProviderTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  import Mox

  alias Pincer.Channels.Telegram.APIMock
  alias Pincer.Channels.Telegram.UpdatesProvider

  setup do
    Application.put_env(:pincer, :telegram_api, APIMock)

    offset_path =
      Path.join(
        System.tmp_dir!(),
        "pincer_telegram_offset_#{System.unique_integer([:positive])}.txt"
      )

    on_exit(fn ->
      Application.put_env(:pincer, :telegram_api, Pincer.Channels.TestAdapter)
      File.rm(offset_path)
    end)

    verify_on_exit!()
    {:ok, offset_path: offset_path}
  end

  describe "prepare_input_content/2" do
    test "keeps the text of a plain message" do
      # Reading only the caption reported plain messages as empty, so the
      # provider dropped every text message it received.
      assert {:ok, "hello"} =
               UpdatesProvider.prepare_input_content(
                 %{text: "hello"},
                 Pincer.Channels.TestAdapter
               )
    end

    test "combines a caption with its attachment reference" do
      message = %{caption: "summarise this", photo: [%{"file_id" => "abc"}]}

      assert {:ok, parts} =
               UpdatesProvider.prepare_input_content(message, Pincer.Channels.TestAdapter)

      assert Enum.any?(parts, &(&1["type"] == "text" and &1["text"] == "summarise this"))
      assert Enum.any?(parts, &(&1["type"] == "attachment_ref"))
    end

    test "reports a message with neither text nor attachment as empty" do
      assert :empty =
               UpdatesProvider.prepare_input_content(%{}, Pincer.Channels.TestAdapter)
    end
  end

  test "loads persisted offset on boot and persists the next offset after polling", %{
    offset_path: offset_path
  } do
    File.write!(offset_path, "42\n")

    APIMock
    |> expect(:get_updates, fn opts ->
      assert opts[:offset] == 42
      assert opts[:timeout] == 5
      {:ok, [%{update_id: 44}]}
    end)

    pid = start_supervised!({UpdatesProvider, [offset_path: offset_path]})
    allow(APIMock, self(), pid)

    assert %{offset: 42} = :sys.get_state(pid)

    send(pid, :poll)

    # :sys.get_state/1 is synchronous and drains the mailbox (processing :poll first).
    assert %{offset: 45} = :sys.get_state(pid)
    assert File.read!(offset_path) == "45\n"
  end

  # SPR-047: flood of malformed callbacks must not crash the poller
  test "process stays alive after flood of malformed callback_query updates", %{
    offset_path: offset_path
  } do
    # Build 30 malformed callback_query updates (no message, no chat_id, no data)
    malformed_updates =
      for i <- 1..30 do
        %{
          update_id: 1000 + i,
          callback_query: %{id: "cb_#{i}", from: %{id: 99}, data: nil, message: nil}
        }
      end

    APIMock
    |> expect(:get_updates, fn _opts -> {:ok, malformed_updates} end)

    pid = start_supervised!({UpdatesProvider, [offset_path: offset_path]})
    allow(APIMock, self(), pid)

    log =
      capture_log(fn ->
        send(pid, :poll)
        # Drain the mailbox synchronously so the log emits inside capture_log.
        _ = :sys.get_state(pid)
      end)

    assert Process.alive?(pid), "UpdatesProvider must remain alive after malformed callbacks"
    assert log =~ "Ignoring malformed callback query"
    # Offset should advance past the last update
    assert %{offset: 1031} = :sys.get_state(pid)
  end

  # E2-04: one update whose processing raises does not hold the others back, and the
  # offset still moves past every update of the batch.
  test "an update that raises is logged by update_id and skipped", %{offset_path: offset_path} do
    test_pid = self()

    updates =
      for {id, chat_id} <- [{501, 71}, {502, 666}, {503, 73}] do
        %{
          update_id: id,
          callback_query: %{
            id: "cb#{id}",
            data: "show_menu",
            message: %{message_id: 1, chat: %{id: chat_id, type: "group"}}
          }
        }
      end

    APIMock
    |> expect(:get_updates, fn _opts -> {:ok, updates} end)
    |> stub(:send_message, fn
      666, _text, _opts ->
        raise "boom on 666"

      chat_id, _text, _opts ->
        send(test_pid, {:menu_sent, chat_id})
        {:ok, %{message_id: 2}}
    end)

    pid = start_supervised!({UpdatesProvider, [offset_path: offset_path]})
    allow(APIMock, self(), pid)

    log =
      capture_log(fn ->
        send(pid, :poll)
        _ = :sys.get_state(pid)
      end)

    assert_received {:menu_sent, 71}
    assert_received {:menu_sent, 73}
    assert log =~ "502"
    assert log =~ "boom on 666"
    assert %{offset: 504, failures: 0} = :sys.get_state(pid)
    assert File.read!(offset_path) == "504\n"
  end

  test "the offset moves past the highest update_id, whatever the batch ends with", %{
    offset_path: offset_path
  } do
    APIMock
    |> expect(:get_updates, fn _opts -> {:ok, [%{update_id: 601}, %{update_id: 602}, %{}]} end)

    pid = start_supervised!({UpdatesProvider, [offset_path: offset_path]})
    allow(APIMock, self(), pid)

    capture_log(fn ->
      send(pid, :poll)
      _ = :sys.get_state(pid)
    end)

    assert %{offset: 603} = :sys.get_state(pid)
  end

  # SPR-047: polling error increments failure counter, success resets it
  test "failure counter increments on error and resets on success", %{
    offset_path: offset_path
  } do
    APIMock
    |> expect(:get_updates, fn _opts -> {:error, :timeout} end)
    |> expect(:get_updates, fn _opts -> {:ok, [%{update_id: 10}]} end)

    pid = start_supervised!({UpdatesProvider, [offset_path: offset_path]})
    allow(APIMock, self(), pid)

    send(pid, :poll)
    assert %{failures: 1} = :sys.get_state(pid)

    send(pid, :poll)
    assert %{failures: 0} = :sys.get_state(pid)
  end

  # SPR-047: offset does not advance when poll returns an error
  test "offset unchanged when polling returns error", %{offset_path: offset_path} do
    File.write!(offset_path, "10\n")

    APIMock
    |> expect(:get_updates, fn _opts -> {:error, :econnrefused} end)

    pid = start_supervised!({UpdatesProvider, [offset_path: offset_path]})
    allow(APIMock, self(), pid)

    send(pid, :poll)

    assert %{offset: 10} = :sys.get_state(pid)
  end
end
