# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.EmbeddableType do
  @moduledoc false

  @include_source_by_default Application.compile_env(
                               :ash,
                               :include_embedded_source_by_default?,
                               true
                             )

  @embedded_resource_array_constraints [
    sort: [
      type: :any,
      doc: """
      A sort to be applied when casting the data.

      Only relevant for a type of {:array, `EmbeddedResource}`

      The sort is not applied when reading the data, so if the sort changes you will
      need to fix it in your database or wait for the data to be written again, at which
      point it will be sorted when casting.
      """
    ],
    load: [
      type: {:list, :atom},
      doc: """
      A list of calculations to load on the resource.

      Only relevant for a type of {:array, `EmbeddedResource}`

      Aggregates are not supported on embedded resources.
      """
    ],
    domain: [
      type: {:spark, Ash.Domain},
      doc:
        "The domain to use when interacting with the resource. Defaults to the domain of the source changeset."
    ],
    min_length: [
      type: :non_neg_integer,
      doc: "A minimum length for the items"
    ],
    max_length: [
      type: :non_neg_integer,
      doc: "A maximum length for the items"
    ],
    create_action: [
      type: :atom,
      doc:
        "The action to use on the resource when creating an embed. The primary is used by default."
    ],
    update_action: [
      type: :atom,
      doc:
        "The action to use on the resource when updating an embed. The primary is used by default."
    ],
    destroy_action: [
      type: :atom,
      doc:
        "The action to use on the resource when destroying an embed. The primary is used by default."
    ],
    read_action: [
      type: :atom,
      doc: "The read action to use when reading the embed. The primary is used by default."
    ],
    include_source?: [
      type: :boolean,
      default: @include_source_by_default,
      doc:
        "Whether to include the source changeset in the context. Defaults to the value of `config :ash, :include_embedded_source_by_default`, or `true`. In 4.x, the default will be `false`."
    ],
    __source__: [
      type: :any,
      hide: true,
      doc:
        "This is hidden in the documentation, but this is used to add the `__source__` context to the changeset."
    ]
  ]

  defmodule ShadowDomain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered?(true)
    end

    execution do
      timeout(:infinity)
    end
  end

  @doc false
  def embedded_resource_array_constraints, do: @embedded_resource_array_constraints

  @doc false
  def handle_errors(errors) do
    errors
    |> do_handle_errors()
    |> List.wrap()
    |> Ash.Helpers.flatten_preserving_keywords()
  end

  defp do_handle_errors(errors) when is_list(errors) do
    if Keyword.keyword?(errors) do
      main_fields = Keyword.take(errors, [:message, :field, :fields, :path])
      vars = Keyword.merge(main_fields, Keyword.get(errors, :vars, []))

      main_fields
      |> Keyword.put(:vars, vars)
      |> Enum.into(%{})
      |> do_handle_errors()
    else
      Enum.map(errors, &do_handle_errors/1)
    end
  end

  defp do_handle_errors(%{errors: errors}) do
    errors
    |> List.wrap()
    |> do_handle_errors()
  end

  defp do_handle_errors(%Ash.Error.Changes.InvalidAttribute{
         message: message,
         field: field,
         vars: vars
       }) do
    vars
    |> Keyword.put(:field, field)
    |> Keyword.put(:message, message)
  end

  defp do_handle_errors(%{message: message, vars: vars, field: field}) do
    vars
    |> Keyword.put(:message, message)
    |> Keyword.put(:field, field)
  end

  defp do_handle_errors(%{message: message, vars: vars}) do
    vars
    |> Keyword.put(:message, message)
  end

  defp do_handle_errors(error) when is_binary(error) do
    [message: error]
  end

  defp do_handle_errors(error) when is_exception(error) do
    [error]
  end

  defp do_handle_errors(_error) do
    [message: "Something went wrong"]
  end

  defmacro single_embed_implementation(opts) do
    quote generated: true, location: :keep, bind_quoted: [opts: opts] do
      alias Ash.EmbeddableType.Impl

      embed_nil_values? = !!opts[:embed_nil_values?]

      def storage_type(_), do: :map

      def acts_as(_), do: :map

      def cast_atomic(value, constraints), do: Impl.cast_atomic(__MODULE__, value, constraints)

      def cast_input(value, constraints), do: Impl.cast_input(__MODULE__, value, constraints)

      def cast_input_array(value, constraints),
        do: Impl.cast_input_array(__MODULE__, value, constraints)

      def cast_stored(value, constraints), do: Impl.cast_stored(__MODULE__, value, constraints)

      def cast_from_embedded(value, constraints),
        do: Impl.cast_from_embedded(__MODULE__, value, constraints)

      def fetch_key(map, atom), do: Impl.fetch_key(map, atom)

      def dump_to_native(value, _constraints),
        do: Impl.dump_to_native(__MODULE__, value, unquote(embed_nil_values?))

      def constraints, do: Impl.constraints()

      def apply_constraints(term, constraints),
        do: Impl.apply_constraints(__MODULE__, term, constraints)

      def handle_change(old_value, new_value, constraints),
        do: Impl.handle_change(__MODULE__, old_value, new_value, constraints)

      def prepare_change(old_value, new_value, constraints),
        do: Impl.prepare_change(__MODULE__, old_value, new_value, constraints)
    end
  end

  defmacro array_embed_implementation do
    quote location: :keep do
      alias Ash.EmbeddableType.Impl

      def cast_atomic_array(value, constraints),
        do: Impl.cast_atomic_array(__MODULE__, value, constraints)

      def check_atomic(value, constraints, list? \\ false),
        do: Impl.check_atomic(__MODULE__, value, constraints, list?)

      def may_support_atomic_update?(constraints),
        do: Impl.may_support_atomic_update?(__MODULE__, constraints)

      def equal?(left, right), do: Impl.equal?(__MODULE__, left, right)

      def loaded?(record, path_to_load, _constraints, opts) do
        Ash.Resource.loaded?(record, path_to_load, opts)
      end

      def load(record, load, constraints, context),
        do: Impl.load(__MODULE__, record, load, constraints, context)

      def merge_load(left, right, constraints, context),
        do: Impl.merge_load(__MODULE__, left, right, constraints, context)

      def get_rewrites(merged_load, calculation, path, constraints),
        do: Impl.get_rewrites(__MODULE__, merged_load, calculation, path, constraints)

      def rewrite(value, rewrites, _constraints) do
        Ash.Actions.Read.Calculations.rewrite(rewrites, value)
      end

      def array_constraints, do: Ash.EmbeddableType.embedded_resource_array_constraints()

      def apply_constraints_array(term, constraints),
        do: Impl.apply_constraints_array(__MODULE__, term, constraints)

      def handle_change_array(old_values, new_values, constraints),
        do: Impl.handle_change_array(__MODULE__, old_values, new_values, constraints)

      def include_source(constraints, changeset), do: Impl.include_source(constraints, changeset)

      def prepare_change_array(old_values, new_values, constraints),
        do: Impl.prepare_change_array(__MODULE__, old_values, new_values, constraints)
    end
  end

  defmacro define_embeddable_type(opts) do
    quote location: :keep, bind_quoted: [opts: opts] do
      use Ash.Type, embedded?: true

      Ash.EmbeddableType.single_embed_implementation(opts)
      Ash.EmbeddableType.array_embed_implementation()
    end
  end

  def copy_source(changeset, opts) do
    changeset =
      if source = opts[:__source__] do
        changeset
        |> Ash.Changeset.set_tenant(source.tenant)
        |> Ash.Changeset.set_context(Map.take(source.context, [:shared]))
        |> Ash.Changeset.set_context(%{
          private:
            Map.take(source.context[:private] || %{}, [:actor, :tenant, :tracer, :authorize?])
        })
        |> Ash.Changeset.set_context(%{__source__: source})
        |> Map.put(:domain, source.domain)
      else
        changeset
      end

    if domain = opts[:domain] do
      Map.put(changeset, :domain, domain)
    else
      changeset
    end
  end
end
