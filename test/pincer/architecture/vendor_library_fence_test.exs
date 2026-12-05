defmodule Pincer.Architecture.VendorLibraryFenceTest do
  @moduledoc """
  The fence of `plans/PRD-exgram.md` (decision D7, epic E0).

  Each channel vendor library may be named only by the edge modules its channel package
  declares here (the API adapter and the module that must `use` a library behaviour) and
  by that package's own `mix.exs` and `config/`. The root application (`lib/`, `config/`, root
  `mix.exs`) names none.

  A mention is the library's top module prefix followed by a dot (`Telegex.`, also as
  `Elixir.Telegex.`), or its OTP app atom (`:telegex`). Comments and docs count. A prefix
  preceded by a dot or a word character is not a mention, so `Pincer.Channels.Slack.API`
  does not mention `Slack.`.

  Mentions that exist today and are not allowed live in `@known_exceptions`, each with
  the epic that removes it or the reason it stays. The list may only shrink: an exception
  that no longer occurs fails the test too.
  """

  use ExUnit.Case, async: true

  @libraries [
    %{
      # Telegex and ExGram, while the channel moves from one to the other (PRD-exgram).
      library: :telegram,
      prefixes: ["Telegex", "ExGram"],
      apps: [:telegex, :ex_gram],
      package: "pincer_telegram",
      edges: [
        "packages/pincer_telegram/lib/pincer/channels/telegram/api.ex",
        # The kept Telegex adapter, the rollback switch until E4 deletes it (and this
        # line: the edge test fails once the file is gone).
        "packages/pincer_telegram/lib/pincer/channels/telegram/api/telegex_adapter.ex"
      ]
    },
    %{
      library: :nostrum,
      prefixes: ["Nostrum"],
      apps: [:nostrum],
      package: "pincer_discord",
      edges: [
        "packages/pincer_discord/lib/pincer/channels/discord/api.ex",
        # Defines `Pincer.Channels.Discord.Consumer` (`use Nostrum.Consumer`) and starts
        # the `:nostrum` application, which the package declares `runtime: false`.
        "packages/pincer_discord/lib/pincer/channels/discord.ex"
      ]
    },
    %{
      library: :slack_elixir,
      prefixes: ["Slack"],
      apps: [:slack_elixir],
      package: "pincer_slack",
      edges: [
        "packages/pincer_slack/lib/pincer/channels/slack/api.ex",
        # Defines `Pincer.Channels.Slack.Handler` (`use Slack.Bot`) and supervises
        # `Slack.Supervisor`.
        "packages/pincer_slack/lib/pincer/channels/slack.ex"
      ]
    }
  ]

  # {file, library, epic that removes it (or the reason it stays)}
  @known_exceptions [
    # Telegram (Telegex, ExGram): removed by the PRD-exgram epics named on each entry.
    {"config/config.exs", :telegram, "E4-01: config :telegex leaves with the dependency"},
    {"lib/pincer/adapters/attachment_fetcher.ex", :telegram,
     "E2-03: download token from Pincer config"},
    {"lib/pincer/core/ux/channel_interaction_policy.ex", :telegram,
     "E2-01: Pincer-owned inline keyboards"},
    {"packages/pincer_telegram/lib/pincer/channels/telegram/commands.ex", :telegram,
     "E2-01: Pincer-owned inline keyboards"},
    {"packages/pincer_telegram/lib/pincer/channels/telegram/media.ex", :telegram,
     "E2-03: download token from Pincer config"},
    {"packages/pincer_telegram/lib/pincer/channels/telegram/menu.ex", :telegram,
     "E2-01: Pincer-owned inline keyboards"},
    {"packages/pincer_telegram/lib/pincer/channels/telegram/rich_message.ex", :telegram,
     "E1-02: Pincer-owned Telegram.Error"},
    {"packages/pincer_telegram/lib/pincer/channels/telegram/session.ex", :telegram,
     "E1-03: send_chat_action joins the behaviour; E2-01: Pincer-owned inline keyboards"},
    {"packages/pincer_telegram/lib/pincer/channels/telegram/transport.ex", :telegram,
     "E1-02: Pincer-owned Telegram.Error"}
  ]

  @scanned_globs [
    "lib/**/*.{ex,exs}",
    "config/**/*.exs",
    "mix.exs",
    "packages/*/lib/**/*.{ex,exs}",
    "packages/*/config/**/*.exs",
    "packages/*/mix.exs"
  ]

  test "every declared edge module exists" do
    missing =
      for %{edges: edges} <- @libraries, edge <- edges, not File.regular?(edge), do: edge

    assert missing == [], "Declared edge modules not found: #{inspect(missing)}"
  end

  test "no vendor library is named outside its edge modules, except the known exceptions" do
    offenders = offenders()
    known = MapSet.new(@known_exceptions, fn {file, library, _epic} -> {file, library} end)

    unexpected = offenders |> Map.keys() |> Enum.reject(&MapSet.member?(known, &1)) |> Enum.sort()

    assert unexpected == [],
           "Vendor library named outside its edge modules:\n" <>
             Enum.map_join(unexpected, "\n", fn {file, library} = key ->
               lines = offenders |> Map.fetch!(key) |> Enum.join(", ")
               "  #{file}:#{lines} names #{inspect(library)}"
             end)
  end

  test "every known exception still occurs (the list only shrinks)" do
    offenders = offenders()

    stale =
      for {file, library, epic} <- @known_exceptions,
          not Map.has_key?(offenders, {file, library}),
          do: "  #{file} (#{inspect(library)}, #{epic})"

    assert stale == [],
           "Known exceptions that no longer occur; remove them from @known_exceptions:\n" <>
             Enum.join(stale, "\n")
  end

  test "what counts as a mention" do
    telegram = Enum.find(@libraries, &(&1.library == :telegram))
    slack = Enum.find(@libraries, &(&1.library == :slack_elixir))
    nostrum = Enum.find(@libraries, &(&1.library == :nostrum))
    mentions? = fn line, entry -> mention_lines([line], entry) == [1] end

    assert mentions?.("    {Slack.Supervisor, []}", slack)
    assert mentions?.("    Elixir.Slack.API.post(method, token, payload)", slack)
    assert mentions?.("  # Handles events with the Slack.Bot behaviour", slack)
    assert mentions?.("    {:slack_elixir, \"~> 1.2\"}", slack)
    refute mentions?.("    Pincer.Channels.Slack.API.Adapter", slack)
    refute mentions?.("  Slack channel implementation (Socket Mode).", slack)

    assert mentions?.("    ExGram.send_message(chat_id, text, opts)", telegram)
    assert mentions?.("    Application.get_env(:ex_gram, :token)", telegram)
    assert mentions?.("    {:error, %Telegex.Error{}}", telegram)
    refute mentions?.("    Pincer.ExGram.Thing", telegram)
    refute mentions?.("    Application.get_env(:pincer, :ex_gram_adapter)", telegram)

    assert mentions?.("  sends messages via Nostrum.", nostrum)
    assert mentions?.("    Application.ensure_all_started(:nostrum)", nostrum)
    refute mentions?.("    Application.get_env(:pincer, :nostrum_message_api)", nostrum)
    refute mentions?.("    use Pincer.Nostrum.Thing", nostrum)
  end

  test "known exceptions name an epic or a reason and are not duplicated" do
    keys = Enum.map(@known_exceptions, fn {file, library, _} -> {file, library} end)
    assert keys == Enum.uniq(keys)

    for {_file, library, epic} <- @known_exceptions do
      assert library in Enum.map(@libraries, & &1.library)
      assert is_binary(epic) and String.trim(epic) != ""
    end
  end

  # %{{file, library} => [line numbers]} for every mention not allowed by the table.
  defp offenders do
    files = @scanned_globs |> Enum.flat_map(&Path.wildcard/1) |> Enum.uniq() |> Enum.sort()

    for file <- files,
        lines = file |> File.read!() |> String.split("\n"),
        %{library: library} = entry <- @libraries,
        not allowed?(file, entry),
        hits = mention_lines(lines, entry),
        hits != [],
        into: %{},
        do: {{file, library}, hits}
  end

  defp allowed?(file, %{package: package, edges: edges}) do
    file in edges or file == "packages/#{package}/mix.exs" or
      String.starts_with?(file, "packages/#{package}/config/")
  end

  defp mention_lines(lines, entry) do
    patterns = patterns(entry)

    for {line, number} <- Enum.with_index(lines, 1),
        Enum.any?(patterns, &Regex.match?(&1, line)),
        do: number
  end

  defp patterns(%{prefixes: prefixes, apps: apps}) do
    module_patterns =
      Enum.map(prefixes, fn prefix ->
        Regex.compile!("(?<![\\w.])(?:Elixir\\.)?#{Regex.escape(prefix)}\\.")
      end)

    app_patterns =
      Enum.map(apps, fn app ->
        Regex.compile!("(?<![\\w:]):#{Regex.escape(Atom.to_string(app))}(?![\\w?!])")
      end)

    module_patterns ++ app_patterns
  end
end
