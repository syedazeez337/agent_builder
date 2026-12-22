defmodule AB.Source.HTML do
  @moduledoc """
  Safe server-side HTML rendering for highlighted source tokens.
  """

  alias AB.Source.Lexer

  @doc "Renders a token list to escaped HTML spans."
  @spec render_tokens([Lexer.token()]) :: String.t()
  def render_tokens(tokens) when is_list(tokens) do
    tokens
    |> Enum.map(fn
      {:text, text} ->
        escape_html(text)

      {type, text} ->
        ["<span class=\"tok-", Atom.to_string(type), "\">", escape_html(text), "</span>"]
    end)
    |> IO.iodata_to_binary()
  end

  @doc "Escapes HTML special characters (`&`, `<`, `>`, `\"`, `'`)."
  @spec escape_html(binary()) :: binary()
  def escape_html(text) when is_binary(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
  end
end
