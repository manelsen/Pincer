defmodule Pincer.LLM.Providers.OpenAITest do
  use ExUnit.Case, async: true

  alias Pincer.LLM.Providers.{OpenAI, OpenAICompat}

  describe "prompt_cache_key (E3-03)" do
    test "normalize_config/1 enables prompt_cache_key by default and respects opt-out" do
      assert OpenAI.normalize_config(%{api_key: "sk-test"})[:prompt_cache_key] == true

      assert OpenAI.normalize_config(%{api_key: "sk-test", prompt_cache_key: false})[
               :prompt_cache_key
             ] == false
    end

    test "build_stream_body/4 includes prompt_cache_key when session_id is present" do
      config = OpenAI.normalize_config(%{api_key: "sk-test", session_id: "sess_42"})

      body =
        OpenAI.build_stream_body(
          [%{"role" => "user", "content" => "hello"}],
          "gpt-6.2-sol",
          [],
          config
        )

      assert body[:prompt_cache_key] == "pincer:sess_42"
    end

    test "build_stream_body/4 omits prompt_cache_key when opted out or without session_id" do
      opt_out =
        OpenAI.normalize_config(%{
          api_key: "sk-test",
          session_id: "sess_42",
          prompt_cache_key: false
        })

      no_session = OpenAI.normalize_config(%{api_key: "sk-test"})

      refute Map.has_key?(
               OpenAI.build_stream_body(
                 [%{"role" => "user", "content" => "hi"}],
                 "gpt-6.2-sol",
                 [],
                 opt_out
               ),
               :prompt_cache_key
             )

      refute Map.has_key?(
               OpenAI.build_stream_body(
                 [%{"role" => "user", "content" => "hi"}],
                 "gpt-6.2-sol",
                 [],
                 no_session
               ),
               :prompt_cache_key
             )
    end

    test "chat path via OpenAICompat.build_request_body/5 includes prompt_cache_key" do
      config = OpenAI.normalize_config(%{api_key: "sk-test", session_id: "sess_99"})

      body =
        OpenAICompat.build_request_body(
          [%{"role" => "user", "content" => "hello"}],
          "gpt-6.2-sol",
          [],
          config,
          false
        )

      assert body[:prompt_cache_key] == "pincer:sess_99"
    end
  end
end
