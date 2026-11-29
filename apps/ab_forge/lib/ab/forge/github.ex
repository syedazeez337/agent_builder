defmodule AB.Forge.GitHub do
  @moduledoc """
  GitHub REST API adapter implementing `AB.Forge` over `AB.HTTPC`.

  ## Guarantees

    * **Capability-scoped writes:** Write operations execute only through a
      dispatcher-owned `AB.Forge.Writer` process whose private state holds the
      write token. Read operations use the configured read token.
    * **Head-SHA guarded merges:** `merge_pull_request/5` always includes the
      expected head SHA in the REST `sha` field so GitHub refuses the merge
      (`409` or `405`) if the branch moved after review.
    * **Rate-limit awareness:** Honours `Retry-After`, `x-ratelimit-remaining`,
      `x-ratelimit-reset`, and `403` secondary rate limits with a bounded wait
      using the configured `AB.Observe.Clock`.
    * **Mandatory journaled writes and safe reconciliation:** Every write
      requires `:journal` and a stable `:intent_id`. Prior unresolved or
      ambiguous intents are refused until reconciled. Reconciliation returns
      `:unknown` (operator hold) whenever remote evidence is missing rather
      than assuming failure.
    * **Bounded pagination with truncation visibility:** Follows RFC 8288
      `Link` `rel="next"` headers resolved against the current request URL on
      the configured origin up to `:max_pages`, and returns `%AB.Forge.Page{}`
      (or `truncated?` on `%AB.Forge.CombinedStatus{}`).
  """

  @behaviour AB.Forge

  alias AB.Data.{Hash, JSON}

  alias AB.Forge.{
    CheckRun,
    CombinedStatus,
    Comment,
    CommitStatus,
    Effects,
    Error,
    MergeResult,
    Page,
    Pagination,
    PullRequest,
    RateLimiter,
    Supervisor,
    Telemetry,
    Types,
    Writer
  }

  alias AB.HTTPC.Error, as: HTTPClientError
  alias AB.HTTPC.Response
  alias AB.Journal.EffectIntent
  alias AB.Observe.{Clock, Fault}

  @op_create_pr "forge.github.create_pull_request"
  @op_create_comment "forge.github.create_comment"
  @op_merge_pr "forge.github.merge_pull_request"

  @allowed_merge_methods [:merge, :squash, :rebase]
  @per_page 100

  @impl AB.Forge
  @doc "Fetches a GitHub pull request by number."
  @spec get_pull_request(AB.Forge.client(), Types.repo(), pos_integer(), keyword()) ::
          {:ok, PullRequest.t()} | {:error, Error.t()}
  def get_pull_request(client, repo, number, opts \\ []) when is_list(opts) do
    Telemetry.span_request(%{adapter: :github, operation: :get_pull_request}, fn ->
      with {:ok, config} <- Supervisor.fetch_config(client),
           {:ok, {owner, name}} <- parse_repo(repo),
           {:ok, num} <- validate_number(number),
           {:ok, token} <- resolve_read_token(config) do
        url = "#{config.base_url}/repos/#{owner}/#{name}/pulls/#{num}"

        case perform_request(config, :get, url, token, nil, opts) do
          {:ok, %Response{status: 200} = resp} ->
            decode_pull_request(resp.body)

          {:ok, %Response{} = resp} ->
            {:error, classify_http_error(resp, :get_pull_request)}

          {:error, %Error{} = err} ->
            {:error, %{err | operation: :get_pull_request}}
        end
      end
    end)
  end

  @impl AB.Forge
  @doc "Lists check runs for a commit SHA or ref, returning `%AB.Forge.Page{}`."
  @spec list_check_runs(AB.Forge.client(), Types.repo(), String.t(), keyword()) ::
          {:ok, Page.t(CheckRun.t())} | {:error, Error.t()}
  def list_check_runs(client, repo, ref, opts \\ []) when is_list(opts) do
    Telemetry.span_request(%{adapter: :github, operation: :list_check_runs}, fn ->
      with {:ok, config} <- Supervisor.fetch_config(client),
           {:ok, {owner, name}} <- parse_repo(repo),
           {:ok, valid_ref} <- validate_ref(ref),
           {:ok, token} <- resolve_read_token(config),
           {:ok, max_pages} <- resolve_max_pages(opts, config) do
        encoded_ref = URI.encode_www_form(valid_ref)

        url =
          "#{config.base_url}/repos/#{owner}/#{name}/commits/#{encoded_ref}/check-runs" <>
            "?per_page=#{@per_page}"

        case fetch_paginated(config, url, token, max_pages, opts, &decode_check_runs_page/1) do
          {:ok, %Page{} = page} -> {:ok, page}
          {:error, %Error{} = err} -> {:error, %{err | operation: :list_check_runs}}
        end
      end
    end)
  end

  @impl AB.Forge
  @doc "Fetches the combined commit status for a commit SHA or ref."
  @spec get_combined_status(AB.Forge.client(), Types.repo(), String.t(), keyword()) ::
          {:ok, CombinedStatus.t()} | {:error, Error.t()}
  def get_combined_status(client, repo, ref, opts \\ []) when is_list(opts) do
    Telemetry.span_request(%{adapter: :github, operation: :get_combined_status}, fn ->
      with {:ok, config} <- Supervisor.fetch_config(client),
           {:ok, {owner, name}} <- parse_repo(repo),
           {:ok, valid_ref} <- validate_ref(ref),
           {:ok, token} <- resolve_read_token(config),
           {:ok, max_pages} <- resolve_max_pages(opts, config) do
        encoded_ref = URI.encode_www_form(valid_ref)

        url =
          "#{config.base_url}/repos/#{owner}/#{name}/commits/#{encoded_ref}/status" <>
            "?per_page=#{@per_page}"

        case fetch_combined_status_pages(config, url, token, max_pages, opts) do
          {:ok, combined} -> {:ok, combined}
          {:error, %Error{} = err} -> {:error, %{err | operation: :get_combined_status}}
        end
      end
    end)
  end

  @impl AB.Forge
  @doc "Lists conversation comments on a pull request or issue, returning `%AB.Forge.Page{}`."
  @spec list_comments(AB.Forge.client(), Types.repo(), pos_integer(), keyword()) ::
          {:ok, Page.t(Comment.t())} | {:error, Error.t()}
  def list_comments(client, repo, number, opts \\ []) when is_list(opts) do
    Telemetry.span_request(%{adapter: :github, operation: :list_comments}, fn ->
      with {:ok, config} <- Supervisor.fetch_config(client),
           {:ok, {owner, name}} <- parse_repo(repo),
           {:ok, num} <- validate_number(number),
           {:ok, token} <- resolve_read_token(config),
           {:ok, max_pages} <- resolve_max_pages(opts, config) do
        url =
          "#{config.base_url}/repos/#{owner}/#{name}/issues/#{num}/comments" <>
            "?per_page=#{@per_page}"

        case fetch_paginated(config, url, token, max_pages, opts, &decode_comments_page/1) do
          {:ok, %Page{} = page} -> {:ok, page}
          {:error, %Error{} = err} -> {:error, %{err | operation: :list_comments}}
        end
      end
    end)
  end

  @impl AB.Forge
  @doc """
  Creates a comment on a pull request or issue through a dispatcher-owned
  `AB.Forge.Writer`.
  """
  @spec create_comment(Writer.writer(), Types.repo(), pos_integer(), String.t(), keyword()) ::
          {:ok, Comment.t()} | {:error, Error.t()}
  def create_comment(writer, repo, number, body, opts \\ []) when is_list(opts) do
    Writer.create_comment(writer, repo, number, body, opts)
  end

  @impl AB.Forge
  @doc """
  Creates a pull request through a dispatcher-owned `AB.Forge.Writer`.
  """
  @spec create_pull_request(Writer.writer(), Types.repo(), map() | keyword(), keyword()) ::
          {:ok, PullRequest.t()} | {:error, Error.t()}
  def create_pull_request(writer, repo, params, opts \\ []) when is_list(opts) do
    Writer.create_pull_request(writer, repo, params, opts)
  end

  @impl AB.Forge
  @doc """
  Merges a pull request with the expected head SHA through a dispatcher-owned
  `AB.Forge.Writer`.
  """
  @spec merge_pull_request(
          Writer.writer(),
          Types.repo(),
          pos_integer(),
          String.t(),
          keyword()
        ) :: {:ok, MergeResult.t()} | {:error, Error.t()}
  def merge_pull_request(writer, repo, number, expected_head_sha, opts \\ [])
      when is_list(opts) do
    Writer.merge_pull_request(writer, repo, number, expected_head_sha, opts)
  end

  @doc false
  @spec do_create_comment(
          AB.Forge.client(),
          (-> String.t()),
          Types.repo(),
          pos_integer(),
          String.t(),
          keyword()
        ) :: {:ok, Comment.t()} | {:error, Error.t()}
  def do_create_comment(client, token_reader, repo, number, body, opts)
      when is_function(token_reader, 0) and is_list(opts) do
    Telemetry.span_request(%{adapter: :github, operation: :create_comment}, fn ->
      with {:ok, config} <- Supervisor.fetch_config(client),
           {:ok, journal} <- Effects.require_journal(opts),
           {:ok, intent_id} <- Effects.require_intent_id(opts),
           {:ok, {owner, name}} <- parse_repo(repo),
           {:ok, num} <- validate_number(number),
           {:ok, valid_body} <- validate_non_empty_string(:body, body),
           {:ok, intent} <- build_comment_intent(owner, name, num, valid_body, intent_id) do
        j_timeout = Keyword.get(opts, :journal_timeout, Effects.default_timeout())
        marked_body = Effects.append_marker(valid_body, intent.id)
        url = "#{config.base_url}/repos/#{owner}/#{name}/issues/#{num}/comments"

        execute_journaled_write(
          journal,
          j_timeout,
          intent,
          :create_comment,
          fn ->
            perform_request(config, :post, url, token_reader, %{"body" => marked_body}, opts)
          end,
          fn
            %Response{status: status, body: resp_body} when status in [200, 201] ->
              case decode_comment_body(resp_body) do
                {:ok, comment} ->
                  {:succeeded, comment, %{"comment_id" => comment.id, "status" => status}}

                {:error, _err} ->
                  {:ambiguous, :malformed_success_response, %{"status" => status}}
              end

            %Response{status: status} when status >= 500 ->
              {:ambiguous, {:http_status, status}, %{"status" => status}}

            %Response{} = resp ->
              err = classify_http_error(resp, :create_comment, intent.id)
              {:failed, err, %{"status" => resp.status, "error_type" => Atom.to_string(err.type)}}
          end
        )
      end
    end)
  end

  @doc false
  @spec do_create_pull_request(
          AB.Forge.client(),
          (-> String.t()),
          Types.repo(),
          map() | keyword(),
          keyword()
        ) :: {:ok, PullRequest.t()} | {:error, Error.t()}
  def do_create_pull_request(client, token_reader, repo, params, opts)
      when is_function(token_reader, 0) and is_list(opts) do
    Telemetry.span_request(%{adapter: :github, operation: :create_pull_request}, fn ->
      with {:ok, config} <- Supervisor.fetch_config(client),
           {:ok, journal} <- Effects.require_journal(opts),
           {:ok, intent_id} <- Effects.require_intent_id(opts),
           {:ok, {owner, name}} <- parse_repo(repo),
           {:ok, pr_params} <- validate_pr_params(params),
           {:ok, intent} <- build_create_pr_intent(owner, name, pr_params, intent_id) do
        j_timeout = Keyword.get(opts, :journal_timeout, Effects.default_timeout())
        marked_body = Effects.append_marker(pr_params.body, intent.id)
        url = "#{config.base_url}/repos/#{owner}/#{name}/pulls"

        payload = %{
          "title" => pr_params.title,
          "head" => pr_params.head,
          "base" => pr_params.base,
          "body" => marked_body,
          "draft" => pr_params.draft
        }

        execute_journaled_write(
          journal,
          j_timeout,
          intent,
          :create_pull_request,
          fn ->
            perform_request(config, :post, url, token_reader, payload, opts)
          end,
          fn
            %Response{status: status, body: resp_body} when status in [200, 201] ->
              case decode_pull_request(resp_body) do
                {:ok, pr} ->
                  {:succeeded, pr,
                   %{"pull_number" => pr.number, "head_sha" => pr.head_sha, "status" => status}}

                {:error, _err} ->
                  {:ambiguous, :malformed_success_response, %{"status" => status}}
              end

            %Response{status: status} when status >= 500 ->
              {:ambiguous, {:http_status, status}, %{"status" => status}}

            %Response{} = resp ->
              err = classify_http_error(resp, :create_pull_request, intent.id)
              {:failed, err, %{"status" => resp.status, "error_type" => Atom.to_string(err.type)}}
          end
        )
      end
    end)
  end

  @doc false
  @spec do_merge_pull_request(
          AB.Forge.client(),
          (-> String.t()),
          Types.repo(),
          pos_integer(),
          String.t(),
          keyword()
        ) :: {:ok, MergeResult.t()} | {:error, Error.t()}
  def do_merge_pull_request(client, token_reader, repo, number, expected_head_sha, opts)
      when is_function(token_reader, 0) and is_list(opts) do
    Telemetry.span_request(%{adapter: :github, operation: :merge_pull_request}, fn ->
      with {:ok, config} <- Supervisor.fetch_config(client),
           {:ok, journal} <- Effects.require_journal(opts),
           {:ok, intent_id} <- Effects.require_intent_id(opts),
           {:ok, {owner, name}} <- parse_repo(repo),
           {:ok, num} <- validate_number(number),
           {:ok, sha} <- validate_ref(expected_head_sha),
           {:ok, merge_payload} <- build_merge_payload(sha, opts),
           {:ok, intent} <- build_merge_intent(owner, name, num, sha, intent_id) do
        j_timeout = Keyword.get(opts, :journal_timeout, Effects.default_timeout())
        url = "#{config.base_url}/repos/#{owner}/#{name}/pulls/#{num}/merge"

        execute_journaled_write(
          journal,
          j_timeout,
          intent,
          :merge_pull_request,
          fn ->
            perform_request(config, :put, url, token_reader, merge_payload, opts)
          end,
          fn
            %Response{status: 200, body: resp_body} ->
              case decode_merge_result(resp_body) do
                {:ok, %MergeResult{merged: true} = result} ->
                  {:succeeded, result, %{"merged" => true, "sha" => result.sha, "status" => 200}}

                {:ok, %MergeResult{merged: false}} ->
                  err =
                    Error.new(:not_mergeable, :merge_returned_false,
                      status: 200,
                      intent_id: intent.id,
                      operation: :merge_pull_request
                    )

                  {:failed, err, %{"merged" => false, "status" => 200}}

                {:error, _err} ->
                  {:ambiguous, :malformed_success_response, %{"status" => 200}}
              end

            %Response{status: 409} ->
              err =
                Error.new(:head_mismatch, :head_sha_mismatch,
                  status: 409,
                  intent_id: intent.id,
                  operation: :merge_pull_request
                )

              {:failed, err, %{"status" => 409, "error_type" => "head_mismatch"}}

            %Response{status: 405} = resp ->
              type = classify_405_merge(resp.body)

              err =
                Error.new(type, type,
                  status: 405,
                  intent_id: intent.id,
                  operation: :merge_pull_request
                )

              {:failed, err, %{"status" => 405, "error_type" => Atom.to_string(type)}}

            %Response{status: status} when status >= 500 ->
              {:ambiguous, {:http_status, status}, %{"status" => status}}

            %Response{} = resp ->
              err = classify_http_error(resp, :merge_pull_request, intent.id)
              {:failed, err, %{"status" => resp.status, "error_type" => Atom.to_string(err.type)}}
          end
        )
      end
    end)
  end

  @impl AB.Forge
  @doc """
  Returns a read-only reconciliation checker for `AB.Journal.reconcile/3`.
  """
  @spec reconciliation_checker(AB.Forge.client(), keyword()) :: AB.Forge.reconciliation_checker()
  def reconciliation_checker(client, opts \\ []) when is_atom(client) and is_list(opts) do
    fn %EffectIntent{} = intent ->
      reconcile_intent(client, intent, opts)
    end
  end

  @doc """
  Reconciles a single GitHub write `AB.Journal.EffectIntent` by inspecting
  remote GitHub state (read-only). Never dispatches a write.

  Missing remote evidence returns `:unknown` (placing the intent on operator
  hold) rather than `:failed`, unless a definitive remote state proves the
  guarded write could not have succeeded.
  """
  @spec reconcile_intent(AB.Forge.client(), EffectIntent.t(), keyword()) ::
          AB.Forge.reconciliation_result()
  def reconcile_intent(client, %EffectIntent{operation: op, arguments: args}, opts \\ [])
      when is_atom(client) and is_list(opts) do
    verdict =
      case op do
        @op_merge_pr ->
          reconcile_merge(client, args, opts)

        @op_create_comment ->
          reconcile_comment(client, args, opts)

        @op_create_pr ->
          reconcile_pull_request(client, args, opts)

        _other ->
          :unknown
      end

    Telemetry.emit(
      [:ab, :forge, :reconcile, :check],
      %{count: 1},
      %{operation: op, verdict: verdict}
    )

    verdict
  end

  # --- Reconciliation helpers (read-only) ---

  defp reconcile_merge(
         client,
         %{
           "owner" => owner,
           "repo" => repo,
           "pull_number" => number,
           "expected_head_sha" => expected_sha
         },
         opts
       ) do
    case get_pull_request(client, {owner, repo}, number, opts) do
      {:ok, %PullRequest{merged: true, head_sha: ^expected_sha}} ->
        :succeeded

      {:ok, %PullRequest{merged: true}} ->
        # Definitively merged at a different SHA than expected_sha.
        :failed

      {:ok, %PullRequest{}} ->
        # Any unmerged PR (even at a different head, which could be force-pushed back)
        # cannot definitively rule out an in-flight merge; hold for operator.
        :unknown

      {:error, _err} ->
        :unknown
    end
  end

  defp reconcile_merge(_client, _args, _opts), do: :unknown

  defp reconcile_comment(
         client,
         %{
           "owner" => owner,
           "repo" => repo,
           "pull_number" => number,
           "idempotency_marker" => marker
         },
         opts
       ) do
    case list_comments(client, {owner, repo}, number, opts) do
      {:ok, %Page{items: comments}} ->
        if Enum.any?(comments, &Effects.contains_marker?(&1.body, marker)) do
          :succeeded
        else
          :unknown
        end

      {:error, _err} ->
        :unknown
    end
  end

  defp reconcile_comment(_client, _args, _opts), do: :unknown

  defp reconcile_pull_request(
         client,
         %{
           "owner" => owner,
           "repo" => repo,
           "head" => head,
           "base" => base,
           "idempotency_marker" => marker
         },
         opts
       ) do
    with {:ok, config} <- Supervisor.fetch_config(client),
         {:ok, token} <- resolve_read_token(config),
         {:ok, max_pages} <- resolve_max_pages(opts, config) do
      head_filter = if String.contains?(head, ":"), do: head, else: "#{owner}:#{head}"

      query =
        URI.encode_query(%{
          "state" => "all",
          "head" => head_filter,
          "base" => base,
          "per_page" => Integer.to_string(@per_page)
        })

      url = "#{config.base_url}/repos/#{owner}/#{repo}/pulls?#{query}"

      case fetch_paginated(config, url, token, max_pages, opts, &decode_pull_requests_page/1) do
        {:ok, %Page{items: prs}} ->
          if Enum.any?(prs, &Effects.contains_marker?(&1.body, marker)) do
            :succeeded
          else
            :unknown
          end

        {:error, _err} ->
          :unknown
      end
    else
      _ -> :unknown
    end
  end

  defp reconcile_pull_request(_client, _args, _opts), do: :unknown

  # --- Journaled write execution ---

  defp execute_journaled_write(journal, j_timeout, intent, op, send_fun, classify_resp) do
    with :ok <- Effects.ensure_not_started(journal, intent, j_timeout),
         :ok <- Effects.record_intent(journal, intent, j_timeout) do
      case Fault.point([:ab_forge, :write, op], %{operation: op, intent_id: intent.id}) do
        {:error, reason} ->
          err =
            Error.new(:unknown_outcome, {:fault_injected, reason},
              intent_id: intent.id,
              operation: op
            )

          finish_ambiguous(journal, intent, j_timeout, %{"reason" => "fault_injected"}, err)

        :ok ->
          case send_fun.() do
            {:ok, %Response{} = resp} ->
              handle_write_response(journal, intent, j_timeout, op, resp, classify_resp)

            {:error, %Error{type: :rate_limited} = err} ->
              details = %{"error_type" => "rate_limited"}

              case Effects.record_outcome(journal, intent, :failed, details, j_timeout) do
                :ok -> {:error, %{err | intent_id: intent.id, operation: op}}
                {:error, j_err} -> {:error, %{j_err | operation: op}}
              end

            {:error, %Error{} = err} ->
              unknown =
                Error.new(:unknown_outcome, err.reason,
                  intent_id: intent.id,
                  operation: op,
                  message:
                    "Forge #{op} outcome is unknown after #{err.type} failure; reconcile intent #{intent.id}"
                )

              details = %{"error_type" => Atom.to_string(err.type)}
              finish_ambiguous(journal, intent, j_timeout, details, unknown)
          end
      end
    else
      {:error, %Error{} = err} ->
        {:error, %{err | operation: op}}
    end
  end

  defp handle_write_response(journal, intent, j_timeout, op, resp, classify_resp) do
    case classify_resp.(resp) do
      {:succeeded, value, details} ->
        case Effects.record_outcome(journal, intent, :succeeded, details, j_timeout) do
          :ok -> {:ok, value}
          {:error, j_err} -> {:error, %{j_err | operation: op}}
        end

      {:failed, %Error{} = err, details} ->
        case Effects.record_outcome(journal, intent, :failed, details, j_timeout) do
          :ok -> {:error, err}
          {:error, j_err} -> {:error, %{j_err | operation: op}}
        end

      {:ambiguous, reason, details} ->
        err =
          Error.new(:unknown_outcome, reason,
            status: resp.status,
            intent_id: intent.id,
            operation: op
          )

        finish_ambiguous(journal, intent, j_timeout, details, err)
    end
  end

  defp finish_ambiguous(journal, intent, j_timeout, details, error) do
    case Effects.record_outcome(journal, intent, :ambiguous, details, j_timeout) do
      :ok -> {:error, error}
      {:error, j_err} -> {:error, %{j_err | operation: error.operation}}
    end
  end

  # --- HTTP execution with rate-limit awareness ---

  defp perform_request(config, method, url, token, json_body, opts) do
    max_retries = Keyword.get(opts, :max_rate_limit_retries, config.max_rate_limit_retries)
    max_wait_ms = Keyword.get(opts, :max_rate_limit_wait_ms, config.max_rate_limit_wait_ms)

    do_perform_request(
      config,
      method,
      url,
      token,
      json_body,
      opts,
      0,
      max_retries,
      max_wait_ms
    )
  end

  defp do_perform_request(
         config,
         method,
         url,
         token,
         json_body,
         opts,
         attempt,
         max_retries,
         max_wait_ms
       ) do
    with :ok <- await_rate_limit_window(config, max_wait_ms) do
      headers = build_headers(config, token)
      timeout = Keyword.get(opts, :request_timeout, config.request_timeout)

      req_opts =
        [
          method: method,
          url: url,
          headers: headers,
          retry: :never,
          request_timeout: timeout
        ]
        |> maybe_put_json(json_body)

      httpc_opts = [client: config.httpc_client]

      http_result =
        if Code.ensure_loaded?(config.httpc) and function_exported?(config.httpc, :request, 2) do
          try do
            config.httpc.request(req_opts, httpc_opts)
          rescue
            exception -> {:error, {:transport_exception, exception.__struct__}}
          catch
            kind, _reason -> {:error, {:transport_exit, kind}}
          end
        else
          {:error, {:invalid_httpc, config.httpc}}
        end

      case http_result do
        {:ok, %Response{} = resp} ->
          body_msg = extract_error_message(resp.body)

          case RateLimiter.record_response(
                 config.rate_limiter,
                 config.host_key,
                 resp.status,
                 resp.headers,
                 body_msg,
                 clock: config.clock,
                 secondary_default_wait_ms: config.secondary_default_wait_ms
               ) do
            :ok ->
              {:ok, resp}

            {:rate_limited, kind, wait_ms} ->
              handle_rate_limited(
                config,
                method,
                url,
                token,
                json_body,
                opts,
                attempt,
                max_retries,
                max_wait_ms,
                resp.status,
                kind,
                wait_ms
              )
          end

        {:error, %HTTPClientError{} = http_err} ->
          {:error, map_httpc_error(http_err)}

        {:error, reason} ->
          {:error, Error.new(:transport, reason, retryable?: false)}
      end
    end
  end

  defp await_rate_limit_window(config, max_wait_ms) do
    case RateLimiter.check_wait(config.rate_limit_table, config.host_key, config.clock) do
      :ok ->
        :ok

      {:wait, wait_ms, kind} when wait_ms <= max_wait_ms ->
        Telemetry.emit(
          [:ab, :forge, :rate_limit, :wait],
          %{wait_ms: wait_ms},
          %{host: config.host_key, kind: kind}
        )

        Clock.sleep(config.clock, wait_ms)
        :ok

      {:wait, wait_ms, kind} ->
        Telemetry.emit(
          [:ab, :forge, :rate_limit, :exceeded],
          %{wait_ms: wait_ms},
          %{host: config.host_key, kind: kind}
        )

        {:error,
         Error.new(:rate_limited, {:rate_limit_wait_exceeded, kind},
           retry_after_ms: wait_ms,
           retryable?: true
         )}
    end
  end

  defp handle_rate_limited(
         config,
         method,
         url,
         token,
         json_body,
         opts,
         attempt,
         max_retries,
         max_wait_ms,
         status,
         kind,
         wait_ms
       ) do
    if attempt < max_retries and wait_ms <= max_wait_ms do
      Telemetry.emit(
        [:ab, :forge, :rate_limit, :wait],
        %{wait_ms: wait_ms},
        %{host: config.host_key, kind: kind}
      )

      Clock.sleep(config.clock, wait_ms)

      do_perform_request(
        config,
        method,
        url,
        token,
        json_body,
        opts,
        attempt + 1,
        max_retries,
        max_wait_ms
      )
    else
      Telemetry.emit(
        [:ab, :forge, :rate_limit, :exceeded],
        %{wait_ms: wait_ms},
        %{host: config.host_key, kind: kind}
      )

      {:error,
       Error.new(:rate_limited, {:rate_limited, kind},
         status: status,
         retry_after_ms: wait_ms,
         retryable?: true
       )}
    end
  end

  # --- Pagination ---

  defp fetch_paginated(config, url, token, max_pages, opts, decode_page) do
    do_fetch_paginated(config, url, token, 1, max_pages, opts, decode_page, [])
  end

  defp do_fetch_paginated(config, url, token, page, max_pages, opts, decode_page, acc) do
    case perform_request(config, :get, url, token, nil, opts) do
      {:ok, %Response{status: 200} = resp} ->
        with {:ok, items} <- decode_page.(resp.body) do
          next_acc = Enum.reverse(items, acc)

          case Pagination.next_url(resp.headers, url, config.base_url) do
            :none ->
              {:ok, %Page{items: Enum.reverse(next_acc), pages_fetched: page, truncated?: false}}

            {:ok, next_url} when page < max_pages ->
              do_fetch_paginated(
                config,
                next_url,
                token,
                page + 1,
                max_pages,
                opts,
                decode_page,
                next_acc
              )

            {:ok, _next_url} ->
              {:ok, %Page{items: Enum.reverse(next_acc), pages_fetched: page, truncated?: true}}

            {:error, reason} ->
              {:error, Error.new(:malformed_response, {:invalid_pagination_link, reason})}
          end
        end

      {:ok, %Response{} = resp} ->
        {:error, classify_http_error(resp, nil)}

      {:error, %Error{} = err} ->
        {:error, err}
    end
  end

  defp fetch_combined_status_pages(config, url, token, max_pages, opts) do
    do_fetch_combined_status(config, url, token, 1, max_pages, opts, nil, [])
  end

  defp do_fetch_combined_status(config, url, token, page, max_pages, opts, base_meta, acc) do
    case perform_request(config, :get, url, token, nil, opts) do
      {:ok, %Response{status: 200} = resp} ->
        with {:ok, page_status} <- decode_combined_status(resp.body) do
          meta =
            base_meta ||
              %{
                state: page_status.state,
                sha: page_status.sha,
                total_count: page_status.total_count
              }

          next_acc = Enum.reverse(page_status.statuses, acc)

          case Pagination.next_url(resp.headers, url, config.base_url) do
            :none ->
              {:ok,
               %CombinedStatus{
                 state: meta.state,
                 sha: meta.sha,
                 total_count: meta.total_count,
                 statuses: Enum.reverse(next_acc),
                 pages_fetched: page,
                 truncated?: false
               }}

            {:ok, next_url} when page < max_pages ->
              do_fetch_combined_status(
                config,
                next_url,
                token,
                page + 1,
                max_pages,
                opts,
                meta,
                next_acc
              )

            {:ok, _next_url} ->
              {:ok,
               %CombinedStatus{
                 state: meta.state,
                 sha: meta.sha,
                 total_count: meta.total_count,
                 statuses: Enum.reverse(next_acc),
                 pages_fetched: page,
                 truncated?: true
               }}

            {:error, reason} ->
              {:error, Error.new(:malformed_response, {:invalid_pagination_link, reason})}
          end
        end

      {:ok, %Response{} = resp} ->
        {:error, classify_http_error(resp, :get_combined_status)}

      {:error, %Error{} = err} ->
        {:error, err}
    end
  end

  # --- JSON decoders (nested-shape safe, never raise) ---

  defp decode_pull_request(body) do
    with {:ok, map} <- decode_json_object(body) do
      parse_pull_request(map)
    end
  end

  defp decode_pull_requests_page(body) do
    with {:ok, list} <- decode_json_list(body) do
      parse_list(list, &parse_pull_request/1)
    end
  end

  defp parse_pull_request(map) when is_map(map) do
    with {:ok, head} <- require_map_field(map, "head", :invalid_pull_request_payload),
         {:ok, base} <- optional_map_field(map, "base", :invalid_pull_request_payload) do
      number = map["number"]
      merged = map["merged"] == true
      head_sha = head["sha"]
      raw_state = map["state"]

      state =
        cond do
          merged -> :merged
          raw_state == "open" -> :open
          raw_state == "closed" -> :closed
          true -> :invalid
        end

      if is_integer(number) and number > 0 and is_binary(head_sha) and head_sha != "" and
           state != :invalid do
        {:ok,
         %PullRequest{
           number: number,
           state: state,
           merged: merged,
           head_sha: head_sha,
           head_ref: optional_string(head["ref"]),
           base_ref: optional_string(base && base["ref"]),
           mergeable: optional_boolean(map["mergeable"]),
           mergeable_state: optional_string(map["mergeable_state"]),
           title: optional_string(map["title"]),
           body: optional_string(map["body"]),
           html_url: optional_string(map["html_url"]),
           draft: map["draft"] == true
         }}
      else
        {:error, Error.new(:malformed_response, :invalid_pull_request_payload)}
      end
    end
  end

  defp parse_pull_request(_other) do
    {:error, Error.new(:malformed_response, :invalid_pull_request_payload)}
  end

  defp decode_check_runs_page(body) do
    with {:ok, map} <- decode_json_object(body),
         runs when is_list(runs) <- map["check_runs"] do
      parse_list(runs, &parse_check_run/1)
    else
      {:error, %Error{} = err} -> {:error, err}
      _other -> {:error, Error.new(:malformed_response, :invalid_check_runs_payload)}
    end
  end

  defp parse_check_run(map) when is_map(map) do
    id = map["id"]
    name = map["name"]
    status = map["status"]

    if is_integer(id) and is_binary(name) and is_binary(status) do
      {:ok,
       %CheckRun{
         id: id,
         name: name,
         status: status,
         conclusion: optional_string(map["conclusion"]),
         head_sha: optional_string(map["head_sha"]),
         html_url: optional_string(map["html_url"]),
         started_at: optional_string(map["started_at"]),
         completed_at: optional_string(map["completed_at"])
       }}
    else
      {:error, Error.new(:malformed_response, :invalid_check_run_entry)}
    end
  end

  defp parse_check_run(_other) do
    {:error, Error.new(:malformed_response, :invalid_check_run_entry)}
  end

  defp decode_combined_status(body) do
    with {:ok, map} <- decode_json_object(body),
         state when is_binary(state) <- map["state"],
         sha when is_binary(sha) <- map["sha"],
         raw_statuses when is_list(raw_statuses) <- map["statuses"],
         {:ok, statuses} <- parse_list(raw_statuses, &parse_commit_status/1) do
      total_count =
        case map["total_count"] do
          n when is_integer(n) and n >= 0 -> n
          _ -> length(statuses)
        end

      {:ok,
       %CombinedStatus{
         state: state,
         sha: sha,
         total_count: total_count,
         statuses: statuses
       }}
    else
      {:error, %Error{} = err} -> {:error, err}
      _other -> {:error, Error.new(:malformed_response, :invalid_combined_status_payload)}
    end
  end

  defp parse_commit_status(map) when is_map(map) do
    context = map["context"]
    state = map["state"]

    if is_binary(context) and is_binary(state) do
      {:ok,
       %CommitStatus{
         id: if(is_integer(map["id"]), do: map["id"], else: nil),
         context: context,
         state: state,
         description: optional_string(map["description"]),
         target_url: optional_string(map["target_url"])
       }}
    else
      {:error, Error.new(:malformed_response, :invalid_commit_status_entry)}
    end
  end

  defp parse_commit_status(_other) do
    {:error, Error.new(:malformed_response, :invalid_commit_status_entry)}
  end

  defp decode_comments_page(body) do
    with {:ok, list} <- decode_json_list(body) do
      parse_list(list, &parse_comment/1)
    end
  end

  defp decode_comment_body(body) do
    with {:ok, map} <- decode_json_object(body) do
      parse_comment(map)
    end
  end

  defp parse_comment(map) when is_map(map) do
    with {:ok, user} <- optional_map_field(map, "user", :invalid_comment_entry) do
      id = map["id"]
      body = map["body"]

      if is_integer(id) and is_binary(body) do
        {:ok,
         %Comment{
           id: id,
           body: body,
           author: optional_string(user && user["login"]),
           created_at: optional_string(map["created_at"]),
           updated_at: optional_string(map["updated_at"]),
           html_url: optional_string(map["html_url"])
         }}
      else
        {:error, Error.new(:malformed_response, :invalid_comment_entry)}
      end
    end
  end

  defp parse_comment(_other) do
    {:error, Error.new(:malformed_response, :invalid_comment_entry)}
  end

  defp decode_merge_result(body) do
    with {:ok, map} <- decode_json_object(body) do
      if is_boolean(map["merged"]) do
        {:ok,
         %MergeResult{
           merged: map["merged"],
           sha: optional_string(map["sha"]),
           message: optional_string(map["message"])
         }}
      else
        {:error, Error.new(:malformed_response, :invalid_merge_payload)}
      end
    end
  end

  defp require_map_field(map, key, reason) do
    case Map.get(map, key) do
      inner when is_map(inner) -> {:ok, inner}
      _other -> {:error, Error.new(:malformed_response, reason)}
    end
  end

  defp optional_map_field(map, key, reason) do
    case Map.get(map, key) do
      nil -> {:ok, nil}
      inner when is_map(inner) -> {:ok, inner}
      _other -> {:error, Error.new(:malformed_response, reason)}
    end
  end

  defp decode_json_object(body) do
    case JSON.decode_object(body) do
      {:ok, map} -> {:ok, map}
      {:error, _reason} -> {:error, Error.new(:malformed_response, :invalid_json)}
    end
  end

  defp decode_json_list(body) do
    case JSON.decode(body) do
      {:ok, list} when is_list(list) -> {:ok, list}
      {:ok, _other} -> {:error, Error.new(:malformed_response, :expected_json_array)}
      {:error, _reason} -> {:error, Error.new(:malformed_response, :invalid_json)}
    end
  end

  defp parse_list(items, parser) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case parser.(item) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      error -> error
    end
  end

  # --- Helpers & validation ---

  defp build_headers(config, token_or_reader) do
    token = if is_function(token_or_reader, 0), do: token_or_reader.(), else: token_or_reader

    [
      {"accept", "application/vnd.github+json"},
      {"authorization", "Bearer " <> token},
      {"user-agent", config.user_agent},
      {"x-github-api-version", config.api_version}
    ]
  end

  defp maybe_put_json(req_opts, nil), do: req_opts
  defp maybe_put_json(req_opts, map), do: Keyword.put(req_opts, :json, map)

  defp resolve_read_token(%{read_token: token}) when is_binary(token) and token != "" do
    {:ok, token}
  end

  defp resolve_read_token(_config) do
    {:error, Error.new(:missing_credentials, :missing_read_token)}
  end

  defp resolve_max_pages(opts, config) do
    max_pages = Keyword.get(opts, :max_pages, config.max_pages)

    case Pagination.validate_max_pages(max_pages) do
      {:ok, n} -> {:ok, n}
      {:error, reason} -> {:error, Error.new(:invalid_input, reason)}
    end
  end

  defp parse_repo(repo) do
    case Types.parse_repo(repo) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, reason} -> {:error, Error.new(:invalid_input, reason)}
    end
  end

  defp validate_number(number) do
    case Types.validate_number(number) do
      {:ok, n} -> {:ok, n}
      {:error, reason} -> {:error, Error.new(:invalid_input, reason)}
    end
  end

  defp validate_ref(ref) do
    case Types.validate_ref(ref) do
      {:ok, valid} -> {:ok, valid}
      {:error, reason} -> {:error, Error.new(:invalid_input, reason)}
    end
  end

  defp validate_non_empty_string(field, val) when is_binary(val) do
    if String.trim(val) != "" and String.valid?(val) do
      {:ok, val}
    else
      {:error, Error.new(:invalid_input, {:invalid_field, field})}
    end
  end

  defp validate_non_empty_string(field, _other) do
    {:error, Error.new(:invalid_input, {:invalid_field, field})}
  end

  defp validate_pr_params(params) when is_list(params) do
    if Keyword.keyword?(params) do
      validate_pr_params(Map.new(params))
    else
      {:error, Error.new(:invalid_input, :invalid_pr_params)}
    end
  end

  defp validate_pr_params(params) when is_map(params) and not is_struct(params) do
    title = Map.get(params, :title) || Map.get(params, "title")
    head = Map.get(params, :head) || Map.get(params, "head")
    base = Map.get(params, :base) || Map.get(params, "base")
    body = Map.get(params, :body) || Map.get(params, "body")
    draft = Map.get(params, :draft, Map.get(params, "draft", false))

    with {:ok, valid_title} <- validate_non_empty_string(:title, title),
         {:ok, valid_head} <- validate_non_empty_string(:head, head),
         {:ok, valid_base} <- validate_non_empty_string(:base, base),
         :ok <- validate_optional_string(:body, body),
         :ok <- validate_boolean(:draft, draft) do
      {:ok, %{title: valid_title, head: valid_head, base: valid_base, body: body, draft: draft}}
    end
  end

  defp validate_pr_params(_other) do
    {:error, Error.new(:invalid_input, :invalid_pr_params)}
  end

  defp validate_optional_string(_field, nil), do: :ok

  defp validate_optional_string(field, value) when is_binary(value) do
    if String.valid?(value) do
      :ok
    else
      {:error, Error.new(:invalid_input, {:invalid_field, field})}
    end
  end

  defp validate_optional_string(field, _other) do
    {:error, Error.new(:invalid_input, {:invalid_field, field})}
  end

  defp validate_boolean(_field, value) when is_boolean(value), do: :ok

  defp validate_boolean(field, _other) do
    {:error, Error.new(:invalid_input, {:invalid_field, field})}
  end

  defp build_merge_payload(sha, opts) do
    merge_method = Keyword.get(opts, :merge_method)
    commit_title = Keyword.get(opts, :commit_title)
    commit_message = Keyword.get(opts, :commit_message)

    with :ok <- validate_merge_method(merge_method),
         :ok <- validate_optional_string(:commit_title, commit_title),
         :ok <- validate_optional_string(:commit_message, commit_message) do
      payload =
        %{"sha" => sha}
        |> maybe_put_map("merge_method", merge_method && Atom.to_string(merge_method))
        |> maybe_put_map("commit_title", commit_title)
        |> maybe_put_map("commit_message", commit_message)

      {:ok, payload}
    end
  end

  defp validate_merge_method(nil), do: :ok
  defp validate_merge_method(m) when m in @allowed_merge_methods, do: :ok

  defp validate_merge_method(other) do
    {:error, Error.new(:invalid_input, {:invalid_merge_method, other})}
  end

  defp build_comment_intent(owner, name, num, body, intent_id) do
    Effects.build_intent(
      @op_create_comment,
      %{
        "owner" => owner,
        "repo" => name,
        "pull_number" => num,
        "body_sha256" => Hash.sha256(body),
        "idempotency_marker" => Effects.marker(intent_id)
      },
      intent_id
    )
  end

  defp build_create_pr_intent(owner, name, pr_params, intent_id) do
    Effects.build_intent(
      @op_create_pr,
      %{
        "owner" => owner,
        "repo" => name,
        "head" => pr_params.head,
        "base" => pr_params.base,
        "idempotency_marker" => Effects.marker(intent_id)
      },
      intent_id
    )
  end

  defp build_merge_intent(owner, name, num, sha, intent_id) do
    Effects.build_intent(
      @op_merge_pr,
      %{
        "owner" => owner,
        "repo" => name,
        "pull_number" => num,
        "expected_head_sha" => sha
      },
      intent_id
    )
  end

  defp classify_405_merge(body) do
    case extract_error_message(body) do
      msg when is_binary(msg) ->
        down = String.downcase(msg)

        if String.contains?(down, "head branch was modified") or
             String.contains?(down, "head sha") or
             String.contains?(down, "mismatch") do
          :head_mismatch
        else
          :not_mergeable
        end

      _other ->
        :not_mergeable
    end
  end

  defp classify_http_error(%Response{status: status}, op, intent_id \\ nil) do
    {type, reason, retryable?} =
      case status do
        401 -> {:unauthorized, :unauthorized, false}
        403 -> {:forbidden, :forbidden, false}
        404 -> {:not_found, :not_found, false}
        405 -> {:not_mergeable, :method_not_allowed, false}
        409 -> {:head_mismatch, :conflict, false}
        422 -> {:validation_failed, :unprocessable_entity, false}
        429 -> {:rate_limited, :too_many_requests, true}
        s when s >= 500 -> {:http_status, {:server_error, s}, true}
        s -> {:http_status, {:unexpected_status, s}, false}
      end

    Error.new(type, reason,
      status: status,
      retryable?: retryable?,
      intent_id: intent_id,
      operation: op
    )
  end

  defp map_httpc_error(%HTTPClientError{type: :timeout, reason: reason}) do
    Error.new(:timeout, reason, retryable?: false)
  end

  defp map_httpc_error(%HTTPClientError{
         type: :rate_limited,
         reason: reason,
         retry_after_ms: retry_after_ms
       }) do
    Error.new(:rate_limited, reason, retry_after_ms: retry_after_ms, retryable?: true)
  end

  defp map_httpc_error(%HTTPClientError{type: type, reason: reason, retryable?: retryable?}) do
    Error.new(:transport, {type, reason}, retryable?: retryable?)
  end

  defp extract_error_message(body) when is_binary(body) and body != "" do
    case JSON.decode_object(body) do
      {:ok, %{"message" => msg}} when is_binary(msg) -> msg
      _ -> nil
    end
  end

  defp extract_error_message(_other), do: nil

  defp optional_string(val) when is_binary(val), do: val
  defp optional_string(_other), do: nil

  defp optional_boolean(val) when is_boolean(val), do: val
  defp optional_boolean(_other), do: nil

  defp maybe_put_map(map, _key, nil), do: map
  defp maybe_put_map(map, key, val), do: Map.put(map, key, val)
end
