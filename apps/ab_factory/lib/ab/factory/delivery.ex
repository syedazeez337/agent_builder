defmodule AB.Factory.Delivery do
  @moduledoc false

  alias AB.Forge
  alias AB.Forge.{Effects, PullRequest, Writer}
  alias AB.Factory.ForgeHTTP
  alias AB.Journal.EffectIntent

  @request_opts [request_timeout: 15_000, max_rate_limit_retries: 0, max_rate_limit_wait_ms: 0]

  @spec branch(String.t()) :: String.t()
  def branch(id), do: "ab-factory/" <> id

  @spec open(map(), map(), AB.Journal.t(), String.t()) :: {:ok, term()} | {:error, term()}
  def open(ctx, issue, journal, id) do
    params = %{
      title: issue.fields["title"],
      body: pr_body(issue),
      head: branch(issue.id),
      base: issue.fields["base"]
    }

    write(ctx, fn writer ->
      Forge.create_pull_request(writer, ctx.repo, params, write_opts(journal, id))
    end)
  end

  defp pr_body(issue) do
    base_body = issue.fields["body"] || ""

    case get_in(issue.fields, ["receipt", "proof"]) do
      %{"digest" => digest, "entries" => [_ | _] = entries} ->
        lines =
          Enum.map(entries, fn entry ->
            cmd = entry |> Map.get("command", []) |> Enum.join(" ")

            "- `#{cmd}` (exit `#{Map.get(entry, "exit_status")}`, #{Map.get(entry, "duration_ms")} ms)"
          end)

        """
        #{base_body}

        ---
        ### Verification Proof
        - Candidate SHA: `#{issue.fields["head"]}`
        - Proof SHA-256: `#{digest}`
        #{Enum.join(lines, "\n")}
        """
        |> String.trim()

      _ ->
        base_body
    end
  end

  @spec merge(map(), map(), AB.Journal.t(), String.t()) :: {:ok, term()} | {:error, term()}
  def merge(ctx, issue, journal, id) do
    write(ctx, fn writer ->
      Forge.merge_pull_request(
        writer,
        ctx.repo,
        issue.fields["pr"],
        issue.fields["head"],
        write_opts(journal, id)
      )
    end)
  end

  @spec reconcile(map(), AB.Journal.EffectIntent.t()) :: :succeeded | :failed | :unknown
  def reconcile(ctx, intent),
    do: Forge.GitHub.reconcile_intent(ctx.client.name, intent, @request_opts)

  @spec pr_number(map(), map(), String.t(), map()) :: {:ok, pos_integer()} | {:error, term()}
  def pr_number(_ctx, %{fields: %{"head" => head}}, _, %{"head_sha" => head, "pull_number" => n})
      when is_integer(n) and n > 0, do: {:ok, n}

  def pr_number(ctx, issue, id, details) when map_size(details) == 0 do
    [owner, repo] = String.split(ctx.repo, "/")
    branch = branch(issue.id)
    head = issue.fields["head"]
    base = issue.fields["base"]
    marker = Effects.marker(id)
    prefix = URI.parse(ctx.client.base_url).path || ""
    path = "#{prefix}/repos/#{owner}/#{repo}/pulls"

    intent = %EffectIntent{
      id: id,
      operation: "forge.github.create_pull_request",
      arguments: %{
        "owner" => owner,
        "repo" => repo,
        "head" => branch,
        "base" => base,
        "idempotency_marker" => marker
      }
    }

    select = fn
      %{
        "number" => n,
        "body" => body,
        "head" => %{"sha" => ^head, "ref" => ^branch},
        "base" => %{"ref" => ^base}
      }
      when is_integer(n) and n > 0 ->
        if Effects.contains_marker?(body, marker), do: n

      _ ->
        nil
    end

    # Use Forge's configured rate limits for this lookup, including its
    # Retry-After policy. Forge decides whether the list proves the effect.
    with {:succeeded, [number]} <-
           ForgeHTTP.capture(path, select, fn ->
             Forge.GitHub.reconcile_intent(ctx.client.name, intent, request_timeout: 15_000)
           end),
         {:ok, %PullRequest{head_sha: ^head, base_ref: ^base, head_ref: ^branch}} <-
           Forge.GitHub.get_pull_request(ctx.client.name, ctx.repo, number,
             request_timeout: 15_000
           ) do
      {:ok, number}
    else
      _ -> {:error, :pr_lookup_unconfirmed}
    end
  end

  def pr_number(_, _, _, _), do: {:error, :pr_head_mismatch}

  defp write(ctx, fun) do
    # The dispatcher task owns the writer and shares its lifetime.
    with {:ok, writer} <-
           Writer.start_link(
             client: ctx.client.name,
             token_source: ctx.token_source,
             owner: self(),
             max_in_flight: 1
           ) do
      try do
        fun.(writer)
      after
        if Process.alive?(writer), do: GenServer.stop(writer, :normal, 5_000)
      end
    end
  end

  defp write_opts(journal, id),
    do: [journal: journal, intent_id: id, call_timeout: 30_000] ++ @request_opts
end
