defmodule GoodBaseWeb.ServiceAccountsLiveTest do
  # Not async: some tests change which permissions service accounts may get.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Impersonation
  alias GoodBase.Accounts.ServiceAccount
  alias GoodBase.{Authorization, MCP, Oauth, Repo, ServiceAccounts, TestEnv}
  alias GoodBase.ServiceAccounts.{Credential, Credentials}

  @view "service_accounts:view"
  @manage "service_accounts:manage"
  @delegate "service_accounts:delegate"

  setup :register_and_log_in_user

  setup %{user: user} do
    account = account_fixture(%{name: "Acme Corp"})
    owner = user_fixture()
    account_user_fixture(owner, account, :owner)
    membership = account_user_fixture(user, account, nil)

    configure(
      safe_permissions: ["files:view"],
      external_permissions: ["files:upload", "files:delete"]
    )

    %{account: account, membership: membership, owner: account_scope_fixture(owner, account)}
  end

  defp configure(entries) do
    current = Application.get_env(:goodbase, ServiceAccounts, [])
    TestEnv.put_env_on_exit(:goodbase, ServiceAccounts, Keyword.merge(current, entries))
  end

  defp as(ctx, :owner) do
    :ok = assign_role(ctx.membership, Authorization.template_role(ctx.account.id, "owner"))
  end

  defp as(ctx, permissions),
    do: :ok = assign_role(ctx.membership, role_fixture(ctx.account, permissions: permissions))

  # Takes every role away without telling open pages.
  defp strip_roles(membership) do
    import Ecto.Query

    Repo.delete_all(
      from(r in Authorization.AccountUserRole, where: r.account_user_id == ^membership.id)
    )
  end

  defp index(account), do: "/dashboard/accounts/#{account.slug}/service-accounts"
  defp page(account, service, rest \\ ""), do: "#{index(account)}/#{service.id}#{rest}"

  defp open(ctx, path) do
    {:ok, view, _html} = live(ctx.conn, path)
    view
  end

  defp stored(service), do: Repo.get!(ServiceAccount, service.id)

  defp current(ctx, service) do
    {:ok, service} = ServiceAccounts.fetch(ctx.owner, service.id)
    service
  end

  defp keys(ctx, service) do
    {:ok, keys} = Credentials.list_credentials(ctx.owner, service.id)
    keys
  end

  defp secret(view) do
    [value] =
      view
      |> element("#service-account-secret")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("value")

    value
  end

  defp submit_key(view, attrs \\ %{}) do
    attrs =
      Map.merge(%{"name" => "CI", "scopes" => ["", "api:read"], "expires_in" => "30"}, attrs)

    view |> form("#service-account-key-form", %{"credential" => attrs}) |> render_submit()
  end

  defp pick(view, kind) do
    view
    |> form("#service-account-key-form", %{"credential" => %{"kind" => kind}})
    |> render_change()
  end

  defp submit_client(view, attrs \\ %{}) do
    pick(view, "oauth_client")
    submit_key(view, attrs)
  end

  defp turn_off(module) do
    current = Application.get_env(:goodbase, module, [])
    TestEnv.put_env_on_exit(:goodbase, module, Keyword.put(current, :enabled, false))
  end

  defp attribute(view, selector, name) do
    [value] =
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute(name)

    value
  end

  defp run_request(view, target, secret) do
    command = attribute(view, "#service-account-token-request-#{target}-copy", "data-copy-value")
    script = "curl() { printf '%s\\n' \"$@\"; }\n" <> command
    {output, 0} = System.cmd("sh", ["-c", script], env: [{"CLIENT_SECRET", secret}])
    [url | args] = String.split(output, "\n", trim: true)

    {opts, [], []} =
      OptionParser.parse(args,
        strict: [user: :string, data_urlencode: :keep],
        aliases: [u: :user]
      )

    params =
      opts
      |> Keyword.get_values(:data_urlencode)
      |> Map.new(&(&1 |> String.split("=", parts: 2) |> List.to_tuple()))

    "/" <> _ = path = String.replace_prefix(url, Oauth.issuer(), "")

    build_conn()
    |> put_req_header("authorization", "Basic " <> Base.encode64(opts[:user]))
    |> post(path, params)
    |> json_response(200)
  end

  defp submit_lifecycle(view, reason) do
    view
    |> form("#service-account-lifecycle-form", %{"lifecycle" => %{"reason" => reason}})
    |> render_submit()
  end

  # Waits until the page has handled the messages sent to it so far.
  defp settle(view) do
    _ = :sys.get_state(view.pid)
    render(view)
  end

  describe "the list" do
    test "shows this account's service accounts and links to each", ctx do
      as(ctx, [@view])
      mine = service_account_fixture(ctx.account, name: "Deploys", permissions: ["files:view"])
      other = service_account_fixture(account_fixture(), name: "Elsewhere")

      view = open(ctx, index(ctx.account))

      assert has_element?(view, "#services-#{mine.id}", "Deploys")
      assert has_element?(view, "#services-#{mine.id}", "Active")
      refute has_element?(view, "#services-#{other.id}")

      view |> element("#open-service-account-#{mine.id}") |> render_click()
      assert_patch(view, page(ctx.account, mine))
      assert has_element?(view, "#service-account-name", "Deploys")
    end

    test "loads further pages", ctx do
      as(ctx, [@view])
      services = for _ <- 1..51, do: service_account_fixture(ctx.account)
      last = services |> Enum.map(& &1.id) |> Enum.max()

      view = open(ctx, index(ctx.account))
      refute has_element?(view, "#services-#{last}")

      view |> element("#service-accounts-more") |> render_click()

      for service <- services, do: assert(has_element?(view, "#services-#{service.id}"))
      refute has_element?(view, "#service-accounts-more")
    end

    test "keeps every loaded row when the account changes", ctx do
      as(ctx, [@view])
      services = for _ <- 1..130, do: service_account_fixture(ctx.account)
      view = open(ctx, index(ctx.account))
      for _ <- 1..2, do: view |> element("#service-accounts-more") |> render_click()

      Authorization.broadcast_permissions_changed(ctx.account.id)
      settle(view)

      for service <- services, do: assert(has_element?(view, "#services-#{service.id}"))
      refute has_element?(view, "#service-accounts-more")
    end

    test "offers the first one to a manager only", ctx do
      as(ctx, [@view])
      view = open(ctx, index(ctx.account))
      assert has_element?(view, "#service-accounts-empty")
      refute has_element?(view, "#new-service-account")

      as(ctx, [@manage])
      Authorization.broadcast_permissions_changed(ctx.account.id)
      settle(view)
      assert has_element?(view, "#new-service-account")
    end
  end

  describe "creating" do
    test "makes an account without permissions and opens its page", ctx do
      as(ctx, [@view, @manage])
      view = open(ctx, index(ctx.account))
      view |> element("#new-service-account") |> render_click()
      assert_patch(view, index(ctx.account) <> "/new")

      view
      |> form("#service-account-form", %{
        "service_account" => %{"name" => "Deploys", "purpose" => "Ships releases"}
      })
      |> render_submit()

      assert {:ok, %{entries: [service]}} = ServiceAccounts.list(ctx.owner)
      assert {service.name, service.purpose} == {"Deploys", "Ships releases"}
      assert service.assigned_permissions == []
      assert_patch(view, page(ctx.account, service))
      assert has_element?(view, "#service-account-permissions-empty")
      assert has_element?(view, "#service-account-keys-empty")
    end

    test "keeps what was typed beside the errors", ctx do
      as(ctx, [@view, @manage])
      service_account_fixture(ctx.account, name: "Taken")
      view = open(ctx, index(ctx.account) <> "/new")

      for {name, error} <- [{" ", "can't be blank"}, {"taken", "has already been taken"}] do
        view
        |> form("#service-account-form", %{
          "service_account" => %{"name" => name, "purpose" => "Kept"}
        })
        |> render_submit()

        assert has_element?(view, "#service_account_name-error-0", error)
        assert has_element?(view, "#service_account_purpose", "Kept")
      end

      view
      |> form("#service-account-form", %{
        "service_account" => %{"name" => "Fine", "purpose" => " "}
      })
      |> render_submit()

      assert has_element?(view, "#service_account_purpose-error-0", "can't be blank")

      assert {:ok, %{entries: [_only]}} = ServiceAccounts.list(ctx.owner)
    end
  end

  describe "editing" do
    test "saves the name, purpose and reason", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account, name: "Old")
      view = open(ctx, page(ctx.account, service))
      view |> element("#edit-service-account") |> render_click()

      view
      |> form("#service-account-form", %{
        "service_account" => %{"name" => "New", "purpose" => "Reports", "reason" => "Renamed"}
      })
      |> render_submit()

      assert_patch(view, page(ctx.account, service))
      assert %{name: "New", purpose: "Reports", reason: "Renamed"} = stored(service)
      assert has_element?(view, "#service-account-name", "New")
    end

    test "needs a short reason", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account, name: "Old")
      view = open(ctx, page(ctx.account, service, "/edit"))

      for reason <- [" ", String.duplicate("x", 201)] do
        view
        |> form("#service-account-form", %{
          "service_account" => %{"name" => "New", "reason" => reason}
        })
        |> render_submit()

        assert has_element?(view, "#service_account_reason-error-0")
      end

      assert stored(service).name == "Old"
    end

    test "refuses to save over a change made since the form opened", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account, name: "Old")
      view = open(ctx, page(ctx.account, service, "/edit"))

      {:ok, _} =
        ServiceAccounts.update(ctx.owner, service.id, %{name: "Theirs"},
          lock_version: 1,
          reason: "First"
        )

      # The page has seen the change and still must not adopt its version.
      settle(view)

      view
      |> form("#service-account-form", %{
        "service_account" => %{"name" => "Mine", "purpose" => "Typed", "reason" => "Second"}
      })
      |> render_submit()

      assert stored(service).name == "Theirs"
      assert has_element?(view, "#service-account-conflict", "Theirs")
      assert has_element?(view, "#service_account_name[value=Mine]")
      assert has_element?(view, "#service_account_purpose", "Typed")
      assert has_element?(view, "#service_account_reason[value=Second]")

      view |> form("#service-account-form") |> render_submit()
      assert_patch(view, page(ctx.account, service))
      assert %{name: "Mine", purpose: "Typed", reason: "Second"} = stored(service)
    end

    test "a stale form closes when the service account was revoked", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account, name: "Old")
      view = open(ctx, page(ctx.account, service, "/edit"))

      # Without a broadcast, so the page learns of it only from the save.
      service
      |> Ecto.Changeset.change(status: :revoked, lock_version: 2)
      |> Repo.update!()

      view
      |> form("#service-account-form", %{"service_account" => %{"reason" => "Late"}})
      |> render_submit()

      assert_patch(view, page(ctx.account, service))
      assert has_element?(view, "#service-account-revoked")
      refute has_element?(view, "#service-account-form")
    end
  end

  test "the title and breadcrumb follow a rename by somebody else", ctx do
    as(ctx, [@view])
    service = service_account_fixture(ctx.account, name: "Oldname")
    view = open(ctx, page(ctx.account, service))

    {:ok, _} =
      ServiceAccounts.update(ctx.owner, service.id, %{name: "Newname"},
        lock_version: 1,
        reason: "Renamed"
      )

    settle(view)
    assert page_title(view) =~ "Newname"
    assert has_element?(view, "nav[aria-label=Breadcrumb]", "Newname")
  end

  describe "permissions" do
    test "shows what keys and background work may use apart", ctx do
      as(ctx, [@view])
      service = service_account_fixture(ctx.account, permissions: ["files:view", "files:upload"])
      view = open(ctx, page(ctx.account, service))

      assert has_element?(view, "#permission-external-files-upload", ~r/^\s*Allowed/)
      assert has_element?(view, "#permission-internal-files-upload", "Not allowed")
      assert has_element?(view, "#permission-external-files-view", "Not allowed")
      assert has_element?(view, "#permission-internal-files-view", ~r/^\s*Allowed/)
    end

    test "offers only delegable permissions the member holds", ctx do
      as(ctx, [@view, @manage, @delegate, "files:view", "members:view"])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service))
      view |> element("#change-service-account-permissions") |> render_click()

      assert has_element?(view, "#service-permissions-files #service-grant-files-view")
      refute has_element?(view, "#service-grant-files-upload")
      refute has_element?(view, "#service-grant-members-view")

      view
      |> form("#service-account-permissions-form", %{
        "permissions" => %{"names" => ["files:view"], "reason" => "Reads files"}
      })
      |> render_submit()

      assert_patch(view, page(ctx.account, service))
      assert current(ctx, service).assigned_permissions == ["files:view"]
      assert has_element?(view, "#service-permission-files-view")
    end

    test "a forged grant the member does not hold is refused and explained", ctx do
      as(ctx, [@view, @manage, @delegate, "files:view"])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/permissions"))

      render_submit(view, "save_permissions", %{
        "permissions" => %{
          "names" => ["files:upload"],
          "reason" => "Forged",
          "lock_version" => "1"
        }
      })

      assert has_element?(view, "#service-account-form-error", "permissions you hold")
      assert current(ctx, service).assigned_permissions == []
    end

    test "warns only when an addition reaches an active credential", ctx do
      as(ctx, :owner)
      service = service_account_fixture(ctx.account, permissions: ["files:upload"])
      view = open(ctx, page(ctx.account, service, "/permissions"))
      announcer = "#service-account-widening-announcer[aria-live=polite]"
      assert has_element?(view, announcer)

      tick = fn names ->
        view
        |> form("#service-account-permissions-form", %{"permissions" => %{"names" => names}})
        |> render_change()
      end

      tick.(["files:upload", "files:delete"])
      refute has_element?(view, "#service-account-widening")

      service_account_credential_fixture(service,
        expires_at: DateTime.add(DateTime.utc_now(), -9)
      )

      tick.(["files:upload", "files:delete"])
      refute has_element?(view, "#service-account-widening")

      service_account_credential_fixture(service)
      tick.(["files:upload"])
      refute has_element?(view, "#service-account-widening")
      tick.(["files:upload", "files:delete"])
      assert has_element?(view, announcer <> " #service-account-widening", "files:delete")
      refute has_element?(view, "#service-account-widening", "files:upload")
    end

    test "does not warn about a permission keys cannot use", ctx do
      as(ctx, :owner)
      service = service_account_fixture(ctx.account)
      service_account_credential_fixture(service)
      view = open(ctx, page(ctx.account, service, "/permissions"))

      tick = fn names ->
        view
        |> form("#service-account-permissions-form", %{"permissions" => %{"names" => names}})
        |> render_change()
      end

      tick.(["files:view"])
      refute has_element?(view, "#service-account-widening")

      tick.(["files:view", "files:upload"])
      assert has_element?(view, "#service-account-widening", "files:upload")
      refute has_element?(view, "#service-account-widening", "files:view")
    end

    test "names the permissions a save would drop", ctx do
      as(ctx, [@view, @manage, @delegate, "files:view"])
      service = service_account_fixture(ctx.account, permissions: ["files:view", "files:upload"])
      view = open(ctx, page(ctx.account, service, "/permissions"))

      assert has_element?(view, "#service-account-dropped", "files:upload")
      refute has_element?(view, "#service-account-dropped", "files:view")
    end

    test "an open form survives a change by somebody else and is then stale", ctx do
      as(ctx, :owner)
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/permissions"))

      view
      |> form("#service-account-permissions-form", %{
        "permissions" => %{"names" => ["files:view"], "reason" => "Typed"}
      })
      |> render_change()

      {:ok, _} =
        ServiceAccounts.replace_permissions(ctx.owner, service.id, ["files:delete"],
          lock_version: 1,
          reason: "First"
        )

      settle(view)
      assert has_element?(view, "#service-grant-files-view[checked]")
      assert has_element?(view, "#permissions_reason[value=Typed]")

      view |> form("#service-account-permissions-form") |> render_submit()
      assert current(ctx, service).assigned_permissions == ["files:delete"]
      assert has_element?(view, "#service-account-conflict", "files:delete")
      assert has_element?(view, "#service-grant-files-view[checked]")
      refute has_element?(view, "#service-grant-files-delete[checked]")
      assert has_element?(view, "#permissions_reason[value=Typed]")

      view |> form("#service-account-permissions-form") |> render_submit()
      assert_patch(view, page(ctx.account, service))
      assert current(ctx, service).assigned_permissions == ["files:view"]
    end
  end

  describe "suspending, resuming and revoking" do
    test "pauses the keys, then brings them back", ctx do
      as(ctx, :owner)
      service = service_account_fixture(ctx.account, permissions: ["files:upload"])
      {key, token} = service_account_credential_fixture(service)
      view = open(ctx, page(ctx.account, service))

      view |> element("#suspend-service-account") |> render_click()
      submit_lifecycle(view, " ")
      assert has_element?(view, "#lifecycle_reason-error-0")
      assert stored(service).status == :active

      submit_lifecycle(view, "Leaked?")
      assert %{status: :suspended, reason: "Leaked?"} = stored(service)
      assert {:error, :account_inactive} = Credentials.verify_api_key(token)
      assert has_element?(view, "#service-account-suspended")
      assert has_element?(view, "#service-key-status-#{key.id}", "Paused")
      assert has_element?(view, "#permission-external-files-upload", "Not allowed")
      refute has_element?(view, "#new-service-account-key")

      view |> element("#resume-service-account") |> render_click()
      submit_lifecycle(view, "All clear")
      assert stored(service).status == :active
      assert {:ok, _, _, _} = Credentials.verify_api_key(token)
      assert has_element?(view, "#service-key-status-#{key.id}", "Active")
    end

    test "revoking is final", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      {key, token} = service_account_credential_fixture(service)
      view = open(ctx, page(ctx.account, service))

      view |> element("#revoke-service-account") |> render_click()
      submit_lifecycle(view, "Retired")

      assert stored(service).status == :revoked
      assert {:error, :token_revoked} = Credentials.verify_api_key(token)
      assert has_element?(view, "#service-account-revoked")
      assert has_element?(view, "#service-key-status-#{key.id}", "Revoked")

      for id <- ~w(edit-service-account revoke-service-account suspend-service-account
                   new-service-account-key change-service-account-permissions),
          do: refute(has_element?(view, "##{id}"))

      for action <- ~w(/edit /permissions /credentials/new) do
        assert {:error, {:live_redirect, %{to: to}}} =
                 live(ctx.conn, page(ctx.account, service, action))

        assert to == page(ctx.account, service)
      end
    end

    test "a dialog opened before somebody else's change is refused", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service))
      view |> element("#revoke-service-account") |> render_click()

      {:ok, _} =
        ServiceAccounts.update(ctx.owner, service.id, %{name: "Renamed"},
          lock_version: 1,
          reason: "First"
        )

      assert submit_lifecycle(view, "Retired") =~ "changed since you opened the form"
      assert stored(service).status == :active
      assert has_element?(view, "#service-account-name", "Renamed")
      refute has_element?(view, "#service-account-lifecycle-form")
    end

    test "a dialog whose action no longer applies closes", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service))
      view |> element("#suspend-service-account") |> render_click()

      {:ok, _} = ServiceAccounts.suspend(ctx.owner, service.id, lock_version: 1, reason: "First")

      settle(view)
      refute has_element?(view, "#service-account-lifecycle-form")
      assert has_element?(view, "#service-account-suspended")
    end

    test "resuming explains which permissions the member lacks", ctx do
      as(ctx, [@view, @manage, @delegate])

      service =
        service_account_fixture(ctx.account, permissions: ["files:upload"], status: :suspended)

      view = open(ctx, page(ctx.account, service))
      view |> element("#resume-service-account") |> render_click()
      submit_lifecycle(view, "Back")

      assert has_element?(view, "#service-account-form-error", "hold every permission")
      assert stored(service).status == :suspended
    end

    test "resuming names a permission that is no longer offered", ctx do
      as(ctx, :owner)

      service =
        service_account_fixture(ctx.account, permissions: ["files:delete"], status: :suspended)

      configure(external_permissions: ["files:upload"])
      view = open(ctx, page(ctx.account, service))
      view |> element("#resume-service-account") |> render_click()
      submit_lifecycle(view, "Back")

      assert has_element?(view, "#service-account-form-error", "files:delete")
      assert stored(service).status == :suspended
    end

    test "a reason is limited in characters, not bytes, and must be storable", ctx do
      as(ctx, :owner)
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service))
      view |> element("#suspend-service-account") |> render_click()

      for reason <- [String.duplicate("é", 201), "a\0b"] do
        submit_lifecycle(view, reason)
        assert has_element?(view, "#lifecycle_reason-error-0")
      end

      reason = String.duplicate("é", 200)
      submit_lifecycle(view, reason)
      assert %{status: :suspended, reason: ^reason} = stored(service)
    end
  end

  describe "keys" do
    test "a new key's secret is shown once and then forgotten", ctx do
      as(ctx, [@view, @manage, "files:upload"])
      service = service_account_fixture(ctx.account, permissions: ["files:upload"])
      view = open(ctx, page(ctx.account, service))
      view |> element("#new-service-account-key") |> render_click()
      assert_patch(view, page(ctx.account, service, "/credentials/new"))

      submit_key(view, %{"scopes" => ["", "api:read", "api:write"]})

      token = secret(view)
      assert {:ok, key, _, _} = Credentials.verify_api_key(token)
      assert {key.name, key.scopes} == {"CI", ["api:read", "api:write"]}
      assert_in_delta DateTime.diff(key.expires_at, DateTime.utc_now(), :hour), 720, 1

      # Already gone from the process while the dialog is still open, and the
      # dialog keeps it through the page's own updates.
      refute inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity) =~
               token

      {:ok, _} =
        ServiceAccounts.update(ctx.owner, service.id, %{name: "Renamed"},
          lock_version: 1,
          reason: "Elsewhere"
        )

      settle(view)
      assert has_element?(view, "#service-account-name", "Renamed")
      assert secret(view) == token

      view |> element("#dismiss-service-account-secret") |> render_click()
      assert_patch(view, page(ctx.account, service))
      refute has_element?(view, "#service-account-secret")
      refute render(view) =~ token
      assert has_element?(view, "#service-key-#{key.id}", key.secret_prefix)

      refute ctx |> open(page(ctx.account, service, "/credentials/new")) |> render() =~ token
    end

    test "a secret stays on screen when the service account is suspended meanwhile", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      submit_key(view)
      token = secret(view)

      {:ok, _} = ServiceAccounts.suspend(ctx.owner, service.id, lock_version: 1, reason: "First")

      settle(view)
      assert has_element?(view, "#service-account-suspended")
      assert secret(view) == token
    end

    test "a repeated submit makes one key", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      submit_key(view)
      token = secret(view)

      render_submit(view, "save_credential", %{
        "credential" => %{"name" => "CI", "scopes" => ["api:read"], "expires_in" => "30"}
      })

      assert [_only] = keys(ctx, service)
      assert secret(view) == token
    end

    test "refuses bad input with an error on its field", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))

      submit_key(view, %{"name" => " "})
      assert has_element?(view, "#credential_name-error-0")

      submit_key(view, %{"scopes" => [""]})
      assert has_element?(view, "#service-key-scopes-error-0", "Access")

      for bad <- [
            %{"scopes" => ["api:root"]},
            %{"expires_in" => "99999"},
            %{"name" => %{"a" => "b"}}
          ] do
        good = %{"name" => "CI", "scopes" => ["api:read"], "expires_in" => "30"}
        render_submit(view, "save_credential", %{"credential" => Map.merge(good, bad)})
      end

      assert has_element?(view, "#service-account-key-form")
      assert keys(ctx, service) == []
    end

    test "explains that a key needs every permission of the service account", ctx do
      as(ctx, [@view, @manage, "files:view"])
      service = service_account_fixture(ctx.account, permissions: ["files:view", "files:upload"])
      view = open(ctx, page(ctx.account, service, "/credentials/new"))

      assert has_element?(view, "#service-account-missing-permissions", "files:upload")
      refute has_element?(view, "#service-account-missing-permissions", "files:view")
      refute has_element?(view, "#service-account-key-form")

      render_submit(view, "save_credential", %{
        "credential" => %{"name" => "CI", "scopes" => ["api:read"], "expires_in" => "30"}
      })

      assert keys(ctx, service) == []
    end

    test "explains a refusal the page could not foresee", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      strip_roles(ctx.membership)

      submit_key(view)

      assert has_element?(view, "#service-account-form-error", "hold every permission")
      assert has_element?(view, "#credential_name[value=CI]")
      assert keys(ctx, service) == []
    end

    test "an owner may create a key for any service account", ctx do
      as(ctx, :owner)
      service = service_account_fixture(ctx.account, permissions: ["files:upload"])
      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      submit_key(view)
      assert [_key] = keys(ctx, service)
    end

    test "says when the service account has too many", ctx do
      configure(max_credentials_per_service: 1)
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      service_account_credential_fixture(service)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))

      submit_key(view)

      assert has_element?(view, "#service-account-form-error", "Revoke one first")
      assert [_only] = keys(ctx, service)
    end

    test "the form closes when the service account is suspended meanwhile", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))

      {:ok, _} = ServiceAccounts.suspend(ctx.owner, service.id, lock_version: 1, reason: "First")

      assert_patch(view, page(ctx.account, service))
      assert has_element?(view, "#service-account-suspended")
      refute has_element?(view, "#service-account-key-form")
    end

    test "revoking one stops it working", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      {key, token} = service_account_credential_fixture(service)
      view = open(ctx, page(ctx.account, service))

      view |> element("#revoke-service-key-#{key.id}") |> render_click()
      view |> element("#revoke-service-key-confirm") |> render_click()

      assert {:error, :token_revoked} = Credentials.verify_api_key(token)
      assert has_element?(view, "#service-key-status-#{key.id}", "Revoked")
      refute has_element?(view, "#revoke-service-key-#{key.id}")
    end

    test "revoking is refused once the permission is gone", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      {key, _token} = service_account_credential_fixture(service)
      view = open(ctx, page(ctx.account, service))
      strip_roles(ctx.membership)

      render_click(view, "revoke_key", %{"id" => key.id})
      assert Repo.get!(Credential, key.id).status == :active
    end

    test "a key of another service account is not found", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      {other, _token} = service_account_credential_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service))

      assert render_click(view, "revoke_key", %{"id" => other.id}) =~ "Credential not found."
      render_click(view, "revoke_key", %{"id" => %{"x" => "y"}})
      render_click(view, "revoke_key", %{})
      assert Repo.get!(Credential, other.id).status == :active
    end
  end

  describe "OAuth clients" do
    test "a new client's secret is shown once with a token request that works", ctx do
      as(ctx, [@view, @manage, "files:upload"])
      service = service_account_fixture(ctx.account, permissions: ["files:upload"])
      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      assert has_element?(view, "#service-key-kind-api-key[checked]")

      submit_client(view, %{"scopes" => ["", "api:read", "api:write"], "expires_in" => "30"})

      assert [client] = keys(ctx, service)
      assert {client.kind, client.name} == {:oauth_client, "CI"}
      assert client.scopes == ["api:read", "api:write"]
      assert_in_delta DateTime.diff(client.expires_at, DateTime.utc_now(), :hour), 720, 1

      secret = secret(view)
      id = attribute(view, "#service-account-client-id", "value")
      assert id == client.oauth_client_id
      assert {:ok, _, _, _} = Credentials.verify_oauth_client_secret(id, secret)

      assert %{"scope" => "api:read api:write"} = run_request(view, "api", secret)
      refute has_element?(view, "#service-account-token-request-mcp")
      refute view |> element("#service-account-token-request-api") |> render() =~ secret

      refute inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity) =~
               secret

      {:ok, _} = ServiceAccounts.suspend(ctx.owner, service.id, lock_version: 1, reason: "First")
      settle(view)
      assert has_element?(view, "#service-account-suspended")
      assert secret(view) == secret

      view |> element("#dismiss-service-account-secret") |> render_click()
      assert_patch(view, page(ctx.account, service))
      refute has_element?(view, "#service-account-secret")
      refute render(view) =~ secret
    end

    test "each endpoint its scopes fit gets its own token request", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      submit_client(view, %{"scopes" => ["", "api:read", "mcp:read", "mcp:write"]})
      secret = secret(view)

      assert %{"scope" => "api:read"} = run_request(view, "api", secret)

      assert %{"scope" => "mcp:read mcp:write", "access_token" => token} =
               run_request(view, "mcp", secret)

      assert {:ok, %{kind: :service_oauth}} =
               GoodBase.Credentials.authenticate_bearer(token,
                 channel: :mcp,
                 resource: Oauth.account_mcp_url(ctx.account.slug)
               )
    end

    test "shows no MCP token request while MCP is off", ctx do
      turn_off(MCP)
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      submit_client(view, %{"scopes" => ["", "api:read", "mcp:read"]})

      assert has_element?(view, "#service-account-token-request-api")
      refute has_element?(view, "#service-account-token-request-mcp")
      refute has_element?(view, "#service-account-no-token-request")

      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      submit_client(view, %{"scopes" => ["", "mcp:read"]})
      assert has_element?(view, "#service-account-no-token-request")
      assert "gbsa_sec_" <> _ = secret(view)
    end

    test "shows no MCP token request while MCP is off for the account", ctx do
      as(ctx, [@view, @manage])
      {:ok, _} = Authorization.set_account_permissions(ctx.account, :custom, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      submit_client(view, %{"scopes" => ["", "api:read", "mcp:read"]})

      assert has_element?(view, "#service-account-token-request-api")
      refute has_element?(view, "#service-account-token-request-mcp")
    end

    test "only a client may never expire", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      never = "#credential_expires_in option[value=never]"
      refute has_element?(view, never)

      render_submit(view, "save_credential", %{
        "credential" => %{"name" => "CI", "scopes" => ["api:read"], "expires_in" => "never"}
      })

      assert has_element?(view, "#credential_expires_in-error-0")
      assert keys(ctx, service) == []

      pick(view, "oauth_client")

      view
      |> form("#service-account-key-form", %{"credential" => %{"expires_in" => "never"}})
      |> render_change()

      assert has_element?(view, never <> "[selected]")

      pick(view, "api_key")
      refute has_element?(view, never)
      assert has_element?(view, "#credential_expires_in option[value='90'][selected]")

      submit_client(view, %{"expires_in" => "never"})
      assert [%{kind: :oauth_client, expires_at: nil} = client] = keys(ctx, service)
      view |> element("#dismiss-service-account-secret") |> render_click()
      assert has_element?(view, "#service-key-#{client.id}", "Never")
    end

    test "switching the kind keeps what was entered", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))

      view
      |> form("#service-account-key-form", %{
        "credential" => %{
          "kind" => "oauth_client",
          "name" => "Typed",
          "scopes" => ["", "mcp:read"],
          "expires_in" => "365"
        }
      })
      |> render_change()

      assert has_element?(view, "#service-key-kind-oauth-client[checked]")
      assert has_element?(view, "#credential_name[value=Typed]")
      assert has_element?(view, "#service-key-scope-mcp-read[checked]")
      refute has_element?(view, "#service-key-scope-api-read[checked]")
      assert has_element?(view, "#credential_expires_in option[value='365'][selected]")

      submit_key(view, %{"name" => " "})
      assert has_element?(view, "#credential_name-error-0")
      assert has_element?(view, "#service-key-kind-oauth-client[checked]")
      assert keys(ctx, service) == []
    end

    test "are not offered while OAuth is off, and existing ones read as paused", ctx do
      turn_off(Oauth)
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      {client, _secret} = service_account_oauth_client_fixture(service)
      {key, _token} = service_account_credential_fixture(service)
      view = open(ctx, page(ctx.account, service))
      assert has_element?(view, "#service-key-status-#{client.id}", "Paused")
      assert has_element?(view, "#service-key-status-#{key.id}", "Active")
      assert has_element?(view, "#revoke-service-key-#{client.id}")

      view |> element("#new-service-account-key") |> render_click()
      refute has_element?(view, "#service-key-kind")

      for kind <- ["oauth_client", "admin", %{"a" => "b"}] do
        render_submit(view, "save_credential", %{
          "credential" => %{
            "kind" => kind,
            "name" => "CI",
            "scopes" => ["api:read"],
            "expires_in" => "30"
          }
        })
      end

      assert has_element?(view, "#service-account-key-form")
      assert length(keys(ctx, service)) == 2

      submit_key(view)
      assert {:ok, %{name: "CI"}, _, _} = Credentials.verify_api_key(secret(view))
    end

    test "a form left open while OAuth is turned off falls back to an API key", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)

      for event <- ["save_credential", "change_credential"] do
        view = open(ctx, page(ctx.account, service, "/credentials/new"))
        pick(view, "oauth_client")
        oauth = Application.get_env(:goodbase, Oauth)
        turn_off(Oauth)

        render_submit(view, event, %{
          "credential" => %{
            "kind" => "oauth_client",
            "name" => "Typed",
            "scopes" => ["api:read"],
            "expires_in" => "never"
          }
        })

        assert has_element?(view, "#service-account-form-error", "OAuth clients are turned off")
        assert has_element?(view, "#service-account-key-form button", "Create key")
        assert has_element?(view, "#credential_name[value=Typed]")
        assert has_element?(view, "#credential_expires_in option[value='90'][selected]")
        assert keys(ctx, service) == []
        Application.put_env(:goodbase, Oauth, oauth)
      end
    end

    test "submitting after the choice of kind is gone makes no key unasked", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      pick(view, "oauth_client")
      turn_off(Oauth)

      render_submit(view, "save_credential", %{
        "credential" => %{"name" => "CI", "scopes" => ["api:read"], "expires_in" => "30"}
      })

      assert has_element?(view, "#service-account-form-error", "OAuth clients are turned off")
      assert keys(ctx, service) == []

      submit_key(view)
      assert [%{kind: :api_key}] = keys(ctx, service)
    end

    test "creating one is refused like creating a key", ctx do
      configure(max_credentials_per_service: 1)
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      service_account_credential_fixture(service)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))

      submit_client(view)
      assert has_element?(view, "#service-account-form-error", "Revoke one first")

      strip_roles(ctx.membership)
      submit_client(view)
      assert has_element?(view, "#service-account-form-error", "hold every permission")
      assert has_element?(view, "#service-key-kind-oauth-client[checked]")
      assert [%{kind: :api_key}] = keys(ctx, service)
    end

    test "a member who lacks a permission of the service account cannot forge one", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account, permissions: ["files:upload"])
      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      assert has_element?(view, "#service-account-missing-permissions", "files:upload")

      render_submit(view, "save_credential", %{
        "credential" => %{
          "kind" => "oauth_client",
          "name" => "CI",
          "scopes" => ["api:read"],
          "expires_in" => "30"
        }
      })

      assert keys(ctx, service) == []
    end

    test "are listed beside keys with their client ID, scopes and times", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      {key, _token} = service_account_credential_fixture(service)
      at = ~U[2031-02-03 04:05:06.000000Z]

      {client, secret} =
        service_account_oauth_client_fixture(service, scopes: ["mcp:read"], expires_at: at)

      client
      |> Ecto.Changeset.change(last_used_at: ~U[2026-01-02 03:04:05.000000Z])
      |> Repo.update!()

      view = open(ctx, page(ctx.account, service))
      row = "#service-key-#{client.id}"

      for text <- [
            "OAuth client",
            client.oauth_client_id,
            client.secret_prefix,
            "mcp:read",
            "2031-02-03 04:05",
            "2026-01-02 03:04"
          ],
          do: assert(has_element?(view, row, text))

      refute render(view) =~ secret
      assert has_element?(view, "#service-key-#{key.id}", "API key")
      assert has_element?(view, "#service-key-#{key.id}", key.secret_prefix)
    end

    test "revoking one ends its tokens", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/credentials/new"))
      submit_client(view)
      %{"access_token" => token} = run_request(view, "api", secret(view))
      view |> element("#dismiss-service-account-secret") |> render_click()
      [client] = keys(ctx, service)

      view |> element("#revoke-service-key-#{client.id}") |> render_click()
      assert has_element?(view, "#revoke-service-key", "Revoke OAuth client")

      assert view |> element("#revoke-service-key-confirm") |> render_click() =~
               "OAuth client revoked."

      assert {:error, _} =
               GoodBase.Credentials.authenticate_bearer(token,
                 channel: :api,
                 resource: Oauth.api_url()
               )

      assert has_element?(view, "#service-key-status-#{client.id}", "Revoked")
      refute has_element?(view, "#revoke-service-key-#{client.id}")
    end

    test "a viewer sees one but cannot revoke it", ctx do
      as(ctx, [@view, @delegate])
      service = service_account_fixture(ctx.account)
      {client, _secret} = service_account_oauth_client_fixture(service)
      view = open(ctx, page(ctx.account, service))

      assert has_element?(view, "#service-key-#{client.id}", client.oauth_client_id)
      refute has_element?(view, "#revoke-service-key-#{client.id}")
      render_click(view, "ask_revoke_key", %{"id" => client.id})
      refute has_element?(view, "#revoke-service-key")
      assert render_click(view, "revoke_key", %{"id" => client.id}) =~ "not authorized"
      assert Repo.get!(Credential, client.id).status == :active
    end

    test "losing the permission closes the form and the revoke dialog", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      {client, _secret} = service_account_oauth_client_fixture(service)
      form = open(ctx, page(ctx.account, service, "/credentials/new"))
      pick(form, "oauth_client")
      list = open(ctx, page(ctx.account, service))
      list |> element("#revoke-service-key-#{client.id}") |> render_click()

      strip_roles(ctx.membership)
      as(ctx, [@view])
      Authorization.broadcast_permissions_changed(ctx.account.id)

      assert_patch(form, page(ctx.account, service))
      refute has_element?(form, "#service-account-key-form")
      settle(list)
      refute has_element?(list, "#revoke-service-key")
      refute has_element?(list, "#revoke-service-key-#{client.id}")
    end
  end

  describe "access" do
    test "the page needs service_accounts:view", ctx do
      as(ctx, [@manage, @delegate])
      service = service_account_fixture(ctx.account)

      for path <- [index(ctx.account), page(ctx.account, service)] do
        assert {:error, {:redirect, %{to: to}}} = live(ctx.conn, path)
        assert to == "/dashboard/accounts/#{ctx.account.slug}"
      end
    end

    test "a viewer sees no controls and cannot open or forge a change", ctx do
      as(ctx, [@view, @delegate])
      service = service_account_fixture(ctx.account)
      {key, _token} = service_account_credential_fixture(service)
      view = open(ctx, page(ctx.account, service))

      assert has_element?(view, "#service-key-#{key.id}")

      for id <-
            ~w(edit-service-account revoke-service-account suspend-service-account
                   new-service-account-key change-service-account-permissions) ++
              ["revoke-service-key-#{key.id}"],
          do: refute(has_element?(view, "##{id}"))

      render_click(view, "ask_lifecycle", %{"action" => "revoke"})
      refute has_element?(view, "#service-account-lifecycle-form")
      render_click(view, "ask_revoke_key", %{"id" => key.id})
      refute has_element?(view, "#revoke-service-key")
      assert render_click(view, "revoke_key", %{"id" => key.id}) =~ "not authorized"
      assert Repo.get!(Credential, key.id).status == :active

      for action <- ~w(/edit /permissions /credentials/new) do
        assert {:error, {:live_redirect, %{to: to}}} =
                 live(ctx.conn, page(ctx.account, service, action))

        assert to == page(ctx.account, service)
      end

      assert {:error, {:live_redirect, %{to: to}}} = live(ctx.conn, index(ctx.account) <> "/new")
      assert to == index(ctx.account)
    end

    test "changing permissions and resuming need service_accounts:delegate", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service))
      assert has_element?(view, "#edit-service-account")
      refute has_element?(view, "#change-service-account-permissions")

      assert {:error, {:live_redirect, _}} =
               live(ctx.conn, page(ctx.account, service, "/permissions"))

      suspended = service_account_fixture(ctx.account, status: :suspended)
      view = open(ctx, page(ctx.account, suspended))
      assert has_element?(view, "#revoke-service-account")
      refute has_element?(view, "#resume-service-account")
    end

    test "losing the permission closes an open form", ctx do
      as(ctx, [@view, @manage])
      service = service_account_fixture(ctx.account)
      view = open(ctx, page(ctx.account, service, "/edit"))

      strip_roles(ctx.membership)
      as(ctx, [@view])
      Authorization.broadcast_permissions_changed(ctx.account.id)

      assert_patch(view, page(ctx.account, service))
      refute has_element?(view, "#service-account-form")
      refute has_element?(view, "#edit-service-account")
    end

    test "another account's service account, or a bad id, is not found", ctx do
      as(ctx, :owner)
      other = service_account_fixture(account_fixture())

      for id <- [other.id, "nope"] do
        assert {:error, {:live_redirect, %{to: to}}} =
                 live(ctx.conn, "#{index(ctx.account)}/#{id}")

        assert to == index(ctx.account)
      end
    end

    test "is refused while impersonating", ctx do
      as(ctx, [@view, @manage])
      admin = user_fixture()
      account_user_fixture(admin, ctx.account, :owner)

      conn =
        build_conn()
        |> log_in_user(admin)
        |> post("/dashboard/accounts/#{ctx.account.slug}/impersonation", %{
          "user_id" => ctx.user.id
        })

      assert Repo.aggregate(Impersonation, :count) == 1
      conn = recycle(conn)

      service = service_account_fixture(ctx.account)

      for path <- [index(ctx.account), page(ctx.account, service, "/credentials/new")],
          do: assert({:error, {:redirect, %{to: "/dashboard"}}} = live(conn, path))

      {:ok, view, _html} = live(conn, "/dashboard/accounts/#{ctx.account.slug}")
      refute has_element?(view, "#dashboard-service-accounts")
      refute has_element?(view, "#sidebar-service-accounts")

      view = open(ctx, "/dashboard/accounts/#{ctx.account.slug}")
      assert has_element?(view, "#sidebar-service-accounts")
    end
  end

  describe "the account's home page" do
    test "links to service accounts for those who may view them", ctx do
      home = "/dashboard/accounts/#{ctx.account.slug}"
      as(ctx, ["roles:view"])
      view = open(ctx, home)
      refute has_element?(view, "#dashboard-service-accounts")
      refute has_element?(view, "#get-started-service-accounts")

      as(ctx, [@view])
      view = open(ctx, home)
      path = index(ctx.account)
      assert has_element?(view, ~s|#dashboard-service-accounts[href="#{path}"]|)
      assert has_element?(view, ~s|#get-started-service-accounts[href="#{path}"]|)
    end
  end

  test "the templates follow the shared visual system" do
    live = Path.expand("../../../lib/goodbase_web/live", __DIR__)

    GoodBaseWeb.DesignGuards.assert_templates!([
      Path.join(live, "dashboard_live.ex") | Path.wildcard(Path.join(live, "service_account*.ex"))
    ])
  end
end
