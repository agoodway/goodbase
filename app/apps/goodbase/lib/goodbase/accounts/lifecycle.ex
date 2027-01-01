defmodule GoodBase.Accounts.Lifecycle do
  @moduledoc """
  Transactional account guards, provisioning and cleanup. Use this module and
  override the callbacks you need. Return :ok or {:error, reason} to veto.
  Defer external effects to post-commit telemetry consumers.
  """
  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.DomainExtensions

  @doc "Checks the account attributes and optional owner before insertion."
  @callback before_create_account(map(), User.t() | nil) :: :ok | {:error, term()}
  @doc "Provisions related records once the roles and optional owner exist."
  @callback after_create_account(Account.t(), User.t() | nil, keyword()) :: :ok | {:error, term()}
  @doc "Checks an invitation under the account lock. Options include role_ids."
  @callback before_invite_member(Scope.t(), String.t(), keyword()) :: :ok | {:error, term()}
  @doc "Vetoes suspension or reactivation. The scope is nil for direct administrative calls."
  @callback before_set_account_status(Scope.t() | nil, Account.t(), atom()) ::
              :ok | {:error, term()}
  @doc "Checks a locked membership before unlocking under the account lock."
  @callback before_unlock_member(Scope.t(), AccountUser.t()) :: :ok | {:error, term()}
  @doc "Checks a membership before cleanup begins."
  @callback before_delete_member(Scope.t(), AccountUser.t()) :: :ok | {:error, term()}
  @doc "Cleans up product records before the membership row is removed."
  @callback after_delete_member(Scope.t(), AccountUser.t()) :: :ok | {:error, term()}
  @doc "Removes dependent records or vetoes tenant deletion."
  @callback before_delete_account(Scope.t(), Account.t()) :: :ok | {:error, term()}
  @doc "Runs after tenant deletion and before commit."
  @callback after_delete_account(Scope.t(), Account.t()) :: :ok | {:error, term()}
  @doc "Removes dependent records or vetoes user deletion."
  @callback before_delete_user(Scope.t(), User.t()) :: :ok | {:error, term()}
  @doc "Runs after user deletion and before commit."
  @callback after_delete_user(Scope.t(), User.t()) :: :ok | {:error, term()}

  defmacro __using__(_) do
    quote do
      @behaviour GoodBase.Accounts.Lifecycle
      def before_create_account(_, _), do: :ok
      def after_create_account(_, _, _), do: :ok
      def before_invite_member(_, _, _), do: :ok
      def before_set_account_status(_, _, _), do: :ok
      def before_unlock_member(_, _), do: :ok
      def before_delete_member(_, _), do: :ok
      def after_delete_member(_, _), do: :ok
      def before_delete_account(_, _), do: :ok
      def after_delete_account(_, _), do: :ok
      def before_delete_user(_, _), do: :ok
      def after_delete_user(_, _), do: :ok

      defoverridable GoodBase.Accounts.Lifecycle
    end
  end

  defmodule Invitation do
    @moduledoc """
    Account invitation contracts. The legacy stage owns the private arguments
    and precedes every native priority. Both stages pin the shared runtime.
    """
    @behaviour GoodBase.Hooks.Source
    alias GoodBase.Hooks.{Context, Definition, Dispatcher, Error, Runtime}

    @check "accounts.member.invite"
    @event "accounts.member.invited"

    @impl true
    def hooks do
      [
        %Definition{
          key: @check,
          version: 1,
          scope: :account,
          kind: :check,
          consumers: [:host, :plugin],
          input: %{}
        },
        %Definition{
          key: @event,
          version: 1,
          scope: :account,
          kind: :emit,
          consumers: [:host, :plugin],
          input: %{"account_user_id" => :string, "user_id" => :string},
          source: "/accounts/members",
          delivery: [:live, :durable]
        }
      ]
    end

    @doc "Rejects duplicate registrations before publication and when legacy configuration changes."
    @spec validate_overlap!(Runtime.t(), [module()]) :: :ok
    def validate_overlap!(rt, modules) do
      for h <- Map.get(rt.catalog.handlers, @check, []),
          {mod, slot} <- Enum.with_index(modules),
          {mod, :before_invite_member} in h.legacy or
            (h.owner == :host and h.id == "lifecycle.before_invite_member.slot_#{slot}") do
        raise ArgumentError,
              "#{@check} #{inspect(h.provider)} #{h.id} overlaps lifecycle slot #{slot} #{inspect(mod)}.before_invite_member/3"
      end

      :ok
    end

    @type snapshot :: {Runtime.t(), Context.t()}

    @doc "Runs eligible native checks and retains the same context and runtime for staging."
    @spec check(Runtime.t(), Scope.t()) :: {:ok, snapshot()} | {:error, term()}
    @spec check(Runtime.t(), Scope.t(), (term() -> term())) ::
            {:ok, snapshot()} | {:error, term()}
    def check(rt, scope, veto \\ &Function.identity/1) do
      ctx = Context.account!(scope)

      case Dispatcher.check(rt, ctx, @check, %{}) do
        :ok -> {:ok, {rt, ctx}}
        {:error, %Error{code: :rejected, reason: reason}} -> {:error, veto.(reason)}
        result -> result
      end
    end

    @doc "Stages the saved membership identifiers inside the invitation transaction."
    @spec emit(snapshot(), AccountUser.t()) :: :ok | {:error, Error.t()}
    def emit({rt, ctx}, member) do
      Dispatcher.emit(rt, %{ctx | account_id: member.account_id}, @event, %{
        "account_user_id" => member.id,
        "user_id" => member.user_id
      })
    end
  end

  defmodule MemberEvents do
    @moduledoc "Committed membership changes carry only membership and user IDs."
    @behaviour GoodBase.Hooks.Source
    alias GoodBase.Hooks

    @impl true
    def hooks do
      for event <- ~w(removed locked unlocked) do
        %Hooks.Definition{
          key: "accounts.member." <> event,
          version: 1,
          kind: :emit,
          scope: :account,
          consumers: [:host, :plugin],
          input: %{"account_user_id" => :string, "user_id" => :string},
          source: "/accounts/members",
          delivery: [:live, :durable]
        }
      end
    end

    @doc "Stages the changed membership in its authorized account transaction."
    @spec emit(Scope.t(), AccountUser.t(), :removed | :locked | :unlocked) ::
            :ok | {:error, Hooks.Error.t()}
    def emit(%Scope{account: %{id: id}} = scope, %AccountUser{account_id: id} = member, event) do
      Hooks.emit(Hooks.Context.account!(scope), "accounts.member.#{event}", %{
        "account_user_id" => member.id,
        "user_id" => member.user_id
      })
    end
  end

  defmodule Operations do
    @moduledoc """
    Built-in account lifecycle declarations. Boot checks for overlapping
    legacy callbacks before publishing the runtime.

    Only member removal requires an active account. Provisioning, status and
    deletion also run for suspended or deleted accounts where activation cannot
    select plugins. Their host context identifies the target without actor grants.
    """
    @behaviour GoodBase.Hooks.Source
    alias GoodBase.Accounts.Lifecycle
    alias GoodBase.Hooks.{Context, Definition, Dispatcher, Error, Runtime}

    @member %{"account_user_id" => :string, "user_id" => :string}
    @user %{"user_id" => :string}
    @retirements [
      before_delete_member: {"accounts.member.retire", :action, :account, @member},
      before_delete_account: {"accounts.retire", :action, :account, %{}},
      before_delete_user: {"accounts.user.retire", :action, :installation, @user}
    ]
    @sites [
      before_create_account: {"accounts.create", :check, :installation, %{}},
      after_create_account: {"accounts.provision", :action, :account, %{}},
      before_set_account_status:
        {"accounts.status.change", :check, :account, %{"status" => :string}},
      before_unlock_member: {"accounts.member.unlock", :check, :account, @member},
      before_delete_member: {"accounts.member.delete", :check, :account, @member},
      after_delete_member: {"accounts.member.cleanup", :action, :account, @member},
      before_delete_account: {"accounts.delete", :action, :account, %{}},
      after_delete_account: {"accounts.cleanup", :action, :account, %{}},
      before_delete_user: {"accounts.user.delete", :action, :installation, @user},
      after_delete_user: {"accounts.user.cleanup", :action, :installation, @user}
    ]

    @impl true
    def hooks do
      for {_callback, {key, kind, scope, input}} <- @sites ++ @retirements do
        consumers =
          if key in [
               "accounts.member.unlock",
               "accounts.member.delete",
               "accounts.member.cleanup"
             ],
             do: [:host, :plugin],
             else: [:host]

        %Definition{
          key: key,
          version: 1,
          kind: kind,
          scope: scope,
          input: input,
          consumers: consumers
        }
      end
    end

    @doc "Checks host slot IDs and declared legacy adapters at their own callback only."
    @spec validate_overlap!(Runtime.t(), [module()]) :: :ok
    def validate_overlap!(rt, modules) do
      for {callback, {key, _, _, _}} <- @sites ++ @retirements,
          h <- Map.get(rt.catalog.handlers, key, []),
          {mod, slot} <- Enum.with_index(modules),
          {mod, callback} in h.legacy or
            (h.owner == :host and h.id == "lifecycle.#{callback}.slot_#{slot}") do
        arity = Keyword.fetch!(Lifecycle.behaviour_info(:callbacks), callback)

        raise ArgumentError,
              "#{key} #{inspect(h.provider)} #{h.id} overlaps lifecycle slot #{slot} #{inspect(mod)}.#{callback}/#{arity}"
      end

      :ok
    end

    @doc "Requires explicit source registration and a managed transaction for actions."
    @spec enabled?(Runtime.t(), atom()) :: boolean()
    def enabled?(rt, callback) do
      Map.has_key?(rt.catalog.sources, __MODULE__) and
        (GoodBase.Repo.managed_transaction?() or match?({_, :check, _, _}, @sites[callback]))
    end

    @doc "Retires dependent resources under the owner lock before legacy deletion callbacks."
    @spec retire(Runtime.t(), atom(), list()) :: :ok | {:error, term()}
    def retire(rt, callback, args) do
      case @retirements[callback] do
        nil ->
          :ok

        {key, :action, _, _} ->
          if GoodBase.Repo.managed_transaction?(),
            do: invoke(rt, callback, args, key, :action),
            else: :ok
      end
    end

    @doc "Projects the native input and preserves the domain veto reason."
    @spec dispatch(Runtime.t(), atom(), list()) :: :ok | {:error, term()}
    def dispatch(rt, callback, args) do
      {key, kind, _, _} = Keyword.fetch!(@sites, callback)
      invoke(rt, callback, args, key, kind)
    end

    defp invoke(rt, callback, args, key, kind) do
      {ctx, input} = project(callback, args)

      result =
        case kind do
          :check -> Dispatcher.check(rt, ctx, key, input)
          :action -> Dispatcher.action(rt, ctx, key, input)
        end

      case result do
        {:error, %Error{code: :rejected, reason: reason}} -> {:error, reason}
        other -> other
      end
    end

    defp project(:before_create_account, _), do: {Context.installation!(nil), %{}}
    defp project(:after_create_account, [account, _, _]), do: {target(account), %{}}

    defp project(:before_set_account_status, [_, account, status]),
      do: {target(account), %{"status" => Atom.to_string(status)}}

    defp project(_, [_, %Account{} = account]), do: {target(account), %{}}
    defp project(_, [_, %User{id: id}]), do: {Context.installation!(nil), %{"user_id" => id}}

    defp project(_, [%Scope{account: %{id: id}} = scope, %AccountUser{account_id: id} = member]),
      do:
        {Context.account!(scope), %{"account_user_id" => member.id, "user_id" => member.user_id}}

    defp target(account), do: Context.account!(%Scope{account: account})
  end

  @doc "Registered hooks in invocation order."
  @spec hooks() :: [module()]
  def hooks,
    do: DomainExtensions.entries(GoodBase.Accounts, :lifecycle_hooks, :extra_lifecycle_hooks)

  @doc "Validates all configured callbacks."
  @spec validate!() :: :ok
  def validate! do
    modules = hooks()
    DomainExtensions.validate!(modules, __MODULE__)
    rt = GoodBase.Hooks.runtime()
    :ok = Invitation.validate_overlap!(rt, modules)
    Operations.validate_overlap!(rt, modules)
  end

  @doc """
  Runs a lifecycle callback until the first veto. Direct calls outside managed
  transactions retain legacy-only actions. Native checks need no transaction.
  """
  @spec run_hooks(atom(), list()) :: :ok | {:error, term()}
  def run_hooks(:before_invite_member, [%Scope{account: nil}, _, _] = args),
    do: run_legacy(hooks(), :before_invite_member, args)

  def run_hooks(:before_invite_member, [scope, _, _] = args) do
    with {:ok, _} <- check_invitation(scope, args), do: :ok
  end

  def run_hooks(callback, [%Scope{account: nil}, _] = args)
      when callback in [:before_unlock_member, :before_delete_member, :after_delete_member],
      do: run_legacy(hooks(), callback, args)

  def run_hooks(callback, args), do: run_operation(callback, args, args)

  @doc "Passes locked grants only to native member handlers."
  @spec run_member_hooks(atom(), Scope.t(), Scope.t(), AccountUser.t()) :: :ok | {:error, term()}
  def run_member_hooks(callback, scope, locked_scope, member) do
    run_operation(callback, [scope, member], [locked_scope, member])
  end

  defp run_operation(callback, args, native_args) do
    modules = hooks()
    rt = GoodBase.Hooks.runtime()

    if Operations.enabled?(rt, callback) do
      :ok = Operations.validate_overlap!(rt, modules)

      with :ok <- Operations.retire(rt, callback, native_args),
           :ok <- run_legacy(modules, callback, args) do
        Operations.dispatch(rt, callback, native_args)
      end
    else
      run_legacy(modules, callback, args)
    end
  end

  @doc "Checks native guards with locked grants. Only explicit vetoes pass through the mapper."
  @spec check_invitation(Scope.t(), list()) :: {:ok, Invitation.snapshot()} | {:error, term()}
  @spec check_invitation(Scope.t(), list(), (term() -> term())) ::
          {:ok, Invitation.snapshot()} | {:error, term()}
  def check_invitation(native_scope, args, veto \\ &Function.identity/1) do
    modules = hooks()
    rt = GoodBase.Hooks.runtime()
    :ok = Invitation.validate_overlap!(rt, modules)

    case run_legacy(modules, :before_invite_member, args) do
      :ok -> Invitation.check(rt, native_scope, veto)
      {:error, reason} -> {:error, veto.(reason)}
    end
  end

  defp run_legacy(modules, callback, args) do
    Enum.reduce_while(modules, :ok, fn hook, :ok ->
      case apply(hook, callback, args) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end
end
