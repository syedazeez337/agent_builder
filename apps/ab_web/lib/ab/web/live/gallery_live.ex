defmodule AB.Web.GalleryLive do
  @moduledoc """
  Interactive component gallery page (`/gallery`) for Rung 15.

  Renders every shared UI component, keyboard navigation controls, light/dark
  theme toggle, command palette, sortable table, tree view, tabs, split pane,
  10,000-item virtualized list, code view frame, and live toast notifications.
  """

  use Phoenix.LiveView, layout: {AB.Web.Layouts, :root}

  import AB.Web.Components

  @virtual_total 10_000
  @virtual_window 20

  @commands [
    %{id: "theme", label: "Toggle Light / Dark Theme", shortcut: "t"},
    %{id: "toast_info", label: "Trigger Info Toast", shortcut: "n"},
    %{id: "tab_code", label: "Focus Code Tab", shortcut: "2"},
    %{id: "reset_split", label: "Reset Split Pane to 40%", shortcut: "0"}
  ]

  @table_columns [
    %{key: "name", label: "Component"},
    %{key: "category", label: "Category"},
    %{key: "status", label: "Accessibility"}
  ]

  @table_rows [
    %{id: "c1", name: "Data Table", category: "Data", status: "ARIA sort + scope"},
    %{
      id: "c2",
      name: "Command Palette",
      category: "Navigation",
      status: "ARIA dialog + combobox"
    },
    %{id: "c3", name: "Tree View", category: "Navigation", status: "ARIA tree + expanded"},
    %{id: "c4", name: "Virtual List", category: "Data", status: "ARIA setsize + posinset"}
  ]

  @tree_nodes [
    %{
      id: "apps",
      label: "apps/",
      children: [
        %{
          id: "ab_web",
          label: "ab_web/",
          children: [
            %{id: "components_ex", label: "components.ex", children: []},
            %{id: "gallery_live_ex", label: "gallery_live.ex", children: []}
          ]
        },
        %{id: "ab_http", label: "ab_http/", children: []}
      ]
    }
  ]

  @tabs [
    %{
      id: "overview",
      label: "Overview",
      content: "Shared UI shell with prebuilt LiveView JS and plain CSS tokens."
    },
    %{
      id: "keyboard",
      label: "Keyboard",
      content:
        "Use Ctrl+K for command palette, Arrow keys for tabs and split panes, and Escape to dismiss."
    },
    %{
      id: "a11y",
      label: "Accessibility",
      content: "Every interactive control has an accessible name, focus ring, and WAI-ARIA role."
    }
  ]

  @sample_code """
  defmodule AB.Factory.Gate do
    def evaluate(tier, head, receipt, review, owner_head) when tier in ["A", "B", "C"] do
      case AB.Workspace.Receipt.validate(receipt, head) do
        :ok -> check_review(tier, head, review, owner_head)
        {:error, _} = error -> error
      end
    end
  end
  """

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Component Gallery")
     |> assign(:theme, "light")
     |> assign(:palette_open, false)
     |> assign(:palette_query, "")
     |> assign(:palette_index, 0)
     |> assign(:commands, @commands)
     |> assign(:table_columns, @table_columns)
     |> assign(:table_rows, @table_rows)
     |> assign(:sort_by, "name")
     |> assign(:sort_dir, "asc")
     |> assign(:selected_row_id, "c1")
     |> assign(:tree_nodes, @tree_nodes)
     |> assign(:tree_expanded, MapSet.new(["apps", "ab_web"]))
     |> assign(:selected_tree_id, "components_ex")
     |> assign(:tabs, @tabs)
     |> assign(:active_tab, "overview")
     |> assign(:split_percent, 40)
     |> assign(:virtual_total, @virtual_total)
     |> assign(:virtual_window, @virtual_window)
     |> assign(:virtual_offset, 0)
     |> assign(:virtual_items, slice_virtual(0, @virtual_window, @virtual_total))
     |> assign(:sample_code, @sample_code)
     |> assign(:toasts, [
       %{
         id: "welcome",
         tone: "info",
         message: "Component gallery loaded with zero bundler dependencies."
       }
     ])
     |> assign(:toast_seq, 1)}
  end

  @impl true
  def handle_event("toggle_theme", _params, socket) do
    next = if socket.assigns.theme == "dark", do: "light", else: "dark"
    {:noreply, assign(socket, :theme, next)}
  end

  def handle_event("toggle_palette", _params, socket) do
    {:noreply,
     socket
     |> assign(:palette_open, not socket.assigns.palette_open)
     |> assign(:palette_index, 0)}
  end

  def handle_event("close_palette", _params, socket) do
    {:noreply, assign(socket, :palette_open, false)}
  end

  def handle_event("filter_palette", %{"query" => query}, socket) do
    {:noreply, socket |> assign(:palette_query, query) |> assign(:palette_index, 0)}
  end

  def handle_event("palette_keydown", %{"key" => "ArrowDown"}, socket) do
    {:noreply, update(socket, :palette_index, &(&1 + 1))}
  end

  def handle_event("palette_keydown", %{"key" => "ArrowUp"}, socket) do
    {:noreply, update(socket, :palette_index, &max(&1 - 1, 0))}
  end

  def handle_event("palette_keydown", %{"key" => "Escape"}, socket) do
    {:noreply, assign(socket, :palette_open, false)}
  end

  def handle_event("palette_keydown", _params, socket), do: {:noreply, socket}

  def handle_event("execute_active_command", _params, socket) do
    q = String.downcase(String.trim(socket.assigns.palette_query))

    filtered =
      if q == "" do
        socket.assigns.commands
      else
        Enum.filter(socket.assigns.commands, &String.contains?(String.downcase(&1.label), q))
      end

    case Enum.at(filtered, socket.assigns.palette_index) do
      %{id: id} -> run_command(id, socket)
      nil -> {:noreply, socket}
    end
  end

  def handle_event("run_command", %{"id" => id}, socket), do: run_command(id, socket)

  def handle_event("sort_table", %{"column" => col}, socket) do
    {dir, rows} =
      if socket.assigns.sort_by == col and socket.assigns.sort_dir == "asc" do
        {"desc",
         Enum.sort_by(
           socket.assigns.table_rows,
           &Map.get(&1, String.to_existing_atom(col)),
           :desc
         )}
      else
        {"asc",
         Enum.sort_by(socket.assigns.table_rows, &Map.get(&1, String.to_existing_atom(col)), :asc)}
      end

    {:noreply,
     socket |> assign(:sort_by, col) |> assign(:sort_dir, dir) |> assign(:table_rows, rows)}
  end

  def handle_event("select_table_row", %{"id" => id}, socket) do
    {:noreply, assign(socket, :selected_row_id, id)}
  end

  def handle_event("toggle_tree_node", %{"id" => id}, socket) do
    expanded =
      if MapSet.member?(socket.assigns.tree_expanded, id) do
        MapSet.delete(socket.assigns.tree_expanded, id)
      else
        MapSet.put(socket.assigns.tree_expanded, id)
      end

    {:noreply, assign(socket, :tree_expanded, expanded)}
  end

  def handle_event("select_tree_node", %{"id" => id}, socket) do
    {:noreply, assign(socket, :selected_tree_id, id)}
  end

  def handle_event("select_tab", %{"tab" => tab_id}, socket) do
    {:noreply, assign(socket, :active_tab, tab_id)}
  end

  def handle_event("tab_keydown", %{"key" => key, "current" => current}, socket)
      when key in ["ArrowRight", "ArrowLeft"] do
    ids = Enum.map(socket.assigns.tabs, & &1.id)
    idx = Enum.find_index(ids, &(&1 == current)) || 0
    step = if key == "ArrowRight", do: 1, else: -1
    next_id = Enum.at(ids, rem(idx + step + length(ids), length(ids)))
    {:noreply, assign(socket, :active_tab, next_id)}
  end

  def handle_event("tab_keydown", _params, socket), do: {:noreply, socket}

  def handle_event("resize_split", %{"delta" => delta}, socket) do
    d = parse_int(delta, 0)
    next = min(max(socket.assigns.split_percent + d, 20), 80)
    {:noreply, assign(socket, :split_percent, next)}
  end

  def handle_event("virtual_scroll", %{"offset" => offset}, socket) do
    max_offset = max(socket.assigns.virtual_total - socket.assigns.virtual_window, 0)
    clamped = min(max(parse_int(offset, 0), 0), max_offset)

    {:noreply,
     socket
     |> assign(:virtual_offset, clamped)
     |> assign(
       :virtual_items,
       slice_virtual(clamped, socket.assigns.virtual_window, socket.assigns.virtual_total)
     )}
  end

  def handle_event("push_toast", %{"tone" => tone, "message" => msg}, socket) do
    {:noreply, add_toast(socket, tone, msg)}
  end

  def handle_event("dismiss_toast", %{"id" => id}, socket) do
    {:noreply, update(socket, :toasts, fn list -> Enum.reject(list, &(&1.id == id)) end)}
  end

  defp run_command("theme", socket) do
    next = if socket.assigns.theme == "dark", do: "light", else: "dark"
    {:noreply, socket |> assign(:theme, next) |> assign(:palette_open, false)}
  end

  defp run_command("toast_info", socket) do
    {:noreply,
     socket
     |> add_toast("success", "Command executed from command palette.")
     |> assign(:palette_open, false)}
  end

  defp run_command("tab_code", socket) do
    {:noreply, socket |> assign(:active_tab, "keyboard") |> assign(:palette_open, false)}
  end

  defp run_command("reset_split", socket) do
    {:noreply, socket |> assign(:split_percent, 40) |> assign(:palette_open, false)}
  end

  defp run_command(_other, socket), do: {:noreply, assign(socket, :palette_open, false)}

  defp add_toast(socket, tone, message) do
    seq = socket.assigns.toast_seq + 1
    toast = %{id: "t-#{seq}", tone: tone, message: message}
    socket |> assign(:toast_seq, seq) |> update(:toasts, &(&1 ++ [toast]))
  end

  defp slice_virtual(offset, window, total) do
    stop = min(offset + window, total)

    if offset >= stop do
      []
    else
      for i <- (offset + 1)..stop do
        %{index: i, label: "log-event-#{String.pad_leading(Integer.to_string(i), 5, "0")}"}
      end
    end
  end

  defp parse_int(v, _default) when is_integer(v), do: v

  defp parse_int(v, default) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp parse_int(_, default), do: default

  @impl true
  def render(assigns) do
    ~H"""
    <.app_shell current_path="/gallery" theme={@theme}>
      <section class="ab-section">
        <div class="ab-section-header">
          <h1 class="ab-section-title">UI Shell &amp; Component Kit Gallery</h1>
          <div class="ab-controls">
            <.status_badge tone="info" label="Prebuilt LiveView JS" />
            <.status_badge tone="success" label="Zero Bundler" />
            <button
              type="button"
              class="ab-btn"
              phx-click="push_toast"
              phx-value-tone="success"
              phx-value-message="Accessible status toast triggered."
            >
              Show toast
            </button>
          </div>
        </div>
        <.tabs id="gallery-tabs" label="Gallery documentation" tabs={@tabs} active_tab={@active_tab} />
      </section>

      <section class="ab-section">
        <div class="ab-section-header">
          <h2 class="ab-section-title">Split Pane, Tree View, and Code Frame</h2>
        </div>
        <.split_pane id="gallery-split" percent={@split_percent}>
          <:left>
            <.tree_view
              id="gallery-tree"
              label="Workspace files"
              nodes={@tree_nodes}
              expanded={@tree_expanded}
              selected_id={@selected_tree_id}
            />
          </:left>
          <:right>
            <.code_frame
              id="gallery-code"
              filename="apps/ab_factory/lib/ab/factory/gate.ex"
              language="elixir"
              code={@sample_code}
              highlight_line={3}
            />
          </:right>
        </.split_pane>
      </section>

      <section class="ab-section">
        <div class="ab-section-header">
          <h2 class="ab-section-title">Sortable Data Table</h2>
        </div>
        <.data_table
          id="gallery-table"
          caption="Component accessibility matrix"
          columns={@table_columns}
          rows={@table_rows}
          sort_by={@sort_by}
          sort_dir={@sort_dir}
          selected_id={@selected_row_id}
        />
      </section>

      <section class="ab-section">
        <div class="ab-section-header">
          <h2 class="ab-section-title">Virtualized Long List (10,000 items)</h2>
        </div>
        <.virtual_list
          id="gallery-vlist"
          label="Virtual event stream"
          total={@virtual_total}
          offset={@virtual_offset}
          window={@virtual_window}
          items={@virtual_items}
        />
      </section>

      <.command_palette
        open={@palette_open}
        query={@palette_query}
        items={@commands}
        active_index={@palette_index}
      />

      <.toast_region toasts={@toasts} />
    </.app_shell>
    """
  end
end
