defmodule Pincer.LLM.Providers.AnthropicTest do
  use ExUnit.Case, async: true

  alias Pincer.LLM.Providers.Anthropic

  test "config[:thinking_level] = medium sets thinking in body (mock fallback without api key)" do
    assert {:ok, %{"role" => "assistant", "content" => content}, nil} =
             Anthropic.chat_completion(
               [%{"role" => "user", "content" => "Hello"}],
               "claude-sonnet-5-5",
               %{thinking_level: "medium"},
               []
             )

    assert content =~ "Configure your Anthropic API Key"
  end

  test "list_models/1 falls back to current Claude 5.5 / Fable 5.2 IDs when api_key is absent" do
    assert {:ok, ["claude-sonnet-5-5", "claude-opus-5-5", "claude-fable-5-2", "claude-haiku-5-5"]} =
             Anthropic.list_models(%{})
  end

  test "list_models/1 queries native /v1/models endpoint with x-api-key and anthropic-version" do
    parent = self()

    {:ok, listen_sock} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen_sock)

    payload =
      Jason.encode!(%{
        "data" => [
          %{"id" => "claude-sonnet-5-5"},
          %{"id" => "claude-opus-5-5"}
        ]
      })

    Task.start_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listen_sock, 5_000)
      {:ok, request} = :gen_tcp.recv(sock, 0, 5_000)
      send(parent, {:anthropic_models_request, request})

      response =
        "HTTP/1.1 200 OK\r\n" <>
          "content-type: application/json\r\n" <>
          "content-length: #{byte_size(payload)}\r\n" <>
          "connection: close\r\n\r\n" <>
          payload

      :gen_tcp.send(sock, response)
      :gen_tcp.close(sock)
      :gen_tcp.close(listen_sock)
    end)

    assert {:ok, ["claude-sonnet-5-5", "claude-opus-5-5"]} =
             Anthropic.list_models(%{
               api_key: "sk-ant-test",
               models_url: "http://127.0.0.1:#{port}/v1/models"
             })

    assert_receive {:anthropic_models_request, request}
    assert request =~ "GET /v1/models HTTP/1.1"
    assert String.downcase(request) =~ "x-api-key: sk-ant-test"
    assert String.downcase(request) =~ "anthropic-version: 2023-06-01"
  end

  describe "build_request_body/4 prompt caching breakpoints (E3-01)" do
    defp count_cache_control(term) when is_map(term) do
      own =
        if Map.has_key?(term, :cache_control) or Map.has_key?(term, "cache_control"),
          do: 1,
          else: 0

      own + Enum.reduce(Map.values(term), 0, fn v, acc -> acc + count_cache_control(v) end)
    end

    defp count_cache_control(list) when is_list(list) do
      Enum.reduce(list, 0, fn item, acc -> acc + count_cache_control(item) end)
    end

    defp count_cache_control(_), do: 0

    test "emits <= 4 cache_control breakpoints on system, last tool, and penultimate message" do
      messages = [
        %{"role" => "system", "content" => "You are Pincer."},
        %{"role" => "user", "content" => "first question"},
        %{"role" => "assistant", "content" => "first answer"},
        %{"role" => "user", "content" => "second question"}
      ]

      tools = [
        %{"function" => %{"name" => "alpha", "description" => "A", "parameters" => %{}}},
        %{"function" => %{"name" => "beta", "description" => "B", "parameters" => %{}}}
      ]

      body = Anthropic.build_request_body(messages, "claude-sonnet-5-5", tools, %{})

      assert body.system == [
               %{type: "text", text: "You are Pincer.", cache_control: %{type: "ephemeral"}}
             ]

      [first_tool, last_tool] = body.tools
      refute Map.has_key?(first_tool, :cache_control)
      assert last_tool.cache_control == %{type: "ephemeral"}

      [m1, m2, m3] = body.messages
      assert m1["content"] == "first question"

      assert m2["content"] == [
               %{
                 "type" => "text",
                 "text" => "first answer",
                 "cache_control" => %{"type" => "ephemeral"}
               }
             ]

      assert m3["content"] == "second question"
      assert count_cache_control(body) == 3
      assert count_cache_control(body) <= 4
    end

    test "attaches rolling cache_control to last block when penultimate message has list content" do
      messages = [
        %{"role" => "system", "content" => "Sys"},
        %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => "part 1"},
            %{"type" => "text", "text" => "part 2"}
          ]
        },
        %{"role" => "assistant", "content" => ""},
        %{"role" => "user", "content" => "latest"}
      ]

      body = Anthropic.build_request_body(messages, "claude-sonnet-5-5", [], %{})

      [m1, m2, m3] = body.messages
      # m2 has empty content so breakpoint falls back to m1's last block
      assert List.last(m1["content"])["cache_control"] == %{"type" => "ephemeral"}
      assert m2["content"] == ""
      assert m3["content"] == "latest"
      assert count_cache_control(body) == 2
    end

    test "omits all cache_control fields and keeps string system when prompt_caching: false" do
      messages = [
        %{"role" => "system", "content" => "You are Pincer."},
        %{"role" => "user", "content" => "q1"},
        %{"role" => "assistant", "content" => "a1"},
        %{"role" => "user", "content" => "q2"}
      ]

      tools = [
        %{"function" => %{"name" => "alpha", "description" => "A", "parameters" => %{}}}
      ]

      body =
        Anthropic.build_request_body(messages, "claude-sonnet-5-5", tools, %{
          prompt_caching: false
        })

      assert body.system == "You are Pincer."
      assert count_cache_control(body) == 0
    end
  end
end
