defmodule Pincer.Channels.ChannelLibraryStartupTest do
  @moduledoc """
  How the Discord and Slack vendor libraries start (PRD-exgram, E0-02).

  The libraries are dependencies of their channel packages, not of the root app.
  Nostrum stays `runtime: false`: its code is loaded but the application starts only
  when the Discord channel starts it with a token. slack_elixir has no application
  callback and is started as a library of `pincer_slack`.
  """

  # Touches the global :nostrum application env.
  use ExUnit.Case, async: false

  alias Pincer.Channels.Discord

  @default_intents [:guild_messages, :message_content, :direct_messages]

  describe "boot" do
    test "nostrum is loaded but not started; slack_elixir is started" do
      started = Enum.map(Application.started_applications(), &elem(&1, 0))

      refute :nostrum in started
      assert Code.ensure_loaded?(Nostrum.Consumer)
      assert :slack_elixir in started
      assert Code.ensure_loaded?(Slack.Bot)
      assert :pincer_discord in started
      assert :pincer_slack in started
    end
  end

  describe "Discord.put_nostrum_env/1" do
    setup do
      saved = Application.get_all_env(:nostrum)

      on_exit(fn ->
        for {key, _} <- Application.get_all_env(:nostrum),
            do: Application.delete_env(:nostrum, key)

        for {key, value} <- saved, do: Application.put_env(:nostrum, key, value)
      end)

      Application.delete_env(:nostrum, :token)
      Application.delete_env(:nostrum, :gateway_intents)
      :ok
    end

    test "sets the token and the default gateway intents before Nostrum starts" do
      assert :ok = Discord.put_nostrum_env("a-token")

      assert Application.get_env(:nostrum, :token) == "a-token"
      assert Application.get_env(:nostrum, :gateway_intents) == @default_intents
    end

    test "keeps gateway intents an operator already configured" do
      Application.put_env(:nostrum, :gateway_intents, [:guilds])

      assert :ok = Discord.put_nostrum_env("a-token")

      assert Application.get_env(:nostrum, :gateway_intents) == [:guilds]
    end
  end
end
