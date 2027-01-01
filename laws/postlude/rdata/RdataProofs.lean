module

public import Lynx
public import Elixir.Zeroconf.Error
public import Elixir.Zeroconf.Codec.Rdata
public import Elixir.Zeroconf.CodecLawsTest

@[expose] public section

namespace RdataProofs

open Lynx

private theorem low_bit_eq (hi lo : Nat) (_hlt : lo < 256) (k : Nat) (hk : k < 8) :
    ((hi * 256 + lo : Nat) : Int) / ((2 ^ k : Nat) : Int) % 2 =
      (lo : Int) / ((2 ^ k : Nat) : Int) % 2 := by
  have hk_cases : k = 0 ∨ k = 1 ∨ k = 2 ∨ k = 3 ∨ k = 4 ∨ k = 5 ∨ k = 6 ∨ k = 7 := by omega
  rcases hk_cases with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;> omega

private theorem integerSegment_u16 (hi lo : UInt8) :
    Term.Bitstring.integerSegment (.integer (hi.toNat * 256 + lo.toNat : Nat))
      (.integer 16) 1 Bool.false =
      .ok (.bitstring ⟨#[hi, lo]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
  have hbits : Term.Bitstring.integerSegment (.integer (hi.toNat * 256 + lo.toNat : Nat))
      (.integer 16) 1 Bool.false =
      .ok (Term.Bitstring.ofBits (Term.Bitstring.integerBits (hi.toNat * 256 + lo.toNat : Nat) 16 Bool.false)) :=
    Term.Bitstring.integerSegment_bits _ 16
  rw [hbits]
  congr 1
  have hhi := Term.Bitstring.integerSegment_byte hi
  have hlo := Term.Bitstring.integerSegment_byte lo
  have hhi_bits : Term.Bitstring.integerSegment (.integer hi.toNat) (.integer 8) 1 Bool.false =
      .ok (Term.Bitstring.ofBits (Term.Bitstring.integerBits (hi.toNat : Int) 8 Bool.false)) :=
    Term.Bitstring.integerSegment_bits (hi.toNat : Int) 8
  have hlo_bits : Term.Bitstring.integerSegment (.integer lo.toNat) (.integer 8) 1 Bool.false =
      .ok (Term.Bitstring.ofBits (Term.Bitstring.integerBits (lo.toNat : Int) 8 Bool.false)) :=
    Term.Bitstring.integerSegment_bits (lo.toNat : Int) 8
  rw [hhi_bits] at hhi
  rw [hlo_bits] at hlo
  have hhi_eq : Term.Bitstring.ofBits (Term.Bitstring.integerBits (hi.toNat : Int) 8 Bool.false) =
      .bitstring ⟨#[hi]⟩ 0 (Term.Bitstring.valid_aligned _) := Except.ok.inj hhi
  have hlo_eq : Term.Bitstring.ofBits (Term.Bitstring.integerBits (lo.toNat : Int) 8 Bool.false) =
      .bitstring ⟨#[lo]⟩ 0 (Term.Bitstring.valid_aligned _) := Except.ok.inj hlo
  have hadd : Term.Bitstring.integerBits ((hi.toNat * 256 + lo.toNat : Nat) : Int) (8 + 8) Bool.false =
      Term.Bitstring.integerBits (((hi.toNat * 256 + lo.toNat : Nat) : Int) >>> 8) 8 Bool.false ++
      Term.Bitstring.integerBits ((hi.toNat * 256 + lo.toNat : Nat) : Int) 8 Bool.false :=
    Term.Bitstring.integerBits_add _ 8 8
  have hshift : (((hi.toNat * 256 + lo.toNat : Nat) : Int) >>> 8) = (hi.toNat : Int) := by
    rw [← Int.natCast_shiftRight]
    have hlt := lo.toNat_lt
    have hdiv : (hi.toNat * 256 + lo.toNat) >>> 8 = hi.toNat := by
      rw [Nat.shiftRight_eq_div_pow]; omega
    exact congrArg Int.ofNat hdiv
  have hlow : Term.Bitstring.integerBits ((hi.toNat * 256 + lo.toNat : Nat) : Int) 8 Bool.false =
      Term.Bitstring.integerBits (lo.toNat : Int) 8 Bool.false := by
    unfold Term.Bitstring.integerBits
    apply List.map_congr_left
    intro i hi_mem
    have hi_lt : i < 8 := List.mem_range.mp hi_mem
    simp only [Bool.false_eq_true, ↓reduceIte, Int.shiftRight_eq_div_pow]
    have h := low_bit_eq hi.toNat lo.toNat lo.toNat_lt (8 - 1 - i) (by omega)
    rw [h]
  have h16 : Term.Bitstring.integerBits ((hi.toNat * 256 + lo.toNat : Nat) : Int) 16 Bool.false =
      Term.Bitstring.integerBits (hi.toNat : Int) 8 Bool.false ++
      Term.Bitstring.integerBits (lo.toNat : Int) 8 Bool.false := by
    rw [show (16 : Nat) = 8 + 8 by rfl, hadd, hshift, hlow]
  rw [h16]
  have happ := Term.Bitstring.append_bits
    (Term.Bitstring.integerBits (hi.toNat : Int) 8 Bool.false)
    (Term.Bitstring.integerBits (lo.toNat : Int) 8 Bool.false)
  rw [hhi_eq, hlo_eq] at happ
  have happ2 : Term.Bitstring.append
      (.bitstring ⟨#[hi]⟩ 0 (Term.Bitstring.valid_aligned _))
      (.bitstring ⟨#[lo]⟩ 0 (Term.Bitstring.valid_aligned _)) =
      .ok (.bitstring ⟨#[hi, lo]⟩ 0 (Term.Bitstring.valid_aligned _)) :=
    Term.Bitstring.append_bytes [hi] [lo]
  rw [happ2] at happ
  exact (Except.ok.inj happ).symm

private theorem int_eq_ofNat {i : Int} (h : 0 ≤ i) : ∃ n : Nat, i = n :=
  ⟨i.toNat, by omega⟩

theorem a_roundtrip (a b c d : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«a_roundtrip:requires/4» a b c d = .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«a_roundtrip:ensures/4» a b c d = .ok Term.true := by
  cases a <;> simp [Elixir.Zeroconf.CodecLawsTest.«a_roundtrip:requires/4»] at requires
  rename_i ia
  cases b <;> simp at requires
  rename_i ib
  cases c <;> simp at requires
  rename_i ic
  cases d <;> simp at requires
  rename_i id_
  simp only [and_assoc] at requires
  rcases requires with ⟨ha0, ha1, hb0, hb1, hc0, hc1, hd0, hd1⟩
  obtain ⟨na, hna⟩ := int_eq_ofNat ha0; clear ha0; subst hna
  obtain ⟨nb, hnb⟩ := int_eq_ofNat hb0; clear hb0; subst hnb
  obtain ⟨nc, hnc⟩ := int_eq_ofNat hc0; clear hc0; subst hnc
  obtain ⟨nd, hnd⟩ := int_eq_ofNat hd0; clear hd0; subst hnd
  let ba : UInt8 := UInt8.ofNat na
  let bb : UInt8 := UInt8.ofNat nb
  let bc : UInt8 := UInt8.ofNat nc
  let bd : UInt8 := UInt8.ofNat nd
  have hba : ba.toNat = na := Nat.mod_eq_of_lt (by omega)
  have hbb : bb.toNat = nb := Nat.mod_eq_of_lt (by omega)
  have hbc : bc.toNat = nc := Nat.mod_eq_of_lt (by omega)
  have hbd : bd.toNat = nd := Nat.mod_eq_of_lt (by omega)
  have hsa : Term.Bitstring.integerSegment (.integer na) (.integer 8) 1 Bool.false =
      .ok (.bitstring ⟨#[ba]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
    rw [← hba]; exact Term.Bitstring.integerSegment_byte ba
  have hsb : Term.Bitstring.integerSegment (.integer nb) (.integer 8) 1 Bool.false =
      .ok (.bitstring ⟨#[bb]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
    rw [← hbb]; exact Term.Bitstring.integerSegment_byte bb
  have hsc : Term.Bitstring.integerSegment (.integer nc) (.integer 8) 1 Bool.false =
      .ok (.bitstring ⟨#[bc]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
    rw [← hbc]; exact Term.Bitstring.integerSegment_byte bc
  have hsd : Term.Bitstring.integerSegment (.integer nd) (.integer 8) 1 Bool.false =
      .ok (.bitstring ⟨#[bd]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
    rw [← hbd]; exact Term.Bitstring.integerSegment_byte bd
  have henc : Elixir.Zeroconf.Codec.Rdata.«encode_a/1»
      (.tuple #[.integer na, .integer nb, .integer nc, .integer nd]) =
      .ok (.tuple #[.atom "ok",
        .bitstring ⟨#[ba, bb, bc, bd]⟩ 0 (Term.Bitstring.valid_aligned _)]) := by
    simp [Elixir.Zeroconf.Codec.Rdata.«encode_a/1», ha1, hb1, hc1, hd1, hsa, hsb, hsc, hsd,
      Except.bind, Term.Bitstring.append_bytes]
  have hdec : Elixir.Zeroconf.Codec.Rdata.«decode_a/1»
      (.bitstring ⟨#[ba, bb, bc, bd]⟩ 0 (Term.Bitstring.valid_aligned _)) =
      .ok (.tuple #[.atom "ok",
        .tuple #[.integer na, .integer nb, .integer nc, .integer nd]]) := by
    have hm1 := Term.Bitstring.matchInteger_byte ba [bb, bc, bd] (Term.Bitstring.valid_aligned _)
    have hm2 := Term.Bitstring.matchInteger_byte bb [bc, bd] (Term.Bitstring.valid_aligned _)
    have hm3 := Term.Bitstring.matchInteger_byte bc [bd] (Term.Bitstring.valid_aligned _)
    have hm4 := Term.Bitstring.matchInteger_byte bd [] (Term.Bitstring.valid_aligned _)
    have hme := Term.Bitstring.matchEnd_byte_nil
    simp [Elixir.Zeroconf.Codec.Rdata.«decode_a/1», hm1, hm2, hm3, hm4, hme,
      hba, hbb, hbc, hbd, Term.Bitstring.extract]
  have hsz4 : (ByteArray.mk #[ba, bb, bc, bd]).size = 4 := rfl
  simp [Elixir.Zeroconf.CodecLawsTest.«a_roundtrip:ensures/4», henc, hdec,
    Erlang.erlang.«byte_size/1», hsz4]

theorem a_binary_roundtrip (bin : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«a_binary_roundtrip:requires/1» bin = .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«a_binary_roundtrip:ensures/1» bin = .ok Term.true := by
  cases bin <;> simp [Elixir.Zeroconf.CodecLawsTest.«a_binary_roundtrip:requires/1»] at requires
  rename_i bytes trailing valid
  rcases requires with ⟨hbin, hlen⟩
  have ht0 : trailing = 0 := by
    rcases trailing with ⟨t, ht⟩
    cases t with
    | zero => rfl
    | succ _ => simp at hbin
  subst ht0
  rcases bytes with ⟨⟨bs⟩⟩
  have hlen4 : bs.length = 4 := by
    simp [Erlang.erlang.«byte_size/1», ByteArray.size] at hlen; omega
  match bs, hlen4 with
  | [b1, b2, b3, b4], _ =>
    have hm1 := Term.Bitstring.matchInteger_byte b1 [b2, b3, b4] valid
    have hm2 := Term.Bitstring.matchInteger_byte b2 [b3, b4] (Term.Bitstring.valid_aligned _)
    have hm3 := Term.Bitstring.matchInteger_byte b3 [b4] (Term.Bitstring.valid_aligned _)
    have hm4 := Term.Bitstring.matchInteger_byte b4 [] (Term.Bitstring.valid_aligned _)
    have hme := Term.Bitstring.matchEnd_byte_nil
    have hdec : Elixir.Zeroconf.Codec.Rdata.«decode_a/1»
        (.bitstring ⟨#[b1, b2, b3, b4]⟩ 0 valid) =
        .ok (.tuple #[.atom "ok",
          .tuple #[.integer b1.toNat, .integer b2.toNat, .integer b3.toNat, .integer b4.toNat]]) := by
      simp [Elixir.Zeroconf.Codec.Rdata.«decode_a/1», hm1, hm2, hm3, hm4, hme,
        Term.Bitstring.extract]
    have hle1 : (b1.toNat : Int) ≤ 255 := by have := b1.toNat_lt; omega
    have hle2 : (b2.toNat : Int) ≤ 255 := by have := b2.toNat_lt; omega
    have hle3 : (b3.toNat : Int) ≤ 255 := by have := b3.toNat_lt; omega
    have hle4 : (b4.toNat : Int) ≤ 255 := by have := b4.toNat_lt; omega
    have henc : Elixir.Zeroconf.Codec.Rdata.«encode_a/1»
        (.tuple #[.integer b1.toNat, .integer b2.toNat, .integer b3.toNat, .integer b4.toNat]) =
        .ok (.tuple #[.atom "ok", .bitstring ⟨#[b1, b2, b3, b4]⟩ 0 valid]) := by
      simp [Elixir.Zeroconf.Codec.Rdata.«encode_a/1», hle1, hle2, hle3, hle4,
        Term.Bitstring.integerSegment_byte, Except.bind, Term.Bitstring.append_bytes]
    simp [Elixir.Zeroconf.CodecLawsTest.«a_binary_roundtrip:ensures/1», hdec, henc]

theorem a_decode_total (bin : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«a_decode_total:requires/1» bin = .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«a_decode_total:ensures/1» bin = .ok Term.true := by
  cases bin <;> simp [Elixir.Zeroconf.CodecLawsTest.«a_decode_total:requires/1»] at requires
  rename_i bytes trailing valid
  have ht0 : trailing = 0 := by
    rcases trailing with ⟨t, ht⟩
    cases t with
    | zero => rfl
    | succ _ => simp at requires
  subst ht0
  rcases bytes with ⟨⟨bs⟩⟩
  match bs with
  | [] =>
    simp [Elixir.Zeroconf.CodecLawsTest.«a_decode_total:ensures/1»,
      Elixir.Zeroconf.Codec.Rdata.«decode_a/1», Elixir.Zeroconf.Error.«new/2»,
      Term.Bitstring.matchInteger_byte_nil, Term.Bitstring.extract,
      Erlang.erlang.«byte_size/1», ByteArray.size, Term.getMapKeys]
  | [b1] =>
    have hm1 := Term.Bitstring.matchInteger_byte b1 [] valid
    simp [Elixir.Zeroconf.CodecLawsTest.«a_decode_total:ensures/1»,
      Elixir.Zeroconf.Codec.Rdata.«decode_a/1», Elixir.Zeroconf.Error.«new/2»,
      hm1, Term.Bitstring.matchInteger_byte_nil, Term.Bitstring.extract,
      Erlang.erlang.«byte_size/1», ByteArray.size, Term.getMapKeys]
  | [b1, b2] =>
    have hm1 := Term.Bitstring.matchInteger_byte b1 [b2] valid
    have hm2 := Term.Bitstring.matchInteger_byte b2 [] (Term.Bitstring.valid_aligned _)
    simp [Elixir.Zeroconf.CodecLawsTest.«a_decode_total:ensures/1»,
      Elixir.Zeroconf.Codec.Rdata.«decode_a/1», Elixir.Zeroconf.Error.«new/2»,
      hm1, hm2, Term.Bitstring.matchInteger_byte_nil, Term.Bitstring.extract,
      Erlang.erlang.«byte_size/1», ByteArray.size, Term.getMapKeys]
  | [b1, b2, b3] =>
    have hm1 := Term.Bitstring.matchInteger_byte b1 [b2, b3] valid
    have hm2 := Term.Bitstring.matchInteger_byte b2 [b3] (Term.Bitstring.valid_aligned _)
    have hm3 := Term.Bitstring.matchInteger_byte b3 [] (Term.Bitstring.valid_aligned _)
    simp [Elixir.Zeroconf.CodecLawsTest.«a_decode_total:ensures/1»,
      Elixir.Zeroconf.Codec.Rdata.«decode_a/1», Elixir.Zeroconf.Error.«new/2»,
      hm1, hm2, hm3, Term.Bitstring.matchInteger_byte_nil, Term.Bitstring.extract,
      Erlang.erlang.«byte_size/1», ByteArray.size, Term.getMapKeys]
  | [b1, b2, b3, b4] =>
    have hm1 := Term.Bitstring.matchInteger_byte b1 [b2, b3, b4] valid
    have hm2 := Term.Bitstring.matchInteger_byte b2 [b3, b4] (Term.Bitstring.valid_aligned _)
    have hm3 := Term.Bitstring.matchInteger_byte b3 [b4] (Term.Bitstring.valid_aligned _)
    have hm4 := Term.Bitstring.matchInteger_byte b4 [] (Term.Bitstring.valid_aligned _)
    have hme := Term.Bitstring.matchEnd_byte_nil
    have h1 : (b1.toNat : Int) ≤ 255 := by have := b1.toNat_lt; omega
    have h2 : (b2.toNat : Int) ≤ 255 := by have := b2.toNat_lt; omega
    have h3 : (b3.toNat : Int) ≤ 255 := by have := b3.toNat_lt; omega
    have h4 : (b4.toNat : Int) ≤ 255 := by have := b4.toNat_lt; omega
    simp [Elixir.Zeroconf.CodecLawsTest.«a_decode_total:ensures/1»,
      Elixir.Zeroconf.Codec.Rdata.«decode_a/1»,
      hm1, hm2, hm3, hm4, hme, Term.Bitstring.extract,
      Erlang.erlang.«byte_size/1», ByteArray.size, h1, h2, h3, h4]
  | b1 :: b2 :: b3 :: b4 :: b5 :: rest =>
    have hm1 := Term.Bitstring.matchInteger_byte b1 (b2 :: b3 :: b4 :: b5 :: rest) valid
    have hm2 := Term.Bitstring.matchInteger_byte b2 (b3 :: b4 :: b5 :: rest) (Term.Bitstring.valid_aligned _)
    have hm3 := Term.Bitstring.matchInteger_byte b3 (b4 :: b5 :: rest) (Term.Bitstring.valid_aligned _)
    have hm4 := Term.Bitstring.matchInteger_byte b4 (b5 :: rest) (Term.Bitstring.valid_aligned _)
    have hme := Term.Bitstring.matchEnd_byte b5 rest (Term.Bitstring.valid_aligned _)
    have hsz : (ByteArray.mk (b1 :: b2 :: b3 :: b4 :: b5 :: rest).toArray).size ≠ 4 := by
      simp [ByteArray.size]
    have hne : ((ByteArray.mk (b1 :: b2 :: b3 :: b4 :: b5 :: rest).toArray).size : Int) ≠ 4 := by
      omega
    simp [Elixir.Zeroconf.CodecLawsTest.«a_decode_total:ensures/1»,
      Elixir.Zeroconf.Codec.Rdata.«decode_a/1», Elixir.Zeroconf.Error.«new/2»,
      hm1, hm2, hm3, hm4, hme, Term.Bitstring.extract,
      Erlang.erlang.«byte_size/1», Term.getMapKeys, hne]

private theorem u16_segment (n : Nat) (hlt : n < 65536) :
    Term.Bitstring.integerSegment (.integer n) (.integer 16) 1 Bool.false =
      .ok (.bitstring ⟨#[UInt8.ofNat (n / 256), UInt8.ofNat (n % 256)]⟩ 0
        (Term.Bitstring.valid_aligned _)) := by
  have hhi : (UInt8.ofNat (n / 256)).toNat = n / 256 := Nat.mod_eq_of_lt (by omega)
  have hlo : (UInt8.ofNat (n % 256)).toNat = n % 256 := Nat.mod_eq_of_lt (by omega)
  have h := integerSegment_u16 (UInt8.ofNat (n / 256)) (UInt8.ofNat (n % 256))
  rw [hhi, hlo, show n / 256 * 256 + n % 256 = n by omega] at h
  exact h

private theorem matchInteger_u16 (hi lo : UInt8) (rest : List UInt8)
    (valid : Term.Bitstring.Valid ⟨(hi :: lo :: rest).toArray⟩ 0) :
    Term.Bitstring.matchInteger (.bitstring ⟨(hi :: lo :: rest).toArray⟩ 0 valid)
      (.integer 16) 1 Bool.false Bool.false =
      some (.integer ((hi.toNat * 256 + lo.toNat : Nat) : Int),
        .bitstring ⟨rest.toArray⟩ 0 (Term.Bitstring.valid_aligned _)) := by
  have h := Term.Bitstring.matchInteger_bytes [hi, lo] rest valid 16 (by simp)
  simpa [List.foldl] using h

private theorem u16_recombine (n : Nat) (h : n < 65536) :
    (UInt8.ofNat (n / 256)).toNat * 256 + (UInt8.ofNat (n % 256)).toNat = n := by
  have h1 : (UInt8.ofNat (n / 256)).toNat = n / 256 := Nat.mod_eq_of_lt (by omega)
  have h2 : (UInt8.ofNat (n % 256)).toNat = n % 256 := Nat.mod_eq_of_lt (by omega)
  omega

private theorem u16_le (hi lo : UInt8) :
    ((hi.toNat * 256 + lo.toNat : Nat) : Int) ≤ 65535 := by
  have h1 := hi.toNat_lt
  have h2 := lo.toNat_lt
  omega

theorem aaaa_roundtrip (h1 h2 h3 h4 h5 h6 h7 h8 : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«aaaa_roundtrip:requires/8» h1 h2 h3 h4 h5 h6 h7 h8 =
        .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«aaaa_roundtrip:ensures/8» h1 h2 h3 h4 h5 h6 h7 h8 =
      .ok Term.true := by
  cases h1 <;> simp [Elixir.Zeroconf.CodecLawsTest.«aaaa_roundtrip:requires/8»] at requires
  rename_i i1
  cases h2 <;> simp at requires
  rename_i i2
  cases h3 <;> simp at requires
  rename_i i3
  cases h4 <;> simp at requires
  rename_i i4
  cases h5 <;> simp at requires
  rename_i i5
  cases h6 <;> simp at requires
  rename_i i6
  cases h7 <;> simp at requires
  rename_i i7
  cases h8 <;> simp at requires
  rename_i i8
  simp only [and_assoc] at requires
  rcases requires with
    ⟨h1l, h1u, h2l, h2u, h3l, h3u, h4l, h4u, h5l, h5u, h6l, h6u, h7l, h7u, h8l, h8u⟩
  obtain ⟨n1, hn1⟩ := int_eq_ofNat h1l; clear h1l; subst hn1
  obtain ⟨n2, hn2⟩ := int_eq_ofNat h2l; clear h2l; subst hn2
  obtain ⟨n3, hn3⟩ := int_eq_ofNat h3l; clear h3l; subst hn3
  obtain ⟨n4, hn4⟩ := int_eq_ofNat h4l; clear h4l; subst hn4
  obtain ⟨n5, hn5⟩ := int_eq_ofNat h5l; clear h5l; subst hn5
  obtain ⟨n6, hn6⟩ := int_eq_ofNat h6l; clear h6l; subst hn6
  obtain ⟨n7, hn7⟩ := int_eq_ofNat h7l; clear h7l; subst hn7
  obtain ⟨n8, hn8⟩ := int_eq_ofNat h8l; clear h8l; subst hn8
  have hs1 := u16_segment n1 (by omega)
  have hs2 := u16_segment n2 (by omega)
  have hs3 := u16_segment n3 (by omega)
  have hs4 := u16_segment n4 (by omega)
  have hs5 := u16_segment n5 (by omega)
  have hs6 := u16_segment n6 (by omega)
  have hs7 := u16_segment n7 (by omega)
  have hs8 := u16_segment n8 (by omega)
  let b1a := UInt8.ofNat (n1 / 256); let b1b := UInt8.ofNat (n1 % 256)
  let b2a := UInt8.ofNat (n2 / 256); let b2b := UInt8.ofNat (n2 % 256)
  let b3a := UInt8.ofNat (n3 / 256); let b3b := UInt8.ofNat (n3 % 256)
  let b4a := UInt8.ofNat (n4 / 256); let b4b := UInt8.ofNat (n4 % 256)
  let b5a := UInt8.ofNat (n5 / 256); let b5b := UInt8.ofNat (n5 % 256)
  let b6a := UInt8.ofNat (n6 / 256); let b6b := UInt8.ofNat (n6 % 256)
  let b7a := UInt8.ofNat (n7 / 256); let b7b := UInt8.ofNat (n7 % 256)
  let b8a := UInt8.ofNat (n8 / 256); let b8b := UInt8.ofNat (n8 % 256)
  have henc : Elixir.Zeroconf.Codec.Rdata.«encode_aaaa/1»
      (.tuple #[.integer n1, .integer n2, .integer n3, .integer n4,
        .integer n5, .integer n6, .integer n7, .integer n8]) =
      .ok (.tuple #[.atom "ok",
        .bitstring ⟨#[b1a, b1b, b2a, b2b, b3a, b3b, b4a, b4b,
          b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b]⟩ 0 (Term.Bitstring.valid_aligned _)]) := by
    simp [Elixir.Zeroconf.Codec.Rdata.«encode_aaaa/1»,
      h1u, h2u, h3u, h4u, h5u, h6u, h7u, h8u,
      hs1, hs2, hs3, hs4, hs5, hs6, hs7, hs8,
      Except.bind, Term.Bitstring.append_bytes,
      b1a, b1b, b2a, b2b, b3a, b3b, b4a, b4b, b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b]
  have hm1 := matchInteger_u16 b1a b1b [b2a, b2b, b3a, b3b, b4a, b4b, b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
  have hm2 := matchInteger_u16 b2a b2b [b3a, b3b, b4a, b4b, b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
  have hm3 := matchInteger_u16 b3a b3b [b4a, b4b, b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
  have hm4 := matchInteger_u16 b4a b4b [b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
  have hm5 := matchInteger_u16 b5a b5b [b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
  have hm6 := matchInteger_u16 b6a b6b [b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
  have hm7 := matchInteger_u16 b7a b7b [b8a, b8b] (Term.Bitstring.valid_aligned _)
  have hm8 := matchInteger_u16 b8a b8b [] (Term.Bitstring.valid_aligned _)
  have hme := Term.Bitstring.matchEnd_byte_nil
  have hr1 : b1a.toNat * 256 + b1b.toNat = n1 := u16_recombine n1 (by omega)
  have hr2 : b2a.toNat * 256 + b2b.toNat = n2 := u16_recombine n2 (by omega)
  have hr3 : b3a.toNat * 256 + b3b.toNat = n3 := u16_recombine n3 (by omega)
  have hr4 : b4a.toNat * 256 + b4b.toNat = n4 := u16_recombine n4 (by omega)
  have hr5 : b5a.toNat * 256 + b5b.toNat = n5 := u16_recombine n5 (by omega)
  have hr6 : b6a.toNat * 256 + b6b.toNat = n6 := u16_recombine n6 (by omega)
  have hr7 : b7a.toNat * 256 + b7b.toNat = n7 := u16_recombine n7 (by omega)
  have hr8 : b8a.toNat * 256 + b8b.toNat = n8 := u16_recombine n8 (by omega)
  have hdec : Elixir.Zeroconf.Codec.Rdata.«decode_aaaa/1»
      (.bitstring ⟨#[b1a, b1b, b2a, b2b, b3a, b3b, b4a, b4b,
        b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b]⟩ 0 (Term.Bitstring.valid_aligned _)) =
      .ok (.tuple #[.atom "ok",
        .tuple #[.integer n1, .integer n2, .integer n3, .integer n4,
          .integer n5, .integer n6, .integer n7, .integer n8]]) := by
    simp [Elixir.Zeroconf.Codec.Rdata.«decode_aaaa/1»,
      hm1, hm2, hm3, hm4, hm5, hm6, hm7, hm8, hme,
      hr1, hr2, hr3, hr4, hr5, hr6, hr7, hr8, Term.Bitstring.extract]
  have hsz16 : (ByteArray.mk #[b1a, b1b, b2a, b2b, b3a, b3b, b4a, b4b,
      b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b]).size = 16 := rfl
  simp [Elixir.Zeroconf.CodecLawsTest.«aaaa_roundtrip:ensures/8», henc, hdec,
    Erlang.erlang.«byte_size/1», hsz16]

private theorem u16_bounds (hi lo : UInt8) :
    (0 : Int) ≤ (hi.toNat : Int) * 256 + (lo.toNat : Int) ∧
      (hi.toNat : Int) * 256 + (lo.toNat : Int) ≤ 65535 := by
  have h1 := hi.toNat_lt
  have h2 := lo.toNat_lt
  omega

private theorem encode_aaaa_bytes (b1a b1b b2a b2b b3a b3b b4a b4b b5a b5b b6a b6b b7a b7b b8a b8b : UInt8) :
    Elixir.Zeroconf.Codec.Rdata.«encode_aaaa/1»
      (.tuple #[
        .integer (b1a.toNat * 256 + b1b.toNat : Nat),
        .integer (b2a.toNat * 256 + b2b.toNat : Nat),
        .integer (b3a.toNat * 256 + b3b.toNat : Nat),
        .integer (b4a.toNat * 256 + b4b.toNat : Nat),
        .integer (b5a.toNat * 256 + b5b.toNat : Nat),
        .integer (b6a.toNat * 256 + b6b.toNat : Nat),
        .integer (b7a.toNat * 256 + b7b.toNat : Nat),
        .integer (b8a.toNat * 256 + b8b.toNat : Nat)]) =
      .ok (.tuple #[.atom "ok",
        .bitstring ⟨#[b1a, b1b, b2a, b2b, b3a, b3b, b4a, b4b,
          b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b]⟩ 0 (Term.Bitstring.valid_aligned _)]) := by
  have hb1 := u16_bounds b1a b1b
  have hb2 := u16_bounds b2a b2b
  have hb3 := u16_bounds b3a b3b
  have hb4 := u16_bounds b4a b4b
  have hb5 := u16_bounds b5a b5b
  have hb6 := u16_bounds b6a b6b
  have hb7 := u16_bounds b7a b7b
  have hb8 := u16_bounds b8a b8b
  have hs1 := integerSegment_u16 b1a b1b
  have hs2 := integerSegment_u16 b2a b2b
  have hs3 := integerSegment_u16 b3a b3b
  have hs4 := integerSegment_u16 b4a b4b
  have hs5 := integerSegment_u16 b5a b5b
  have hs6 := integerSegment_u16 b6a b6b
  have hs7 := integerSegment_u16 b7a b7b
  have hs8 := integerSegment_u16 b8a b8b
  have hs1' : Term.Bitstring.integerSegment (.integer ((b1a.toNat : Int) * 256 + (b1b.toNat : Int)))
      (.integer 16) 1 Bool.false = .ok (.bitstring ⟨#[b1a, b1b]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
    simpa [Int.natCast_add, Int.natCast_mul] using hs1
  have hs2' : Term.Bitstring.integerSegment (.integer ((b2a.toNat : Int) * 256 + (b2b.toNat : Int)))
      (.integer 16) 1 Bool.false = .ok (.bitstring ⟨#[b2a, b2b]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
    simpa [Int.natCast_add, Int.natCast_mul] using hs2
  have hs3' : Term.Bitstring.integerSegment (.integer ((b3a.toNat : Int) * 256 + (b3b.toNat : Int)))
      (.integer 16) 1 Bool.false = .ok (.bitstring ⟨#[b3a, b3b]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
    simpa [Int.natCast_add, Int.natCast_mul] using hs3
  have hs4' : Term.Bitstring.integerSegment (.integer ((b4a.toNat : Int) * 256 + (b4b.toNat : Int)))
      (.integer 16) 1 Bool.false = .ok (.bitstring ⟨#[b4a, b4b]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
    simpa [Int.natCast_add, Int.natCast_mul] using hs4
  have hs5' : Term.Bitstring.integerSegment (.integer ((b5a.toNat : Int) * 256 + (b5b.toNat : Int)))
      (.integer 16) 1 Bool.false = .ok (.bitstring ⟨#[b5a, b5b]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
    simpa [Int.natCast_add, Int.natCast_mul] using hs5
  have hs6' : Term.Bitstring.integerSegment (.integer ((b6a.toNat : Int) * 256 + (b6b.toNat : Int)))
      (.integer 16) 1 Bool.false = .ok (.bitstring ⟨#[b6a, b6b]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
    simpa [Int.natCast_add, Int.natCast_mul] using hs6
  have hs7' : Term.Bitstring.integerSegment (.integer ((b7a.toNat : Int) * 256 + (b7b.toNat : Int)))
      (.integer 16) 1 Bool.false = .ok (.bitstring ⟨#[b7a, b7b]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
    simpa [Int.natCast_add, Int.natCast_mul] using hs7
  have hs8' : Term.Bitstring.integerSegment (.integer ((b8a.toNat : Int) * 256 + (b8b.toNat : Int)))
      (.integer 16) 1 Bool.false = .ok (.bitstring ⟨#[b8a, b8b]⟩ 0 (Term.Bitstring.valid_aligned _)) := by
    simpa [Int.natCast_add, Int.natCast_mul] using hs8
  simp [Elixir.Zeroconf.Codec.Rdata.«encode_aaaa/1»,
    hb1, hb2, hb3, hb4, hb5, hb6, hb7, hb8,
    hs1', hs2', hs3', hs4', hs5', hs6', hs7', hs8',
    Except.bind, Term.Bitstring.append_bytes]

theorem aaaa_binary_roundtrip (bin : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«aaaa_binary_roundtrip:requires/1» bin = .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«aaaa_binary_roundtrip:ensures/1» bin = .ok Term.true := by
  cases bin <;> simp [Elixir.Zeroconf.CodecLawsTest.«aaaa_binary_roundtrip:requires/1»] at requires
  rename_i bytes trailing valid
  rcases requires with ⟨hbin, hlen⟩
  have ht0 : trailing = 0 := by
    rcases trailing with ⟨t, ht⟩
    cases t with
    | zero => rfl
    | succ _ => simp at hbin
  subst ht0
  rcases bytes with ⟨⟨bs⟩⟩
  have hlen16 : bs.length = 16 := by
    simp [Erlang.erlang.«byte_size/1», ByteArray.size] at hlen; omega
  match bs, hlen16 with
  | [b1a, b1b, b2a, b2b, b3a, b3b, b4a, b4b, b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b], _ =>
    have hm1 := matchInteger_u16 b1a b1b [b2a, b2b, b3a, b3b, b4a, b4b, b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b] valid
    have hm2 := matchInteger_u16 b2a b2b [b3a, b3b, b4a, b4b, b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
    have hm3 := matchInteger_u16 b3a b3b [b4a, b4b, b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
    have hm4 := matchInteger_u16 b4a b4b [b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
    have hm5 := matchInteger_u16 b5a b5b [b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
    have hm6 := matchInteger_u16 b6a b6b [b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
    have hm7 := matchInteger_u16 b7a b7b [b8a, b8b] (Term.Bitstring.valid_aligned _)
    have hm8 := matchInteger_u16 b8a b8b [] (Term.Bitstring.valid_aligned _)
    have hme := Term.Bitstring.matchEnd_byte_nil
    have hdec : Elixir.Zeroconf.Codec.Rdata.«decode_aaaa/1»
        (.bitstring ⟨#[b1a, b1b, b2a, b2b, b3a, b3b, b4a, b4b,
          b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b]⟩ 0 valid) =
        .ok (.tuple #[.atom "ok",
          .tuple #[
            .integer (b1a.toNat * 256 + b1b.toNat : Nat),
            .integer (b2a.toNat * 256 + b2b.toNat : Nat),
            .integer (b3a.toNat * 256 + b3b.toNat : Nat),
            .integer (b4a.toNat * 256 + b4b.toNat : Nat),
            .integer (b5a.toNat * 256 + b5b.toNat : Nat),
            .integer (b6a.toNat * 256 + b6b.toNat : Nat),
            .integer (b7a.toNat * 256 + b7b.toNat : Nat),
            .integer (b8a.toNat * 256 + b8b.toNat : Nat)]]) := by
      simp [Elixir.Zeroconf.Codec.Rdata.«decode_aaaa/1»,
        hm1, hm2, hm3, hm4, hm5, hm6, hm7, hm8, hme, Term.Bitstring.extract]
    have henc := encode_aaaa_bytes b1a b1b b2a b2b b3a b3b b4a b4b b5a b5b b6a b6b b7a b7b b8a b8b
    unfold Elixir.Zeroconf.CodecLawsTest.«aaaa_binary_roundtrip:ensures/1»
    rw [hdec]
    simp only [Bind.bind, Except.bind, henc]
    simp

private theorem matchInteger16_take (bits : List Bool) (h : 16 ≤ bits.length) :
    Term.Bitstring.matchInteger (Term.Bitstring.ofBits bits) (.integer 16) 1 Bool.false Bool.false =
      some (.integer (Term.Bitstring.decodeInteger (bits.take 16) Bool.false),
        Term.Bitstring.ofBits (bits.drop 16)) :=
  Term.Bitstring.matchInteger_take bits 16 h

private theorem matchInteger16_none (bits : List Bool) (h : ¬ 16 ≤ bits.length) :
    Term.Bitstring.matchInteger (Term.Bitstring.ofBits bits) (.integer 16) 1 Bool.false Bool.false =
      none := by
  simp [Term.Bitstring.matchInteger, Term.Bitstring.ofBits, Term.Bitstring.pack_toBits]
  omega

private theorem decode_aaaa_ofBits_ne16 (bits : List Bool) (hne : bits.length ≠ 128) :
    Elixir.Zeroconf.Codec.Rdata.«decode_aaaa/1» (Term.Bitstring.ofBits bits) =
      (do
        let err ← Elixir.Zeroconf.Error.«new/2» (.atom "invalid_rdata") (.atom "invalid_aaaa_rdata")
        pure (.tuple #[.atom "error", err])) := by
  unfold Elixir.Zeroconf.Codec.Rdata.«decode_aaaa/1»
  by_cases h1 : 16 ≤ bits.length
  · rw [matchInteger16_take bits h1]; simp only [Term.Bitstring.extract]
    by_cases h2 : 16 ≤ (bits.drop 16).length
    · rw [matchInteger16_take _ h2]; simp only [List.drop_drop]
      by_cases h3 : 16 ≤ (bits.drop 32).length
      · rw [matchInteger16_take _ h3]; simp only [List.drop_drop]
        by_cases h4 : 16 ≤ (bits.drop 48).length
        · rw [matchInteger16_take _ h4]; simp only [List.drop_drop]
          by_cases h5 : 16 ≤ (bits.drop 64).length
          · rw [matchInteger16_take _ h5]; simp only [List.drop_drop]
            by_cases h6 : 16 ≤ (bits.drop 80).length
            · rw [matchInteger16_take _ h6]; simp only [List.drop_drop]
              by_cases h7 : 16 ≤ (bits.drop 96).length
              · rw [matchInteger16_take _ h7]; simp only [List.drop_drop]
                by_cases h8 : 16 ≤ (bits.drop 112).length
                · rw [matchInteger16_take _ h8]; simp only [List.drop_drop]
                  rw [Term.Bitstring.matchEnd_bits]
                  have hrem : ((bits.drop (112 + 16)).length == 0) = false := by
                    simp only [List.length_drop, beq_eq_false_iff_ne]
                    simp only [List.length_drop] at h8
                    omega
                  rw [hrem]
                · rw [matchInteger16_none _ h8]
              · rw [matchInteger16_none _ h7]
            · rw [matchInteger16_none _ h6]
          · rw [matchInteger16_none _ h5]
        · rw [matchInteger16_none _ h4]
      · rw [matchInteger16_none _ h3]
    · rw [matchInteger16_none _ h2]
  · rw [matchInteger16_none _ h1]; rfl

theorem aaaa_decode_total (bin : Term)
    (requires :
      Elixir.Zeroconf.CodecLawsTest.«aaaa_decode_total:requires/1» bin = .ok Term.true) :
    Elixir.Zeroconf.CodecLawsTest.«aaaa_decode_total:ensures/1» bin = .ok Term.true := by
  cases bin <;> simp [Elixir.Zeroconf.CodecLawsTest.«aaaa_decode_total:requires/1»] at requires
  rename_i bytes trailing valid
  have ht0 : trailing = 0 := by
    rcases trailing with ⟨t, ht⟩
    cases t with
    | zero => rfl
    | succ _ => simp at requires
  subst ht0
  by_cases h16 : bytes.size = 16
  · rcases bytes with ⟨⟨bs⟩⟩
    have hlen16 : bs.length = 16 := by simpa [ByteArray.size] using h16
    match bs, hlen16 with
    | [b1a, b1b, b2a, b2b, b3a, b3b, b4a, b4b, b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b], _ =>
      have hm1 := matchInteger_u16 b1a b1b [b2a, b2b, b3a, b3b, b4a, b4b, b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b] valid
      have hm2 := matchInteger_u16 b2a b2b [b3a, b3b, b4a, b4b, b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
      have hm3 := matchInteger_u16 b3a b3b [b4a, b4b, b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
      have hm4 := matchInteger_u16 b4a b4b [b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
      have hm5 := matchInteger_u16 b5a b5b [b6a, b6b, b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
      have hm6 := matchInteger_u16 b6a b6b [b7a, b7b, b8a, b8b] (Term.Bitstring.valid_aligned _)
      have hm7 := matchInteger_u16 b7a b7b [b8a, b8b] (Term.Bitstring.valid_aligned _)
      have hm8 := matchInteger_u16 b8a b8b [] (Term.Bitstring.valid_aligned _)
      have hme := Term.Bitstring.matchEnd_byte_nil
      have hdec : Elixir.Zeroconf.Codec.Rdata.«decode_aaaa/1»
          (.bitstring ⟨#[b1a, b1b, b2a, b2b, b3a, b3b, b4a, b4b,
            b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b]⟩ 0 valid) =
          .ok (.tuple #[.atom "ok",
            .tuple #[
              .integer (b1a.toNat * 256 + b1b.toNat : Nat),
              .integer (b2a.toNat * 256 + b2b.toNat : Nat),
              .integer (b3a.toNat * 256 + b3b.toNat : Nat),
              .integer (b4a.toNat * 256 + b4b.toNat : Nat),
              .integer (b5a.toNat * 256 + b5b.toNat : Nat),
              .integer (b6a.toNat * 256 + b6b.toNat : Nat),
              .integer (b7a.toNat * 256 + b7b.toNat : Nat),
              .integer (b8a.toNat * 256 + b8b.toNat : Nat)]]) := by
        simp [Elixir.Zeroconf.Codec.Rdata.«decode_aaaa/1»,
          hm1, hm2, hm3, hm4, hm5, hm6, hm7, hm8, hme, Term.Bitstring.extract]
      simp only [Elixir.Zeroconf.CodecLawsTest.«aaaa_decode_total:ensures/1», hdec,
        Erlang.erlang.«byte_size/1»]
      have hsz16 : (ByteArray.mk #[b1a, b1b, b2a, b2b, b3a, b3b, b4a, b4b,
          b5a, b5b, b6a, b6b, b7a, b7b, b8a, b8b]).size = 16 := rfl
      have hb1 := u16_bounds b1a b1b
      have hb2 := u16_bounds b2a b2b
      have hb3 := u16_bounds b3a b3b
      have hb4 := u16_bounds b4a b4b
      have hb5 := u16_bounds b5a b5b
      have hb6 := u16_bounds b6a b6b
      have hb7 := u16_bounds b7a b7b
      have hb8 := u16_bounds b8a b8b
      simp [hsz16, hb1, hb2, hb3, hb4, hb5, hb6, hb7, hb8]
  · have hlen : (Term.Bitstring.toBits bytes 0).length ≠ 128 := by
      rw [Term.Bitstring.toBits_length_aligned]; omega
    have hdec := decode_aaaa_ofBits_ne16 (Term.Bitstring.toBits bytes 0) hlen
    rw [Term.Bitstring.ofBits_toBits_aligned] at hdec
    have hne : (bytes.size : Int) ≠ 16 := by omega
    simp [Elixir.Zeroconf.CodecLawsTest.«aaaa_decode_total:ensures/1», hdec,
      Elixir.Zeroconf.Error.«new/2», Erlang.erlang.«byte_size/1», Term.getMapKeys, hne]

end RdataProofs
