defmodule OptimalSystemAgent.Harness.Journal do
  @moduledoc """
  A session's journal: one JSONL file of session envelopes under
  `<root>/sessions/<id>.jsonl`, ported from Miosa Desktop's
  `journal/journal.ts`.

  Every event is redacted before it is written and appended synchronously so
  the `{epoch, seq}` cursor order is the file order. A torn last line from a
  crash mid-write is dropped on open; a new epoch lets clients drop stale
  state when a known session lost its file.
  """

  alias OptimalSystemAgent.Harness.{Protocol, Redact}

  defstruct [:file, :session_id, :epoch, :seq]

  @type t :: %__MODULE__{}

  @doc """
  Open (or create) a journal. Returns `{:ok, journal}` or `{:error, reason}`.
  """
  @spec open(Path.t(), String.t(), non_neg_integer()) :: {:ok, t()} | {:error, term()}
  def open(file, session_id, epoch \\ 1) do
    with :ok <- File.mkdir_p(Path.dirname(file)) do
      if File.exists?(file) do
        raw = File.read!(file)
        complete = complete_lines(raw)

        if byte_size(complete) != byte_size(raw) do
          File.write!(file, complete)
          _ = File.chmod(file, 0o600)
        end

        lines = complete |> String.split("\n", trim: true)

        {last_epoch, last_seq} =
          case List.last(lines) do
            nil ->
              {epoch, 0}

            line ->
              case Jason.decode(line) do
                {:ok, %{"cursor" => %{"epoch" => e, "seq" => s}}}
                when is_integer(e) and is_integer(s) ->
                  {e, s}

                _ ->
                  {epoch, 0}
              end
          end

        {:ok, %__MODULE__{file: file, session_id: session_id, epoch: last_epoch, seq: last_seq}}
      else
        {:ok, %__MODULE__{file: file, session_id: session_id, epoch: epoch, seq: 0}}
      end
    end
  end

  defp complete_lines(raw) do
    case :binary.matches(raw, "\n") do
      [] ->
        ""

      matches ->
        {pos, _len} = List.last(matches)
        binary_part(raw, 0, pos + 1)
    end
  end

  @doc "Current cursor of the journal."
  @spec cursor(t()) :: Protocol.Cursor.t()
  def cursor(%__MODULE__{epoch: e, seq: s}), do: %Protocol.Cursor{epoch: e, seq: s}

  @doc """
  Redact and append one event. Returns `{envelope, journal_with_advanced_cursor}`
  or raises `ArgumentError` for an invalid event (mirroring the runner's
  refuse-to-journal guard).
  """
  @spec append(t(), map(), integer() | nil) :: {map(), t()}
  def append(%__MODULE__{} = journal, event, ts \\ nil) do
    ts = ts || System.system_time(:millisecond)
    next_cursor = %Protocol.Cursor{epoch: journal.epoch, seq: journal.seq + 1}
    envelope = Protocol.envelope(journal.session_id, next_cursor, event, ts)
    redacted = Redact.redact(envelope)

    unless Protocol.valid_envelope?(redacted) do
      raise ArgumentError, "Refusing to journal an invalid event: #{inspect(event)}"
    end

    line = Jason.encode!(redacted) <> "\n"
    File.mkdir_p!(Path.dirname(journal.file))

    case File.open(journal.file, [:append, :binary], fn io ->
           IO.binwrite(io, line)
         end) do
      {:ok, _} -> :ok
      {:error, reason} -> raise "could not append journal #{journal.file}: #{inspect(reason)}"
    end

    _ = File.chmod(journal.file, 0o600)
    {redacted, %{journal | seq: journal.seq + 1}}
  end

  @doc """
  Envelopes after `since`. A cursor from another epoch (or none) reads from the
  start, and the client is expected to drop what it holds.
  """
  @spec read(t(), Protocol.Cursor.t() | map() | nil) :: [map()]
  def read(%__MODULE__{} = journal, since \\ nil) do
    if File.exists?(journal.file) do
      after_seq =
        case since do
          %Protocol.Cursor{epoch: e, seq: s} when e == journal.epoch -> s
          %{"epoch" => e, "seq" => s} when e == journal.epoch -> s
          _ -> 0
        end

      journal.file
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn line ->
        case Jason.decode(line) do
          {:ok, %{"cursor" => %{"seq" => seq}} = envelope} when seq > after_seq -> [envelope]
          _ -> []
        end
      end)
    else
      []
    end
  end

  @doc "Journal file path for a session under `root`."
  def path(root, session_id), do: Path.join([root, "sessions", "#{session_id}.jsonl"])
end
