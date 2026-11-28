defmodule AB.Journal.Effects do
  @moduledoc """
  Effect operations on the same handle and sequence as `AB.Journal.Store`.

  Append and sync the intent before dispatching an external effect. Append and
  sync its observed outcome before advancing the workflow. After a crash use
  unresolved intents to check external state or place the intent on operator
  hold by recording an ambiguous outcome. An ambiguous outcome requires
  operator review and blocks automatic dispatch for that intent.

  Operator resolution will use a separate behaviour so implementations of
  this one can continue to serve existing callers and tests.
  """

  alias AB.Journal.{EffectIntent, EffectOutcome, OperatorHold, Record, Store}

  @type error :: Store.error() | :duplicate_intent | :duplicate_outcome | :unknown_intent
  @type unresolved_entry :: {Store.sequence(), EffectIntent.t()}
  @type hold_entry :: {Store.sequence(), OperatorHold.t()}

  @doc "Appends an intent. Its ID must be unique within the run."
  @callback record_intent(Store.handle(), EffectIntent.t(), Store.timeout_ms()) ::
              {:ok, Record.t()} | {:error, error()}

  @doc "Appends the one outcome for an existing intent. Ambiguity puts the effect on hold."
  @callback record_outcome(Store.handle(), EffectOutcome.t(), Store.timeout_ms()) ::
              {:ok, Record.t()} | {:error, error()}

  @doc "Lists intents without an outcome, ordered and paged by intent sequence, inclusive."
  @callback list_unresolved(Store.handle(), Store.sequence(), Store.limit(), Store.timeout_ms()) ::
              {:ok, [unresolved_entry()]} | {:error, error()}

  @doc "Lists held effects, ordered and paged by ambiguous outcome sequence, inclusive."
  @callback list_operator_holds(
              Store.handle(),
              Store.sequence(),
              Store.limit(),
              Store.timeout_ms()
            ) :: {:ok, [hold_entry()]} | {:error, error()}
end
