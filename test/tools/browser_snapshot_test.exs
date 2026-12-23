defmodule OptimalSystemAgent.Tools.Builtins.BrowserSnapshotTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Tools.Builtins.Browser
  alias OptimalSystemAgent.Tools.Builtins.Browser.Snapshot

  @html """
  <!doctype html>
  <html>
    <head>
      <title>  Example  App </title>
      <style>.hidden { display: none; }</style>
      <script>var x = "<button>Not real</button>";</script>
    </head>
    <body>
      <h1>Welcome</h1>
      <nav>
        <a href="/home">Home</a>
        <a href="/docs" aria-label="Documentation">Docs</a>
      </nav>
      <form>
        <label for="email">Email</label>
        <input id="email" name="email" type="email" placeholder="you@example.com" value="a@b.co">
        <input name="password" type="password" value="hunter2">
        <input type="checkbox" name="remember" checked>
        <button type="submit">Sign in</button>
        <select name="country">
          <option>US</option><option>UK</option><option>CA</option>
          <option>DE</option><option>FR</option><option>JP</option>
        </select>
        <textarea name="bio">Hello there</textarea>
      </form>
      <div role="button" aria-label="Close dialog" tabindex="0">x</div>
      <button disabled>Disabled action</button>
    </body>
  </html>
  """

  describe "Snapshot.parse/2" do
    test "extracts title, headings, and interactive elements with sequential refs" do
      snapshot = Snapshot.parse(@html, url: "https://example.test/login")

      assert snapshot.title == "Example App"
      assert snapshot.url == "https://example.test/login"

      roles = Enum.map(snapshot.elements, & &1.role)
      assert "link" in roles
      assert "textbox" in roles
      assert "checkbox" in roles
      assert "button" in roles
      assert "combobox" in roles

      assert Enum.map(snapshot.elements, & &1.ref) ==
               Enum.map(0..(length(snapshot.elements) - 1), &"e#{&1}")

      # Script contents are skipped, not parsed as a real button.
      refute Enum.any?(snapshot.elements, &(&1.name == "Not real"))

      headings = Enum.filter(snapshot.items, &(&1.type == :heading))
      assert Enum.map(headings, & &1.text) == ["Welcome"]
    end

    test "never exposes password field values" do
      snapshot = Snapshot.parse(@html)
      password = Enum.find(snapshot.elements, &(&1.attrs["name"] == "password"))

      assert password.role == "textbox"
      assert password.value == nil
    end

    test "captures value, checked state, disabled state, and select options" do
      snapshot = Snapshot.parse(@html)

      email = Enum.find(snapshot.elements, &(&1.attrs["name"] == "email"))
      assert email.value == "a@b.co"
      assert email.name == "you@example.com"

      checkbox = Enum.find(snapshot.elements, &(&1.role == "checkbox"))
      assert "checked" in checkbox.states

      submit = Enum.find(snapshot.elements, &(&1.name == "Sign in"))
      assert submit.role == "button"

      select = Enum.find(snapshot.elements, &(&1.role == "combobox"))
      assert select.options == ["US", "UK", "CA", "DE", "FR", "JP"]

      disabled = Enum.find(snapshot.elements, &(&1.name == "Disabled action"))
      assert "disabled" in disabled.states
    end

    test "honours depth limit" do
      html = """
      <div><button id="shallow">Top</button>
        <div><div><button id="deep">Deep</button></div></div>
      </div>
      """

      shallow = Snapshot.parse(html, depth: 2)
      deep = Snapshot.parse(html, depth: 10)

      assert Enum.any?(shallow.elements, &(&1.name == "Top"))
      refute Enum.any?(shallow.elements, &(&1.name == "Deep"))
      assert Enum.any?(deep.elements, &(&1.name == "Deep"))
    end
  end

  describe "Snapshot.format/2" do
    test "formats browser-use style lines" do
      snapshot = Snapshot.parse(@html, url: "https://example.test/login")
      text = Snapshot.format(snapshot)

      assert text =~ "[state] Example App | https://example.test/login"
      assert text =~ "## Welcome"
      assert text =~ ~r/\[e\d+\] link "Home"/
      assert text =~ ~r/\[e\d+\] button "Sign in"/
      assert text =~ ~r/\[e\d+\] textbox "you@example\.com" = a@b\.co/

      assert text =~
               ~r/\[e\d+\] combobox "country" options: US \| UK \| CA \| DE \| FR \| … 1 more/

      assert text =~ ~r/\[e\d+\] button "Disabled action" disabled/
    end

    test "marks new refs when previous_refs are supplied" do
      snapshot = Snapshot.parse(@html)
      previous = MapSet.new(["e0", "e1"])

      text = Snapshot.format(snapshot, previous_refs: previous)
      assert text =~ "[e0]"
      assert text =~ "*[e2]"
    end

    test "boxes option includes geometry only when requested and present" do
      html = ~s(<button data-box="10,20,30,40">Go</button>)
      snapshot = Snapshot.parse(html)

      refute Snapshot.format(snapshot, boxes: false) =~ "box="
      assert Snapshot.format(snapshot, boxes: true) =~ "box=10,20,30,40"
    end

    test "max_chars keeps the top 80% and the last 20% of lines" do
      buttons = Enum.map_join(1..80, "\n", &~s(<button>Button #{&1}</button>))
      snapshot = Snapshot.parse("<body>#{buttons}</body>")
      text = Snapshot.format(snapshot, max_chars: 300)

      assert byte_size(text) < 600
      assert text =~ ~s(Button 1")
      assert text =~ ~s(Button 80")
      assert text =~ "lines omitted"
    end
  end

  describe "Snapshot.find/3" do
    test "ranks exact name matches first and formats results" do
      snapshot = Snapshot.parse(@html)
      matches = Snapshot.find(snapshot, "sign in")

      assert [{score, el} | _] = matches
      assert el.name == "Sign in"
      assert score > 0.7

      text = Snapshot.format_find(snapshot, "Home")
      assert text =~ ~s(Matches for "Home")
      assert text =~ ~r/\[e\d+\] link "Home"/
    end

    test "role filter narrows results" do
      snapshot = Snapshot.parse(@html)

      assert Enum.all?(Snapshot.find(snapshot, "e", role: "button"), fn {_score, el} ->
               el.role == "button"
             end)
    end

    test "returns a clear no-match message" do
      snapshot = Snapshot.parse(@html)

      assert Snapshot.format_find(snapshot, "nonexistent widget") ==
               ~s(No elements match "nonexistent widget".)
    end
  end

  describe "browser tool fallback (no real browser)" do
    setup do
      prev_fetch = Application.get_env(:optimal_system_agent, :browser_fetch)
      prev_pw = :persistent_term.get({Browser, :playwright_available}, :unchecked)
      :persistent_term.put({Browser, :playwright_available}, false)
      Browser.clear_snapshot_cache()

      Application.put_env(:optimal_system_agent, :browser_fetch, fn url, _opts ->
        {:ok, %Req.Response{status: 200, body: "<title>#{url}</title>#{@html}"}}
      end)

      on_exit(fn ->
        if prev_fetch == nil do
          Application.delete_env(:optimal_system_agent, :browser_fetch)
        else
          Application.put_env(:optimal_system_agent, :browser_fetch, prev_fetch)
        end

        :persistent_term.put({Browser, :playwright_available}, prev_pw)
        Browser.clear_snapshot_cache()
      end)

      :ok
    end

    test "navigate returns a compact snapshot with refs" do
      assert {:ok, text} = Browser.execute(%{"action" => "navigate", "url" => "https://x.test/a"})
      assert text =~ "[state] https://x.test/a | https://x.test/a"
      assert text =~ ~r/\[e\d+\] button "Sign in"/
    end

    test "snapshot accepts depth and max_chars and find searches the cached snapshot" do
      assert {:ok, _} = Browser.execute(%{"action" => "navigate", "url" => "https://x.test/b"})

      assert {:ok, snap} =
               Browser.execute(%{
                 "action" => "snapshot",
                 "depth" => 20,
                 "max_chars" => 500
               })

      assert snap =~ "[state]"
      assert byte_size(snap) < 1200

      assert {:ok, found} =
               Browser.execute(%{"action" => "find", "query" => "Sign in"})

      assert found =~ "Matches for \"Sign in\""
      assert found =~ "Sign in"
    end

    test "find requires a non-empty query" do
      assert {:error, msg} = Browser.execute(%{"action" => "find", "query" => "  "})
      assert msg =~ "query"
    end

    test "existing get_text action still works" do
      assert {:ok, text} = Browser.execute(%{"action" => "get_text", "url" => "https://x.test/c"})
      assert text =~ "Welcome"
      refute text =~ "<h1>"
    end

    test "screenshot remains opt-in and reports Playwright requirement in fallback" do
      assert {:error, msg} = Browser.execute(%{"action" => "screenshot"})
      assert msg =~ "requires Playwright"
    end

    test "unknown action lists valid actions including snapshot and find" do
      assert {:error, msg} = Browser.execute(%{"action" => "explode"})
      assert msg =~ "snapshot"
      assert msg =~ "find"
    end
  end
end
