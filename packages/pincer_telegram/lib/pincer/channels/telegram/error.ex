defmodule Pincer.Channels.Telegram.Error do
  @moduledoc """
  A failed Telegram Bot API call, in Pincer's terms (D3 of `plans/PRD-exgram.md`).

  The API adapters turn their library's errors into this struct, so the rest of the
  channel (transport, rich messages, session) never matches on a library struct.

    * `code`: the Bot API `error_code` (an integer) when Telegram answered and refused
      the request; `:network` when the request failed on the way (timeout, closed
      connection), so it may or may not have reached Telegram; `:client` when it
      failed before being sent (no token, a request the client could not build).
    * `description`: Telegram's description (`"Bad Request: message is not modified"`),
      or a short text for `:network` and `:client`.
    * `retry_after`: seconds to wait, on a 429.
  """

  @enforce_keys [:code]
  defstruct [:code, :description, :retry_after]

  @type t :: %__MODULE__{
          code: integer() | :network | :client,
          description: String.t() | nil,
          retry_after: non_neg_integer() | nil
        }

  @doc """
  An error Telegram answered with. `retry_after` falls back to the one in the
  description ("Too Many Requests: retry after 7") when the response had none.
  """
  @spec api(integer(), String.t() | nil, non_neg_integer() | nil) :: t()
  def api(code, description, retry_after \\ nil) when is_integer(code) do
    %__MODULE__{
      code: code,
      description: description,
      retry_after: retry_after || retry_after_from(code, description)
    }
  end

  @doc """
  A request that failed on the way to Telegram or back.
  """
  @spec network(String.t()) :: t()
  def network(description) when is_binary(description),
    do: %__MODULE__{code: :network, description: description}

  @doc """
  A request that failed before it was sent.
  """
  @spec client(String.t()) :: t()
  def client(description) when is_binary(description),
    do: %__MODULE__{code: :client, description: description}

  defp retry_after_from(429, description) when is_binary(description) do
    case Regex.run(~r/retry after (\d+)/i, description) do
      [_, seconds] -> String.to_integer(seconds)
      _ -> nil
    end
  end

  defp retry_after_from(_code, _description), do: nil
end
