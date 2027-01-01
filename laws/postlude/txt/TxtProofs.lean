module

public import Lynx
public import Elixir.Zeroconf.Error
public import Elixir.Zeroconf.Codec.Txt
public import Elixir.Zeroconf.CodecLawsTest

@[expose] public section

namespace TxtProofs

open Lynx

private abbrev binOf (bs : List UInt8) : Term :=
  .bitstring ⟨bs.toArray⟩ 0 (Term.Bitstring.valid_aligned _)

private theorem is_binary_eq_binOf {t : Term}
    (h : Erlang.erlang.«is_binary/1» t = .ok Term.true) :
    ∃ bs : List UInt8, t = binOf bs := by
  cases t with
  | bitstring bytes trailing valid =>
    rcases trailing with ⟨tr, htr⟩
    cases tr with
    | zero => rcases bytes with ⟨⟨bs⟩⟩; exact ⟨bs, rfl⟩
    | succ _ => simp [Erlang.erlang.«is_binary/1»] at h
  | _ => simp [Erlang.erlang.«is_binary/1»] at h

private theorem byte_size_binOf (bs : List UInt8) :
    Erlang.erlang.«byte_size/1» (binOf bs) = .ok (.integer bs.length) := by
  simp [Erlang.erlang.«byte_size/1», ByteArray.size]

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

private theorem uint8_eq_of_toNat {a b : UInt8} (h : a.toNat = b.toNat) : a = b := by
  have ha : UInt8.ofNat a.toNat = a := UInt8.ofNat_toNat
  have hb : UInt8.ofNat b.toNat = b := UInt8.ofNat_toNat
  rw [← ha, ← hb, h]

private theorem matchTail_aligned (bytes : ByteArray) :
    Term.Bitstring.matchTail (.bitstring bytes 0 (Term.Bitstring.valid_aligned _))
      (.atom "all") 8 = Bool.true := by
  simp only [Term.Bitstring.matchTail, Term.Bitstring.bitSize]
  by_cases h : bytes.size = 0 <;> simp [h]

private theorem matchBinary_append (pre suf : List UInt8) :
    Term.Bitstring.matchBinary (binOf (pre ++ suf)) (.integer pre.length) 8 =
      some (binOf pre, binOf suf) := by
  have hle : pre.length * 8 ≤ Term.Bitstring.bitSize ⟨(pre ++ suf).toArray⟩ 0 := by
    simp only [Term.Bitstring.bitSize]
    by_cases h0 : (ByteArray.mk (pre ++ suf).toArray).size = 0
    · have : pre.length + suf.length = 0 := by simpa [ByteArray.size] using h0
      simp [h0]; omega
    · simp only [h0, ↓reduceIte]
      have hsz : (ByteArray.mk (pre ++ suf).toArray).size = pre.length + suf.length := by
        simp [ByteArray.size]
      omega
  have hdiv : pre.length * 8 / 8 = pre.length := by omega
  simp only [Term.Bitstring.matchBinary, Int.natCast_nonneg, true_and, Int.toNat_natCast,
    Nat.reduceLeDiff, hle, ↓reduceIte, hdiv]
  simp

private theorem valid_key_bytes_cons {b : UInt8} {bs : List UInt8}
    (h : Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf (b :: bs)) = .ok Term.true) :
    32 ≤ b.toNat ∧ b.toNat ≤ 126 ∧ b.toNat ≠ 61 ∧
      Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf bs) = .ok Term.true := by
  unfold Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» at h
  have hme := Term.Bitstring.matchEnd_byte b bs (Term.Bitstring.valid_aligned _)
  have hmi := Term.Bitstring.matchInteger_byte b bs (Term.Bitstring.valid_aligned _)
  have hmt := matchTail_aligned ⟨bs.toArray⟩
  simp only [hme, hmi, Term.Bitstring.extract, hmt] at h
  by_cases h1 : (32 : Int) ≤ b.toNat
  · by_cases h2 : (b.toNat : Int) ≤ 126
    · by_cases h3 : (b.toNat : Int) = 61
      · simp [h3] at h
      · simp [h1, h2, h3] at h
        exact ⟨by omega, by omega, by omega, h⟩
    · simp [h1, h2] at h
  · simp [h1] at h

private theorem valid_key_bytes_append_eq (ps ss : List UInt8) :
    Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf (ps ++ (61 : UInt8) :: ss)) =
      .ok Term.false := by
  induction ps with
  | nil =>
    unfold Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1»
    have hme := Term.Bitstring.matchEnd_byte (61 : UInt8) ss (Term.Bitstring.valid_aligned _)
    have hmi := Term.Bitstring.matchInteger_byte (61 : UInt8) ss (Term.Bitstring.valid_aligned _)
    have hmt := matchTail_aligned ⟨ss.toArray⟩
    simp [hme, hmi, Term.Bitstring.extract, hmt, Term.false]
  | cons b rest ih =>
    unfold Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1»
    have hme := Term.Bitstring.matchEnd_byte b (rest ++ (61 : UInt8) :: ss) (Term.Bitstring.valid_aligned _)
    have hmi := Term.Bitstring.matchInteger_byte b (rest ++ (61 : UInt8) :: ss) (Term.Bitstring.valid_aligned _)
    have hmt := matchTail_aligned ⟨(rest ++ (61 : UInt8) :: ss).toArray⟩
    simp only [List.cons_append, hme, hmi, Term.Bitstring.extract, hmt]
    by_cases h1 : (32 : Int) ≤ b.toNat
    · by_cases h2 : (b.toNat : Int) ≤ 126
      · by_cases h3 : (b.toNat : Int) = 61
        · simp [h3, Term.false]
        · simp [h1, h2, h3]
          exact ih
      · simp [h1, h2, Term.false]
    · simp [h1, Term.false]

private theorem find_eq_cons_ne (b : UInt8) (rest : List UInt8) (idx : Nat) (hne : b.toNat ≠ 61) :
    Elixir.Zeroconf.Codec.Txt.«find_eq/2» (binOf (b :: rest)) (.integer idx) =
      Elixir.Zeroconf.Codec.Txt.«find_eq/2» (binOf rest) (.integer (idx + 1 : Nat)) := by
  conv => lhs; unfold Elixir.Zeroconf.Codec.Txt.«find_eq/2»
  have hme := Term.Bitstring.matchEnd_byte b rest (Term.Bitstring.valid_aligned _)
  have hmi := Term.Bitstring.matchInteger_byte b rest (Term.Bitstring.valid_aligned _)
  have hmt := matchTail_aligned ⟨rest.toArray⟩
  simp only [hme, hmi, Term.Bitstring.extract, hmt, pure, Except.pure]
  have hne' : (b.toNat : Int) ≠ 61 := by omega
  have hbranch : (match Term.integer (b.toNat : Int) with
      | Term.integer 61 => Except.ok (Term.tuple #[Term.atom "found", Term.integer idx])
      | _ => do
        let _2 ← Erlang.erlang.«+/2» (Term.integer idx) (Term.integer 1)
        Elixir.Zeroconf.Codec.Txt.«find_eq/2» (binOf rest) _2) =
      Elixir.Zeroconf.Codec.Txt.«find_eq/2» (binOf rest) (.integer (idx + 1 : Nat)) := by
    split
    · rename_i heq; exact absurd (Term.integer.inj heq) hne'
    · simp only [Erlang.erlang.«+/2», Bind.bind, Except.bind]
      rw [show ((idx : Int) + 1) = ((idx + 1 : Nat) : Int) by omega]
  exact hbranch

private theorem find_eq_no_eq (bs : List UInt8) (idx : Nat)
    (hvalid : Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf bs) = .ok Term.true) :
    Elixir.Zeroconf.Codec.Txt.«find_eq/2» (binOf bs) (.integer idx) = .ok (.atom "not_found") := by
  induction bs generalizing idx with
  | nil =>
    unfold Elixir.Zeroconf.Codec.Txt.«find_eq/2»
    simp [Term.Bitstring.matchEnd_byte_nil]
  | cons b rest ih =>
    obtain ⟨_, _, hne61, hrest⟩ := valid_key_bytes_cons hvalid
    rw [find_eq_cons_ne b rest idx hne61]
    exact ih (idx + 1) hrest

private theorem find_eq_append_eq (ks vs : List UInt8) (idx : Nat)
    (hvalid : Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf ks) = .ok Term.true) :
    Elixir.Zeroconf.Codec.Txt.«find_eq/2» (binOf (ks ++ (61 : UInt8) :: vs)) (.integer idx) =
      .ok (.tuple #[.atom "found", .integer (idx + ks.length : Nat)]) := by
  induction ks generalizing idx with
  | nil =>
    unfold Elixir.Zeroconf.Codec.Txt.«find_eq/2»
    have hme := Term.Bitstring.matchEnd_byte (61 : UInt8) vs (Term.Bitstring.valid_aligned _)
    have hmi := Term.Bitstring.matchInteger_byte (61 : UInt8) vs (Term.Bitstring.valid_aligned _)
    have hmt := matchTail_aligned ⟨vs.toArray⟩
    simp [hme, hmi, Term.Bitstring.extract, hmt]
  | cons b rest ih =>
    obtain ⟨_, _, hne61, hrest⟩ := valid_key_bytes_cons hvalid
    rw [List.cons_append, find_eq_cons_ne b (rest ++ (61 : UInt8) :: vs) idx hne61,
      ih (idx + 1) hrest]
    have hlen : (idx + 1 + rest.length : Nat) = (idx + (b :: rest).length : Nat) := by
      simp only [List.length_cons]; omega
    rw [hlen]

private theorem valid_key_bytes_bool (bs : List UInt8) :
    Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf bs) = .ok Term.true ∨
      Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf bs) = .ok Term.false := by
  induction bs with
  | nil =>
    left
    unfold Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1»
    simp [Term.Bitstring.matchEnd_byte_nil, Term.true]
  | cons b rest ih =>
    conv => lhs; unfold Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1»
    conv => rhs; unfold Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1»
    have hme := Term.Bitstring.matchEnd_byte b rest (Term.Bitstring.valid_aligned _)
    have hmi := Term.Bitstring.matchInteger_byte b rest (Term.Bitstring.valid_aligned _)
    have hmt := matchTail_aligned ⟨rest.toArray⟩
    simp only [hme, hmi, Term.Bitstring.extract, hmt]
    by_cases h1 : (32 : Int) ≤ b.toNat
    · by_cases h2 : (b.toNat : Int) ≤ 126
      · by_cases h3 : (b.toNat : Int) = 61
        · right; simp [h3, Term.false]
        · simpa [h1, h2, h3] using ih
      · right; simp [h1, h2, Term.false]
    · right; simp [h1, Term.false]

private theorem parse_entry_cons_ne (b : UInt8) (rest : List UInt8) (hne : b.toNat ≠ 61) :
    Elixir.Zeroconf.Codec.Txt.«parse_entry/1» (binOf (b :: rest)) =
      (do
        let g ← Elixir.Zeroconf.Codec.Txt.«find_eq/2» (binOf (b :: rest)) (.integer 0)
        match g with
        | .atom "not_found" => do
          let v ← Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf (b :: rest))
          Except.guard
            (.ok (Term.isMember v [.atom "false", .atom "nil"]))
            (fun _ => pure (.atom "ignore"))
            (fun _ => pure (.tuple #[.atom "ok", binOf (b :: rest)]))
        | .tuple ⟨[.atom "found", idx]⟩ =>
          Term.Bitstring.extract (Term.Bitstring.matchBinary (binOf (b :: rest)) idx 8)
            (fun k bits => Term.Bitstring.extract
              (Term.Bitstring.matchInteger bits (.integer 8) 1 false false)
              (fun ext bits2 => match ext with
                | .integer 61 => match Term.Bitstring.matchTail bits2 (.atom "all") 8 with
                  | true => do
                    let v ← Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» k
                    Except.guard
                      (.ok (Term.isMember v [.atom "false", .atom "nil"]))
                      (fun _ => pure (.atom "ignore"))
                      (fun _ => pure (.tuple #[.atom "ok", .tuple #[k, bits2]]))
                  | _ => .error (.error (.tuple #[.atom "badmatch", binOf (b :: rest)]))
                | _ => .error (.error (.tuple #[.atom "badmatch", binOf (b :: rest)])))
              (fun _ => .error (.error (.tuple #[.atom "badmatch", binOf (b :: rest)]))))
            (fun _ => .error (.error (.tuple #[.atom "badmatch", binOf (b :: rest)])))
        | other => .error (.error (.tuple #[.atom "case_clause", other]))) := by
  unfold Elixir.Zeroconf.Codec.Txt.«parse_entry/1»
  have hmi := Term.Bitstring.matchInteger_byte b rest (Term.Bitstring.valid_aligned _)
  simp only [hmi, Term.Bitstring.extract]
  have hne' : (b.toNat : Int) ≠ 61 := by omega
  split
  · rename_i heq; exact absurd (Term.integer.inj heq) hne'
  · rfl

private theorem parse_entry_flag (bs : List UInt8) (hne : bs ≠ [])
    (hvalid : Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf bs) = .ok Term.true) :
    Elixir.Zeroconf.Codec.Txt.«parse_entry/1» (binOf bs) = .ok (.tuple #[.atom "ok", binOf bs]) := by
  cases bs with
  | nil => exact absurd rfl hne
  | cons b rest =>
    obtain ⟨_, _, hne61, _⟩ := valid_key_bytes_cons hvalid
    have hfind := find_eq_no_eq (b :: rest) 0 hvalid
    simp only [Int.ofNat_zero] at hfind
    rw [parse_entry_cons_ne b rest hne61, hfind]
    simp [hvalid, Term.true, Term.isMember]

private theorem parse_entry_kv (ks vs : List UInt8) (hne : ks ≠ [])
    (hvalid : Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf ks) = .ok Term.true) :
    Elixir.Zeroconf.Codec.Txt.«parse_entry/1» (binOf (ks ++ (61 : UInt8) :: vs)) =
      .ok (.tuple #[.atom "ok", .tuple #[binOf ks, binOf vs]]) := by
  cases ks with
  | nil => exact absurd rfl hne
  | cons b rest =>
    obtain ⟨_, _, hne61, _⟩ := valid_key_bytes_cons hvalid
    have hfind := find_eq_append_eq (b :: rest) vs 0 hvalid
    simp only [Nat.zero_add, Int.ofNat_zero] at hfind
    have hmb := matchBinary_append (b :: rest) ((61 : UInt8) :: vs)
    have hmi61 := Term.Bitstring.matchInteger_byte (61 : UInt8) vs (Term.Bitstring.valid_aligned _)
    have hmt := matchTail_aligned ⟨vs.toArray⟩
    rw [List.cons_append, parse_entry_cons_ne b (rest ++ (61 : UInt8) :: vs) hne61]
    rw [show b :: (rest ++ (61 : UInt8) :: vs) = (b :: rest) ++ (61 : UInt8) :: vs from rfl]
    rw [hfind]
    simp only [Bind.bind, Except.bind, hmb, hmi61, hmt, Term.Bitstring.extract]
    simp [hvalid, Term.true, Term.isMember]

private theorem encode_entry_of_valid (e : Term)
    (h : Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1» e = .ok Term.true) :
    ∃ raw : List UInt8,
      1 ≤ raw.length ∧ raw.length ≤ 255 ∧
      Elixir.Zeroconf.Codec.Txt.«encode_entry/1» e = .ok (.tuple #[.atom "ok", binOf raw]) ∧
      Elixir.Zeroconf.Codec.Txt.«parse_entry/1» (binOf raw) = .ok (.tuple #[.atom "ok", e]) := by
  cases e with
  | bitstring bytes trailing valid =>
    have ht0 : trailing = 0 := by
      rcases trailing with ⟨t, ht⟩
      cases t with
      | zero => rfl
      | succ _ => simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1»] at h
    subst ht0
    rcases bytes with ⟨⟨bs⟩⟩
    have hsz := byte_size_binOf bs
    simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1»,
      Elixir.Zeroconf.Codec.Txt.«valid_key?/1», hsz] at h
    rcases h with ⟨hge1, hle255, hk_cond⟩
    have hne : bs ≠ [] := by intro h0; subst h0; simp at hge1
    have hgt0 : 0 < bs.length := by omega
    have hvalid : Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf bs) = .ok Term.true := by
      simpa [hgt0] using hk_cond
    have hsz_ne0 : bs.length ≠ 0 := by omega
    have hnot_gt : ¬ (255 : Int) < bs.length := by omega
    have henc : Elixir.Zeroconf.Codec.Txt.«encode_entry/1» (binOf bs) =
        .ok (.tuple #[.atom "ok", binOf bs]) := by
      simp [Elixir.Zeroconf.Codec.Txt.«encode_entry/1», hsz, hsz_ne0, hnot_gt, hvalid]
      rfl
    refine ⟨bs, by omega, by omega, henc, parse_entry_flag bs hne hvalid⟩
  | tuple elems =>
    rcases elems with ⟨el⟩
    match el with
    | [k, v] =>
      have hkb : Erlang.erlang.«is_binary/1» k = .ok Term.true := by
        cases k with
        | bitstring _ trailing _ =>
          rcases trailing with ⟨tr, _⟩
          cases tr with
          | zero => rfl
          | succ _ => simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1»] at h
        | _ => simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1»] at h
      obtain ⟨ks, rfl⟩ := is_binary_eq_binOf hkb
      have hvb : Erlang.erlang.«is_binary/1» v = .ok Term.true := by
        cases v with
        | bitstring _ trailing _ =>
          rcases trailing with ⟨tr, _⟩
          cases tr with
          | zero => rfl
          | succ _ => simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1»] at h
        | _ => simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1»] at h
      obtain ⟨vs, rfl⟩ := is_binary_eq_binOf hvb
      have hksz := byte_size_binOf ks
      have hvsz := byte_size_binOf vs
      simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1»,
        Elixir.Zeroconf.Codec.Txt.«valid_key?/1», hksz, hvsz] at h
      rcases h with ⟨hvk, htot⟩
      by_cases hk0 : 0 < ks.length
      · have hvalid : Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf ks) = .ok Term.true := by
          simpa [hk0] using hvk
        have hkne : ks ≠ [] := by intro h0; subst h0; simp at hk0
        have hk_ne0 : ks.length ≠ 0 := by omega
        have hnot_gt : ¬ (255 : Int) < (ks.length : Int) + 1 + (vs.length : Int) := by omega
        have h61 : Term.Bitstring.integerSegment (.integer 61) (.integer 8) 1 Bool.false =
            .ok (.bitstring ⟨#[(61 : UInt8)]⟩ 0 (Term.Bitstring.valid_aligned _)) :=
          Term.Bitstring.integerSegment_byte (61 : UInt8)
        have hraw_len1 : 1 ≤ (ks ++ (61 : UInt8) :: vs).length := by simp; omega
        have hraw_len2 : (ks ++ (61 : UInt8) :: vs).length ≤ 255 := by simp; omega
        have henc : Elixir.Zeroconf.Codec.Txt.«encode_entry/1» (.tuple #[binOf ks, binOf vs]) =
            .ok (.tuple #[.atom "ok", binOf (ks ++ (61 : UInt8) :: vs)]) := by
          simp [Elixir.Zeroconf.Codec.Txt.«encode_entry/1», hksz, hvsz, hk_ne0, hvalid, hnot_gt,
            Term.Bitstring.binarySegment_aligned, h61, Except.bind,
            Term.Bitstring.append_bytes]
        refine ⟨ks ++ (61 : UInt8) :: vs, hraw_len1, hraw_len2, henc,
          parse_entry_kv ks vs hkne hvalid⟩
      · simp [hk0] at hvk
    | [] | [_] | _ :: _ :: _ :: _ =>
      simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1»] at h
  | integer _ | float _ | atom _ | reference _ | function _ _ _ _ _ | pid _ | map _ | nil | cons _ _ =>
    simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1»] at h

private theorem valid_txt_list_to_list (t : Term)
    (h : Elixir.Zeroconf.CodecLawsTest.«valid_txt_list?/1» t = .ok Term.true) :
    ∃ es : List Term, t = Term.list es ∧
      ∀ e ∈ es, Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1» e = .ok Term.true := by
  cases t with
  | nil =>
    refine ⟨[], rfl, ?_⟩
    intro e he; cases he
  | cons hd tl =>
    simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_list?/1»] at h
    rcases h with ⟨hhd, htl⟩
    obtain ⟨es, rfl, hes⟩ := valid_txt_list_to_list tl htl
    refine ⟨hd :: es, rfl, ?_⟩
    intro e he
    rcases List.mem_cons.mp he with rfl | hmem
    · exact hhd
    · exact hes e hmem
  | _ =>
    simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_list?/1»] at h

private theorem decode_wire_nil (acc : List Term) :
    Elixir.Zeroconf.Codec.Txt.«decode_wire/2» (binOf []) (Term.list acc) =
      .ok (.tuple #[.atom "ok", Term.list acc.reverse]) := by
  rw [Elixir.Zeroconf.Codec.Txt.«decode_wire/2»]
  simp [Term.Bitstring.matchEnd_byte_nil, lists_reverse_eq]

private theorem decode_wire_zero (rest : List UInt8) (acc : Term) :
    Elixir.Zeroconf.Codec.Txt.«decode_wire/2» (binOf ((0 : UInt8) :: rest)) acc =
      Elixir.Zeroconf.Codec.Txt.«decode_wire/2» (binOf rest) acc := by
  rw [Elixir.Zeroconf.Codec.Txt.«decode_wire/2»]
  have hme := Term.Bitstring.matchEnd_byte (0 : UInt8) rest (Term.Bitstring.valid_aligned _)
  have hmi := Term.Bitstring.matchInteger_byte (0 : UInt8) rest (Term.Bitstring.valid_aligned _)
  have hmt := matchTail_aligned ⟨rest.toArray⟩
  simp [hme, hmi, Term.Bitstring.extract, hmt]

private theorem decode_wire_pos (len_b : UInt8) (rest : List UInt8) (acc : Term)
    (hne0 : len_b.toNat ≠ 0) :
    Elixir.Zeroconf.Codec.Txt.«decode_wire/2» (binOf (len_b :: rest)) acc =
      (do
        let sz ← Erlang.erlang.«byte_size/1» (binOf rest)
        let lt ← Erlang.erlang.«</2» sz (.integer len_b.toNat)
        match lt with
        | .atom "false" =>
          Term.Bitstring.extract (Term.Bitstring.matchBinary (binOf rest) (.integer len_b.toNat) 8)
            (fun raw tail =>
              match Term.Bitstring.matchTail tail (.atom "all") 8 with
              | true => do
                let p ← Elixir.Zeroconf.Codec.Txt.«parse_entry/1» raw
                match p with
                | .atom "ignore" => Elixir.Zeroconf.Codec.Txt.«decode_wire/2» tail acc
                | .tuple ⟨[.atom "ok", entry]⟩ =>
                  Elixir.Zeroconf.Codec.Txt.«decode_wire/2» tail (.cons entry acc)
                | other => .error (.error (.tuple #[.atom "case_clause", other]))
              | _ => .error (.error (.tuple #[.atom "badmatch", binOf rest])))
            (fun _ => .error (.error (.tuple #[.atom "badmatch", binOf rest])))
        | .atom "true" => do
          let err ← Elixir.Zeroconf.Error.«new/2» (.atom "invalid_txt") (.atom "truncated")
          pure (.tuple #[.atom "error", err])
        | other => .error (.error (.tuple #[.atom "case_clause", other]))) := by
  rw [Elixir.Zeroconf.Codec.Txt.«decode_wire/2»]
  have hme := Term.Bitstring.matchEnd_byte len_b rest (Term.Bitstring.valid_aligned _)
  have hmi := Term.Bitstring.matchInteger_byte len_b rest (Term.Bitstring.valid_aligned _)
  have hmt := matchTail_aligned ⟨rest.toArray⟩
  simp only [hme, hmi, Term.Bitstring.extract, hmt]
  have hne0' : (len_b.toNat : Int) ≠ 0 := by omega
  split
  · rename_i heq; exact absurd (Term.integer.inj heq) hne0'
  · rfl

private theorem encode_wire_decode_wire (es : List Term)
    (hvalid : ∀ e ∈ es, Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1» e = .ok Term.true) :
    ∃ wire : List UInt8,
      Elixir.Zeroconf.Codec.Txt.«encode_wire/1» (Term.list es) = .ok (.tuple #[.atom "ok", binOf wire]) ∧
      ∀ acc : List Term,
        Elixir.Zeroconf.Codec.Txt.«decode_wire/2» (binOf wire) (Term.list acc) =
          .ok (.tuple #[.atom "ok", Term.list (acc.reverse ++ es)]) := by
  induction es with
  | nil =>
    refine ⟨[], by simp [Elixir.Zeroconf.Codec.Txt.«encode_wire/1»], ?_⟩
    intro acc
    simpa using decode_wire_nil acc
  | cons hd tl ih =>
    obtain ⟨raw, hlen1, hlen255, henc_hd, hparse_hd⟩ :=
      encode_entry_of_valid hd (hvalid hd (List.mem_cons_self ..))
    obtain ⟨tail_wire, henc_tl, hdec_tl⟩ :=
      ih (fun e he => hvalid e (List.mem_cons_of_mem hd he))
    let len_b : UInt8 := UInt8.ofNat raw.length
    have hlen_b : len_b.toNat = raw.length := Nat.mod_eq_of_lt (by omega)
    have hseg : Term.Bitstring.integerSegment (.integer raw.length) (.integer 8) 1 Bool.false =
        .ok (.bitstring ⟨#[len_b]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
      rw [← hlen_b]; exact Term.Bitstring.integerSegment_byte len_b
    refine ⟨len_b :: (raw ++ tail_wire), ?_, ?_⟩
    · unfold Elixir.Zeroconf.Codec.Txt.«encode_wire/1»
      have hsz := byte_size_binOf raw
      simp [henc_hd, henc_tl, hsz, hseg, Term.Bitstring.binarySegment_aligned,
        Except.bind, Term.Bitstring.append_bytes]
    · intro acc
      rw [decode_wire_pos len_b (raw ++ tail_wire) (Term.list acc) (by omega)]
      have hsz := byte_size_binOf (raw ++ tail_wire)
      have hlt_false :
          Erlang.erlang.«</2» (.integer (raw ++ tail_wire).length) (.integer len_b.toNat) =
            .ok Term.false := by
        simp [Term.false]
        omega
      have hmb := matchBinary_append raw tail_wire
      have hmt_tail := matchTail_aligned ⟨tail_wire.toArray⟩
      simp only [hsz, hlt_false, Bind.bind, Except.bind]
      simp only [Term.false, hlen_b, hmb, Term.Bitstring.extract, hmt_tail, hparse_hd]
      have hstep := hdec_tl (hd :: acc)
      simpa [List.reverse_cons, List.append_assoc] using hstep

theorem txt_encode_decode_roundtrip (entries : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«txt_encode_decode_roundtrip:requires/1» entries = .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«txt_encode_decode_roundtrip:ensures/1» entries = .ok Term.true := by
  obtain ⟨es, rfl, hvalid⟩ := valid_txt_list_to_list entries requires
  cases es with
  | nil =>
    have hdec0 : Elixir.Zeroconf.Codec.Txt.«decode/1» (binOf [(0 : UInt8)]) =
        .ok (.tuple #[.atom "ok", .nil]) := by
      simp only [Elixir.Zeroconf.Codec.Txt.«decode/1»]
      rw [decode_wire_zero [] .nil]
      exact decode_wire_nil []
    simp [Elixir.Zeroconf.CodecLawsTest.«txt_encode_decode_roundtrip:ensures/1»,
      Elixir.Zeroconf.Codec.Txt.«encode/1», hdec0]
  | cons hd tl =>
    obtain ⟨wire, henc, hdec⟩ := encode_wire_decode_wire (hd :: tl) hvalid
    have hdec0 := hdec []
    simp only [List.reverse_nil, List.nil_append] at hdec0
    simp [Elixir.Zeroconf.CodecLawsTest.«txt_encode_decode_roundtrip:ensures/1»,
      Elixir.Zeroconf.Codec.Txt.«encode/1», Elixir.Zeroconf.Codec.Txt.«decode/1»,
      henc, hdec0]

private theorem encode_entries_decode_raw (es : List Term)
    (hvalid : ∀ e ∈ es, Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1» e = .ok Term.true) :
    ∃ raws : List Term,
      Elixir.Zeroconf.Codec.Txt.«encode_entries/1» (Term.list es) = .ok (.tuple #[.atom "ok", Term.list raws]) ∧
      ∀ acc : List Term,
        Elixir.Zeroconf.Codec.Txt.«decode_raw_entries/2» (Term.list raws) (Term.list acc) =
          .ok (.tuple #[.atom "ok", Term.list (acc.reverse ++ es)]) := by
  induction es with
  | nil =>
    refine ⟨[], by simp [Elixir.Zeroconf.Codec.Txt.«encode_entries/1»], ?_⟩
    intro acc
    simp [Elixir.Zeroconf.Codec.Txt.«decode_raw_entries/2», lists_reverse_eq]
  | cons hd tl ih =>
    obtain ⟨raw, hlen1, hlen255, henc_hd, hparse_hd⟩ :=
      encode_entry_of_valid hd (hvalid hd (List.mem_cons_self ..))
    obtain ⟨raws_tl, henc_tl, hdec_tl⟩ :=
      ih (fun e he => hvalid e (List.mem_cons_of_mem hd he))
    have hne : raw ≠ [] := by intro h0; subst h0; simp at hlen1
    have hdec_entry : Elixir.Zeroconf.Codec.Txt.«decode_entry/1» (binOf raw) =
        .ok (.tuple #[.atom "ok", hd]) := by
      cases raw with
      | nil => exact absurd rfl hne
      | cons b rest =>
        have hsz := byte_size_binOf (b :: rest)
        have hnot_gt : ¬ (255 : Int) < ↑rest.length + 1 := by simp at hlen255; omega
        simp [Elixir.Zeroconf.Codec.Txt.«decode_entry/1», hsz, hnot_gt, hparse_hd]
    refine ⟨binOf raw :: raws_tl, ?_, ?_⟩
    · simp [Elixir.Zeroconf.Codec.Txt.«encode_entries/1», henc_hd, henc_tl]
    · intro acc
      simp only [Elixir.Zeroconf.Codec.Txt.«decode_raw_entries/2», hdec_entry,
        Bind.bind, Except.bind]
      have hstep := hdec_tl (hd :: acc)
      simpa [List.reverse_cons, List.append_assoc] using hstep

theorem txt_encode_entries_decode_entries_roundtrip (entries : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«txt_encode_entries_decode_entries_roundtrip:requires/1» entries =
        .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«txt_encode_entries_decode_entries_roundtrip:ensures/1» entries =
      .ok Term.true := by
  obtain ⟨es, rfl, hvalid⟩ := valid_txt_list_to_list entries requires
  obtain ⟨raws, henc, hdec⟩ := encode_entries_decode_raw es hvalid
  have hdec0 := hdec []
  simp only [List.reverse_nil, List.nil_append] at hdec0
  have his_list : Erlang.erlang.«is_list/1» (Term.list raws) = .ok Term.true := by
    cases raws <;> rfl
  simp [Elixir.Zeroconf.CodecLawsTest.«txt_encode_entries_decode_entries_roundtrip:ensures/1»,
    Elixir.Zeroconf.Codec.Txt.«decode_entries/1», henc, his_list, hdec0]

private theorem find_eq_total (bs : List UInt8) (idx : Nat) :
    Elixir.Zeroconf.Codec.Txt.«find_eq/2» (binOf bs) (.integer idx) = .ok (.atom "not_found") ∨
    ∃ pre suf : List UInt8, bs = pre ++ (61 : UInt8) :: suf ∧
      Elixir.Zeroconf.Codec.Txt.«find_eq/2» (binOf bs) (.integer idx) =
        .ok (.tuple #[.atom "found", .integer (idx + pre.length : Nat)]) := by
  induction bs generalizing idx with
  | nil =>
    left
    unfold Elixir.Zeroconf.Codec.Txt.«find_eq/2»
    simp [Term.Bitstring.matchEnd_byte_nil]
  | cons b rest ih =>
    by_cases h61 : b.toNat = 61
    · have hb : b = (61 : UInt8) := uint8_eq_of_toNat h61
      subst hb
      right
      refine ⟨[], rest, rfl, ?_⟩
      unfold Elixir.Zeroconf.Codec.Txt.«find_eq/2»
      have hme := Term.Bitstring.matchEnd_byte (61 : UInt8) rest (Term.Bitstring.valid_aligned _)
      have hmi := Term.Bitstring.matchInteger_byte (61 : UInt8) rest (Term.Bitstring.valid_aligned _)
      have hmt := matchTail_aligned ⟨rest.toArray⟩
      simp [hme, hmi, Term.Bitstring.extract, hmt]
    · rw [find_eq_cons_ne b rest idx h61]
      rcases ih (idx + 1) with hnf | ⟨pre, suf, hrest_eq, hfound⟩
      · exact Or.inl hnf
      · right
        refine ⟨b :: pre, suf, by rw [hrest_eq]; rfl, ?_⟩
        rw [hfound]
        have hlen : (idx + 1 + pre.length : Nat) = (idx + (b :: pre).length : Nat) := by
          simp only [List.length_cons]; omega
        rw [hlen]

private theorem valid_txt_list_of_all (es : List Term)
    (h : ∀ e ∈ es, Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1» e = .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«valid_txt_list?/1» (Term.list es) = .ok Term.true := by
  induction es with
  | nil => rfl
  | cons hd tl ih =>
    have hhd := h hd (List.mem_cons_self ..)
    have htl := ih (fun e he => h e (List.mem_cons_of_mem hd he))
    simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_list?/1», hhd, htl]

private theorem parse_entry_total (bs : List UInt8) (h1 : 1 ≤ bs.length) (h255 : bs.length ≤ 255) :
    Elixir.Zeroconf.Codec.Txt.«parse_entry/1» (binOf bs) = .ok (.atom "ignore") ∨
    ∃ entry : Term,
      Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1» entry = .ok Term.true ∧
      Elixir.Zeroconf.Codec.Txt.«parse_entry/1» (binOf bs) = .ok (.tuple #[.atom "ok", entry]) := by
  cases bs with
  | nil => simp at h1
  | cons b rest =>
    by_cases h61 : b.toNat = 61
    · have hb : b = (61 : UInt8) := uint8_eq_of_toNat h61
      subst hb
      left
      unfold Elixir.Zeroconf.Codec.Txt.«parse_entry/1»
      have hmi := Term.Bitstring.matchInteger_byte (61 : UInt8) rest (Term.Bitstring.valid_aligned _)
      have hmt := matchTail_aligned ⟨rest.toArray⟩
      simp [hmi, Term.Bitstring.extract, hmt]
    · rw [parse_entry_cons_ne b rest h61]
      rcases find_eq_total (b :: rest) 0 with hnf | ⟨pre, suf, hsplit, hfound⟩
      · simp only [Int.ofNat_zero] at hnf
        rw [hnf]
        rcases valid_key_bytes_bool (b :: rest) with hok | hbad
        · right
          refine ⟨binOf (b :: rest), ?_, ?_⟩
          · have hsz := byte_size_binOf (b :: rest)
            simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1»,
              Elixir.Zeroconf.Codec.Txt.«valid_key?/1», hsz, hok]
            simp at h255
            omega
          · simp [hok, Term.true, Term.isMember]
        · left
          simp [hbad, Term.false, Term.isMember]
      · simp only [Nat.zero_add, Int.ofNat_zero] at hfound
        have hmb := matchBinary_append pre ((61 : UInt8) :: suf)
        have hmi61 := Term.Bitstring.matchInteger_byte (61 : UInt8) suf (Term.Bitstring.valid_aligned _)
        have hmt := matchTail_aligned ⟨suf.toArray⟩
        have hpre_pos : 0 < pre.length := by
          cases pre with
          | nil =>
            simp only [List.nil_append] at hsplit
            have hb61 : b = 61 := (List.cons.inj hsplit).1
            exact absurd (by subst hb61; rfl) h61
          | cons _ _ => simp
        have htot_le : (pre.length : Int) + 1 + (suf.length : Int) ≤ 255 := by
          have hlen := congrArg List.length hsplit
          simp at hlen h255
          omega
        rw [hfound, hsplit]
        simp only [Bind.bind, Except.bind, hmb, hmi61, hmt, Term.Bitstring.extract]
        rcases valid_key_bytes_bool pre with hok | hbad
        · right
          refine ⟨.tuple #[binOf pre, binOf suf], ?_, ?_⟩
          · have hpsz := byte_size_binOf pre
            have hssz := byte_size_binOf suf
            simp [Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1»,
              Elixir.Zeroconf.Codec.Txt.«valid_key?/1», hpsz, hssz, hpre_pos, hok, htot_le]
          · simp [hok, Term.true, Term.isMember]
        · left
          simp [hbad, Term.false, Term.isMember]

private theorem decode_wire_total_aux (n : Nat) :
    ∀ (bs : List UInt8) (acc : List Term),
      bs.length ≤ n →
      (∀ e ∈ acc, Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1» e = .ok Term.true) →
      (∃ entries : List Term,
        (∀ e ∈ entries, Elixir.Zeroconf.CodecLawsTest.«valid_txt_entry?/1» e = .ok Term.true) ∧
        Elixir.Zeroconf.Codec.Txt.«decode_wire/2» (binOf bs) (Term.list acc) =
          .ok (.tuple #[.atom "ok", Term.list entries])) ∨
      Elixir.Zeroconf.Codec.Txt.«decode_wire/2» (binOf bs) (Term.list acc) =
        (do
          let err ← Elixir.Zeroconf.Error.«new/2» (.atom "invalid_txt") (.atom "truncated")
          pure (.tuple #[.atom "error", err])) := by
  induction n with
  | zero =>
    intro bs acc hle hacc
    have hnil : bs = [] := List.eq_nil_of_length_eq_zero (by omega)
    subst hnil
    exact Or.inl ⟨acc.reverse, fun e he => hacc e (List.mem_reverse.mp he), decode_wire_nil acc⟩
  | succ k ih =>
    intro bs acc hle hacc
    cases bs with
    | nil =>
      exact Or.inl ⟨acc.reverse, fun e he => hacc e (List.mem_reverse.mp he), decode_wire_nil acc⟩
    | cons len_b rest =>
      by_cases h0 : len_b.toNat = 0
      · have hlen0 : len_b = (0 : UInt8) := uint8_eq_of_toNat h0
        subst hlen0
        rw [decode_wire_zero rest (Term.list acc)]
        exact ih rest acc (by simp at hle; omega) hacc
      · rw [decode_wire_pos len_b rest (Term.list acc) h0]
        by_cases hlt : rest.length < len_b.toNat
        · right
          have hlt' : (rest.length : Int) < len_b.toNat := by omega
          simp [Erlang.erlang.«byte_size/1», ByteArray.size, hlt']
        · have hsz := byte_size_binOf rest
          have hnot_lt : ¬ (rest.length : Int) < len_b.toNat := by omega
          have hlt_false :
              Erlang.erlang.«</2» (.integer rest.length) (.integer len_b.toNat) =
                .ok Term.false := by
            simp [hnot_lt, Term.false]
          let raw := rest.take len_b.toNat
          let tail := rest.drop len_b.toNat
          have hrest_eq : rest = raw ++ tail := (List.take_append_drop len_b.toNat rest).symm
          have hraw_len : raw.length = len_b.toNat := List.length_take_of_le (by omega)
          have hraw1 : 1 ≤ raw.length := by omega
          have hraw255 : raw.length ≤ 255 := by have := len_b.toNat_lt; omega
          have hmb : Term.Bitstring.matchBinary (binOf rest) (.integer len_b.toNat) 8 =
              some (binOf raw, binOf tail) := by
            rw [hrest_eq, ← hraw_len]; exact matchBinary_append raw tail
          have hmt_tail := matchTail_aligned ⟨tail.toArray⟩
          have htail_le : tail.length ≤ k := by
            have hd : tail.length = rest.length - len_b.toNat := List.length_drop ..
            simp at hle
            omega
          simp only [hsz, hlt_false, Term.false, Bind.bind, Except.bind,
            hmb, Term.Bitstring.extract, hmt_tail]
          rcases parse_entry_total raw hraw1 hraw255 with hign | ⟨entry, hvalid_e, hok⟩
          · simp only [hign]
            exact ih tail acc htail_le hacc
          · simp only [hok]
            exact ih tail (entry :: acc) htail_le (fun e he => by
              rcases List.mem_cons.mp he with rfl | hmem
              · exact hvalid_e
              · exact hacc e hmem)

theorem txt_zero_segment_ignored (rest : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«txt_zero_segment_ignored:requires/1» rest = .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«txt_zero_segment_ignored:ensures/1» rest = .ok Term.true := by
  obtain ⟨bs, rfl⟩ := is_binary_eq_binOf (by simpa [Elixir.Zeroconf.CodecLawsTest.«txt_zero_segment_ignored:requires/1»] using requires)
  have h0 : Term.Bitstring.integerSegment (.integer 0) (.integer 8) 1 Bool.false =
      .ok (.bitstring ⟨#[(0 : UInt8)]⟩ 0 (Term.Bitstring.valid_aligned _)) :=
    Term.Bitstring.integerSegment_byte (0 : UInt8)
  have hdec0 : Elixir.Zeroconf.Codec.Txt.«decode/1» (binOf ((0 : UInt8) :: bs)) =
      Elixir.Zeroconf.Codec.Txt.«decode/1» (binOf bs) := by
    simp only [Elixir.Zeroconf.Codec.Txt.«decode/1»]
    exact decode_wire_zero bs .nil
  unfold Elixir.Zeroconf.CodecLawsTest.«txt_zero_segment_ignored:ensures/1»
  simp only [h0, Term.Bitstring.binarySegment_aligned, Bind.bind, Except.bind,
    Term.Bitstring.append_bytes, List.cons_append, List.nil_append]
  rw [hdec0]
  rcases decode_wire_total_aux bs.length bs [] (Nat.le_refl _) (fun _ h => by cases h) with
    ⟨entries, _, hok⟩ | herr
  · simp [Elixir.Zeroconf.Codec.Txt.«decode/1», hok]
  · simp [Elixir.Zeroconf.Codec.Txt.«decode/1», herr, Elixir.Zeroconf.Error.«new/2»]

theorem txt_decode_total (bin : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«txt_decode_total:requires/1» bin = .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«txt_decode_total:ensures/1» bin = .ok Term.true := by
  obtain ⟨bs, rfl⟩ := is_binary_eq_binOf (by simpa [Elixir.Zeroconf.CodecLawsTest.«txt_decode_total:requires/1»] using requires)
  rcases decode_wire_total_aux bs.length bs [] (Nat.le_refl _) (fun _ h => by cases h) with
    ⟨entries, hvalid_all, hok⟩ | herr
  · have hvl := valid_txt_list_of_all entries hvalid_all
    simp [Elixir.Zeroconf.CodecLawsTest.«txt_decode_total:ensures/1»,
      Elixir.Zeroconf.Codec.Txt.«decode/1», hok, hvl]
  · simp [Elixir.Zeroconf.CodecLawsTest.«txt_decode_total:ensures/1»,
      Elixir.Zeroconf.Codec.Txt.«decode/1», herr, Elixir.Zeroconf.Error.«new/2», Term.getMapKeys]

theorem txt_rejects_oversized_entry (key value : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«txt_rejects_oversized_entry:requires/2» key value =
        .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«txt_rejects_oversized_entry:ensures/2» key value =
      .ok Term.true := by
  simp [Elixir.Zeroconf.CodecLawsTest.«txt_rejects_oversized_entry:requires/2»,
    Elixir.Zeroconf.Codec.Txt.«valid_key?/1»] at requires
  simp only [and_assoc] at requires
  rcases requires with ⟨hvk, hvb, htot_gt⟩
  obtain ⟨vs, rfl⟩ := is_binary_eq_binOf hvb
  have hkb : Erlang.erlang.«is_binary/1» key = .ok Term.true := by
    cases key with
    | bitstring _ trailing _ =>
      rcases trailing with ⟨tr, _⟩
      cases tr with
      | zero => rfl
      | succ _ => simp [Erlang.erlang.«is_binary/1»] at hvk
    | _ => simp [Erlang.erlang.«is_binary/1»] at hvk
  obtain ⟨ks, rfl⟩ := is_binary_eq_binOf hkb
  have hksz := byte_size_binOf ks
  have hvsz := byte_size_binOf vs
  simp [hksz, hvsz] at hvk htot_gt
  by_cases hk0 : 0 < ks.length
  · have hvalid : Elixir.Zeroconf.Codec.Txt.«valid_key_bytes?/1» (binOf ks) = .ok Term.true := by
      simpa [hk0] using hvk
    have hk_ne0 : ks.length ≠ 0 := by omega
    have htot : (255 : Int) < (ks.length : Int) + 1 + (vs.length : Int) := by omega
    simp [Elixir.Zeroconf.CodecLawsTest.«txt_rejects_oversized_entry:ensures/2»,
      Elixir.Zeroconf.Codec.Txt.«encode_entry/1», Elixir.Zeroconf.Error.«new/2»,
      hksz, hvsz, hk_ne0, hvalid, htot]
  · simp [hk0] at hvk

theorem txt_rejects_key_with_equals (pre suf value : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«txt_rejects_key_with_equals:requires/3» pre suf value =
        .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«txt_rejects_key_with_equals:ensures/3» pre suf value =
      .ok Term.true := by
  simp [Elixir.Zeroconf.CodecLawsTest.«txt_rejects_key_with_equals:requires/3»] at requires
  simp only [and_assoc] at requires
  rcases requires with ⟨hp, hs, hv⟩
  obtain ⟨ps, rfl⟩ := is_binary_eq_binOf hp
  obtain ⟨ss, rfl⟩ := is_binary_eq_binOf hs
  obtain ⟨vs, rfl⟩ := is_binary_eq_binOf hv
  have h61 : Term.Bitstring.integerSegment (.integer 61) (.integer 8) 1 Bool.false =
      .ok (.bitstring ⟨#[(61 : UInt8)]⟩ 0 (Term.Bitstring.valid_aligned _)) :=
    Term.Bitstring.integerSegment_byte (61 : UInt8)
  have hbad := valid_key_bytes_append_eq ps ss
  have hksz := byte_size_binOf (ps ++ (61 : UInt8) :: ss)
  have hvsz := byte_size_binOf vs
  have hne0 : ¬ ((ps.length : Int) + ((ss.length : Int) + 1) = 0) := by omega
  simp [Elixir.Zeroconf.CodecLawsTest.«txt_rejects_key_with_equals:ensures/3»,
    Elixir.Zeroconf.Codec.Txt.«encode_entry/1», Elixir.Zeroconf.Error.«new/2»,
    h61, Term.Bitstring.binarySegment_aligned, Except.bind, Term.Bitstring.append_bytes,
    hksz, hvsz, hne0, hbad]

end TxtProofs
