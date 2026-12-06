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
end
