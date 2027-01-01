module

public import Lynx
public import Elixir.Zeroconf.Machine.Registry
public import Elixir.Zeroconf.RegistryLawsTest

@[expose] public section

namespace RegistryProofs

open Lynx

private abbrev mkReg (r b m o : Term) : Term :=
  .map [
    (.atom "__struct__", .atom "Elixir.Zeroconf.Machine.Registry"),
    (.atom "backend_refs", b),
    (.atom "monitors", m),
    (.atom "owners", o),
    (.atom "refs", r)
  ]

private abbrev mkEntry (ref bref owner mon_ref : Term) : Term :=
  .map [
    (.atom "ref", ref),
    (.atom "backend_ref", bref),
    (.atom "owner", owner),
    (.atom "mon_ref", mon_ref)
  ]

private theorem ne_of_neq {a b : Term}
    (h : Erlang.erlang.«=/=/2» a b = .ok Term.true) :
    Term.compareExact (Term.fuel a b) a b ≠ .eq := by
  simpa [Erlang.erlang.«=/=/2»] using h

private theorem compareExact_ne_symm {a b : Term}
    (hne : Term.compareExact (Term.fuel a b) a b ≠ .eq) :
    Term.compareExact (Term.fuel b a) b a ≠ .eq :=
  fun h => hne (Term.compareExact_eq_symm h)

private theorem neq_false_nil :
    Erlang.erlang.«/=/2» (.atom "false") (.atom "nil") = .ok Term.true := rfl

private theorem neq_false_false :
    Erlang.erlang.«/=/2» (.atom "false") (.atom "false") = .ok Term.false := rfl

private theorem neq_true_nil :
    Erlang.erlang.«/=/2» (.atom "true") (.atom "nil") = .ok Term.true := rfl

private theorem neq_true_false :
    Erlang.erlang.«/=/2» (.atom "true") (.atom "false") = .ok Term.true := rfl

private theorem mapLookup_remove (entries : List (Term × Term)) (k q : Term) :
    Term.mapLookup
        (entries.filter fun entry => !Term.equalExact (Term.fuel k entry.1) k entry.1) q =
      if Term.compareExact (Term.fuel q k) q k = .eq then none else Term.mapLookup entries q := by
  simp only [Term.equalExact_eq_decide]
  exact Term.mapLookup_filter entries k q

private theorem not_is_map_key_eq_none (entries : List (Term × Term)) (k : Term)
    (h : (do
        let v ← Erlang.erlang.«is_map_key/2» k (.map entries)
        Erlang.erlang.«not/1» v) = .ok Term.true) :
    Term.mapLookup entries k = none := by
  simp only [Erlang.erlang.«is_map_key/2»] at h
  cases hl : Term.mapLookup entries k with
  | none => rfl
  | some v => simp [hl, Erlang.erlang.«not/1», Term.true, Term.false] at h

private theorem is_map_key_eq_some (entries : List (Term × Term)) (k : Term)
    (h : Erlang.erlang.«is_map_key/2» k (.map entries) = .ok Term.true) :
    ∃ v, Term.mapLookup entries k = some v := by
  simp only [Erlang.erlang.«is_map_key/2»] at h
  cases hl : Term.mapLookup entries k with
  | none => simp [hl, Term.true, Term.false] at h
  | some v => exact ⟨v, rfl⟩

private theorem compareExact_ok_tuple {a b : Term}
    (h : Term.compareExact (Term.fuel (.tuple #[.atom "ok", a]) (.tuple #[.atom "ok", b]))
        (.tuple #[.atom "ok", a]) (.tuple #[.atom "ok", b]) = .eq) :
    Term.compareExact (Term.fuel a b) a b = .eq := by
  simp only [Term.compareExact_tuple, List.compareLex, Term.compareExact_atoms] at h
  cases hc : Term.compareExact (Term.fuel a b) a b <;> simp [hc] at h
  rfl

private theorem compareExact_pair {a1 a2 b1 b2 : Term}
    (h : Term.compareExact (Term.fuel (.tuple #[a1, a2]) (.tuple #[b1, b2]))
        (.tuple #[a1, a2]) (.tuple #[b1, b2]) = .eq) :
    Term.compareExact (Term.fuel a1 b1) a1 b1 = .eq ∧
      Term.compareExact (Term.fuel a2 b2) a2 b2 = .eq := by
  simp only [Term.compareExact_tuple, List.compareLex] at h
  cases h1 : Term.compareExact (Term.fuel a1 b1) a1 b1 with
  | lt => simp [h1] at h
  | gt => simp [h1] at h
  | eq =>
    simp only [h1] at h
    cases h2 : Term.compareExact (Term.fuel a2 b2) a2 b2 <;> simp [h2] at h
    exact ⟨rfl, rfl⟩

private theorem compareExact_eq_tuple2 {x a b : Term}
    (h : Term.compareExact (Term.fuel x (.tuple #[a, b])) x (.tuple #[a, b]) = .eq) :
    ∃ x1 x2, x = .tuple #[x1, x2] ∧
      Term.compareExact (Term.fuel x1 a) x1 a = .eq ∧
      Term.compareExact (Term.fuel x2 b) x2 b = .eq := by
  cases x with
  | tuple elems =>
    rcases elems with ⟨el⟩
    match el with
    | [x1, x2] =>
      obtain ⟨h1, h2⟩ := compareExact_pair h
      exact ⟨x1, x2, rfl, h1, h2⟩
    | [] => simp [Term.compareExact_tuple] at h
    | [_] => simp [Term.compareExact_tuple] at h
    | _ :: _ :: _ :: _ => simp [Term.compareExact_tuple] at h
  | integer _ | float _ | atom _ | reference _ | function _ _ _ _ _ | pid _ | map _ | nil | cons _ _ | bitstring _ _ _ =>
    rw [Term.compareExact_step] at h
    simp [Term.Compare.compareStep] at h

private theorem atom_ne_tuple (s : String) (a : Array Term) :
    Term.compareExact (Term.fuel (.atom s) (.tuple a)) (.atom s) (.tuple a) ≠ .eq := by
  rw [Term.compareExact_step]
  simp [Term.Compare.compareStep]

private theorem lookup_by_ref_mkReg (r b m o q : Term) :
    Elixir.Zeroconf.Machine.Registry.«lookup_by_ref/2» (mkReg r b m o) q =
      Erlang.maps.«find/2» q r := by
  simp [Elixir.Zeroconf.Machine.Registry.«lookup_by_ref/2», Term.getMapKeys]

private theorem monitor_for_owner_mkReg (r b m o q : Term) :
    Elixir.Zeroconf.Machine.Registry.«monitor_for_owner/2» (mkReg r b m o) q =
      Erlang.maps.«find/2» q o := by
  simp [Elixir.Zeroconf.Machine.Registry.«monitor_for_owner/2», Term.getMapKeys]

private theorem lookup_by_backend_ref_mkReg (r b m o q : Term) :
    Elixir.Zeroconf.Machine.Registry.«lookup_by_backend_ref/2» (mkReg r b m o) q =
      (do
        let res ← Erlang.maps.«find/2» q b
        match res with
        | .tuple ⟨[.atom "ok", ref]⟩ => Erlang.maps.«find/2» ref r
        | .atom "error" => pure (.atom "error")
        | other => .error (.error (.tuple #[.atom "case_clause", other]))) := by
  simp [Elixir.Zeroconf.Machine.Registry.«lookup_by_backend_ref/2», Term.getMapKeys]
  rfl

private theorem getMapKeys_monitors_mkReg (r b m o : Term) :
    Term.getMapKeys [.atom "monitors"] (mkReg r b m o) = [m] := by
  simp [Term.getMapKeys]

private theorem getMapKeys_backend_refs_mkReg (r b m o : Term) :
    Term.getMapKeys [.atom "backend_refs"] (mkReg r b m o) = [b] := by
  simp [Term.getMapKeys]

private theorem compareExact_eq_mkEntry {x ref bref owner mon_ref : Term}
    (h : Term.compareExact (Term.fuel x (mkEntry ref bref owner mon_ref))
        x (mkEntry ref bref owner mon_ref) = .eq) :
    ∃ (es : List (Term × Term)) (fb fm fo : Term),
      x = .map es ∧
      Term.getMapKeys [.atom "backend_ref", .atom "mon_ref", .atom "owner"] x = [fb, fm, fo] ∧
      Term.compareExact (Term.fuel fb bref) fb bref = .eq ∧
      Term.compareExact (Term.fuel fm mon_ref) fm mon_ref = .eq ∧
      Term.compareExact (Term.fuel fo owner) fo owner = .eq := by
  cases x with
  | map es =>
    have hb := Term.lookup_of_map_compareExact_eq es
      [(.atom "ref", ref), (.atom "backend_ref", bref), (.atom "owner", owner), (.atom "mon_ref", mon_ref)]
      h (.atom "backend_ref")
    have hm := Term.lookup_of_map_compareExact_eq es
      [(.atom "ref", ref), (.atom "backend_ref", bref), (.atom "owner", owner), (.atom "mon_ref", mon_ref)]
      h (.atom "mon_ref")
    have ho := Term.lookup_of_map_compareExact_eq es
      [(.atom "ref", ref), (.atom "backend_ref", bref), (.atom "owner", owner), (.atom "mon_ref", mon_ref)]
      h (.atom "owner")
    have hlb_mk : Term.mapLookup
        [(.atom "ref", ref), (.atom "backend_ref", bref), (.atom "owner", owner), (.atom "mon_ref", mon_ref)]
        (.atom "backend_ref") = some bref := by simp [Term.mapLookup]
    have hlm_mk : Term.mapLookup
        [(.atom "ref", ref), (.atom "backend_ref", bref), (.atom "owner", owner), (.atom "mon_ref", mon_ref)]
        (.atom "mon_ref") = some mon_ref := by simp [Term.mapLookup]
    have hlo_mk : Term.mapLookup
        [(.atom "ref", ref), (.atom "backend_ref", bref), (.atom "owner", owner), (.atom "mon_ref", mon_ref)]
        (.atom "owner") = some owner := by simp [Term.mapLookup]
    rw [hlb_mk] at hb; rw [hlm_mk] at hm; rw [hlo_mk] at ho
    cases hlb : Term.mapLookup es (.atom "backend_ref") with
    | none => simp [hlb] at hb
    | some fb =>
      cases hlm : Term.mapLookup es (.atom "mon_ref") with
      | none => simp [hlm] at hm
      | some fm =>
        cases hlo : Term.mapLookup es (.atom "owner") with
        | none => simp [hlo] at ho
        | some fo =>
          rw [hlb] at hb; rw [hlm] at hm; rw [hlo] at ho
          cases hb; cases hm; cases ho
          refine ⟨es, fb, fm, fo, rfl, ?_, ‹_›, ‹_›, ‹_›⟩
          simp [Term.getMapKeys_map, hlb, hlm, hlo]
  | _ =>
    rw [Term.compareExact_step] at h
    simp [Term.Compare.compareStep] at h

private theorem not_true_eq_false {e : Except Exception Term}
    (h : (do let v ← e; Erlang.erlang.«not/1» v) = .ok Term.true) :
    e = .ok Term.false := by
  cases he : e with
  | error err => simp [he] at h
  | ok v =>
    rw [he] at h
    cases v with
    | atom s =>
      by_cases hs : s = "false"
      · subst hs; rfl
      · by_cases ht : s = "true"
        · subst ht; simp [Erlang.erlang.«not/1», Term.false] at h
        · simp [Erlang.erlang.«not/1», hs, ht] at h
    | _ => simp [Erlang.erlang.«not/1»] at h

private theorem update_mkReg_refs (r b m o r' : Term) :
    Erlang.maps.«update/3» (.atom "refs") r' (mkReg r b m o) = .ok (mkReg r' b m o) := by
  simp [Erlang.maps.«update/3», Term.mapPut]

private theorem update_mkReg_brefs (r b m o b' : Term) :
    Erlang.maps.«update/3» (.atom "backend_refs") b' (mkReg r b m o) = .ok (mkReg r b' m o) := by
  simp [Erlang.maps.«update/3», Term.mapPut]

private theorem update_mkReg_monitors (r b m o m' : Term) :
    Erlang.maps.«update/3» (.atom "monitors") m' (mkReg r b m o) = .ok (mkReg r b m' o) := by
  simp [Erlang.maps.«update/3», Term.mapPut]

private theorem update_mkReg_owners (r b m o o' : Term) :
    Erlang.maps.«update/3» (.atom "owners") o' (mkReg r b m o) = .ok (mkReg r b m o') := by
  simp [Erlang.maps.«update/3», Term.mapPut]

private theorem insert_new_mkReg
    (r_es b_es m_es o_es : List (Term × Term)) (ref bref owner mon_ref : Term)
    (hr : Term.mapLookup r_es ref = none)
    (hb : Term.mapLookup b_es bref = none)
    (ho : Term.mapLookup o_es owner = none)
    (hm : Term.mapLookup m_es mon_ref = none) :
    Elixir.Zeroconf.Machine.Registry.«insert/5»
        (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) ref bref owner mon_ref =
      .ok (.tuple #[.atom "ok",
        mkReg
          (.map (Term.mapPut ref (mkEntry ref bref owner mon_ref) r_es))
          (.map (Term.mapPut bref ref b_es))
          (.map (Term.mapPut mon_ref (.tuple #[owner, Term.list [ref]]) m_es))
          (.map (Term.mapPut owner mon_ref o_es))]) := by
  unfold Elixir.Zeroconf.Machine.Registry.«insert/5»
  have hgk1 : Term.getMapKeys [.atom "__struct__", .atom "backend_refs", .atom "refs"]
      (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) =
      [.atom "Elixir.Zeroconf.Machine.Registry", .map b_es, .map r_es] := by
    simp [Term.getMapKeys]
  have hgk2 : Term.getMapKeys
      [.atom "__struct__", .atom "backend_refs", .atom "monitors", .atom "owners", .atom "refs"]
      (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) =
      [.atom "Elixir.Zeroconf.Machine.Registry", .map b_es, .map m_es, .map o_es, .map r_es] := by
    simp [Term.getMapKeys]
  simp only [hgk1, Erlang.erlang.«is_map_key/2», hr, hb,
    Option.isSome_none, Bool.false_eq_true, ↓reduceIte,
    Lynx.Except.guard, Lynx.Except.andAlso, Lynx.Except.tryWith,
    neq_false_nil, neq_false_false, Term.true, Term.false,
    Bind.bind, Except.bind, pure]
  unfold Elixir.Zeroconf.Machine.Registry.«insert_with_monitor/5»
  simp only [hgk2, Erlang.maps.«find/2», ho, Erlang.erlang.«is_map_key/2», hm,
    Option.isSome_none, Bool.false_eq_true, ↓reduceIte,
    Lynx.Except.guard, Lynx.Except.tryWith, Term.isMember, Term.true, Term.false,
    Erlang.erlang.«is_map/1», Erlang.maps.«put/3»,
    update_mkReg_refs, update_mkReg_brefs, update_mkReg_monitors, update_mkReg_owners,
    Bind.bind, Except.bind, pure]
  rfl

private theorem insert_existing_mkReg
    (r_es b_es m_es o_es : List (Term × Term)) (ref bref owner mon_ref found_m fo frs : Term)
    (hr : Term.mapLookup r_es ref = none)
    (hb : Term.mapLookup b_es bref = none)
    (ho : Term.mapLookup o_es owner = some found_m)
    (hfm : Term.compareExact (Term.fuel found_m mon_ref) found_m mon_ref = .eq)
    (hm : Term.mapLookup m_es mon_ref = some (.tuple #[fo, frs]))
    (hfo : Term.compareExact (Term.fuel fo owner) fo owner = .eq) :
    Elixir.Zeroconf.Machine.Registry.«insert/5»
        (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) ref bref owner mon_ref =
      .ok (.tuple #[.atom "ok",
        mkReg
          (.map (Term.mapPut ref (mkEntry ref bref owner mon_ref) r_es))
          (.map (Term.mapPut bref ref b_es))
          (.map (Term.mapPut mon_ref (.tuple #[owner, .cons ref frs]) m_es))
          (.map o_es)]) := by
  unfold Elixir.Zeroconf.Machine.Registry.«insert/5»
  have hgk1 : Term.getMapKeys [.atom "__struct__", .atom "backend_refs", .atom "refs"]
      (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) =
      [.atom "Elixir.Zeroconf.Machine.Registry", .map b_es, .map r_es] := by
    simp [Term.getMapKeys]
  have hgk2 : Term.getMapKeys
      [.atom "__struct__", .atom "backend_refs", .atom "monitors", .atom "owners", .atom "refs"]
      (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) =
      [.atom "Elixir.Zeroconf.Machine.Registry", .map b_es, .map m_es, .map o_es, .map r_es] := by
    simp [Term.getMapKeys]
  have hgk3 : Term.getMapKeys
      [.atom "__struct__", .atom "backend_refs", .atom "monitors", .atom "refs"]
      (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) =
      [.atom "Elixir.Zeroconf.Machine.Registry", .map b_es, .map m_es, .map r_es] := by
    simp [Term.getMapKeys]
  simp only [hgk1, Erlang.erlang.«is_map_key/2», hr, hb,
    Option.isSome_none, Bool.false_eq_true, ↓reduceIte,
    Lynx.Except.guard, Lynx.Except.andAlso, Lynx.Except.tryWith,
    neq_false_nil, neq_false_false, Term.true, Term.false, Bind.bind, Except.bind, pure]
  unfold Elixir.Zeroconf.Machine.Registry.«insert_with_monitor/5»
  simp only [hgk2, Erlang.maps.«find/2», ho,
    Lynx.Except.guard, Lynx.Except.tryWith, Erlang.erlang.«=:=/2», Term.equalExact_eq_decide,
    hfm, decide_true, Term.true, Term.false, Bind.bind, Except.bind, pure]
  unfold Elixir.Zeroconf.Machine.Registry.«insert_existing_owner/5»
  simp only [hgk3, Erlang.maps.«find/2», hm,
    Lynx.Except.guard, Lynx.Except.tryWith, Erlang.erlang.«=:=/2», Term.equalExact_eq_decide,
    hfo, decide_true, Term.true, Term.false,
    Erlang.erlang.«is_map/1», Erlang.maps.«put/3»,
    update_mkReg_refs, update_mkReg_brefs, update_mkReg_monitors,
    Bind.bind, Except.bind, pure]
  rfl

theorem insert_new_owner_bijection
    (refs backend_refs monitors owners ref bref owner mon_ref other_ref other_bref other_owner : Term)
    (requires :
      Elixir.Zeroconf.RegistryLawsTest.«insert_new_owner_bijection:requires/11»
        refs backend_refs monitors owners ref bref owner mon_ref other_ref other_bref other_owner =
        .ok Term.true) :
    Elixir.Zeroconf.RegistryLawsTest.«insert_new_owner_bijection:ensures/11»
      refs backend_refs monitors owners ref bref owner mon_ref other_ref other_bref other_owner =
      .ok Term.true := by
  cases refs <;> simp [Elixir.Zeroconf.RegistryLawsTest.«insert_new_owner_bijection:requires/11»] at requires
  rename_i r_es
  cases backend_refs <;> simp at requires
  rename_i b_es
  cases monitors <;> simp at requires
  rename_i m_es
  cases owners <;> simp at requires
  rename_i o_es
  simp only [and_assoc] at requires
  rcases requires with ⟨hr_none, hb_none, ho_none, hm_none, h_or, h_ob, h_oo, h_ob_ne⟩
  have hr_lk : Term.mapLookup r_es ref = none := not_is_map_key_eq_none r_es ref hr_none
  have hb_lk : Term.mapLookup b_es bref = none := not_is_map_key_eq_none b_es bref hb_none
  have ho_lk : Term.mapLookup o_es owner = none := not_is_map_key_eq_none o_es owner ho_none
  have hm_lk : Term.mapLookup m_es mon_ref = none := not_is_map_key_eq_none m_es mon_ref hm_none
  have h_or_ne := ne_of_neq h_or
  have h_ob_neq := ne_of_neq h_ob
  have h_oo_ne := ne_of_neq h_oo
  have hins := insert_new_mkReg r_es b_es m_es o_es ref bref owner mon_ref hr_lk hb_lk ho_lk hm_lk
  unfold Elixir.Zeroconf.RegistryLawsTest.«insert_new_owner_bijection:ensures/11»
  simp only [Bind.bind, Except.bind, pure, Except.pure, hins, lookup_by_ref_mkReg,
    lookup_by_backend_ref_mkReg, monitor_for_owner_mkReg, getMapKeys_monitors_mkReg,
    Erlang.maps.«find/2», Term.mapLookup_mapPut,
    Term.compareExact_self, ↓reduceIte, h_or_ne, h_ob_neq, h_oo_ne]
  cases h_ob_lk : Term.mapLookup b_es other_bref with
  | none =>
    cases Term.mapLookup r_es other_ref <;> cases Term.mapLookup o_es other_owner <;> simp
  | some found_r =>
    have hfr_ne : Term.compareExact (Term.fuel found_r ref) found_r ref ≠ .eq := by
      intro heq
      simp [Erlang.maps.«find/2», h_ob_lk, Erlang.erlang.«=/=/2»,
        Term.compareExact_tuple, List.compareLex, heq] at h_ob_ne
    simp [hfr_ne]
    cases Term.mapLookup r_es found_r <;> cases Term.mapLookup r_es other_ref <;>
      cases Term.mapLookup o_es other_owner <;> simp

theorem insert_existing_owner_shares_monitor
    (refs backend_refs monitors owners ref bref owner mon_ref owner_refs : Term)
    (requires :
      Elixir.Zeroconf.RegistryLawsTest.«insert_existing_owner_shares_monitor:requires/9»
        refs backend_refs monitors owners ref bref owner mon_ref owner_refs =
        .ok Term.true) :
    Elixir.Zeroconf.RegistryLawsTest.«insert_existing_owner_shares_monitor:ensures/9»
      refs backend_refs monitors owners ref bref owner mon_ref owner_refs =
      .ok Term.true := by
  cases refs <;> simp [Elixir.Zeroconf.RegistryLawsTest.«insert_existing_owner_shares_monitor:requires/9»] at requires
  rename_i r_es
  cases backend_refs <;> simp at requires
  rename_i b_es
  cases monitors <;> simp at requires
  rename_i m_es
  cases owners <;> simp at requires
  rename_i o_es
  simp only [and_assoc] at requires
  rcases requires with ⟨hr_none, hb_none, ho_eq, hm_eq⟩
  have hr_lk : Term.mapLookup r_es ref = none := not_is_map_key_eq_none r_es ref hr_none
  have hb_lk : Term.mapLookup b_es bref = none := not_is_map_key_eq_none b_es bref hb_none
  simp only [Erlang.maps.«find/2»] at ho_eq hm_eq
  cases ho : Term.mapLookup o_es owner with
  | none =>
    rw [ho] at ho_eq
    simp only [Erlang.erlang.«=:=/2»] at ho_eq
    have := atom_ne_tuple "error" #[.atom "ok", mon_ref]
    simp [this, Term.false] at ho_eq
  | some found_m =>
    rw [ho] at ho_eq
    have hfm : Term.compareExact (Term.fuel found_m mon_ref) found_m mon_ref = .eq :=
      compareExact_ok_tuple (by simpa [Erlang.erlang.«=:=/2»] using ho_eq)
    cases hm : Term.mapLookup m_es mon_ref with
    | none =>
      rw [hm] at hm_eq
      simp only [Erlang.erlang.«=:=/2»] at hm_eq
      have := atom_ne_tuple "error" #[.atom "ok", .tuple #[owner, owner_refs]]
      simp [this, Term.false] at hm_eq
    | some found_pair =>
      rw [hm] at hm_eq
      have hfp : Term.compareExact (Term.fuel found_pair (.tuple #[owner, owner_refs]))
          found_pair (.tuple #[owner, owner_refs]) = .eq :=
        compareExact_ok_tuple (by simpa [Erlang.erlang.«=:=/2»] using hm_eq)
      obtain ⟨fo, frs, rfl, hfo, hfrs⟩ := compareExact_eq_tuple2 hfp
      have hins := insert_existing_mkReg r_es b_es m_es o_es ref bref owner mon_ref found_m fo frs
        hr_lk hb_lk ho hfm hm hfo
      unfold Elixir.Zeroconf.RegistryLawsTest.«insert_existing_owner_shares_monitor:ensures/9»
      simp [hins, lookup_by_ref_mkReg, lookup_by_backend_ref_mkReg, monitor_for_owner_mkReg,
        getMapKeys_monitors_mkReg, Erlang.maps.«find/2», Erlang.erlang.«=:=/2», ho,
        Term.compareExact_tuple, List.compareLex, Term.compareExact_cons, hfm, hfrs]

theorem insert_rejects_duplicate_ref
    (refs backend_refs monitors owners ref bref owner mon_ref : Term)
    (requires :
      Elixir.Zeroconf.RegistryLawsTest.«insert_rejects_duplicate_ref:requires/8»
        refs backend_refs monitors owners ref bref owner mon_ref = .ok Term.true) :
    Elixir.Zeroconf.RegistryLawsTest.«insert_rejects_duplicate_ref:ensures/8»
      refs backend_refs monitors owners ref bref owner mon_ref = .ok Term.true := by
  cases refs <;> simp [Elixir.Zeroconf.RegistryLawsTest.«insert_rejects_duplicate_ref:requires/8»] at requires
  rename_i r_es
  cases backend_refs <;> simp at requires
  rename_i b_es
  cases monitors <;> simp at requires
  rename_i m_es
  cases owners <;> simp at requires
  rename_i o_es
  obtain ⟨v, hr⟩ := is_map_key_eq_some r_es ref requires
  unfold Elixir.Zeroconf.RegistryLawsTest.«insert_rejects_duplicate_ref:ensures/8»
  unfold Elixir.Zeroconf.Machine.Registry.«insert/5»
  have hgk : Term.getMapKeys [.atom "__struct__", .atom "backend_refs", .atom "refs"]
      (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) =
      [.atom "Elixir.Zeroconf.Machine.Registry", .map b_es, .map r_es] := by
    simp [Term.getMapKeys]
  simp [hgk, Erlang.erlang.«is_map_key/2», hr, neq_true_nil, neq_true_false]

theorem insert_rejects_duplicate_backend_ref
    (refs backend_refs monitors owners ref bref owner mon_ref : Term)
    (requires :
      Elixir.Zeroconf.RegistryLawsTest.«insert_rejects_duplicate_backend_ref:requires/8»
        refs backend_refs monitors owners ref bref owner mon_ref = .ok Term.true) :
    Elixir.Zeroconf.RegistryLawsTest.«insert_rejects_duplicate_backend_ref:ensures/8»
      refs backend_refs monitors owners ref bref owner mon_ref = .ok Term.true := by
  cases refs <;> simp [Elixir.Zeroconf.RegistryLawsTest.«insert_rejects_duplicate_backend_ref:requires/8»] at requires
  rename_i r_es
  cases backend_refs <;> simp at requires
  rename_i b_es
  cases monitors <;> simp at requires
  rename_i m_es
  cases owners <;> simp at requires
  rename_i o_es
  rcases requires with ⟨hr_none, hb_some⟩
  have hr_lk : Term.mapLookup r_es ref = none := not_is_map_key_eq_none r_es ref hr_none
  obtain ⟨v, hb⟩ := is_map_key_eq_some b_es bref hb_some
  unfold Elixir.Zeroconf.RegistryLawsTest.«insert_rejects_duplicate_backend_ref:ensures/8»
  unfold Elixir.Zeroconf.Machine.Registry.«insert/5»
  have hgk : Term.getMapKeys [.atom "__struct__", .atom "backend_refs", .atom "refs"]
      (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) =
      [.atom "Elixir.Zeroconf.Machine.Registry", .map b_es, .map r_es] := by
    simp [Term.getMapKeys]
  simp [hgk, Erlang.erlang.«is_map_key/2», hr_lk, hb, neq_false_nil, neq_false_false,
    neq_true_nil, neq_true_false]

theorem cancel_unknown_is_error (refs backend_refs monitors owners ref : Term)
    (requires :
      Elixir.Zeroconf.RegistryLawsTest.«cancel_unknown_is_error:requires/5»
        refs backend_refs monitors owners ref = .ok Term.true) :
    Elixir.Zeroconf.RegistryLawsTest.«cancel_unknown_is_error:ensures/5»
      refs backend_refs monitors owners ref = .ok Term.true := by
  cases refs <;> simp [Elixir.Zeroconf.RegistryLawsTest.«cancel_unknown_is_error:requires/5»] at requires
  rename_i r_es
  cases backend_refs <;> simp at requires
  rename_i b_es
  cases monitors <;> simp at requires
  rename_i m_es
  cases owners <;> simp at requires
  rename_i o_es
  have hr_lk : Term.mapLookup r_es ref = none := not_is_map_key_eq_none r_es ref requires
  unfold Elixir.Zeroconf.RegistryLawsTest.«cancel_unknown_is_error:ensures/5»
  unfold Elixir.Zeroconf.Machine.Registry.«cancel/2»
  have hgk : Term.getMapKeys
      [.atom "__struct__", .atom "backend_refs", .atom "monitors", .atom "owners", .atom "refs"]
      (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) =
      [.atom "Elixir.Zeroconf.Machine.Registry", .map b_es, .map m_es, .map o_es, .map r_es] := by
    simp [Term.getMapKeys]
  simp [hgk, Erlang.maps.«take/2», hr_lk]

theorem shared_owner_cancel_keeps_then_demonitors (r1 b1 r2 b2 owner mon : Term)
    (requires :
      Elixir.Zeroconf.RegistryLawsTest.«shared_owner_cancel_keeps_then_demonitors:requires/6»
        r1 b1 r2 b2 owner mon = .ok Term.true) :
    Elixir.Zeroconf.RegistryLawsTest.«shared_owner_cancel_keeps_then_demonitors:ensures/6»
      r1 b1 r2 b2 owner mon = .ok Term.true := by
  simp [Elixir.Zeroconf.RegistryLawsTest.«shared_owner_cancel_keeps_then_demonitors:requires/6»] at requires
  rcases requires with ⟨hr12, hb12⟩
  have hr12_ne := ne_of_neq hr12
  have hb12_ne := ne_of_neq hb12
  have hr21_ne := compareExact_ne_symm hr12_ne
  have hb21_ne := compareExact_ne_symm hb12_ne
  have hnew : Elixir.Zeroconf.Machine.Registry.«new/0» = .ok (mkReg (.map []) (.map []) (.map []) (.map [])) := rfl
  have hins1 := insert_new_mkReg [] [] [] [] r1 b1 owner mon rfl rfl rfl rfl
  have hins2 := insert_existing_mkReg
    [(r1, mkEntry r1 b1 owner mon)]
    [(b1, r1)]
    [(mon, .tuple #[owner, Term.list [r1]])]
    [(owner, mon)]
    r2 b2 owner mon mon owner (Term.list [r1])
    (by simp [Term.mapLookup, hr21_ne])
    (by simp [Term.mapLookup, hb21_ne])
    (by simp [Term.mapLookup])
    (Term.compareExact_self mon)
    (by simp [Term.mapLookup])
    (Term.compareExact_self owner)
  have hreg2 : mkReg
      (.map (Term.mapPut r2 (mkEntry r2 b2 owner mon) [(r1, mkEntry r1 b1 owner mon)]))
      (.map (Term.mapPut b2 r2 [(b1, r1)]))
      (.map (Term.mapPut mon (.tuple #[owner, .cons r2 (Term.list [r1])]) [(mon, .tuple #[owner, Term.list [r1]])]))
      (.map [(owner, mon)]) =
      mkReg
        (.map [(r1, mkEntry r1 b1 owner mon), (r2, mkEntry r2 b2 owner mon)])
        (.map [(b1, r1), (b2, r2)])
        (.map [(mon, .tuple #[owner, Term.list [r2, r1]])])
        (.map [(owner, mon)]) := by
    simp [Term.mapPut, hr21_ne, hb21_ne, Term.list]
  rw [hreg2] at hins2
  have hcan1 : Elixir.Zeroconf.Machine.Registry.«cancel/2»
      (mkReg
        (.map [(r1, mkEntry r1 b1 owner mon), (r2, mkEntry r2 b2 owner mon)])
        (.map [(b1, r1), (b2, r2)])
        (.map [(mon, .tuple #[owner, Term.list [r2, r1]])])
        (.map [(owner, mon)])) r1 =
      .ok (.tuple #[.atom "ok", mkEntry r1 b1 owner mon, .atom "keep_monitor",
        mkReg
          (.map [(r2, mkEntry r2 b2 owner mon)])
          (.map [(b2, r2)])
          (.map [(mon, .tuple #[owner, Term.list [r2]])])
          (.map [(owner, mon)])]) := by
    simp [Elixir.Zeroconf.Machine.Registry.«cancel/2»,
      Elixir.Zeroconf.Machine.Registry.«remove_owner_ref/5»,
      Elixir.Zeroconf.Machine.Registry.«delete_ref/2»,
      Term.getMapKeys, Erlang.maps.«take/2», Erlang.maps.«remove/2»,
      Erlang.maps.«find/2», Erlang.maps.«put/3», Erlang.maps.«update/3», Erlang.erlang.«=:=/2»,
      Term.mapLookup, Term.mapPut, Term.list, Term.equalExact_eq_decide,
      hr12_ne, hr21_ne, hb12_ne]
  have hcan2 : Elixir.Zeroconf.Machine.Registry.«cancel/2»
      (mkReg
        (.map [(r2, mkEntry r2 b2 owner mon)])
        (.map [(b2, r2)])
        (.map [(mon, .tuple #[owner, Term.list [r2]])])
        (.map [(owner, mon)])) r2 =
      .ok (.tuple #[.atom "ok", mkEntry r2 b2 owner mon, .atom "demonitor",
        mkReg (.map []) (.map []) (.map []) (.map [])]) := by
    simp [Elixir.Zeroconf.Machine.Registry.«cancel/2»,
      Elixir.Zeroconf.Machine.Registry.«remove_owner_ref/5»,
      Elixir.Zeroconf.Machine.Registry.«delete_ref/2»,
      Term.getMapKeys, Erlang.maps.«take/2», Erlang.maps.«remove/2»,
      Erlang.maps.«find/2», Erlang.maps.«update/3»,
      Term.mapLookup, Term.mapPut, Term.list]
  have hcan1_again : Elixir.Zeroconf.Machine.Registry.«cancel/2»
      (mkReg
        (.map [(r2, mkEntry r2 b2 owner mon)])
        (.map [(b2, r2)])
        (.map [(mon, .tuple #[owner, Term.list [r2]])])
        (.map [(owner, mon)])) r1 = .ok (.atom "error") := by
    simp [Elixir.Zeroconf.Machine.Registry.«cancel/2», Term.getMapKeys,
      Erlang.maps.«take/2», Term.mapLookup, hr12_ne]
  have hcan2_again : Elixir.Zeroconf.Machine.Registry.«cancel/2»
      (mkReg (.map []) (.map []) (.map []) (.map [])) r2 = .ok (.atom "error") := by
    simp [Elixir.Zeroconf.Machine.Registry.«cancel/2», Term.getMapKeys,
      Erlang.maps.«take/2», Term.mapLookup]
  unfold Elixir.Zeroconf.RegistryLawsTest.«shared_owner_cancel_keeps_then_demonitors:ensures/6»
  simp only [Bind.bind, Except.bind, pure, Except.pure, hnew, hins1, Term.mapPut, hins2, hcan1, hcan2,
    hcan1_again, hcan2_again,
    lookup_by_ref_mkReg, lookup_by_backend_ref_mkReg, monitor_for_owner_mkReg,
    Erlang.maps.«find/2», Term.mapLookup]
  simp [hr12_ne, hb12_ne]

theorem owner_down_cleans_owner_and_preserves_other
    (r1 b1 r2 b2 o1 m1 r3 b3 o2 m2 : Term)
    (requires :
      Elixir.Zeroconf.RegistryLawsTest.«owner_down_cleans_owner_and_preserves_other:requires/10»
        r1 b1 r2 b2 o1 m1 r3 b3 o2 m2 = .ok Term.true) :
    Elixir.Zeroconf.RegistryLawsTest.«owner_down_cleans_owner_and_preserves_other:ensures/10»
      r1 b1 r2 b2 o1 m1 r3 b3 o2 m2 = .ok Term.true := by
  simp [Elixir.Zeroconf.RegistryLawsTest.«owner_down_cleans_owner_and_preserves_other:requires/10»] at requires
  simp only [and_assoc] at requires
  rcases requires with ⟨hr12, hr13, hr23, hb12, hb13, hb23, ho12, hm12⟩
  have hr12_ne := ne_of_neq hr12
  have hr13_ne := ne_of_neq hr13
  have hr23_ne := ne_of_neq hr23
  have hb12_ne := ne_of_neq hb12
  have hb13_ne := ne_of_neq hb13
  have hb23_ne := ne_of_neq hb23
  have ho12_ne := ne_of_neq ho12
  have hm12_ne := ne_of_neq hm12
  have hr21_ne := compareExact_ne_symm hr12_ne
  have hr31_ne := compareExact_ne_symm hr13_ne
  have hr32_ne := compareExact_ne_symm hr23_ne
  have hb21_ne := compareExact_ne_symm hb12_ne
  have hb31_ne := compareExact_ne_symm hb13_ne
  have hb32_ne := compareExact_ne_symm hb23_ne
  have ho21_ne := compareExact_ne_symm ho12_ne
  have hm21_ne := compareExact_ne_symm hm12_ne
  have hnew : Elixir.Zeroconf.Machine.Registry.«new/0» = .ok (mkReg (.map []) (.map []) (.map []) (.map [])) := rfl
  have hins1 := insert_new_mkReg [] [] [] [] r1 b1 o1 m1 rfl rfl rfl rfl
  have hins2 := insert_existing_mkReg
    [(r1, mkEntry r1 b1 o1 m1)]
    [(b1, r1)]
    [(m1, .tuple #[o1, Term.list [r1]])]
    [(o1, m1)]
    r2 b2 o1 m1 m1 o1 (Term.list [r1])
    (by simp [Term.mapLookup, hr21_ne])
    (by simp [Term.mapLookup, hb21_ne])
    (by simp [Term.mapLookup])
    (Term.compareExact_self m1)
    (by simp [Term.mapLookup])
    (Term.compareExact_self o1)
  have hreg2 : mkReg
      (.map (Term.mapPut r2 (mkEntry r2 b2 o1 m1) [(r1, mkEntry r1 b1 o1 m1)]))
      (.map (Term.mapPut b2 r2 [(b1, r1)]))
      (.map (Term.mapPut m1 (.tuple #[o1, .cons r2 (Term.list [r1])]) [(m1, .tuple #[o1, Term.list [r1]])]))
      (.map [(o1, m1)]) =
      mkReg
        (.map [(r1, mkEntry r1 b1 o1 m1), (r2, mkEntry r2 b2 o1 m1)])
        (.map [(b1, r1), (b2, r2)])
        (.map [(m1, .tuple #[o1, Term.list [r2, r1]])])
        (.map [(o1, m1)]) := by
    simp [Term.mapPut, hr21_ne, hb21_ne, Term.list]
  rw [hreg2] at hins2
  have hins3 := insert_new_mkReg
    [(r1, mkEntry r1 b1 o1 m1), (r2, mkEntry r2 b2 o1 m1)]
    [(b1, r1), (b2, r2)]
    [(m1, .tuple #[o1, Term.list [r2, r1]])]
    [(o1, m1)]
    r3 b3 o2 m2
    (by simp [Term.mapLookup, hr31_ne, hr32_ne])
    (by simp [Term.mapLookup, hb31_ne, hb32_ne])
    (by simp [Term.mapLookup, ho21_ne])
    (by simp [Term.mapLookup, hm21_ne])
  have hreg3 : mkReg
      (.map (Term.mapPut r3 (mkEntry r3 b3 o2 m2) [(r1, mkEntry r1 b1 o1 m1), (r2, mkEntry r2 b2 o1 m1)]))
      (.map (Term.mapPut b3 r3 [(b1, r1), (b2, r2)]))
      (.map (Term.mapPut m2 (.tuple #[o2, Term.list [r3]]) [(m1, .tuple #[o1, Term.list [r2, r1]])]))
      (.map (Term.mapPut o2 m2 [(o1, m1)])) =
      mkReg
        (.map [(r1, mkEntry r1 b1 o1 m1), (r2, mkEntry r2 b2 o1 m1), (r3, mkEntry r3 b3 o2 m2)])
        (.map [(b1, r1), (b2, r2), (b3, r3)])
        (.map [(m1, .tuple #[o1, Term.list [r2, r1]]), (m2, .tuple #[o2, Term.list [r3]])])
        (.map [(o1, m1), (o2, m2)]) := by
    simp [Term.mapPut, hr31_ne, hr32_ne, hb31_ne, hb32_ne, ho21_ne, hm21_ne]
  rw [hreg3] at hins3
  let reg4 := mkReg
    (.map [(r3, mkEntry r3 b3 o2 m2)])
    (.map [(b3, r3)])
    (.map [(m2, .tuple #[o2, Term.list [r3]])])
    (.map [(o2, m2)])
  have hdown : Elixir.Zeroconf.Machine.Registry.«owner_down/2»
      (mkReg
        (.map [(r1, mkEntry r1 b1 o1 m1), (r2, mkEntry r2 b2 o1 m1), (r3, mkEntry r3 b3 o2 m2)])
        (.map [(b1, r1), (b2, r2), (b3, r3)])
        (.map [(m1, .tuple #[o1, Term.list [r2, r1]]), (m2, .tuple #[o2, Term.list [r3]])])
        (.map [(o1, m1), (o2, m2)])) m1 =
      .ok (.tuple #[Term.list [mkEntry r1 b1 o1 m1, mkEntry r2 b2 o1 m1], reg4]) := by
    simp [Elixir.Zeroconf.Machine.Registry.«owner_down/2»,
      Elixir.Zeroconf.Machine.Registry.«pop_refs/4»,
      reg4, Term.getMapKeys, Erlang.maps.«take/2», Erlang.maps.«remove/2»,
      Erlang.maps.«update/3», Term.mapLookup, Term.mapPut, Term.list,
      hr21_ne, hr13_ne, hr23_ne, hb21_ne, hb13_ne, hb23_ne, ho12_ne, hm12_ne]
  have hcan1 : Elixir.Zeroconf.Machine.Registry.«cancel/2» reg4 r1 = .ok (.atom "error") := by
    simp [Elixir.Zeroconf.Machine.Registry.«cancel/2», reg4, Term.getMapKeys,
      Erlang.maps.«take/2», Term.mapLookup, hr13_ne]
  have hcan2 : Elixir.Zeroconf.Machine.Registry.«cancel/2» reg4 r2 = .ok (.atom "error") := by
    simp [Elixir.Zeroconf.Machine.Registry.«cancel/2», reg4, Term.getMapKeys,
      Erlang.maps.«take/2», Term.mapLookup, hr23_ne]
  have hdown2 : Elixir.Zeroconf.Machine.Registry.«owner_down/2» reg4 m1 = .ok (.tuple #[.nil, reg4]) := by
    simp [Elixir.Zeroconf.Machine.Registry.«owner_down/2», reg4, Term.getMapKeys,
      Erlang.maps.«take/2», Term.mapLookup, hm12_ne]
  unfold Elixir.Zeroconf.RegistryLawsTest.«owner_down_cleans_owner_and_preserves_other:ensures/10»
  simp only [Bind.bind, Except.bind, pure, Except.pure, hnew, hins1, Term.mapPut, hins2, hins3, hdown,
    hcan1, hcan2, hdown2]
  simp [reg4, lookup_by_ref_mkReg, lookup_by_backend_ref_mkReg, monitor_for_owner_mkReg,
    getMapKeys_monitors_mkReg, Erlang.maps.«find/2», Term.mapLookup,
    hr13_ne, hr23_ne, hb13_ne, hb23_ne, ho12_ne, hm12_ne]

theorem owner_down_unknown_is_noop (refs backend_refs monitors owners mon_ref : Term)
    (requires :
      Elixir.Zeroconf.RegistryLawsTest.«owner_down_unknown_is_noop:requires/5»
        refs backend_refs monitors owners mon_ref = .ok Term.true) :
    Elixir.Zeroconf.RegistryLawsTest.«owner_down_unknown_is_noop:ensures/5»
      refs backend_refs monitors owners mon_ref = .ok Term.true := by
  cases refs <;> simp [Elixir.Zeroconf.RegistryLawsTest.«owner_down_unknown_is_noop:requires/5»] at requires
  rename_i r_es
  cases backend_refs <;> simp at requires
  rename_i b_es
  cases monitors <;> simp at requires
  rename_i m_es
  cases owners <;> simp at requires
  rename_i o_es
  have hm_lk : Term.mapLookup m_es mon_ref = none := not_is_map_key_eq_none m_es mon_ref requires
  unfold Elixir.Zeroconf.RegistryLawsTest.«owner_down_unknown_is_noop:ensures/5»
  unfold Elixir.Zeroconf.Machine.Registry.«owner_down/2»
  have hgk : Term.getMapKeys
      [.atom "__struct__", .atom "backend_refs", .atom "monitors", .atom "owners", .atom "refs"]
      (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) =
      [.atom "Elixir.Zeroconf.Machine.Registry", .map b_es, .map m_es, .map o_es, .map r_es] := by
    simp [Term.getMapKeys]
  simp [hgk, Erlang.maps.«take/2», hm_lk]

private theorem valid_owner_entries_spec (t : Term) (r_es : List (Term × Term))
    (h : Elixir.Zeroconf.RegistryLawsTest.«valid_owner_entries?/2» t (.map r_es) = .ok Term.true) :
    ∃ xs : List Term, t = Term.list xs ∧
      ∀ r, r ∈ xs → match Term.mapLookup r_es r with
        | none => True
        | some e => ∃ bref, Term.getMapKeys [.atom "backend_ref"] e = [bref] := by
  cases t with
  | nil =>
    refine ⟨[], rfl, ?_⟩
    intro r hr; cases hr
  | cons hd tl =>
    unfold Elixir.Zeroconf.RegistryLawsTest.«valid_owner_entries?/2» at h
    simp only [Erlang.maps.«find/2»] at h
    cases hhd : Term.mapLookup r_es hd with
    | none =>
      simp only [hhd] at h
      obtain ⟨xs, rfl, hxs⟩ := valid_owner_entries_spec tl r_es h
      refine ⟨hd :: xs, rfl, ?_⟩
      intro r hr
      rcases List.mem_cons.mp hr with rfl | htl
      · simp [hhd]
      · exact hxs r htl
    | some entry =>
      simp only [hhd] at h
      cases hk : Term.getMapKeys [.atom "backend_ref"] entry with
      | nil => simp [hk, Term.true] at h
      | cons bref rest =>
        cases rest with
        | cons _ _ => simp [hk, Term.true] at h
        | nil =>
          simp only [Bind.bind, Except.bind, hk] at h
          obtain ⟨xs, rfl, hxs⟩ := valid_owner_entries_spec tl r_es h
          refine ⟨hd :: xs, rfl, ?_⟩
          intro r hr
          rcases List.mem_cons.mp hr with rfl | htl
          · simp [hhd]; exact ⟨bref, hk⟩
          · exact hxs r htl
  | _ => simp [Elixir.Zeroconf.RegistryLawsTest.«valid_owner_entries?/2», Term.true] at h

private theorem pop_refs_spec (xs : List Term) (r_es b_es : List (Term × Term)) (acc : Term)
    (h_entries : ∀ r, r ∈ xs → match Term.mapLookup r_es r with
      | none => True
      | some e => ∃ bref, Term.getMapKeys [.atom "backend_ref"] e = [bref]) :
    ∃ res_acc res_r res_b,
      Elixir.Zeroconf.Machine.Registry.«pop_refs/4» (Term.list xs) (.map r_es) (.map b_es) acc =
        .ok (.tuple #[res_acc, .map res_r, .map res_b]) ∧
      (∀ q, (∃ r ∈ xs, Term.compareExact (Term.fuel q r) q r = .eq) →
        Term.mapLookup res_r q = none) ∧
      (∀ q, (∀ r ∈ xs, Term.compareExact (Term.fuel q r) q r ≠ .eq) →
        Term.mapLookup res_r q = Term.mapLookup r_es q) ∧
      (∀ q, Term.mapLookup b_es q = none → Term.mapLookup res_b q = none) ∧
      (∀ q, (∃ r ∈ xs, ∃ e b,
          Term.mapLookup r_es r = some e ∧
          Term.getMapKeys [.atom "backend_ref"] e = [b] ∧
          Term.compareExact (Term.fuel q b) q b = .eq) →
        Term.mapLookup res_b q = none) ∧
      (∀ q, (∀ r ∈ xs, ∀ e b,
          Term.mapLookup r_es r = some e →
          Term.getMapKeys [.atom "backend_ref"] e = [b] →
          Term.compareExact (Term.fuel q b) q b ≠ .eq) →
        Term.mapLookup res_b q = Term.mapLookup b_es q) := by
  induction xs generalizing r_es b_es acc with
  | nil =>
    refine ⟨acc, r_es, b_es, by simp [Elixir.Zeroconf.Machine.Registry.«pop_refs/4»],
      ?_, ?_, ?_, ?_, ?_⟩
    · intro q ⟨_, hmem, _⟩; cases hmem
    · intro q _; rfl
    · intro q h; exact h
    · intro q ⟨_, hmem, _⟩; cases hmem
    · intro q _; rfl
  | cons hd tl ih =>
    unfold Elixir.Zeroconf.Machine.Registry.«pop_refs/4»
    simp only [Erlang.maps.«take/2»]
    cases hhd : Term.mapLookup r_es hd with
    | none =>
      have hsub : ∀ r, r ∈ tl → match Term.mapLookup r_es r with
          | none => True
          | some e => ∃ bref, Term.getMapKeys [.atom "backend_ref"] e = [bref] :=
        fun r hr => h_entries r (List.mem_cons_of_mem hd hr)
      obtain ⟨ra, rr, rb, hpop, hrem, hkeep, hb_mono, hb_rem, hb_keep⟩ := ih r_es b_es acc hsub
      refine ⟨ra, rr, rb, hpop, ?_, ?_, hb_mono, ?_, ?_⟩
      · intro q ⟨r, hr, heq⟩
        rcases List.mem_cons.mp hr with rfl | htl
        · by_cases hmem_tl : ∃ r' ∈ tl, Term.compareExact (Term.fuel q r') q r' = .eq
          · exact hrem q hmem_tl
          · have hnot : ∀ r' ∈ tl, Term.compareExact (Term.fuel q r') q r' ≠ .eq :=
              fun r' hr' h => hmem_tl ⟨r', hr', h⟩
            rw [hkeep q hnot, Term.mapLookup_congr heq, hhd]
        · exact hrem q ⟨r, htl, heq⟩
      · intro q hne
        exact hkeep q (fun r hr => hne r (List.mem_cons_of_mem hd hr))
      · intro q ⟨r, hr, e, b, hlk, hgb, hqb⟩
        rcases List.mem_cons.mp hr with rfl | htl
        · rw [hhd] at hlk; cases hlk
        · exact hb_rem q ⟨r, htl, e, b, hlk, hgb, hqb⟩
      · intro q hne
        exact hb_keep q (fun r hr => hne r (List.mem_cons_of_mem hd hr))
    | some entry =>
      have hent := h_entries hd (List.mem_cons_self ..)
      rw [hhd] at hent
      obtain ⟨bref, hbref⟩ := hent
      simp only [hbref, Erlang.maps.«remove/2», Bind.bind, Except.bind]
      let next_r := r_es.filter fun e => !Term.equalExact (Term.fuel hd e.1) hd e.1
      let next_b := b_es.filter fun e => !Term.equalExact (Term.fuel bref e.1) bref e.1
      have hsub : ∀ r, r ∈ tl → match Term.mapLookup next_r r with
          | none => True
          | some e => ∃ bref', Term.getMapKeys [.atom "backend_ref"] e = [bref'] := by
        intro r hr
        rw [mapLookup_remove]
        by_cases heq : Term.compareExact (Term.fuel r hd) r hd = .eq
        · simp [heq]
        · simp [heq]; exact h_entries r (List.mem_cons_of_mem hd hr)
      obtain ⟨ra, rr, rb, hpop, hrem, hkeep, hb_mono, hb_rem, hb_keep⟩ :=
        ih next_r next_b (.cons entry acc) hsub
      refine ⟨ra, rr, rb, hpop, ?_, ?_, ?_, ?_, ?_⟩
      · intro q ⟨r, hr, heq⟩
        rcases List.mem_cons.mp hr with rfl | htl
        · by_cases hmem_tl : ∃ r' ∈ tl, Term.compareExact (Term.fuel q r') q r' = .eq
          · exact hrem q hmem_tl
          · have hnot : ∀ r' ∈ tl, Term.compareExact (Term.fuel q r') q r' ≠ .eq :=
              fun r' hr' h => hmem_tl ⟨r', hr', h⟩
            rw [hkeep q hnot, mapLookup_remove]
            simp [heq]
        · exact hrem q ⟨r, htl, heq⟩
      · intro q hne
        rw [hkeep q (fun r hr => hne r (List.mem_cons_of_mem hd hr)), mapLookup_remove]
        simp [hne hd (List.mem_cons_self ..)]
      · intro q hnone
        apply hb_mono q
        rw [mapLookup_remove]
        by_cases heq : Term.compareExact (Term.fuel q bref) q bref = .eq
        · simp [heq]
        · simp [heq, hnone]
      · intro q ⟨r, hr, e, b, hlk, hgb, hqb⟩
        rcases List.mem_cons.mp hr with rfl | htl
        · rw [hhd] at hlk
          cases Option.some.inj hlk
          rw [hbref] at hgb
          cases (List.cons.inj hgb).1
          apply hb_mono q
          rw [mapLookup_remove]
          simp [hqb]
        · by_cases hr_hd : Term.compareExact (Term.fuel r hd) r hd = .eq
          · rw [Term.mapLookup_congr hr_hd, hhd] at hlk
            cases Option.some.inj hlk
            rw [hbref] at hgb
            cases (List.cons.inj hgb).1
            apply hb_mono q
            rw [mapLookup_remove]
            simp [hqb]
          · apply hb_rem q
            refine ⟨r, htl, e, b, ?_, hgb, hqb⟩
            rw [mapLookup_remove]
            simp [hr_hd, hlk]
      · intro q hne
        have hq_ne_bref : Term.compareExact (Term.fuel q bref) q bref ≠ .eq :=
          hne hd (List.mem_cons_self ..) entry bref hhd hbref
        have htl_ne : ∀ r ∈ tl, ∀ e b,
            Term.mapLookup next_r r = some e →
            Term.getMapKeys [.atom "backend_ref"] e = [b] →
            Term.compareExact (Term.fuel q b) q b ≠ .eq := by
          intro r hr e b hlk hgb
          rw [mapLookup_remove] at hlk
          by_cases hr_hd : Term.compareExact (Term.fuel r hd) r hd = .eq
          · simp [hr_hd] at hlk
          · simp [hr_hd] at hlk
            exact hne r (List.mem_cons_of_mem hd hr) e b hlk hgb
        rw [hb_keep q htl_ne, mapLookup_remove]
        simp [hq_ne_bref]

private theorem delete_ref_spec (xs : List Term) (ref : Term) :
    Elixir.Zeroconf.Machine.Registry.«delete_ref/2» (Term.list xs) ref =
      .ok (Term.list (xs.filter fun x => !Term.equalExact (Term.fuel x ref) x ref)) := by
  induction xs with
  | nil => rfl
  | cons hd tl ih =>
    unfold Elixir.Zeroconf.Machine.Registry.«delete_ref/2»
    simp only [Erlang.erlang.«=:=/2», Term.equalExact_eq_decide]
    by_cases h : Term.compareExact (Term.fuel hd ref) hd ref = .eq
    · simp [h, ih]
    · simp [h, ih]

private theorem list_contains_exact_spec (t target : Term) (found : Bool)
    (h : Elixir.Zeroconf.RegistryLawsTest.«list_contains_exact?/3» t target
        (if found then Term.true else Term.false) = .ok Term.true) :
    ∃ xs : List Term, t = Term.list xs ∧
      (found = true ∨ ∃ x ∈ xs, Term.compareExact (Term.fuel x target) x target = .eq) := by
  cases t with
  | nil =>
    cases found with
    | false => simp [Elixir.Zeroconf.RegistryLawsTest.«list_contains_exact?/3», Term.true, Term.false] at h
    | true => exact ⟨[], rfl, Or.inl rfl⟩
  | cons hd tl =>
    unfold Elixir.Zeroconf.RegistryLawsTest.«list_contains_exact?/3» at h
    cases found with
    | true =>
      simp only [↓reduceIte, Lynx.Except.orElse, Term.true, Bind.bind, Except.bind] at h
      obtain ⟨xs, rfl, _⟩ := list_contains_exact_spec tl target true h
      exact ⟨hd :: xs, rfl, Or.inl rfl⟩
    | false =>
      simp only [Bool.false_eq_true, ↓reduceIte, Lynx.Except.orElse, Term.false,
        Erlang.erlang.«=:=/2», Term.equalExact_eq_decide, Bind.bind, Except.bind] at h
      by_cases heq : Term.compareExact (Term.fuel hd target) hd target = .eq
      · simp only [heq, decide_true, ↓reduceIte] at h
        obtain ⟨xs, rfl, _⟩ := list_contains_exact_spec tl target true h
        exact ⟨hd :: xs, rfl, Or.inr ⟨hd, List.mem_cons_self .., heq⟩⟩
      · simp only [heq, decide_false, Bool.false_eq_true, ↓reduceIte] at h
        obtain ⟨xs, rfl, hres⟩ := list_contains_exact_spec tl target false h
        rcases hres with hbot | ⟨x, hx, hxt⟩
        · cases hbot
        · exact ⟨hd :: xs, rfl, Or.inr ⟨x, List.mem_cons_of_mem hd hx, hxt⟩⟩
  | _ => simp [Elixir.Zeroconf.RegistryLawsTest.«list_contains_exact?/3», Term.true] at h

private theorem list_contains_exact_congr {a b target : Term}
    (heq : Term.compareExact (Term.fuel a b) a b = .eq)
    (h : Elixir.Zeroconf.RegistryLawsTest.«list_contains_exact?/2» b target = .ok Term.true) :
    ∃ xs : List Term, a = Term.list xs ∧
      ∃ x ∈ xs, Term.compareExact (Term.fuel x target) x target = .eq := by
  unfold Elixir.Zeroconf.RegistryLawsTest.«list_contains_exact?/2» at h
  obtain ⟨ys, rfl, hres⟩ := list_contains_exact_spec b target false h
  rcases hres with hbot | ⟨y0, hy0_mem, hy0_eq⟩
  · cases hbot
  · have haux : ∀ (ys : List Term) (a : Term),
        Term.compareExact (Term.fuel a (Term.list ys)) a (Term.list ys) = .eq →
        (∃ y ∈ ys, Term.compareExact (Term.fuel y target) y target = .eq) →
        ∃ xs : List Term, a = Term.list xs ∧
          ∃ x ∈ xs, Term.compareExact (Term.fuel x target) x target = .eq := by
      intro ys
      induction ys with
      | nil => intro _ _ ⟨_, hm, _⟩; cases hm
      | cons y yt ih =>
        intro a ha ⟨y', hy'_mem, hy'_eq⟩
        have hsym := Term.compareExact_eq_symm ha
        obtain ⟨ah, at_, ha_eq⟩ := Term.cons_compareExact_eq y (Term.list yt) a hsym
        subst ha_eq
        have hcons := Term.compareExact_cons y (Term.list yt) ah at_
        rw [hcons] at hsym
        have hh : Term.compareExact (Term.fuel y ah) y ah = .eq := by
          cases h1 : Term.compareExact (Term.fuel y ah) y ah <;> simp [h1] at hsym
          rfl
        have ht : Term.compareExact (Term.fuel (Term.list yt) at_) (Term.list yt) at_ = .eq := by
          simpa [hh] using hsym
        rcases List.mem_cons.mp hy'_mem with rfl | hmem_tl
        · have htail_list : ∀ (zs : List Term) (t : Term),
              Term.compareExact (Term.fuel t (Term.list zs)) t (Term.list zs) = .eq →
              ∃ xs : List Term, t = Term.list xs := by
            intro zs
            induction zs with
            | nil => intro t ht0; exact ⟨[], (Term.compareExact_eq_nil t).mp ht0⟩
            | cons z zt ihz =>
              intro t ht0
              have hs0 := Term.compareExact_eq_symm ht0
              obtain ⟨th, tt, ht_eq⟩ := Term.cons_compareExact_eq z (Term.list zt) t hs0
              subst ht_eq
              rw [Term.compareExact_cons] at hs0
              have hzh : Term.compareExact (Term.fuel z th) z th = .eq := by
                cases h1 : Term.compareExact (Term.fuel z th) z th <;> simp [h1] at hs0
                rfl
              have hzt : Term.compareExact (Term.fuel (Term.list zt) tt) (Term.list zt) tt = .eq := by
                simpa [hzh] using hs0
              obtain ⟨xt, rfl⟩ := ihz tt (Term.compareExact_eq_symm hzt)
              exact ⟨th :: xt, rfl⟩
          obtain ⟨xt, rfl⟩ := htail_list yt at_ (Term.compareExact_eq_symm ht)
          refine ⟨ah :: xt, rfl, ah, List.mem_cons_self ..,
            Term.compareExact_eq_trans (Term.compareExact_eq_symm hh) hy'_eq⟩
        · obtain ⟨xt, rfl, x, hx_mem, hx_eq⟩ := ih at_ (Term.compareExact_eq_symm ht) ⟨y', hmem_tl, hy'_eq⟩
          exact ⟨ah :: xt, rfl, x, List.mem_cons_of_mem ah hx_mem, hx_eq⟩
    exact haux ys a heq ⟨y0, hy0_mem, hy0_eq⟩

private theorem owner_has_bref_cons (hd : Term) (tl : List Term)
    (r_es : List (Term × Term)) (bref : Term) :
    Elixir.Zeroconf.RegistryLawsTest.«owner_has_bref?/3» (Term.list (hd :: tl)) (.map r_es) bref =
      match Term.mapLookup r_es hd with
      | some entry =>
        match Term.getMapKeys [.atom "backend_ref"] entry with
        | [b0] =>
          if Term.compareExact (Term.fuel b0 bref) b0 bref = .eq then .ok Term.true
          else Elixir.Zeroconf.RegistryLawsTest.«owner_has_bref?/3» (Term.list tl) (.map r_es) bref
        | _ => Elixir.Zeroconf.RegistryLawsTest.«owner_has_bref?/3» (Term.list tl) (.map r_es) bref
      | none => Elixir.Zeroconf.RegistryLawsTest.«owner_has_bref?/3» (Term.list tl) (.map r_es) bref := by
  conv => lhs; unfold Elixir.Zeroconf.RegistryLawsTest.«owner_has_bref?/3»
  simp only [Erlang.maps.«find/2», Bind.bind, Except.bind]
  cases hlk : Term.mapLookup r_es hd with
  | none => simp
  | some entry =>
    cases hgb : Term.getMapKeys [.atom "backend_ref"] entry with
    | nil => simp [hgb]
    | cons b0 rest =>
      cases rest with
      | cons _ _ => simp [hgb]
      | nil =>
        by_cases hbe : Term.compareExact (Term.fuel b0 bref) b0 bref = .eq
        · simp [hgb, hbe, Erlang.erlang.«=:=/2», Term.equalExact_eq_decide, Term.true]
        · simp [hgb, hbe, Erlang.erlang.«=:=/2», Term.equalExact_eq_decide, Term.false]

private theorem owner_has_bref_true_iff (xs : List Term) (r_es : List (Term × Term)) (bref : Term) :
    Elixir.Zeroconf.RegistryLawsTest.«owner_has_bref?/3» (Term.list xs) (.map r_es) bref = .ok Term.true ↔
      ∃ r ∈ xs, ∃ e b,
        Term.mapLookup r_es r = some e ∧
        Term.getMapKeys [.atom "backend_ref"] e = [b] ∧
        Term.compareExact (Term.fuel b bref) b bref = .eq := by
  induction xs with
  | nil =>
    simp [Elixir.Zeroconf.RegistryLawsTest.«owner_has_bref?/3», Term.true]
  | cons hd tl ih =>
    rw [owner_has_bref_cons]
    cases hlk : Term.mapLookup r_es hd with
    | none =>
      dsimp only
      rw [ih]
      constructor
      · rintro ⟨r, hr, e, b, h1, h2, h3⟩; exact ⟨r, List.mem_cons_of_mem hd hr, e, b, h1, h2, h3⟩
      · rintro ⟨r, hr, e, b, h1, h2, h3⟩
        rcases List.mem_cons.mp hr with rfl | htl
        · rw [hlk] at h1; cases h1
        · exact ⟨r, htl, e, b, h1, h2, h3⟩
    | some entry =>
      dsimp only
      cases hgb : Term.getMapKeys [.atom "backend_ref"] entry with
      | nil =>
        simp only [ih]
        constructor
        · rintro ⟨r, hr, e, b, h1, h2, h3⟩; exact ⟨r, List.mem_cons_of_mem hd hr, e, b, h1, h2, h3⟩
        · rintro ⟨r, hr, e, b, h1, h2, h3⟩
          rcases List.mem_cons.mp hr with rfl | htl
          · rw [hlk] at h1; cases Option.some.inj h1; rw [hgb] at h2; cases h2
          · exact ⟨r, htl, e, b, h1, h2, h3⟩
      | cons b0 rest =>
        cases rest with
        | cons _ _ =>
          simp only [ih]
          constructor
          · rintro ⟨r, hr, e, b, h1, h2, h3⟩; exact ⟨r, List.mem_cons_of_mem hd hr, e, b, h1, h2, h3⟩
          · rintro ⟨r, hr, e, b, h1, h2, h3⟩
            rcases List.mem_cons.mp hr with rfl | htl
            · rw [hlk] at h1; cases Option.some.inj h1; rw [hgb] at h2; cases h2
            · exact ⟨r, htl, e, b, h1, h2, h3⟩
        | nil =>
          by_cases hbe : Term.compareExact (Term.fuel b0 bref) b0 bref = .eq
          · simp only [hbe, ↓reduceIte, true_iff]
            exact ⟨hd, List.mem_cons_self .., entry, b0, hlk, hgb, hbe⟩
          · simp only [hbe, ↓reduceIte, ih]
            constructor
            · rintro ⟨r, hr, e, b, h1, h2, h3⟩; exact ⟨r, List.mem_cons_of_mem hd hr, e, b, h1, h2, h3⟩
            · rintro ⟨r, hr, e, b, h1, h2, h3⟩
              rcases List.mem_cons.mp hr with rfl | htl
              · rw [hlk] at h1; cases Option.some.inj h1
                rw [hgb] at h2; cases (List.cons.inj h2).1
                exact absurd h3 hbe
              · exact ⟨r, htl, e, b, h1, h2, h3⟩

private theorem owner_has_bref_false_iff (xs : List Term) (r_es : List (Term × Term)) (bref : Term) :
    Elixir.Zeroconf.RegistryLawsTest.«owner_has_bref?/3» (Term.list xs) (.map r_es) bref = .ok Term.false ↔
      ∀ r ∈ xs, ∀ e b,
        Term.mapLookup r_es r = some e →
        Term.getMapKeys [.atom "backend_ref"] e = [b] →
        Term.compareExact (Term.fuel b bref) b bref ≠ .eq := by
  induction xs with
  | nil =>
    simp [Elixir.Zeroconf.RegistryLawsTest.«owner_has_bref?/3», Term.false]
  | cons hd tl ih =>
    rw [owner_has_bref_cons]
    cases hlk : Term.mapLookup r_es hd with
    | none =>
      dsimp only
      rw [ih]
      constructor
      · intro h r hr e b h1 h2
        rcases List.mem_cons.mp hr with rfl | htl
        · rw [hlk] at h1; cases h1
        · exact h r htl e b h1 h2
      · intro h r hr e b h1 h2; exact h r (List.mem_cons_of_mem hd hr) e b h1 h2
    | some entry =>
      dsimp only
      cases hgb : Term.getMapKeys [.atom "backend_ref"] entry with
      | nil =>
        simp only [ih]
        constructor
        · intro h r hr e b h1 h2
          rcases List.mem_cons.mp hr with rfl | htl
          · rw [hlk] at h1; cases Option.some.inj h1; rw [hgb] at h2; cases h2
          · exact h r htl e b h1 h2
        · intro h r hr e b h1 h2; exact h r (List.mem_cons_of_mem hd hr) e b h1 h2
      | cons b0 rest =>
        cases rest with
        | cons _ _ =>
          simp only [ih]
          constructor
          · intro h r hr e b h1 h2
            rcases List.mem_cons.mp hr with rfl | htl
            · rw [hlk] at h1; cases Option.some.inj h1; rw [hgb] at h2; cases h2
            · exact h r htl e b h1 h2
          · intro h r hr e b h1 h2; exact h r (List.mem_cons_of_mem hd hr) e b h1 h2
        | nil =>
          by_cases hbe : Term.compareExact (Term.fuel b0 bref) b0 bref = .eq
          · simp only [hbe, ↓reduceIte]
            constructor
            · intro h; simp [Term.true, Term.false] at h
            · intro h; exact absurd hbe (h hd (List.mem_cons_self ..) entry b0 hlk hgb)
          · simp only [hbe, ↓reduceIte, ih]
            constructor
            · intro h r hr e b h1 h2
              rcases List.mem_cons.mp hr with rfl | htl
              · rw [hlk] at h1; cases Option.some.inj h1
                rw [hgb] at h2; cases (List.cons.inj h2).1
                exact hbe
              · exact h r htl e b h1 h2
            · intro h r hr e b h1 h2; exact h r (List.mem_cons_of_mem hd hr) e b h1 h2

private theorem mem_exact_true_iff (xs : List Term) (target : Term) :
    Elixir.Zeroconf.RegistryLawsTest.«mem_exact?/2» (Term.list xs) target = .ok Term.true ↔
      ∃ r ∈ xs, Term.compareExact (Term.fuel r target) r target = .eq := by
  induction xs with
  | nil =>
    simp [Elixir.Zeroconf.RegistryLawsTest.«mem_exact?/2», Term.true]
  | cons hd tl ih =>
    unfold Elixir.Zeroconf.RegistryLawsTest.«mem_exact?/2»
    simp only [Erlang.erlang.«=:=/2», Term.equalExact_eq_decide]
    by_cases h : Term.compareExact (Term.fuel hd target) hd target = .eq
    · simp [h, Term.true]
    · simp only [h, decide_false, Bool.false_eq_true, ↓reduceIte,
        Lynx.Except.guard, Lynx.Except.tryWith, Term.true, Term.false,
        List.mem_cons, exists_eq_or_imp, false_or]
      exact ih

private theorem mem_exact_false_iff (xs : List Term) (target : Term) :
    Elixir.Zeroconf.RegistryLawsTest.«mem_exact?/2» (Term.list xs) target = .ok Term.false ↔
      ∀ r ∈ xs, Term.compareExact (Term.fuel r target) r target ≠ .eq := by
  induction xs with
  | nil =>
    simp [Elixir.Zeroconf.RegistryLawsTest.«mem_exact?/2», Term.false]
  | cons hd tl ih =>
    unfold Elixir.Zeroconf.RegistryLawsTest.«mem_exact?/2»
    simp only [Erlang.erlang.«=:=/2», Term.equalExact_eq_decide]
    by_cases h : Term.compareExact (Term.fuel hd target) hd target = .eq
    · simp [h, Term.true, Term.false]
    · simp only [h, decide_false, Bool.false_eq_true, ↓reduceIte,
        Lynx.Except.guard, Lynx.Except.tryWith, Term.false,
        List.mem_cons, forall_eq_or_imp, true_and, ne_eq, not_false_eq_true]
      exact ih

private theorem valid_owner_entries_congr {a b : Term} {r_es : List (Term × Term)}
    (heq : Term.compareExact (Term.fuel a b) a b = .eq)
    (h : Elixir.Zeroconf.RegistryLawsTest.«valid_owner_entries?/2» b (.map r_es) = .ok Term.true) :
    ∃ xs : List Term, a = Term.list xs ∧
      (∀ r, r ∈ xs → match Term.mapLookup r_es r with
        | none => True
        | some e => ∃ bref, Term.getMapKeys [.atom "backend_ref"] e = [bref]) ∧
      (∀ t, Elixir.Zeroconf.RegistryLawsTest.«mem_exact?/2» b t =
        Elixir.Zeroconf.RegistryLawsTest.«mem_exact?/2» (Term.list xs) t) ∧
      (∀ q, Elixir.Zeroconf.RegistryLawsTest.«owner_has_bref?/3» b (.map r_es) q =
        Elixir.Zeroconf.RegistryLawsTest.«owner_has_bref?/3» (Term.list xs) (.map r_es) q) := by
  obtain ⟨ys, rfl, hys⟩ := valid_owner_entries_spec b r_es h
  induction ys generalizing a with
  | nil =>
    have ha : a = .nil := (Term.compareExact_eq_nil a).mp heq
    refine ⟨[], ha, ?_, ?_, ?_⟩
    · intro r hr; cases hr
    · intro t; rfl
    · intro q; rfl
  | cons y yt ih =>
    have hsym := Term.compareExact_eq_symm heq
    obtain ⟨ah, at_, ha_eq⟩ := Term.cons_compareExact_eq y (Term.list yt) a hsym
    subst ha_eq
    have hcons := Term.compareExact_cons y (Term.list yt) ah at_
    rw [hcons] at hsym
    have hh : Term.compareExact (Term.fuel y ah) y ah = .eq := by
      cases h1 : Term.compareExact (Term.fuel y ah) y ah <;> simp [h1] at hsym
      rfl
    have ht : Term.compareExact (Term.fuel (Term.list yt) at_) (Term.list yt) at_ = .eq := by
      simpa [hh] using hsym
    have hyt_valid : Elixir.Zeroconf.RegistryLawsTest.«valid_owner_entries?/2» (Term.list yt) (.map r_es) = .ok Term.true := by
      unfold Elixir.Zeroconf.RegistryLawsTest.«valid_owner_entries?/2» at h
      simp only [Erlang.maps.«find/2»] at h
      cases hylk : Term.mapLookup r_es y with
      | none => simp only [hylk] at h; exact h
      | some entry =>
        simp only [hylk] at h
        cases hk : Term.getMapKeys [.atom "backend_ref"] entry with
        | nil => simp [hk, Term.true] at h
        | cons bref rest =>
          cases rest with
          | cons _ _ => simp [hk, Term.true] at h
          | nil => simp only [Bind.bind, Except.bind, hk] at h; exact h
    have hyt_entries : ∀ r, r ∈ yt → match Term.mapLookup r_es r with
        | none => True
        | some e => ∃ bref, Term.getMapKeys [.atom "backend_ref"] e = [bref] :=
      fun r hr => hys r (List.mem_cons_of_mem y hr)
    obtain ⟨xt, hxt_eq, hxt, hmem_eq, hbref_eq⟩ := ih hyt_entries (Term.compareExact_eq_symm ht) hyt_valid
    subst hxt_eq
    refine ⟨ah :: xt, rfl, ?_, ?_, ?_⟩
    · intro r hr
      rcases List.mem_cons.mp hr with rfl | htl
      · have hlk := Term.mapLookup_congr (Term.compareExact_eq_symm hh) r_es
        rw [hlk]
        exact hys y (List.mem_cons_self ..)
      · exact hxt r htl
    · intro t
      unfold Elixir.Zeroconf.RegistryLawsTest.«mem_exact?/2»
      simp only [Erlang.erlang.«=:=/2», Term.equalExact_eq_decide]
      have hcongr : (Term.compareExact (Term.fuel y t) y t = .eq) ↔
          (Term.compareExact (Term.fuel ah t) ah t = .eq) := by
        constructor
        · intro hy; exact Term.compareExact_eq_trans (Term.compareExact_eq_symm hh) hy
        · intro ha; exact Term.compareExact_eq_trans hh ha
      by_cases hy : Term.compareExact (Term.fuel y t) y t = .eq
      · simp [hy, hcongr.mp hy, Term.true]
      · have ha : Term.compareExact (Term.fuel ah t) ah t ≠ .eq := fun h' => hy (hcongr.mpr h')
        simp [hy, ha, Term.false, hmem_eq t]
    · intro q
      unfold Elixir.Zeroconf.RegistryLawsTest.«owner_has_bref?/3»
      have hlk := Term.mapLookup_congr hh r_es
      simp only [Erlang.maps.«find/2», hlk, hbref_eq q]

theorem cancel_last_ref_demonitors_and_preserves_frame
    (refs backend_refs monitors owners ref bref owner mon_ref other_ref other_bref other_owner other_mon : Term)
    (requires :
      Elixir.Zeroconf.RegistryLawsTest.«cancel_last_ref_demonitors_and_preserves_frame:requires/12»
        refs backend_refs monitors owners ref bref owner mon_ref other_ref other_bref other_owner other_mon =
        .ok Term.true) :
    Elixir.Zeroconf.RegistryLawsTest.«cancel_last_ref_demonitors_and_preserves_frame:ensures/12»
      refs backend_refs monitors owners ref bref owner mon_ref other_ref other_bref other_owner other_mon =
      .ok Term.true := by
  cases refs <;> simp [Elixir.Zeroconf.RegistryLawsTest.«cancel_last_ref_demonitors_and_preserves_frame:requires/12»] at requires
  rename_i r_es
  cases backend_refs <;> simp at requires
  rename_i b_es
  cases monitors <;> simp at requires
  rename_i m_es
  cases owners <;> simp at requires
  rename_i o_es
  simp only [and_assoc] at requires
  rcases requires with ⟨hr_eq, hm_eq, h_or, h_ob, h_oo, h_om, h_ob_ne⟩
  simp only [Erlang.maps.«find/2»] at hr_eq hm_eq
  cases hr : Term.mapLookup r_es ref with
  | none =>
    rw [hr] at hr_eq
    simp only [Erlang.erlang.«=:=/2»] at hr_eq
    have := atom_ne_tuple "error" #[.atom "ok", mkEntry ref bref owner mon_ref]
    simp [this, Term.false] at hr_eq
  | some fe =>
    rw [hr] at hr_eq
    have hfe : Term.compareExact (Term.fuel fe (mkEntry ref bref owner mon_ref))
        fe (mkEntry ref bref owner mon_ref) = .eq :=
      compareExact_ok_tuple (by simpa [Erlang.erlang.«=:=/2»] using hr_eq)
    obtain ⟨es, fb, fm, fo, hfe_eq, hgk_fe, hfb, hfm, hfo⟩ := compareExact_eq_mkEntry hfe
    cases hm : Term.mapLookup m_es mon_ref with
    | none =>
      rw [hm] at hm_eq
      simp only [Erlang.erlang.«=:=/2»] at hm_eq
      have := atom_ne_tuple "error" #[.atom "ok", .tuple #[owner, Term.list [ref]]]
      simp [this, Term.false] at hm_eq
    | some found_pair =>
      rw [hm] at hm_eq
      have hfp : Term.compareExact (Term.fuel found_pair (.tuple #[owner, Term.list [ref]]))
          found_pair (.tuple #[owner, Term.list [ref]]) = .eq :=
        compareExact_ok_tuple (by simpa [Erlang.erlang.«=:=/2»] using hm_eq)
      obtain ⟨mo, frs, rfl, hmo, hfrs⟩ := compareExact_eq_tuple2 hfp
      have hsym_frs := Term.compareExact_eq_symm hfrs
      obtain ⟨r0, rt, hfrs_eq⟩ := Term.cons_compareExact_eq ref .nil frs hsym_frs
      subst hfrs_eq
      rw [Term.compareExact_cons] at hsym_frs
      have hr0 : Term.compareExact (Term.fuel ref r0) ref r0 = .eq := by
        cases h1 : Term.compareExact (Term.fuel ref r0) ref r0 <;> simp [h1] at hsym_frs
        rfl
      have hrt : Term.compareExact (Term.fuel .nil rt) .nil rt = .eq := by simpa [hr0] using hsym_frs
      have hrt_nil : rt = .nil := (Term.compareExact_eq_nil rt).mp (Term.compareExact_eq_symm hrt)
      subst hrt_nil
      have hdel : Elixir.Zeroconf.Machine.Registry.«delete_ref/2» (.cons r0 .nil) ref = .ok .nil := by
        have h := delete_ref_spec [r0] ref
        simpa [Term.list, Term.equalExact_eq_decide, Term.compareExact_eq_symm hr0] using h
      have hm_fm : Term.mapLookup m_es fm = some (.tuple #[mo, .cons r0 .nil]) := by
        rw [Term.mapLookup_congr hfm, hm]
      have hmo_fo : Term.compareExact (Term.fuel mo fo) mo fo = .eq :=
        Term.compareExact_eq_trans hmo (Term.compareExact_eq_symm hfo)
      let next_r := r_es.filter fun e => !Term.equalExact (Term.fuel ref e.1) ref e.1
      let next_b := b_es.filter fun e => !Term.equalExact (Term.fuel fb e.1) fb e.1
      let next_m := m_es.filter fun e => !Term.equalExact (Term.fuel fm e.1) fm e.1
      let next_o := o_es.filter fun e => !Term.equalExact (Term.fuel fo e.1) fo e.1
      have hgk_full : Term.getMapKeys
          [.atom "__struct__", .atom "backend_refs", .atom "monitors", .atom "owners", .atom "refs"]
          (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) =
          [.atom "Elixir.Zeroconf.Machine.Registry", .map b_es, .map m_es, .map o_es, .map r_es] := by
        simp [Term.getMapKeys]
      have hcan : Elixir.Zeroconf.Machine.Registry.«cancel/2»
          (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) ref =
          .ok (.tuple #[.atom "ok", fe, .atom "demonitor",
            mkReg (.map next_r) (.map next_b) (.map next_m) (.map next_o)]) := by
        unfold Elixir.Zeroconf.Machine.Registry.«cancel/2»
        simp only [hgk_full, Erlang.maps.«take/2», hr, hgk_fe, Erlang.maps.«remove/2»,
          Bind.bind, Except.bind]
        unfold Elixir.Zeroconf.Machine.Registry.«remove_owner_ref/5»
        simp only [Erlang.maps.«find/2», hm_fm, Erlang.erlang.«=:=/2», Term.equalExact_eq_decide,
          hmo_fo, decide_true, Lynx.Except.guard, Lynx.Except.tryWith, Term.true,
          hdel, Erlang.maps.«remove/2», Erlang.erlang.«is_map/1»,
          update_mkReg_refs, update_mkReg_brefs, update_mkReg_monitors, update_mkReg_owners,
          Bind.bind, Except.bind, pure, next_r, next_b, next_m, next_o]
        rfl
      have h_or_ne := ne_of_neq h_or
      have h_ob_ne_b := ne_of_neq h_ob
      have h_oo_ne := ne_of_neq h_oo
      have h_om_ne := ne_of_neq h_om
      have h_r_none : Term.mapLookup next_r ref = none := by
        rw [show Term.mapLookup next_r ref = _ from mapLookup_remove r_es ref ref]; simp
      have h_b_none : Term.mapLookup next_b bref = none := by
        rw [show Term.mapLookup next_b bref = _ from mapLookup_remove b_es fb bref]
        simp [Term.compareExact_eq_symm hfb]
      have h_o_none : Term.mapLookup next_o owner = none := by
        rw [show Term.mapLookup next_o owner = _ from mapLookup_remove o_es fo owner]
        simp [Term.compareExact_eq_symm hfo]
      have h_m_none : Term.mapLookup next_m mon_ref = none := by
        rw [show Term.mapLookup next_m mon_ref = _ from mapLookup_remove m_es fm mon_ref]
        simp [Term.compareExact_eq_symm hfm]
      have h_or_eq : Term.mapLookup next_r other_ref = Term.mapLookup r_es other_ref := by
        rw [show Term.mapLookup next_r other_ref = _ from mapLookup_remove r_es ref other_ref]
        simp [h_or_ne]
      have h_ob_fb_ne : Term.compareExact (Term.fuel other_bref fb) other_bref fb ≠ .eq :=
        fun h => h_ob_ne_b (Term.compareExact_eq_trans h hfb)
      have h_ob_eq : Term.mapLookup next_b other_bref = Term.mapLookup b_es other_bref := by
        rw [show Term.mapLookup next_b other_bref = _ from mapLookup_remove b_es fb other_bref]
        simp [h_ob_fb_ne]
      have h_oo_fo_ne : Term.compareExact (Term.fuel other_owner fo) other_owner fo ≠ .eq :=
        fun h => h_oo_ne (Term.compareExact_eq_trans h hfo)
      have h_oo_eq : Term.mapLookup next_o other_owner = Term.mapLookup o_es other_owner := by
        rw [show Term.mapLookup next_o other_owner = _ from mapLookup_remove o_es fo other_owner]
        simp [h_oo_fo_ne]
      have h_om_fm_ne : Term.compareExact (Term.fuel other_mon fm) other_mon fm ≠ .eq :=
        fun h => h_om_ne (Term.compareExact_eq_trans h hfm)
      have h_om_eq : Term.mapLookup next_m other_mon = Term.mapLookup m_es other_mon := by
        rw [show Term.mapLookup next_m other_mon = _ from mapLookup_remove m_es fm other_mon]
        simp [h_om_fm_ne]
      have hcan2 : Elixir.Zeroconf.Machine.Registry.«cancel/2»
          (mkReg (.map next_r) (.map next_b) (.map next_m) (.map next_o)) ref = .ok (.atom "error") := by
        unfold Elixir.Zeroconf.Machine.Registry.«cancel/2»
        have hgk2 : Term.getMapKeys
            [.atom "__struct__", .atom "backend_refs", .atom "monitors", .atom "owners", .atom "refs"]
            (mkReg (.map next_r) (.map next_b) (.map next_m) (.map next_o)) =
            [.atom "Elixir.Zeroconf.Machine.Registry", .map next_b, .map next_m, .map next_o, .map next_r] := by
          simp [Term.getMapKeys]
        simp [hgk2, Erlang.maps.«take/2», h_r_none]
      unfold Elixir.Zeroconf.RegistryLawsTest.«cancel_last_ref_demonitors_and_preserves_frame:ensures/12»
      simp only [Bind.bind, Except.bind, pure, Except.pure, hcan, hcan2,
        lookup_by_ref_mkReg, lookup_by_backend_ref_mkReg, monitor_for_owner_mkReg,
        getMapKeys_monitors_mkReg, getMapKeys_backend_refs_mkReg,
        Erlang.maps.«find/2», h_r_none, h_b_none, h_o_none, h_m_none,
        h_or_eq, h_ob_eq, h_oo_eq, h_om_eq]
      have hfe_eq_true : Erlang.erlang.«=:=/2» fe (mkEntry ref bref owner mon_ref) = .ok Term.true := by
        simp [Erlang.erlang.«=:=/2», Term.equalExact_eq_decide, hfe]
      simp only [hfe_eq_true]
      cases h_ob_lk : Term.mapLookup b_es other_bref with
      | none =>
        cases Term.mapLookup r_es other_ref <;> cases Term.mapLookup o_es other_owner <;>
          cases Term.mapLookup m_es other_mon <;> simp
      | some found_r =>
        have hfr_ne : Term.compareExact (Term.fuel found_r ref) found_r ref ≠ .eq := by
          intro heq
          simp [Erlang.maps.«find/2», h_ob_lk, Erlang.erlang.«=/=/2»,
            Term.compareExact_tuple, List.compareLex, heq] at h_ob_ne
        have h_fr_eq : Term.mapLookup next_r found_r = Term.mapLookup r_es found_r := by
          rw [show Term.mapLookup next_r found_r = _ from mapLookup_remove r_es ref found_r]
          simp [hfr_ne]
        simp only [h_fr_eq]
        cases Term.mapLookup r_es found_r <;> cases Term.mapLookup r_es other_ref <;>
          cases Term.mapLookup o_es other_owner <;> cases Term.mapLookup m_es other_mon <;> simp

theorem cancel_shared_owner_keeps_monitor_and_preserves_frame
    (refs backend_refs monitors owners ref bref owner mon_ref owner_refs sibling_ref
      other_ref other_bref other_owner other_mon : Term)
    (requires :
      Elixir.Zeroconf.RegistryLawsTest.«cancel_shared_owner_keeps_monitor_and_preserves_frame:requires/14»
        refs backend_refs monitors owners ref bref owner mon_ref owner_refs sibling_ref
        other_ref other_bref other_owner other_mon = .ok Term.true) :
    Elixir.Zeroconf.RegistryLawsTest.«cancel_shared_owner_keeps_monitor_and_preserves_frame:ensures/14»
      refs backend_refs monitors owners ref bref owner mon_ref owner_refs sibling_ref
      other_ref other_bref other_owner other_mon = .ok Term.true := by
  cases refs <;> simp [Elixir.Zeroconf.RegistryLawsTest.«cancel_shared_owner_keeps_monitor_and_preserves_frame:requires/14»] at requires
  rename_i r_es
  cases backend_refs <;> simp at requires
  rename_i b_es
  cases monitors <;> simp at requires
  rename_i m_es
  cases owners <;> simp at requires
  rename_i o_es
  simp only [and_assoc] at requires
  rcases requires with ⟨hr_eq, hm_eq, hcont, hsib_ne, h_or, h_ob, h_oo, h_om, h_ob_ne⟩
  simp only [Erlang.maps.«find/2»] at hr_eq hm_eq
  cases hr : Term.mapLookup r_es ref with
  | none =>
    rw [hr] at hr_eq
    simp only [Erlang.erlang.«=:=/2»] at hr_eq
    have := atom_ne_tuple "error" #[.atom "ok", mkEntry ref bref owner mon_ref]
    simp [this, Term.false] at hr_eq
  | some fe =>
    rw [hr] at hr_eq
    have hfe : Term.compareExact (Term.fuel fe (mkEntry ref bref owner mon_ref))
        fe (mkEntry ref bref owner mon_ref) = .eq :=
      compareExact_ok_tuple (by simpa [Erlang.erlang.«=:=/2»] using hr_eq)
    obtain ⟨es, fb, fm, fo, hfe_eq, hgk_fe, hfb, hfm, hfo⟩ := compareExact_eq_mkEntry hfe
    cases hm : Term.mapLookup m_es mon_ref with
    | none =>
      rw [hm] at hm_eq
      simp only [Erlang.erlang.«=:=/2»] at hm_eq
      have := atom_ne_tuple "error" #[.atom "ok", .tuple #[owner, owner_refs]]
      simp [this, Term.false] at hm_eq
    | some found_pair =>
      rw [hm] at hm_eq
      have hfp : Term.compareExact (Term.fuel found_pair (.tuple #[owner, owner_refs]))
          found_pair (.tuple #[owner, owner_refs]) = .eq :=
        compareExact_ok_tuple (by simpa [Erlang.erlang.«=:=/2»] using hm_eq)
      obtain ⟨mo, frs, rfl, hmo, hfrs⟩ := compareExact_eq_tuple2 hfp
      obtain ⟨xs, hfrs_eq, sib_x, hsib_mem, hsib_x_eq⟩ := list_contains_exact_congr hfrs hcont
      subst hfrs_eq
      have hsib_ne_ref := ne_of_neq hsib_ne
      have hsib_x_ne_ref : Term.compareExact (Term.fuel sib_x ref) sib_x ref ≠ .eq :=
        fun h => hsib_ne_ref (Term.compareExact_eq_trans (Term.compareExact_eq_symm hsib_x_eq) h)
      let rem := xs.filter fun x => !Term.equalExact (Term.fuel x ref) x ref
      have hsib_in_rem : sib_x ∈ rem := by
        simp [rem, List.mem_filter, hsib_mem, Term.equalExact_eq_decide, hsib_x_ne_ref]
      have hrem_ne_nil : rem ≠ [] := fun h => by rw [h] at hsib_in_rem; cases hsib_in_rem
      obtain ⟨rh, rt, hrem_cons⟩ : ∃ rh rt, rem = rh :: rt := by
        cases h : rem with
        | nil => exact absurd h hrem_ne_nil
        | cons rh rt => exact ⟨rh, rt, rfl⟩
      have hdel : Elixir.Zeroconf.Machine.Registry.«delete_ref/2» (Term.list xs) ref =
          .ok (.cons rh (Term.list rt)) := by
        rw [delete_ref_spec, show (xs.filter fun x => !Term.equalExact (Term.fuel x ref) x ref) = rh :: rt from hrem_cons]
      have hm_fm : Term.mapLookup m_es fm = some (.tuple #[mo, Term.list xs]) := by
        rw [Term.mapLookup_congr hfm, hm]
      have hmo_fo : Term.compareExact (Term.fuel mo fo) mo fo = .eq :=
        Term.compareExact_eq_trans hmo (Term.compareExact_eq_symm hfo)
      let next_r := r_es.filter fun e => !Term.equalExact (Term.fuel ref e.1) ref e.1
      let next_b := b_es.filter fun e => !Term.equalExact (Term.fuel fb e.1) fb e.1
      let next_m := Term.mapPut fm (.tuple #[fo, .cons rh (Term.list rt)]) m_es
      have hgk_full : Term.getMapKeys
          [.atom "__struct__", .atom "backend_refs", .atom "monitors", .atom "owners", .atom "refs"]
          (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) =
          [.atom "Elixir.Zeroconf.Machine.Registry", .map b_es, .map m_es, .map o_es, .map r_es] := by
        simp [Term.getMapKeys]
      have hcan : Elixir.Zeroconf.Machine.Registry.«cancel/2»
          (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) ref =
          .ok (.tuple #[.atom "ok", fe, .atom "keep_monitor",
            mkReg (.map next_r) (.map next_b) (.map next_m) (.map o_es)]) := by
        unfold Elixir.Zeroconf.Machine.Registry.«cancel/2»
        simp only [hgk_full, Erlang.maps.«take/2», hr, hgk_fe, Erlang.maps.«remove/2»,
          Bind.bind, Except.bind]
        unfold Elixir.Zeroconf.Machine.Registry.«remove_owner_ref/5»
        simp only [Erlang.maps.«find/2», hm_fm, Erlang.erlang.«=:=/2», Term.equalExact_eq_decide,
          hmo_fo, decide_true, ↓reduceIte, Lynx.Except.guard, Lynx.Except.tryWith, Term.true,
          hdel, Erlang.maps.«put/3», Erlang.erlang.«is_map/1»,
          update_mkReg_refs, update_mkReg_brefs, update_mkReg_monitors, update_mkReg_owners,
          Bind.bind, Except.bind, pure, Except.pure, next_r, next_b, next_m]
      have h_or_ne := ne_of_neq h_or
      have h_ob_ne_b := ne_of_neq h_ob
      have h_om_ne := ne_of_neq h_om
      have h_r_none : Term.mapLookup next_r ref = none := by
        rw [show Term.mapLookup next_r ref = _ from mapLookup_remove r_es ref ref]; simp
      have h_b_none : Term.mapLookup next_b bref = none := by
        rw [show Term.mapLookup next_b bref = _ from mapLookup_remove b_es fb bref]
        simp [Term.compareExact_eq_symm hfb]
      have h_m_mon : Term.mapLookup next_m mon_ref = some (.tuple #[fo, Term.list rem]) := by
        simp [next_m, Term.mapLookup_mapPut, Term.compareExact_eq_symm hfm, hrem_cons, Term.list]
      have h_or_eq : Term.mapLookup next_r other_ref = Term.mapLookup r_es other_ref := by
        rw [show Term.mapLookup next_r other_ref = _ from mapLookup_remove r_es ref other_ref]
        simp [h_or_ne]
      have h_ob_fb_ne : Term.compareExact (Term.fuel other_bref fb) other_bref fb ≠ .eq :=
        fun h => h_ob_ne_b (Term.compareExact_eq_trans h hfb)
      have h_ob_eq : Term.mapLookup next_b other_bref = Term.mapLookup b_es other_bref := by
        rw [show Term.mapLookup next_b other_bref = _ from mapLookup_remove b_es fb other_bref]
        simp [h_ob_fb_ne]
      have h_om_fm_ne : Term.compareExact (Term.fuel other_mon fm) other_mon fm ≠ .eq :=
        fun h => h_om_ne (Term.compareExact_eq_trans h hfm)
      have h_om_eq : Term.mapLookup next_m other_mon = Term.mapLookup m_es other_mon := by
        simp [next_m, Term.mapLookup_mapPut, h_om_fm_ne]
      have hcan2 : Elixir.Zeroconf.Machine.Registry.«cancel/2»
          (mkReg (.map next_r) (.map next_b) (.map next_m) (.map o_es)) ref = .ok (.atom "error") := by
        unfold Elixir.Zeroconf.Machine.Registry.«cancel/2»
        have hgk2 : Term.getMapKeys
            [.atom "__struct__", .atom "backend_refs", .atom "monitors", .atom "owners", .atom "refs"]
            (mkReg (.map next_r) (.map next_b) (.map next_m) (.map o_es)) =
            [.atom "Elixir.Zeroconf.Machine.Registry", .map next_b, .map next_m, .map o_es, .map next_r] := by
          simp [Term.getMapKeys]
        simp [hgk2, Erlang.maps.«take/2», h_r_none]
      have hmem_ref_false :
          Elixir.Zeroconf.RegistryLawsTest.«mem_exact?/2» (Term.list rem) ref = .ok Term.false := by
        apply (mem_exact_false_iff rem ref).mpr
        intro r hr
        have hfilt := (List.mem_filter.mp hr).2
        simp [Term.equalExact_eq_decide] at hfilt
        exact hfilt
      have hmem_sib_true :
          Elixir.Zeroconf.RegistryLawsTest.«mem_exact?/2» (Term.list rem) sibling_ref = .ok Term.true := by
        apply (mem_exact_true_iff rem sibling_ref).mpr
        exact ⟨sib_x, hsib_in_rem, hsib_x_eq⟩
      have hrem_neq_nil : Erlang.erlang.«=/=/2» (Term.list rem) .nil = .ok Term.true := by
        rw [hrem_cons]
        simp only [Term.list, Erlang.erlang.«=/=/2»]
        have hne_c : Term.compareExact (Term.fuel (.cons rh (Term.list rt)) .nil)
            (.cons rh (Term.list rt)) .nil ≠ .eq := by
          intro h
          have := (Term.compareExact_eq_nil (.cons rh (Term.list rt))).mp h
          cases this
        simp [hne_c]
      have hfe_eq_true : Erlang.erlang.«=:=/2» fe (mkEntry ref bref owner mon_ref) = .ok Term.true := by
        simp [Erlang.erlang.«=:=/2», Term.equalExact_eq_decide, hfe]
      have hfo_eq_true : Erlang.erlang.«=:=/2» fo owner = .ok Term.true := by
        simp [Erlang.erlang.«=:=/2», Term.equalExact_eq_decide, hfo]
      unfold Elixir.Zeroconf.RegistryLawsTest.«cancel_shared_owner_keeps_monitor_and_preserves_frame:ensures/14»
      simp only [Bind.bind, Except.bind, pure, Except.pure, hcan, hcan2,
        lookup_by_ref_mkReg, lookup_by_backend_ref_mkReg, monitor_for_owner_mkReg,
        getMapKeys_monitors_mkReg, getMapKeys_backend_refs_mkReg,
        Erlang.maps.«find/2», h_r_none, h_b_none, h_m_mon, h_or_eq, h_ob_eq, h_om_eq,
        hfe_eq_true, hfo_eq_true, hrem_neq_nil, hmem_ref_false, hmem_sib_true]
      cases h_ob_lk : Term.mapLookup b_es other_bref with
      | none =>
        cases Term.mapLookup r_es other_ref <;> cases Term.mapLookup o_es owner <;>
          cases Term.mapLookup o_es other_owner <;> cases Term.mapLookup m_es other_mon <;>
          simp [Erlang.erlang.«not/1»]
      | some found_r =>
        have hfr_ne : Term.compareExact (Term.fuel found_r ref) found_r ref ≠ .eq := by
          intro heq
          simp [Erlang.maps.«find/2», h_ob_lk, Erlang.erlang.«=/=/2»,
            Term.compareExact_tuple, List.compareLex, heq] at h_ob_ne
        have h_fr_eq : Term.mapLookup next_r found_r = Term.mapLookup r_es found_r := by
          rw [show Term.mapLookup next_r found_r = _ from mapLookup_remove r_es ref found_r]
          simp [hfr_ne]
        simp only [h_fr_eq]
        cases Term.mapLookup r_es found_r <;> cases Term.mapLookup r_es other_ref <;>
          cases Term.mapLookup o_es owner <;> cases Term.mapLookup o_es other_owner <;>
          cases Term.mapLookup m_es other_mon <;> simp [Erlang.erlang.«not/1»]

theorem owner_down_general_clears_all_listed_refs
    (refs backend_refs monitors owners mon_ref owner owner_refs target_ref target_bref
      other_ref other_bref other_owner : Term)
    (requires :
      Elixir.Zeroconf.RegistryLawsTest.«owner_down_general_clears_all_listed_refs:requires/12»
        refs backend_refs monitors owners mon_ref owner owner_refs target_ref target_bref
        other_ref other_bref other_owner = .ok Term.true) :
    Elixir.Zeroconf.RegistryLawsTest.«owner_down_general_clears_all_listed_refs:ensures/12»
      refs backend_refs monitors owners mon_ref owner owner_refs target_ref target_bref
      other_ref other_bref other_owner = .ok Term.true := by
  cases refs <;> simp [Elixir.Zeroconf.RegistryLawsTest.«owner_down_general_clears_all_listed_refs:requires/12»] at requires
  rename_i r_es
  cases backend_refs <;> simp at requires
  rename_i b_es
  cases monitors <;> simp at requires
  rename_i m_es
  cases owners <;> simp at requires
  rename_i o_es
  simp only [and_assoc] at requires
  rcases requires with ⟨hvalid, hm_eq, hmem_t, hbref_t, hmem_o, hbref_o, hob_case, hoo⟩
  simp only [Erlang.maps.«find/2»] at hm_eq
  cases hm : Term.mapLookup m_es mon_ref with
  | none =>
    rw [hm] at hm_eq
    simp only [Erlang.erlang.«=:=/2»] at hm_eq
    have := atom_ne_tuple "error" #[.atom "ok", .tuple #[owner, owner_refs]]
    simp [this, Term.false] at hm_eq
  | some found_pair =>
    rw [hm] at hm_eq
    have hfp : Term.compareExact (Term.fuel found_pair (.tuple #[owner, owner_refs]))
        found_pair (.tuple #[owner, owner_refs]) = .eq :=
      compareExact_ok_tuple (by simpa [Erlang.erlang.«=:=/2»] using hm_eq)
    obtain ⟨fo, frs, rfl, hfo, hfrs⟩ := compareExact_eq_tuple2 hfp
    obtain ⟨xs, hfrs_eq, hxs_ent, hmem_congr, hbref_congr⟩ :=
      valid_owner_entries_congr hfrs hvalid
    rw [hmem_congr target_ref] at hmem_t
    rw [hmem_congr other_ref] at hmem_o
    rw [hbref_congr target_bref] at hbref_t
    rw [hbref_congr other_bref] at hbref_o
    have ht_in : ∃ r ∈ xs, Term.compareExact (Term.fuel target_ref r) target_ref r = .eq := by
      obtain ⟨r, hr, heq⟩ := (mem_exact_true_iff xs target_ref).mp hmem_t
      exact ⟨r, hr, Term.compareExact_eq_symm heq⟩
    have ho_not_in : ∀ r ∈ xs, Term.compareExact (Term.fuel other_ref r) other_ref r ≠ .eq := by
      have hfalse := not_true_eq_false hmem_o
      have hall := (mem_exact_false_iff xs other_ref).mp hfalse
      intro r hr heq
      exact hall r hr (Term.compareExact_eq_symm heq)
    have htb_in : ∃ r ∈ xs, ∃ e b,
        Term.mapLookup r_es r = some e ∧
        Term.getMapKeys [.atom "backend_ref"] e = [b] ∧
        Term.compareExact (Term.fuel target_bref b) target_bref b = .eq := by
      obtain ⟨r, hr, e, b, h1, h2, h3⟩ := (owner_has_bref_true_iff xs r_es target_bref).mp hbref_t
      exact ⟨r, hr, e, b, h1, h2, Term.compareExact_eq_symm h3⟩
    have hob_not_in : ∀ r ∈ xs, ∀ e b,
        Term.mapLookup r_es r = some e →
        Term.getMapKeys [.atom "backend_ref"] e = [b] →
        Term.compareExact (Term.fuel other_bref b) other_bref b ≠ .eq := by
      have hfalse := not_true_eq_false hbref_o
      have hall := (owner_has_bref_false_iff xs r_es other_bref).mp hfalse
      intro r hr e b h1 h2 heq
      exact hall r hr e b h1 h2 (Term.compareExact_eq_symm heq)
    obtain ⟨ra, rr, rb, hpop, hrem, hkeep, _, hb_rem, hb_keep⟩ := pop_refs_spec xs r_es b_es .nil hxs_ent
    have h_oo_ne := ne_of_neq hoo
    have h_oo_fo_ne : Term.compareExact (Term.fuel other_owner fo) other_owner fo ≠ .eq := by
      intro h; exact h_oo_ne (Term.compareExact_eq_trans h hfo)
    have h_o_fo : Term.compareExact (Term.fuel owner fo) owner fo = .eq :=
      Term.compareExact_eq_symm hfo
    have h_target_none := hrem target_ref ht_in
    have h_other_eq := hkeep other_ref ho_not_in
    have h_tb_none := hb_rem target_bref htb_in
    have h_ob_eq := hb_keep other_bref hob_not_in
    let next_m := m_es.filter fun e => !Term.equalExact (Term.fuel mon_ref e.1) mon_ref e.1
    let next_o := o_es.filter fun e => !Term.equalExact (Term.fuel fo e.1) fo e.1
    have hgk_full : Term.getMapKeys
        [.atom "__struct__", .atom "backend_refs", .atom "monitors", .atom "owners", .atom "refs"]
        (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) =
        [.atom "Elixir.Zeroconf.Machine.Registry", .map b_es, .map m_es, .map o_es, .map r_es] := by
      simp [Term.getMapKeys]
    have hdown1 : Elixir.Zeroconf.Machine.Registry.«owner_down/2»
        (mkReg (.map r_es) (.map b_es) (.map m_es) (.map o_es)) mon_ref =
        .ok (.tuple #[ra, mkReg (.map rr) (.map rb) (.map next_m) (.map next_o)]) := by
      unfold Elixir.Zeroconf.Machine.Registry.«owner_down/2»
      simp only [hgk_full, Erlang.maps.«take/2», hm, Erlang.maps.«remove/2», hfrs_eq, hpop,
        Erlang.erlang.«is_map/1», Lynx.Except.guard, Lynx.Except.tryWith, Term.true,
        update_mkReg_refs, update_mkReg_brefs, update_mkReg_monitors, update_mkReg_owners,
        Bind.bind, Except.bind, pure, next_m, next_o]
      rfl
    have hnext_m_none : Term.mapLookup next_m mon_ref = none := by
      rw [show Term.mapLookup next_m mon_ref = _ from mapLookup_remove m_es mon_ref mon_ref]
      simp
    have hdown2 : Elixir.Zeroconf.Machine.Registry.«owner_down/2»
        (mkReg (.map rr) (.map rb) (.map next_m) (.map next_o)) mon_ref =
        .ok (.tuple #[.nil, mkReg (.map rr) (.map rb) (.map next_m) (.map next_o)]) := by
      unfold Elixir.Zeroconf.Machine.Registry.«owner_down/2»
      have hgk2 : Term.getMapKeys
          [.atom "__struct__", .atom "backend_refs", .atom "monitors", .atom "owners", .atom "refs"]
          (mkReg (.map rr) (.map rb) (.map next_m) (.map next_o)) =
          [.atom "Elixir.Zeroconf.Machine.Registry", .map rb, .map next_m, .map next_o, .map rr] := by
        simp [Term.getMapKeys]
      simp [hgk2, Erlang.maps.«take/2», hnext_m_none]
    have hnext_o_owner : Term.mapLookup next_o owner = none := by
      rw [show Term.mapLookup next_o owner = _ from mapLookup_remove o_es fo owner]
      simp [h_o_fo]
    have hnext_o_other : Term.mapLookup next_o other_owner = Term.mapLookup o_es other_owner := by
      rw [show Term.mapLookup next_o other_owner = _ from mapLookup_remove o_es fo other_owner]
      simp [h_oo_fo_ne]
    unfold Elixir.Zeroconf.RegistryLawsTest.«owner_down_general_clears_all_listed_refs:ensures/12»
    simp only [Bind.bind, Except.bind, pure, Except.pure, hdown1, hdown2, lookup_by_ref_mkReg,
      lookup_by_backend_ref_mkReg, monitor_for_owner_mkReg, getMapKeys_monitors_mkReg,
      getMapKeys_backend_refs_mkReg, Erlang.maps.«find/2»,
      h_target_none, h_other_eq, h_tb_none, h_ob_eq, hnext_o_owner, hnext_o_other, hnext_m_none]
    cases h_ob_lk : Term.mapLookup b_es other_bref with
    | none =>
      cases Term.mapLookup r_es other_ref <;> cases Term.mapLookup o_es other_owner <;> simp
    | some found_r =>
      simp only [Erlang.maps.«find/2», h_ob_lk, Bind.bind, Except.bind] at hob_case
      rw [hmem_congr found_r] at hob_case
      have hfr_false := not_true_eq_false hob_case
      have hfr_not_in : ∀ r ∈ xs, Term.compareExact (Term.fuel found_r r) found_r r ≠ .eq := by
        have hall := (mem_exact_false_iff xs found_r).mp hfr_false
        intro r hr heq
        exact hall r hr (Term.compareExact_eq_symm heq)
      have h_fr_eq := hkeep found_r hfr_not_in
      simp only [h_fr_eq]
      cases Term.mapLookup r_es found_r <;> cases Term.mapLookup r_es other_ref <;>
        cases Term.mapLookup o_es other_owner <;> simp

end RegistryProofs
