defmodule OptimalSystemAgent.Providers.ImageBudgetTextOnlyTest do
  @moduledoc """
  A request with no inline images has nothing for ImageBudget to evict. The
  budget must return it untouched without serializing the whole body to measure
  a size it will never act on.
  """
  use ExUnit.Case, async: true

  alias OptimalSystemAgent.Providers.ImageBudget

  test "a text-only body is returned unchanged and not measured" do
    body = %{
      "model" => "test-model",
      "messages" => [
        %{"role" => "system", "content" => "you are a test"},
        %{"role" => "user", "content" => "hello"}
      ],
      "tools" => [%{"type" => "function", "function" => %{"name" => "noop"}}]
    }

    {out_body, outcome} = ImageBudget.run(body, cap_bytes: 10)

    assert out_body == body
    assert outcome.evicted == 0
    assert outcome.images_remaining == 0
    assert outcome.body_bytes_before == 0
    assert outcome.body_bytes_after == 0
  end

  test "apply/2 leaves a text-only body byte-for-byte equal" do
    body = %{"messages" => [%{"role" => "user", "content" => "no images here"}]}
    assert ImageBudget.apply(body, cap_bytes: 1) == body
  end
end
