defmodule Pincer.Core.Project.ProjectRouterTest do
  use ExUnit.Case, async: true
  alias Pincer.Core.Project.Store
  alias Pincer.Core.Project.ProjectRouter

  describe "parse/1" do
    test "correctly parses /project start" do
      assert {:ok, :start, "Build a bot"} = ProjectRouter.parse("/project start Build a bot")
    end

    test "correctly parses /project approve" do
      assert {:ok, :approve, "p-123"} = ProjectRouter.parse("/project approve p-123")
    end

    test "correctly parses /project pause" do
      assert {:ok, :pause, "p-123"} = ProjectRouter.parse("/project pause p-123")
    end

    test "correctly parses /project modify" do
      assert {:ok, :modify, {"p-123", "Task 1\nTask 2"}} =
               ProjectRouter.parse("/project modify p-123 Task 1\nTask 2")
    end

    test "correctly parses project list and status" do
      assert {:ok, :list, nil} = ProjectRouter.parse("/project list")
      assert {:ok, :project_status, "p-123"} = ProjectRouter.parse("/project status p-123")
    end

    test "returns error for unknown command" do
      assert :error = ProjectRouter.parse("/project destroy everything")
    end
  end

  describe "project/2 channel commands" do
    test "renders durable project list as a string" do
      session_id = "router_list_#{System.unique_integer([:positive])}"
      id = "p-router-#{System.unique_integer([:positive])}"

      assert :ok =
               Store.save(%{
                 id: id,
                 session_id: session_id,
                 kind: "server",
                 status: :paused,
                 payload: %{objective: "Router test project"}
               })

      on_exit(fn -> Store.delete(id) end)

      response = ProjectRouter.project(session_id, "list")
      assert is_binary(response)
      assert response =~ id
      assert response =~ "paused"
      assert response =~ "Router test project"
    end
  end

  describe "format_usage_line/1" do
    test "omits cache suffix when cache_read_tokens is 0" do
      usage = %PincerPorts.Structs.Usage{prompt_tokens: 100, completion_tokens: 50}
      assert ProjectRouter.format_usage_line(usage) == "Tokens this session: 100 in · 50 out"
    end

    test "includes cache hit percent and read count when cache_read_tokens > 0" do
      usage = %PincerPorts.Structs.Usage{
        prompt_tokens: 1_000,
        completion_tokens: 50,
        cache_read_tokens: 900
      }

      assert ProjectRouter.format_usage_line(usage) ==
               "Tokens this session: 1000 in · 50 out · cache 90% (900 read)"
    end

    test "omits cache suffix when prompt_tokens is 0 even if cache_read_tokens > 0" do
      usage = %PincerPorts.Structs.Usage{
        prompt_tokens: 0,
        completion_tokens: 10,
        cache_read_tokens: 50
      }

      assert ProjectRouter.format_usage_line(usage) == "Tokens this session: 0 in · 10 out"
    end
  end
end
