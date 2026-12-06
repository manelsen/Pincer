defmodule Pincer.Core.Project.ProjectRouter do
  @moduledoc """
  Command routing and parsing for project-related messages.
  Maintains compatibility with legacy channel calls while supporting the new OTP-native flow.
  """
  require Logger
  alias Pincer.Core.Project.Server, as: ProjectServer
  alias Pincer.Core.Project.Store
  alias Pincer.Core.ProjectOrchestrator
  alias PincerPorts.Session
  alias PincerPorts.Structs.Usage

  @doc """
  Parses a textual command into a structured `{:ok, command, args}` tuple.

  Supports `/status`, `/new`, `/reset`, `/learn`, and `/project` subcommands.
  Returns `:error` for unrecognized input.
  """
  def parse(text) when is_binary(text) do
    case String.split(text, " ", parts: 3) do
      ["/status"] ->
        {:ok, :status, nil}

      ["/new" | rest] ->
        {:ok, :reset, Enum.join(rest, " ")}

      ["/learn" | rest] ->
        {:ok, :learn, Enum.join(rest, " ")}

      ["/reset" | rest] ->
        {:ok, :reset, Enum.join(rest, " ")}

      ["/project", "start" | rest] ->
        {:ok, :start, Enum.join(rest, " ")}

      ["/project", "approve", id] ->
        {:ok, :approve, id}

      ["/project", "pause", id] ->
        {:ok, :pause, id}

      ["/project", "resume", id] ->
        {:ok, :resume, id}

      ["/project", "stop", id] ->
        {:ok, :stop, id}

      ["/project", "list"] ->
        {:ok, :list, nil}

      ["/project", "status", id] ->
        {:ok, :project_status, id}

      ["/project", "modify", id_and_tasks] ->
        case String.split(id_and_tasks, " ", parts: 2) do
          [id, tasks] -> {:ok, :modify, {id, tasks}}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  def parse(_), do: :error

  @doc """
  Dispatches a parsed command to the appropriate handler.

  ## Parameters
    - `cmd` — atom returned by `parse/1` (e.g. `:status`, `:reset`, `:start`)
    - `args` — command arguments (string or tuple)
    - `session_id` — the active session ID
  """
  def handle_command(cmd, args, session_id) do
    case cmd do
      :status ->
        format_status(session_id)

      :reset ->
        handle_reset(session_id, args)

      :learn ->
        handle_learn(session_id, args)

      :start ->
        ProjectOrchestrator.start(session_id, args)

      :approve ->
        ProjectServer.approve(args)

      :pause ->
        ProjectServer.pause(args)

      :resume ->
        ProjectServer.resume(args)

      :stop ->
        ProjectServer.stop(args)

      :list ->
        format_projects(session_id)

      :project_status ->
        format_project(args)

      :modify ->
        {id, tasks} = args
        ProjectServer.update_plan(id, tasks)
    end
  end

  # --- Legacy Compatibility & Real Logic ---

  @doc """
  Returns the project kanban board for a session, or a hint if unavailable.
  """
  def kanban(session_id) do
    case ProjectOrchestrator.board(session_id) do
      {:ok, board} ->
        board

      :not_found ->
        "Kanban unavailable for this session. Use /project to start the wizard."
    end
  end

  @doc """
  Starts or resumes the project orchestrator wizard.
  """
  def project(session_id, seed \\ nil) when is_binary(session_id) do
    case seed do
      nil ->
        ProjectOrchestrator.start(session_id, nil)

      seed when is_binary(seed) ->
        case parse("/project " <> String.trim(seed)) do
          {:ok, cmd, args}
          when cmd in [:start, :list, :project_status, :approve, :pause, :resume, :stop, :modify] ->
            cmd
            |> handle_command(args, session_id)
            |> channel_result()

          _ ->
            ProjectOrchestrator.start(session_id, seed)
        end

      _ ->
        ProjectOrchestrator.start(session_id, seed)
    end
  end

  defp channel_result({:ok, message}) when is_binary(message), do: message
  defp channel_result(:ok), do: "Project command executed."
  defp channel_result({:error, reason}), do: "Project command failed: #{inspect(reason)}"
  defp channel_result(other) when is_binary(other), do: other
  defp channel_result(other), do: inspect(other)

  @spec continue_if_collecting(String.t(), String.t(), keyword()) ::
          :not_handled | {:handled, String.t()}
  def continue_if_collecting(session_id, text, opts \\ []) do
    has_attachments = Keyword.get(opts, :has_attachments, false)

    cond do
      has_attachments ->
        :not_handled

      String.trim(text) == "" ->
        :not_handled

      true ->
        case ProjectOrchestrator.continue(session_id, text) do
          {:handled, response} -> {:handled, response}
          :not_active -> :not_handled
        end
    end
  end

  @spec on_agent_response(String.t()) :: :noop | {:next, any()} | {:completed, any()}
  def on_agent_response(session_id) do
    ProjectOrchestrator.on_agent_response(session_id)
  end

  @spec on_agent_error(String.t()) :: :noop | {:retry, any()} | {:paused, any()}
  def on_agent_error(session_id) do
    ProjectOrchestrator.on_agent_error(session_id)
  end

  @spec kickoff(String.t()) :: :not_ready | {:ok, any()} | :already_started | :completed
  def kickoff(session_id) do
    ProjectOrchestrator.kickoff(session_id)
  end

  defp handle_reset(session_id, model_args) do
    # 1. If a model argument is present, attempt to switch model first
    if model_args != "" do
      # Assumes format "provider:model" or just "model".
      # For now, just log and reset.
      # Future: parse model_args into actual provider/model switch.
      Logger.info("[ROUTER] Resetting with model preference: #{model_args}")
    end

    # 2. Reset the session
    Session.reset(session_id)
    {:ok, "🧹 Session reset. Loading identity..."}
  end

  defp format_status(session_id) do
    case Session.get_status(session_id) do
      {:ok, state} ->
        # Resolve active model/provider
        {active_provider, active_model} =
          case state.model_override do
            %{provider: provider, model: model} ->
              {provider, model}

            _ ->
              llm_config = Application.get_env(:pincer, :llm, %{})

              provider =
                llm_config["provider"] ||
                  Application.get_env(:pincer, :default_llm_provider, "openrouter")

              # Get default model for this provider from registry/config
              model =
                case llm_config[provider] do
                  %{"default_model" => m} -> m
                  _ -> "default"
                end

              {provider, model}
          end

        status = if state.status == :working, do: "working", else: "idle"
        usage_line = format_usage_line(state.token_usage_total)

        thinking = state.thinking_level || "off"
        reasoning = if state.reasoning_visible, do: "visible", else: "hidden"

        {:ok,
         """
         Session: #{session_id}
         Model: #{active_provider}/#{active_model}
         #{usage_line}
         Thinking: #{thinking} | Reasoning: #{reasoning}
         Status: #{status}
         """}

      _ ->
        {:error, "Could not retrieve session status."}
    end
  end

  @doc """
  Formats the session token usage line for `/status`, appending prefix cache hit
  metrics when `cache_read_tokens > 0`.
  """
  @spec format_usage_line(Usage.t() | map() | nil) :: String.t()
  def format_usage_line(raw_usage) do
    usage = Usage.normalize(raw_usage)
    %Usage{prompt_tokens: in_t, completion_tokens: out_t, cache_read_tokens: cache_r} = usage

    cache_suffix =
      if cache_r > 0 and in_t > 0 do
        " · cache #{Usage.cache_hit_percent(usage)}% (#{cache_r} read)"
      else
        ""
      end

    "Tokens this session: #{in_t} in · #{out_t} out#{cache_suffix}"
  end

  defp format_projects(session_id) do
    case Store.list(session_id: session_id, limit: 20) do
      {:ok, []} ->
        {:ok, "No projects found for this session."}

      {:ok, projects} ->
        lines =
          Enum.map(projects, fn project ->
            objective = Map.get(project.payload, :objective) || "untitled"
            "- `#{project.id}` [#{project.status}] #{String.slice(to_string(objective), 0, 80)}"
          end)

        {:ok, Enum.join(["Projects:", "" | lines], "\n")}

      {:error, reason} ->
        {:error, "Could not list projects: #{inspect(reason)}"}
    end
  end

  defp format_project(id) when is_binary(id) do
    case ProjectServer.get_status(id) do
      {:ok, state} ->
        progress =
          case state.items do
            [] -> "no plan"
            items -> "#{state.active_task_index}/#{length(items)} tasks"
          end

        {:ok,
         """
         Project: #{id}
         Status: #{state.status}
         Objective: #{state.objective}
         Progress: #{progress}
         Retries: #{state.retry_count}/#{state.max_retries}
         Last error: #{inspect(state.last_error)}
         """
         |> String.trim()}

      {:error, :not_found} ->
        {:error, "Project not found."}

      {:error, reason} ->
        {:error, "Could not read project: #{inspect(reason)}"}
    end
  end

  defp handle_learn(_session_id, summary) do
    if String.trim(summary) == "" do
      {:handled, "Usage: /learn <lesson or rule the agent should memorize>"}
    else
      case Pincer.Ports.Storage.save_learning("correction", summary) do
        {:ok, _} -> {:handled, "✅ Lesson memorized successfully in the Knowledge Graph."}
        {:error, e} -> {:handled, "❌ Failed to memorize lesson: #{inspect(e)}"}
      end
    end
  end
end
