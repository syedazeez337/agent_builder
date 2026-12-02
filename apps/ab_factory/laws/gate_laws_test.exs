defmodule AB.Factory.GateLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias AB.Factory.Gate
  alias AB.Workspace.Receipt

  laws "AB.Factory.Gate invariants" do
    law(invalid_tier_rejected(tier, head, receipt, review, owner_head),
      requires: tier !== "A" and tier !== "B" and tier !== "C",
      expects: Gate.evaluate(tier, head, receipt, review, owner_head) === {:error, :invalid_tier},
      proof: ~LEAN"""
      simp only [«invalid_tier_rejected:requires/5», Lynx.Except.andAlso,
        Erlang.erlang.«=/=/2», Lynx.Term.true] at requires
      split at requires
      · simp at requires
      · split at requires
        · simp at requires
        · split at requires
          · simp_all
          · simp_all [«invalid_tier_rejected:ensures/5»,
              Elixir.AB.Factory.Gate.«evaluate/5», Lynx.Term.isMember,
              Erlang.erlang.«=:=/2»]
      """
    )

    law(tier_c_held_without_owner(head, receipt, owner_head),
      requires: Receipt.validate(receipt, head) === :ok and owner_head != head,
      expects:
        Gate.evaluate(
          "C",
          head,
          receipt,
          %{"verdict" => "approve", "head" => head, "policy" => 1},
          owner_head
        ) === {:ok, :held_for_owner},
      proof: ~LEAN"""
      simp only [«tier_c_held_without_owner:requires/3», Erlang.erlang.«=:=/2»,
        Erlang.erlang.«/=/2», Lynx.Term.true] at requires
      cases hval : Elixir.AB.Workspace.Receipt.«validate/2» receipt head with
      | error e => simp [hval] at requires
      | ok val =>
        simp only [hval, Lynx.Except.ok_bind, Lynx.Except.andAlso_eq_true,
          Except.ok.injEq] at requires
        obtain ⟨hreq1, hreq2⟩ := requires
        split at hreq1
        · rename_i heq
          have hok : val = Lynx.Term.atom "ok" :=
            (Lynx.Term.compareExact_eq_atom val "ok").mp ((Lynx.Term.equalExact_iff _ _ _).mp heq)
          subst hok
          split at hreq2
          · simp at hreq2
          · rename_i hne
            have hne_cmp : Lynx.Term.compare (owner_head.fuel head) owner_head head ≠ Ordering.eq := by
              intro hc
              apply hne
              exact (Lynx.Term.equal_iff _ _ _).mpr hc
            simp [«tier_c_held_without_owner:ensures/3»,
              Elixir.AB.Factory.Gate.«evaluate/5», hval, Lynx.Term.isMember,
              Lynx.Term.getMapKeys, Lynx.Term.binary_compareExact_eq,
              Erlang.erlang.«==/2», Erlang.erlang.«/=/2», Erlang.erlang.«=:=/2»,
              Lynx.Term.true, hne_cmp]
        · simp at hreq1
      """
    )

    law(tier_c_merges_with_owner(head, receipt),
      requires: Receipt.validate(receipt, head) === :ok,
      expects:
        Gate.evaluate(
          "C",
          head,
          receipt,
          %{"verdict" => "approve", "head" => head, "policy" => 1},
          head
        ) === {:ok, :ready_to_merge},
      proof: ~LEAN"""
      simp only [«tier_c_merges_with_owner:requires/2», Erlang.erlang.«=:=/2»,
        Lynx.Term.true] at requires
      cases hval : Elixir.AB.Workspace.Receipt.«validate/2» receipt head with
      | error e => simp [hval] at requires
      | ok val =>
        simp only [hval, Lynx.Except.ok_bind, Except.ok.injEq] at requires
        split at requires
        · rename_i heq
          have hok : val = Lynx.Term.atom "ok" :=
            (Lynx.Term.compareExact_eq_atom val "ok").mp ((Lynx.Term.equalExact_iff _ _ _).mp heq)
          subst hok
          have hself : Lynx.Term.compare (head.fuel head) head head = Ordering.eq :=
            Lynx.Term.compare_eq_of_compareExact_eq head head (Lynx.Term.compareExact_self head)
          simp [«tier_c_merges_with_owner:ensures/2»,
            Elixir.AB.Factory.Gate.«evaluate/5», hval, Lynx.Term.isMember,
            Lynx.Term.getMapKeys, Lynx.Term.binary_compareExact_eq,
            Erlang.erlang.«==/2», Erlang.erlang.«/=/2», Erlang.erlang.«=:=/2»,
            Lynx.Term.true, hself]
        · simp at requires
      """
    )

    law(tier_a_merges_without_owner(head, receipt, owner_head),
      requires: Receipt.validate(receipt, head) === :ok,
      expects:
        Gate.evaluate(
          "A",
          head,
          receipt,
          %{"verdict" => "approve", "head" => head, "policy" => 1},
          owner_head
        ) === {:ok, :ready_to_merge},
      proof: ~LEAN"""
      simp only [«tier_a_merges_without_owner:requires/3», Erlang.erlang.«=:=/2»,
        Lynx.Term.true] at requires
      cases hval : Elixir.AB.Workspace.Receipt.«validate/2» receipt head with
      | error e => simp [hval] at requires
      | ok val =>
        simp only [hval, Lynx.Except.ok_bind, Except.ok.injEq] at requires
        split at requires
        · rename_i heq
          have hok : val = Lynx.Term.atom "ok" :=
            (Lynx.Term.compareExact_eq_atom val "ok").mp ((Lynx.Term.equalExact_iff _ _ _).mp heq)
          subst hok
          have hAC :
              Lynx.Term.compare
                  ((Lynx.Term.bitstring ⟨#[65]⟩ 0 (by decide)).fuel
                    (Lynx.Term.bitstring ⟨#[67]⟩ 0 (by decide)))
                  (Lynx.Term.bitstring ⟨#[65]⟩ 0 (by decide))
                  (Lynx.Term.bitstring ⟨#[67]⟩ 0 (by decide)) ≠
                Ordering.eq := by
            decide
          simp [«tier_a_merges_without_owner:ensures/3»,
            Elixir.AB.Factory.Gate.«evaluate/5», hval, Lynx.Term.isMember,
            Lynx.Term.getMapKeys, Lynx.Term.binary_compareExact_eq,
            Erlang.erlang.«==/2», Erlang.erlang.«=:=/2», Lynx.Term.true, hAC]
        · simp at requires
      """
    )

    law(wrong_policy_rejected(head, receipt, policy, owner_head),
      requires: Receipt.validate(receipt, head) === :ok and policy !== 1,
      expects:
        Gate.evaluate(
          "A",
          head,
          receipt,
          %{"verdict" => "approve", "head" => head, "policy" => policy},
          owner_head
        ) === {:error, :invalid_review},
      proof: ~LEAN"""
      simp only [«wrong_policy_rejected:requires/4», Erlang.erlang.«=:=/2»,
        Erlang.erlang.«=/=/2», Lynx.Term.true] at requires
      cases hval : Elixir.AB.Workspace.Receipt.«validate/2» receipt head with
      | error e => simp [hval] at requires
      | ok val =>
        simp only [hval, Lynx.Except.ok_bind, Lynx.Except.andAlso_eq_true,
          Except.ok.injEq] at requires
        obtain ⟨hreq1, hreq2⟩ := requires
        split at hreq1
        · rename_i heq
          have hok : val = Lynx.Term.atom "ok" :=
            (Lynx.Term.compareExact_eq_atom val "ok").mp ((Lynx.Term.equalExact_iff _ _ _).mp heq)
          subst hok
          split at hreq2
          · simp at hreq2
          · rename_i hne
            have hne1 : policy ≠ Lynx.Term.integer 1 := by
              intro h1
              subst h1
              apply hne
              decide
            simp [«wrong_policy_rejected:ensures/4»,
              Elixir.AB.Factory.Gate.«evaluate/5», hval, Lynx.Term.isMember,
              Lynx.Term.getMapKeys, Lynx.Term.binary_compareExact_eq,
              Erlang.erlang.«=:=/2», Lynx.Term.true]
            split
            · rename_i hmatch
              cases hmatch
              exact absurd rfl hne1
            · simp
        · simp at hreq1
      """
    )
  end
end
