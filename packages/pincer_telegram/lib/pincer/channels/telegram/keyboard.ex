defmodule Pincer.Channels.Telegram.Keyboard do
  @moduledoc """
  Inline keyboards as plain maps in Bot API shape (`InlineKeyboardMarkup` and
  `InlineKeyboardButton`), so no client library's types reach the channel
  (`plans/PRD-exgram.md`, D3 and E2-01).

  Both API adapters send these maps as they are.
  """

  @type button :: %{text: String.t(), callback_data: String.t()}
  @type markup :: %{inline_keyboard: [[map()]]}

  @doc "A button that sends `callback_data` back when pressed."
  @spec button(String.t(), String.t()) :: button()
  def button(text, callback_data) when is_binary(text) and is_binary(callback_data),
    do: %{text: text, callback_data: callback_data}

  @doc "An inline keyboard from rows of buttons, in order."
  @spec inline([[map()]]) :: markup()
  def inline(rows) when is_list(rows), do: %{inline_keyboard: rows}

  @doc """
  The approval keyboard: one row with a button per `{label, payload}` of
  `PincerPorts.ChannelPolicy.approval_button_spec/0`, in order.
  """
  @spec approval([{String.t(), String.t()}]) :: markup()
  def approval(spec) when is_list(spec) do
    inline([Enum.map(spec, fn {label, payload} -> button(label, payload) end)])
  end
end
