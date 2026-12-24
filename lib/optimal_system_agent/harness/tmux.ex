defmodule OptimalSystemAgent.Harness.Tmux do
  @moduledoc """
  tmux terminal helpers, ported from Miosa Desktop's `terminals/tmux.ts`.

  Sessions are `osa-<slug>` on a dedicated socket (`-L` in tests so the
  person's own server is never touched). Every call passes an argument list
  directly to the tmux binary (no shell) except `pipe-pane`, whose only
  variable part is a shell-quoted log path. The environment for tmux strips
  `TMUX`/`TMUX_PANE` and ensures a UTF-8 locale.
  """

  defstruct bin: "tmux", socket: nil, config: nil

  @default_utf8_locale "en_US.UTF-8"
  @capture_scrollback 500

  @type t :: %__MODULE__{}

  def new(opts \\ []) do
    %__MODULE__{
      bin: Keyword.get(opts, :bin, "tmux"),
      socket: Keyword.get(opts, :socket),
      config: Keyword.get(opts, :config)
    }
  end

  @doc "A Tmux when the binary runs, otherwise nil (callers fall back to plain shells)."
  def detect(opts \\ []) do
    tmux = new(opts)

    case System.cmd(tmux.bin, ["-V"], stderr_to_stdout: true) do
      {_, 0} -> tmux
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc "Single-quote a value for `/bin/sh`."
  def shell_quote(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\\''") <> "'"
  end

  @doc "Environment for tmux: without TMUX/TMUX_PANE, with a UTF-8 locale."
  def tmux_env(env \\ System.get_env()) do
    env
    |> Map.drop(["TMUX", "TMUX_PANE"])
    |> ensure_utf8_locale()
  end

  defp ensure_utf8_locale(env) do
    locale = Map.get(env, "LANG", "")

    if locale in ["", "C", "POSIX"] or not Regex.match?(~r/utf-?8/iu, locale) do
      env
      |> Map.put("LANG", @default_utf8_locale)
      |> Map.put("LC_CTYPE", @default_utf8_locale)
    else
      env
    end
  end

  @doc "Argument list for a tmux command against this server."
  def args(%__MODULE__{} = tmux, command) when is_list(command) do
    prefix =
      ["-u"] ++
        if(tmux.socket, do: ["-L", tmux.socket], else: []) ++
        if(tmux.config, do: ["-f", tmux.config], else: [])

    prefix ++ command
  end

  @doc "Run a tmux command; returns `{:ok, stdout}` or `{:error, {output, code}}`."
  def run(%__MODULE__{} = tmux, command) do
    env = tmux_env() |> Map.to_list()

    case System.cmd(tmux.bin, args(tmux, command), env: env, stderr_to_stdout: true) do
      {out, 0} -> {:ok, out}
      {out, code} -> {:error, {out, code}}
    end
  end

  def has_session?(%__MODULE__{} = tmux, name) do
    match?({:ok, _}, run(tmux, ["has-session", "-t", exact(name)]))
  end

  @doc "Create a detached session. Options: `:cwd`, `:command`, `:width`, `:height`."
  def new_session(%__MODULE__{} = tmux, name, opts \\ []) do
    width = Keyword.get(opts, :width, 200)
    height = Keyword.get(opts, :height, 50)

    command =
      ["new-session", "-d", "-s", name, "-x", to_string(width), "-y", to_string(height)] ++
        if(Keyword.get(opts, :cwd), do: ["-c", Keyword.get(opts, :cwd)], else: []) ++
        if(Keyword.get(opts, :command), do: [Keyword.get(opts, :command)], else: [])

    with {:ok, out} <- run(tmux, command) do
      _ = configure_session(tmux, name)
      {:ok, out}
    end
  end

  @doc "Disable status bar and apply MIOSA session hygiene options."
  def configure_session(%__MODULE__{} = tmux, name) do
    target = target(name)
    _ = run(tmux, ["set-option", "-t", target, "status", "off"])

    run(tmux, [
      "set-option",
      "-w",
      "-t",
      target,
      "remain-on-exit",
      "off",
      ";",
      "set-option",
      "-w",
      "-t",
      target,
      "window-size",
      "latest",
      ";",
      "set-option",
      "-t",
      target,
      "set-titles",
      "off"
    ])
  end

  @doc "Send keys to a session; `literal: true` sends text without tmux key-name parsing."
  def send_keys(%__MODULE__{} = tmux, name, keys, opts \\ []) do
    literal = if Keyword.get(opts, :literal, false), do: ["-l"], else: []
    run(tmux, ["send-keys", "-t", target(name)] ++ literal ++ [keys])
  end

  @doc "Capture the visible pane text (plus optional scrollback lines)."
  def capture_pane(%__MODULE__{} = tmux, name, opts \\ []) do
    scrollback = Keyword.get(opts, :scrollback, 0)
    extra = if scrollback > 0, do: ["-S", "-#{min(scrollback, @capture_scrollback)}"], else: []

    case run(tmux, ["capture-pane", "-p", "-t", target(name)] ++ extra) do
      {:ok, out} -> {:ok, String.trim_trailing(out)}
      err -> err
    end
  end

  @doc "Pipe pane output to an append-only log file."
  def pipe_pane(%__MODULE__{} = tmux, name, log_path) do
    run(tmux, ["pipe-pane", "-t", target(name), "cat >> " <> shell_quote(log_path)])
  end

  def kill_session(%__MODULE__{} = tmux, name) do
    run(tmux, ["kill-session", "-t", exact(name)])
  end

  def list_sessions(%__MODULE__{} = tmux) do
    case run(tmux, ["list-sessions", "-F", "\#{session_name}"]) do
      {:ok, out} -> {:ok, out |> String.split("\n", trim: true)}
      err -> err
    end
  end

  def kill_server(%__MODULE__{} = tmux), do: run(tmux, ["kill-server"])

  defp exact(name), do: "=" <> name
  defp target(name), do: name <> ":"
end
