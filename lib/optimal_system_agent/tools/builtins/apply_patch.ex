defmodule OptimalSystemAgent.Tools.Builtins.ApplyPatch do
  @moduledoc """
  `apply_patch` — freeform Codex-style patch tool.

  Accepts the Codex apply_patch envelope (`*** Begin Patch` / `*** Update
  File:` / `@@ context` / `+`/`-`/space lines / `*** End Patch`) instead of
  JSON-escaped unified diffs. Supports add, delete, update, move and
  `*** End of File`, fuzzy context matching (trailing whitespace, indentation,
  Unicode punctuation), atomic multi-file application with rollback, and
  streaming diff-preview events.

  See `OptimalSystemAgent.Tools.Builtins.ApplyPatch.Parser` for the grammar
  and fuzzy matcher, and `...ApplyPatch.Handler` for file IO / policy.
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Tools.Builtins.ApplyPatch.{Handler, Parser}
  alias OptimalSystemAgent.Tools.UseContext

  @impl true
  def name, do: "apply_patch"

  @impl true
  def aliases, do: ["patch", "apply_diff"]

  @impl true
  def search_hint,
    do:
      "apply a Codex-style multi-file patch envelope (add/delete/update/move) with fuzzy context"

  @impl true
  def description do
    "Apply a freeform patch to one or more files. Envelope: `*** Begin Patch`, then `*** Add File: path` (+ lines), `*** Delete File: path`, or `*** Update File: path` (optional `*** Move to: new_path`) with `@@` context anchors and `+`/`-`/space lines, ending with `*** End Patch`. Context matches fuzzily across whitespace and Unicode punctuation; all files are applied atomically."
  end

  @impl true
  def prompt(_opts) do
    """
    ## apply_patch (freeform, multi-file, atomic)

    Use this instead of line-numbered diffs. The `patch` argument is raw text:

        *** Begin Patch
        *** Add File: lib/new.ex
        +defmodule New do
        +end
        *** Update File: lib/foo.ex
        @@ def hello do
         def hello do
        -  :old
        +  :new
         end
        *** Delete File: tmp/old.txt
        *** End Patch

    - `*** Update File:` chunks use `@@` (optionally `@@ anchor text`) to locate
      context, then context lines prefixed with one space, `-` removals, `+`
      additions. `*** End of File` anchors a chunk at the end of the file.
    - `*** Move to: path` after `*** Update File:` moves the updated file.
    - Context matching is fuzzy: exact first, then trailing-whitespace,
      indentation (added lines are re-indented to match the file), and Unicode
      punctuation/smart-quote/NBSP normalization.
    - Every path is checked against the workspace write policy; a failure in any
      hunk or write rolls the whole patch back (nothing is left half-applied).
    - Streaming diff preview events are emitted while the patch is parsed and
      applied.
    """
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "patch" => %{
          "type" => "string",
          "description" =>
            "Raw apply_patch envelope starting with `*** Begin Patch` and ending with `*** End Patch`."
        },
        "input" => %{
          "type" => "string",
          "description" => "Alias for `patch` (freeform tool input)."
        }
      }
    }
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
  def destructive?(_input, _ctx), do: true

  @impl true
  def open_world?(_input, _ctx), do: false

  @impl true
  def safety, do: :write_safe

  @impl true
  def max_result_size_chars, do: 30_000

  @impl true
  def validate_input(input, _ctx) when is_map(input) do
    case input["patch"] || input["input"] do
      patch when is_binary(patch) ->
        if String.trim(patch) == "" do
          {:error, "patch cannot be empty", -32_602}
        else
          {:ok, Map.put(input, "patch", patch)}
        end

      _ ->
        {:error, "Missing required parameter: patch", -32_602}
    end
  end

  def validate_input(_, _ctx), do: {:error, "Input must be a map", -32_602}

  @impl true
  def check_permissions(%{"patch" => patch} = input, ctx) when is_binary(patch) do
    case Parser.parse(patch) do
      {:ok, hunks} ->
        case Handler.check_hunks_paths(hunks, ctx) do
          :ok -> {:allow, input}
          {:deny, msg} -> {:deny, msg}
        end

      # Parse errors are reported by execute as a tool error, not a permission denial.
      {:error, _} ->
        {:allow, input}
    end
  end

  def check_permissions(input, _ctx), do: {:allow, input}

  @impl true
  def execute(input, %UseContext{} = ctx) do
    patch = input["patch"] || input["input"]
    Handler.execute(patch, ctx)
  end

  @impl true
  def execute(input), do: execute(input, UseContext.empty())

  @impl true
  def to_classifier_input(%{"patch" => patch}), do: %{patch: String.slice(patch, 0, 500)}
  def to_classifier_input(%{"input" => patch}), do: %{patch: String.slice(patch, 0, 500)}
  def to_classifier_input(_), do: ""
end
