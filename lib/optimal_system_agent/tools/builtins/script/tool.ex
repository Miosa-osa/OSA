defmodule OptimalSystemAgent.Tools.Builtins.Script.Tool do
  @moduledoc """
  `script` — programmatic tool calling / script mode.

  Runs a sandboxed JavaScript body that can call any OSA tool through a
  bridge and returns only the final printed/returned output to the model.
  Modeled on Codex code mode and Factory Script mode.
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Tools.Builtins.Script.{Prompt, Runner}
  alias OptimalSystemAgent.Tools.UseContext

  @impl true
  def name, do: "script"

  @impl true
  def aliases, do: ["code_mode", "programmatic_tool_call", "tool_script"]

  @impl true
  def search_hint,
    do:
      "run a sandboxed JavaScript script that calls many OSA tools and returns only the final output"

  @impl true
  def description do
    "Run a sandboxed JavaScript script that calls OSA tools via `await tools.<name>(args)` and returns only its printed/returned output. Use it to batch many tool calls into one model request."
  end

  @impl true
  def prompt(opts), do: Prompt.render(opts)

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "code" => %{
          "type" => "string",
          "description" =>
            "Body of an async JavaScript function. Use `await tools.<name>(args)`, `tools.call(name, args)`, `tools.list()`, `tools.search(q)`, `print(...)` and `return value`."
        },
        "timeout_ms" => %{
          "type" => "integer",
          "description" =>
            "Wall-clock timeout in milliseconds (default 15000, min 250, max 60000)."
        },
        "max_output_chars" => %{
          "type" => "integer",
          "description" => "Maximum characters returned to the model (default 12000, max 50000)."
        }
      },
      "required" => ["code"]
    }
  end

  @impl true
  # Off unless the operator opts in (`OSA_EXPERIMENTAL_TOOLS=1`). Tools
  # called from inside a script do not each pass the approval gate yet.
  def available? do
    Application.get_env(:optimal_system_agent, :experimental_tools_enabled, false) === true and
      is_binary(System.find_executable("node"))
  end

  @impl true
  def should_defer?, do: false

  @impl true
  def always_load?, do: false

  @impl true
  def concurrency_safe?(_input, _ctx), do: false

  @impl true
  def read_only?(_input, _ctx), do: false

  @impl true
  def destructive?(_input, _ctx), do: false

  @impl true
  def open_world?(_input, _ctx), do: true

  @impl true
  def safety, do: :write_safe

  @impl true
  def max_result_size_chars, do: 50_000

  @impl true
  def validate_input(%{"code" => code} = input, _ctx)
      when is_binary(code) and byte_size(code) > 0,
      do: {:ok, input}

  def validate_input(%{"code" => ""}, _ctx),
    do: {:error, "code cannot be empty", -32_602}

  def validate_input(%{"code" => _}, _ctx),
    do: {:error, "code must be a string", -32_602}

  def validate_input(_, _ctx),
    do: {:error, "Missing required parameter: code", -32_602}

  @impl true
  def check_permissions(input, _ctx), do: {:allow, input}

  @impl true
  def execute(input, %UseContext{} = ctx) do
    opts =
      [
        session_id: ctx.session_id,
        cwd: working_dir(ctx),
        timeout_ms: Map.get(input, "timeout_ms"),
        max_output_chars: Map.get(input, "max_output_chars")
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    case Runner.run(input["code"], opts) do
      {:ok, result} ->
        text =
          if result.output == "" do
            "(no output; #{result.tool_calls} tool call(s))"
          else
            result.output
          end

        {:ok, text,
         %{
           tool_calls: result.tool_calls,
           duration_ms: result.duration_ms,
           truncated: result.truncated?,
           raw_output_chars: result.raw_output_chars
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def execute(input), do: execute(input, UseContext.empty())

  @impl true
  def to_classifier_input(%{"code" => code}), do: %{code: String.slice(code, 0, 500)}
  def to_classifier_input(_), do: ""

  defp working_dir(ctx) do
    case Map.get(ctx.extras || %{}, :working_dir) do
      dir when is_binary(dir) and dir != "" ->
        dir

      _ ->
        case OptimalSystemAgent.Workspace.Cwd.get() do
          dir when is_binary(dir) and dir != "" -> dir
          _ -> File.cwd!()
        end
    end
  rescue
    _ -> File.cwd!()
  end
end
