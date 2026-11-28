defmodule AB.HTTPC.Redirect do
  @moduledoc false

  alias AB.HTTPC.{Error, Request}

  @max_redirects 5
  @redirect_statuses [301, 302, 303, 307, 308]

  @cross_origin_safe_headers MapSet.new([
                               "accept",
                               "accept-encoding",
                               "accept-language",
                               "cache-control",
                               "pragma",
                               "range",
                               "user-agent"
                             ])

  @safe_redirect_methods [:get, :head, :options]

  @body_headers MapSet.new([
                  "content-length",
                  "content-type",
                  "content-encoding",
                  "transfer-encoding"
                ])

  @spec max_redirects() :: pos_integer()
  def max_redirects, do: @max_redirects

  @spec redirect_status?(integer()) :: boolean()
  def redirect_status?(status) when is_integer(status), do: status in @redirect_statuses
  def redirect_status?(_), do: false

  @spec next_request(Request.t(), pos_integer(), map() | list(), non_neg_integer()) ::
          :no_redirect | {:redirect, Request.t()} | {:error, Error.t()}
  def next_request(%Request{redirect: false}, _status, _headers, _hops_left), do: :no_redirect

  def next_request(%Request{} = req, status, headers, hops_left) do
    if not redirect_status?(status) do
      :no_redirect
    else
      case fetch_location(headers) do
        nil ->
          :no_redirect

        location ->
          if hops_left <= 0 do
            {:error,
             Error.new(:redirect, :too_many_redirects,
               host: req.host_key,
               status: status,
               retryable?: false,
               message: "Exceeded maximum redirect limit (#{@max_redirects}) from #{req.host_key}"
             )}
          else
            build_redirect_request(req, status, location)
          end
      end
    end
  end

  defp build_redirect_request(%Request{} = req, status, location) do
    case resolve_location(req.url, location) do
      {:ok, target_url} ->
        {next_method, next_body, drop_body_headers?} = rewrite_method_and_body(req, status)
        downgrade? = scheme_downgrade?(req.url, target_url)
        cross_origin? = cross_origin?(req.url, target_url)

        cond do
          downgrade? ->
            {:error,
             Error.new(:redirect, :scheme_downgrade,
               host: req.host_key,
               status: status,
               retryable?: false,
               message: "Refused HTTPS-to-HTTP redirect downgrade from #{req.host_key}"
             )}

          cross_origin? and (next_body != nil or next_method not in @safe_redirect_methods) ->
            {:error,
             Error.new(:redirect, :cross_origin_body_redirect,
               host: req.host_key,
               status: status,
               retryable?: false,
               message:
                 "Refused cross-origin redirect that preserves request method or body from #{req.host_key}"
             )}

          true ->
            next_headers =
              req.headers
              |> maybe_filter_cross_origin_headers(cross_origin?)
              |> maybe_drop_headers(drop_body_headers?, @body_headers)

            opts = [
              method: next_method,
              url: target_url,
              headers: next_headers,
              body: next_body,
              idempotent: req.idempotent,
              retry: req.retry,
              allow_non_idempotent_retry: req.allow_non_idempotent_retry,
              receive_timeout: req.receive_timeout,
              chunk_timeout: req.chunk_timeout,
              request_timeout: req.request_timeout,
              pool_timeout: req.pool_timeout,
              concurrency_wait_timeout: req.concurrency_wait_timeout,
              max_response_bytes: req.max_response_bytes,
              compressed: req.compressed,
              redirect: req.redirect
            ]

            case Request.build(opts, []) do
              {:ok, next_req} ->
                {:redirect, next_req}

              {:error, %Error{reason: reason}} ->
                {:error,
                 Error.new(:redirect, {:invalid_redirect, reason},
                   host: req.host_key,
                   status: status,
                   retryable?: false,
                   message: "Rejected invalid redirect target from #{req.host_key}"
                 )}
            end
        end

      {:error, reason} ->
        {:error,
         Error.new(:redirect, {:invalid_redirect, reason},
           host: req.host_key,
           status: status,
           retryable?: false,
           message: "Rejected invalid redirect Location from #{req.host_key}"
         )}
    end
  end

  defp fetch_location(headers) when is_map(headers) do
    Enum.find_value(headers, fn {name, val} ->
      if String.downcase(to_string(name)) == "location" do
        first_non_empty(val)
      end
    end)
  end

  defp fetch_location(headers) when is_list(headers) do
    Enum.find_value(headers, fn
      {name, val} ->
        if String.downcase(to_string(name)) == "location", do: first_non_empty(val)

      _ ->
        nil
    end)
  end

  defp fetch_location(_), do: nil

  defp first_non_empty([first | _]) when is_binary(first), do: first_non_empty(first)

  defp first_non_empty(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp first_non_empty(_), do: nil

  defp resolve_location(base_url, location) do
    if String.contains?(location, ["\r", "\n", <<0>>]) do
      {:error, :invalid_location}
    else
      with :ok <- validate_location_port(location),
           {:ok, loc_uri} <- URI.new(location) do
        base_uri = URI.parse(base_url)
        merged = URI.merge(base_uri, loc_uri) |> URI.to_string()
        {:ok, merged}
      else
        _ -> {:error, :invalid_location}
      end
    end
  rescue
    _ -> {:error, :invalid_location}
  end

  defp validate_location_port("//" <> _ = scheme_relative) do
    Request.validate_raw_authority_port("http:" <> scheme_relative)
  end

  defp validate_location_port(location) do
    Request.validate_raw_authority_port(location)
  end

  defp rewrite_method_and_body(%Request{method: method, body: body}, 303) do
    if method in [:get, :head] do
      {method, body, false}
    else
      {:get, nil, true}
    end
  end

  defp rewrite_method_and_body(%Request{method: :post}, status) when status in [301, 302] do
    {:get, nil, true}
  end

  defp rewrite_method_and_body(%Request{method: method, body: body}, _status) do
    {method, body, false}
  end

  defp scheme_downgrade?(from_url, to_url) do
    from = URI.parse(from_url)
    to = URI.parse(to_url)
    from_scheme = String.downcase(from.scheme || "")
    to_scheme = String.downcase(to.scheme || "")

    from_scheme == "https" and to_scheme == "http"
  end

  defp cross_origin?(from_url, to_url) do
    from = URI.parse(from_url)
    to = URI.parse(to_url)
    from_scheme = String.downcase(from.scheme || "")
    to_scheme = String.downcase(to.scheme || "")
    from_host = String.downcase(from.host || "")
    to_host = String.downcase(to.host || "")
    from_port = from.port || default_port(from_scheme)
    to_port = to.port || default_port(to_scheme)

    from_scheme != to_scheme or from_host != to_host or from_port != to_port
  end

  defp default_port("https"), do: 443
  defp default_port("http"), do: 80
  defp default_port(_), do: nil

  defp maybe_filter_cross_origin_headers(headers, false), do: headers

  defp maybe_filter_cross_origin_headers(headers, true) do
    Enum.filter(headers, fn {name, _value} ->
      MapSet.member?(@cross_origin_safe_headers, name)
    end)
  end

  defp maybe_drop_headers(headers, false, _drop_set), do: headers

  defp maybe_drop_headers(headers, true, drop_set) do
    Enum.reject(headers, fn {name, _value} -> MapSet.member?(drop_set, name) end)
  end
end
