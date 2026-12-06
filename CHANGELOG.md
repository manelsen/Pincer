# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Cache-first prompt assembly and KV prefix caching telemetry across the executor and provider packages:
  - `PincerPorts.Structs.Usage` tracks `cache_read_tokens` and `cache_creation_tokens`, normalizes Anthropic `input_tokens`, and exposes `cache_hit_ratio/1` and `cache_hit_percent/1`; `Executor` accumulates usage across tool-calling depths and `/status` surfaces the session cache hit percentage.
  - `Pincer.Core.Executor.EpochCompactionPolicy` replaces per-turn sliding-window pruning with append-only epochs bounded by configurable `:prompt_cache_epoch` watermarks (`max_epoch_tokens: 64_000`, `high_watermark_ratio: 0.65`, `low_watermark_ratio: 0.30`) and real per-provider `:context_window` defaults in `config/config.exs`.
  - Provider cache directives: `pincer_anthropic` emits `<= 4` `cache_control` breakpoints (`system`, last tool, rolling history), `pincer_openrouter` applies `cache_control` for allowlisted models (default `anthropic/*`, opt-out via `prompt_caching: false`), and `pincer_openai` / `pincer_openai_compat` emit `prompt_cache_key: "pincer:#{session_id}"` only when enabled for compatible providers.

### Changed
- `PromptAssembly` keeps `messages[0]` static (with deterministic tool ordering and per-turn frozen tool specs), moves per-turn dynamic context (`CURRENT TIME`, memory recall, learnings, internal state) into a tail `<turn_context>` block, and `Session.Server` refreshes `messages[0]` automatically via `persona_fingerprint/1` when bootstrap completes or persona files change.
- Telegram talks to the Bot API through ExGram (`ex_gram` 0.72, HTTP over Req) instead of Telegex (PRD-exgram, E1). The bot token is passed on each call from Pincer config, and every call has a bound: `getUpdates` waits for its long-poll timeout plus 10 s, uploads 120 s, other calls 30 s, connect 10 s. Failed calls return `%Pincer.Channels.Telegram.Error{code, description, retry_after}` instead of a library struct, and a 429 carries `retry_after`. The typing indicator goes through the `Pincer.Channels.Telegram.API` behaviour, which gains `send_chat_action/2`. Until Telegex is removed (E4), `config :pincer, :telegram_api, Pincer.Channels.Telegram.API.TelegexAdapter` switches back to the previous client.
- Telegram sends and edits the agent's final reply as a Rich Message (`sendRichMessage` / `editMessageText` with `rich_message`, Bot API 10.1), carrying the agent's Markdown so Telegram renders tables, headings, lists and code. When Telegram refuses the request itself (a 400, or a 404 from a Bot API server without rich messages), the reply goes through the previous HTML path, which keeps its plain-text fallback. A 400 "message is not modified", timeouts, network errors, 401, 403 and 429 are never retried. Replies over 4096 characters keep the HTML chunking and truncation path. The `Pincer.Channels.Telegram.API` behaviour gains `send_rich_message/3` and `edit_message_rich/4`.
- Telegram inline keyboards (menus, approvals, the model picker) are plain maps in Bot API shape, built by `Pincer.Channels.Telegram.Keyboard`, instead of Telegex structs (PRD-exgram, E2-01). What Telegram receives does not change.
- Telegram API adapters return what Telegram sent as plain maps (no `ExGram.Model.*` or `Telegex.Type.*` structs, no absent fields), so updates reach `Update.process/1` in Bot API shape (PRD-exgram, E2-02).
- Telegram file downloads (voice and audio transcription, `telegram://file/` attachments) read the bot token from Pincer config (`:pincer, :telegram_token`) instead of Telegex's app env, and download nothing without one (PRD-exgram, E2-03).
- Telegram reads `getUpdates` raw through ExGram's HTTP adapter, without ExGram's model decoding, so one update its models do not know (a new reaction type, a field of an unexpected type) no longer fails the whole batch and leaves the bot deaf. The poller moves its offset past the highest `update_id` of each batch, and an update whose processing fails is logged with its `update_id` and skipped (PRD-exgram, E2-04).

## [0.2.0] - 2026-11-27

### Changed
- Enforce compile-time `Boundary` 0.12 architecture across `Core`, `Ports`, `Adapters`, `LLM`, `Channels`, `CLI`, `Plugin`, and `Utils`, including strict internal `Core` slice boundaries and trimmed deps.
- Decompose monolithic modules (`Telegram`, `FileSystem`, `LLM.Client`, `Session.Server`, `Pairing`, `ProjectOrchestrator`) into single-responsibility submodules under strict facade and FSM contracts.
- Canonicalize plugin manifests (`priv/plugins/*/pincer_plugin.yaml` in parity with `packages/*/priv/pincer_plugin.yaml`), standardize `packages/*/mix.exs` Hex metadata, and extract shared `OpenAICompat` provider defaults.
- Route `Tools.Media` TTS synthesis through `Pincer.Ports.TTS` (`Pincer.LLM.TTS`) and PDF text extraction through `Pincer.Ports.Sandbox` + `WorkspaceGuard` path confinement.
- Serialize `CircuitBreaker`, `RateLimiter`, and `Pairing.Store` ETS/DETS transitions through supervised GenServer owners instead of per-call open/close or lockless races.
- Unify `Pincer.Core.UX` commands/shortcuts/help from one canonical table and centralize terminal ANSI helpers in `Pincer.Utils.ANSI`.
- Narrow broad `rescue` blocks in `ToolRunner`, `Workflow`, `PromptAssembly`, and `Executor` so tool crashes and corrupt state files surface explicitly.
- Doctor, SecurityAudit, and assisted onboarding share channel token and DM policy checks. Doctor and onboarding now flag enabled webhooks with no `token_env`, and onboarding warns about open, missing, or invalid DM modes.
- Malformed DM policies disable direct messages. Doctor and assisted onboarding check provider credentials using the configured auth profiles.
- Onboarding preflight rejects unsupported storage backends using the same configuration precedence as Doctor and runtime startup.
- Port dispatch requires configured adapters. In particular, missing or invalid `:sandbox_adapter` application configuration raises an explicit error. The application config still selects the local sandbox by default.
- Storage is SQLite-only: PostgreSQL/pgvector support, Ecto, `Ecto.Repo`, migrations, `mix ecto.*` setup, `PINCER_DB_*` overrides, and the Postgres test path are removed. Models are plain structs validated by `Pincer.Utils.Validation`; `storage.adapter` accepts only `"sqlite"` (PostgreSQL is rejected at boot) and the full test suite runs on in-memory SQLite with no external database service.
- `.env.example` documents the `PINCER_SQLITE_*` knobs instead of `PINCER_DB_*`, and the `priv/profiles/*.yaml` templates now ship a `storage:` block with a per-profile SQLite file instead of the old database URL block.
- SQLite owns LIKE-prefix escaping for index purges. The helper moved from `Pincer.Ports.Storage` to `Pincer.Adapters.Storage.SQLite`.
- Require Elixir 1.20.5 / OTP 27 across `mix.exs`, mise/asdf, the Docker image, and CI. Remove compiler warnings surfaced by 1.20 (unused `require Logger` and unreachable/redundant clauses) so `warnings_as_errors` stays clean.
- The `pincer_ports` package now exports its channel and provider contracts and shared structs under `PincerPorts.*`. Custom channels use `PincerPorts.Channel` and custom LLM providers implement `PincerPorts.LLM.Provider`.
- Callers of `PincerPorts.Session.Context.new/1` must supply the resolved `:workspace_path`. Pincer continues to select workspaces by root agent for channel sessions.
- Channel packages access the host LLM adapter through `PincerPorts.LLM`. The `Pincer.Ports.LLM` facade forwards existing calls during the migration.

### Added
- Custom channels can implement `PincerPorts.Channel.extra_child_specs/1` to start sibling processes with the channel's runtime configuration. `pincer_webhook` uses it to start its HTTP listener.
- Channel hosts can supply a PubSub adapter through `:pubsub_adapter`. Channel packages use `PincerPorts.PubSub`, and Pincer wires the existing Registry-backed bus.
- Optional `sqlite-vec` semantic search, loaded from `priv/sqlite_vec/vec0.so` (built by `./scripts/build_sqlite_vec.sh`, version pinned in the script). Configure with `storage.vec` / `storage.vec_path` / `storage.vec_dimensions` or `PINCER_SQLITE_VEC*`; when the extension is absent or disabled, search falls back to in-process cosine similarity.
- The local sandbox adapter can run commands over a Linux-only bubblewrap transport (`transport: "bwrap"` or `bwrap: true`): a minimal read-only root, workspace bind, network `none`/`host`, `prlimit`-based memory/CPU/PID/file limits, a capability probe cached per executable, and fail-closed startup via `StartupGuard.check_sandbox/0`.
- The `pincer_webhook` channel now runs an HTTP listener (Bandit + Plug) under the channels supervisor, configurable with `bind` (loopback by default), `port`, `path`, `max_body_bytes`, and `rate_limit_per_minute`; deliveries are token-gated and validated before ingestion.
- The Feishu/Lark channel now has an inbound webhook listener (Bandit + Plug): fail-closed signature verification with the encrypt key, encrypted payload decryption, URL-verification challenges, per-chat session startup, and inbound message routing. Configure under `channels.feishu.webhook`.
- LINE and DingTalk now have inbound webhook listeners and per-chat session workers, with signature verification, message parsing, resolver-backed routing, and channel-configured signing secrets. Configure under `channels.line.webhook` and `channels.dingtalk.webhook`.
- Webhook ingress is rate limited per client IP (60 requests/minute by default, `0` disables) with `429` + `Retry-After`; an unavailable limiter fails closed with `503`.
- The security audit warns when an enabled webhook binds to all interfaces (`0.0.0.0`, `::`).
- `read_blackboard` honors `limit` (default 10, capped at 100) and returns only the most recent messages.
- Project state is durable across restarts: independent `Project.Server` runs persist their plan, task index, status, and retry state in SQLite, active runs are rehydrated at boot, and the `/project` wizard reloads from storage after ETS loss. `/project list` and `/project status <id>` expose persisted projects.
- Sub-agent runs persist a running checkpoint every 10 tool uses, so `dispatch_agent`'s `status` action reports progress before termination.
- `dispatch_agent` accepts per-run `provider`, `model`, and `thinking_level`, a `status` action that reads an agent's durable checkpoint run record, and enforces `:max_subagents` / `:max_subagents_per_session` caps before starting a child.
- Sub-agents can dispatch nested sub-agents up to `:max_subagent_depth` (default 2); `dispatch_agent` is auto-approved inside a sub-agent, per-session caps are charged against the tree's root session, and depth/root are stored in checkpoint metadata.
- Each sub-agent tree has a per-root token budget (`:max_subagent_tree_tokens`, default 200 000) and wall-clock deadline (`:max_subagent_tree_ms`, default 30 min), checked when a dispatch is admitted; running agents are not interrupted.
- `session_search` native tool with `discover`, `search`, and `read` actions over persisted session transcripts and storage search.
- Curated memory (`MEMORY.md`, `USER.md`) is bounded by `:curated_memory_limits` and enforced on both read and write through `Pincer.Core.CuratedMemory`.
- Parallel tool fan-out is configurable with `:tool_max_concurrency`.
- Pluggable `Pincer.Ports.Sandbox` port with `Local`, `Docker` (`--cap-drop ALL`, `no-new-privileges`, `--network none`, `--user uid:gid`), and `SSH` adapters.
- Zero-infra embedded SQLite3 + FTS5 + WAL storage backend (`Pincer.Adapters.Storage.SQLite`), onboarding (`mix pincer.setup --storage sqlite`), and `Pincer.Core.Doctor` storage diagnostics.
- Closed-loop `Introspection.Kernel` → `Skills.Generator` / `Skills.Guard` → `Session.Server` skill promotion and prompt injection.
- Multi-backend `mix pincer.purge_indices` via `Pincer.Ports.Storage.purge_invalid_documents/1`.
- Interactive CLI `/status` command (`Pincer.CLI`) surfacing session state and effective LLM targets per purpose (`main`, `introspection`, `model_router`), aligned with `docs/SPECS/CLI_INTERACTIVE.md`, plus auxiliary LLM target reporting in `mix pincer.doctor`.
- Hardened container deployment profile (`docker-compose.hardened.yml`) and operational guide (`docs/operations/container-hardening.md`) for untrusted sessions, paired with effective sandbox transport posture checks in `Pincer.Core.SecurityAudit`.
- Refreshed `0.2.0` `README.md` with didactic SVG architecture diagrams and a dedicated technical architecture reference in `docs/architecture/overview.md`.
- Postgres-free `sqlite-smoke` CI gate, strict posture fixture checks (`doctor --strict` and `security_audit --strict`), and opt-in real container Docker E2E suite (`--only docker`).
- Open-source governance files (`SECURITY.md`, `CONTRIBUTING.md`, `CHANGELOG.md`, `CODE_OF_CONDUCT.md`).

### Fixed
- `git_inspect` honors an atom-keyed workspace context and confines repository lookup to that workspace.
- Telegram attachments can be loaded into model prompts using the bot token from the active channel configuration. Workspace files go into the session's `incoming/` directory.
- Delegated sub-agents fail fast when a privileged tool other than `dispatch_agent` needs approval instead of broadcasting to an unattended topic and waiting for the 600-second timeout.
- Approved `safe_shell` commands are re-validated against the static checks before execution, so approving a tool no longer bypasses the path and metacharacter guards.
- The local sandbox `:os` transport, SSH remote workspaces, and `browser` navigation now enforce the same guards (command allowlist, remote path validation, SSRF blocklist) as the rest of the tool surface.
- Changing the default model now edits only the `llm` section of `config.yaml` instead of regenerating the file and dropping unrelated sections; it also no longer re-reads `.env`.
- LINE, Feishu, and DingTalk HTTP calls now set connect/receive timeouts.
- Feishu, LINE, and DingTalk now honor the env var names configured in `config.yaml` (`app_id_env`, `token_env`, `secret_env`, `client_id_env`, `client_secret_env`) instead of hard-coded variable names.
- Feishu, LINE, and DingTalk sessions are resolved by the core session resolver, including DM binding and group-scoped session IDs.
- Tool approval decisions are recorded in the audit log, and a configured role without `:approve_tools` cannot approve privileged tools.
- Approval requests are delivered before the audit row is written, so a saturated database pool can no longer delay the prompt behind an audit insert.
- In-memory state (provider and auth-profile cooldowns, pairing codes, project state, memory budgets, model cache) survives the exit of the process that first used it, and the Blackboard no longer reuses message ids after a restart.
- Model lists are cached per provider configuration, so switching providers or reloading `config.yaml` no longer serves the previous list for up to an hour.

### Removed
- The experimental GitHub commit poller and its `enable_heartbeat_watchers` flag.
- Unused modules that were only referenced by their own tests (`ModelRouter`, `ProjectBoard`, `ContractEngine`, `Capabilities`, `Session.CommandQueue`, `ReleaseValidation`, `Orchestration.Scheduler`, `Storage.Port`, `Core.SubAgent`) and the incomplete Matrix channel tree, which pointed at a non-existent session module.
- Manual debug scripts moved from `test/` to `scripts/manual/` so they no longer run as part of `mix test`.

### Security
- Unified RBAC caller identity resolution (`agent_id` and `channel` resolved in `Pincer.Core.Executor.Ctx`), normalized YAML string-key role/permission lookups in `Pincer.Config` and `Pincer.Core.Executor.RBAC`, and made the unconfigured-session tool-approval policy explicit in `Pincer.Core.Executor.ToolRunner`.
- Redacted raw tool argument values from default `INFO` logs in `Pincer.Adapters.NativeToolRegistry` (recording only action, sorted argument keys, and `duration_ms`) and gated/size-bounded raw LLM payload inspection in `PincerPorts.LLM.RawResponseLogger`.
- Enforced session local-inference locality across auxiliary introspection calls (`Pincer.Core.Introspection.Client`, `Reflection`, `LessonExtractor`, and `Kernel`) so local-model sessions do not route reflection prompts to remote cloud providers.
- Scrubbed daemon secret environment variables from the local `:os` sandbox runner (`Pincer.Adapters.Sandbox.Local`) and audited sandbox transport downgrades in `Pincer.Core.SecurityAudit`.
- Propagated verified caller context (`session_id`, `agent_id`, `workspace_path`) through `Pincer.Ports.ToolRegistry` and `Pincer.Adapters.NativeToolRegistry` to `Pincer.Adapters.Connectors.MCP.Manager`, enforced per-server `allowed_agents` ACLs and `WorkspaceGuard` path confinement (`workspace_confined` / `path_args`), stripped model-supplied `_meta` fields, and forwarded trusted `_meta` metadata via `Pincer.Adapters.Connectors.MCP.Client.call_tool/4`.
- Replaced the vulnerable `earmark` wrapper with `earmark_parser` (the maintained AST parser Earmark already proxied), updated `db_connection` to 2.10.3, and removed the unused `tesla`/`hackney` clients, dropping the vulnerable `idna` transitive dependency. `mix deps.get` now resolves with no Hex vulnerability warnings.
- Centralized outbound URL validation in `Pincer.Utils.NetworkGuard`: rejects URL credentials, unsupported schemes, loopback/private/link-local/metadata/reserved IPv4 and IPv6 ranges, resolves all A/AAAA records, and pins `web_fetch` and attachment downloads to the validated address while preserving TLS SNI and the `Host` header. Redirects are revalidated and repinned; browser requests are checked by the Playwright sidecar.
- Capped `web_fetch` and attachment bodies with a streaming Req sink that halts downloads above the limit, and added connect timeouts; removed the invalid `max_body_length` Req option that raised at runtime.
- Removed unvalidated MCP `shell_server.py` and Node `mcp_sidecar` PoC; blocked MCP `run_command` execution in `Pincer.Adapters.NativeToolRegistry`.
- Hardened `SafeShell` to require approval for destructive/exec/file-writing `find` and `git log` flags.
- Enforced workspace path confinement (`WorkspaceGuard`) across media, channel actions, code skeleton, and archive extraction.
- Switched webhook token validation (`Pincer.Channels.Webhook`) to constant-time `:crypto.hash_equals/2` and defaulted `/health` Bandit bind to loopback `127.0.0.1`.
- Eliminated TLS hostname downgrade fallback in `Pincer.Adapters.Tools.Web` and dynamic `String.to_atom/1` creation in `Pincer.Infra.Config`, filesystem/MCP tools, and plugins.
- Removed precompiled `whatsapp_bridge` ELF binary and cleaned personal identifiers/local paths across source and docs.

## [0.1.0] - 2026-04-12

### Added
- Supervised OTP session architecture (`Pincer.Core.Session.Server`, `Pincer.Core.Executor`, Horde clustering, circuit breaker, retry/backoff policies).
- Modular Hex packages under `packages/*` covering `pincer_ports`, `pincer_shared`, 14 LLM provider adapters, and channel adapters (`CLI`, `Telegram`, `Discord`, `Slack`, `WhatsApp`, `LINE`, `Feishu`, `DingTalk`, `Webhook`).
- PostgreSQL + pgvector semantic memory, Archivist, MCP stdio/HTTP connectors, cron scheduler, and sub-agent orchestrator.
