defmodule BotArmyGtd.InboxItemStoreBehaviour do
  @moduledoc """
  Behaviour definition for inbox item storage.

  Allows different implementations (real database, mock) to be swapped via configuration.
  """

  @callback create(payload :: map()) :: {:ok, map()} | {:error, atom()}

  # Claiming is what makes one inbox item one task. The parse fan-out is a
  # property of the subject, not of this store, so the store is where the
  # duplicate has to be refused.
  @callback claim_for_parse(item_id :: String.t()) ::
              {:ok, map()} | {:error, :already_claimed | :not_found | :database_error}
  @callback reopen(item_id :: String.t()) :: {:ok, map()} | {:error, atom()}
  @callback mark_processed(item_id :: String.t()) :: {:ok, map()} | {:error, atom()}
  @callback mark_discarded(item_id :: String.t()) :: {:ok, map()} | {:error, atom()}
  @callback get(tenant_id :: String.t(), item_id :: String.t()) :: {:ok, map()} | {:error, atom()}
  @callback list_pending(tenant_id :: String.t()) :: {:ok, list(map())}
  @callback list_all(tenant_id :: String.t()) :: {:ok, list(map())}
  @callback clear() :: :ok
end
