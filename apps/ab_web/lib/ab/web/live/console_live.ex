defmodule AB.Web.ConsoleLive do
  @moduledoc """
  Live Factory Console (`/console` and `/`) for Rung 16.

  Streams live runs, transcripts, tool calls, gate decisions, owner questions,
  and budgets to the browser over `AB.Web.PubSub`, and exposes pause, resume,
  cancel, queue-issue, and owner-decision controls matching the CLI.
  """

  use Phoenix.LiveView, layout: {AB.Web.Layouts, :root}

  import AB.Web.Components

  alias AB.Web.Console.Hub

  @commands [
    %{id: "theme", label: "Toggle Light / Dark Theme", shortcut: "t"},
    %{id: "pause", label: "Pause Selected Run", shortcut: "p"},
    %{id: "resume", label: "Resume Selected Run", shortcut: "r"},
    %{id: "gallery", label: "Open Component Gallery", shortcut: "g"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(AB.Web.PubSub, Hub.topic())
    end

    runs = Hub.list_runs()

    selected_id =
      case runs do
        [first | _] -> first.id
        [] -> nil
      end

    {:ok,
     socket
     |> assign(:page_title, "Factory Console")
     |> assign(:theme, "light")
     |> assign(:palette_open, false)
     |> assign(:palette_query, "")
     |> assign(:palette_index, 0)
     |> assign(:commands, @commands)
     |> assign(:runs, runs)
     |> assign(:selected_id, selected_id)
     |> assign(:active_tab, "transcript")
     |> assign(:owner_answer, "")
     |> assign(:toasts, [])
     |> assign(:toast_seq, 0)}
  end

  @impl true
  def handle_info({:console_event, _event}, socket) do
    runs = Hub.list_runs()
    selected_id = resolve_selected_id(socket.assigns.selected_id, runs)
    {:noreply, socket |> assign(:runs, runs) |> assign(:selected_id, selected_id)}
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
    case Enum.at(socket.assigns.commands, socket.assigns.palette_index) do
      %{id: id} -> handle_event("run_command", %{"id" => id}, socket)
      nil -> {:noreply, socket}
    end
  end

  def handle_event("run_command", %{"id" => "theme"}, socket) do
    next = if socket.assigns.theme == "dark", do: "light", else: "dark"
    {:noreply, socket |> assign(:theme, next) |> assign(:palette_open, false)}
  end

  def handle_event("run_command", %{"id" => "pause"}, socket) do
    socket = assign(socket, :palette_open, false)

    if socket.assigns.selected_id,
      do: handle_event("pause_run", %{"id" => socket.assigns.selected_id}, socket),
      else: {:noreply, socket}
  end

  def handle_event("run_command", %{"id" => "resume"}, socket) do
    socket = assign(socket, :palette_open, false)

    if socket.assigns.selected_id,
      do: handle_event("resume_run", %{"id" => socket.assigns.selected_id}, socket),
      else: {:noreply, socket}
  end

  def handle_event("run_command", _params, socket) do
    {:noreply, assign(socket, :palette_open, false)}
  end

  def handle_event("select_run", %{"id" => id}, socket) do
    {:noreply, assign(socket, :selected_id, id)}
  end

  def handle_event("select_tab", %{"tab" => tab_id}, socket) do
    {:noreply, assign(socket, :active_tab, tab_id)}
  end

  def handle_event("tab_keydown", _params, socket), do: {:noreply, socket}

  def handle_event("pause_run", %{"id" => id}, socket) do
    case Hub.pause_run(id) do
      {:ok, _} ->
        {:noreply, refresh_runs(socket, id) |> push_toast("warning", "Run #{id} paused.")}

      {:error, reason} ->
        {:noreply, push_toast(socket, "danger", "Pause failed: #{inspect(reason)}")}
    end
  end

  def handle_event("resume_run", %{"id" => id}, socket) do
    case Hub.resume_run(id) do
      {:ok, _} ->
        {:noreply, refresh_runs(socket, id) |> push_toast("success", "Run #{id} resumed.")}

      {:error, reason} ->
        {:noreply, push_toast(socket, "danger", "Resume failed: #{inspect(reason)}")}
    end
  end

  def handle_event("cancel_run", %{"id" => id}, socket) do
    case Hub.cancel_run(id) do
      {:ok, _} ->
        {:noreply, refresh_runs(socket, id) |> push_toast("info", "Run #{id} cancelled.")}

      {:error, reason} ->
        {:noreply, push_toast(socket, "danger", "Cancel failed: #{inspect(reason)}")}
    end
  end

  def handle_event("answer_owner", %{"run_id" => id, "answer" => answer} = params, socket) do
    decision =
      case Map.get(params, "decision") do
        "approve" -> :approve
        "reject" -> :reject
        _ -> nil
      end

    case Hub.answer_owner(id, answer, decision) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:owner_answer, "")
         |> refresh_runs(id)
         |> push_toast("success", "Owner response recorded for #{id}.")}

      {:error, reason} ->
        {:noreply, push_toast(socket, "danger", "Owner response failed: #{inspect(reason)}")}
    end
  end

  def handle_event("decide_owner", %{"id" => id, "decision" => dec}, socket)
      when dec in ["approve", "reject"] do
    decision = String.to_existing_atom(dec)

    case Hub.answer_owner(id, "Owner clicked #{dec}", decision) do
      {:ok, _} ->
        {:noreply,
         refresh_runs(socket, id)
         |> push_toast("success", "Owner decision (#{dec}) recorded for #{id}.")}

      {:error, reason} ->
        {:noreply, push_toast(socket, "danger", "Decision failed: #{inspect(reason)}")}
    end
  end

  def handle_event("queue_issue", params, socket) do
    fields = %{
      "title" => Map.get(params, "title", ""),
      "body" => Map.get(params, "body", ""),
      "repo" => Map.get(params, "repo", "local/repo"),
      "base" => Map.get(params, "base", "main"),
      "tier" => Map.get(params, "tier", "A")
    }

    case Hub.add_issue(fields) do
      {:ok, run} ->
        {:noreply,
         refresh_runs(socket, run.id)
         |> push_toast("success", "Queued issue #{run.id}.")}

      {:error, reason} ->
        {:noreply, push_toast(socket, "danger", "Queue failed: #{inspect(reason)}")}
    end
  end

  def handle_event("dismiss_toast", %{"id" => id}, socket) do
    {:noreply, update(socket, :toasts, fn list -> Enum.reject(list, &(&1.id == id)) end)}
  end

  defp refresh_runs(socket, preferred_id) do
    runs = Hub.list_runs()
    selected = resolve_selected_id(preferred_id || socket.assigns.selected_id, runs)
    socket |> assign(:runs, runs) |> assign(:selected_id, selected)
  end

  defp resolve_selected_id(nil, [first | _]), do: first.id
  defp resolve_selected_id(nil, []), do: nil

  defp resolve_selected_id(id, runs) do
    if Enum.any?(runs, &(&1.id == id)) do
      id
    else
      case runs do
        [first | _] -> first.id
        [] -> nil
      end
    end
  end

  defp push_toast(socket, tone, message) do
    seq = socket.assigns.toast_seq + 1
    toast = %{id: "ct-#{seq}", tone: tone, message: message}
    socket |> assign(:toast_seq, seq) |> update(:toasts, &(&1 ++ [toast]))
  end

  defp status_tone(:running), do: "info"
  defp status_tone(:paused), do: "warning"
  defp status_tone(:held_for_owner), do: "warning"
  defp status_tone(:completed), do: "success"
  defp status_tone(:failed), do: "danger"
  defp status_tone(:cancelled), do: "neutral"
  defp status_tone(_), do: "neutral"

  @impl true
  def render(assigns) do
    selected = Enum.find(assigns.runs, &(&1.id == assigns.selected_id))
    assigns = assign(assigns, :selected, selected)

    ~H"""
    <.app_shell current_path="/console" theme={@theme}>
      <div class="ab-console-grid">
        <aside aria-label="Factory runs">
          <section class="ab-section">
            <div class="ab-section-header">
              <h1 class="ab-section-title">Factory Runs ({length(@runs)})</h1>
            </div>
            <ul class="ab-run-list" role="list" aria-label="Run list">
              <li
                :for={run <- @runs}
                class="ab-run-card"
                aria-current={to_string(run.id == @selected_id)}
                phx-click="select_run"
                phx-value-id={run.id}
              >
                <div style="display: flex; justify-content: space-between; align-items: center; gap: 6px;">
                  <strong>{run.title}</strong>
                  <.status_badge tone={status_tone(run.status)} label={Atom.to_string(run.status)} />
                </div>
                <div style="font-size: 12px; color: var(--ab-text-muted); margin-top: 4px;">
                  {run.repo} · Tier {run.tier} · {run.id}
                </div>
              </li>
              <li :if={@runs == []} style="color: var(--ab-text-muted);">
                No factory runs yet. Queue an issue below.
              </li>
            </ul>
          </section>

          <section class="ab-section">
            <div class="ab-section-header">
              <h2 class="ab-section-title">Queue Issue</h2>
            </div>
            <form phx-submit="queue_issue" aria-label="Queue factory issue">
              <div style="display: flex; flex-direction: column; gap: 8px;">
                <label>
                  <span>Title</span>
                  <input name="title" type="text" required style="width: 100%;" />
                </label>
                <label>
                  <span>Body</span>
                  <input name="body" type="text" required style="width: 100%;" />
                </label>
                <label>
                  <span>Repo</span>
                  <input name="repo" type="text" value="owner/repo" required style="width: 100%;" />
                </label>
                <label>
                  <span>Base</span>
                  <input name="base" type="text" value="main" required style="width: 100%;" />
                </label>
                <label>
                  <span>Tier</span>
                  <select name="tier" style="width: 100%;">
                    <option value="A">Tier A</option>
                    <option value="B">Tier B</option>
                    <option value="C">Tier C (Owner gate)</option>
                  </select>
                </label>
                <button type="submit" class="ab-btn ab-btn-primary">Queue issue</button>
              </div>
            </form>
          </section>
        </aside>

        <div>
          <section :if={@selected} class="ab-section" aria-label="Selected run details">
            <div class="ab-section-header">
              <div>
                <h2 class="ab-section-title">{@selected.title}</h2>
                <div style="font-size: 12px; color: var(--ab-text-muted);">
                  Run {@selected.id} · {@selected.repo} · Tier {@selected.tier}
                </div>
              </div>
              <div class="ab-controls">
                <.status_badge
                  tone={status_tone(@selected.status)}
                  label={Atom.to_string(@selected.status)}
                />
                <button
                  :if={@selected.status == :running}
                  type="button"
                  class="ab-btn"
                  phx-click="pause_run"
                  phx-value-id={@selected.id}
                >
                  Pause
                </button>
                <button
                  :if={@selected.status == :paused}
                  type="button"
                  class="ab-btn ab-btn-primary"
                  phx-click="resume_run"
                  phx-value-id={@selected.id}
                >
                  Resume
                </button>
                <button
                  :if={@selected.status in [:queued, :running, :paused, :held_for_owner]}
                  type="button"
                  class="ab-btn ab-btn-danger"
                  phx-click="cancel_run"
                  phx-value-id={@selected.id}
                >
                  Cancel
                </button>
              </div>
            </div>

            <div
              :if={@selected.owner_question && @selected.owner_question.status == :pending}
              class="ab-owner-banner"
              role="region"
              aria-label="Owner question"
            >
              <strong>Owner action required:</strong>
              <p style="margin: 6px 0 10px 0;">{@selected.owner_question.prompt}</p>
              <form phx-submit="answer_owner" style="display: flex; gap: 8px; flex-wrap: wrap;">
                <input type="hidden" name="run_id" value={@selected.id} />
                <label class="ab-sr-only" for="owner-answer-input">Owner answer</label>
                <input
                  id="owner-answer-input"
                  name="answer"
                  type="text"
                  value={@owner_answer}
                  placeholder="Enter owner response..."
                  style="flex: 1; min-width: 200px;"
                />
                <button type="submit" class="ab-btn ab-btn-primary">Send answer</button>
                <button
                  type="button"
                  class="ab-btn"
                  phx-click="decide_owner"
                  phx-value-id={@selected.id}
                  phx-value-decision="approve"
                >
                  Approve merge
                </button>
                <button
                  type="button"
                  class="ab-btn ab-btn-danger"
                  phx-click="decide_owner"
                  phx-value-id={@selected.id}
                  phx-value-decision="reject"
                >
                  Reject
                </button>
              </form>
            </div>

            <div
              :if={@selected.owner_question && @selected.owner_question.status == :answered}
              class="ab-section"
              aria-label="Answered owner question"
            >
              <strong>Owner answered:</strong> {@selected.owner_question.answer}
              <span :if={@selected.owner_question.decision}>
                ({Atom.to_string(@selected.owner_question.decision)})
              </span>
            </div>

            <div style="margin-bottom: 14px;">
              <.budget_meter
                label="Turns"
                used={@selected.budget.turns}
                limit={@selected.budget.max_turns}
              />
              <.budget_meter
                label="Tokens"
                used={@selected.budget.tokens}
                limit={@selected.budget.max_tokens}
              />
            </div>

            <div class="ab-tablist" role="tablist" aria-label="Run inspector">
              <button
                id="console-tab-transcript"
                type="button"
                role="tab"
                class="ab-tab"
                aria-selected={to_string(@active_tab == "transcript")}
                aria-controls="console-panel-transcript"
                phx-click="select_tab"
                phx-value-tab="transcript"
              >
                Transcript ({length(@selected.transcript)})
              </button>
              <button
                id="console-tab-tools"
                type="button"
                role="tab"
                class="ab-tab"
                aria-selected={to_string(@active_tab == "tools")}
                aria-controls="console-panel-tools"
                phx-click="select_tab"
                phx-value-tab="tools"
              >
                Tool Calls ({length(@selected.tool_calls)})
              </button>
              <button
                id="console-tab-gate"
                type="button"
                role="tab"
                class="ab-tab"
                aria-selected={to_string(@active_tab == "gate")}
                aria-controls="console-panel-gate"
                phx-click="select_tab"
                phx-value-tab="gate"
              >
                Gate Decisions
              </button>
            </div>

            <div
              :if={@active_tab == "transcript"}
              id="console-panel-transcript"
              role="tabpanel"
              aria-labelledby="console-tab-transcript"
            >
              <div :for={entry <- @selected.transcript} class="ab-transcript-entry">
                <strong>{entry.role}:</strong> {entry.text}
              </div>
              <p :if={@selected.transcript == []} style="color: var(--ab-text-muted);">
                Waiting for live transcript events...
              </p>
            </div>

            <div
              :if={@active_tab == "tools"}
              id="console-panel-tools"
              role="tabpanel"
              aria-labelledby="console-tab-tools"
            >
              <table class="ab-table">
                <caption class="ab-sr-only">Tool calls for run {@selected.id}</caption>
                <thead>
                  <tr>
                    <th scope="col">Tool</th>
                    <th scope="col">Status</th>
                    <th scope="col">Summary</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={tc <- @selected.tool_calls}>
                    <td>{tc.tool}</td>
                    <td>{tc.status}</td>
                    <td>{tc.summary}</td>
                  </tr>
                </tbody>
              </table>
            </div>

            <div
              :if={@active_tab == "gate"}
              id="console-panel-gate"
              role="tabpanel"
              aria-labelledby="console-tab-gate"
            >
              <pre :if={@selected.gate} class="ab-code-pre" style="padding: 10px;">{inspect(@selected.gate, pretty: true)}</pre>
              <p :if={!@selected.gate} style="color: var(--ab-text-muted);">
                No gate decision recorded yet.
              </p>
            </div>
          </section>

          <section :if={!@selected} class="ab-section">
            <h2 class="ab-section-title">No run selected</h2>
            <p>Start a run or queue an issue to stream live transcripts, tool calls, and gate decisions.</p>
          </section>
        </div>
      </div>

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
