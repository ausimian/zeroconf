defmodule Zeroconf.RegistryLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Zeroconf.Machine.Registry

  @doc false
  def valid_owner_entries?([], _refs), do: true

  def valid_owner_entries?([ref | rest], refs) do
    case Map.fetch(refs, ref) do
      :error -> valid_owner_entries?(rest, refs)
      {:ok, %{backend_ref: _}} -> valid_owner_entries?(rest, refs)
      _ -> false
    end
  end

  def valid_owner_entries?(_other, _refs), do: false

  @doc false
  def mem_exact?([], _target), do: false
  def mem_exact?([head | _rest], target) when head === target, do: true
  def mem_exact?([_head | rest], target), do: mem_exact?(rest, target)
  def mem_exact?(_other, _target), do: false

  @doc false
  def list_contains_exact?(list, target), do: list_contains_exact?(list, target, false)

  defp list_contains_exact?([], _target, found), do: found

  defp list_contains_exact?([head | rest], target, found) do
    list_contains_exact?(rest, target, found or head === target)
  end

  defp list_contains_exact?(_other, _target, _found), do: false

  @doc false
  def owner_has_bref?([], _refs, _bref), do: false

  def owner_has_bref?([ref | rest], refs, bref) do
    case Map.fetch(refs, ref) do
      {:ok, %{backend_ref: b}} when b === bref -> true
      _ -> owner_has_bref?(rest, refs, bref)
    end
  end

  def owner_has_bref?(_other, _refs, _bref), do: false

  laws "Machine.Registry" do
    postlude "postlude/registry"

    law insert_new_owner_bijection(
          refs,
          backend_refs,
          monitors,
          owners,
          ref,
          bref,
          owner,
          mon_ref,
          other_ref,
          other_bref,
          other_owner
        ),
        requires:
          is_map(refs) and is_map(backend_refs) and is_map(monitors) and is_map(owners) and
            not Map.has_key?(refs, ref) and
            not Map.has_key?(backend_refs, bref) and
            not Map.has_key?(owners, owner) and
            not Map.has_key?(monitors, mon_ref) and
            other_ref !== ref and
            other_bref !== bref and
            other_owner !== owner and
            Map.fetch(backend_refs, other_bref) !== {:ok, ref},
        ensures:
          (
            reg = %Registry{
              backend_refs: backend_refs,
              monitors: monitors,
              owners: owners,
              refs: refs
            }

            entry = %{ref: ref, backend_ref: bref, owner: owner, mon_ref: mon_ref}

            case Registry.insert(reg, ref, bref, owner, mon_ref) do
              {:ok, next} ->
                Registry.lookup_by_ref(next, ref) === {:ok, entry} and
                  Registry.lookup_by_backend_ref(next, bref) === {:ok, entry} and
                  Registry.monitor_for_owner(next, owner) === {:ok, mon_ref} and
                  Map.fetch(next.monitors, mon_ref) === {:ok, {owner, [ref]}} and
                  Registry.lookup_by_ref(next, other_ref) ===
                    Registry.lookup_by_ref(reg, other_ref) and
                  Registry.lookup_by_backend_ref(next, other_bref) ===
                    Registry.lookup_by_backend_ref(reg, other_bref) and
                  Registry.monitor_for_owner(next, other_owner) ===
                    Registry.monitor_for_owner(reg, other_owner)

              _ ->
                false
            end
          ),
        proof: ~LEAN"""
        exact RegistryProofs.insert_new_owner_bijection refs backend_refs monitors owners ref bref owner mon_ref other_ref other_bref other_owner requires
        """

    law insert_existing_owner_shares_monitor(
          refs,
          backend_refs,
          monitors,
          owners,
          ref,
          bref,
          owner,
          mon_ref,
          owner_refs
        ),
        requires:
          is_map(refs) and is_map(backend_refs) and is_map(monitors) and is_map(owners) and
            not Map.has_key?(refs, ref) and
            not Map.has_key?(backend_refs, bref) and
            Map.fetch(owners, owner) === {:ok, mon_ref} and
            Map.fetch(monitors, mon_ref) === {:ok, {owner, owner_refs}},
        ensures:
          (
            reg = %Registry{
              backend_refs: backend_refs,
              monitors: monitors,
              owners: owners,
              refs: refs
            }

            entry = %{ref: ref, backend_ref: bref, owner: owner, mon_ref: mon_ref}

            case Registry.insert(reg, ref, bref, owner, mon_ref) do
              {:ok, next} ->
                Registry.lookup_by_ref(next, ref) === {:ok, entry} and
                  Registry.lookup_by_backend_ref(next, bref) === {:ok, entry} and
                  Registry.monitor_for_owner(next, owner) === {:ok, mon_ref} and
                  Map.fetch(next.monitors, mon_ref) === {:ok, {owner, [ref | owner_refs]}}

              _ ->
                false
            end
          ),
        proof: ~LEAN"""
        exact RegistryProofs.insert_existing_owner_shares_monitor refs backend_refs monitors owners ref bref owner mon_ref owner_refs requires
        """

    law insert_rejects_duplicate_ref(
          refs,
          backend_refs,
          monitors,
          owners,
          ref,
          bref,
          owner,
          mon_ref
        ),
        requires:
          is_map(refs) and is_map(backend_refs) and is_map(monitors) and is_map(owners) and
            Map.has_key?(refs, ref),
        ensures:
          (
            reg = %Registry{
              backend_refs: backend_refs,
              monitors: monitors,
              owners: owners,
              refs: refs
            }

            Registry.insert(reg, ref, bref, owner, mon_ref) === {:error, :duplicate_ref}
          ),
        proof: ~LEAN"""
        exact RegistryProofs.insert_rejects_duplicate_ref refs backend_refs monitors owners ref bref owner mon_ref requires
        """

    law insert_rejects_duplicate_backend_ref(
          refs,
          backend_refs,
          monitors,
          owners,
          ref,
          bref,
          owner,
          mon_ref
        ),
        requires:
          is_map(refs) and is_map(backend_refs) and is_map(monitors) and is_map(owners) and
            not Map.has_key?(refs, ref) and
            Map.has_key?(backend_refs, bref),
        ensures:
          (
            reg = %Registry{
              backend_refs: backend_refs,
              monitors: monitors,
              owners: owners,
              refs: refs
            }

            Registry.insert(reg, ref, bref, owner, mon_ref) === {:error, :duplicate_backend_ref}
          ),
        proof: ~LEAN"""
        exact RegistryProofs.insert_rejects_duplicate_backend_ref refs backend_refs monitors owners ref bref owner mon_ref requires
        """

    law cancel_unknown_is_error(refs, backend_refs, monitors, owners, ref),
      requires:
        is_map(refs) and is_map(backend_refs) and is_map(monitors) and is_map(owners) and
          not Map.has_key?(refs, ref),
      ensures:
        (
          reg = %Registry{
            backend_refs: backend_refs,
            monitors: monitors,
            owners: owners,
            refs: refs
          }

          Registry.cancel(reg, ref) === :error
        ),
      proof: ~LEAN"""
      exact RegistryProofs.cancel_unknown_is_error refs backend_refs monitors owners ref requires
      """

    law cancel_last_ref_demonitors_and_preserves_frame(
          refs,
          backend_refs,
          monitors,
          owners,
          ref,
          bref,
          owner,
          mon_ref,
          other_ref,
          other_bref,
          other_owner,
          other_mon
        ),
        requires:
          is_map(refs) and is_map(backend_refs) and is_map(monitors) and is_map(owners) and
            Map.fetch(refs, ref) ===
              {:ok, %{ref: ref, backend_ref: bref, owner: owner, mon_ref: mon_ref}} and
            Map.fetch(monitors, mon_ref) === {:ok, {owner, [ref]}} and
            other_ref !== ref and
            other_bref !== bref and
            other_owner !== owner and
            other_mon !== mon_ref and
            Map.fetch(backend_refs, other_bref) !== {:ok, ref},
        ensures:
          (
            reg = %Registry{
              backend_refs: backend_refs,
              monitors: monitors,
              owners: owners,
              refs: refs
            }

            expected = %{ref: ref, backend_ref: bref, owner: owner, mon_ref: mon_ref}

            case Registry.cancel(reg, ref) do
              {:ok, entry, :demonitor, next} ->
                entry === expected and
                  Registry.lookup_by_ref(next, ref) === :error and
                  Registry.lookup_by_backend_ref(next, bref) === :error and
                  Map.fetch(next.backend_refs, bref) === :error and
                  Registry.monitor_for_owner(next, owner) === :error and
                  Map.fetch(next.monitors, mon_ref) === :error and
                  Registry.cancel(next, ref) === :error and
                  Registry.lookup_by_ref(next, other_ref) ===
                    Registry.lookup_by_ref(reg, other_ref) and
                  Registry.lookup_by_backend_ref(next, other_bref) ===
                    Registry.lookup_by_backend_ref(reg, other_bref) and
                  Registry.monitor_for_owner(next, other_owner) ===
                    Registry.monitor_for_owner(reg, other_owner) and
                  Map.fetch(next.monitors, other_mon) === Map.fetch(reg.monitors, other_mon)

              _ ->
                false
            end
          ),
        proof: ~LEAN"""
        exact RegistryProofs.cancel_last_ref_demonitors_and_preserves_frame refs backend_refs monitors owners ref bref owner mon_ref other_ref other_bref other_owner other_mon requires
        """

    law cancel_shared_owner_keeps_monitor_and_preserves_frame(
          refs,
          backend_refs,
          monitors,
          owners,
          ref,
          bref,
          owner,
          mon_ref,
          owner_refs,
          sibling_ref,
          other_ref,
          other_bref,
          other_owner,
          other_mon
        ),
        requires:
          is_map(refs) and is_map(backend_refs) and is_map(monitors) and is_map(owners) and
            Map.fetch(refs, ref) ===
              {:ok, %{ref: ref, backend_ref: bref, owner: owner, mon_ref: mon_ref}} and
            Map.fetch(monitors, mon_ref) === {:ok, {owner, owner_refs}} and
            Zeroconf.RegistryLawsTest.list_contains_exact?(owner_refs, sibling_ref) and
            sibling_ref !== ref and
            other_ref !== ref and
            other_bref !== bref and
            other_owner !== owner and
            other_mon !== mon_ref and
            Map.fetch(backend_refs, other_bref) !== {:ok, ref},
        ensures:
          (
            reg = %Registry{
              backend_refs: backend_refs,
              monitors: monitors,
              owners: owners,
              refs: refs
            }

            expected = %{ref: ref, backend_ref: bref, owner: owner, mon_ref: mon_ref}

            case Registry.cancel(reg, ref) do
              {:ok, entry, :keep_monitor, next} ->
                case Map.fetch(next.monitors, mon_ref) do
                  {:ok, {mon_owner, remaining}} ->
                    entry === expected and
                      mon_owner === owner and
                      remaining !== [] and
                      not Zeroconf.RegistryLawsTest.mem_exact?(remaining, ref) and
                      Zeroconf.RegistryLawsTest.mem_exact?(remaining, sibling_ref) and
                      Registry.lookup_by_ref(next, ref) === :error and
                      Registry.lookup_by_backend_ref(next, bref) === :error and
                      Map.fetch(next.backend_refs, bref) === :error and
                      Registry.monitor_for_owner(next, owner) ===
                        Registry.monitor_for_owner(reg, owner) and
                      Registry.cancel(next, ref) === :error and
                      Registry.lookup_by_ref(next, other_ref) ===
                        Registry.lookup_by_ref(reg, other_ref) and
                      Registry.lookup_by_backend_ref(next, other_bref) ===
                        Registry.lookup_by_backend_ref(reg, other_bref) and
                      Registry.monitor_for_owner(next, other_owner) ===
                        Registry.monitor_for_owner(reg, other_owner) and
                      Map.fetch(next.monitors, other_mon) === Map.fetch(reg.monitors, other_mon)

                  _ ->
                    false
                end

              _ ->
                false
            end
          ),
        proof: ~LEAN"""
        exact RegistryProofs.cancel_shared_owner_keeps_monitor_and_preserves_frame refs backend_refs monitors owners ref bref owner mon_ref owner_refs sibling_ref other_ref other_bref other_owner other_mon requires
        """

    law shared_owner_cancel_keeps_then_demonitors(r1, b1, r2, b2, owner, mon),
      requires: r1 !== r2 and b1 !== b2,
      ensures:
        (
          e1 = %{ref: r1, backend_ref: b1, owner: owner, mon_ref: mon}
          e2 = %{ref: r2, backend_ref: b2, owner: owner, mon_ref: mon}
          {:ok, reg1} = Registry.insert(Registry.new(), r1, b1, owner, mon)
          {:ok, reg2} = Registry.insert(reg1, r2, b2, owner, mon)
          {:ok, c1, action1, reg3} = Registry.cancel(reg2, r1)
          {:ok, c2, action2, reg4} = Registry.cancel(reg3, r2)

          c1 === e1 and action1 === :keep_monitor and
            Registry.lookup_by_ref(reg3, r1) === :error and
            Registry.lookup_by_backend_ref(reg3, b1) === :error and
            Registry.lookup_by_ref(reg3, r2) === {:ok, e2} and
            Registry.lookup_by_backend_ref(reg3, b2) === {:ok, e2} and
            Registry.monitor_for_owner(reg3, owner) === {:ok, mon} and
            Registry.cancel(reg3, r1) === :error and
            c2 === e2 and action2 === :demonitor and
            reg4 === Registry.new() and
            Registry.cancel(reg4, r2) === :error
        ),
      proof: ~LEAN"""
      exact RegistryProofs.shared_owner_cancel_keeps_then_demonitors r1 b1 r2 b2 owner mon requires
      """

    law owner_down_cleans_owner_and_preserves_other(r1, b1, r2, b2, o1, m1, r3, b3, o2, m2),
      requires:
        r1 !== r2 and r1 !== r3 and r2 !== r3 and
          b1 !== b2 and b1 !== b3 and b2 !== b3 and
          o1 !== o2 and m1 !== m2,
      ensures:
        (
          e1 = %{ref: r1, backend_ref: b1, owner: o1, mon_ref: m1}
          e2 = %{ref: r2, backend_ref: b2, owner: o1, mon_ref: m1}
          e3 = %{ref: r3, backend_ref: b3, owner: o2, mon_ref: m2}
          {:ok, reg1} = Registry.insert(Registry.new(), r1, b1, o1, m1)
          {:ok, reg2} = Registry.insert(reg1, r2, b2, o1, m1)
          {:ok, reg3} = Registry.insert(reg2, r3, b3, o2, m2)
          {removed, reg4} = Registry.owner_down(reg3, m1)

          removed === [e1, e2] and
            Registry.lookup_by_ref(reg4, r1) === :error and
            Registry.lookup_by_ref(reg4, r2) === :error and
            Registry.lookup_by_backend_ref(reg4, b1) === :error and
            Registry.lookup_by_backend_ref(reg4, b2) === :error and
            Registry.monitor_for_owner(reg4, o1) === :error and
            Map.fetch(reg4.monitors, m1) === :error and
            Registry.lookup_by_ref(reg4, r3) === {:ok, e3} and
            Registry.lookup_by_backend_ref(reg4, b3) === {:ok, e3} and
            Registry.monitor_for_owner(reg4, o2) === {:ok, m2} and
            Registry.cancel(reg4, r1) === :error and
            Registry.cancel(reg4, r2) === :error and
            Registry.owner_down(reg4, m1) === {[], reg4}
        ),
      proof: ~LEAN"""
      exact RegistryProofs.owner_down_cleans_owner_and_preserves_other r1 b1 r2 b2 o1 m1 r3 b3 o2 m2 requires
      """

    law owner_down_unknown_is_noop(refs, backend_refs, monitors, owners, mon_ref),
      requires:
        is_map(refs) and is_map(backend_refs) and is_map(monitors) and is_map(owners) and
          not Map.has_key?(monitors, mon_ref),
      ensures:
        (
          reg = %Registry{
            backend_refs: backend_refs,
            monitors: monitors,
            owners: owners,
            refs: refs
          }

          Registry.owner_down(reg, mon_ref) === {[], reg}
        ),
      proof: ~LEAN"""
      exact RegistryProofs.owner_down_unknown_is_noop refs backend_refs monitors owners mon_ref requires
      """

    law owner_down_general_clears_all_listed_refs(
          refs,
          backend_refs,
          monitors,
          owners,
          mon_ref,
          owner,
          owner_refs,
          target_ref,
          target_bref,
          other_ref,
          other_bref,
          other_owner
        ),
        requires:
          is_map(refs) and is_map(backend_refs) and is_map(monitors) and is_map(owners) and
            Zeroconf.RegistryLawsTest.valid_owner_entries?(owner_refs, refs) and
            Map.fetch(monitors, mon_ref) === {:ok, {owner, owner_refs}} and
            Zeroconf.RegistryLawsTest.mem_exact?(owner_refs, target_ref) and
            Zeroconf.RegistryLawsTest.owner_has_bref?(owner_refs, refs, target_bref) and
            not Zeroconf.RegistryLawsTest.mem_exact?(owner_refs, other_ref) and
            not Zeroconf.RegistryLawsTest.owner_has_bref?(owner_refs, refs, other_bref) and
            (case Map.fetch(backend_refs, other_bref) do
               {:ok, r} -> not Zeroconf.RegistryLawsTest.mem_exact?(owner_refs, r)
               :error -> true
             end) and
            other_owner !== owner,
        ensures:
          (
            reg = %Registry{
              backend_refs: backend_refs,
              monitors: monitors,
              owners: owners,
              refs: refs
            }

            {_removed, next} = Registry.owner_down(reg, mon_ref)

            Registry.lookup_by_ref(next, target_ref) === :error and
              Registry.lookup_by_backend_ref(next, target_bref) === :error and
              Map.fetch(next.backend_refs, target_bref) === :error and
              Registry.lookup_by_ref(next, other_ref) === Registry.lookup_by_ref(reg, other_ref) and
              Registry.lookup_by_backend_ref(next, other_bref) ===
                Registry.lookup_by_backend_ref(reg, other_bref) and
              Registry.monitor_for_owner(next, owner) === :error and
              Registry.monitor_for_owner(next, other_owner) ===
                Registry.monitor_for_owner(reg, other_owner) and
              Map.fetch(next.monitors, mon_ref) === :error and
              Registry.owner_down(next, mon_ref) === {[], next}
          ),
        proof: ~LEAN"""
        exact RegistryProofs.owner_down_general_clears_all_listed_refs refs backend_refs monitors owners mon_ref owner owner_refs target_ref target_bref other_ref other_bref other_owner requires
        """
  end
end
