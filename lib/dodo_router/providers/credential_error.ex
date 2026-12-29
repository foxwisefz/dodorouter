defmodule DodoRouter.Providers.CredentialError do
  @moduledoc "Safe diagnostics for connection saves. Never log credentials, changesets or upstream bodies."
  require Logger

  def report(reason) do
    {stage, status, code, message} = classify(reason)

    Logger.warning(
      "Provider connection save failed stage=#{stage} status=#{status} reason=#{code}"
    )

    message
  end

  defp classify({:secret_storage_failed, {kind, status, body}})
       when kind in [:http_error, :folder_create_failed] and is_integer(status) do
    cond do
      status in [401, 403] and expired?(body) ->
        {:storage, status, :expired,
         "DodoRouter’s storage token expired. Ask the server administrator to renew it before retrying."}

      status in [401, 403] ->
        {:storage, status, :denied,
         "The storage service denied access. Ask the server administrator to check storage permissions."}

      true ->
        {:storage, status, :rejected,
         "The storage service rejected the save. Contact the server administrator."}
    end
  end

  defp classify({:secret_storage_failed, :not_configured}),
    do:
      {:storage, :none, :not_configured,
       "Credential storage is not configured. Contact the server administrator."}

  defp classify({:secret_storage_failed, _}),
    do:
      {:storage, :none, :failed,
       "Could not save this connection in credential storage. Try again later."}

  defp classify(%Ecto.Changeset{errors: errors}) do
    if Enum.any?(errors, fn {_, {_, opts}} ->
         opts[:constraint_name] == "provider_keys_user_id_provider_label_index"
       end) do
      {:database, :none, :duplicate_label,
       "A connection already has that label. Rename it or choose another label before retrying."}
    else
      {:database, :none, :invalid,
       "Could not save the connection details. Check the provider and label."}
    end
  end

  defp classify(_),
    do: {:unknown, :none, :failed, "Could not save the connection. Please try again."}

  defp expired?(body) when is_map(body), do: Enum.any?(Map.values(body), &expired?/1)
  defp expired?(text) when is_binary(text), do: String.contains?(String.downcase(text), "expired")
  defp expired?(_), do: false
end
