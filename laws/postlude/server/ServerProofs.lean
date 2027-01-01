module

public import Lynx
public import Lynx.Runner.Elab
public import Erlang.program
public import Elixir.Zeroconf.Machine.Registry
public import Elixir.Zeroconf.Server
public import Elixir.Zeroconf.ServerLawsTest

@[expose] public section

namespace ServerProofs

section Tactic
open Lean Elab Tactic

/-- Reusable tactic proof for `Zeroconf.Server` `server_law` checks at call
depth 24, falling back to `lynx_counterexample` on failure. -/
elab "zeroconf_server_check" : tactic => do
  let depthId := Lean.mkIdent `depth
  evalTactic (← `(tactic|
    first | lynx_check ($depthId:ident := 24) | lynx_counterexample ($depthId:ident := 24)))

end Tactic

open Lynx

/-- Any pure `Result.ok v` computation terminates immediately with `.ok v`. -/
private theorem concurrent_ok (v : Term) :
    Lynx.concurrent (Result.ok v) (.ok v) := by
  refine Lynx.concurrent_of_invariant (Result.ok v)
    (fun cfg => ∃ elapsed, cfg = Concurrent.Config.start {} (Result.ok v) elapsed)
    (fun elapsed => ⟨elapsed, rfl⟩)
    (fun first event next hinv hstep => by
      rcases hinv with ⟨elapsed, rfl⟩
      cases hstep)
    (fun config result hinv hterm => by
      rcases hinv with ⟨elapsed, rfl⟩
      cases hterm
      rfl)

/-- For any `Zeroconf.Server` state (with arbitrary pending, abandoned-pending,
and provisional-handoff state) whose `registry.refs` map does not contain `ref`,
`Zeroconf.Server.handle_call({:cancel, ref}, caller, state)` returns
`{:reply, {:error, :not_found}, state}` with zero side effects and exact state
preservation (no state mutation, no `backend.cancel/2` invocation). -/
theorem handle_call_cancel_unknown_no_mutation
    (dispatcher : Dispatcher)
    (backend backend_state pending pending_monitors pending_order
      abandoned_pending abandoned_queue provisional_handoffs provisional_monitors : Term)
    (rEntries bEntries mEntries oEntries : List (Term × Term))
    (caller ref : Term)
    (h_none : Term.mapLookup rEntries ref = none) :
    Elixir.Zeroconf.Server.«handle_call/3» dispatcher
        (.tuple #[.atom "cancel", ref]) caller
        (.map [
          (.atom "__struct__", .atom "Elixir.Zeroconf.Server"),
          (.atom "backend", backend),
          (.atom "backend_state", backend_state),
          (.atom "registry",
            .map [
              (.atom "__struct__", .atom "Elixir.Zeroconf.Machine.Registry"),
              (.atom "backend_refs", .map bEntries),
              (.atom "monitors", .map mEntries),
              (.atom "owners", .map oEntries),
              (.atom "refs", .map rEntries)
            ]),
          (.atom "pending", pending),
          (.atom "pending_monitors", pending_monitors),
          (.atom "pending_order", pending_order),
          (.atom "abandoned_pending", abandoned_pending),
          (.atom "abandoned_queue", abandoned_queue),
          (.atom "provisional_handoffs", provisional_handoffs),
          (.atom "provisional_monitors", provisional_monitors)
        ]) =
      Result.ok
        (.tuple #[.atom "reply", .tuple #[.atom "error", .atom "not_found"],
          .map [
            (.atom "__struct__", .atom "Elixir.Zeroconf.Server"),
            (.atom "backend", backend),
            (.atom "backend_state", backend_state),
            (.atom "registry",
              .map [
                (.atom "__struct__", .atom "Elixir.Zeroconf.Machine.Registry"),
                (.atom "backend_refs", .map bEntries),
                (.atom "monitors", .map mEntries),
                (.atom "owners", .map oEntries),
                (.atom "refs", .map rEntries)
              ]),
            (.atom "pending", pending),
            (.atom "pending_monitors", pending_monitors),
            (.atom "pending_order", pending_order),
            (.atom "abandoned_pending", abandoned_pending),
            (.atom "abandoned_queue", abandoned_queue),
            (.atom "provisional_handoffs", provisional_handoffs),
            (.atom "provisional_monitors", provisional_monitors)
          ]]) := by
  have h_reg_cancel :
      Elixir.Zeroconf.Machine.Registry.«cancel/2»
          (.map [
            (.atom "__struct__", .atom "Elixir.Zeroconf.Machine.Registry"),
            (.atom "backend_refs", .map bEntries),
            (.atom "monitors", .map mEntries),
            (.atom "owners", .map oEntries),
            (.atom "refs", .map rEntries)
          ]) ref = .ok (.atom "error") := by
    unfold Elixir.Zeroconf.Machine.Registry.«cancel/2»
    dsimp only
    have h_keys :
        Term.getMapKeys
          [.atom "__struct__", .atom "backend_refs", .atom "monitors", .atom "owners", .atom "refs"]
          (.map [
            (.atom "__struct__", .atom "Elixir.Zeroconf.Machine.Registry"),
            (.atom "backend_refs", .map bEntries),
            (.atom "monitors", .map mEntries),
            (.atom "owners", .map oEntries),
            (.atom "refs", .map rEntries)
          ]) =
          [.atom "Elixir.Zeroconf.Machine.Registry", .map bEntries, .map mEntries, .map oEntries,
            .map rEntries] := rfl
    rw [h_keys]
    simp [Erlang.maps.«take/2», h_none]
  have h_srv_keys :
      Term.getMapKeys [.atom "__struct__", .atom "registry"]
        (.map [
          (.atom "__struct__", .atom "Elixir.Zeroconf.Server"),
          (.atom "backend", backend),
          (.atom "backend_state", backend_state),
          (.atom "registry",
            .map [
              (.atom "__struct__", .atom "Elixir.Zeroconf.Machine.Registry"),
              (.atom "backend_refs", .map bEntries),
              (.atom "monitors", .map mEntries),
              (.atom "owners", .map oEntries),
              (.atom "refs", .map rEntries)
            ]),
          (.atom "pending", pending),
          (.atom "pending_monitors", pending_monitors),
          (.atom "pending_order", pending_order),
          (.atom "abandoned_pending", abandoned_pending),
          (.atom "abandoned_queue", abandoned_queue),
          (.atom "provisional_handoffs", provisional_handoffs),
          (.atom "provisional_monitors", provisional_monitors)
        ]) =
        [.atom "Elixir.Zeroconf.Server",
          .map [
            (.atom "__struct__", .atom "Elixir.Zeroconf.Machine.Registry"),
            (.atom "backend_refs", .map bEntries),
            (.atom "monitors", .map mEntries),
            (.atom "owners", .map oEntries),
            (.atom "refs", .map rEntries)
          ]] := rfl
  simp only [Elixir.Zeroconf.Server.«handle_call/3», h_srv_keys, h_reg_cancel,
    Lynx.Result.ofExcept]
  rfl

/-- Proof of the universally quantified Lean-kernel law
`cancel_unknown_returns_not_found_without_mutating_state`. -/
theorem cancel_unknown_law
    (backend backend_state refs backend_refs monitors owners
      pending pending_monitors pending_order
      abandoned_pending abandoned_queue provisional_handoffs provisional_monitors
      caller ref : Term)
    (requires :
      Elixir.Zeroconf.ServerLawsTest.«cancel_unknown_returns_not_found_without_mutating_state:requires/15»
          backend backend_state refs backend_refs monitors owners
          pending pending_monitors pending_order
          abandoned_pending abandoned_queue provisional_handoffs provisional_monitors
          caller ref =
        .ok Term.true) :
    ∃ depth : Nat,
      Lynx.concurrent
        (Lynx.apply
          Elixir.Zeroconf.ServerLawsTest.«cancel_unknown_returns_not_found_without_mutating_state:ensures/15»
          Erlang.program.fun_table depth backend backend_state refs backend_refs monitors owners
          pending pending_monitors pending_order
          abandoned_pending abandoned_queue provisional_handoffs provisional_monitors
          caller ref)
        (.ok Term.true) := by
  cases refs with
  | map rEntries =>
    cases backend_refs with
    | map bEntries =>
      cases monitors with
      | map mEntries =>
        cases owners with
        | map oEntries =>
          have h_none : Term.mapLookup rEntries ref = none := by
            cases h_lk : Term.mapLookup rEntries ref with
            | none => rfl
            | some v =>
              simp [Elixir.Zeroconf.ServerLawsTest.«cancel_unknown_returns_not_found_without_mutating_state:requires/15»,
                Lynx.Except.andAlso, Erlang.erlang.«is_map/1», Erlang.erlang.«is_map_key/2»,
                Erlang.erlang.«not/1», h_lk, Term.true, Term.false] at requires
          refine ⟨1, ?_⟩
          have h_ens :
              Lynx.apply
                Elixir.Zeroconf.ServerLawsTest.«cancel_unknown_returns_not_found_without_mutating_state:ensures/15»
                Erlang.program.fun_table 1 backend backend_state
                (.map rEntries) (.map bEntries) (.map mEntries) (.map oEntries)
                pending pending_monitors pending_order
                abandoned_pending abandoned_queue provisional_handoffs provisional_monitors
                caller ref =
                Result.ok Term.true := by
            simp only [Lynx.apply,
              Elixir.Zeroconf.ServerLawsTest.«cancel_unknown_returns_not_found_without_mutating_state:ensures/15»,
              pure_bind]
            rw [handle_call_cancel_unknown_no_mutation _ backend backend_state
              pending pending_monitors pending_order
              abandoned_pending abandoned_queue provisional_handoffs provisional_monitors
              rEntries bEntries mEntries oEntries
              caller ref h_none]
            simp [Erlang.erlang.«=:=/2», Term.true, Lynx.Result.ofExcept]
          rw [h_ens]
          exact concurrent_ok Term.true
        | _ =>
          simp [Elixir.Zeroconf.ServerLawsTest.«cancel_unknown_returns_not_found_without_mutating_state:requires/15»,
            Lynx.Except.andAlso, Erlang.erlang.«is_map/1», Term.true, Term.false] at requires
      | _ =>
        simp [Elixir.Zeroconf.ServerLawsTest.«cancel_unknown_returns_not_found_without_mutating_state:requires/15»,
          Lynx.Except.andAlso, Erlang.erlang.«is_map/1», Term.true, Term.false] at requires
    | _ =>
      simp [Elixir.Zeroconf.ServerLawsTest.«cancel_unknown_returns_not_found_without_mutating_state:requires/15»,
        Lynx.Except.andAlso, Erlang.erlang.«is_map/1», Term.true, Term.false] at requires
  | _ =>
    simp [Elixir.Zeroconf.ServerLawsTest.«cancel_unknown_returns_not_found_without_mutating_state:requires/15»,
      Lynx.Except.andAlso, Erlang.erlang.«is_map/1», Term.true, Term.false] at requires

end ServerProofs
