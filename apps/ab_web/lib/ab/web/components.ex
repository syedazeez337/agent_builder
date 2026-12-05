defmodule AB.Web.Components do
  @moduledoc """
  Accessible UI shell and shared component kit (Rung 15).

  Shared across the factory console (Rung 16) and code explorer (Milestone 4).
  Uses semantic HTML, WAI-ARIA roles and states, keyboard navigation, and plain
  CSS custom properties for light and dark themes.
  """

  use Phoenix.Component

  @doc "Application shell with skip link, header navigation, theme switcher, and command palette hook."
  attr(:id, :string, default: "ab-app-shell")
  attr(:current_path, :string, required: true)
  attr(:theme, :string, default: "light")

  attr(:nav_items, :list,
    default: [
      %{label: "Console", path: "/console"},
      %{label: "Gallery", path: "/gallery"}
    ]
  )

  slot(:inner_block, required: true)

  def app_shell(assigns) do
    ~H"""
    <div id={@id} class="ab-shell" data-theme={@theme} phx-hook="ThemeSync">
      <a class="ab-skip-link" href="#main-content">Skip to main content</a>
      <header class="ab-topbar" role="banner">
        <div class="ab-brand">
          <span>Agent Builder</span>
          <.nav_bar items={@nav_items} current_path={@current_path} />
        </div>
        <div class="ab-topbar-actions" id="ab-shortcuts-root" phx-hook="KeyboardShortcuts">
          <button
            type="button"
            class="ab-btn"
            phx-click="toggle_palette"
            aria-haspopup="dialog"
            aria-label="Open command palette"
          >
            <span>Commands</span>
            <.shortcut_badge keys="Ctrl+K" />
          </button>
          <button
            type="button"
            class="ab-btn"
            phx-click="toggle_theme"
            aria-pressed={to_string(@theme == "dark")}
            aria-label="Toggle color theme"
          >
            {if @theme == "dark", do: "Light theme", else: "Dark theme"}
          </button>
        </div>
      </header>
      <main id="main-content" class="ab-main" tabindex="-1">
        {render_slot(@inner_block)}
      </main>
    </div>
    """
  end

  @doc "Primary navigation bar marking the active route with aria-current."
  attr(:items, :list, required: true)
  attr(:current_path, :string, required: true)

  def nav_bar(assigns) do
    ~H"""
    <nav class="ab-nav" aria-label="Primary">
      <a
        :for={item <- @items}
        href={item.path}
        aria-current={if item.path == @current_path, do: "page", else: nil}
      >
        {item.label}
      </a>
    </nav>
    """
  end

  @doc "Keyboard shortcut badge."
  attr(:keys, :string, required: true)

  def shortcut_badge(assigns) do
    ~H"""
    <kbd class="ab-kbd">{@keys}</kbd>
    """
  end

  @doc "Status badge with semantic tone."
  attr(:tone, :string, default: "neutral")
  attr(:label, :string, required: true)

  def status_badge(assigns) do
    ~H"""
    <span class={"ab-badge ab-badge-#{@tone}"}>{@label}</span>
    """
  end

  @doc "Accessible modal command palette with filter input and keyboard-navigable listbox."
  attr(:open, :boolean, default: false)
  attr(:query, :string, default: "")
  attr(:items, :list, default: [])
  attr(:active_index, :integer, default: 0)

  def command_palette(assigns) do
    filtered = filter_commands(assigns.items, assigns.query)

    clamped =
      if filtered == [], do: 0, else: min(max(assigns.active_index, 0), length(filtered) - 1)

    active_item = Enum.at(filtered, clamped)

    assigns =
      assigns
      |> assign(:filtered, filtered)
      |> assign(:clamped_index, clamped)
      |> assign(:active_id, if(active_item, do: "palette-opt-#{active_item.id}", else: nil))

    ~H"""
    <div :if={@open} class="ab-dialog-backdrop" id="command-palette-backdrop">
      <div
        id="command-palette"
        class="ab-palette"
        role="dialog"
        aria-modal="true"
        aria-label="Command palette"
      >
        <form phx-change="filter_palette" phx-submit="execute_active_command">
          <label class="ab-sr-only" for="command-palette-input">Filter commands</label>
          <input
            id="command-palette-input"
            name="query"
            type="text"
            class="ab-palette-input"
            value={@query}
            placeholder="Type a command..."
            role="combobox"
            aria-expanded="true"
            aria-controls="command-palette-list"
            aria-activedescendant={@active_id}
            phx-keydown="palette_keydown"
            autocomplete="off"
          />
        </form>
        <ul id="command-palette-list" class="ab-palette-list" role="listbox" aria-label="Commands">
          <li
            :for={{item, idx} <- Enum.with_index(@filtered)}
            id={"palette-opt-#{item.id}"}
            class="ab-palette-option"
            role="option"
            aria-selected={to_string(idx == @clamped_index)}
            phx-click="run_command"
            phx-value-id={item.id}
          >
            <span>{item.label}</span>
            <.shortcut_badge :if={Map.get(item, :shortcut)} keys={item.shortcut} />
          </li>
          <li :if={@filtered == []} class="ab-palette-option" role="option" aria-disabled="true">
            No matching commands
          </li>
        </ul>
      </div>
    </div>
    """
  end

  @doc "Accessible sortable data table with column scope and row selection."
  attr(:id, :string, required: true)
  attr(:caption, :string, required: true)
  attr(:columns, :list, required: true)
  attr(:rows, :list, required: true)
  attr(:sort_by, :string, default: nil)
  attr(:sort_dir, :string, default: "asc")
  attr(:selected_id, :string, default: nil)

  def data_table(assigns) do
    ~H"""
    <div class="ab-table-wrap">
      <table id={@id} class="ab-table">
        <caption class="ab-sr-only">{@caption}</caption>
        <thead>
          <tr>
            <th
              :for={col <- @columns}
              scope="col"
              aria-sort={aria_sort(col.key, @sort_by, @sort_dir)}
            >
              <button type="button" phx-click="sort_table" phx-value-column={col.key}>
                {col.label}
              </button>
            </th>
          </tr>
        </thead>
        <tbody>
          <tr
            :for={row <- @rows}
            aria-selected={to_string(row.id == @selected_id)}
            phx-click="select_table_row"
            phx-value-id={row.id}
            tabindex="0"
          >
            <td :for={col <- @columns}>{Map.get(row, String.to_existing_atom(col.key))}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  @doc "Accessible hierarchical tree view with expand/collapse and selection."
  attr(:id, :string, required: true)
  attr(:label, :string, default: "Explorer tree")
  attr(:nodes, :list, required: true)
  attr(:expanded, :any, required: true)
  attr(:selected_id, :string, default: nil)

  def tree_view(assigns) do
    ~H"""
    <ul id={@id} class="ab-tree" role="tree" aria-label={@label}>
      <.tree_node
        :for={node <- @nodes}
        node={node}
        expanded={@expanded}
        selected_id={@selected_id}
      />
    </ul>
    """
  end

  attr(:node, :map, required: true)
  attr(:expanded, :any, required: true)
  attr(:selected_id, :string, default: nil)

  defp tree_node(assigns) do
    children = Map.get(assigns.node, :children, [])
    has_children = children != []
    is_open = has_children and MapSet.member?(assigns.expanded, assigns.node.id)

    assigns =
      assigns
      |> assign(:children, children)
      |> assign(:has_children, has_children)
      |> assign(:is_open, is_open)

    ~H"""
    <li
      role="treeitem"
      aria-expanded={if @has_children, do: to_string(@is_open), else: nil}
      aria-selected={to_string(@node.id == @selected_id)}
    >
      <div class="ab-tree-item" aria-selected={to_string(@node.id == @selected_id)}>
        <button
          :if={@has_children}
          type="button"
          class="ab-tree-toggle"
          phx-click="toggle_tree_node"
          phx-value-id={@node.id}
          aria-label={"Toggle #{@node.label}"}
        >
          {if @is_open, do: "-", else: "+"}
        </button>
        <span :if={!@has_children} class="ab-tree-toggle" aria-hidden="true"></span>
        <button
          type="button"
          class="ab-btn"
          phx-click="select_tree_node"
          phx-value-id={@node.id}
        >
          {@node.label}
        </button>
      </div>
      <ul :if={@is_open} class="ab-tree" role="group">
        <.tree_node
          :for={child <- @children}
          node={child}
          expanded={@expanded}
          selected_id={@selected_id}
        />
      </ul>
    </li>
    """
  end

  @doc "Accessible tabs with ARIA tablist/tab/tabpanel linkages and keyboard switching."
  attr(:id, :string, required: true)
  attr(:label, :string, default: "Sections")
  attr(:tabs, :list, required: true)
  attr(:active_tab, :string, required: true)

  def tabs(assigns) do
    ~H"""
    <div id={@id}>
      <div class="ab-tablist" role="tablist" aria-label={@label}>
        <button
          :for={tab <- @tabs}
          id={"#{@id}-tab-#{tab.id}"}
          type="button"
          role="tab"
          class="ab-tab"
          aria-selected={to_string(tab.id == @active_tab)}
          aria-controls={"#{@id}-panel-#{tab.id}"}
          tabindex={if tab.id == @active_tab, do: "0", else: "-1"}
          phx-click="select_tab"
          phx-value-tab={tab.id}
          phx-keydown="tab_keydown"
          phx-value-current={tab.id}
        >
          {tab.label}
        </button>
      </div>
      <div
        :for={tab <- @tabs}
        :if={tab.id == @active_tab}
        id={"#{@id}-panel-#{tab.id}"}
        role="tabpanel"
        aria-labelledby={"#{@id}-tab-#{tab.id}"}
        tabindex="0"
      >
        {tab.content}
      </div>
    </div>
    """
  end

  @doc "Accessible keyboard-resizable split pane."
  attr(:id, :string, required: true)
  attr(:percent, :integer, default: 40)
  slot(:left, required: true)
  slot(:right, required: true)

  def split_pane(assigns) do
    clamped = min(max(assigns.percent, 20), 80)
    assigns = assign(assigns, :clamped, clamped)

    ~H"""
    <div
      id={@id}
      class="ab-split"
      style={"grid-template-columns: #{@clamped}% 6px 1fr;"}
    >
      <div class="ab-split-pane">{render_slot(@left)}</div>
      <button
        id={"#{@id}-handle"}
        type="button"
        class="ab-split-handle"
        role="separator"
        aria-orientation="vertical"
        aria-label="Resize split pane"
        aria-valuenow={@clamped}
        aria-valuemin="20"
        aria-valuemax="80"
        phx-hook="SplitPane"
        phx-click="resize_split"
        phx-value-delta="5"
      >
        <span class="ab-sr-only">Resize pane</span>
      </button>
      <div class="ab-split-pane">{render_slot(@right)}</div>
    </div>
    """
  end

  @doc "Virtualized long list rendering only the visible window slice."
  attr(:id, :string, required: true)
  attr(:label, :string, default: "Virtualized items")
  attr(:total, :integer, required: true)
  attr(:offset, :integer, default: 0)
  attr(:window, :integer, default: 25)
  attr(:row_height, :integer, default: 32)
  attr(:items, :list, required: true)

  def virtual_list(assigns) do
    ~H"""
    <div>
      <div class="ab-controls" style="margin-bottom: 8px;">
        <span>
          Showing {min(@offset + 1, @total)}-{min(@offset + length(@items), @total)} of {@total}
        </span>
        <button
          type="button"
          class="ab-btn"
          phx-click="virtual_scroll"
          phx-value-offset={max(@offset - @window, 0)}
          aria-label="Previous virtualized page"
        >
          Prev
        </button>
        <button
          type="button"
          class="ab-btn"
          phx-click="virtual_scroll"
          phx-value-offset={min(@offset + @window, max(@total - @window, 0))}
          aria-label="Next virtualized page"
        >
          Next
        </button>
      </div>
      <div
        id={@id}
        class="ab-vlist-viewport"
        role="list"
        aria-label={@label}
        data-row-height={@row_height}
        phx-hook="VirtualList"
      >
        <div
          :for={item <- @items}
          class="ab-vlist-row"
          role="listitem"
          aria-setsize={@total}
          aria-posinset={item.index}
        >
          <span>{item.label}</span>
          <span>#{item.index}</span>
        </div>
      </div>
    </div>
    """
  end

  @doc "Code view frame with line numbers, active-line highlight, and copy button."
  attr(:id, :string, required: true)
  attr(:filename, :string, required: true)
  attr(:language, :string, default: "elixir")
  attr(:code, :string, required: true)
  attr(:highlight_line, :integer, default: nil)

  def code_frame(assigns) do
    lines =
      assigns.code
      |> String.split("\n")
      |> Enum.with_index(1)

    assigns = assign(assigns, :lines, lines)

    ~H"""
    <figure class="ab-code-frame" aria-label={"Source code for #{@filename}"}>
      <figcaption class="ab-code-header">
        <span>{@filename} ({@language})</span>
        <button
          id={"#{@id}-copy"}
          type="button"
          class="ab-btn"
          phx-hook="CopyCode"
          data-target={"#{@id}-pre"}
          aria-label={"Copy #{@filename}"}
        >
          Copy
        </button>
      </figcaption>
      <pre id={"#{@id}-pre"} class="ab-code-pre"><code><span
            :for={{line, num} <- @lines}
            class={["ab-code-line", @highlight_line == num && "ab-code-line-active"]}
          ><span class="ab-code-ln" aria-hidden="true">{num}</span><span>{line}</span></span></code></pre>
    </figure>
    """
  end

  @doc "Accessible live-region toast notification stack."
  attr(:toasts, :list, default: [])

  def toast_region(assigns) do
    ~H"""
    <div id="ab-toast-region" class="ab-toast-region" aria-label="Notifications">
      <div
        :for={toast <- @toasts}
        id={"toast-#{toast.id}"}
        class={"ab-toast ab-toast-#{toast.tone}"}
        role={if toast.tone == "danger", do: "alert", else: "status"}
        aria-live={if toast.tone == "danger", do: "assertive", else: "polite"}
      >
        <span>{toast.message}</span>
        <button
          type="button"
          class="ab-btn"
          phx-click="dismiss_toast"
          phx-value-id={toast.id}
          aria-label="Dismiss notification"
        >
          Dismiss
        </button>
      </div>
    </div>
    """
  end

  @doc "Accessible progress meter for turn, token, or cost budgets."
  attr(:label, :string, required: true)
  attr(:used, :integer, required: true)
  attr(:limit, :integer, required: true)
  attr(:unit, :string, default: "")

  def budget_meter(assigns) do
    pct =
      if assigns.limit > 0 do
        min(round(assigns.used * 100 / assigns.limit), 100)
      else
        0
      end

    assigns = assign(assigns, :pct, pct)

    ~H"""
    <div style="margin-bottom: 8px;">
      <div style="display: flex; justify-content: space-between; font-size: 12px; margin-bottom: 4px;">
        <span>{@label}</span>
        <span>{@used}{@unit} / {@limit}{@unit} ({@pct}%)</span>
      </div>
      <div
        class="ab-meter-track"
        role="progressbar"
        aria-label={@label}
        aria-valuenow={@used}
        aria-valuemin="0"
        aria-valuemax={@limit}
      >
        <div class="ab-meter-fill" style={"width: #{@pct}%;"}></div>
      </div>
    </div>
    """
  end

  defp filter_commands(items, ""), do: items

  defp filter_commands(items, query) do
    q = String.downcase(String.trim(query))
    Enum.filter(items, fn item -> String.contains?(String.downcase(item.label), q) end)
  end

  defp aria_sort(col_key, sort_by, "asc") when col_key == sort_by, do: "ascending"
  defp aria_sort(col_key, sort_by, "desc") when col_key == sort_by, do: "descending"
  defp aria_sort(_, _, _), do: "none"
end
