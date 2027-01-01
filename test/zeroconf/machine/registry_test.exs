defmodule Zeroconf.Machine.RegistryTest do
  use ExUnit.Case, async: true

  alias Zeroconf.Machine.Registry

  defp assert_invariants(reg) do
    # 1. refs <-> backend_refs bijection
    assert map_size(reg.refs) == map_size(reg.backend_refs)

    for {ref, entry} <- reg.refs do
      assert entry.ref === ref
      assert Map.fetch(reg.backend_refs, entry.backend_ref) === {:ok, ref}
      assert Map.fetch(reg.owners, entry.owner) === {:ok, entry.mon_ref}
      assert {:ok, {owner, owner_refs}} = Map.fetch(reg.monitors, entry.mon_ref)
      assert owner === entry.owner
      assert ref in owner_refs
    end

    for {bref, ref} <- reg.backend_refs do
      assert {:ok, entry} = Map.fetch(reg.refs, ref)
      assert entry.backend_ref === bref
    end

    # 2. owners <-> monitors bijection
    assert map_size(reg.owners) == map_size(reg.monitors)

    for {owner, mon_ref} <- reg.owners do
      assert {:ok, {^owner, owner_refs}} = Map.fetch(reg.monitors, mon_ref)
      assert owner_refs != []
      assert length(owner_refs) == length(Enum.uniq(owner_refs))
    end

    for {mon_ref, {owner, owner_refs}} <- reg.monitors do
      assert Map.fetch(reg.owners, owner) === {:ok, mon_ref}
      assert owner_refs != []

      for ref <- owner_refs do
        assert {:ok, entry} = Map.fetch(reg.refs, ref)
        assert entry.owner === owner
        assert entry.mon_ref === mon_ref
      end
    end
  end

  describe "lifecycle and lookups" do
    test "empty registry starts empty and returns :error on lookups and cancel" do
      reg = Registry.new()
      assert Registry.empty?(reg)
      assert Registry.size(reg) == 0
      assert :error == Registry.lookup_by_ref(reg, :r1)
      assert :error == Registry.lookup_by_backend_ref(reg, :b1)
      assert :error == Registry.monitor_for_owner(reg, :p1)
      assert :error == Registry.cancel(reg, :r1)
      assert {[], ^reg} = Registry.owner_down(reg, :m1)
      assert_invariants(reg)
    end

    test "inserts, looks up, and cancels a single handle with :demonitor" do
      {:ok, reg} = Registry.insert(Registry.new(), :r1, :b1, :owner1, :m1)
      assert_invariants(reg)
      refute Registry.empty?(reg)
      assert Registry.size(reg) == 1

      expected = %{ref: :r1, backend_ref: :b1, owner: :owner1, mon_ref: :m1}
      assert {:ok, ^expected} = Registry.lookup_by_ref(reg, :r1)
      assert {:ok, ^expected} = Registry.lookup_by_backend_ref(reg, :b1)
      assert {:ok, :m1} = Registry.monitor_for_owner(reg, :owner1)

      assert {:ok, ^expected, :demonitor, reg2} = Registry.cancel(reg, :r1)
      assert_invariants(reg2)
      assert Registry.empty?(reg2)
      assert :error == Registry.lookup_by_ref(reg2, :r1)
      assert :error == Registry.lookup_by_backend_ref(reg2, :b1)
      assert :error == Registry.monitor_for_owner(reg2, :owner1)
      assert :error == Registry.cancel(reg2, :r1)
    end

    test "shares one monitor across multiple handles of the same owner" do
      reg0 = Registry.new()
      {:ok, reg1} = Registry.insert(reg0, :r1, :b1, :owner1, :m1)
      assert {:ok, :m1} = Registry.monitor_for_owner(reg1, :owner1)

      {:ok, reg2} = Registry.insert(reg1, :r2, :b2, :owner1, :m1)
      assert_invariants(reg2)
      assert Registry.size(reg2) == 2

      # Cancelling first handle keeps monitor alive
      assert {:ok, %{ref: :r1}, :keep_monitor, reg3} = Registry.cancel(reg2, :r1)
      assert_invariants(reg3)
      assert Registry.size(reg3) == 1
      assert :error == Registry.lookup_by_ref(reg3, :r1)
      assert :error == Registry.lookup_by_backend_ref(reg3, :b1)
      assert {:ok, :m1} = Registry.monitor_for_owner(reg3, :owner1)
      assert {:ok, %{ref: :r2, backend_ref: :b2}} = Registry.lookup_by_ref(reg3, :r2)

      # Cancelling last handle demonitors
      assert {:ok, %{ref: :r2}, :demonitor, reg4} = Registry.cancel(reg3, :r2)
      assert_invariants(reg4)
      assert Registry.empty?(reg4)
      assert :error == Registry.monitor_for_owner(reg4, :owner1)
    end

    test "owner_down tears down all handles for the exited owner and preserves other owners" do
      {:ok, reg} = Registry.insert(Registry.new(), :r1, :b1, :owner1, :m1)
      {:ok, reg} = Registry.insert(reg, :r2, :b2, :owner1, :m1)
      {:ok, reg} = Registry.insert(reg, :r3, :b3, :owner2, :m2)
      assert_invariants(reg)

      {removed, reg2} = Registry.owner_down(reg, :m1)
      assert_invariants(reg2)

      assert removed == [
               %{ref: :r1, backend_ref: :b1, owner: :owner1, mon_ref: :m1},
               %{ref: :r2, backend_ref: :b2, owner: :owner1, mon_ref: :m1}
             ]

      assert Registry.size(reg2) == 1
      assert :error == Registry.lookup_by_ref(reg2, :r1)
      assert :error == Registry.lookup_by_ref(reg2, :r2)
      assert :error == Registry.lookup_by_backend_ref(reg2, :b1)
      assert :error == Registry.lookup_by_backend_ref(reg2, :b2)
      assert :error == Registry.monitor_for_owner(reg2, :owner1)

      assert {:ok, %{ref: :r3, backend_ref: :b3, owner: :owner2, mon_ref: :m2}} =
               Registry.lookup_by_ref(reg2, :r3)

      assert {:ok, :m2} = Registry.monitor_for_owner(reg2, :owner2)

      # Subsequent cancel or owner_down for already-cleaned owner is idempotent
      assert :error == Registry.cancel(reg2, :r1)
      assert {[], ^reg2} = Registry.owner_down(reg2, :m1)
    end

    test "rejects duplicate refs, duplicate backend_refs, duplicate monitors, and monitor mismatches" do
      {:ok, reg} = Registry.insert(Registry.new(), :r1, :b1, :owner1, :m1)

      assert {:error, :duplicate_ref} == Registry.insert(reg, :r1, :b2, :owner2, :m2)
      assert {:error, :duplicate_backend_ref} == Registry.insert(reg, :r2, :b1, :owner2, :m2)
      assert {:error, :duplicate_monitor} == Registry.insert(reg, :r2, :b2, :owner2, :m1)
      assert {:error, :monitor_mismatch} == Registry.insert(reg, :r2, :b2, :owner1, :m2)
      assert_invariants(reg)
    end
  end
end
