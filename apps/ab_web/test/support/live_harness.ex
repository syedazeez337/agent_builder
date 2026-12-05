defmodule AB.Web.LiveHarness do
  @moduledoc """
  Pure-Elixir LiveView test harness (zero native HTML parser NIFs).

  Drives `mount/3`, `handle_event/3`, `handle_info/2`, and `render/1` directly
  and parses the rendered HEEx HTML with pure-Elixir `Floki` so tests run
  under `mix ab.audit_native` without `lazy_html`.
  """

  import ExUnit.Assertions

  alias Phoenix.LiveView.Socket

  def mount(module, params \\ %{}, session \\ %{}, connected? \\ true) do
    socket = %Socket{
      endpoint: AB.Web.Endpoint,
      transport_pid: if(connected?, do: self(), else: nil)
    }

    {:ok, socket} = module.mount(params, session, socket)
    {module, socket}
  end

  def event({module, socket}, event_name, params \\ %{}) do
    {:noreply, next_socket} = module.handle_event(event_name, params, socket)
    {module, next_socket}
  end

  def info({module, socket}, message) do
    {:noreply, next_socket} = module.handle_info(message, socket)
    {module, next_socket}
  end

  def html({module, socket}) do
    socket.assigns
    |> module.render()
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  def parse(view_or_html) do
    bin = if is_binary(view_or_html), do: view_or_html, else: html(view_or_html)
    {:ok, doc} = Floki.parse_fragment(bin)
    doc
  end

  @doc "Runs structural WAI-ARIA and keyboard accessibility checks on rendered HTML."
  def assert_accessible!(view_or_html) do
    doc = parse(view_or_html)

    # 1. Skip link + core landmarks
    assert Floki.find(doc, "a.ab-skip-link[href='#main-content']") != [],
           "missing skip-to-main-content link"

    assert Floki.find(doc, "header[role='banner']") != [], "missing banner landmark"
    assert Floki.find(doc, "nav[aria-label]") != [], "missing labeled navigation landmark"
    assert Floki.find(doc, "main#main-content") != [], "missing main landmark"

    # 2. No duplicate element IDs
    ids =
      doc
      |> Floki.find("[id]")
      |> Enum.map(fn el -> hd(Floki.attribute(el, "id")) end)

    assert length(ids) == length(Enum.uniq(ids)),
           "duplicate element IDs found: #{inspect(ids -- Enum.uniq(ids))}"

    id_set = MapSet.new(ids)

    # 3. Every button has visible text or an aria-label
    for btn <- Floki.find(doc, "button") do
      text = btn |> Floki.text() |> String.trim()
      aria = Floki.attribute(btn, "aria-label") |> List.first("") |> String.trim()

      assert text != "" or aria != "",
             "button without accessible name: #{inspect(btn)}"
    end

    # 4. Every tab's aria-controls points to an existing panel when selected, and every tabpanel's aria-labelledby exists
    for tab <- Floki.find(doc, "[role='tab'][aria-selected='true']") do
      controls = Floki.attribute(tab, "aria-controls") |> List.first()

      assert controls && MapSet.member?(id_set, controls),
             "selected tab aria-controls=#{inspect(controls)} does not match any element ID"
    end

    for panel <- Floki.find(doc, "[role='tabpanel']") do
      labelled_by = Floki.attribute(panel, "aria-labelledby") |> List.first()

      assert labelled_by && MapSet.member?(id_set, labelled_by),
             "tabpanel aria-labelledby=#{inspect(labelled_by)} does not match any element ID"
    end

    # 5. Every table header has scope="col"
    for th <- Floki.find(doc, "table th") do
      assert Floki.attribute(th, "scope") == ["col"],
             "table <th> missing scope=\"col\": #{inspect(th)}"
    end

    :ok
  end
end
