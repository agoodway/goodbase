defmodule GoodBaseWeb.CommandPalette.CommandTest do
  use ExUnit.Case, async: true

  alias GoodBaseWeb.CommandPalette.Command

  describe "validate/1" do
    test "accepts a valid navigate command" do
      cmd = %Command{
        id: "orders",
        title: "Orders",
        subtitle: "View recent orders",
        group: "Go to",
        icon: "hero-shopping-bag-mini",
        keywords: ["sales", "purchases"],
        navigate: "/dashboard/accounts/acme/orders"
      }

      assert {:ok, ^cmd} = Command.validate(cmd)
      assert Command.valid?(cmd)
    end

    test "accepts a valid href command with default or explicit method" do
      get_cmd = %Command{id: "switch", title: "Switch", href: "/dashboard/accounts/globex"}
      assert {:ok, %Command{group: "Commands", method: nil}} = Command.validate(get_cmd)

      delete_cmd = %Command{
        id: "sign-out",
        title: "Sign out",
        href: "/users/log-out",
        method: :delete
      }

      assert {:ok, ^delete_cmd} = Command.validate(delete_cmd)
    end

    test "accepts a valid run command" do
      cmd = %Command{
        id: "sync",
        title: "Sync inventory",
        run: fn _ctx -> :ok end
      }

      assert {:ok, ^cmd} = Command.validate(cmd)
    end

    test "rejects non-command values" do
      assert {:error, :not_a_command} = Command.validate(%{id: "x", title: "X", navigate: "/"})
      refute Command.valid?(:bad)
    end

    test "rejects missing or blank id and title" do
      assert {:error, :invalid_id} = Command.validate(%Command{id: "", title: "X", navigate: "/"})

      assert {:error, :invalid_id} =
               Command.validate(%Command{id: "   ", title: "X", navigate: "/"})

      assert {:error, :invalid_id} =
               Command.validate(%Command{id: 123, title: "X", navigate: "/"})

      assert {:error, :invalid_title} =
               Command.validate(%Command{id: "x", title: "", navigate: "/"})

      assert {:error, :invalid_title} =
               Command.validate(%Command{id: "x", title: "   ", navigate: "/"})
    end

    test "rejects zero or multiple targets" do
      assert {:error, :invalid_target} = Command.validate(%Command{id: "x", title: "X"})

      assert {:error, :invalid_target} =
               Command.validate(%Command{id: "x", title: "X", navigate: "/a", href: "/b"})

      assert {:error, :invalid_target} =
               Command.validate(%Command{
                 id: "x",
                 title: "X",
                 navigate: "/a",
                 run: fn _ -> :ok end
               })

      assert {:error, :invalid_target} =
               Command.validate(%Command{
                 id: "x",
                 title: "X",
                 href: "/a",
                 run: fn _ -> :ok end
               })
    end

    test "rejects external or protocol-relative paths" do
      for bad <- [
            "https://evil.example/x",
            "http://evil.example",
            "//evil.example",
            "relative",
            ""
          ] do
        assert {:error, :invalid_navigate} =
                 Command.validate(%Command{id: "x", title: "X", navigate: bad})

        assert {:error, :invalid_href} =
                 Command.validate(%Command{id: "x", title: "X", href: bad})
      end
    end

    test "rejects invalid method or method without href" do
      assert {:error, :invalid_method} =
               Command.validate(%Command{
                 id: "x",
                 title: "X",
                 navigate: "/a",
                 method: :delete
               })

      assert {:error, :invalid_method} =
               Command.validate(%Command{
                 id: "x",
                 title: "X",
                 href: "/a",
                 method: :trace
               })

      assert {:error, :invalid_method} =
               Command.validate(%Command{
                 id: "x",
                 title: "X",
                 href: "/a",
                 method: "delete"
               })
    end

    test "rejects non-arity-1 run functions" do
      assert {:error, :invalid_run} =
               Command.validate(%Command{id: "x", title: "X", run: fn -> :ok end})

      assert {:error, :invalid_run} =
               Command.validate(%Command{id: "x", title: "X", run: fn _, _ -> :ok end})

      assert {:error, :invalid_run} =
               Command.validate(%Command{id: "x", title: "X", run: :not_a_fun})
    end

    test "rejects invalid optional metadata fields" do
      assert {:error, :invalid_group} =
               Command.validate(%Command{id: "x", title: "X", group: "", navigate: "/"})

      assert {:error, :invalid_subtitle} =
               Command.validate(%Command{id: "x", title: "X", subtitle: 42, navigate: "/"})

      assert {:error, :invalid_icon} =
               Command.validate(%Command{id: "x", title: "X", icon: "fa-home", navigate: "/"})

      assert {:error, :invalid_keywords} =
               Command.validate(%Command{id: "x", title: "X", keywords: "foo", navigate: "/"})

      assert {:error, :invalid_keywords} =
               Command.validate(%Command{id: "x", title: "X", keywords: [:atom], navigate: "/"})
    end
  end
end
