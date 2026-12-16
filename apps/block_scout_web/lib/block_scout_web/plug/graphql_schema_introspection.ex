# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Plug.GraphQLSchemaIntrospection do
  @moduledoc """
  A plug that handles GraphQL introspection queries by returning a pre-computed
  schema.

  This plug intercepts GraphQL introspection queries and returns a cached JSON
  response of the schema, avoiding the need to recompute the introspection
  result for each request.

  The cached response is returned only for the standard introspection query: the single
  operation of the document is named `IntrospectionQuery` and selects the whole schema
  without aliases and directives. Versions of this query differ between GraphQL clients,
  so a few optional fields (such as descriptions) are not compared with the cached
  response. Any other query is executed as usual.

  GraphiQL does not send the `operationName` parameter, so it is not required.
  """
  import Plug.Conn

  alias Absinthe.Language.{
    Argument,
    BooleanValue,
    Document,
    Field,
    Fragment,
    FragmentSpread,
    OperationDefinition
  }

  alias Absinthe.Phase.Parse
  alias Absinthe.Schema

  @operation_name "IntrospectionQuery"

  # The standard query has less than 300 tokens
  @token_limit 1_000

  # The selections which all versions of the standard introspection query have in common
  @named_type %{"name" => %{}}
  @type_ref %{"kind" => %{}, "name" => %{}, "ofType" => %{"kind" => %{}, "name" => %{}}}
  @input_value %{"name" => %{}, "type" => @type_ref, "defaultValue" => %{}}
  @deprecation %{"isDeprecated" => %{}, "deprecationReason" => %{}}
  @required_selections %{
    "__schema" => %{
      "queryType" => @named_type,
      "mutationType" => @named_type,
      "types" => %{
        "kind" => %{},
        "name" => %{},
        "fields" => Map.merge(@deprecation, %{"name" => %{}, "args" => @input_value, "type" => @type_ref}),
        "inputFields" => @input_value,
        "interfaces" => @type_ref,
        "enumValues" => Map.put(@deprecation, "name", %{}),
        "possibleTypes" => @type_ref
      },
      "directives" => %{"name" => %{}, "locations" => %{}, "args" => @input_value}
    }
  }

  @introspection_json BlockScoutWeb.GraphQL.Schema
                      |> Schema.introspect()
                      |> (case do
                            {:ok, data} -> Utils.JSON.encode!(data)
                            {:error, _} -> raise "Failed to introspect schema"
                          end)

  def init(opts), do: opts

  def call(conn, _opts) do
    if introspection_query?(conn.params) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, @introspection_json)
      |> halt()
    else
      conn
    end
  end

  defp introspection_query?(%{"operationName" => name}) when name not in [nil, "", @operation_name], do: false

  # The name is searched for first to parse only the queries which may match
  defp introspection_query?(%{"query" => query}) when is_binary(query) do
    with true <- String.contains?(query, @operation_name),
         {:ok, %{input: %Document{definitions: definitions}}} <- Parse.run(query, token_limit: @token_limit),
         {[%OperationDefinition{operation: :query, name: @operation_name, directives: []} = operation], fragments} <-
           Enum.split_with(definitions, &is_struct(&1, OperationDefinition)),
         true <- Enum.all?(fragments, &is_struct(&1, Fragment)),
         [%Field{name: "__schema"}] <- operation.selection_set.selections do
      fragments_by_name = Map.new(fragments, &{&1.name, &1})

      [operation | fragments] |> Enum.flat_map(&selected_nodes/1) |> Enum.all?(&standard_selection?/1) and
        selected?(@required_selections, selections(operation), fragments_by_name)
    else
      _ -> false
    end
  end

  defp introspection_query?(_params), do: false

  defp selections(%{selection_set: %{selections: selections}}), do: selections
  defp selections(_node), do: []

  defp selected_nodes(node), do: node |> selections() |> Enum.flat_map(&[&1 | selected_nodes(&1)])

  # The cached response includes deprecated fields and enum values
  defp standard_selection?(%Field{alias: nil, directives: [], name: name, arguments: arguments}) do
    Enum.all?(arguments, &match?(%Argument{name: "includeDeprecated", value: %BooleanValue{value: true}}, &1)) and
      (name not in ["fields", "enumValues"] or arguments != [])
  end

  defp standard_selection?(%FragmentSpread{directives: []}), do: true
  defp standard_selection?(_node), do: false

  # Checks that the required fields are selected at their places
  defp selected?(required, selections, fragments) do
    {fields, _} = expand_fragments(selections, fragments)

    Enum.all?(required, fn {name, required_children} ->
      case Enum.filter(fields, &(&1.name == name)) do
        [] -> false
        matching_fields -> selected?(required_children, Enum.flat_map(matching_fields, &selections/1), fragments)
      end
    end)
  end

  # Each fragment is expanded at most once, so fragments which refer to each other are not a problem
  defp expand_fragments(selections, fragments) do
    Enum.flat_map_reduce(selections, fragments, fn
      %FragmentSpread{name: name}, remaining_fragments ->
        {fragment, remaining_fragments} = Map.pop(remaining_fragments, name)
        fragment |> selections() |> expand_fragments(remaining_fragments)

      field, remaining_fragments ->
        {[field], remaining_fragments}
    end)
  end
end
