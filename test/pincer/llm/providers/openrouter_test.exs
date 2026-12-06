defmodule Pincer.LLM.Providers.OpenRouterTest do
  use ExUnit.Case, async: true

  alias Pincer.LLM.Providers.OpenRouter

  defp count_cache_control(term) when is_map(term) do
    own =
      if Map.has_key?(term, :cache_control) or Map.has_key?(term, "cache_control"), do: 1, else: 0

    own + Enum.reduce(Map.values(term), 0, fn v, acc -> acc + count_cache_control(v) end)
  end

  defp count_cache_control(list) when is_list(list) do
    Enum.reduce(list, 0, fn item, acc -> acc + count_cache_control(item) end)
  end

  defp count_cache_control(_), do: 0

  describe "apply_prompt_cache_breakpoints/3 (E3-02)" do
    test "marks system and penultimate non-system message for anthropic/* models by default" do
      messages = [
        %{"role" => "system", "content" => "You are Pincer."},
        %{"role" => "user", "content" => "first question"},
        %{"role" => "assistant", "content" => "first answer"},
        %{"role" => "user", "content" => "second question"}
      ]

      marked =
        OpenRouter.apply_prompt_cache_breakpoints(messages, "anthropic/claude-sonnet-4", %{})

      [sys, m1, m2, m3] = marked

      assert sys["content"] == [
               %{
                 "type" => "text",
                 "text" => "You are Pincer.",
                 "cache_control" => %{"type" => "ephemeral"}
               }
             ]

      assert m1["content"] == "first question"

      assert m2["content"] == [
               %{
                 "type" => "text",
                 "text" => "first answer",
                 "cache_control" => %{"type" => "ephemeral"}
               }
             ]

      assert m3["content"] == "second question"
      assert count_cache_control(marked) == 2
      assert count_cache_control(marked) <= 4
    end

    test "leaves messages untouched for non-allowlisted models" do
      messages = [
        %{"role" => "system", "content" => "You are Pincer."},
        %{"role" => "user", "content" => "q1"},
        %{"role" => "assistant", "content" => "a1"},
        %{"role" => "user", "content" => "q2"}
      ]

      for model <- ["openai/gpt-4o", "meta-llama/llama-3.3-70b", "openrouter/free"] do
        result = OpenRouter.apply_prompt_cache_breakpoints(messages, model, %{})
        assert result == messages
        assert count_cache_control(result) == 0
      end
    end

    test "honors prompt_caching: false opt-out even for anthropic/* models" do
      messages = [
        %{"role" => "system", "content" => "You are Pincer."},
        %{"role" => "user", "content" => "q1"},
        %{"role" => "assistant", "content" => "a1"},
        %{"role" => "user", "content" => "q2"}
      ]

      assert OpenRouter.apply_prompt_cache_breakpoints(
               messages,
               "anthropic/claude-sonnet-4",
               %{prompt_caching: false}
             ) == messages

      assert OpenRouter.apply_prompt_cache_breakpoints(
               messages,
               "anthropic/claude-sonnet-4",
               %{"prompt_caching" => false}
             ) == messages
    end

    test "honors custom prompt_cache_models allowlist" do
      messages = [
        %{"role" => "system", "content" => "Sys"},
        %{"role" => "user", "content" => "q1"}
      ]

      marked =
        OpenRouter.apply_prompt_cache_breakpoints(
          messages,
          "google/gemini-2.5-pro",
          %{prompt_cache_models: ["anthropic/", "google/gemini"]}
        )

      assert count_cache_control(marked) == 1
    end
  end
end
