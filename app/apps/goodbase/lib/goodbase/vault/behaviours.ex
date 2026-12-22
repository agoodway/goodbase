defmodule GoodBase.Vault.Source do
  @moduledoc """
  Declares vault namespaces. Register an optional app's source under
  `config :goodbase, :extra_vault_sources`, a user app's under
  `config :goodbase, GoodBase.Vault, sources: [...]`, and a plugin's as the
  `module` of a `:vault_namespace` registration.
  """

  @doc "The namespaces this source declares. See `GoodBase.Vault.Namespace`."
  @callback namespaces() :: [GoodBase.Vault.Namespace.spec()]
end

defmodule GoodBase.Vault.Cipher do
  @moduledoc """
  Encrypts and decrypts with one key. The vault frames the result with the
  key's tag (`GoodBase.Vault.Tag`), so a cipher sees only its own bytes.
  `opts` always hold `:tag` and `:namespace`, which a cipher should bind as
  additional authenticated data when it supports it. Return `:error` on any
  failure, with no detail that could leak key material or plain text.
  """

  @callback encrypt(plaintext :: binary(), opts :: keyword()) :: {:ok, binary()} | :error
  @callback decrypt(body :: binary(), opts :: keyword()) :: {:ok, binary()} | :error
end

defmodule GoodBase.Vault.KeySource do
  @moduledoc """
  Supplies a namespace's keys from somewhere other than env vars and config,
  such as a KMS-wrapped data key. The vault calls `fetch/2` once per boot or
  `GoodBase.Vault.reload/0`, never per value.

  Return every key the source has; the vault marks the first `:active` key
  as active only when no earlier source supplied one. Return `:unset` when
  the source has nothing configured, and `{:error, message}` when it is
  configured but broken. The message must not contain key material.
  """

  @callback fetch(GoodBase.Vault.Namespace.t(), opts :: keyword()) ::
              {:ok, [GoodBase.Vault.Key.t()]} | :unset | {:error, String.t()}
end

defmodule GoodBase.Vault.KMS do
  @moduledoc """
  Unwraps a data key for the envelope key source. Core ships only this
  behaviour; KMS adapters live in plugins or user apps. `context` carries
  `namespace` and any options the host configured.
  """

  @callback unwrap(wrapped :: binary(), context :: map()) ::
              {:ok, <<_::256>>} | {:error, term()}
end

defmodule GoodBase.Vault.Reencryptor do
  @moduledoc """
  Re-encrypts a namespace's values that live outside the Ecto schemas the
  generic engine walks. Write only values whose tag is not the active key's,
  compare-and-set each write so a concurrent update wins, and return the
  number of values rewritten. A second run must rewrite nothing.
  """

  @callback reencrypt(GoodBase.Vault.Namespace.t(), batch_size :: pos_integer()) ::
              {:ok, non_neg_integer()} | {:error, term()}
end
