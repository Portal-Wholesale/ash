# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.EmbeddableType.Impl do
  @moduledoc false
  # The callbacks every embedded resource implements, written once and taking the
  # resource as the first argument. `Ash.EmbeddableType` generates one-line
  # delegations to these instead of a full copy of each body per resource.

  alias Ash.EmbeddableType.ShadowDomain

  @include_source_by_default Application.compile_env(
                               :ash,
                               :include_embedded_source_by_default?,
                               true
                             )

  def cast_atomic(module, value, constraints) do
    with :ok <- check_atomic(module, value, constraints) do
      case cast_input(module, value, constraints) do
        {:ok, value} ->
          {:atomic, value}

        {:error, error} ->
          {:error, error}
      end
    end
  end

  def cast_input(module, %{__struct__: module} = input, _constraints), do: {:ok, input}

  def cast_input(module, value, constraints) when is_map(value) do
    action =
      constraints[:create_action] ||
        Ash.Resource.Info.primary_action!(module, :create).name

    module
    |> Ash.Changeset.new()
    |> Ash.EmbeddableType.copy_source(constraints)
    |> Ash.Changeset.for_create(action, value,
      domain: ShadowDomain,
      skip_unknown_inputs: skip_unknown_inputs(module, constraints)
    )
    |> Ash.create()
    |> case do
      {:ok, result} ->
        {:ok, result}

      {:error, error} ->
        {:error, Ash.EmbeddableType.handle_errors(error)}
    end
  end

  def cast_input(_module, nil, _), do: {:ok, nil}

  def cast_input(_module, _, _), do: :error

  def cast_input_array(module, value, constraints) when is_list(value) do
    action =
      case constraints[:create_action] do
        nil ->
          Ash.Resource.Info.primary_action!(module, :create)

        action ->
          Ash.Resource.Info.action(module, action)
      end

    {structs, values} =
      value
      |> Stream.with_index()
      |> Enum.split_with(&is_struct(elem(&1, 0), module))

    if Enum.empty?(values) do
      {:ok, Enum.map(structs, &elem(&1, 0))}
    else
      skip_unknown_inputs = List.wrap(constraints[:skip_unknown_inputs])

      # This is a simplified, tight-loop version of resource creation
      if Enum.empty?(action.changes) &&
           Enum.empty?(Ash.Resource.Info.changes(module, action.type)) &&
           Enum.empty?(Ash.Resource.Info.validations(module, action.type)) &&
           Enum.empty?(Ash.Resource.Info.notifiers(module)) &&
           Enum.empty?(Ash.Resource.Info.authorizers(module)) &&
           Enum.empty?(Ash.Resource.Info.relationships(module)) do
        has_structs? = not Enum.empty?(structs)

        attributes = Ash.Resource.Info.attributes(module)

        _base =
          attributes
          |> Enum.filter(&(not is_nil(&1.default) && &1.match_other_defaults?))
          |> Enum.reduce(struct(module), fn attribute, acc ->
            value =
              case attribute.default do
                {mod, func, args} -> apply(mod, func, args)
                function when is_function(function, 0) -> function.()
                value -> value
              end

            Map.put(acc, attribute.name, value)
          end)

        Enum.reduce_while(values, {:ok, []}, fn {value, index}, {:ok, results} ->
          base =
            attributes
            |> Enum.filter(&(not is_nil(&1.default) && !&1.match_other_defaults?))
            |> Enum.reduce(struct(module), fn attribute, acc ->
              value =
                case attribute.default do
                  {mod, func, args} -> apply(mod, func, args)
                  function when is_function(function, 0) -> function.()
                  value -> value
                end

              Map.put(acc, attribute.name, value)
            end)

          Enum.reduce_while(value, {:ok, index, base}, fn {key, value}, {:ok, index, acc} ->
            case Ash.Resource.Info.attribute(module, key) do
              nil ->
                {:cont, {:ok, index, acc}}

              attribute ->
                if attribute.name in action.accept do
                  with value <- Ash.Type.Helpers.handle_indexed_maps(attribute.type, value),
                       {:ok, casted} <-
                         Ash.Type.cast_input(attribute.type, value, attribute.constraints),
                       {:ok, casted} <-
                         Ash.Type.apply_constraints(
                           attribute.type,
                           casted,
                           attribute.constraints
                         ) do
                    {:cont, {:ok, index, Map.put(acc, attribute.name, casted)}}
                  else
                    {:error, error} ->
                      errors =
                        error
                        |> Ash.Helpers.flatten_preserving_keywords()
                        |> Enum.flat_map(fn
                          error when is_exception(error) ->
                            [
                              Ash.Error.set_path(
                                Ash.Error.to_ash_error(error),
                                attribute.name
                              )
                            ]

                          message ->
                            # Match changeset casting while retaining nested field/path metadata.
                            message
                            |> Ash.Type.Helpers.error_to_exception_opts(attribute)
                            |> Enum.map(fn opts ->
                              Ash.Error.Changes.InvalidAttribute.exception(
                                value: value,
                                field: opts[:field],
                                message: opts[:message],
                                vars: opts
                              )
                              |> Ash.Error.set_path(opts[:path] || [])
                            end)
                        end)

                      {:halt, {:error, index, errors}}
                  end
                else
                  if Enum.any?(skip_unknown_inputs, &(&1 == :* || &1 == key)) do
                    {:cont, {:ok, index, acc}}
                  else
                    {:halt,
                     {:error, index,
                      Ash.Error.Invalid.NoSuchInput.exception(
                        resource: module,
                        action: action.name,
                        input: key,
                        inputs: Ash.Resource.Info.action_inputs(module, action.name)
                      )}}
                  end
                end
            end
          end)
          |> case do
            {:ok, index, result} ->
              attributes
              |> Stream.filter(
                &(&1.name in action.accept && &1.name not in action.allow_nil_input &&
                    (&1.allow_nil? == false || &1.name in action.require_attributes))
              )
              |> Enum.reduce_while({:ok, result}, fn attr, {:ok, result} ->
                if is_nil(Map.get(result, attr.name)) do
                  {:halt,
                   {:error,
                    Ash.Error.Changes.Required.exception(
                      resource: module,
                      field: attr.name,
                      type: :attribute
                    )}}
                else
                  {:cont, {:ok, result}}
                end
              end)
              |> case do
                {:ok, result} ->
                  if has_structs? do
                    {:cont, {:ok, [{result, index} | results]}}
                  else
                    {:cont, {:ok, [result | results]}}
                  end

                {:error, error} ->
                  {:halt, {:error, index, error}}
              end

            {:error, index, error} ->
              {:halt, {:error, index, error}}
          end
        end)
        |> case do
          {:ok, values} ->
            if has_structs? do
              values =
                values
                |> Enum.sort_by(&elem(&1, 1))
                |> Enum.map(&elem(&1, 0))

              Enum.reduce(structs, {:ok, values}, fn {struct, index}, {:ok, values} ->
                {:ok, List.insert_at(values, index, struct)}
              end)
            else
              {:ok, Enum.reverse(values)}
            end

          {:error, index, error} ->
            {:error, Ash.Error.set_path(Ash.Error.to_ash_error(error), index)}
        end
      else
        {context, opts} =
          case constraints[:__source__] do
            %Ash.Changeset{context: context} = source ->
              embedded_context =
                context
                |> Map.take([:shared])
                |> Map.put(:__source__, source)

              {embedded_context,
               Ash.Context.to_opts(
                 Map.take(context[:private] || %{}, [:actor, :tenant, :tracer, :authorize?])
               )}

            _ ->
              {%{}, []}
          end

        values
        |> Stream.map(&elem(&1, 0))
        |> Ash.bulk_create(
          module,
          action.name,
          Keyword.merge(opts,
            domain: ShadowDomain,
            context: context,
            sorted?: true,
            skip_unknown_inputs: skip_unknown_inputs(module, constraints),
            return_records?: true,
            return_errors?: true,
            batch_size: 1_000_000_000
          )
        )
        |> case do
          %{status: :success, records: records} when structs == [] ->
            {:ok, records}

          %{status: :success, records: records} ->
            Enum.reduce(structs, {:ok, records}, fn {struct, index}, {:ok, records} ->
              {:ok, List.insert_at(records, index, struct)}
            end)

          %{errors: errors} ->
            errors =
              Enum.map(errors, fn
                %Ash.Changeset{context: %{bulk_create: %{index: index}}, errors: errors} ->
                  Ash.Error.set_path(Ash.Error.to_ash_error(errors), index)

                other ->
                  Ash.Error.to_ash_error(other)
              end)

            {:error, Ash.Error.to_ash_error(errors)}
        end
      end
    end
  end

  def cast_input_array(_module, nil, _), do: {:ok, nil}

  def cast_input_array(_module, _, _), do: :error

  def cast_stored(module, value, constraints) when is_map(value) do
    cast_from_embedded(module, value, constraints)
  end

  def cast_stored(_module, nil, _), do: {:ok, nil}

  def cast_stored(_module, _other, _) do
    :error
  end

  def cast_from_embedded(module, value, constraints) when is_map(value) do
    module
    |> Ash.Resource.Info.attributes()
    |> Enum.reduce_while({:ok, struct(module)}, fn attr, {:ok, struct} ->
      with {:fetch, {:ok, value}} <- {:fetch, fetch_key(value, attr.source)},
           {:ok, casted} <- Ash.Type.cast_from_embedded(attr.type, value, attr.constraints) do
        {:cont, {:ok, Map.put(struct, attr.name, casted)}}
      else
        {:fetch, :error} ->
          {:cont, {:ok, struct}}

        other ->
          {:halt, Ash.Helpers.error_with_context(other, field: attr.name)}
      end
    end)
    |> case do
      {:ok, casted} ->
        case constraints[:load] do
          empty when empty in [nil, []] ->
            {:ok, casted}

          load ->
            action =
              constraints[:read_action] ||
                Ash.Resource.Info.primary_action!(module, :read).name

            module
            |> Ash.DataLayer.Simple.set_data([casted])
            |> Ash.Query.load(load)
            |> Ash.Query.for_read(action, %{}, domain: ShadowDomain)
            |> Ash.read()
            |> case do
              {:ok, [casted]} ->
                {:ok, casted}

              {:error, errors} ->
                {:error, Ash.EmbeddableType.handle_errors(errors)}
            end
        end

      other ->
        other
    end
  end

  def cast_from_embedded(_module, nil, _), do: {:ok, nil}

  def cast_from_embedded(_module, _other, _) do
    :error
  end

  def fetch_key(map, atom) do
    case Map.fetch(map, atom) do
      {:ok, value} ->
        {:ok, value}

      :error ->
        Map.fetch(map, to_string(atom))
    end
  end

  def dump_to_native(module, value, embed_nil_values?) when is_map(value) do
    attributes = Ash.Resource.Info.attributes(module)

    Enum.reduce_while(attributes, {:ok, %{}}, fn attribute, {:ok, acc} ->
      case Map.fetch(value, attribute.name) do
        :error ->
          {:cont, {:ok, acc}}

        {:ok, value} ->
          value =
            case value do
              %Ash.ForbiddenField{original_value: original_value} ->
                original_value

              other ->
                other
            end

          case Ash.Type.dump_to_embedded(
                 attribute.type,
                 value,
                 Map.get(attribute, :constraints) || []
               ) do
            {:ok, nil} when not embed_nil_values? ->
              {:cont, {:ok, acc}}

            {:ok, dumped} ->
              {:cont, {:ok, Map.put(acc, attribute.source, dumped)}}

            error ->
              {:halt, Ash.Helpers.error_with_context(error, field: attribute.name)}
          end
      end
    end)
  end

  def dump_to_native(_module, nil, _), do: {:ok, nil}
  def dump_to_native(_module, _, _), do: :error

  def constraints do
    Ash.EmbeddableType.embedded_resource_array_constraints()
    |> Keyword.take([
      :load,
      :create_action,
      :destroy_action,
      :update_action,
      :domain,
      :__source__
    ])
    |> Keyword.put(:skip_unknown_inputs,
      type: {:wrap_list, {:or, [:atom, :string]}},
      doc:
        "A list of unknown inputs to skip when casting the embed, or `:*` to skip all unknown inputs. For a list of embeds, set it in the `items` constraints."
    )
    |> Keyword.put(:on_update,
      type: {:one_of, [:update, :replace, :update_on_match]},
      default: :update_on_match,
      doc:
        "Whether or not setting the value should update the existing value, replace it, or update it if the primary key's match. If there is no primary key, `update_on_match` is the same as `replace`."
    )
  end

  def apply_constraints(_module, nil, _), do: {:ok, nil}

  def apply_constraints(_module, term, constraints) do
    Ash.load(term, constraints[:load] || [], lazy?: true, domain: ShadowDomain)
  end

  def handle_change(_module, nil, new_value, _constraints) do
    {:ok, new_value}
  end

  def handle_change(module, old_value, nil, constraints) do
    action =
      constraints[:destroy_action] ||
        Ash.Resource.Info.primary_action!(module, :destroy).name

    old_value
    |> Ash.Changeset.new()
    |> Ash.EmbeddableType.copy_source(constraints)
    |> Ash.Changeset.for_destroy(action, %{}, domain: ShadowDomain)
    |> Ash.destroy()
    |> case do
      :ok -> {:ok, nil}
      {:error, error} -> {:error, Ash.EmbeddableType.handle_errors(error)}
    end
  end

  def handle_change(module, old_value, new_value, constraints) do
    pkey_fields = Ash.Resource.Info.primary_key(module)

    if constraints[:on_update] == :replace || Enum.empty?(pkey_fields) ||
         Enum.all?(pkey_fields, fn pkey_field ->
           !Ash.Resource.Info.attribute(module, pkey_field).public?
         end) do
      {:ok, new_value}
    else
      pkey = Map.take(old_value, pkey_fields)

      if Map.take(new_value, pkey_fields) == pkey do
        {:ok, new_value}
      else
        action =
          constraints[:destroy_action] ||
            Ash.Resource.Info.primary_action!(module, :destroy).name

        old_value
        |> Ash.Changeset.new()
        |> Ash.EmbeddableType.copy_source(constraints)
        |> Ash.Changeset.for_destroy(action, %{}, domain: ShadowDomain)
        |> Ash.destroy()
        |> case do
          :ok ->
            {:ok, new_value}

          {:error, error} ->
            {:error, Ash.EmbeddableType.handle_errors(error)}
        end
      end
    end
  end

  defp skip_unknown_inputs(module, constraints) do
    case Keyword.fetch(constraints, :__union_tag__) do
      {:ok, union_tag} when is_atom(union_tag) ->
        [union_tag, to_string(union_tag)]

      {:ok, union_tag} ->
        List.wrap(union_tag)

      _ ->
        []
    end
    |> Enum.concat(Enum.flat_map(Ash.Resource.Info.primary_key(module), &[&1, to_string(&1)]))
    |> Enum.concat(List.wrap(constraints[:skip_unknown_inputs]))
    |> Enum.concat(List.wrap(constraints[:items][:skip_unknown_inputs]))
  end

  def prepare_change(module, old_value, "", constraints) do
    prepare_change(module, old_value, nil, constraints)
  end

  def prepare_change(_module, _old_value, nil, _constraints) do
    {:ok, nil}
  end

  def prepare_change(module, _old_value, %{__struct__: module} = new_value, _constraints) do
    {:ok, new_value}
  end

  def prepare_change(_module, nil, new_value, _constraints) do
    {:ok, new_value}
  end

  def prepare_change(module, old_value, new_uncasted_value, constraints) do
    if constraints[:on_update] == :replace do
      {:ok, new_uncasted_value}
    else
      pkey_fields = Ash.Resource.Info.primary_key(module)

      if Enum.empty?(pkey_fields) ||
           Enum.all?(pkey_fields, fn pkey_field ->
             !Ash.Resource.Info.attribute(module, pkey_field).public?
           end) do
        action =
          constraints[:update_action] ||
            Ash.Resource.Info.primary_action!(module, :update).name

        old_value
        |> Ash.Changeset.new()
        |> Ash.EmbeddableType.copy_source(constraints)
        |> Ash.Changeset.for_update(action, new_uncasted_value,
          domain: ShadowDomain,
          skip_unknown_inputs: skip_unknown_inputs(module, constraints)
        )
        |> Ash.update()
        |> case do
          {:ok, value} -> {:ok, value}
          {:error, error} -> {:error, Ash.EmbeddableType.handle_errors(error)}
        end
      else
        pkey =
          Enum.into(pkey_fields, %{}, fn pkey_field ->
            with {:ok, value} <- fetch_key(new_uncasted_value, pkey_field),
                 attribute <- Ash.Resource.Info.attribute(module, pkey_field),
                 {:ok, casted} <-
                   Ash.Type.cast_input(attribute.type, value, attribute.constraints) do
              {pkey_field, casted}
            else
              _ -> {pkey_field, :error}
            end
          end)

        if Enum.any?(Map.values(pkey), &(&1 == :error)) do
          {:ok, new_uncasted_value}
        else
          old_pkey = Map.take(old_value, pkey_fields)

          if old_pkey == pkey do
            action =
              constraints[:update_action] ||
                Ash.Resource.Info.primary_action!(module, :update).name

            old_value
            |> Ash.Changeset.new()
            |> Ash.EmbeddableType.copy_source(constraints)
            |> Ash.Changeset.for_update(action, new_uncasted_value,
              domain: ShadowDomain,
              skip_unknown_inputs: skip_unknown_inputs(module, constraints)
            )
            |> Ash.update()
            |> case do
              {:ok, value} -> {:ok, value}
              {:error, error} -> {:error, Ash.EmbeddableType.handle_errors(error)}
            end
          else
            {:ok, new_uncasted_value}
          end
        end
      end
    end
  end

  def cast_atomic_array(module, value, constraints) do
    with :ok <- check_atomic(module, value, constraints, true) do
      case cast_input_array(module, value, constraints) do
        {:ok, value} ->
          {:atomic, value}

        {:error, error} ->
          {:error, error}
      end
    end
  end

  def check_atomic(module, value, constraints, list? \\ false) do
    if Ash.Expr.expr?(value) do
      {:not_atomic,
       "Embedded attributes do not support atomic updates with expressions, only literal values."}
    else
      if list? do
        with true <- Enum.empty?(Ash.Resource.Info.primary_key(module)),
             :ok <- update_action_allows_atomics(module, constraints, value) do
          :ok
        else
          {:not_atomic, msg} ->
            {:not_atomic, msg}

          _ ->
            {:not_atomic,
             """
             Embedded attributes do not support atomic updates unless they have no primary key, or `constraints[:on_update]` is set to `:replace`, or the update action accepts all public attributes and has no changes.
             """}
        end
      else
        case update_action_allows_atomics(module, constraints, value) do
          :ok ->
            :ok

          {:not_atomic, msg} ->
            {:not_atomic, msg}
        end
      end
    end
  end

  def may_support_atomic_update?(module, constraints) do
    Enum.empty?(Ash.Resource.Info.primary_key(module)) ||
      constraints[:on_update] == :replace ||
      :ok == update_action_allows_atomics(module, constraints, nil)
  end

  defp update_action_allows_atomics(module, constraints, value) do
    if constraints[:on_update] == :replace do
      :ok
    else
      action =
        case constraints[:update_action] do
          nil -> Ash.Resource.Info.primary_action!(module, :update)
          action -> Ash.Resource.Info.action(module, action)
        end

      if Enum.empty?(action.changes) &&
           Enum.empty?(Ash.Resource.Info.changes(module, action.type)) &&
           Enum.empty?(Ash.Resource.Info.validations(module, action.type)) &&
           Enum.empty?(Ash.Resource.Info.notifiers(module)) &&
           Enum.empty?(Ash.Resource.Info.relationships(module)) do
        all_attrs =
          module
          |> Ash.Resource.Info.public_attributes()
          |> Enum.map(& &1.name)

        if Enum.all?(all_attrs, &(&1 in action.accept)) && has_all_attrs?(value, all_attrs) do
          :ok
        else
          :error
        end
      else
        :error
      end
      |> case do
        :ok ->
          :ok

        :error ->
          {:not_atomic,
           """
           Embedded attributes do not support atomic updates unless one of the following is true:

           - it has no primary key
           - `constraints[:on_update]` is set to `:replace`

           Or all of the following are true:

           - the update action accepts all public attributes and has no changes
           - there are no changes or validations on the action
           - there are no notifiers, or relationships defined on the resource             \"""}
           """}
      end
    end
  end

  defp has_all_attrs?(nil, _), do: true

  defp has_all_attrs?(value, all_attrs) when is_list(value) do
    Enum.all?(value, &has_all_attrs?(&1, all_attrs))
  end

  defp has_all_attrs?(value, all_attrs) when is_map(value) do
    Enum.all?(all_attrs, &(Map.has_key?(value, &1) || Map.has_key?(value, to_string(&1))))
  end

  defp has_all_attrs?(_, _), do: false

  @meta_keys [:__metadata__, :__meta__, :__lateral_join_source__, :__order__]

  def equal?(module, %{__struct__: module} = left, %{__struct__: module} = right) do
    module
    |> Ash.Resource.Info.attributes()
    |> Enum.all?(fn attribute ->
      Ash.Type.equal?(
        attribute.type,
        Map.get(left, attribute.name),
        Map.get(right, attribute.name),
        attribute.constraints
      )
    end)
  end

  def equal?(_module, left, right) when is_map(left) and is_map(right) do
    Map.drop(left, @meta_keys) == Map.drop(right, @meta_keys)
  end

  def equal?(_module, _left, _right), do: false

  def load(module, record, load, _constraints, %{domain: domain} = context) do
    opts = Ash.Context.to_opts(context, domain: domain)

    attribute_loads =
      module |> Ash.Resource.Info.public_attributes() |> Enum.map(& &1.name)

    load =
      case load do
        %Ash.Query{} ->
          Ash.Query.ensure_selected(load, attribute_loads)

        load_statement ->
          module |> Ash.Query.select(attribute_loads) |> Ash.Query.load(load_statement)
      end

    Ash.load(record, load, opts)
  end

  def merge_load(module, left, right, _constraints, context) do
    right = Ash.Query.load(module, right)

    module
    |> Ash.Query.new()
    |> Ash.Query.load(left)
    |> case do
      %{valid?: true} = left ->
        {:ok, Ash.Query.merge_query_load(left, right, context)}

      query ->
        {:error, Ash.Error.to_ash_error(query.errors)}
    end
  end

  def get_rewrites(module, merged_load, calculation, path, _) do
    merged_load = Ash.Query.load(module, merged_load)
    Ash.Actions.Read.Calculations.get_all_rewrites(merged_load, calculation, path)
  end

  def apply_constraints_array(module, term, constraints) do
    case find_duplicates(
           module,
           term,
           module |> Ash.Resource.Info.unique_keys()
         ) do
      nil ->
        if constraints[:sort] do
          query =
            module
            |> Ash.DataLayer.Simple.set_data(term)
            |> Ash.EmbeddableType.copy_source(constraints)
            |> Ash.Query.load(constraints[:load] || [])

          query =
            if constraints[:sort] do
              Ash.Query.sort(query, constraints[:sort])
            else
              query
            end

          case Ash.read(query, domain: ShadowDomain) do
            {:ok, result} ->
              case Ash.Type.list_constraint_errors(result, constraints) do
                [] ->
                  {:ok, result}

                errors ->
                  {:error, errors}
              end
          end
        else
          if constraints[:load] do
            query =
              module
              |> Ash.DataLayer.Simple.set_data(term)
              |> Ash.EmbeddableType.copy_source(constraints)
              |> Ash.Query.load(constraints[:load] || [])

            Ash.load(term, query, domain: ShadowDomain)
          else
            {:ok, term}
          end
        end

      %{type: type, keys: keys, nils_distinct?: nils_distinct?} ->
        type =
          case type do
            :primary_key -> "primary key"
            other -> to_string(other)
          end

        nils_distinct? =
          if nils_distinct? do
            " with `nil` values considered distinct"
          end

        {:error,
         message: "items must be unique on #{type} with keys %{keys}#{nils_distinct?}",
         keys: Enum.join(keys, ",")}
    end
  end

  defp find_duplicates(_module, [], _), do: nil
  defp find_duplicates(_module, [_item], _), do: nil

  defp find_duplicates(module, list, unique_key_configs) do
    Enum.find(unique_key_configs, fn unique_key_config ->
      unique_key = unique_key_config[:keys]
      attributes = Enum.map(unique_key, &Ash.Resource.Info.attribute(module, &1))

      if Enum.all?(attributes, &Ash.Type.simple_equality?(&1.type)) do
        list
        |> Enum.flat_map(fn item ->
          value =
            item
            |> Map.take(unique_key)
            |> Map.values()

          if unique_key_config.nils_distinct? && Enum.any?(value, &is_nil/1) do
            []
          else
            [value]
          end
        end)
        |> Enum.reduce_while({false, MapSet.new()}, fn item, {false, acc} ->
          if MapSet.member?(acc, item) do
            {:halt, {true, acc}}
          else
            {:cont, {false, MapSet.put(acc, item)}}
          end
        end)
        |> elem(0)
      else
        Enum.reduce_while(list, list, fn
          _term, [_] ->
            {:halt, false}

          this, [_ | rest] ->
            has_duplicate? =
              Enum.any?(rest, fn other ->
                Enum.all?(attributes, fn attribute ->
                  this_value = Map.get(this, attribute.name)
                  other_value = Map.get(other, attribute.name)

                  if unique_key_config.nils_distinct? do
                    not is_nil(this_value) and not is_nil(other_value) and
                      Ash.Type.equal?(
                        attribute.type,
                        this_value,
                        other_value,
                        attribute.constraints
                      )
                  else
                    Ash.Type.equal?(
                      attribute.type,
                      this_value,
                      other_value,
                      attribute.constraints
                    )
                  end
                end)
              end)

            if has_duplicate? do
              {:halt, true}
            else
              {:cont, rest}
            end
        end)
      end
    end)
  end

  def handle_change_array(module, nil, new_values, constraints) do
    handle_change_array(module, [], new_values, constraints)
  end

  def handle_change_array(module, old_values, nil, constraints) do
    case handle_change_array(module, old_values, [], constraints) do
      {:ok, []} -> {:ok, nil}
      other -> other
    end
  end

  def handle_change_array(module, old_values, new_values, constraints) do
    pkey_fields = Ash.Resource.Info.primary_key(module)

    old_values
    |> List.wrap()
    |> then(fn list ->
      if Enum.empty?(pkey_fields) do
        list
      else
        list
        |> Enum.reject(fn old_value ->
          pkey = Map.take(old_value, pkey_fields)

          Enum.any?(new_values, fn new_value ->
            Map.take(new_value, pkey_fields) == pkey
          end)
        end)
      end
    end)
    |> case do
      [] ->
        {:ok, new_values}

      to_destroy ->
        destroy_action =
          constraints[:destroy_action] ||
            Ash.Resource.Info.primary_action!(module, :destroy).name

        {context, opts} =
          case constraints[:__source__] do
            %Ash.Changeset{context: context} = source ->
              embedded_context =
                context
                |> Map.take([:shared])
                |> Map.put(:__source__, source)

              {embedded_context,
               Ash.Context.to_opts(
                 Map.take(context[:private] || %{}, [:actor, :tenant, :tracer, :authorize?])
               )}

            _ ->
              {%{}, []}
          end

        case Ash.bulk_destroy(
               to_destroy,
               destroy_action,
               %{},
               Keyword.merge(opts,
                 domain: ShadowDomain,
                 context: context,
                 sorted?: true,
                 skip_unknown_inputs: skip_unknown_inputs(module, constraints),
                 return_records?: true,
                 return_errors?: true,
                 batch_size: 1_000_000_000
               )
             ) do
          %Ash.BulkResult{status: :success} ->
            {:ok, new_values}

          %Ash.BulkResult{errors: errors} ->
            {:error, Ash.EmbeddableType.handle_errors(errors)}
        end
    end
  end

  def include_source(constraints, changeset) do
    if Keyword.get(constraints, :include_source?, @include_source_by_default) do
      Keyword.put(constraints, :__source__, changeset)
    else
      constraints
    end
  end

  def prepare_change_array(_module, _old_values, nil, _constraints) do
    {:ok, nil}
  end

  def prepare_change_array(module, old_values, new_uncasted_values, constraints) do
    pkey_fields = Ash.Resource.Info.primary_key(module)

    if Enum.empty?(pkey_fields) ||
         Enum.all?(pkey_fields, fn pkey_field ->
           !Ash.Resource.Info.attribute(module, pkey_field).public?
         end) do
      {:ok, new_uncasted_values}
    else
      pkey_attributes =
        Enum.into(pkey_fields, %{}, fn field ->
          {field, Ash.Resource.Info.attribute(module, field)}
        end)

      action =
        constraints[:update_action] ||
          Ash.Resource.Info.primary_action!(module, :update).name

      new_uncasted_values
      |> Enum.with_index()
      |> Enum.reduce_while(
        {:ok, []},
        fn
          {new, _index}, {:ok, new_uncasted_values} when is_struct(new, module) ->
            {:cont, {:ok, [new | new_uncasted_values]}}

          {new, index}, {:ok, new_uncasted_values} ->
            pkey =
              Enum.into(pkey_fields, %{}, fn pkey_field ->
                case fetch_key(new, pkey_field) do
                  :error ->
                    {pkey_field, :error}

                  {:ok, value} ->
                    attr = Map.get(pkey_attributes, pkey_field)

                    case Ash.Type.cast_input(attr.type, value, attr.constraints) do
                      {:ok, casted} ->
                        {pkey_field, casted}

                      _ ->
                        {pkey_field, :error}
                    end
                end
              end)

            if Enum.any?(Map.values(pkey), &(&1 == :error)) do
              {:cont, {:ok, [new | new_uncasted_values]}}
            else
              value_updating_from =
                old_values
                |> List.wrap()
                |> Enum.find(fn old_value ->
                  Map.take(old_value, pkey_fields) ==
                    pkey
                end)

              if value_updating_from do
                value_updating_from
                |> Ash.Changeset.new()
                |> Ash.EmbeddableType.copy_source(constraints)
                |> Ash.Changeset.for_update(action, new,
                  domain: ShadowDomain,
                  skip_unknown_inputs: skip_unknown_inputs(module, constraints)
                )
                |> Ash.update()
                |> case do
                  {:ok, value} ->
                    {:cont, {:ok, [value | new_uncasted_values]}}

                  {:error, error} ->
                    errors =
                      error
                      |> Ash.EmbeddableType.handle_errors()
                      |> Enum.map(fn error ->
                        cond do
                          is_exception(error) ->
                            Ash.Error.set_path(error, [index])

                          Keyword.keyword?(error) ->
                            error
                            |> Keyword.put(:index, index)
                            |> Keyword.update(:path, [index], &[index | &1])

                          true ->
                            error
                        end
                      end)

                    {:halt, {:error, errors}}
                end
              else
                {:cont, {:ok, [new | new_uncasted_values]}}
              end
            end
        end
      )
      |> case do
        {:ok, values} -> {:ok, Enum.reverse(values)}
        {:error, error} -> {:error, error}
      end
    end
  end
end
