defmodule AB.Web.ExplorerLive do
  @moduledoc """
  Native Code Explorer and Components Viewer (`/explorer`, Rung 23).

  Provides:
  * Multi-repository workspace switcher
  * File tree and fuzzy file/symbol finder
  * Full-text and symbol search with filters (`app`, `kind`, `path`)
  * Source viewer with server-side syntax highlighting (`AB.Source`), line
    numbers, folding toggles, breadcrumbs, outline, hover docs/specs,
    go-to-definition, and find-references
  * Components viewer showing signature, docs, specs, callers/callees,
    implemented behaviours, referencing tests, and git blame/history
  """

  use Phoenix.LiveView, layout: {AB.Web.Layouts, :root}

  alias AB.Index
  alias AB.Source
  alias AB.Web.Explorer.{Walkthrough, Workspace}

  @impl true
  def mount(params, _session, socket) do
    repos = Workspace.list_repos()
    repo_id = Map.get(params, "repo") || (List.first(repos) && List.first(repos).id)
    component_param = Map.get(params, "component")

    socket =
      socket
      |> assign(:page_title, "Code Explorer")
      |> assign(:theme, "light")
      |> assign(:repos, repos)
      |> assign(:repo_id, repo_id)
      |> assign(:repo, nil)
      |> assign(:files, [])
      |> assign(:fuzzy_query, "")
      |> assign(:search_query, "")
      |> assign(:filter_app, "")
      |> assign(:filter_kind, "")
      |> assign(:filter_path, "")
      |> assign(:search_results, [])
      |> assign(:active_file, nil)
      |> assign(:rendered_lines, [])
      |> assign(:folding_ranges, [])
      |> assign(:folded_starts, MapSet.new())
      |> assign(:outline, [])
      |> assign(:selected_component, nil)
      |> assign(:callers, [])
      |> assign(:callees, [])
      |> assign(:references, [])
      |> assign(:referencing_tests, [])
      |> assign(:git_history, [])
      |> assign(:git_blame, [])
      |> assign(:walkthrough, nil)
      |> assign(:trace_step, 0)
      |> assign(:active_mode, "source")
      |> assign(:palette_open, false)
      |> load_repo(repo_id)
      |> maybe_select_component(component_param)

    {:ok, socket}
  end

  @impl true
  def handle_event("select_repo", %{"repo_id" => repo_id}, socket) do
    {:noreply, load_repo(socket, repo_id)}
  end

  def handle_event("fuzzy_filter", %{"query" => query}, socket) do
    {:noreply, assign(socket, :fuzzy_query, query)}
  end

  def handle_event("open_file", %{"path" => rel_path}, socket) do
    {:noreply, open_file_in_socket(socket, rel_path)}
  end

  def handle_event("select_component", %{"id" => comp_id}, socket) do
    {:noreply, select_component_in_socket(socket, comp_id)}
  end

  def handle_event("search", params, socket) do
    query = Map.get(params, "query", socket.assigns.search_query)
    app = Map.get(params, "app", socket.assigns.filter_app)
    kind = Map.get(params, "kind", socket.assigns.filter_kind)
    path = Map.get(params, "path", socket.assigns.filter_path)

    results = run_search(socket.assigns.repo, query, app, kind, path)

    {:noreply,
     socket
     |> assign(:search_query, query)
     |> assign(:filter_app, app)
     |> assign(:filter_kind, kind)
     |> assign(:filter_path, path)
     |> assign(:search_results, results)}
  end

  def handle_event("toggle_fold", %{"line" => line_str}, socket) do
    case Integer.parse(line_str) do
      {line, ""} ->
        folded = socket.assigns.folded_starts

        next =
          if MapSet.member?(folded, line),
            do: MapSet.delete(folded, line),
            else: MapSet.put(folded, line)

        {:noreply, assign(socket, :folded_starts, next)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("switch_mode", %{"mode" => "walkthrough"}, socket) do
    walkthrough =
      if socket.assigns.repo do
        focus = socket.assigns.selected_component && socket.assigns.selected_component.id
        Walkthrough.generate(socket.assigns.repo, focus: focus)
      else
        nil
      end

    {:noreply,
     socket
     |> assign(:walkthrough, walkthrough)
     |> assign(:trace_step, 0)
     |> assign(:active_mode, "walkthrough")}
  end

  def handle_event("switch_mode", %{"mode" => mode}, socket)
      when mode in ["source", "component"] do
    {:noreply, assign(socket, :active_mode, mode)}
  end

  def handle_event("trace_step", %{"step" => step_str}, socket) do
    max_step =
      case socket.assigns.walkthrough do
        %{trace: trace} when trace != [] -> length(trace) - 1
        _ -> 0
      end

    next =
      case Integer.parse(to_string(step_str)) do
        {n, ""} -> min(max(n, 0), max_step)
        _ -> socket.assigns.trace_step
      end

    {:noreply, assign(socket, :trace_step, next)}
  end

  def handle_event("toggle_palette", _params, socket) do
    {:noreply, assign(socket, :palette_open, not socket.assigns.palette_open)}
  end

  def handle_event("close_palette", _params, socket) do
    {:noreply, assign(socket, :palette_open, false)}
  end

  def handle_event("toggle_theme", _params, socket) do
    next = if socket.assigns.theme == "dark", do: "light", else: "dark"
    {:noreply, assign(socket, :theme, next)}
  end

  @impl true
  def render(assigns) do
    filtered_files = Workspace.fuzzy_filter(assigns.files, assigns.fuzzy_query, 100)
    hidden_lines = compute_hidden_lines(assigns.folding_ranges, assigns.folded_starts)

    assigns =
      assigns |> assign(:filtered_files, filtered_files) |> assign(:hidden_lines, hidden_lines)

    ~H"""
    <div id="explorer-shell" class="app-shell" data-theme={@theme} phx-hook="KeyboardShortcuts">
      <a href="#main-content" class="ab-skip-link">Skip to main content</a>
      <header role="banner" class="app-header">
        <nav aria-label="Primary navigation" class="nav-bar">
          <a href="/console">Console</a>
          <a href="/explorer" aria-current="page">Explorer</a>
          <a href="/explorer/visualizations">Visualizations</a>
          <a href="/gallery">Gallery</a>
        </nav>
        <div class="header-actions">
          <form phx-change="select_repo" aria-label="Select repository">
            <select name="repo_id" aria-label="Repository">
              <%= for r <- @repos do %>
                <option value={r.id} selected={r.id == @repo_id}><%= r.name %></option>
              <% end %>
            </select>
          </form>
          <button type="button" phx-click="toggle_theme" aria-label="Toggle theme">Theme</button>
        </div>
      </header>

      <main id="main-content" class="explorer-main">
        <aside class="explorer-sidebar" aria-label="Workspace files and search">
          <section aria-label="Fuzzy file finder">
            <h2>Files</h2>
            <form phx-change="fuzzy_filter">
              <input
                type="search"
                name="query"
                value={@fuzzy_query}
                placeholder="Fuzzy find file..."
                aria-label="Fuzzy file finder"
              />
            </form>
            <ul class="file-tree" role="tree" aria-label="File tree">
              <%= for path <- @filtered_files do %>
                <li role="treeitem">
                  <button
                    type="button"
                    phx-click="open_file"
                    phx-value-path={path}
                    class={if @active_file == path, do: "active", else: ""}
                  >
                    <%= path %>
                  </button>
                </li>
              <% end %>
            </ul>
          </section>

          <section aria-label="Symbol and full-text search">
            <h2>Search</h2>
            <form phx-submit="search" phx-change="search">
              <input
                type="search"
                name="query"
                value={@search_query}
                placeholder="Search symbols or text..."
                aria-label="Search query"
              />
              <input type="text" name="app" value={@filter_app} placeholder="App filter" aria-label="Filter by app" />
              <input type="text" name="kind" value={@filter_kind} placeholder="Kind (function, module...)" aria-label="Filter by kind" />
              <input type="text" name="path" value={@filter_path} placeholder="Path prefix" aria-label="Filter by path" />
            </form>
            <ul class="search-results" aria-label="Search results">
              <%= for hit <- @search_results do %>
                <li>
                  <button type="button" phx-click="select_component" phx-value-id={hit.component.id}>
                    <strong><%= hit.component.id %></strong>
                    <span>(<%= hit.component.kind %> · <%= hit.component.path %>:<%= hit.component.start_line %>)</span>
                  </button>
                </li>
              <% end %>
            </ul>
          </section>
        </aside>

        <section class="explorer-content" aria-label="Source and component viewer">
          <div class="explorer-toolbar">
            <nav aria-label="Breadcrumbs" class="breadcrumbs">
              <span><%= @active_file || "No file open" %></span>
              <%= if @selected_component do %>
                <span> / <%= @selected_component.id %></span>
              <% end %>
            </nav>
            <div role="tablist" aria-label="Viewer mode">
              <button
                id="tab-source"
                type="button"
                role="tab"
                aria-selected={to_string(@active_mode == "source")}
                aria-controls="explorer-panel"
                phx-click="switch_mode"
                phx-value-mode="source"
              >
                Source
              </button>
              <button
                id="tab-component"
                type="button"
                role="tab"
                aria-selected={to_string(@active_mode == "component")}
                aria-controls="explorer-panel"
                phx-click="switch_mode"
                phx-value-mode="component"
              >
                Component
              </button>
              <button
                id="tab-walkthrough"
                type="button"
                role="tab"
                aria-selected={to_string(@active_mode == "walkthrough")}
                aria-controls="explorer-panel"
                phx-click="switch_mode"
                phx-value-mode="walkthrough"
              >
                Walkthrough
              </button>
            </div>
          </div>

          <%= cond do %>
            <% @active_mode == "walkthrough" and @walkthrough != nil -> %>
              <article
                id="explorer-panel"
                role="tabpanel"
                aria-labelledby="tab-walkthrough"
                class="walkthrough-view"
                aria-label="Linear walkthrough and interactive trace"
              >
                <h1><%= @walkthrough.title %></h1>
                <p>
                  <a
                    href={"data:text/markdown;charset=utf-8," <> URI.encode(Walkthrough.to_markdown(@walkthrough))}
                    download="walkthrough.md"
                  >
                    Export Walkthrough Markdown
                  </a>
                </p>

                <%= if @walkthrough.trace != [] do %>
                  <section class="interactive-trace" aria-label="Interactive call trace">
                    <h2>Interactive Call Trace</h2>
                    <div class="trace-controls">
                      <button
                        type="button"
                        phx-click="trace_step"
                        phx-value-step={max(@trace_step - 1, 0)}
                        aria-label="Previous trace step"
                      >
                        Prev
                      </button>
                      <button
                        type="button"
                        phx-click="trace_step"
                        phx-value-step={min(@trace_step + 1, length(@walkthrough.trace) - 1)}
                        aria-label="Next trace step"
                      >
                        Next
                      </button>
                      <span>Step <%= @trace_step + 1 %> of <%= length(@walkthrough.trace) %></span>
                    </div>
                    <% active_edge = Enum.at(@walkthrough.trace, @trace_step) %>
                    <%= if active_edge do %>
                      <p class="trace-active">
                        <strong><%= active_edge.from %></strong> &rarr; <strong><%= active_edge.to %></strong>
                        (<code><%= active_edge.path %></code>)
                      </p>
                    <% end %>
                  </section>
                <% end %>

                <%= for step <- @walkthrough.steps do %>
                  <section class="walkthrough-step">
                    <h2>
                      <%= step.index %>.
                      <button type="button" phx-click="select_component" phx-value-id={step.component.id}>
                        <%= step.component.id %>
                      </button>
                    </h2>
                    <p><%= step.summary %></p>
                    <div class="code-frame">
                      <%= for line <- step.rendered_lines do %>
                        <div class="code-line" data-line={line.number}>
                          <span class="line-no"><%= line.number %></span>
                          <code class="line-code"><%= Phoenix.HTML.raw(line.html) %></code>
                        </div>
                      <% end %>
                    </div>
                  </section>
                <% end %>
              </article>

            <% @active_mode == "component" and @selected_component != nil -> %>
              <article id="explorer-panel" role="tabpanel" aria-labelledby="tab-component" class="component-view" aria-label="Component details">
              <h1><%= @selected_component.id %></h1>
              <p class="component-meta">
                Kind: <code><%= @selected_component.kind %></code> ·
                File: <code><%= @selected_component.path %>:<%= @selected_component.start_line %>-<%= @selected_component.end_line %></code>
              </p>
              <pre class="component-signature"><code><%= @selected_component.signature %></code></pre>
              <%= if @selected_component.spec do %>
                <h2>Spec</h2>
                <pre><code><%= @selected_component.spec %></code></pre>
              <% end %>
              <%= if @selected_component.doc do %>
                <h2>Documentation</h2>
                <p><%= @selected_component.doc %></p>
              <% end %>
              <%= if @selected_component.behaviours != [] do %>
                <h2>Implemented Behaviours</h2>
                <ul>
                  <%= for beh <- @selected_component.behaviours do %>
                    <li><code><%= beh %></code></li>
                  <% end %>
                </ul>
              <% end %>

              <h2>Callees (<%= length(@callees) %>)</h2>
              <ul>
                <%= for callee <- @callees do %>
                  <li>
                    <button type="button" phx-click="select_component" phx-value-id={callee}><%= callee %></button>
                  </li>
                <% end %>
              </ul>

              <h2>Callers (<%= length(@callers) %>)</h2>
              <ul>
                <%= for caller <- @callers do %>
                  <li>
                    <button type="button" phx-click="select_component" phx-value-id={caller}><%= caller %></button>
                  </li>
                <% end %>
              </ul>

              <h2>References (<%= length(@references) %>)</h2>
              <ul>
                <%= for ref <- @references do %>
                  <li><%= ref.from %> (<%= ref.path %>:<%= ref.line %>)</li>
                <% end %>
              </ul>

              <h2>Referencing Tests (<%= length(@referencing_tests) %>)</h2>
              <ul>
                <%= for t <- @referencing_tests do %>
                  <li>
                    <button type="button" phx-click="select_component" phx-value-id={t.id}><%= t.id %></button>
                  </li>
                <% end %>
              </ul>

              <h2>Git History</h2>
              <ul>
                <%= for commit <- @git_history do %>
                  <li><code><%= commit.sha %></code> <%= commit.date %> <%= commit.author %>: <%= commit.subject %></li>
                <% end %>
              </ul>

              <p>
                <a href={"/explorer/visualizations?view=call_graph&focus=" <> URI.encode_www_form(@selected_component.id)}>
                  Open in Call Graph Visualization
                </a>
                ·
                <a href={"/explorer/visualizations?view=impact&focus=" <> URI.encode_www_form(@selected_component.id)}>
                  Open Impact View
                </a>
              </p>
            </article>
            <% true -> %>
              <div id="explorer-panel" role="tabpanel" aria-labelledby="tab-source" class="source-layout">
              <div class="code-frame" role="region" aria-label="Highlighted source code">
                <%= for line <- @rendered_lines do %>
                  <%= unless MapSet.member?(@hidden_lines, line.number) do %>
                    <div class="code-line" data-line={line.number} data-tag={line.tag}>
                      <span class="line-no"><%= line.number %></span>
                      <%= if Enum.any?(@folding_ranges, &(&1.start_line == line.number)) do %>
                        <button
                          type="button"
                          class="fold-toggle"
                          phx-click="toggle_fold"
                          phx-value-line={line.number}
                          aria-label={"Toggle fold at line #{line.number}"}
                        >
                          <%= if MapSet.member?(@folded_starts, line.number), do: "+", else: "-" %>
                        </button>
                      <% end %>
                      <code class="line-code"><%= Phoenix.HTML.raw(line.html) %></code>
                    </div>
                  <% end %>
                <% end %>
              </div>

              <aside class="outline-panel" aria-label="File outline">
                <h2>Outline</h2>
                <ul>
                  <%= for comp <- @outline do %>
                    <li>
                      <button
                        type="button"
                        phx-click="select_component"
                        phx-value-id={comp.id}
                        title={comp.doc || comp.spec || comp.signature}
                      >
                        <%= comp.name %><%= if comp.arity, do: "/#{comp.arity}", else: "" %>
                      </button>
                    </li>
                  <% end %>
                </ul>
              </aside>
            </div>
          <% end %>
        </section>
      </main>
    </div>
    """
  end

  defp load_repo(socket, nil), do: socket

  defp load_repo(socket, repo_id) do
    case Workspace.get_repo(repo_id) do
      {:ok, repo} ->
        files = Index.list_files(repo.index)
        first_file = List.first(files)

        socket
        |> assign(:repo_id, repo_id)
        |> assign(:repo, repo)
        |> assign(:files, files)
        |> then(fn s -> if first_file, do: open_file_in_socket(s, first_file), else: s end)

      {:error, :not_found} ->
        socket
    end
  end

  defp maybe_select_component(socket, nil), do: socket
  defp maybe_select_component(socket, ""), do: socket
  defp maybe_select_component(socket, comp_id), do: select_component_in_socket(socket, comp_id)

  defp open_file_in_socket(%{assigns: %{repo: nil}} = socket, _rel_path), do: socket

  defp open_file_in_socket(%{assigns: %{repo: repo}} = socket, rel_path) do
    case Workspace.open_document(repo, rel_path, viewport: 1..400) do
      {:ok, doc} ->
        rendered = Source.render_range(doc, 1, min(doc.total_lines, 400))
        outline = Index.list_components(repo.index, path: rel_path)

        socket
        |> assign(:active_file, rel_path)
        |> assign(:rendered_lines, rendered)
        |> assign(:folding_ranges, doc.folding_ranges)
        |> assign(:folded_starts, MapSet.new())
        |> assign(:outline, outline)
        |> assign(:active_mode, "source")

      {:error, _} ->
        socket
    end
  end

  defp select_component_in_socket(%{assigns: %{repo: nil}} = socket, _comp_id), do: socket

  defp select_component_in_socket(%{assigns: %{repo: repo}} = socket, comp_id) do
    case Index.get_component(repo.index, comp_id) do
      {:ok, comp} ->
        history =
          case Workspace.git_history(repo.root, comp.path, 5) do
            {:ok, entries} -> entries
            _ -> []
          end

        socket
        |> open_file_in_socket(comp.path)
        |> assign(:selected_component, comp)
        |> assign(:callers, Index.callers(repo.index, comp.id))
        |> assign(:callees, Index.callees(repo.index, comp.id))
        |> assign(:references, Index.references(repo.index, comp.id))
        |> assign(:referencing_tests, Index.referencing_tests(repo.index, comp.id))
        |> assign(:git_history, history)
        |> assign(:active_mode, "component")

      :error ->
        socket
    end
  end

  defp run_search(nil, _query, _app, _kind, _path), do: []

  defp run_search(repo, query, app, kind, path) do
    opts =
      []
      |> maybe_opt(:app, app)
      |> maybe_opt(:path, path)
      |> maybe_kind_opt(kind)

    trimmed = String.trim(query)

    if trimmed == "" do
      repo.index
      |> Index.list_components(opts)
      |> Enum.take(30)
      |> Enum.map(&%{component: &1, score: 1.0})
    else
      case Index.get_component(repo.index, trimmed) do
        {:ok, exact} ->
          rest =
            repo.index
            |> Index.search(trimmed, opts)
            |> Enum.reject(&(&1.component.id == exact.id))

          [%{component: exact, score: 100.0} | rest]

        :error ->
          Index.search(repo.index, trimmed, opts)
      end
    end
  end

  defp maybe_opt(opts, _key, ""), do: opts
  defp maybe_opt(opts, key, val) when is_binary(val), do: Keyword.put(opts, key, String.trim(val))
  defp maybe_opt(opts, _key, _val), do: opts

  @allowed_kinds %{
    "module" => :module,
    "function" => :function,
    "macro" => :macro,
    "struct" => :struct,
    "behaviour" => :behaviour,
    "callback" => :callback,
    "protocol" => :protocol,
    "gen_server" => :gen_server,
    "supervisor" => :supervisor,
    "live_view" => :live_view,
    "route" => :route,
    "schema" => :schema
  }

  defp maybe_kind_opt(opts, kind) when is_binary(kind) do
    case Map.get(@allowed_kinds, String.downcase(String.trim(kind))) do
      nil -> opts
      atom -> Keyword.put(opts, :kind, atom)
    end
  end

  defp maybe_kind_opt(opts, _), do: opts

  defp compute_hidden_lines(ranges, folded_starts) do
    Enum.reduce(ranges, MapSet.new(), fn %{start_line: s, end_line: e}, acc ->
      if MapSet.member?(folded_starts, s) and e > s do
        Enum.reduce((s + 1)..e, acc, &MapSet.put(&2, &1))
      else
        acc
      end
    end)
  end
end
