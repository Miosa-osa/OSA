defmodule OptimalSystemAgent.Agent.TokenEstimateCacheTest do
  @moduledoc """
  SP-4: token estimation must be O(new messages) per iteration, not a regex
  pass over the whole transcript.

  History is append-only, so every message except the newest was already
  measured on the previous iteration. These tests pin both halves of the
  contract: the cached number is IDENTICAL to the uncached heuristic, and a
  repeat estimate over unchanged messages is served from cache (hits grow,
  misses do not).
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Compactor
  alias OptimalSystemAgent.Utils.Tokens

  setup do
    Tokens.clear_cache()
    prev = Application.get_env(:optimal_system_agent, :token_estimator)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:optimal_system_agent, :token_estimator)
        v -> Application.put_env(:optimal_system_agent, :token_estimator, v)
      end

      Tokens.clear_cache()
    end)

    :ok
  end

  defp messages(n) do
    Enum.flat_map(1..n, fn i ->
      [
        %{role: "user", content: "turn #{i}: please inspect module #{i} and report issues"},
        %{role: "assistant", content: "checking module #{i} now — found two small problems."}
      ]
    end)
  end

  test "cached estimate is identical to the pure heuristic" do
    msgs = messages(25)

    expected =
      Enum.reduce(msgs, 0, fn msg, acc ->
        content = Map.get(msg, :content)
        acc + Tokens.estimate(content) + 4
      end)

    assert Compactor.estimate_tokens(msgs) == expected
  end

  test "a repeated estimate over unchanged history is served from cache" do
    msgs = messages(40)

    first = Compactor.estimate_tokens(msgs)
    stats_after_first = Tokens.cache_stats()
    assert stats_after_first.misses > 0

    second = Compactor.estimate_tokens(msgs)
    stats_after_second = Tokens.cache_stats()

    assert second == first
    assert stats_after_second.hits - stats_after_first.hits >= length(msgs)
    assert stats_after_second.misses == stats_after_first.misses
  end

  test "appending new messages only computes the new ones" do
    base = messages(40)
    _ = Compactor.estimate_tokens(base)

    before = Tokens.cache_stats()
    extended = base ++ messages(1)
    _ = Compactor.estimate_tokens(extended)
    after_append = Tokens.cache_stats()

    # 40 old messages (80 entries) are all hits; only the 2 new messages miss.
    assert after_append.hits - before.hits >= length(base)
    assert after_append.misses - before.misses <= 4
  end

  test "editing a message invalidates its cache entry and changes the estimate" do
    msgs = messages(5)
    first = Compactor.estimate_tokens(msgs)

    edited =
      List.update_at(msgs, -1, fn msg ->
        %{msg | content: String.duplicate("much longer replacement content ", 200)}
      end)

    second = Compactor.estimate_tokens(edited)
    assert second > first
  end

  test "string estimates are cached too and stay identical" do
    text = String.duplicate("hello world, this is a sentence. ", 500)

    assert Tokens.estimate_cached(text) == Tokens.estimate(text)
    before = Tokens.cache_stats()
    assert Tokens.estimate_cached(text) == Tokens.estimate(text)
    assert Tokens.cache_stats().hits == before.hits + 1
  end

  test "the optional :nif tokenizer backend falls back safely when the NIF is absent" do
    Application.put_env(:optimal_system_agent, :token_estimator, :nif)
    text = "some text to count"

    result = Tokens.estimate_cached(text)
    assert is_integer(result) and result > 0

    # Either the NIF was loaded and answered, or the heuristic did. Both are
    # valid; what is forbidden is a crash or a zero for non-empty input.
    if Code.ensure_loaded?(OptimalSystemAgent.NIF) and
         function_exported?(OptimalSystemAgent.NIF, :count_tokens, 1) do
      assert result == apply(OptimalSystemAgent.NIF, :count_tokens, [text])
    else
      assert result == Tokens.estimate(text)
    end
  end

  test "empty input stays zero and never poisons the cache" do
    assert Tokens.estimate_cached("") == 0
    assert Tokens.estimate_cached(nil) == 0
    assert Compactor.estimate_tokens([]) == 0
  end
end
