defmodule AB.HTTP.Plug.SecurityHeaders do
  @moduledoc """
  Plug that applies defensive HTTP response headers to every response.

  Replaces Plug's default `cache-control` header (`max-age=0, private,
  must-revalidate`) with `no-store` and sets missing defensive headers without
  overwriting explicit values set before or after this plug.

  Default headers:

    * `x-content-type-options: nosniff`
    * `x-frame-options: DENY`
    * `referrer-policy: no-referrer`
    * `cache-control: no-store`
  """

  @behaviour Plug

  import Plug.Conn

  @plug_default_cache_control ["max-age=0, private, must-revalidate"]

  @type frame_option :: :deny | :sameorigin | String.t()
  @type options :: [
          frame_options: frame_option(),
          cache_control: String.t(),
          referrer_policy: String.t()
        ]

  @impl Plug
  @doc """
  Initializes security header defaults.

  Raises `ArgumentError` on invalid options.
  """
  @spec init(options()) :: [{String.t(), String.t()}]
  def init(opts \\ []) do
    opts =
      Keyword.validate!(opts,
        frame_options: :deny,
        cache_control: "no-store",
        referrer_policy: "no-referrer"
      )

    frame_options = normalize_frame_options!(opts[:frame_options])
    cache_control = normalize_header_value!(:cache_control, opts[:cache_control])
    referrer_policy = normalize_header_value!(:referrer_policy, opts[:referrer_policy])

    [
      {"x-content-type-options", "nosniff"},
      {"x-frame-options", frame_options},
      {"referrer-policy", referrer_policy},
      {"cache-control", cache_control}
    ]
  end

  @impl Plug
  @doc "Applies default security headers without overwriting explicit header values."
  @spec call(Plug.Conn.t(), [{String.t(), String.t()}]) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, headers) do
    Enum.reduce(headers, conn, fn {name, value}, acc ->
      case {name, get_resp_header(acc, name)} do
        {"cache-control", current} when current in [[], @plug_default_cache_control] ->
          put_resp_header(acc, name, value)

        {_name, []} ->
          put_resp_header(acc, name, value)

        _already_set ->
          acc
      end
    end)
  end

  defp normalize_frame_options!(:deny), do: "DENY"
  defp normalize_frame_options!(:sameorigin), do: "SAMEORIGIN"

  defp normalize_frame_options!(value) when is_binary(value) and byte_size(value) > 0 do
    normalize_header_value!(:frame_options, value)
  end

  defp normalize_frame_options!(other) do
    raise ArgumentError, "invalid :frame_options: #{inspect(other)}"
  end

  defp normalize_header_value!(key, value) when is_binary(value) and byte_size(value) > 0 do
    if String.contains?(value, ["\r", "\n", <<0>>]) do
      raise ArgumentError, "invalid header characters in #{inspect(key)}"
    else
      value
    end
  end

  defp normalize_header_value!(key, other) do
    raise ArgumentError, "invalid #{inspect(key)}: #{inspect(other)}"
  end
end
