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
  without aliases and directives. Any other query is executed as usual.

  Versions of this query differ between GraphQL clients, so the cached response includes
  all the fields they may select, and may have optional fields (such as descriptions) which
  were not requested. A query which selects anything else (such as `__typename`) is not
  answered from the cache.

  GraphiQL does not send the `operationName` parameter, so it is not required.
  """
  import Plug.Conn

  alias Absinthe.Blueprint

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

  # The selections included in the cached response. The type reference is deeper than in any known client.
  @cached_root_type %{"kind" => %{}, "name" => %{}}
  @cached_type_ref Enum.reduce(1..12, @cached_root_type, fn _, of_type ->
                     Map.put(@cached_root_type, "ofType", of_type)
                   end)
  @cached_input_value Map.merge(@deprecation, %{
                        "name" => %{},
                        "description" => %{},
                        "type" => @cached_type_ref,
                        "defaultValue" => %{}
                      })
  @cached_selections %{
    "__schema" => %{
      "description" => %{},
      "queryType" => @cached_root_type,
      "mutationType" => @cached_root_type,
      "subscriptionType" => @cached_root_type,
      "types" => %{
        "kind" => %{},
        "name" => %{},
        "description" => %{},
        "isOneOf" => %{},
        "fields" =>
          Map.merge(@deprecation, %{
            "name" => %{},
            "description" => %{},
            "args" => @cached_input_value,
            "type" => @cached_type_ref
          }),
        "inputFields" => @cached_input_value,
        "interfaces" => @cached_type_ref,
        "enumValues" => Map.merge(@deprecation, %{"name" => %{}, "description" => %{}}),
        "possibleTypes" => @cached_type_ref
      },
      "directives" => %{
        "name" => %{},
        "description" => %{},
        "locations" => %{},
        "isRepeatable" => %{},
        "args" => @cached_input_value
      }
    }
  }

  # Absinthe does not support this field (it has two spellings in different clients), so executing a query with
  # it returns an error. Clients which request it get the cached schema without it instead.
  @unsupported_fields ["specifiedByURL", "specifiedByUrl"]

  @fields_with_deprecated ["fields", "enumValues", "inputFields", "args"]

  render_selections = fn selections, render ->
    Enum.map_join(selections, " ", fn {name, children} ->
      arguments = if name in @fields_with_deprecated, do: "(includeDeprecated: true)", else: ""
      children = if children == %{}, do: "", else: " { #{render.(children, render)} }"
      name <> arguments <> children
    end)
  end

  @introspection_json "query #{@operation_name} { #{render_selections.(@cached_selections, render_selections)} }"
                      |> Absinthe.run(BlockScoutWeb.GraphQL.Schema)
                      |> (case do
                            {:ok, %{data: _} = result} when not is_map_key(result, :errors) ->
                              Utils.JSON.encode!(result)

                            _ ->
                              raise "Failed to introspect schema"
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
         {:ok, %{input: %Document{definitions: definitions}}} <-
           Parse.run(%Blueprint{input: query}, token_limit: @token_limit),
         {[%OperationDefinition{operation: :query, name: @operation_name, directives: []} = operation], fragments} <-
           Enum.split_with(definitions, &is_struct(&1, OperationDefinition)),
         true <- Enum.all?(fragments, &is_struct(&1, Fragment)),
         [%Field{name: "__schema"}] <- operation.selection_set.selections do
      fragments_by_name = Map.new(fragments, &{&1.name, &1})

      [operation | fragments] |> Enum.flat_map(&selected_nodes/1) |> Enum.all?(&standard_selection?/1) and
        selected?(@required_selections, selections(operation), fragments_by_name) and
        cached?(selections(operation), @cached_selections, fragments_by_name)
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

  # Checks that the cached response includes all the selected fields
  defp cached?(selections, cached_selections, fragments) do
    {fields, _} = expand_fragments(selections, fragments)

    fields
    |> Enum.group_by(& &1.name)
    |> Enum.all?(fn {name, fields} ->
      case cached_selections do
        %{^name => cached_children} -> cached?(Enum.flat_map(fields, &selections/1), cached_children, fragments)
        _ -> name in @unsupported_fields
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
