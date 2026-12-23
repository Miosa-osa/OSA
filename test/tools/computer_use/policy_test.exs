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
end
