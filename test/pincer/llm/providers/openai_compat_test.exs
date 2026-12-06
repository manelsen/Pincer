defmodule Pincer.LLM.Providers.OpenAICompatTest do
  # async: false because one test temporarily changes the global Logger level to :debug
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Pincer.LLM.Providers.OpenAICompat
  alias Req.Response

  describe "build_request_body/5 token budget" do
    test "injects explicit max_tokens with context-aware clamp" do
      messages = [%{"role" => "user", "content" => String.duplicate("a", 6_000)}]

      body =
        OpenAICompat.build_request_body(
          messages,
          "test-model",
          [],
          %{
            context_window: 2_000,
            context_reserve_tokens: 200,
            default_max_tokens: 4_096
          },
          false
        )

      assert body[:max_tokens] > 0
      assert body[:max_tokens] <= 300
    end

    test "prefers max_completion_tokens when configured and clamps safely" do
      messages = [%{"role" => "user", "content" => String.duplicate("b", 6_000)}]

      body =
        OpenAICompat.build_request_body(
          messages,
          "test-model",
          [],
          %{
            context_window: 2_000,
            context_reserve_tokens: 200,
            max_completion_tokens: 999
          },
          false
        )

      assert body[:max_completion_tokens] > 0
      assert body[:max_completion_tokens] <= 300
      refute Map.has_key?(body, :max_tokens)
    end
  end

  describe "message_to_stream_chunks/1" do
    test "omits synthetic content when tool calls are present" do
      chunks =
        OpenAICompat.message_to_stream_chunks(%{
          "role" => "assistant",
          "content" => "ok",
          "tool_calls" => [
            %{
              "id" => "call_1",
              "function" => %{"name" => "tool_a", "arguments" => "{\"k\":1}"}
            }
          ]
        })

      assert is_list(chunks)
      assert get_in(chunks, [Access.at(0), "choices", Access.at(0), "delta", "content"]) == nil

      assert get_in(chunks, [
               Access.at(0),
               "choices",
               Access.at(0),
               "delta",
               "tool_calls",
               Access.at(0),
               "function",
               "name"
             ]) == "tool_a"
    end

    test "keeps content when no tool calls are present" do
      chunks =
        OpenAICompat.message_to_stream_chunks(%{
          "role" => "assistant",
          "content" => "ok"
        })

      assert get_in(chunks, [Access.at(0), "choices", Access.at(0), "delta", "content"]) == "ok"
    end
  end

  describe "handle_response provider errors" do
    test "normalizes provider error payloads instead of flagging unexpected format" do
      response = %Response{
        status: 200,
        body: %{"error" => %{"code" => 400, "message" => "Provider returned error"}}
      }

      assert {:error, {:provider_error, 400, "Provider returned error"}} =
               OpenAICompat.handle_response(response)
    end
  end

  describe "handle_response reasoning preservation" do
    setup do
      # The "logs raw provider payload" test uses Logger.debug; lower the level so
      # capture_log can intercept debug messages without altering global state permanently.
      original_level = Logger.level()
      Logger.configure(level: :debug)

      on_exit(fn ->
        Logger.configure(level: original_level)
      end)

      :ok
    end

    test "preserves reasoning_content in synthetic stream responses" do
      response = %Response{
        status: 200,
        body: %{
          "choices" => [
            %{
              "message" => %{
                "role" => "assistant",
                "content" => nil,
                "reasoning_content" => "Vou responder em portugues."
              }
            }
          ],
          "usage" => %{"total_tokens" => 42}
        }
      }

      assert {:ok, message, %{"total_tokens" => 42}} = OpenAICompat.handle_response(response)

      assert message["content"] ==
               "<thinking>\nVou responder em portugues.\n</thinking>\n\n"

      chunks = OpenAICompat.message_to_stream_chunks(message)

      assert get_in(chunks, [Access.at(0), "choices", Access.at(0), "delta", "content"]) ==
               "<thinking>\nVou responder em portugues.\n</thinking>\n\n"
    end

    test "logs raw provider payload before normalization when opted in" do
      original_flag = Application.get_env(:pincer, :log_raw_llm_payloads, :__unset__)
      original_level = Logger.level()
      Application.put_env(:pincer, :log_raw_llm_payloads, true)
      Logger.configure(level: :debug)

      on_exit(fn ->
        Logger.configure(level: original_level)

        case original_flag do
          :__unset__ -> Application.delete_env(:pincer, :log_raw_llm_payloads)
          val -> Application.put_env(:pincer, :log_raw_llm_payloads, val)
        end
      end)

      response = %Response{
        status: 200,
        body: %{"choices" => [%{"message" => %{"content" => "oi"}}]}
      }

      log =
        capture_log(fn ->
          assert {:ok, %{"content" => "oi"}, nil} = OpenAICompat.handle_response(response)
        end)

      assert log =~ "[LLM RAW][openai_compat] status=200 body="
      assert log =~ "\"content\" => \"oi\""
    end
  end

  describe "prompt_cache_key (E3-03)" do
    test "emits prompt_cache_key when enabled with session_id" do
      body =
        OpenAICompat.build_request_body(
          [%{"role" => "user", "content" => "hi"}],
          "gpt-6.2-sol",
          [],
          %{prompt_cache_key: true, session_id: "telegram_123"},
          false
        )

      assert body[:prompt_cache_key] == "pincer:telegram_123"
    end

    test "emits explicit string prompt_cache_key when provided" do
      body =
        OpenAICompat.build_request_body(
          [%{"role" => "user", "content" => "hi"}],
          "gpt-6.2-sol",
          [],
          %{prompt_cache_key: "custom-key"},
          false
        )

      assert body[:prompt_cache_key] == "custom-key"
    end

    test "omits prompt_cache_key for strict OpenAI-compat providers when absent or false" do
      for cfg <- [
            %{session_id: "telegram_123"},
            %{prompt_cache_key: false, session_id: "telegram_123"}
          ] do
        body =
          OpenAICompat.build_request_body(
            [%{"role" => "user", "content" => "hi"}],
            "llama-3.3-70b",
            [],
            cfg,
            false
          )

        refute Map.has_key?(body, :prompt_cache_key)
      end
    end

    test "omits prompt_cache_key when enabled but session_id is missing or empty" do
      for cfg <- [%{prompt_cache_key: true}, %{prompt_cache_key: true, session_id: ""}] do
        body =
          OpenAICompat.build_request_body(
            [%{"role" => "user", "content" => "hi"}],
            "gpt-6.2-sol",
            [],
            cfg,
            false
          )

        refute Map.has_key?(body, :prompt_cache_key)
      end
    end
  end
end
