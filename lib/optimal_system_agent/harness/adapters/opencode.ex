defmodule OptimalSystemAgent.Harness.Adapters.OpenCode do
  @moduledoc """
  OpenCode adapter: one `opencode serve` per Chat on a random loopback port
  with a random password, driven over REST with events from `/event` SSE,
  ported from Miosa Desktop's `adapters/opencode/index.ts`.

  Tests inject a fake client module via `:client` + `:client_options` so no
  real `opencode` binary or HTTP server is required; the default
  `OpenCode.HttpClient` speaks to a real `opencode serve`.
  """

  @behaviour OptimalSystemAgent.Harness.Adapter

  use GenServer
  require Logger

  alias OptimalSystemAgent.Harness.AdapterHost
  alias OptimalSystemAgent.Harness.Adapters.OpenCode.Normalize
  alias OptimalSystemAgent.Harness.Protocol
  alias OptimalSystemAgent.Harness.Transport.ChildProcess

  @call_timeout 600_000

  @irreversible_commands [
    "rm *",
    "rmdir *",
    "shred *",
    "dd *",
    "mkfs*",
    "sudo *",
    "git push*",
    "git reset --hard*",
    "git clean*",
    "git branch -D*",
    "git checkout -- *",
    "git restore *",
    "docker rm*",
    "docker system prune*",
    "kubectl delete*"
  ]

  defstruct [
    :options,
    :host,
    :client_mod,
    :client_ref,
    :server_child,
    :server_monitor,
    :password,
    :session_id,
    :turn,
    :normalizer,
    :pending_prompt,
    :closed,
    :ready,
    pending_permissions: %{}
  ]

  # ── Adapter behaviour ─────────────────────────────────────────────────

  @impl true
  def harness, do: "opencode"

  @impl true
  def open(options, host) when is_map(options) and is_pid(host) do
    GenServer.start(__MODULE__, {options, host})
  end

  @impl true
  def prompt(pid, turn) do
    GenServer.call(pid, {:prompt, turn}, @call_timeout)
  catch
    :exit, reason -> %{status: :failed, error: "OpenCode session unavailable: #{inspect(reason)}"}
  end

  @impl true
  def interrupt(pid) do
    GenServer.call(pid, :interrupt, 5_000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def close(pid) do
    GenServer.call(pid, :close, 5_000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  def alive?(_), do: false

  @impl true
  def session_exists?(native_session_id, cwd, options \\ []) do
    case Keyword.get(options, :session_exists) do
      fun when is_function(fun, 2) ->
        fun.(native_session_id, cwd)

      fun when is_function(fun, 1) ->
        fun.(native_session_id)

      _ ->
        data =
          System.get_env("XDG_DATA_HOME") || Path.join([System.user_home!(), ".local", "share"])

        root = Path.join(data, "opencode")

        File.exists?(Path.join(root, "opencode.db")) or
          Path.wildcard(Path.join([root, "storage", "session", "**", "*#{native_session_id}*"])) !=
            []
    end
  end

  @impl true
  def status(options \\ []) do
    command = Keyword.get(options, :command) || System.find_executable("opencode") || "opencode"

    %{
      harness: "opencode",
      installed: System.find_executable(command) != nil or File.exists?(command),
      version: nil,
      logged_in: nil,
      account: nil
    }
  end

  # ── GenServer ─────────────────────────────────────────────────────────

  @impl true
  def init({options, host}) do
    Process.flag(:trap_exit, true)
    options = normalize_options(options)

    client_mod =
      options[:client] || OptimalSystemAgent.Harness.Adapters.OpenCode.Client.HttpClient

    state = %__MODULE__{
      options: options,
      host: host,
      client_mod: client_mod,
      normalizer: Normalize.new(),
      closed: false,
      ready: false
    }

    if options[:client] do
      client_opts = options[:client_options] || %{}

      case client_mod.start(client_opts) do
        {:ok, ref} ->
          client_mod.subscribe(ref, self())
          state = %{state | client_ref: ref}

          case ensure_session(state) do
            {:ok, state} -> {:ok, state}
            {:error, reason} -> {:stop, reason}
          end

        {:error, reason} ->
          {:stop, reason}
      end
    else
      password = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
      command = options[:command] || System.find_executable("opencode") || "opencode"
      args = options[:args] || ["serve", "--port", "0", "--hostname", "127.0.0.1"]

      env =
        (options[:env] || %{})
        |> Map.new(fn {k, v} -> {to_string(k), to_string(v)} end)
        |> Map.put("OPENCODE_SERVER_PASSWORD", password)
        |> Map.put("OPENCODE_CONFIG_CONTENT", config_json(options[:settings] || %{}))

      case ChildProcess.start_link(
             command: command,
             args: args,
             cd: options[:cwd],
             env: env,
             notify: self()
           ) do
        {:ok, child} ->
          Process.unlink(child)
          monitor = Process.monitor(child)
          {:ok, %{state | server_child: child, server_monitor: monitor, password: password}}

        {:error, reason} ->
          {:stop, reason}
      end
    end
  end

  defp ensure_session(state) do
    resume = state.options[:resume]

    result =
      if is_binary(resume) and resume != "" do
        case state.client_mod.request(
               state.client_ref,
               "GET",
               "/session/#{URI.encode_www_form(resume)}",
               nil
             ) do
          {:ok, _} -> {:ok, resume}
          {:error, _} -> create_session(state)
        end
      else
        create_session(state)
      end

    case result do
      {:ok, session_id} ->
        AdapterHost.emit(state.host, self(), %{
          type: :native_session,
          native_session_id: session_id
        })

        state = %{state | session_id: session_id, ready: true}

        state =
          case state.pending_prompt do
            nil ->
              state

            {turn, from} ->
              state = %{state | pending_prompt: nil}
              send_prompt_async(state, turn, from)
          end

        {:ok, state}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_session(state) do
    body = %{"title" => "OSA #{state.options[:session_id]}"}

    case state.client_mod.request(state.client_ref, "POST", "/session", body) do
      {:ok, %{"id" => id}} when is_binary(id) -> {:ok, id}
      {:ok, other} -> {:error, "OpenCode returned no session id: #{inspect(other)}"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_options(options) do
    Map.new(options, fn
      {k, v} when is_binary(k) -> {String.to_atom(k), v}
      {k, v} -> {k, v}
    end)
  end

  @impl true
  def handle_call({:prompt, turn}, from, state) do
    cond do
      state.closed ->
        {:reply, %{status: :failed, error: "The OpenCode session has ended."}, state}

      state.turn != nil ->
        {:reply, %{status: :failed, error: "A turn is already running."}, state}

      not state.ready and is_nil(state.server_child) ->
        {:reply, %{status: :failed, error: "OpenCode server is not ready."}, state}

      true ->
        turn = normalize_turn(turn)

        if state.ready do
          send_prompt_async(state, turn, from)
        else
          {:noreply, %{state | pending_prompt: {turn, from}}}
        end
    end
  end

  def handle_call(:interrupt, _from, state) do
    state =
      case state.turn do
        nil ->
          state

        turn ->
          turn = %{turn | aborted: true}

          if state.client_ref && state.session_id do
            state.client_mod.request(
              state.client_ref,
              "POST",
              "/session/#{URI.encode_www_form(state.session_id)}/abort",
              nil
            )
          end

          timer = Process.send_after(self(), {:interrupt_timeout, turn.turn_id}, 2_000)
          %{state | turn: %{turn | timer: timer}}
      end

    {:reply, :ok, state}
  end

  def handle_call(:close, _from, state) do
    state = finish_turn(state, %{status: :cancelled, error: "Session closed"})
    if state.client_ref, do: state.client_mod.close(state.client_ref)
    if state.server_child, do: ChildProcess.close(state.server_child)
    {:stop, :normal, :ok, %{state | client_ref: nil, server_child: nil, closed: true}}
  end

  @impl true
  def handle_info({:harness_child, child, {:line, line}}, %{server_child: child} = state) do
    clean = strip_ansi(line)

    case Regex.run(~r/listening on (http:\/\/[^\s]+)/u, clean) do
      [_, url] ->
        if state.client_ref == nil do
          client_opts = %{
            base_url: String.trim_trailing(url, "/"),
            password: state.password,
            directory: state.options[:cwd] || File.cwd!()
          }

          case state.client_mod.start(client_opts) do
            {:ok, ref} ->
              state.client_mod.subscribe(ref, self())
              state = %{state | client_ref: ref}

              case ensure_session(state) do
                {:ok, state} ->
                  {:noreply, state}

                {:error, reason} ->
                  state = fail_pending(state, "OpenCode session failed: #{inspect(reason)}")
                  {:noreply, state}
              end

            {:error, reason} ->
              {:noreply, fail_pending(state, "OpenCode client failed: #{inspect(reason)}")}
          end
        else
          {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:harness_child, child, {:exit, status}}, %{server_child: child} = state) do
    outcome = %{
      status: :failed,
      error: "opencode serve exited before finishing (#{inspect(status)})"
    }

    state = %{state | server_child: nil, ready: false}
    state = if state.turn, do: finish_turn(state, outcome), else: state
    state = fail_pending(state, outcome.error)
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{server_monitor: ref} = state) do
    if state.server_child == nil do
      {:noreply, state}
    else
      state = %{state | server_child: nil, server_monitor: nil, ready: false}

      state =
        if state.turn,
          do:
            finish_turn(state, %{
              status: :failed,
              error: "opencode serve ended: #{inspect(reason)}"
            }),
          else: state

      {:noreply, state}
    end
  end

  def handle_info({:opencode_event, event}, state) do
    if state.session_id != nil and Normalize.event_session_id(event) == state.session_id do
      {events, normalizer} = Normalize.event(state.normalizer, event)
      state = %{state | normalizer: normalizer}

      Enum.each(events, fn e -> AdapterHost.emit(state.host, self(), e) end)

      state = handle_event_side_effects(event, state)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info(:opencode_stream_closed, state) do
    if state.turn do
      {:noreply, finish_turn(state, %{status: :failed, error: "OpenCode event stream closed"})}
    else
      {:noreply, state}
    end
  end

  def handle_info({:harness_approval_answer, ref, answer}, state) do
    case Map.pop(state.pending_permissions, ref) do
      {nil, _} ->
        {:noreply, state}

      {request_id, rest} ->
        body =
          if AdapterHost.approved?(answer) do
            %{"reply" => "once"}
          else
            base = %{"reply" => "reject"}

            if is_binary(answer["note"]) and answer["note"] != "",
              do: Map.put(base, "message", answer["note"]),
              else: base
          end

        if state.client_ref do
          state.client_mod.request(
            state.client_ref,
            "POST",
            "/permission/#{URI.encode_www_form(request_id)}/reply",
            body
          )
        end

        {:noreply, %{state | pending_permissions: rest}}
    end
  end

  def handle_info({:interrupt_timeout, turn_id}, %{turn: %{turn_id: turn_id} = turn} = state) do
    state = %{state | turn: %{turn | aborted: true}}
    {:noreply, finish_turn(state, %{status: :cancelled, error: nil})}
  end

  def handle_info({:interrupt_timeout, _turn_id}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  # ── Turn handling ─────────────────────────────────────────────────────

  defp send_prompt_async(state, turn, from) do
    normalizer = Normalize.begin_turn(state.normalizer, turn.turn_id)
    settings = turn.settings || %{}

    body =
      %{
        "parts" => [%{"type" => "text", "text" => turn.text}],
        "agent" =>
          if((settings["interactionMode"] || settings[:interaction_mode]) == "plan",
            do: "plan",
            else: "build"
          )
      }
      |> put_model(turn.model)

    case state.client_mod.request(
           state.client_ref,
           "POST",
           "/session/#{URI.encode_www_form(state.session_id)}/prompt_async",
           body
         ) do
      {:ok, _} ->
        turn_state = %{
          turn_id: turn.turn_id,
          from: from,
          aborted: false,
          error: nil,
          timer: nil,
          busy: false
        }

        {:noreply, %{state | normalizer: normalizer, turn: turn_state}}

      {:error, reason} ->
        GenServer.reply(from, %{status: :failed, error: to_string(reason)})
        {:noreply, state}
    end
  end

  defp put_model(body, model) when is_binary(model) and model not in ["", "default"] do
    case String.split(model, "/", parts: 2) do
      [provider, model_id] ->
        Map.put(body, "model", %{"providerID" => provider, "modelID" => model_id})

      _ ->
        Map.put(body, "model", %{"modelID" => model})
    end
  end

  defp put_model(body, _), do: body

  defp handle_event_side_effects(%{"type" => "permission.asked"} = event, state) do
    props = event["properties"] || %{}
    request_id = props["id"]
    ref = make_ref()
    state = %{state | pending_permissions: Map.put(state.pending_permissions, ref, request_id)}
    AdapterHost.request_approval(state.host, self(), ref, Normalize.approval_request(props))
    state
  end

  defp handle_event_side_effects(%{"type" => "question.asked"} = event, state) do
    props = event["properties"] || %{}
    id = props["id"]
    turn_id = if state.turn, do: state.turn.turn_id, else: "turn"

    item =
      Protocol.notice(
        "#{turn_id}/question/#{id}",
        "OpenCode asked a question OSA cannot show yet; answer it in your next message."
      )

    AdapterHost.emit(state.host, self(), %{type: :item, item: item})

    if state.client_ref do
      state.client_mod.request(
        state.client_ref,
        "POST",
        "/question/#{URI.encode_www_form(id)}/reject",
        nil
      )
    end

    state
  end

  defp handle_event_side_effects(%{"type" => "session.status"} = event, state) do
    status = get_in(event, ["properties", "status", "type"])

    case state.turn do
      nil ->
        state

      turn ->
        turn = if status == "busy", do: %{turn | busy: true}, else: turn
        state = %{state | turn: turn}

        if turn.busy and status == "idle" do
          finish_turn(state, %{status: :completed, error: nil})
        else
          state
        end
    end
  end

  defp handle_event_side_effects(%{"type" => "session.idle"}, state) do
    if state.turn, do: finish_turn(state, %{status: :completed, error: nil}), else: state
  end

  defp handle_event_side_effects(%{"type" => "session.error"} = event, state) do
    error = get_in(event, ["properties", "error"]) || %{}

    case state.turn do
      nil ->
        state

      turn ->
        if error["name"] == "MessageAbortedError" or turn.aborted do
          finish_turn(state, %{status: :cancelled, error: nil})
        else
          message =
            get_in(error, ["data", "message"]) || error["name"] || "OpenCode reported an error"

          finish_turn(state, %{status: :failed, error: message})
        end
    end
  end

  defp handle_event_side_effects(_event, state), do: state

  defp finish_turn(%{turn: nil} = state, _outcome), do: state

  defp finish_turn(%{turn: turn} = state, outcome) do
    if turn.timer, do: Process.cancel_timer(turn.timer)
    GenServer.reply(turn.from, outcome)
    %{state | turn: nil}
  end

  defp fail_pending(%{pending_prompt: nil} = state, _reason), do: state

  defp fail_pending(%{pending_prompt: {_turn, from}} = state, reason) do
    GenServer.reply(from, %{status: :failed, error: reason})
    %{state | pending_prompt: nil}
  end

  defp normalize_turn(turn) do
    turn = if is_map(turn), do: turn, else: %{}

    %{
      turn_id:
        to_string(
          turn[:turn_id] || turn["turn_id"] || "turn-#{System.unique_integer([:positive])}"
        ),
      text: to_string(turn[:text] || turn["text"] || ""),
      settings: turn[:settings] || turn["settings"] || %{},
      model: turn[:model] || turn["model"]
    }
  end

  defp strip_ansi(value) do
    Regex.replace(~r/\e\[[0-9;]*[A-Za-z]/u, value, "")
  end

  @doc "OpenCode inline config (permissions, no autoupdate/share), passed via OPENCODE_CONFIG_CONTENT."
  def config_json(settings) when is_map(settings) do
    mode = settings["interactionMode"] || settings[:interaction_mode] || "chat"
    autonomy = settings["autonomy"] || settings[:autonomy] || "low"

    permission =
      cond do
        mode == "plan" ->
          %{
            "edit" => "deny",
            "bash" => "ask",
            "webfetch" => "ask",
            "external_directory" => "deny"
          }

        autonomy == "off" ->
          %{"edit" => "ask", "bash" => "ask", "webfetch" => "ask", "external_directory" => "ask"}

        autonomy == "high" ->
          %{
            "edit" => "allow",
            "bash" => "allow",
            "webfetch" => "allow",
            "external_directory" => "allow"
          }

        autonomy == "medium" ->
          bash =
            Map.merge(
              %{"*" => "allow"},
              Map.new(@irreversible_commands, fn pattern -> {pattern, "ask"} end)
            )

          %{
            "edit" => "allow",
            "bash" => bash,
            "webfetch" => "allow",
            "external_directory" => "ask"
          }

        true ->
          %{
            "edit" => "allow",
            "bash" => "ask",
            "webfetch" => "ask",
            "external_directory" => "ask"
          }
      end

    Jason.encode!(%{
      "$schema" => "https://opencode.ai/config.json",
      "permission" => permission,
      "autoupdate" => false,
      "share" => "disabled"
    })
  end
end
