# PRD: Telegram on ExGram

**Status**: Approved, 2026-12-05. E0 in progress (#164).
**Author**: Agent, at the maintainer's request.
**Depends on**: nothing. PR #160 (rich messages through Telegex's generic caller) can merge first; epic E3 replaces its workaround.

## Why

Pincer talks to Telegram through [Telegex](https://github.com/telegex/telegex). Telegex has stopped moving:

- the last release is 1.9.0-rc.0 (2024-09-18);
- the last commit is 2024-11-05 ("Adapt to Bot API 7.11").

The Bot API is at 10.5 today ([changelog](https://core.telegram.org/bots/api-changelog): 10.1 on 2026-06-11 added Rich Messages; 10.5 on 2026-11-22). Release data: [Telegex on Hex](https://hex.pm/packages/telegex), [ExGram on Hex](https://hex.pm/packages/ex_gram); both checked on 2026-12-05. Everything after 7.11 is missing from Telegex, including Rich Messages (10.1, June 2026). PR #160 had to reach `sendRichMessage` through Telegex's generic caller, and every later API feature would need the same workaround.

[ExGram](https://github.com/rockneurotiko/ex_gram) is generated from the Bot API documentation and keeps up with it. Its 0.72.0 release (2026-11-23) covers Bot API 10.5, and it has commits from the week of this PRD. It has pluggable HTTP adapters, including Req, which Pincer already uses. It also has a test adapter with stub/expect semantics.

## Goal

1. The Telegram channel uses ExGram as its Bot API client, and Telegex leaves the dependency tree. Behaviour seen by a person on Telegram does not change, except where an epic says so.
2. No channel leaks its vendor library again. Every channel package names its vendor library in a declared, short list of edge modules, and nowhere else. The root application (`lib/`, `config/`, root `mix.exs`) names none. An architecture test enforces this (E0), so swapping a channel's library is a change to its edge modules only.

Today the port between core and channels works: swapping Telegram for Discord is clean. What leaked is inside the channel packages, and from them into the root. The `Telegram.API` behaviour exists, but it returns Telegex structs untranslated, and `session.ex` calls the library around it. It became a mock seam, not a boundary.

## Non-goals

- Adopting ExGram's bot framework (`ExGram.Bot`, its dispatcher, DSL and update loop). Pincer keeps its own poller, offset persistence, backoff and session supervision (D1).
- Webhook mode. Polling stays the only receive path.
- Any change to other channels.

## Decisions

- **D1. ExGram as a client only.**
  - Pincer calls the `ExGram.*` API functions behind its existing `Pincer.Channels.Telegram.API` behaviour.
  - The poller (`telegram/poller.ex`), offset file and session supervision stay as they are.
  - Reason: they encode Pincer's policies (backoff, `ChannelPolicy` telemetry, offset on disk). ExGram's loop would own them instead.
- **D2. HTTP through `ExGram.Adapter.Req`.**
  - Req is already a dependency.
  - The Telegex Finch caller configuration and its test go away.
- **D3. Errors are Pincer's.**
  - The adapter maps `%ExGram.Error{code, message, metadata}` to a Pincer-owned `%Pincer.Channels.Telegram.Error{code, description, retry_after}`.
  - Transport, session and tests match on Pincer's struct, never on a library struct.
  - Changing the library again then touches only the adapter.
- **D4. The token is Pincer config, passed per call.**
  - No more `Application.put_env(:telegex, :token, ...)`.
  - The adapter passes `token:` on each call. Media download reads the same Pincer config.
- **D5. Tests mock Pincer's behaviour.**
  - Mox on `Telegram.API` stays the main test double.
  - `ExGram.Adapter.Test` is used only for the adapter's own tests: method name, parameters and error mapping.
- **D7. One fence for all channels.**
  - Each channel package declares its vendor libraries and the edge modules allowed to name them:
    - its API adapter;
    - the module that must `use` a library behaviour, such as `use Nostrum.Consumer` or `use Slack.Bot`.
  - Only those edge modules may mention the library's module names or its OTP app atom.
  - The root application never does.
  - The fence test reads the declared lists and fails on any other mention. It walks:
    - `lib/**/*.{ex,exs}`, `config/**/*.exs` and the root `mix.exs`, where no vendor library may be named;
    - `packages/*/lib/**/*.{ex,exs}`, `packages/*/config/**/*.exs` and `packages/*/mix.exs`, where a vendor library may be named only in its own package's declared edge modules, `config/` and `mix.exs`, so `pincer_ports`, `pincer_shared` and every other package are scanned too.
  - It does not walk `test/` or `scripts/`. Tests may name the library to stub it, and a script that does is a build tool, not runtime.
  - A mention is the library's top module prefix followed by a dot (`Telegex.`, `ExGram.`, `Nostrum.`, `Slack.`) or its OTP app atom (`:telegex`, `:ex_gram`, `:nostrum`, `:slack_elixir`). Comments and `@moduledoc` count, so a doc that names the library has to live in an edge module too.
  - The prefix counts only as a top module: it may be written `Elixir.Slack.`, but a prefix preceded by another dot or a word character is not a mention, so `Pincer.Channels.Slack.API` does not mention `Slack.`. An atom counts only as the whole atom, so `:nostrum_message_api` does not mention `:nostrum`.
- **D6. Explicit timeouts on the long poll.**
  - The HTTP receive timeout of `getUpdates` is `timeout` (seconds) plus a margin. Other calls have their own bounded timeout.
  - No call may wait forever.
  - This is the lesson from Supernova on 2026-12-04, where a `getUpdates` with an infinite receive timeout left the bot deaf for hours.

## Inventory (what touches Telegex today)

| Place | Use |
|---|---|
| `packages/pincer_telegram/lib/pincer/channels/telegram/api.ex` | Behaviour and the real adapter (`Telegex.*` calls) |
| `telegram/transport.ex` | Matches on `%Telegex.Error{description: ...}` (too long, not modified, parse errors) |
| `telegram/session.ex` | `Telegex.send_chat_action/2` called directly; `Telegex.Type.InlineKeyboard*` structs |
| `telegram/menu.ex`, `telegram/commands.ex` | `Telegex.Type.InlineKeyboardMarkup` |
| `telegram/media.ex`, `lib/pincer/adapters/attachment_fetcher.ex` | Token read from `:telegex` app env for file download |
| `telegram.ex` | `Application.put_env(:telegex, :token, token)` |
| `config/config.exs` | `config :telegex, token:, caller_adapter: Finch` |
| `packages/pincer_telegram/mix.exs` | `{:telegex, "~> 1.8"}` |
| `lib/pincer/core/ux/channel_interaction_policy.ex` | Doc mentions `Telegex.Type.InlineKeyboardButton` |
| `scripts/check_packages.exs` | Telegex's Plug dependency |
| Root `mix.exs`, `config/config.exs`, `config/test.exs`, `lib/pincer/infra.ex`, `lib/pincer/utils.ex` | Not Telegex: `nostrum` and `slack_elixir` declared, configured or listed in the root (E0-02) |
| Tests | `telegex_caller_test.exs`, `package_isolation_test.exs`, `core_attachment_transport_test.exs`, `telegram_session_test.exs`, `telegram_submodules_test.exs`, `attachment_fetcher_test.exs` |

## Epics

### E0: The fence (first, so it guards the rest) (#164)

- **E0-01.** An architecture test applies D7 to every channel package with a vendor library:
  - `pincer_telegram` (Telegex, later ExGram);
  - `pincer_discord` (Nostrum);
  - `pincer_slack` (slack_elixir).
  - It reads each package's declared edge modules and fails on any other mention of the library's module prefix or app atom.
  - Today's offenders are listed in the test as **known exceptions**. Each one names the epic that removes it.
  - The list may only shrink: the test also fails if an exception no longer occurs, so the list is kept honest.
  - *Accepted when:*
    - the test passes on master with the exception list;
    - adding a `Telegex.` call to any non-edge module makes it fail;
    - deleting a listed offender without removing its exception also makes it fail.
- **E0-02.** The root leaks of the other channels leave. Nostrum and slack_elixir are declared in the root `mix.exs`, `lib/pincer/infra.ex` and `lib/pincer/utils.ex` list `:nostrum` and `:slack_elixir`, and `config/config.exs` and `config/test.exs` configure `:nostrum` (token and gateway intents). Each moves to its channel package, or to a list the channel package provides. A root entry that has to stay, such as one that controls when Nostrum starts, gets a comment saying why, and its exception in the fence names that reason instead of an epic.
  - *Accepted when:*
    - the root application names no channel library, except for a justified, commented exception;
    - Discord and Slack keep starting and stopping as before.

### E1: ExGram behind the API behaviour (#165)

- **E1-01.** Add `ex_gram` with `ExGram.Adapter.Req`. Rewrite `Telegram.API.Adapter` on ExGram with the token per call (D4) and explicit timeouts (D6). The Telegex adapter stays as `Telegram.API.TelegexAdapter` until E4, so rollback is a config change (see Rollout).
  - *Accepted when:* adapter tests on `ExGram.Adapter.Test` show the method name and parameters for each behaviour callback. `getUpdates` carries a receive timeout greater than its long-poll timeout.
- **E1-02.** `%Pincer.Channels.Telegram.Error{}` and the mapping from `%ExGram.Error{}` (D3). Transport and session match on it.
  - *Accepted when:* the "message is not modified", "message is too long" and "can't parse entities" paths keep their behaviour with the new struct. A 429 carries `retry_after`.
- **E1-03.** `send_chat_action` joins the behaviour; `session.ex` stops calling the library directly.
  - *Accepted when:* no `Telegex.` call remains outside the adapter.

### E2: Pincer's own types at the edges (#166)

- **E2-01.** Inline keyboards are built by a small Pincer module (plain maps in Bot API shape) instead of `Telegex.Type.*` structs. Session, menu, commands and the policy doc use it.
  - *Accepted when:* the request bodies for menus, approvals and the model picker are unchanged (same `callback_data`, same layout).
- **E2-02.** Updates from `getUpdates` are ExGram model structs. `Update.process/1` and the poller's `%{update_id: id}` match keep working; any field that differs is mapped in the adapter.
  - *Accepted when:* the existing update fixtures (text, photo, voice, document, callback query) produce the same events as before.
- **E2-03.** The token for file download comes from Pincer config (D4) in `media.ex` and `attachment_fetcher.ex`.
  - *Accepted when:* no code reads `Application.get_env(:telegex, ...)`.

### E3: Rich messages, natively (#167)

- **E3-01.** Replace PR #160's generic-caller calls with ExGram's `send_rich_message` and `edit_message_text` with `rich_message`. The fallback rules of #160 stay:
  - fall back to HTML only on 400 or 404;
  - never on "message is not modified";
  - never on a timeout or network error;
  - never on 401, 403 or 429.
  - *Accepted when:* #160's tests pass unchanged against the new adapter.

### E4: Telegex leaves (#168)

- **E4-01.** Remove the dependency, `config :telegex`, the Finch caller test and the Plug exception in `check_packages.exs`. Update the architecture tests and docs. The fence's Telegram entry names ExGram, with `telegram/api.ex` as its only edge module.
  - *Accepted when:*
    - `mix deps.tree` has no `telegex`;
    - the fence has no Telegram exceptions left;
    - `mix sprint.check` and the isolated `pincer_telegram` package check pass;
    - there is a CHANGELOG entry.

## Rollout and rollback

- Each epic is its own PR and can be reverted on its own.
- E1 to E3 keep Telegex as a dependency. E1 switches `Telegram.API.Adapter` to ExGram, and `config :pincer, :telegram_api` still selects the adapter. Until E4, rolling back to Telegex means pointing that config back to a kept copy of the old adapter (`Telegram.API.TelegexAdapter`). That needs no revert and no deploy of old code.
- E4, which removes Telegex, the old adapter and that config path, starts only after E1 to E3 have run in production for a week with no regression in polling, sends, edits, media or menus. After E4 the rollback is a git revert of the E4 PR.

## Invariants

1. No Bot API call waits without a bound (D6).
2. Library structs do not cross the adapter boundary: errors and keyboards are Pincer's (D3, E2).
3. A vendor library is named only by its channel's declared edge modules, never by the root application (D7, enforced by E0).
4. A reply never gets lost to formatting: the rich, then HTML, then plain chain of #160 holds.
5. Tests use no real network and no real token.

## Risks

- **ExGram model fields may differ from Telegex's** (nested optional fields, `from`, `chat` types). E2-02 runs the existing fixtures to catch this.
- **Multipart upload (`send_document`)** goes through a different code path in ExGram's Req adapter. It needs one adapter test with a real file body against `ExGram.Adapter.Test`.
- **ExGram is a 0.x library.** A breaking release is possible. D3 and E2 keep the blast radius inside the adapter.

## Open questions for the maintainer

- Order: merge #160 first, with E3 replacing it later (recommended), or close #160 and wait for E3?
