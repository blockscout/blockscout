# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.SmartContract.VerificationLimits do
  @moduledoc """
  Limits the size of the smart contracts submitted for verification and stored in the database.

  A match with the deployed bytecode doesn't limit the size of the source code and of the ABI:
  comments and unused events or errors don't change the bytecode.

  The limits are set in the config of this module:
  - `max_source_size` - the maximum total size of the source code of a contract, in bytes.
  - `max_abi_entries` - the maximum number of ABI entries.
  - `max_abi_size` - the maximum size of the ABI encoded as JSON, in bytes.
  - `max_queue_size` - the maximum total size of the unfinished verification jobs, in bytes,
    see `Explorer.SmartContract.VerificationQueue`.
  """

  @type reason :: :source_too_large | :abi_too_large | :queue_full

  # How many times a JSON can exceed the source size limit because of the escaping
  @max_escaping_overhead 2

  @doc """
  Checks the size of the data submitted for verification, before it is processed.

  ## Parameters
  - `payload`: Any term holding the submitted data. A text exceeding the limit is measured
    without the JSON escaping if it is a valid JSON, such as a standard JSON input. Only
    the strings of a decoded JSON are counted, so the size of the submitted data itself
    can't exceed the limit more than twice: escaping doesn't take up more in a source code.

  ## Returns
  - `:ok` or `{:error, :source_too_large}`
  """
  @spec check_payload(term()) :: :ok | {:error, :source_too_large}
  def check_payload(payload) do
    limit = limit(:max_source_size)
    size = payload_size(payload)

    cond do
      size <= limit -> :ok
      size > limit * @max_escaping_overhead -> {:error, :source_too_large}
      payload |> unescape(limit) |> payload_size() <= limit -> :ok
      true -> {:error, :source_too_large}
    end
  end

  @doc """
  Checks the total size of uploaded files, without reading them.

  ## Parameters
  - `files`: The list of `Plug.Upload` structs. Other elements are ignored.

  ## Returns
  - `:ok` or `{:error, :source_too_large}`
  """
  @spec check_files([Plug.Upload.t() | term()]) :: :ok | {:error, :source_too_large}
  # sobelow_skip ["Traversal.FileModule"]
  def check_files(files) do
    size =
      files
      |> Enum.map(fn
        %Plug.Upload{path: path} -> File.stat!(path).size
        _ -> 0
      end)
      |> Enum.sum()

    if size <= limit(:max_source_size), do: :ok, else: {:error, :source_too_large}
  end

  @doc """
  Checks the size of a verified contract before it is stored.

  ## Parameters
  - `attrs`: The attributes of the smart contract, as passed to
    `Explorer.Chain.SmartContract.create_or_update_smart_contract/3`.

  ## Returns
  - `:ok`, `{:error, :source_too_large}` or `{:error, :abi_too_large}`
  """
  @spec check_contract(map()) :: :ok | {:error, :source_too_large | :abi_too_large}
  def check_contract(attrs) do
    source = {attrs[:contract_source_code], attrs[:secondary_sources], attrs[:compiler_settings]}

    cond do
      payload_size(source) > limit(:max_source_size) -> {:error, :source_too_large}
      abi_too_large?(attrs[:abi]) -> {:error, :abi_too_large}
      true -> :ok
    end
  end

  @doc """
  Returns the total size of the texts in the term, in bytes. Structs are skipped.
  """
  @spec payload_size(term()) :: non_neg_integer()
  def payload_size(term) when is_binary(term), do: byte_size(term)
  def payload_size(term) when is_struct(term), do: 0
  def payload_size(term) when is_tuple(term), do: term |> Tuple.to_list() |> payload_size()

  def payload_size(term) when is_list(term) or is_map(term),
    do: Enum.reduce(term, 0, fn element, size -> size + payload_size(element) end)

  def payload_size(_term), do: 0

  @doc """
  Returns the configured limit.
  """
  @spec limit(:max_source_size | :max_abi_entries | :max_abi_size | :max_queue_size) :: non_neg_integer()
  def limit(name), do: :explorer |> Application.fetch_env!(__MODULE__) |> Keyword.fetch!(name)

  @doc """
  Returns the message to report to the user.
  """
  @spec error_message(reason()) :: String.t()
  def error_message(:source_too_large),
    do: "Smart-contract source code is too large, the maximum size is #{limit(:max_source_size)} bytes."

  def error_message(:abi_too_large),
    do:
      "Smart-contract ABI is too large, the maximum size is #{limit(:max_abi_entries)} entries and " <>
        "#{limit(:max_abi_size)} bytes."

  def error_message(:queue_full),
    do: "Too many smart-contract verification requests are being processed, please try again later."

  defp unescape(term, limit) when is_binary(term) and byte_size(term) > limit do
    case Utils.JSON.decode(term) do
      {:ok, decoded} -> decoded
      _ -> term
    end
  end

  defp unescape(term, _limit) when is_struct(term), do: term
  defp unescape(term, limit) when is_tuple(term), do: term |> Tuple.to_list() |> unescape(limit)
  defp unescape(term, limit) when is_map(term), do: Map.new(term, fn {key, value} -> {key, unescape(value, limit)} end)
  defp unescape(term, limit) when is_list(term), do: Enum.map(term, &unescape(&1, limit))
  defp unescape(term, _limit), do: term

  defp abi_too_large?(abi) when is_list(abi) do
    length(abi) > limit(:max_abi_entries) or byte_size(Utils.JSON.encode!(abi)) > limit(:max_abi_size)
  end

  defp abi_too_large?(_abi), do: false
end
