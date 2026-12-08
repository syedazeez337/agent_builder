defmodule AB.Web.VisualizationsLive do
  @moduledoc """
  Explorer Visualizations (`/explorer/visualizations`, Rung 24).

  Renders interactive SVG views with `PanZoom` hook, SVG export, expand-on-click,
  focus mode, and direct links back to `/explorer` component pages.
  """

  use Phoenix.LiveView, layout: {AB.Web.Layouts, :root}

  alias AB.Web.Explorer.{Visualizations, Workspace}

  @views [
    {"call_graph", :call_graph, "Call Graph"},
    {"module_deps", :module_deps, "Module Dependencies"},
    {"supervision_static", :supervision_static, "Supervision Tree (Code)"},
    {"supervision_live", :supervision_live, "Live BEAM Supervision"},
    {"impact", :impact, "Impact View"},
    {"churn_treemap", :churn_treemap, "Churn & Size Treemap"},
    {"diff_context", :diff_context, "Diff-in-Context"}
  ]

  @view_map Map.new(@views, fn {k, atom, _label} -> {k, atom} end)

  @impl true
  def mount(params, _session, socket) do
    repos = Workspace.list_repos()
    repo_id = Map.get(params, "repo") || (List.first(repos) && List.first(repos).id)
    view_key = Map.get(params, "view", "call_graph")
    view_kind = Map.get(@view_map, view_key, :call_graph)
    focus = Map.get(params, "focus", "")

    socket =
      socket
      |> assign(:page_title, "Explorer Visualizations")
      |> assign(:theme, "light")
      |> assign(:views, @views)
      |> assign(:repos, repos)
      |> assign(:repo_id, repo_id)
      |> assign(:view_kind, view_kind)
      |> assign(:focus, focus)
      |> assign(:expanded, [])
      |> assign(:rendered, nil)
      |> assign(:error, nil)
      |> render_current_view()

    {:ok, socket}
  end

  @impl true
  def handle_event("select_view", %{"view" => view_key}, socket) do
    kind = Map.get(@view_map, view_key, :call_graph)
    {:noreply, socket |> assign(:view_kind, kind) |> render_current_view()}
  end

  def handle_event("set_focus", %{"focus" => focus}, socket) do
    {:noreply, socket |> assign(:focus, String.trim(focus)) |> render_current_view()}
  end

  def handle_event("expand_node", %{"id" => id}, socket) do
    expanded = Enum.uniq([id | socket.assigns.expanded])
    {:noreply, socket |> assign(:expanded, expanded) |> render_current_view()}
  end

  def handle_event("select_repo", %{"repo_id" => repo_id}, socket) do
    {:noreply, socket |> assign(:repo_id, repo_id) |> render_current_view()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="visualizations-shell" class="app-shell" data-theme={@theme}>
      <a href="#main-content" class="ab-skip-link">Skip to main content</a>
      <header role="banner" class="app-header">
        <nav aria-label="Primary navigation" class="nav-bar">
          <a href="/console">Console</a>
          <a href="/explorer">Explorer</a>
          <a href="/explorer/visualizations" aria-current="page">Visualizations</a>
          <a href="/gallery">Gallery</a>
        </nav>
      </header>

      <main id="main-content" class="viz-main">
        <section class="viz-controls" aria-label="Visualization controls">
          <h1><%= if @rendered, do: @rendered.title, else: "Visualizations" %></h1>
          <div role="tablist" aria-label="Visualization types">
            <%= for {key, atom, label} <- @views do %>
              <button
                type="button"
                role="tab"
                aria-selected={to_string(@view_kind == atom)}
                aria-controls="viz-canvas"
                phx-click="select_view"
                phx-value-view={key}
              >
                <%= label %>
              </button>
            <% end %>
          </div>

          <form phx-submit="set_focus" aria-label="Focus symbol">
            <input
              type="text"
              name="focus"
              value={@focus}
              placeholder="Focus symbol ID..."
              aria-label="Focus symbol"
            />
            <button type="submit">Focus</button>
          </form>

          <%= if @rendered do %>
            <a
              href={"data:image/svg+xml;charset=utf-8," <> URI.encode(@rendered.svg)}
              download={"#{@view_kind}.svg"}
            >
              Export SVG
            </a>
          <% end %>
        </section>

        <%= if @error do %>
          <p role="alert"><%= @error %></p>
        <% end %>

        <%= if @rendered do %>
          <section id="viz-canvas" class="viz-canvas" phx-hook="PanZoom" aria-label="Graph visualization">
            <%= Phoenix.HTML.raw(@rendered.svg) %>
          </section>

          <%= if @rendered.extra_html do %>
            <section class="diff-context" aria-label="Highlighted diff">
              <h2>Diff</h2>
              <%= Phoenix.HTML.raw(@rendered.extra_html) %>
            </section>
          <% end %>

          <%= if @rendered.links != [] do %>
            <aside class="viz-links" aria-label="Component links">
              <h2>Components in View</h2>
              <ul>
                <%= for link <- @rendered.links do %>
                  <li>
                    <a href={link.href}><%= link.label %></a>
                    <button
                      type="button"
                      phx-click="expand_node"
                      phx-value-id={link.id}
                      aria-label={"Expand #{link.label}"}
                    >
                      Expand
                    </button>
                  </li>
                <% end %>
              </ul>
            </aside>
          <% end %>
        <% end %>
      </main>
    </div>
    """
  end

  defp render_current_view(%{assigns: %{repo_id: nil}} = socket) do
    assign(socket, :error, "No repository loaded in Explorer workspace.")
  end

  defp render_current_view(%{assigns: %{repo_id: repo_id, view_kind: kind}} = socket) do
    case Workspace.get_repo(repo_id) do
      {:ok, repo} ->
        opts = [focus: socket.assigns.focus, expanded: socket.assigns.expanded]

        case Visualizations.build(repo.index, kind, opts) do
          {:ok, rendered} ->
            socket |> assign(:rendered, rendered) |> assign(:error, nil)

          {:error, reason} ->
            socket |> assign(:rendered, nil) |> assign(:error, inspect(reason))
        end

      {:error, :not_found} ->
        assign(socket, :error, "Repository not found.")
    end
  end
end
