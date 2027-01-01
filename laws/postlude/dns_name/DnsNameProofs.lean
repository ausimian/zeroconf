module

public import Lynx
public import Erlang.lists
public import Elixir.Zeroconf.Error
public import Elixir.Zeroconf.Codec.DnsName
public import Elixir.Zeroconf.CodecLawsTest

@[expose] public section

namespace DnsNameProofs

open Lynx

private abbrev binOf (bs : List UInt8) : Term :=
  .bitstring ⟨bs.toArray⟩ 0 (Term.Bitstring.valid_aligned _)

private theorem is_binary_eq_binOf {t : Term}
    (h : Erlang.erlang.«is_binary/1» t = .ok Term.true) :
    ∃ bs : List UInt8, t = binOf bs := by
  cases t with
  | bitstring bytes trailing valid =>
    rcases trailing with ⟨tr, _⟩
    cases tr with
    | zero => rcases bytes with ⟨⟨bs⟩⟩; exact ⟨bs, rfl⟩
    | succ _ => simp [Erlang.erlang.«is_binary/1»] at h
  | _ => simp [Erlang.erlang.«is_binary/1»] at h

private theorem byte_size_binOf (bs : List UInt8) :
    Erlang.erlang.«byte_size/1» (binOf bs) = .ok (.integer bs.length) := by
  simp [Erlang.erlang.«byte_size/1», ByteArray.size]

private theorem matchTail_aligned (bytes : ByteArray) :
    Term.Bitstring.matchTail (.bitstring bytes 0 (Term.Bitstring.valid_aligned _))
      (.atom "all") 8 = Bool.true := by
  simp only [Term.Bitstring.matchTail, Term.Bitstring.bitSize]
  by_cases h : bytes.size = 0 <;> simp [h]

private theorem lists_reverse2_eq (xs acc : List Term) :
    Erlang.lists.«reverse/2» (Term.list xs) (Term.list acc) =
      .ok (Term.list (xs.reverse ++ acc)) := by
  induction xs generalizing acc with
  | nil => simp [Erlang.lists.«reverse/2»]
  | cons a rest ih =>
    simp only [Term.list]
    rw [Erlang.lists.«reverse/2»]
    simpa [List.reverse_cons, List.append_assoc] using ih (a :: acc)

private theorem lists_reverse_eq (xs : List Term) :
    Erlang.lists.«reverse/1» (Term.list xs) = .ok (Term.list xs.reverse) := by
  match xs with
  | [] => rfl
  | [a] => rfl
  | [a, b] => rfl
  | a :: b :: c :: rest =>
    simpa [Erlang.lists.«reverse/1», List.reverse_cons, List.append_assoc] using
      lists_reverse2_eq (c :: rest) [b, a]

private theorem lists_reverse_cons_eq (x : Term) (acc : List Term) :
    Erlang.lists.«reverse/1» (.cons x (Term.list acc)) =
      .ok (Term.list (acc.reverse ++ [x])) := by
  simpa [Term.list, List.reverse_cons] using lists_reverse_eq (x :: acc)

private theorem uint8_eq_of_toNat {a b : UInt8} (h : a.toNat = b.toNat) : a = b := by
  have ha : UInt8.ofNat a.toNat = a := UInt8.ofNat_toNat
  have hb : UInt8.ofNat b.toNat = b := UInt8.ofNat_toNat
  rw [← ha, ← hb, h]

private theorem toNat_ne_of_ne {b c : UInt8} (h : b ≠ c) : (b.toNat : Int) ≠ c.toNat := by
  intro heq
  exact h (uint8_eq_of_toNat (Int.ofNat.inj heq))

private theorem plus_one_nat (n : Nat) :
    Erlang.erlang.«+/2» (.integer n) (.integer 1) = .ok (.integer (n + 1 : Nat)) := by
  simp

private theorem ge63_false (n : Nat) (h : n < 63) :
    Erlang.erlang.«>=/2» (.integer n) (.integer 63) = .ok Term.false := by
  simp [Term.false]
  omega

private theorem guard_ge63_false {α : Type} (n : Nat) (h : n < 63)
    (k1 k2 : Unit → Except Exception α) :
    Except.guard (Erlang.erlang.«>=/2» (.integer n) (.integer 63)) k1 k2 = k2 () := by
  simp [ge63_false n h, Term.false]

private theorem gt255_false (n : Nat) (h : n ≤ 255) :
    Erlang.erlang.«>/2» (.integer n) (.integer 255) = .ok Term.false := by
  simp [Term.false]
  omega

private theorem valid_label_extract {t : Term}
    (h : Elixir.Zeroconf.Codec.DnsName.«valid_label?/1» t = .ok Term.true) :
    ∃ bs : List UInt8, t = binOf bs ∧ 1 ≤ bs.length ∧ bs.length ≤ 63 := by
  have hbin : Erlang.erlang.«is_binary/1» t = .ok Term.true := by
    cases t with
    | bitstring _ trailing _ =>
      rcases trailing with ⟨tr, _⟩
      cases tr with
      | zero => rfl
      | succ _ => simp [Elixir.Zeroconf.Codec.DnsName.«valid_label?/1»] at h
    | _ => simp [Elixir.Zeroconf.Codec.DnsName.«valid_label?/1»] at h
  obtain ⟨bs, rfl⟩ := is_binary_eq_binOf hbin
  have hsz := byte_size_binOf bs
  simp [Elixir.Zeroconf.Codec.DnsName.«valid_label?/1», hsz] at h
  by_cases h1 : (1 : Int) ≤ bs.length
  · simp [h1] at h
    by_cases h63 : (bs.length : Int) ≤ 63
    · exact ⟨bs, rfl, by omega, by omega⟩
    · simp [h63] at h
  · simp [h1] at h

private def isDnsErr (v : Term) : Prop :=
  ∃ (detail : String) (e : Term),
    Elixir.Zeroconf.Error.«new/2» (.atom "invalid_dns_name") (.atom detail) = .ok e ∧
    v = .tuple #[.atom "error", e]

private theorem isDnsErr_new (detail : String) :
    ∃ v, isDnsErr v ∧
      (do
        let e ← Elixir.Zeroconf.Error.«new/2» (.atom "invalid_dns_name") (.atom detail)
        pure (Term.tuple #[.atom "error", e])) = .ok v := by
  refine ⟨Term.tuple #[.atom "error",
    .map [(.atom "__struct__", .atom "Elixir.Zeroconf.Error"),
          (.atom "__exception__", .atom "true"),
          (.atom "reason", .atom "invalid_dns_name"),
          (.atom "detail", .atom detail)]],
    ⟨detail, _, rfl, rfl⟩, rfl⟩

private theorem prepend_unescaped_ok (b : UInt8) (tail : List UInt8) :
    Elixir.Zeroconf.Codec.DnsName.«prepend_unescaped/2» (.integer b.toNat)
      (.tuple #[.atom "ok", binOf tail]) = .ok (.tuple #[.atom "ok", binOf (b :: tail)]) := by
  have hb := Term.Bitstring.integerSegment_byte b
  simp [Elixir.Zeroconf.Codec.DnsName.«prepend_unescaped/2», hb,
    Term.Bitstring.binarySegment_aligned, Except.bind, Term.Bitstring.append_bytes]

private theorem prepend_unescaped_err (x v : Term) (hv : isDnsErr v) :
    Elixir.Zeroconf.Codec.DnsName.«prepend_unescaped/2» x v = .ok v := by
  rcases hv with ⟨detail, e, _, rfl⟩
  rfl

private theorem prepend_taken_ok (b : UInt8) (tail : List UInt8) (status : Term) :
    Elixir.Zeroconf.Codec.DnsName.«prepend_taken/2» (.integer b.toNat)
      (.tuple #[.atom "ok", binOf tail, status]) =
      .ok (.tuple #[.atom "ok", binOf (b :: tail), status]) := by
  have hb := Term.Bitstring.integerSegment_byte b
  simp [Elixir.Zeroconf.Codec.DnsName.«prepend_taken/2», hb,
    Term.Bitstring.binarySegment_aligned, Except.bind, Term.Bitstring.append_bytes]

private theorem prepend_taken_err (x v : Term) (hv : isDnsErr v) :
    Elixir.Zeroconf.Codec.DnsName.«prepend_taken/2» x v = .ok v := by
  rcases hv with ⟨detail, e, _, rfl⟩
  rfl

private theorem integerSegment_46 :
    Term.Bitstring.integerSegment (.integer 46) (.integer 8) 1 Bool.false =
      .ok (.bitstring ⟨#[(46 : UInt8)]⟩ 0 (Term.Bitstring.valid_aligned _)) :=
  Term.Bitstring.integerSegment_byte (46 : UInt8)

private theorem integerSegment_92 :
    Term.Bitstring.integerSegment (.integer 92) (.integer 8) 1 Bool.false =
      .ok (.bitstring ⟨#[(92 : UInt8)]⟩ 0 (Term.Bitstring.valid_aligned _)) :=
  Term.Bitstring.integerSegment_byte (92 : UInt8)

private theorem erlang_div_nat (n m : Nat) (hm : 0 < m) :
    Erlang.erlang.«div/2» (.integer n) (.integer m) = .ok (.integer (n / m : Nat)) := by
  have hm0 : m ≠ 0 := by omega
  simp [Erlang.erlang.«div/2», hm0, Int.tdiv_eq_ediv_of_nonneg (Int.natCast_nonneg n)]

private theorem erlang_rem_nat (n m : Nat) (hm : 0 < m) :
    Erlang.erlang.«rem/2» (.integer n) (.integer m) = .ok (.integer (n % m : Nat)) := by
  have hm0 : m ≠ 0 := by omega
  simp [Erlang.erlang.«rem/2», hm0, Int.tmod_eq_emod_of_nonneg (Int.natCast_nonneg n)]

/-! ### Part 1: Pure escaping model and `escape_bytes/1` -/

private def escapeByte (b : UInt8) : List UInt8 :=
  if b = 46 then [92, 46]
  else if b = 92 then [92, 92]
  else if b.toNat < 32 ∨ b.toNat = 127 then
    [92,
     UInt8.ofNat (b.toNat / 100 + 48),
     UInt8.ofNat ((b.toNat % 100) / 10 + 48),
     UInt8.ofNat (b.toNat % 10 + 48)]
  else [b]

private def escapeList : List UInt8 → List UInt8
  | [] => []
  | b :: rest => escapeByte b ++ escapeList rest

private theorem escapeByte_nonempty_ne_dot (b : UInt8) :
    ∃ c cs, escapeByte b = c :: cs ∧ c ≠ 46 := by
  unfold escapeByte
  by_cases h46 : b = 46
  · simp [h46]
  · by_cases h92 : b = 92
    · simp [h92]
    · by_cases hctrl : b.toNat < 32 ∨ b.toNat = 127
      · simp [h46, h92, hctrl]
      · simp [h46, h92, hctrl]

private theorem escapeList_cons_ne_dot (b : UInt8) (rest : List UInt8) :
    ∃ c cs, escapeList (b :: rest) = c :: cs ∧ c ≠ 46 := by
  obtain ⟨c, cs, heq, hne⟩ := escapeByte_nonempty_ne_dot b
  refine ⟨c, cs ++ escapeList rest, ?_, hne⟩
  simp [escapeList, heq]

private theorem escape_bytes_eq (bs : List UInt8) :
    Elixir.Zeroconf.Codec.DnsName.«escape_bytes/1» (binOf bs) = .ok (binOf (escapeList bs)) := by
  induction bs with
  | nil =>
    unfold Elixir.Zeroconf.Codec.DnsName.«escape_bytes/1»
    simp [Term.Bitstring.matchEnd_byte_nil, escapeList]
  | cons b rest ih =>
    conv => lhs; unfold Elixir.Zeroconf.Codec.DnsName.«escape_bytes/1»
    have hme := Term.Bitstring.matchEnd_byte b rest (Term.Bitstring.valid_aligned _)
    have hmi := Term.Bitstring.matchInteger_byte b rest (Term.Bitstring.valid_aligned _)
    have hmt := matchTail_aligned ⟨rest.toArray⟩
    simp only [hme, hmi, Term.Bitstring.extract, hmt]
    by_cases h46 : b.toNat = 46
    · have hb : b = 46 := uint8_eq_of_toNat h46
      subst hb
      simp [escapeList, escapeByte, ih, integerSegment_92, integerSegment_46,
        Term.Bitstring.binarySegment_aligned, Except.bind, Term.Bitstring.append_bytes]
    · have h46_ne : (b.toNat : Int) ≠ 46 := by omega
      have hb46 : b ≠ 46 := fun h => h46 (by subst h; rfl)
      split
      · rename_i heq; exact absurd (Term.integer.inj heq) h46_ne
      · by_cases h92 : b.toNat = 92
        · have hb : b = 92 := uint8_eq_of_toNat h92
          subst hb
          simp [escapeList, escapeByte, ih, integerSegment_92,
            Term.Bitstring.binarySegment_aligned, Except.bind, Term.Bitstring.append_bytes]
        · have h92_ne : (b.toNat : Int) ≠ 92 := by omega
          have hb92 : b ≠ 92 := fun h => h92 (by subst h; rfl)
          split
          · rename_i heq; exact absurd (Term.integer.inj heq) h92_ne
          · by_cases hctrl : b.toNat < 32 ∨ b.toNat = 127
            · have hb_lt := b.toNat_lt
              let d1 : UInt8 := UInt8.ofNat (b.toNat / 100 + 48)
              let d2 : UInt8 := UInt8.ofNat ((b.toNat % 100) / 10 + 48)
              let d3 : UInt8 := UInt8.ofNat (b.toNat % 10 + 48)
              have hd1_nat : d1.toNat = b.toNat / 100 + 48 := Nat.mod_eq_of_lt (by omega)
              have hd2_nat : d2.toNat = (b.toNat % 100) / 10 + 48 := Nat.mod_eq_of_lt (by omega)
              have hd3_nat : d3.toNat = b.toNat % 10 + 48 := Nat.mod_eq_of_lt (by omega)
              have hdiv100 : Erlang.erlang.«div/2» (.integer b.toNat) (.integer 100) =
                  .ok (.integer (b.toNat / 100 : Nat)) := erlang_div_nat b.toNat 100 (by omega)
              have hrem100 : Erlang.erlang.«rem/2» (.integer b.toNat) (.integer 100) =
                  .ok (.integer (b.toNat % 100 : Nat)) := erlang_rem_nat b.toNat 100 (by omega)
              have hdiv10 : Erlang.erlang.«div/2» (.integer (b.toNat % 100 : Nat)) (.integer 10) =
                  .ok (.integer ((b.toNat % 100) / 10 : Nat)) := erlang_div_nat (b.toNat % 100) 10 (by omega)
              have hrem10 : Erlang.erlang.«rem/2» (.integer b.toNat) (.integer 10) =
                  .ok (.integer (b.toNat % 10 : Nat)) := erlang_rem_nat b.toNat 10 (by omega)
              have hp1 : Erlang.erlang.«+/2» (.integer (b.toNat / 100 : Nat)) (.integer 48) =
                  .ok (.integer d1.toNat) := by simp; omega
              have hp2 : Erlang.erlang.«+/2» (.integer ((b.toNat % 100) / 10 : Nat)) (.integer 48) =
                  .ok (.integer d2.toNat) := by simp; omega
              have hp3 : Erlang.erlang.«+/2» (.integer (b.toNat % 10 : Nat)) (.integer 48) =
                  .ok (.integer d3.toNat) := by simp; omega
              have hs1 := Term.Bitstring.integerSegment_byte d1
              have hs2 := Term.Bitstring.integerSegment_byte d2
              have hs3 := Term.Bitstring.integerSegment_byte d3
              have hguard : Except.orElse
                  (Erlang.erlang.«</2» (.integer b.toNat) (.integer 32))
                  (Erlang.erlang.«==/2» (.integer b.toNat) (.integer 127)) = .ok Term.true := by
                rcases hctrl with hlt32 | heq127
                · have hlt32' : (b.toNat : Int) < 32 := by omega
                  simp [hlt32']
                · have heq127' : (b.toNat : Int) = 127 := by omega
                  simp [heq127']
              have hesc_eq : escapeList (b :: rest) = (92 : UInt8) :: d1 :: d2 :: d3 :: escapeList rest := by
                simp only [escapeList, escapeByte, hb46, hb92, hctrl, ↓reduceIte,
                  List.cons_append, List.nil_append, d1, d2, d3]
              rw [hesc_eq]
              simp only [Except.guard, Except.tryWith, hguard, Term.true,
                hdiv100, hrem100, hdiv10, hrem10, hp1, hp2, hp3, ih,
                integerSegment_92, hs1, hs2, hs3,
                Term.Bitstring.binarySegment_aligned, Bind.bind, Except.bind,
                Term.Bitstring.append_bytes, List.cons_append, List.nil_append]
            · have hnlt32 : ¬ (b.toNat : Int) < 32 := by omega
              have hne127 : ¬ (b.toNat : Int) = 127 := by omega
              have hsegb := Term.Bitstring.integerSegment_byte b
              simp [escapeList, escapeByte, hb46, hb92, hctrl, hnlt32, hne127, ih,
                hsegb, Term.Bitstring.binarySegment_aligned, Except.bind,
                Term.Bitstring.append_bytes]

/-! ### Part 2: `unescape_backslash/1` lemmas -/

private theorem unescape_backslash_non_digit (b : UInt8) (rest : List UInt8)
    (hnd : b.toNat < 48 ∨ 57 < b.toNat) :
    Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1» (binOf (b :: rest)) =
      .ok (.tuple #[.atom "ok", .integer b.toNat, binOf rest]) := by
  unfold Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1»
  have hmi1 := Term.Bitstring.matchInteger_byte b rest (Term.Bitstring.valid_aligned _)
  have hmt1 := matchTail_aligned ⟨rest.toArray⟩
  cases rest with
  | nil =>
    rcases hnd with hlt | hgt
    · have hlt' : ¬ (48 : Int) ≤ b.toNat := by omega
      simp [hmi1, Term.Bitstring.matchInteger_byte_nil, Term.Bitstring.extract, hmt1, hlt']
    · have hgt' : ¬ (b.toNat : Int) ≤ 57 := by omega
      simp [hmi1, Term.Bitstring.matchInteger_byte_nil, Term.Bitstring.extract, hmt1, hgt']
  | cons b2 r2 =>
    have hmi2 := Term.Bitstring.matchInteger_byte b2 r2 (Term.Bitstring.valid_aligned _)
    cases r2 with
    | nil =>
      rcases hnd with hlt | hgt
      · have hlt' : ¬ (48 : Int) ≤ b.toNat := by omega
        simp [hmi1, hmi2, Term.Bitstring.matchInteger_byte_nil, Term.Bitstring.extract, hmt1, hlt']
      · have hgt' : ¬ (b.toNat : Int) ≤ 57 := by omega
        simp [hmi1, hmi2, Term.Bitstring.matchInteger_byte_nil, Term.Bitstring.extract, hmt1, hgt']
    | cons b3 r3 =>
      have hmi3 := Term.Bitstring.matchInteger_byte b3 r3 (Term.Bitstring.valid_aligned _)
      have hmt3 := matchTail_aligned ⟨r3.toArray⟩
      rcases hnd with hlt | hgt
      · have hlt' : ¬ (48 : Int) ≤ b.toNat := by omega
        simp [hmi1, hmi2, hmi3, Term.Bitstring.extract, hmt1, hmt3, hlt']
      · have hgt' : ¬ (b.toNat : Int) ≤ 57 := by omega
        simp [hmi1, hmi2, hmi3, Term.Bitstring.extract, hmt1, hmt3, hgt']

private theorem unescape_backslash_dec (b : UInt8) (rest : List UInt8) :
    Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1»
      (binOf (UInt8.ofNat (b.toNat / 100 + 48) ::
              UInt8.ofNat ((b.toNat % 100) / 10 + 48) ::
              UInt8.ofNat (b.toNat % 10 + 48) :: rest)) =
      .ok (.tuple #[.atom "ok", .integer b.toNat, binOf rest]) := by
  let d1 : UInt8 := UInt8.ofNat (b.toNat / 100 + 48)
  let d2 : UInt8 := UInt8.ofNat ((b.toNat % 100) / 10 + 48)
  let d3 : UInt8 := UInt8.ofNat (b.toNat % 10 + 48)
  change Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1» (binOf (d1 :: d2 :: d3 :: rest)) = _
  have hb_lt := b.toNat_lt
  have hd1 : d1.toNat = b.toNat / 100 + 48 := Nat.mod_eq_of_lt (by omega)
  have hd2 : d2.toNat = (b.toNat % 100) / 10 + 48 := Nat.mod_eq_of_lt (by omega)
  have hd3 : d3.toNat = b.toNat % 10 + 48 := Nat.mod_eq_of_lt (by omega)
  have h1a : (48 : Int) ≤ d1.toNat := by omega
  have h1b : (d1.toNat : Int) ≤ 57 := by omega
  have h2a : (48 : Int) ≤ d2.toNat := by omega
  have h2b : (d2.toNat : Int) ≤ 57 := by omega
  have h3a : (48 : Int) ≤ d3.toNat := by omega
  have h3b : (d3.toNat : Int) ≤ 57 := by omega
  have hval : ((d1.toNat : Int) - 48) * 100 + ((d2.toNat : Int) - 48) * 10 + ((d3.toNat : Int) - 48) =
      (b.toNat : Int) := by omega
  have hle255 : (b.toNat : Int) ≤ 255 := by omega
  unfold Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1»
  have hmi1 := Term.Bitstring.matchInteger_byte d1 (d2 :: d3 :: rest) (Term.Bitstring.valid_aligned _)
  have hmi2 := Term.Bitstring.matchInteger_byte d2 (d3 :: rest) (Term.Bitstring.valid_aligned _)
  have hmi3 := Term.Bitstring.matchInteger_byte d3 rest (Term.Bitstring.valid_aligned _)
  have hmt3 := matchTail_aligned ⟨rest.toArray⟩
  simp [hmi1, hmi2, hmi3, Term.Bitstring.extract, hmt3,
    h1a, h1b, h2a, h2b, h3a, h3b, hval, hle255]

private theorem unescape_backslash_total (bs : List UInt8) :
    (∃ (b : UInt8) (rest : List UInt8),
      rest.length < bs.length ∧
      Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1» (binOf bs) =
        .ok (.tuple #[.atom "ok", .integer b.toNat, binOf rest])) ∨
    (∃ v, isDnsErr v ∧ Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1» (binOf bs) = .ok v) := by
  cases bs with
  | nil =>
    right
    obtain ⟨v, hv, hnew⟩ := isDnsErr_new "dangling_escape"
    refine ⟨v, hv, ?_⟩
    unfold Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1»
    simp [Term.Bitstring.matchInteger_byte_nil, Term.Bitstring.matchEnd_byte_nil,
      Term.Bitstring.extract]
    exact hnew
  | cons d1 r1 =>
    by_cases h1 : 48 ≤ d1.toNat ∧ d1.toNat ≤ 57
    · cases r1 with
      | nil =>
        right
        obtain ⟨v, hv, hnew⟩ := isDnsErr_new "invalid_decimal_escape"
        refine ⟨v, hv, ?_⟩
        unfold Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1»
        have hmi1 := Term.Bitstring.matchInteger_byte d1 [] (Term.Bitstring.valid_aligned _)
        have hmt1 := matchTail_aligned ⟨[].toArray⟩
        have h1a : (48 : Int) ≤ d1.toNat := by omega
        have h1b : (d1.toNat : Int) ≤ 57 := by omega
        simp [hmi1, Term.Bitstring.matchInteger_byte_nil, Term.Bitstring.extract, hmt1, h1a, h1b]
        exact hnew
      | cons d2 r2 =>
        cases r2 with
        | nil =>
          right
          obtain ⟨v, hv, hnew⟩ := isDnsErr_new "invalid_decimal_escape"
          refine ⟨v, hv, ?_⟩
          unfold Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1»
          have hmi1 := Term.Bitstring.matchInteger_byte d1 [d2] (Term.Bitstring.valid_aligned _)
          have hmi2 := Term.Bitstring.matchInteger_byte d2 [] (Term.Bitstring.valid_aligned _)
          have hmt1 := matchTail_aligned ⟨[d2].toArray⟩
          have h1a : (48 : Int) ≤ d1.toNat := by omega
          have h1b : (d1.toNat : Int) ≤ 57 := by omega
          simp [hmi1, hmi2, Term.Bitstring.matchInteger_byte_nil, Term.Bitstring.extract, hmt1, h1a, h1b]
          exact hnew
        | cons d3 r3 =>
          have hmi1 := Term.Bitstring.matchInteger_byte d1 (d2 :: d3 :: r3) (Term.Bitstring.valid_aligned _)
          have hmi2 := Term.Bitstring.matchInteger_byte d2 (d3 :: r3) (Term.Bitstring.valid_aligned _)
          have hmi3 := Term.Bitstring.matchInteger_byte d3 r3 (Term.Bitstring.valid_aligned _)
          have hmt1 := matchTail_aligned ⟨(d2 :: d3 :: r3).toArray⟩
          have hmt3 := matchTail_aligned ⟨r3.toArray⟩
          have h1a : (48 : Int) ≤ d1.toNat := by omega
          have h1b : (d1.toNat : Int) ≤ 57 := by omega
          by_cases h23 : 48 ≤ d2.toNat ∧ d2.toNat ≤ 57 ∧ 48 ≤ d3.toNat ∧ d3.toNat ≤ 57
          · let val : Nat := (d1.toNat - 48) * 100 + (d2.toNat - 48) * 10 + (d3.toNat - 48)
            have hval_int :
                ((d1.toNat : Int) - 48) * 100 + ((d2.toNat : Int) - 48) * 10 + ((d3.toNat : Int) - 48) =
                  (val : Int) := by omega
            have h2a : (48 : Int) ≤ d2.toNat := by omega
            have h2b : (d2.toNat : Int) ≤ 57 := by omega
            have h3a : (48 : Int) ≤ d3.toNat := by omega
            have h3b : (d3.toNat : Int) ≤ 57 := by omega
            by_cases hle : val ≤ 255
            · left
              let b : UInt8 := UInt8.ofNat val
              have hb_nat : b.toNat = val := Nat.mod_eq_of_lt (by omega)
              refine ⟨b, r3, by simp; omega, ?_⟩
              unfold Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1»
              have hle' : (val : Int) ≤ 255 := by omega
              simp [hmi1, hmi2, hmi3, Term.Bitstring.extract, hmt3,
                h1a, h1b, h2a, h2b, h3a, h3b, hval_int, hle', hb_nat]
            · right
              obtain ⟨v, hv, hnew⟩ := isDnsErr_new "invalid_decimal_escape"
              refine ⟨v, hv, ?_⟩
              unfold Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1»
              have hgt' : ¬ (val : Int) ≤ 255 := by omega
              simp [hmi1, hmi2, hmi3, Term.Bitstring.extract, hmt3,
                h1a, h1b, h2a, h2b, h3a, h3b, hval_int, hgt']
              exact hnew
          · right
            obtain ⟨v, hv, hnew⟩ := isDnsErr_new "invalid_decimal_escape"
            refine ⟨v, hv, ?_⟩
            unfold Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1»
            by_cases h2a : (48 : Int) ≤ d2.toNat
            · by_cases h2b : (d2.toNat : Int) ≤ 57
              · by_cases h3a : (48 : Int) ≤ d3.toNat
                · have h3b : ¬ (d3.toNat : Int) ≤ 57 := by omega
                  simp [hmi1, hmi2, hmi3, Term.Bitstring.extract, hmt1, hmt3,
                    h1a, h1b, h2a, h2b, h3a, h3b]
                  exact hnew
                · simp [hmi1, hmi2, hmi3, Term.Bitstring.extract, hmt1, hmt3,
                    h1a, h1b, h2a, h2b, h3a]
                  exact hnew
              · simp [hmi1, hmi2, hmi3, Term.Bitstring.extract, hmt1, hmt3,
                  h1a, h1b, h2a, h2b]
                exact hnew
            · simp [hmi1, hmi2, hmi3, Term.Bitstring.extract, hmt1, hmt3,
                h1a, h1b, h2a]
              exact hnew
    · left
      have hnd : d1.toNat < 48 ∨ 57 < d1.toNat := by omega
      exact ⟨d1, r1, by simp, unescape_backslash_non_digit d1 r1 hnd⟩

/-! ### Part 3: `unescape_bytes/2` round-trip and totality -/

private theorem unescape_bytes_escapeList (bs : List UInt8) (count : Nat)
    (hle : count + bs.length ≤ 63) :
    Elixir.Zeroconf.Codec.DnsName.«unescape_bytes/2» (binOf (escapeList bs)) (.integer count) =
      .ok (.tuple #[.atom "ok", binOf bs]) := by
  induction bs generalizing count with
  | nil =>
    rw [Elixir.Zeroconf.Codec.DnsName.«unescape_bytes/2»]
    simp [escapeList, Term.Bitstring.matchEnd_byte_nil]
  | cons b rest ih =>
    have hlt63 : ¬ (63 : Int) ≤ count := by simp at hle; omega
    have hlt63_nat : count < 63 := by simp at hle; omega
    have hnext_le : (count + 1) + rest.length ≤ 63 := by simp at hle; omega
    have hih := ih (count + 1) hnext_le
    simp only [Int.natCast_add, Int.ofNat_one] at hih
    by_cases h46 : b = 46
    · subst h46
      rw [Elixir.Zeroconf.Codec.DnsName.«unescape_bytes/2»]
      have hme := Term.Bitstring.matchEnd_byte (92 : UInt8) ((46 : UInt8) :: escapeList rest) (Term.Bitstring.valid_aligned _)
      have hmi := Term.Bitstring.matchInteger_byte (92 : UInt8) ((46 : UInt8) :: escapeList rest) (Term.Bitstring.valid_aligned _)
      have hmt := matchTail_aligned ⟨((46 : UInt8) :: escapeList rest).toArray⟩
      have hbs := unescape_backslash_non_digit (46 : UInt8) (escapeList rest) (by decide)
      have hpre := prepend_unescaped_ok (46 : UInt8) rest
      simp only [show ((46 : UInt8).toNat : Int) = 46 from rfl] at hpre
      simp only [escapeList, escapeByte, ↓reduceIte, List.cons_append, List.nil_append]
      simp [hme, hmi, Term.Bitstring.extract, hmt, hlt63, hbs, hih, hpre]
    · by_cases h92 : b = 92
      · subst h92
        rw [Elixir.Zeroconf.Codec.DnsName.«unescape_bytes/2»]
        have hme := Term.Bitstring.matchEnd_byte (92 : UInt8) ((92 : UInt8) :: escapeList rest) (Term.Bitstring.valid_aligned _)
        have hmi := Term.Bitstring.matchInteger_byte (92 : UInt8) ((92 : UInt8) :: escapeList rest) (Term.Bitstring.valid_aligned _)
        have hmt := matchTail_aligned ⟨((92 : UInt8) :: escapeList rest).toArray⟩
        have hbs := unescape_backslash_non_digit (92 : UInt8) (escapeList rest) (by decide)
        have hpre := prepend_unescaped_ok (92 : UInt8) rest
        simp only [show ((92 : UInt8).toNat : Int) = 92 from rfl] at hpre
        simp only [escapeList, escapeByte, h46, ↓reduceIte, List.cons_append, List.nil_append]
        simp [hme, hmi, Term.Bitstring.extract, hmt, hlt63, hbs, hih, hpre]
      · by_cases hctrl : b.toNat < 32 ∨ b.toNat = 127
        · rw [Elixir.Zeroconf.Codec.DnsName.«unescape_bytes/2»]
          let d1 : UInt8 := UInt8.ofNat (b.toNat / 100 + 48)
          let d2 : UInt8 := UInt8.ofNat ((b.toNat % 100) / 10 + 48)
          let d3 : UInt8 := UInt8.ofNat (b.toNat % 10 + 48)
          have hme := Term.Bitstring.matchEnd_byte (92 : UInt8) (d1 :: d2 :: d3 :: escapeList rest) (Term.Bitstring.valid_aligned _)
          have hmi := Term.Bitstring.matchInteger_byte (92 : UInt8) (d1 :: d2 :: d3 :: escapeList rest) (Term.Bitstring.valid_aligned _)
          have hmt := matchTail_aligned ⟨(d1 :: d2 :: d3 :: escapeList rest).toArray⟩
          have hbs : Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1»
              (binOf (d1 :: d2 :: d3 :: escapeList rest)) =
              .ok (.tuple #[.atom "ok", .integer b.toNat, binOf (escapeList rest)]) :=
            unescape_backslash_dec b (escapeList rest)
          have hesc : escapeList (b :: rest) = (92 : UInt8) :: d1 :: d2 :: d3 :: escapeList rest := by
            simp only [escapeList, escapeByte, h46, h92, hctrl, ↓reduceIte,
              List.cons_append, List.nil_append, d1, d2, d3]
          rw [hesc]
          simp [hme, hmi, Term.Bitstring.extract, hmt, hlt63, hbs, hih, prepend_unescaped_ok]
        · rw [Elixir.Zeroconf.Codec.DnsName.«unescape_bytes/2»]
          have hme := Term.Bitstring.matchEnd_byte b (escapeList rest) (Term.Bitstring.valid_aligned _)
          have hmi := Term.Bitstring.matchInteger_byte b (escapeList rest) (Term.Bitstring.valid_aligned _)
          have hmt := matchTail_aligned ⟨(escapeList rest).toArray⟩
          have hne46 : (b.toNat : Int) ≠ 46 := toNat_ne_of_ne h46
          have hne92 : (b.toNat : Int) ≠ 92 := toNat_ne_of_ne h92
          simp only [escapeList, escapeByte, h46, h92, hctrl, ↓reduceIte, List.cons_append, List.nil_append]
          simp only [hme, hmi, Term.Bitstring.extract, hmt]
          split
          · rename_i heq; exact absurd (Term.integer.inj heq) hne46
          · rw [guard_ge63_false count hlt63_nat]
            split
            · rename_i heq; exact absurd (Term.integer.inj heq) hne92
            · simp [hih, prepend_unescaped_ok]

private theorem escape_label_of_valid (l : List UInt8) (h1 : 1 ≤ l.length) (h63 : l.length ≤ 63) :
    Elixir.Zeroconf.Codec.DnsName.«escape_label/1» (binOf l) =
      .ok (.tuple #[.atom "ok", binOf (escapeList l)]) := by
  have hsz := byte_size_binOf l
  have hne : l ≠ [] := by intro h0; subst h0; simp at h1
  have hnot_gt63 : ¬ (63 : Int) < l.length := by omega
  have hesc := escape_bytes_eq l
  simp [Elixir.Zeroconf.Codec.DnsName.«escape_label/1», hsz, hne, hnot_gt63, hesc]

theorem dns_label_escape_unescape_roundtrip (label : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«dns_label_escape_unescape_roundtrip:requires/1» label =
        .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«dns_label_escape_unescape_roundtrip:ensures/1» label =
      .ok Term.true := by
  obtain ⟨bs, rfl, hge1, hle63⟩ := valid_label_extract
    (by simpa [Elixir.Zeroconf.CodecLawsTest.«dns_label_escape_unescape_roundtrip:requires/1»] using requires)
  cases bs with
  | nil => simp at hge1
  | cons b rest =>
    have hesc_lbl := escape_label_of_valid (b :: rest) hge1 hle63
    obtain ⟨c, cs, hesc_cons, _⟩ := escapeList_cons_ne_dot b rest
    have hunesc := unescape_bytes_escapeList (b :: rest) 0 (by omega)
    simp only [Int.ofNat_zero] at hunesc
    have hunesc_lbl : Elixir.Zeroconf.Codec.DnsName.«unescape_label/1» (binOf (escapeList (b :: rest))) =
        .ok (.tuple #[.atom "ok", binOf (b :: rest)]) := by
      rw [hesc_cons]
      simp only [Elixir.Zeroconf.Codec.DnsName.«unescape_label/1»]
      rw [← hesc_cons]
      exact hunesc
    simp [Elixir.Zeroconf.CodecLawsTest.«dns_label_escape_unescape_roundtrip:ensures/1»,
      hesc_lbl, hunesc_lbl]

private theorem unescape_bytes_total (n : Nat) :
    ∀ (bs : List UInt8) (count : Nat), bs.length ≤ n → count ≤ 63 →
      (∃ raw : List UInt8,
        raw.length + count ≤ 63 ∧
        (bs ≠ [] → 1 ≤ raw.length) ∧
        Elixir.Zeroconf.Codec.DnsName.«unescape_bytes/2» (binOf bs) (.integer count) =
          .ok (.tuple #[.atom "ok", binOf raw])) ∨
      (∃ v, isDnsErr v ∧
        Elixir.Zeroconf.Codec.DnsName.«unescape_bytes/2» (binOf bs) (.integer count) = .ok v) := by
  induction n with
  | zero =>
    intro bs count hle hc
    have hnil : bs = [] := List.eq_nil_of_length_eq_zero (by omega)
    subst hnil
    left
    refine ⟨[], by simp; omega, fun h => absurd rfl h, ?_⟩
    rw [Elixir.Zeroconf.Codec.DnsName.«unescape_bytes/2»]
    simp [Term.Bitstring.matchEnd_byte_nil]
  | succ k ih =>
    intro bs count hle hc
    cases bs with
    | nil =>
      left
      refine ⟨[], by simp; omega, fun h => absurd rfl h, ?_⟩
      rw [Elixir.Zeroconf.Codec.DnsName.«unescape_bytes/2»]
      simp [Term.Bitstring.matchEnd_byte_nil]
    | cons b rest =>
      rw [Elixir.Zeroconf.Codec.DnsName.«unescape_bytes/2»]
      have hme := Term.Bitstring.matchEnd_byte b rest (Term.Bitstring.valid_aligned _)
      have hmi := Term.Bitstring.matchInteger_byte b rest (Term.Bitstring.valid_aligned _)
      have hmt := matchTail_aligned ⟨rest.toArray⟩
      simp only [hme, hmi, Term.Bitstring.extract, hmt]
      by_cases h46 : b.toNat = 46
      · right
        have hb : b = 46 := uint8_eq_of_toNat h46
        subst hb
        obtain ⟨v, hv, hnew⟩ := isDnsErr_new "unescaped_dot"
        refine ⟨v, hv, ?_⟩
        simpa using hnew
      · have hne46 : (b.toNat : Int) ≠ 46 := by omega
        split
        · rename_i heq; exact absurd (Term.integer.inj heq) hne46
        · by_cases hge63 : 63 ≤ count
          · right
            have hge63' : (63 : Int) ≤ count := by omega
            obtain ⟨v, hv, hnew⟩ := isDnsErr_new "label_too_long"
            refine ⟨v, hv, ?_⟩
            simp [hge63']
            exact hnew
          · have hlt63 : ¬ (63 : Int) ≤ count := by omega
            have hlt63_nat : count < 63 := by omega
            by_cases h92 : b.toNat = 92
            · have hb : b = 92 := uint8_eq_of_toNat h92
              subst hb
              rcases unescape_backslash_total rest with ⟨ub, next, hlt_next, hok_bs⟩ | ⟨v, hv, herr_bs⟩
              · have hnext_le : next.length ≤ k := by simp at hle; omega
                rcases ih next (count + 1) hnext_le (by omega) with ⟨tail, htail_len, _, hok_tail⟩ | ⟨v, hv, herr_tail⟩
                · left
                  simp only [Int.natCast_add, Int.ofNat_one] at hok_tail
                  refine ⟨ub :: tail, by simp; omega, fun _ => by simp, ?_⟩
                  simp [hlt63, hok_bs, hok_tail, prepend_unescaped_ok]
                · right
                  simp only [Int.natCast_add, Int.ofNat_one] at herr_tail
                  refine ⟨v, hv, ?_⟩
                  simp [hlt63, hok_bs, herr_tail, prepend_unescaped_err _ v hv]
              · right
                refine ⟨v, hv, ?_⟩
                rcases hv with ⟨detail, e, _, rfl⟩
                simp [hlt63, herr_bs]
            · have hne92 : (b.toNat : Int) ≠ 92 := by omega
              have hrest_le : rest.length ≤ k := by simp at hle; omega
              rw [guard_ge63_false count hlt63_nat]
              split
              · rename_i heq; exact absurd (Term.integer.inj heq) hne92
              · rcases ih rest (count + 1) hrest_le (by omega) with ⟨tail, htail_len, _, hok_tail⟩ | ⟨v, hv, herr_tail⟩
                · left
                  simp only [Int.natCast_add, Int.ofNat_one] at hok_tail
                  refine ⟨b :: tail, by simp; omega, fun _ => by simp, ?_⟩
                  simp [hok_tail, prepend_unescaped_ok]
                · right
                  simp only [Int.natCast_add, Int.ofNat_one] at herr_tail
                  refine ⟨v, hv, ?_⟩
                  simp [herr_tail, prepend_unescaped_err _ v hv]

theorem dns_label_unescape_total (bin : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«dns_label_unescape_total:requires/1» bin = .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«dns_label_unescape_total:ensures/1» bin = .ok Term.true := by
  obtain ⟨bs, rfl⟩ := is_binary_eq_binOf
    (by simpa [Elixir.Zeroconf.CodecLawsTest.«dns_label_unescape_total:requires/1»] using requires)
  cases bs with
  | nil =>
    simp [Elixir.Zeroconf.CodecLawsTest.«dns_label_unescape_total:ensures/1»,
      Elixir.Zeroconf.Codec.DnsName.«unescape_label/1»,
      Elixir.Zeroconf.Error.«new/2», Term.getMapKeys]
  | cons b rest =>
    have htot := unescape_bytes_total (b :: rest).length (b :: rest) 0 (Nat.le_refl _) (by omega)
    simp only [Int.ofNat_zero] at htot
    rcases htot with ⟨raw, hlen63, hlen1, hok⟩ | ⟨v, hv, herr⟩
    · have h1 : (1 : Int) ≤ raw.length := by have := hlen1 (List.cons_ne_nil _ _); omega
      have h63 : (raw.length : Int) ≤ 63 := by omega
      have hsz := byte_size_binOf raw
      have hvalid : Elixir.Zeroconf.Codec.DnsName.«valid_label?/1» (binOf raw) = .ok Term.true := by
        simp [Elixir.Zeroconf.Codec.DnsName.«valid_label?/1», hsz, h1, h63]
      simp [Elixir.Zeroconf.CodecLawsTest.«dns_label_unescape_total:ensures/1»,
        Elixir.Zeroconf.Codec.DnsName.«unescape_label/1», hok, hvalid]
    · rcases hv with ⟨detail, e, hnew, rfl⟩
      simp [Elixir.Zeroconf.Error.«new/2»] at hnew
      subst hnew
      simp [Elixir.Zeroconf.CodecLawsTest.«dns_label_unescape_total:ensures/1»,
        Elixir.Zeroconf.Codec.DnsName.«unescape_label/1», herr, Term.getMapKeys]

/-! ### Part 4: Oversized label rejection -/

theorem dns_label_rejects_oversized (label : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«dns_label_rejects_oversized:requires/1» label = .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«dns_label_rejects_oversized:ensures/1» label = .ok Term.true := by
  have hbin : Erlang.erlang.«is_binary/1» label = .ok Term.true := by
    cases label with
    | bitstring _ trailing _ =>
      rcases trailing with ⟨tr, _⟩
      cases tr with
      | zero => rfl
      | succ _ =>
        simp [Elixir.Zeroconf.CodecLawsTest.«dns_label_rejects_oversized:requires/1»] at requires
    | _ =>
      simp [Elixir.Zeroconf.CodecLawsTest.«dns_label_rejects_oversized:requires/1»] at requires
  obtain ⟨bs, rfl⟩ := is_binary_eq_binOf hbin
  have hsz := byte_size_binOf bs
  simp [Elixir.Zeroconf.CodecLawsTest.«dns_label_rejects_oversized:requires/1», hsz] at requires
  have hne : bs ≠ [] := by intro h0; subst h0; simp at requires
  simp [Elixir.Zeroconf.CodecLawsTest.«dns_label_rejects_oversized:ensures/1»,
    Elixir.Zeroconf.Codec.DnsName.«escape_label/1», Elixir.Zeroconf.Error.«new/2»,
    hsz, hne, requires]

/-! ### Part 5: `take_label`, `join`, and `split` round-trip -/

private def tailStatus : List UInt8 → Term
  | [] => .atom "done"
  | [(46 : UInt8)] => .atom "done"
  | (46 : UInt8) :: c :: tail => .tuple #[.atom "more", binOf (c :: tail)]
  | _ => .atom "unused"

private theorem take_label_escapeList (bs suf : List UInt8) (count : Nat)
    (h1 : 1 ≤ count + bs.length) (h63 : count + bs.length ≤ 63)
    (hsuf : suf = [] ∨ suf = [(46 : UInt8)] ∨ ∃ c tail, suf = (46 : UInt8) :: c :: tail) :
    Elixir.Zeroconf.Codec.DnsName.«take_label/2» (binOf (escapeList bs ++ suf)) (.integer count) =
      .ok (.tuple #[.atom "ok", binOf bs, tailStatus suf]) := by
  induction bs generalizing count with
  | nil =>
    have hgt0 : 0 < count := by simp at h1; omega
    rcases hsuf with rfl | rfl | ⟨c, tail, rfl⟩
    · rw [Elixir.Zeroconf.Codec.DnsName.«take_label/2»]
      simp [escapeList, Term.Bitstring.matchEnd_byte_nil, hgt0, tailStatus]
    · rw [Elixir.Zeroconf.Codec.DnsName.«take_label/2»]
      have hme := Term.Bitstring.matchEnd_byte (46 : UInt8) [] (Term.Bitstring.valid_aligned _)
      have hmi := Term.Bitstring.matchInteger_byte (46 : UInt8) [] (Term.Bitstring.valid_aligned _)
      simp [escapeList, hme, hmi, Term.Bitstring.matchEnd_byte_nil,
        Term.Bitstring.extract, hgt0, tailStatus]
    · rw [Elixir.Zeroconf.Codec.DnsName.«take_label/2»]
      have hme := Term.Bitstring.matchEnd_byte (46 : UInt8) (c :: tail) (Term.Bitstring.valid_aligned _)
      have hmi := Term.Bitstring.matchInteger_byte (46 : UInt8) (c :: tail) (Term.Bitstring.valid_aligned _)
      have hme2 := Term.Bitstring.matchEnd_byte c tail (Term.Bitstring.valid_aligned _)
      have hmt := matchTail_aligned ⟨(c :: tail).toArray⟩
      simp [escapeList, hme, hmi, hme2, hmt, Term.Bitstring.extract, hgt0, tailStatus]
  | cons b rest ih =>
    have hlt63 : ¬ (63 : Int) ≤ count := by simp at h63; omega
    have hlt63_nat : count < 63 := by simp at h63; omega
    have hnext1 : 1 ≤ (count + 1) + rest.length := by omega
    have hnext63 : (count + 1) + rest.length ≤ 63 := by simp at h63; omega
    have hih := ih (count + 1) hnext1 hnext63
    simp only [Int.natCast_add, Int.ofNat_one] at hih
    by_cases h46 : b = 46
    · subst h46
      rw [Elixir.Zeroconf.Codec.DnsName.«take_label/2»]
      have hme := Term.Bitstring.matchEnd_byte (92 : UInt8) ((46 : UInt8) :: (escapeList rest ++ suf)) (Term.Bitstring.valid_aligned _)
      have hmi := Term.Bitstring.matchInteger_byte (92 : UInt8) ((46 : UInt8) :: (escapeList rest ++ suf)) (Term.Bitstring.valid_aligned _)
      have hmt := matchTail_aligned ⟨((46 : UInt8) :: (escapeList rest ++ suf)).toArray⟩
      have hbs := unescape_backslash_non_digit (46 : UInt8) (escapeList rest ++ suf) (by decide)
      have hpre := prepend_taken_ok (46 : UInt8) rest (tailStatus suf)
      simp only [show ((46 : UInt8).toNat : Int) = 46 from rfl] at hpre
      simp only [escapeList, escapeByte, ↓reduceIte, List.cons_append, List.nil_append]
      simp [hme, hmi, Term.Bitstring.extract, hmt, hlt63, hbs, hih, hpre]
    · by_cases h92 : b = 92
      · subst h92
        rw [Elixir.Zeroconf.Codec.DnsName.«take_label/2»]
        have hme := Term.Bitstring.matchEnd_byte (92 : UInt8) ((92 : UInt8) :: (escapeList rest ++ suf)) (Term.Bitstring.valid_aligned _)
        have hmi := Term.Bitstring.matchInteger_byte (92 : UInt8) ((92 : UInt8) :: (escapeList rest ++ suf)) (Term.Bitstring.valid_aligned _)
        have hmt := matchTail_aligned ⟨((92 : UInt8) :: (escapeList rest ++ suf)).toArray⟩
        have hbs := unescape_backslash_non_digit (92 : UInt8) (escapeList rest ++ suf) (by decide)
        have hpre := prepend_taken_ok (92 : UInt8) rest (tailStatus suf)
        simp only [show ((92 : UInt8).toNat : Int) = 92 from rfl] at hpre
        simp only [escapeList, escapeByte, h46, ↓reduceIte, List.cons_append, List.nil_append]
        simp [hme, hmi, Term.Bitstring.extract, hmt, hlt63, hbs, hih, hpre]
      · by_cases hctrl : b.toNat < 32 ∨ b.toNat = 127
        · rw [Elixir.Zeroconf.Codec.DnsName.«take_label/2»]
          let d1 : UInt8 := UInt8.ofNat (b.toNat / 100 + 48)
          let d2 : UInt8 := UInt8.ofNat ((b.toNat % 100) / 10 + 48)
          let d3 : UInt8 := UInt8.ofNat (b.toNat % 10 + 48)
          have hme := Term.Bitstring.matchEnd_byte (92 : UInt8) (d1 :: d2 :: d3 :: (escapeList rest ++ suf)) (Term.Bitstring.valid_aligned _)
          have hmi := Term.Bitstring.matchInteger_byte (92 : UInt8) (d1 :: d2 :: d3 :: (escapeList rest ++ suf)) (Term.Bitstring.valid_aligned _)
          have hmt := matchTail_aligned ⟨(d1 :: d2 :: d3 :: (escapeList rest ++ suf)).toArray⟩
          have hbs : Elixir.Zeroconf.Codec.DnsName.«unescape_backslash/1»
              (binOf (d1 :: d2 :: d3 :: (escapeList rest ++ suf))) =
              .ok (.tuple #[.atom "ok", .integer b.toNat, binOf (escapeList rest ++ suf)]) :=
            unescape_backslash_dec b (escapeList rest ++ suf)
          have hesc : escapeList (b :: rest) ++ suf =
              (92 : UInt8) :: d1 :: d2 :: d3 :: (escapeList rest ++ suf) := by
            simp only [escapeList, escapeByte, h46, h92, hctrl, ↓reduceIte,
              List.cons_append, List.nil_append, d1, d2, d3]
          rw [hesc]
          simp [hme, hmi, Term.Bitstring.extract, hmt, hlt63, hbs, hih, prepend_taken_ok]
        · rw [Elixir.Zeroconf.Codec.DnsName.«take_label/2»]
          have hme := Term.Bitstring.matchEnd_byte b (escapeList rest ++ suf) (Term.Bitstring.valid_aligned _)
          have hmi := Term.Bitstring.matchInteger_byte b (escapeList rest ++ suf) (Term.Bitstring.valid_aligned _)
          have hmt := matchTail_aligned ⟨(escapeList rest ++ suf).toArray⟩
          have hne46 : (b.toNat : Int) ≠ 46 := toNat_ne_of_ne h46
          have hne92 : (b.toNat : Int) ≠ 92 := toNat_ne_of_ne h92
          simp only [escapeList, escapeByte, h46, h92, hctrl, ↓reduceIte, List.cons_append, List.nil_append]
          simp only [hme, hmi, Term.Bitstring.extract, hmt]
          split
          · rename_i heq; exact absurd (Term.integer.inj heq) hne46
          · split
            · rename_i heq; exact absurd (Term.integer.inj heq) hne46
            · split
              · rename_i heq; exact absurd (Term.integer.inj heq) hne46
              · rw [guard_ge63_false count hlt63_nat]
                split
                · rename_i heq; exact absurd (Term.integer.inj heq) hne92
                · simp [hih, prepend_taken_ok]

private def wireSum : List (List UInt8) → Nat
  | [] => 0
  | l :: ls => l.length + 1 + wireSum ls

private def joinBytes : List (List UInt8) → List UInt8
  | [] => []
  | [l] => escapeList l
  | l :: l2 :: rest => escapeList l ++ (46 : UInt8) :: joinBytes (l2 :: rest)

private theorem joinBytes_cons_ne_dot (l : List UInt8) (ls : List (List UInt8)) (hne : l ≠ []) :
    ∃ c cs, joinBytes (l :: ls) = c :: cs ∧ c ≠ 46 := by
  cases l with
  | nil => exact absurd rfl hne
  | cons b rest =>
    obtain ⟨c, cs, heq, hc⟩ := escapeList_cons_ne_dot b rest
    cases ls with
    | nil => exact ⟨c, cs, by simp [joinBytes, heq], hc⟩
    | cons l2 ls2 =>
      exact ⟨c, cs ++ (46 : UInt8) :: joinBytes (l2 :: ls2), by simp [joinBytes, heq], hc⟩

private theorem valid_label_list_to_list (t : Term)
    (h : Elixir.Zeroconf.CodecLawsTest.«valid_label_list?/1» t = .ok Term.true) :
    ∃ (l : List UInt8) (ls : List (List UInt8)),
      t = Term.list ((l :: ls).map binOf) ∧
      (∀ x ∈ l :: ls, 1 ≤ x.length ∧ x.length ≤ 63) := by
  cases t with
  | cons hd tl =>
    cases tl with
    | nil =>
      simp [Elixir.Zeroconf.CodecLawsTest.«valid_label_list?/1»] at h
      obtain ⟨bs, rfl, h1, h63⟩ := valid_label_extract h
      refine ⟨bs, [], rfl, ?_⟩
      intro x hx
      rcases List.mem_singleton.mp hx with rfl
      exact ⟨h1, h63⟩
    | cons hd2 tl2 =>
      simp [Elixir.Zeroconf.CodecLawsTest.«valid_label_list?/1»] at h
      rcases h with ⟨hhd, hrest⟩
      obtain ⟨bs, rfl, h1, h63⟩ := valid_label_extract hhd
      obtain ⟨l2, ls2, htl_eq, hvalid2⟩ := valid_label_list_to_list (.cons hd2 tl2) hrest
      refine ⟨bs, l2 :: ls2, by simp [htl_eq], ?_⟩
      intro x hx
      rcases List.mem_cons.mp hx with rfl | hmem
      · exact ⟨h1, h63⟩
      · exact hvalid2 x hmem
    | _ =>
      simp [Elixir.Zeroconf.CodecLawsTest.«valid_label_list?/1»] at h
  | _ =>
    simp [Elixir.Zeroconf.CodecLawsTest.«valid_label_list?/1»] at h

private theorem wire_length_acc_eq (ls : List (List UInt8)) (acc : Nat) :
    Elixir.Zeroconf.Codec.DnsName.«wire_length_acc/2» (Term.list (ls.map binOf)) (.integer acc) =
      .ok (.integer (acc + wireSum ls : Nat)) := by
  induction ls generalizing acc with
  | nil =>
    simp [Elixir.Zeroconf.Codec.DnsName.«wire_length_acc/2», wireSum]
  | cons l rest ih =>
    have hsz := byte_size_binOf l
    have hadd : ((acc : Int) + (l.length : Int) + 1) = ((acc + l.length + 1 : Nat) : Int) := by omega
    simp only [List.map_cons, Term.list, Elixir.Zeroconf.Codec.DnsName.«wire_length_acc/2»,
      hsz, Erlang.erlang.«+/2», Bind.bind, Except.bind, hadd]
    rw [ih (acc + l.length + 1)]
    have hsum : acc + l.length + 1 + wireSum rest = acc + wireSum (l :: rest) := by
      simp [wireSum]; omega
    rw [hsum]

private theorem join_labels_eq (ls : List (List UInt8)) (w : Nat)
    (hne : ls ≠ [])
    (hvalid : ∀ x ∈ ls, 1 ≤ x.length ∧ x.length ≤ 63)
    (hw : w + wireSum ls ≤ 255) :
    Elixir.Zeroconf.Codec.DnsName.«join_labels/2» (Term.list (ls.map binOf)) (.integer w) =
      .ok (.tuple #[.atom "ok", binOf (joinBytes ls)]) := by
  match ls with
  | [] => exact absurd rfl hne
  | [l] =>
    have ⟨h1, h63⟩ := hvalid l (List.mem_cons_self ..)
    have hsz := byte_size_binOf l
    have hesc_lbl := escape_label_of_valid l h1 h63
    have hnot_gt255 : ¬ (255 : Int) < (w : Int) + (l.length : Int) + 1 := by
      simp [wireSum] at hw; omega
    simp [Elixir.Zeroconf.Codec.DnsName.«join_labels/2», hesc_lbl, hsz, hnot_gt255, joinBytes]
  | l :: l2 :: rest =>
    have ⟨h1, h63⟩ := hvalid l (List.mem_cons_self ..)
    have hsz := byte_size_binOf l
    have hesc_lbl := escape_label_of_valid l h1 h63
    have hadd1 : Erlang.erlang.«+/2» (.integer w) (.integer l.length) =
        .ok (.integer (w + l.length : Nat)) := by simp
    have hadd2 := plus_one_nat (w + l.length)
    have hgt_f := gt255_false (w + l.length + 1) (by simp [wireSum] at hw; omega)
    have htail := join_labels_eq (l2 :: rest) (w + l.length + 1) (List.cons_ne_nil _ _)
      (fun x hx => hvalid x (List.mem_cons_of_mem l hx))
      (by simp [wireSum] at hw ⊢; omega)
    simp only [List.map_cons, Term.list] at htail
    simp only [List.map_cons, Term.list, Elixir.Zeroconf.Codec.DnsName.«join_labels/2»,
      Elixir.Zeroconf.Codec.DnsName.«join_tail/3»,
      hesc_lbl, hsz, hadd1, hadd2, hgt_f, Term.false, htail,
      integerSegment_46, Term.Bitstring.binarySegment_aligned,
      Bind.bind, Except.bind, Term.Bitstring.append_bytes,
      List.cons_append, List.nil_append, joinBytes]
    rfl

private theorem split_labels_joinBytes (ls : List (List UInt8)) (suf : List UInt8)
    (w : Nat) (acc : List Term)
    (hne : ls ≠ [])
    (hsuf : suf = [] ∨ suf = [(46 : UInt8)])
    (hvalid : ∀ x ∈ ls, 1 ≤ x.length ∧ x.length ≤ 63)
    (hw : w + wireSum ls ≤ 255) :
    Elixir.Zeroconf.Codec.DnsName.«split_labels/3» (binOf (joinBytes ls ++ suf)) (.integer w) (Term.list acc) =
      .ok (.tuple #[.atom "ok", Term.list (acc.reverse ++ ls.map binOf)]) := by
  match ls with
  | [] => exact absurd rfl hne
  | [l] =>
    have ⟨h1, h63⟩ := hvalid l (List.mem_cons_self ..)
    have htake := take_label_escapeList l suf 0 (by omega) (by omega)
      (by rcases hsuf with rfl | rfl; exact Or.inl rfl; exact Or.inr (Or.inl rfl))
    simp only [Int.ofNat_zero] at htake
    have hts : tailStatus suf = .atom "done" := by rcases hsuf with rfl | rfl <;> rfl
    rw [hts] at htake
    have hsz := byte_size_binOf l
    have hnot_gt255 : ¬ (255 : Int) < (w : Int) + (l.length : Int) + 1 := by
      simp [wireSum] at hw; omega
    rw [Elixir.Zeroconf.Codec.DnsName.«split_labels/3»]
    simp only [joinBytes]
    simp [htake, hsz, hnot_gt255, lists_reverse_cons_eq]
  | l :: l2 :: rest =>
    have ⟨h1, h63⟩ := hvalid l (List.mem_cons_self ..)
    have ⟨h1_2, _⟩ := hvalid l2 (List.mem_cons_of_mem l (List.mem_cons_self ..))
    have hl2_ne : l2 ≠ [] := fun h => by subst h; simp at h1_2
    obtain ⟨c, cs, hjb2, _⟩ := joinBytes_cons_ne_dot l2 rest hl2_ne
    have htail_cons : joinBytes (l2 :: rest) ++ suf = c :: (cs ++ suf) := by
      rw [hjb2]; rfl
    have htake := take_label_escapeList l ((46 : UInt8) :: (joinBytes (l2 :: rest) ++ suf)) 0
      (by omega) (by omega) (Or.inr (Or.inr ⟨c, cs ++ suf, by rw [htail_cons]⟩))
    simp only [Int.ofNat_zero] at htake
    have hts : tailStatus ((46 : UInt8) :: (joinBytes (l2 :: rest) ++ suf)) =
        .tuple #[.atom "more", binOf (joinBytes (l2 :: rest) ++ suf)] := by
      rw [htail_cons]; rfl
    rw [hts] at htake
    have hsz := byte_size_binOf l
    have hadd1 : Erlang.erlang.«+/2» (.integer w) (.integer l.length) =
        .ok (.integer (w + l.length : Nat)) := by simp
    have hadd2 := plus_one_nat (w + l.length)
    have hgt_f := gt255_false (w + l.length + 1) (by simp [wireSum] at hw; omega)
    rw [Elixir.Zeroconf.Codec.DnsName.«split_labels/3»]
    simp only [joinBytes, List.append_assoc, List.cons_append]
    simp only [htake, hsz, hadd1, hadd2, hgt_f, Term.false, Bind.bind, Except.bind]
    have hstep := split_labels_joinBytes (l2 :: rest) suf (w + l.length + 1) (binOf l :: acc)
      (List.cons_ne_nil _ _) hsuf
      (fun x hx => hvalid x (List.mem_cons_of_mem l hx))
      (by simp [wireSum] at hw ⊢; omega)
    simpa [Term.list, List.reverse_cons, List.append_assoc] using hstep

private theorem split_of_valid_bytes (bs : List UInt8) (hne0 : bs ≠ []) (hne46 : bs ≠ [46]) :
    Elixir.Zeroconf.Codec.DnsName.«split/1» (binOf bs) =
      Elixir.Zeroconf.Codec.DnsName.«split_labels/3» (binOf bs) (.integer 1) .nil := by
  unfold Elixir.Zeroconf.Codec.DnsName.«split/1»
  split
  · rename_i heq
    have : bs = [] := by
      have := Term.bitstring.inj heq
      simpa using congrArg (fun ba => ba.data.toList) this.1
    exact absurd this hne0
  · rename_i heq
    have : bs = [46] := by
      have := Term.bitstring.inj heq
      simpa using congrArg (fun ba => ba.data.toList) this.1
    exact absurd this hne46
  · rename_i heq
    rw [← heq]
  · rename_i hbot; exfalso; exact hbot _ _ rfl

theorem dns_name_join_split_roundtrip (labels : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«dns_name_join_split_roundtrip:requires/1» labels =
        .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«dns_name_join_split_roundtrip:ensures/1» labels =
      .ok Term.true := by
  simp [Elixir.Zeroconf.CodecLawsTest.«dns_name_join_split_roundtrip:requires/1»] at requires
  rcases requires with ⟨hvalid_t, hwire⟩
  obtain ⟨l, ls, rfl, hvalid⟩ := valid_label_list_to_list labels hvalid_t
  have hwl := wire_length_acc_eq (l :: ls) 1
  simp only [Int.ofNat_one, List.map_cons] at hwl
  simp [Elixir.Zeroconf.Codec.DnsName.«wire_length/1», hwl] at hwire
  have hw : 1 + wireSum (l :: ls) ≤ 255 := by omega
  have hjoin_lbl := join_labels_eq (l :: ls) 1 (List.cons_ne_nil _ _) hvalid hw
  simp only [Int.ofNat_one, List.map_cons, Term.list] at hjoin_lbl
  have hjoin : Elixir.Zeroconf.Codec.DnsName.«join/1» (Term.list (binOf l :: ls.map binOf)) =
      .ok (.tuple #[.atom "ok", binOf (joinBytes (l :: ls))]) := by
    simp [Elixir.Zeroconf.Codec.DnsName.«join/1», hjoin_lbl]
  have ⟨hl1, _⟩ := hvalid l (List.mem_cons_self ..)
  have hl_ne : l ≠ [] := fun h => by subst h; simp at hl1
  obtain ⟨c, cs, hjb_cons, hc_ne46⟩ := joinBytes_cons_ne_dot l ls hl_ne
  have hjb_ne0 : joinBytes (l :: ls) ≠ [] := by rw [hjb_cons]; exact List.cons_ne_nil _ _
  have hjb_ne46 : joinBytes (l :: ls) ≠ [46] := by
    rw [hjb_cons]; intro heq; exact hc_ne46 (List.cons.inj heq).1
  have hsplit_plain : Elixir.Zeroconf.Codec.DnsName.«split/1» (binOf (joinBytes (l :: ls))) =
      .ok (.tuple #[.atom "ok", Term.list (binOf l :: ls.map binOf)]) := by
    rw [split_of_valid_bytes _ hjb_ne0 hjb_ne46]
    have hsp := split_labels_joinBytes (l :: ls) [] 1 [] (List.cons_ne_nil _ _) (Or.inl rfl) hvalid hw
    simpa [Int.ofNat_one] using hsp
  have hdot_ne0 : joinBytes (l :: ls) ++ [46] ≠ [] := by
    rw [hjb_cons]; simp
  have hdot_ne46 : joinBytes (l :: ls) ++ [46] ≠ [46] := by
    rw [hjb_cons]; intro heq; exact hc_ne46 (List.cons.inj heq).1
  have hsplit_dot : Elixir.Zeroconf.Codec.DnsName.«split/1» (binOf (joinBytes (l :: ls) ++ [46])) =
      .ok (.tuple #[.atom "ok", Term.list (binOf l :: ls.map binOf)]) := by
    rw [split_of_valid_bytes _ hdot_ne0 hdot_ne46]
    have hsp := split_labels_joinBytes (l :: ls) [46] 1 [] (List.cons_ne_nil _ _) (Or.inr rfl) hvalid hw
    simpa [Int.ofNat_one] using hsp
  simp [Elixir.Zeroconf.CodecLawsTest.«dns_name_join_split_roundtrip:ensures/1»,
    hjoin, hsplit_plain, integerSegment_46, Term.Bitstring.binarySegment_aligned,
    Except.bind, Term.Bitstring.append_bytes, hsplit_dot]

/-! ### Part 6: `take_label`, `split_labels`, and `split` totality -/

private theorem wireSum_append (xs ys : List (List UInt8)) :
    wireSum (xs ++ ys) = wireSum xs + wireSum ys := by
  induction xs with
  | nil => simp [wireSum]
  | cons x rest ih => simp [wireSum, ih]; omega

private theorem wireSum_reverse (xs : List (List UInt8)) :
    wireSum xs.reverse = wireSum xs := by
  induction xs with
  | nil => rfl
  | cons x rest ih =>
    simp [List.reverse_cons, wireSum_append, wireSum, ih]
    omega

private theorem valid_label_list_of_all (l : List UInt8) (ls : List (List UInt8))
    (h : ∀ x ∈ l :: ls, 1 ≤ x.length ∧ x.length ≤ 63) :
    Elixir.Zeroconf.CodecLawsTest.«valid_label_list?/1» (Term.list ((l :: ls).map binOf)) =
      .ok Term.true := by
  induction ls generalizing l with
  | nil =>
    have ⟨h1, h63⟩ := h l (List.mem_cons_self ..)
    have hsz := byte_size_binOf l
    have h1' : (1 : Int) ≤ l.length := by omega
    have h63' : (l.length : Int) ≤ 63 := by omega
    simp [Elixir.Zeroconf.CodecLawsTest.«valid_label_list?/1»,
      Elixir.Zeroconf.Codec.DnsName.«valid_label?/1», hsz, h1', h63']
  | cons l2 rest ih =>
    have ⟨h1, h63⟩ := h l (List.mem_cons_self ..)
    have hsz := byte_size_binOf l
    have h1' : (1 : Int) ≤ l.length := by omega
    have h63' : (l.length : Int) ≤ 63 := by omega
    have htail := ih l2 (fun x hx => h x (List.mem_cons_of_mem l hx))
    simp only [List.map_cons, Term.list] at htail ⊢
    simp [Elixir.Zeroconf.CodecLawsTest.«valid_label_list?/1»,
      Elixir.Zeroconf.Codec.DnsName.«valid_label?/1», hsz, h1', h63', htail]

private theorem take_label_total (n : Nat) :
    ∀ (bs : List UInt8) (count : Nat), bs.length ≤ n → count ≤ 63 →
      (∃ raw : List UInt8,
        1 ≤ count + raw.length ∧ count + raw.length ≤ 63 ∧
        Elixir.Zeroconf.Codec.DnsName.«take_label/2» (binOf bs) (.integer count) =
          .ok (.tuple #[.atom "ok", binOf raw, .atom "done"])) ∨
      (∃ (raw rest : List UInt8),
        1 ≤ count + raw.length ∧ count + raw.length ≤ 63 ∧
        rest.length < bs.length ∧
        Elixir.Zeroconf.Codec.DnsName.«take_label/2» (binOf bs) (.integer count) =
          .ok (.tuple #[.atom "ok", binOf raw, .tuple #[.atom "more", binOf rest]])) ∨
      (∃ v, isDnsErr v ∧
        Elixir.Zeroconf.Codec.DnsName.«take_label/2» (binOf bs) (.integer count) = .ok v) := by
  induction n with
  | zero =>
    intro bs count hle hc
    have hnil : bs = [] := List.eq_nil_of_length_eq_zero (by omega)
    subst hnil
    rw [Elixir.Zeroconf.Codec.DnsName.«take_label/2»]
    by_cases hgt : 0 < count
    · left
      exact ⟨[], by simp; omega, by simp; omega, by simp [Term.Bitstring.matchEnd_byte_nil, hgt]⟩
    · right; right
      obtain ⟨v, hv, hnew⟩ := isDnsErr_new "empty_label"
      refine ⟨v, hv, ?_⟩
      simp [Term.Bitstring.matchEnd_byte_nil, hgt]
      exact hnew
  | succ k ih =>
    intro bs count hle hc
    cases bs with
    | nil =>
      rw [Elixir.Zeroconf.Codec.DnsName.«take_label/2»]
      by_cases hgt : 0 < count
      · left
        exact ⟨[], by simp; omega, by simp; omega, by simp [Term.Bitstring.matchEnd_byte_nil, hgt]⟩
      · right; right
        obtain ⟨v, hv, hnew⟩ := isDnsErr_new "empty_label"
        refine ⟨v, hv, ?_⟩
        simp [Term.Bitstring.matchEnd_byte_nil, hgt]
        exact hnew
    | cons b rest =>
      rw [Elixir.Zeroconf.Codec.DnsName.«take_label/2»]
      have hme := Term.Bitstring.matchEnd_byte b rest (Term.Bitstring.valid_aligned _)
      have hmi := Term.Bitstring.matchInteger_byte b rest (Term.Bitstring.valid_aligned _)
      have hmt := matchTail_aligned ⟨rest.toArray⟩
      simp only [hme, hmi, Term.Bitstring.extract, hmt]
      by_cases h46 : b.toNat = 46
      · have hb : b = 46 := uint8_eq_of_toNat h46
        subst hb
        cases rest with
        | nil =>
          by_cases hgt : 0 < count
          · left
            exact ⟨[], by simp; omega, by simp; omega, by simp [Term.Bitstring.matchEnd_byte_nil, hgt]⟩
          · right; right
            obtain ⟨v, hv, hnew⟩ := isDnsErr_new "empty_label"
            refine ⟨v, hv, ?_⟩
            simp [Term.Bitstring.matchEnd_byte_nil, hgt]
            exact hnew
        | cons r0 rs =>
          have hme2 := Term.Bitstring.matchEnd_byte r0 rs (Term.Bitstring.valid_aligned _)
          by_cases hgt : 0 < count
          · right; left
            exact ⟨[], r0 :: rs, by simp; omega, by simp; omega, by simp, by simp [hme2, hgt]⟩
          · right; right
            obtain ⟨v, hv, hnew⟩ := isDnsErr_new "empty_label"
            refine ⟨v, hv, ?_⟩
            simp [hme2, hgt]
            exact hnew
      · have hne46 : (b.toNat : Int) ≠ 46 := by omega
        split
        · rename_i heq; exact absurd (Term.integer.inj heq) hne46
        · split
          · rename_i heq; exact absurd (Term.integer.inj heq) hne46
          · split
            · rename_i heq; exact absurd (Term.integer.inj heq) hne46
            · by_cases hge63 : 63 ≤ count
              · right; right
                have hge63' : (63 : Int) ≤ count := by omega
                obtain ⟨v, hv, hnew⟩ := isDnsErr_new "label_too_long"
                refine ⟨v, hv, ?_⟩
                simp [hge63']
                exact hnew
              · have hlt63 : ¬ (63 : Int) ≤ count := by omega
                have hlt63_nat : count < 63 := by omega
                by_cases h92 : b.toNat = 92
                · have hb : b = 92 := uint8_eq_of_toNat h92
                  subst hb
                  rcases unescape_backslash_total rest with ⟨ub, next, hlt_next, hok_bs⟩ | ⟨v, hv, herr_bs⟩
                  · have hnext_le : next.length ≤ k := by simp at hle; omega
                    rcases ih next (count + 1) hnext_le (by omega) with
                      ⟨tail, h1, h63, hok_done⟩ | ⟨tail, rem, h1, h63, hrem_lt, hok_more⟩ | ⟨v, hv, herr⟩
                    · left
                      simp only [Int.natCast_add, Int.ofNat_one] at hok_done
                      refine ⟨ub :: tail, by simp; omega, by simp; omega, ?_⟩
                      simp [hlt63, hok_bs, hok_done, prepend_taken_ok]
                    · right; left
                      simp only [Int.natCast_add, Int.ofNat_one] at hok_more
                      refine ⟨ub :: tail, rem, by simp; omega, by simp; omega, by simp; omega, ?_⟩
                      simp [hlt63, hok_bs, hok_more, prepend_taken_ok]
                    · right; right
                      simp only [Int.natCast_add, Int.ofNat_one] at herr
                      refine ⟨v, hv, ?_⟩
                      simp [hlt63, hok_bs, herr, prepend_taken_err _ v hv]
                  · right; right
                    refine ⟨v, hv, ?_⟩
                    rcases hv with ⟨detail, e, _, rfl⟩
                    simp [hlt63, herr_bs]
                · have hne92 : (b.toNat : Int) ≠ 92 := by omega
                  have hrest_le : rest.length ≤ k := by simp at hle; omega
                  rw [guard_ge63_false count hlt63_nat]
                  split
                  · rename_i heq; exact absurd (Term.integer.inj heq) hne92
                  · rcases ih rest (count + 1) hrest_le (by omega) with
                      ⟨tail, h1, h63, hok_done⟩ | ⟨tail, rem, h1, h63, hrem_lt, hok_more⟩ | ⟨v, hv, herr⟩
                    · left
                      simp only [Int.natCast_add, Int.ofNat_one] at hok_done
                      refine ⟨b :: tail, by simp; omega, by simp; omega, ?_⟩
                      simp [hok_done, prepend_taken_ok]
                    · right; left
                      simp only [Int.natCast_add, Int.ofNat_one] at hok_more
                      refine ⟨b :: tail, rem, by simp; omega, by simp; omega, by simp; omega, ?_⟩
                      simp [hok_more, prepend_taken_ok]
                    · right; right
                      simp only [Int.natCast_add, Int.ofNat_one] at herr
                      refine ⟨v, hv, ?_⟩
                      simp [herr, prepend_taken_err _ v hv]

private theorem rev_cons_nonempty (raw : List UInt8) (acc : List (List UInt8)) :
    ∃ (l : List UInt8) (ls : List (List UInt8)),
      acc.reverse ++ [raw] = l :: ls := by
  cases h : acc.reverse with
  | nil => exact ⟨raw, [], rfl⟩
  | cons a rest => exact ⟨a, rest ++ [raw], rfl⟩

private theorem split_labels_total (n : Nat) :
    ∀ (bs : List UInt8) (w : Nat) (acc : List (List UInt8)),
      bs.length ≤ n →
      w = 1 + wireSum acc →
      (∀ x ∈ acc, 1 ≤ x.length ∧ x.length ≤ 63) →
      (∃ (l : List UInt8) (ls : List (List UInt8)),
        (∀ x ∈ l :: ls, 1 ≤ x.length ∧ x.length ≤ 63) ∧
        1 + wireSum (l :: ls) ≤ 255 ∧
        Elixir.Zeroconf.Codec.DnsName.«split_labels/3» (binOf bs) (.integer w) (Term.list (acc.map binOf)) =
          .ok (.tuple #[.atom "ok", Term.list ((l :: ls).map binOf)])) ∨
      (∃ v, isDnsErr v ∧
        Elixir.Zeroconf.Codec.DnsName.«split_labels/3» (binOf bs) (.integer w) (Term.list (acc.map binOf)) =
          .ok v) := by
  induction n with
  | zero =>
    intro bs w acc hle hw hacc
    have hnil : bs = [] := List.eq_nil_of_length_eq_zero (by omega)
    subst hnil
    have htake := take_label_total 0 [] 0 (Nat.le_refl _) (by omega)
    simp only [Int.ofNat_zero] at htake
    rw [Elixir.Zeroconf.Codec.DnsName.«split_labels/3»]
    rcases htake with ⟨raw, h1, h63, hdone⟩ | ⟨raw, rem, _, _, hlt, _⟩ | ⟨v, hv, herr⟩
    · have hsz := byte_size_binOf raw
      by_cases hgt : 255 < w + raw.length + 1
      · right
        have hgt' : (255 : Int) < (w : Int) + (raw.length : Int) + 1 := by omega
        obtain ⟨v, hv, hnew⟩ := isDnsErr_new "name_too_long"
        refine ⟨v, hv, ?_⟩
        simp [hdone, hsz, hgt']
        exact hnew
      · left
        have hng : ¬ (255 : Int) < (w : Int) + (raw.length : Int) + 1 := by omega
        obtain ⟨l, ls, hrev_eq⟩ := rev_cons_nonempty raw acc
        refine ⟨l, ls, ?_, ?_, ?_⟩
        · intro x hx
          rw [← hrev_eq] at hx
          rcases List.mem_append.mp hx with hmem | hraw
          · exact hacc x (List.mem_reverse.mp hmem)
          · rcases List.mem_singleton.mp hraw with rfl; omega
        · rw [← hrev_eq, wireSum_append, wireSum_reverse]
          simp [wireSum]
          omega
        · have hmap : (acc.map binOf).reverse ++ [binOf raw] = (l :: ls).map binOf := by
            rw [← hrev_eq, List.map_append, List.map_reverse]
            rfl
          rw [← hmap]
          simp [hdone, hsz, hng, lists_reverse_cons_eq]
    · simp at hlt
    · right
      refine ⟨v, hv, ?_⟩
      rcases hv with ⟨detail, e, _, rfl⟩
      simp [herr]
  | succ k ih =>
    intro bs w acc hle hw hacc
    have htake := take_label_total bs.length bs 0 (Nat.le_refl _) (by omega)
    simp only [Int.ofNat_zero] at htake
    rw [Elixir.Zeroconf.Codec.DnsName.«split_labels/3»]
    rcases htake with ⟨raw, h1, h63, hdone⟩ | ⟨raw, rem, h1, h63, hlt, hmore⟩ | ⟨v, hv, herr⟩
    · have hsz := byte_size_binOf raw
      by_cases hgt : 255 < w + raw.length + 1
      · right
        have hgt' : (255 : Int) < (w : Int) + (raw.length : Int) + 1 := by omega
        obtain ⟨v, hv, hnew⟩ := isDnsErr_new "name_too_long"
        refine ⟨v, hv, ?_⟩
        simp [hdone, hsz, hgt']
        exact hnew
      · left
        have hng : ¬ (255 : Int) < (w : Int) + (raw.length : Int) + 1 := by omega
        obtain ⟨l, ls, hrev_eq⟩ := rev_cons_nonempty raw acc
        refine ⟨l, ls, ?_, ?_, ?_⟩
        · intro x hx
          rw [← hrev_eq] at hx
          rcases List.mem_append.mp hx with hmem | hraw
          · exact hacc x (List.mem_reverse.mp hmem)
          · rcases List.mem_singleton.mp hraw with rfl; omega
        · rw [← hrev_eq, wireSum_append, wireSum_reverse]
          simp [wireSum]
          omega
        · have hmap : (acc.map binOf).reverse ++ [binOf raw] = (l :: ls).map binOf := by
            rw [← hrev_eq, List.map_append, List.map_reverse]
            rfl
          rw [← hmap]
          simp [hdone, hsz, hng, lists_reverse_cons_eq]
    · have hsz := byte_size_binOf raw
      by_cases hgt : 255 < w + raw.length + 1
      · right
        have hgt' : (255 : Int) < (w : Int) + (raw.length : Int) + 1 := by omega
        obtain ⟨v, hv, hnew⟩ := isDnsErr_new "name_too_long"
        refine ⟨v, hv, ?_⟩
        simp [hmore, hsz, hgt']
        exact hnew
      · have hadd1 : Erlang.erlang.«+/2» (.integer w) (.integer raw.length) =
            .ok (.integer (w + raw.length : Nat)) := by simp
        have hadd2 := plus_one_nat (w + raw.length)
        have hgt_f := gt255_false (w + raw.length + 1) (by omega)
        have hrem_le : rem.length ≤ k := by omega
        have hnext_w : w + raw.length + 1 = 1 + wireSum (raw :: acc) := by
          simp [wireSum]; omega
        have hnext_acc : ∀ x ∈ raw :: acc, 1 ≤ x.length ∧ x.length ≤ 63 := by
          intro x hx
          rcases List.mem_cons.mp hx with rfl | hmem
          · omega
          · exact hacc x hmem
        simp only [hmore, hsz, hadd1, hadd2, hgt_f, Term.false, Bind.bind, Except.bind]
        exact ih rem (w + raw.length + 1) (raw :: acc) hrem_le hnext_w hnext_acc
    · right
      refine ⟨v, hv, ?_⟩
      rcases hv with ⟨detail, e, _, rfl⟩
      simp [herr]

theorem dns_name_split_total (bin : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«dns_name_split_total:requires/1» bin = .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«dns_name_split_total:ensures/1» bin = .ok Term.true := by
  obtain ⟨bs, rfl⟩ := is_binary_eq_binOf
    (by simpa [Elixir.Zeroconf.CodecLawsTest.«dns_name_split_total:requires/1»] using requires)
  cases bs with
  | nil =>
    simp [Elixir.Zeroconf.CodecLawsTest.«dns_name_split_total:ensures/1»,
      Elixir.Zeroconf.Codec.DnsName.«split/1»,
      Elixir.Zeroconf.Error.«new/2», Term.getMapKeys]
  | cons b rest =>
    by_cases hdot : b = 46 ∧ rest = []
    · rcases hdot with ⟨rfl, rfl⟩
      simp [Elixir.Zeroconf.CodecLawsTest.«dns_name_split_total:ensures/1»,
        Elixir.Zeroconf.Codec.DnsName.«split/1»,
        Elixir.Zeroconf.Error.«new/2», Term.getMapKeys]
    · have hne0 : b :: rest ≠ [] := List.cons_ne_nil _ _
      have hne46 : b :: rest ≠ [46] := by
        intro heq
        exact hdot ⟨(List.cons.inj heq).1, (List.cons.inj heq).2⟩
      have hsp_eq := split_of_valid_bytes (b :: rest) hne0 hne46
      have htot := split_labels_total (b :: rest).length (b :: rest) 1 []
        (Nat.le_refl _) rfl (fun _ hx => by cases hx)
      simp only [Int.ofNat_one, List.map_nil, Term.list] at htot
      rcases htot with ⟨l, ls, hvalid, hwire_le, hok⟩ | ⟨v, hv, herr⟩
      · have hvl := valid_label_list_of_all l ls hvalid
        have hwl := wire_length_acc_eq (l :: ls) 1
        simp only [Int.ofNat_one, List.map_cons] at hvl hwl
        have hwire_le' : (1 + wireSum (l :: ls) : Int) ≤ 255 := by omega
        have hwire_ok :
            Elixir.Zeroconf.Codec.DnsName.«wire_length/1» (Term.list (binOf l :: ls.map binOf)) =
              .ok (.integer (1 + wireSum (l :: ls) : Nat)) := by
          simp [Elixir.Zeroconf.Codec.DnsName.«wire_length/1», hwl]
        simp [Elixir.Zeroconf.CodecLawsTest.«dns_name_split_total:ensures/1»,
          hsp_eq, hok, hvl, hwire_ok, hwire_le']
      · rcases hv with ⟨detail, e, hnew, rfl⟩
        simp [Elixir.Zeroconf.Error.«new/2»] at hnew
        subst hnew
        simp [Elixir.Zeroconf.CodecLawsTest.«dns_name_split_total:ensures/1»,
          hsp_eq, herr, Term.getMapKeys]

end DnsNameProofs
