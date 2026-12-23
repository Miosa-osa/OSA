defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.PolicyTest do
  use ExUnit.Case, async: true

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Policy

  describe "hard human-control floor" do
    test "typing an API key or token is denied" do
      assert {:deny, _} = Policy.review("type", %{"text" => "sk-abcdefghijklmnopqrstuvwx"})

      assert {:deny, _} =
               Policy.review("type", %{"text" => "ghp_abcdefghijklmnopqrstuvwxyz0123456789"})

      assert {:deny, _} = Policy.review("type", %{"text" => "-----BEGIN RSA PRIVATE KEY-----"})
    end

    test "typing ordinary text is allowed" do
      assert :allow = Policy.review("type", %{"text" => "hello world"})
    end

    test "acting on a password or verification-code control is denied" do
      assert {:deny, _} =
               Policy.review("click", %{}, target_name: "Password", target_role: "textfield")

      assert {:deny, _} = Policy.review("click", %{}, target_name: "6-digit verification code")
      assert {:deny, _} = Policy.review("type", %{"text" => "x"}, target_role: "securetextfield")
    end
  end

  describe "consequential actions" do
    test "payment / delete / send labels ask for confirmation" do
      assert {:ask, _} = Policy.review("click", %{}, target_name: "Pay now")
      assert {:ask, _} = Policy.review("click", %{}, target_name: "Delete account")
      assert {:ask, _} = Policy.review("click", %{}, target_name: "Send")
    end

    test "confirmed: true lets a consequential action proceed" do
      assert :allow =
               Policy.review("click", %{"confirmed" => true},
                 target_name: "Pay now",
                 confirmed: true
               )
    end

    test "benign labels are allowed" do
      assert :allow = Policy.review("click", %{}, target_name: "Save")
      assert :allow = Policy.review("click", %{}, target_name: "Cancel")
    end
  end

  describe "checkout-page always-ask rules" do
    test "detects checkout pages but ignores benign payment history titles" do
      assert Policy.is_checkout_page_context?(%{window_title: "Checkout — Shop"})
      assert Policy.is_checkout_page_context?(%{window_title: "Your Cart"})
      assert Policy.is_checkout_page_context?(%{url: "https://shop.example/checkout"})
      refute Policy.is_checkout_page_context?(%{window_title: "Payment history"})
      refute Policy.is_checkout_page_context?(%{window_title: "Order history"})
      refute Policy.is_checkout_page_context?(%{window_title: "Inbox"})
    end

    test "unnamed button and Confirm/Continue/Submit/Start free trial/Reserve/Book ask" do
      ctx = [window_title: "Checkout"]

      assert {:ask, msg} = Policy.review("click", %{}, ctx)
      assert msg =~ "Continue with payment?"

      for label <- ["Confirm", "Continue", "Submit", "Start free trial", "Reserve", "Book"] do
        assert {:ask, _} = Policy.review("click", %{}, [target_name: label] ++ ctx),
               "expected #{label} to ask"
      end

      assert :allow = Policy.review("click", %{}, [target_name: "Save"] ++ ctx)
    end

    test "Return/Enter/Cmd+Return/Space hotkeys ask; Escape does not" do
      ctx = [window_title: "Checkout"]

      for combo <- ["return", "enter", "cmd+return", "Cmd+Enter", "ctrl+return", "space"] do
        assert {:ask, _} = Policy.review("key", %{"text" => combo}, ctx),
               "expected #{combo} to ask"
      end

      assert :allow = Policy.review("key", %{"text" => "escape"}, ctx)
    end

    test "typing text containing a newline asks on a checkout page" do
      ctx = [window_title: "Checkout"]

      assert {:ask, _} = Policy.review("type", %{"text" => "123 Main St\nCity"}, ctx)
      assert :allow = Policy.review("type", %{"text" => "123 Main St"}, ctx)
    end

    test "confirmed: true lets a checkout action proceed" do
      assert :allow =
               Policy.review("click", %{"confirmed" => true},
                 target_name: "Continue",
                 window_title: "Checkout",
                 confirmed: true
               )
    end
  end

  describe "OS permission dialogs and lock screen" do
    test "OS permission dialogs are a hard human-control floor" do
      assert {:deny, msg} =
               Policy.review("click", %{},
                 target_name: "Allow",
                 window_title: "Terminal would like to access the microphone"
               )

      assert msg =~ "OS permission"

      assert {:deny, _} =
               Policy.review("click", %{}, target_name: "Allow", app: "SecurityAgent")

      assert {:deny, _} = Policy.review("click", %{}, target_name: "Touch ID")

      # confirmed cannot override the hard floor
      assert {:deny, _} =
               Policy.review("click", %{"confirmed" => true},
                 target_name: "Allow",
                 window_title: "X would like to control this computer",
                 confirmed: true
               )
    end

    test "the lock screen blocks every action" do
      assert {:deny, msg} =
               Policy.review("click", %{}, target_name: "Save", window_title: "LoginWindow")

      assert msg =~ "locked"

      assert {:deny, _} =
               Policy.review("type", %{"text" => "hello"}, window_title: "Lock Screen")

      assert {:deny, _} = Policy.review("click", %{}, app: "loginwindow")
    end

    test "confirmation cards expire after 30 seconds" do
      assert Policy.confirmation_timeout_ms() == 30_000
    end
  end
end
