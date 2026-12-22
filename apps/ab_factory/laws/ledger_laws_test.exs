defmodule AB.Factory.LedgerLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias AB.Factory.Ledger

  laws "AB.Factory.Ledger transition invariants" do
    law(merged_is_absorbing(to),
      expects: Ledger.allowed?(:merged, to) === false,
      proof: ~LEAN"""
      simp [«merged_is_absorbing:ensures/1»,
        Elixir.AB.Factory.Ledger.«allowed?/2»,
        Lynx.Term.isMember, Erlang.erlang.«=:=/2», Lynx.Term.false]
      split <;> first | decide | simp
      """
    )

    law(failed_is_absorbing(to),
      expects: Ledger.allowed?(:failed, to) === false,
      proof: ~LEAN"""
      simp [«failed_is_absorbing:ensures/1»,
        Elixir.AB.Factory.Ledger.«allowed?/2»,
        Lynx.Term.isMember, Erlang.erlang.«=:=/2», Lynx.Term.false]
      split <;> first | decide | simp
      """
    )

    law(only_ready_to_merge_can_merge(from),
      requires: from !== :ready_to_merge,
      expects: Ledger.allowed?(from, :merged) === false,
      proof: ~LEAN"""
      simp only [«only_ready_to_merge_can_merge:requires/1»,
        Erlang.erlang.«=/=/2», Lynx.Term.true] at requires
      split at requires
      · simp at requires
      · simp_all [«only_ready_to_merge_can_merge:ensures/1»,
          Elixir.AB.Factory.Ledger.«allowed?/2»,
          Lynx.Term.isMember, Erlang.erlang.«=:=/2», Lynx.Term.false]
      """
    )
  end
end
