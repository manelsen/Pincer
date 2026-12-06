defmodule Pincer.Core.Executor.EpochCompactionPolicyTest do
  use ExUnit.Case, async: true

  alias Pincer.Core.Executor.EpochCompactionPolicy

  describe "resolve_context_window/1" do
    test "returns positive integer from atom key :context_window" do
      assert EpochCompactionPolicy.resolve_context_window(%{context_window: 200_000}) == 200_000
    end

    test "returns positive integer from string key \"context_window\"" do
      assert EpochCompactionPolicy.resolve_context_window(%{"context_window" => 64_000}) == 64_000
    end

    test "falls back to 128_000 when missing, nil, or non-positive" do
      assert EpochCompactionPolicy.resolve_context_window(%{}) == 128_000
      assert EpochCompactionPolicy.resolve_context_window(nil) == 128_000
      assert EpochCompactionPolicy.resolve_context_window(%{context_window: 0}) == 128_000
      assert EpochCompactionPolicy.resolve_context_window(%{context_window: -100}) == 128_000
    end
  end

  describe "watermarks/2" do
    test "computes 65% high and 30% low watermarks for a 10_000 token window" do
      assert %{high: 6_500, low: 3_000} = EpochCompactionPolicy.watermarks(10_000)
    end

    test "caps high watermark at max_epoch_tokens (64_000) and scales low proportionally" do
      assert %{high: 64_000, low: 29_538} = EpochCompactionPolicy.watermarks(200_000)
    end

    test "applies safe_limit_scale with 1_000/500 floor" do
      assert %{high: 1_000, low: 500} =
               EpochCompactionPolicy.watermarks(10_000, safe_limit_scale: 0.15)
    end

    test "honors custom watermark options" do
      assert %{high: 16_000, low: 8_000} =
               EpochCompactionPolicy.watermarks(100_000,
                 max_epoch_tokens: 16_000,
                 high_watermark_ratio: 0.80,
                 low_watermark_ratio: 0.40
               )
    end
  end

  describe "config/config.exs provider context_window defaults" do
    test "every configured provider declares a positive integer context_window" do
      config = Config.Reader.read!("config/config.exs", env: :dev)
      providers = config[:pincer][:llm_providers]

      assert is_map(providers)
      assert map_size(providers) > 0

      for {name, provider_cfg} <- providers do
        window = Map.get(provider_cfg, :context_window)

        assert is_integer(window) and window > 0,
               "expected provider #{inspect(name)} to declare positive integer :context_window, got: #{inspect(window)}"
      end
    end
  end

  describe "apply/2" do
    test "returns {:unchanged, history} below high watermark even with > 15 messages and old tool outputs" do
      system = %{"role" => "system", "content" => "You are a helpful assistant."}

      turns =
        for i <- 1..10, reduce: [] do
          acc ->
            acc ++
              [
                %{"role" => "user", "content" => "user #{i}"},
                %{"role" => "tool", "content" => String.duplicate("x", 1_500)},
                %{"role" => "assistant", "content" => "assistant #{i}"}
              ]
        end

      history = [system | turns]
      assert length(history) > 15

      assert {:unchanged, ^history} =
               EpochCompactionPolicy.apply(history, context_window: 128_000)
    end

    test "compacts to <= low watermark when crossing high watermark, pruning old tools and stripping old <turn_context>" do
      system = %{"role" => "system", "content" => "You are a helpful assistant."}
      filler = String.duplicate("word ", 1_200)

      history = [
        system,
        %{
          "role" => "user",
          "content" =>
            "<turn_context>\nCURRENT TIME: 2026-12-06 10:00Z\n</turn_context>\n\nold 1 #{filler}"
        },
        %{"role" => "tool", "content" => String.duplicate("t", 8_000)},
        %{"role" => "assistant", "content" => "reply 1 #{filler}"},
        %{
          "role" => "user",
          "content" =>
            "<turn_context>\nCURRENT TIME: 2026-12-06 10:01Z\n</turn_context>\n\nold 2 #{filler}"
        },
        %{"role" => "assistant", "content" => "reply 2 #{filler}"},
        %{
          "role" => "user",
          "content" =>
            "<turn_context>\nCURRENT TIME: 2026-12-06 10:02Z\n</turn_context>\n\nlatest question"
        }
      ]

      assert {:compacted, compacted} =
               EpochCompactionPolicy.apply(history, context_window: 10_000)

      assert hd(compacted) == system
      assert List.last(compacted)["content"] =~ "latest question"
      assert List.last(compacted)["content"] =~ "<turn_context>"

      older_users =
        compacted
        |> Enum.drop(1)
        |> Enum.drop(-1)
        |> Enum.filter(&(&1["role"] == "user"))

      for msg <- older_users do
        refute String.contains?(msg["content"], "<turn_context>")
      end

      # Subsequent turn after compaction stays unchanged
      next_history =
        compacted ++
          [
            %{"role" => "assistant", "content" => "short reply"},
            %{"role" => "user", "content" => "next short question"}
          ]

      assert {:unchanged, ^next_history} =
               EpochCompactionPolicy.apply(next_history, context_window: 10_000)
    end

    test "forces compaction when safe_limit_scale < 1.0" do
      system = %{"role" => "system", "content" => "You are a bot."}
      filler = String.duplicate("alpha ", 300)

      history =
        [system] ++
          Enum.map(1..6, fn i -> %{"role" => "user", "content" => "m#{i} #{filler}"} end)

      assert {:compacted, compacted} =
               EpochCompactionPolicy.apply(history,
                 context_window: 10_000,
                 safe_limit_scale: 0.15
               )

      assert hd(compacted) == system
      assert length(compacted) < length(history)
      assert List.last(compacted)["content"] =~ "m6"
    end
  end
end
