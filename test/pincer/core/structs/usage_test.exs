defmodule Pincer.Core.Structs.UsageTest do
  use ExUnit.Case, async: true

  alias PincerPorts.Structs.Usage

  describe "normalize/1" do
    test "returns zeroed struct for nil and non-map inputs" do
      assert Usage.normalize(nil) == %Usage{
               prompt_tokens: 0,
               completion_tokens: 0,
               total_tokens: 0
             }

      assert Usage.normalize(:invalid) == %Usage{
               prompt_tokens: 0,
               completion_tokens: 0,
               total_tokens: 0
             }
    end

    test "normalizes string-keyed OpenAI usage maps and computes total when omitted" do
      assert Usage.normalize(%{"prompt_tokens" => 12, "completion_tokens" => 34}) == %Usage{
               prompt_tokens: 12,
               completion_tokens: 34,
               total_tokens: 46
             }
    end

    test "normalizes atom-keyed usage maps and preserves explicit total" do
      assert Usage.normalize(%{prompt_tokens: 10, completion_tokens: 5, total_tokens: 15}) ==
               %Usage{prompt_tokens: 10, completion_tokens: 5, total_tokens: 15}
    end

    test "normalizes Anthropic input_tokens and output_tokens keys" do
      assert Usage.normalize(%{"input_tokens" => 20, "output_tokens" => 8}) == %Usage{
               prompt_tokens: 20,
               completion_tokens: 8,
               total_tokens: 28
             }
    end

    test "preserves total-only payloads" do
      assert Usage.normalize(%{"total_tokens" => 42}) == %Usage{
               prompt_tokens: 0,
               completion_tokens: 0,
               total_tokens: 42
             }
    end

    test "clamps negative values and handles string numbers" do
      assert Usage.normalize(%{"prompt_tokens" => -5, "completion_tokens" => "14"}) == %Usage{
               prompt_tokens: 0,
               completion_tokens: 14,
               total_tokens: 14
             }
    end

    test "re-normalizes an existing Usage struct cleanly" do
      raw = %Usage{prompt_tokens: 3, completion_tokens: 4, total_tokens: 0}

      assert Usage.normalize(raw) == %Usage{
               prompt_tokens: 3,
               completion_tokens: 4,
               total_tokens: 7
             }
    end

    test "normalizes OpenAI/OpenRouter/Groq prompt_tokens_details.cached_tokens" do
      assert Usage.normalize(%{
               "prompt_tokens" => 1_000,
               "completion_tokens" => 50,
               "prompt_tokens_details" => %{"cached_tokens" => 850}
             }) == %Usage{
               prompt_tokens: 1_000,
               completion_tokens: 50,
               total_tokens: 1_050,
               cache_read_tokens: 850,
               cache_creation_tokens: 0
             }

      assert Usage.normalize(%{
               prompt_tokens: 500,
               completion_tokens: 20,
               input_tokens_details: %{cached_tokens: 400}
             }) == %Usage{
               prompt_tokens: 500,
               completion_tokens: 20,
               total_tokens: 520,
               cache_read_tokens: 400,
               cache_creation_tokens: 0
             }
    end

    test "normalizes DeepSeek prompt_cache_hit_tokens and Gemini cached_content_token_count" do
      assert Usage.normalize(%{
               "prompt_tokens" => 800,
               "completion_tokens" => 40,
               "prompt_cache_hit_tokens" => 720
             }) == %Usage{
               prompt_tokens: 800,
               completion_tokens: 40,
               total_tokens: 840,
               cache_read_tokens: 720,
               cache_creation_tokens: 0
             }

      assert Usage.normalize(%{
               "prompt_tokens" => 600,
               "completion_tokens" => 30,
               "cached_content_token_count" => 500
             }) == %Usage{
               prompt_tokens: 600,
               completion_tokens: 30,
               total_tokens: 630,
               cache_read_tokens: 500,
               cache_creation_tokens: 0
             }
    end

    test "normalizes Anthropic cache_read_input_tokens and cache_creation_input_tokens into prompt_tokens" do
      anthropic_raw = %{
        "input_tokens" => 100,
        "output_tokens" => 20,
        "cache_read_input_tokens" => 900,
        "cache_creation_input_tokens" => 50
      }

      normalized = Usage.normalize(anthropic_raw)

      assert normalized == %Usage{
               prompt_tokens: 1_050,
               completion_tokens: 20,
               total_tokens: 1_070,
               cache_read_tokens: 900,
               cache_creation_tokens: 50
             }

      # Re-normalizing struct or persisted map must be idempotent (no double-counting).
      assert Usage.normalize(normalized) == normalized
      assert Usage.normalize(Usage.to_map(normalized)) == normalized
    end
  end

  describe "normalize_optional/1" do
    test "keeps nil as nil" do
      assert Usage.normalize_optional(nil) == nil
    end

    test "normalizes maps to Usage struct" do
      assert Usage.normalize_optional(%{"prompt_tokens" => 7, "completion_tokens" => 3}) ==
               %Usage{prompt_tokens: 7, completion_tokens: 3, total_tokens: 10}
    end
  end

  describe "add/2 and to_map/1" do
    test "adds two Usage structs including cache fields and serializes to string-keyed map" do
      a =
        Usage.new(
          prompt_tokens: 100,
          completion_tokens: 5,
          cache_read_tokens: 80,
          cache_creation_tokens: 10
        )

      b =
        Usage.new(%{
          "prompt_tokens" => 40,
          "completion_tokens" => 6,
          "cache_read_tokens" => 20,
          "cache_creation_tokens" => 5
        })

      sum = Usage.add(a, b)

      assert sum == %Usage{
               prompt_tokens: 140,
               completion_tokens: 11,
               total_tokens: 151,
               cache_read_tokens: 100,
               cache_creation_tokens: 15
             }

      assert Usage.to_map(sum) == %{
               "prompt_tokens" => 140,
               "completion_tokens" => 11,
               "total_tokens" => 151,
               "cache_read_tokens" => 100,
               "cache_creation_tokens" => 15
             }
    end
  end

  describe "cache_hit_ratio/1 and cache_hit_percent/1" do
    test "returns 0.0 and 0 when prompt_tokens or cache_read_tokens is 0" do
      assert Usage.cache_hit_ratio(%Usage{}) == 0.0
      assert Usage.cache_hit_percent(%Usage{}) == 0
      assert Usage.cache_hit_ratio(%Usage{prompt_tokens: 100, cache_read_tokens: 0}) == 0.0
      assert Usage.cache_hit_percent(%Usage{prompt_tokens: 100, cache_read_tokens: 0}) == 0
    end

    test "computes ratio and rounded percent and clamps to 1.0 / 100" do
      u = %Usage{prompt_tokens: 1_000, cache_read_tokens: 900}
      assert_in_delta Usage.cache_hit_ratio(u), 0.9, 1.0e-6
      assert Usage.cache_hit_percent(u) == 90

      clamped = %Usage{prompt_tokens: 100, cache_read_tokens: 150}
      assert Usage.cache_hit_ratio(clamped) == 1.0
      assert Usage.cache_hit_percent(clamped) == 100
    end
  end
end
