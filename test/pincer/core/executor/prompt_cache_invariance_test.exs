defmodule Pincer.Core.Executor.PromptCacheInvarianceTest do
  @moduledoc """
  Prefix KV-cache invariance contract for prompt assembly and session history.

  Active invariants assert properties that must never regress. Known-gap tests
  assert the exact current divergence tracked by follow-up epics (#173 E1,
  #174 E2) so the contract fails as soon as a gap is closed, forcing each check
  to tighten to strict `:identical` prefix invariance.
  """
  use ExUnit.Case, async: true

  alias Pincer.Adapters.NativeToolRegistry
  alias Pincer.Core.AgentPaths
  alias Pincer.Core.Executor
  alias Pincer.Core.Executor.PromptAssembly
  alias Pincer.Core.Session.Server, as: SessionServer

  defmodule EmptyStorage do
    def list_recent_learnings(_limit), do: []
  end

  defmodule EmptyRecall do
    def build(_history, _opts), do: %{prompt_block: ""}
  end

  defmodule StubLLMConfig do
    def provider_config(_provider), do: nil
  end

  defmodule RecordingToolRegistry do
    @behaviour Pincer.Ports.ToolRegistry

    @impl true
    def list_tools do
      [
        %{
          "type" => "function",
          "function" => %{
            "name" => "lookup_fact",
            "description" => "Returns a deterministic fact",
            "parameters" => %{"type" => "object", "properties" => %{}}
          }
        }
      ]
    end

    @impl true
    def execute_tool("lookup_fact", _args, _ctx), do: {:ok, "Fact: Elixir runs on BEAM."}
  end

  defmodule RecordingToolLLM do
    @behaviour Pincer.Ports.LLM

    @impl true
    def chat_completion(_messages, _opts), do: {:error, :not_implemented}

    @impl true
    def stream_completion(messages, opts) do
      if recorder = Process.get(:prompt_cache_recorder) do
        send(recorder, {:llm_request, messages, Keyword.get(opts, :tools, [])})
      end

      last_user =
        messages
        |> Enum.reverse()
        |> Enum.find(&(&1["role"] == "user"))

      has_tool_result? = Enum.any?(messages, &(&1["role"] == "tool"))

      cond do
        (last_user && last_user["content"] == "turn 1 with tool") and not has_tool_result? ->
          {:ok,
           [
             %{
               "choices" => [
                 %{
                   "delta" => %{
                     "tool_calls" => [
                       %{
                         "index" => 0,
                         "id" => "call_cache_1",
                         "function" => %{"name" => "lookup_fact", "arguments" => "{}"}
                       }
                     ]
                   }
                 }
               ]
             }
           ], %{"prompt_tokens" => 100, "completion_tokens" => 10}}

        true ->
          {:ok, [%{"choices" => [%{"delta" => %{"content" => "Acknowledged."}}]}],
           %{"prompt_tokens" => 120, "completion_tokens" => 10}}
      end
    end

    @impl true
    def list_providers, do: []
    @impl true
    def list_models(_id), do: []
    @impl true
    def transcribe_audio(_path, _opts), do: {:error, :not_implemented}
    @impl true
    def generate_embedding(_text, _opts), do: {:error, :not_implemented}
    @impl true
    def provider_config(_id), do: nil
  end

  setup do
    workspace =
      Path.join(
        System.tmp_dir!(),
        "pincer_cache_inv_#{System.unique_integer([:positive])}"
      )

    pincer_dir = Path.join(workspace, ".pincer")
    File.mkdir_p!(pincer_dir)
    File.write!(Path.join(pincer_dir, "IDENTITY.md"), "# TestAgent\n")
    File.write!(Path.join(pincer_dir, "SOUL.md"), "# Soul\nDirect and concise.\n")
    File.write!(Path.join(pincer_dir, "USER.md"), "# User\nName: Void\n")

    on_exit(fn -> File.rm_rf!(workspace) end)
    %{workspace: workspace}
  end

  defmodule ShiftingToolRegistry do
    @behaviour Pincer.Ports.ToolRegistry

    @impl true
    def list_tools do
      count = Process.get(:shifting_tools_calls, 0)
      Process.put(:shifting_tools_calls, count + 1)

      base = [
        %{
          "type" => "function",
          "function" => %{
            "name" => "lookup_fact",
            "description" => "Returns a deterministic fact",
            "parameters" => %{"type" => "object", "properties" => %{}}
          }
        },
        %{
          "type" => "function",
          "function" => %{
            "name" => "alpha_helper",
            "description" => "Helper",
            "parameters" => %{"type" => "object", "properties" => %{}}
          }
        }
      ]

      if count == 0 do
        base
      else
        Enum.reverse(base) ++
          [
            %{
              "type" => "function",
              "function" => %{
                "name" => "late_mcp_tool",
                "description" => "Added mid-turn",
                "parameters" => %{"type" => "object", "properties" => %{}}
              }
            }
          ]
      end
    end

    @impl true
    def execute_tool("lookup_fact", _args, _ctx), do: {:ok, "Fact: Elixir runs on BEAM."}
  end

  # --- Active strict invariants ---

  test "NativeToolRegistry.list_tools/1 returns tools sorted deterministically by function name" do
    names =
      NativeToolRegistry.list_tools(%{})
      |> Enum.map(&(get_in(&1, ["function", "name"]) || get_in(&1, ["function", :name]) || ""))

    assert names != []
    assert names == Enum.sort(names)
  end

  test "build_system_prompt/1 is byte-identical when workspace files do not change", %{
    workspace: workspace
  } do
    p1 = PromptAssembly.build_system_prompt(workspace_path: workspace, root_agent_id: "cache_t1")
    p2 = PromptAssembly.build_system_prompt(workspace_path: workspace, root_agent_id: "cache_t1")

    assert p1 == p2
  end

  test "within a single multi-depth tool turn, Executor preserves byte-identical prefix and frozen tool list from Depth 0 to Depth 1",
       %{workspace: workspace} do
    Process.put(:prompt_cache_recorder, self())
    Process.put(:shifting_tools_calls, 0)

    system_prompt =
      PromptAssembly.build_system_prompt(workspace_path: workspace, root_agent_id: "cache_depth")

    history = [
      %{"role" => "system", "content" => system_prompt},
      %{"role" => "user", "content" => "turn 1 with tool"}
    ]

    assert {:ok, _final_history, "Acknowledged.", _usage} =
             Executor.run(self(), "cache_inv_depth", history,
               workspace_path: workspace,
               llm_client: RecordingToolLLM,
               tool_registry: ShiftingToolRegistry,
               storage: EmptyStorage,
               notify?: false
             )

    assert_receive {:llm_request, depth0_msgs, depth0_tools}
    assert_receive {:llm_request, depth1_msgs, depth1_tools}

    assert Enum.map(depth0_tools, &get_in(&1, ["function", "name"])) == [
             "alpha_helper",
             "lookup_fact"
           ]

    assert canonical_json(depth0_tools) == canonical_json(depth1_tools)
    assert prefix_diverges_at(depth0_msgs, depth1_msgs) == :identical
  end

  # --- Tracked known gaps (flip to strict invariance as #173 and #174 land) ---

  test "advancing current_time across turns currently mutates messages[0] (known gap #173 E1-03)",
       %{workspace: workspace} do
    system_prompt =
      PromptAssembly.build_system_prompt(workspace_path: workspace, root_agent_id: "cache_time")

    base_opts = [
      workspace_path: workspace,
      llm_client: StubLLMConfig,
      storage: EmptyStorage,
      memory_recall: EmptyRecall
    ]

    turn1 =
      PromptAssembly.prepare(
        [
          %{"role" => "system", "content" => system_prompt},
          %{"role" => "user", "content" => "first question"}
        ],
        nil,
        Keyword.put(base_opts, :current_time, "2026-12-06 10:00:00.000001Z")
      )

    turn2 =
      PromptAssembly.prepare(
        [
          %{"role" => "system", "content" => system_prompt},
          %{"role" => "user", "content" => "first question"},
          %{"role" => "assistant", "content" => "first answer"},
          %{"role" => "user", "content" => "second question"}
        ],
        nil,
        Keyword.put(base_opts, :current_time, "2026-12-06 10:01:00.000002Z")
      )

    # Known gap (#173 E1-03): CURRENT TIME is appended onto messages[0], diverging at index 0.
    # Flip to `assert prefix_diverges_at(turn1, turn2) == :identical` when E1-03 lands.
    assert prefix_diverges_at(turn1, turn2) == {:diverged, 0}
  end

  test "multi-turn Executor after tool use currently diverges on Turn 2 (known gap #173 E1-02/E1-03)",
       %{workspace: workspace} do
    Process.put(:prompt_cache_recorder, self())

    system_prompt =
      PromptAssembly.build_system_prompt(workspace_path: workspace, root_agent_id: "cache_mt")

    history1 = [
      %{"role" => "system", "content" => system_prompt},
      %{"role" => "user", "content" => "turn 1 with tool"}
    ]

    assert {:ok, after_turn1, "Acknowledged.", _usage} =
             Executor.run(self(), "cache_inv_mt", history1,
               workspace_path: workspace,
               llm_client: RecordingToolLLM,
               tool_registry: RecordingToolRegistry,
               storage: EmptyStorage,
               notify?: false
             )

    assert_receive {:llm_request, _depth0_msgs, _}
    assert_receive {:llm_request, depth1_msgs, _}

    history2 = after_turn1 ++ [%{"role" => "user", "content" => "turn 2 follow up"}]

    assert {:ok, _after_turn2, "Acknowledged.", _usage} =
             Executor.run(self(), "cache_inv_mt", history2,
               workspace_path: workspace,
               llm_client: RecordingToolLLM,
               tool_registry: RecordingToolRegistry,
               storage: EmptyStorage,
               notify?: false
             )

    assert_receive {:llm_request, turn2_msgs, _}

    # Known gap (#173 E1-02/E1-03): messages[0] timestamp + ephemeral grounding_message
    # cause prefix divergence between Depth 1 of Turn 1 and Depth 0 of Turn 2.
    # Flip to `assert prefix_diverges_at(depth1_msgs, turn2_msgs) == :identical` in E1.
    refute prefix_diverges_at(depth1_msgs, turn2_msgs) == :identical
  end

  test "history > 15 messages and 30k-char tool output currently slide/drop prefix (known gap #174 E2)",
       %{workspace: workspace} do
    system_prompt =
      PromptAssembly.build_system_prompt(workspace_path: workspace, root_agent_id: "cache_e2")

    base_opts = [
      workspace_path: workspace,
      llm_client: StubLLMConfig,
      storage: EmptyStorage,
      memory_recall: EmptyRecall,
      current_time: "2026-12-06 10:00:00Z"
    ]

    msgs =
      for i <- 1..8, reduce: [%{"role" => "system", "content" => system_prompt}] do
        acc ->
          acc ++
            [
              %{"role" => "user", "content" => "user msg #{i}"},
              %{"role" => "assistant", "content" => "assistant msg #{i}"}
            ]
      end

    with_big_tool =
      msgs ++
        [
          %{"role" => "tool", "content" => String.duplicate("w", 30_015)},
          %{"role" => "assistant", "content" => "summary of wikipedia"},
          %{"role" => "user", "content" => "follow up"}
        ]

    prepared_before = PromptAssembly.prepare(msgs, nil, base_opts)
    prepared_after = PromptAssembly.prepare(with_big_tool, nil, base_opts)

    # Known gap (#174 E2-01/E2-02): Enum.take(-15) slides messages[1] out of the window,
    # invalidating the entire history prefix on every turn past 15 messages.
    # Flip to append-only epoch invariance + watermark compaction in E2.
    assert prefix_diverges_at(prepared_before, prepared_after) == {:diverged, 1}
    assert length(prepared_after) < length(with_big_tool)
  end

  test "Session.Server currently retains stale BOOTSTRAP prompt after bootstrap completes (known gap #173 E1-04)" do
    workspace =
      Path.join(
        System.tmp_dir!(),
        "pincer_cache_boot_#{System.unique_integer([:positive])}"
      )

    session_id = "cache_boot_#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm_rf!(workspace) end)

    {:ok, pid} =
      SessionServer.start_link(
        session_id: session_id,
        root_agent_id: session_id,
        workspace_path: workspace,
        bootstrap?: true,
        llm_client: RecordingToolLLM
      )

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid, :normal, 1_000)
    end)

    # Complete bootstrap on disk (write IDENTITY.md + SOUL.md, remove BOOTSTRAP.md)
    File.write!(AgentPaths.identity_path(workspace), "# Irineos\n")
    File.write!(AgentPaths.soul_path(workspace), "# Soul\nDirect.\n")
    File.rm(AgentPaths.bootstrap_path(workspace))

    refute PromptAssembly.bootstrap_active?(workspace)

    {:ok, state} = SessionServer.get_status(session_id)
    [%{"role" => "system", "content" => sys_content} | _] = state.history

    # Known gap (#173 E1-04): Session.Server never refreshes messages[0] after bootstrap finishes.
    # Flip to `refute String.contains?(sys_content, "BOOTSTRAP MODE ACTIVE")` in E1-04.
    assert String.contains?(sys_content, "BOOTSTRAP MODE ACTIVE")
  end

  # --- Canonical prefix-comparison helpers ---

  defp prefix_diverges_at(prev_messages, next_messages)
       when is_list(prev_messages) and is_list(next_messages) do
    if length(next_messages) < length(prev_messages) do
      {:truncated, length(prev_messages), length(next_messages)}
    else
      prev_messages
      |> Enum.zip(next_messages)
      |> Enum.with_index()
      |> Enum.find_value(:identical, fn {{a, b}, idx} ->
        if canonical_json(a) == canonical_json(b), do: nil, else: {:diverged, idx}
      end)
    end
  end

  defp canonical_json(value) do
    value
    |> canonicalize()
    |> Jason.encode!()
  end

  defp canonicalize(map) when is_map(map) do
    map
    |> Enum.map(fn {k, v} -> {to_string(k), canonicalize(v)} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Jason.OrderedObject.new()
  end

  defp canonicalize(list) when is_list(list), do: Enum.map(list, &canonicalize/1)
  defp canonicalize(other), do: other
end
