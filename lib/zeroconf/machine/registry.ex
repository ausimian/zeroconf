defmodule Zeroconf.Machine.Registry do
  @moduledoc """
  Pure ownership table mapping `{ref, backend_ref, owner, mon_ref}` handles
  with shared per-owner monitoring.

  ## Monitor Sharing Invariant

  Each distinct `owner` process holds at most one active process monitor
  (`mon_ref`), shared across all handles owned by that process:

    1. `refs` ↔ `backend_refs` is a 1-to-1 bijection:
       `refs[r] = %{ref: r, backend_ref: b, ...}` iff `backend_refs[b] = r`.
    2. `owners` ↔ `monitors` is a 1-to-1 bijection:
       `owners[o] = m` iff `monitors[m] = {o, owner_refs}` with `owner_refs != []`.
    3. Every entry `%{ref: r, owner: o, mon_ref: m}` in `refs` has `owners[o] = m`
       and `r` listed in `monitors[m]`, and conversely every `r` listed in
       `monitors[m]` is present in `refs` with matching `owner` and `mon_ref`.

  Callers check `monitor_for_owner/2` before creating a new process monitor,
  demonitor when `cancel/2` returns `:demonitor` (last handle for an owner),
  and invoke `owner_down/2` on `:DOWN` to atomically tear down every handle
  owned by the exited process.
  """

  @type entry :: %{
          ref: term(),
          backend_ref: term(),
          owner: term(),
          mon_ref: term()
        }

  @type insert_error ::
          :duplicate_ref
          | :duplicate_backend_ref
          | :duplicate_monitor
          | :monitor_mismatch
          | :invalid_state

  @type monitor_action :: :keep_monitor | :demonitor

  @type t :: %__MODULE__{
          refs: %{optional(term()) => entry()},
          backend_refs: %{optional(term()) => term()},
          monitors: %{optional(term()) => {term(), [term()]}},
          owners: %{optional(term()) => term()}
        }

  defstruct refs: %{},
            backend_refs: %{},
            monitors: %{},
            owners: %{}

  @doc """
  Creates an empty ownership registry.
  """
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Returns the number of active handles in the registry.
  """
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{refs: refs}), do: map_size(refs)

  @doc """
  Returns `true` when no handles are tracked.
  """
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{refs: refs}), do: map_size(refs) == 0

  @doc """
  Looks up the active monitor reference for `owner`, if that owner already
  holds at least one handle.
  """
  @spec monitor_for_owner(t(), term()) :: {:ok, term()} | :error
  def monitor_for_owner(%__MODULE__{owners: owners}, owner) do
    Map.fetch(owners, owner)
  end

  @doc """
  Looks up an entry by its public handle `ref`.
  """
  @spec lookup_by_ref(t(), term()) :: {:ok, entry()} | :error
  def lookup_by_ref(%__MODULE__{refs: refs}, ref) do
    Map.fetch(refs, ref)
  end

  @doc """
  Looks up an entry by its backend handle `backend_ref`.
  """
  @spec lookup_by_backend_ref(t(), term()) :: {:ok, entry()} | :error
  def lookup_by_backend_ref(%__MODULE__{refs: refs, backend_refs: backend_refs}, backend_ref) do
    case Map.fetch(backend_refs, backend_ref) do
      {:ok, ref} -> Map.fetch(refs, ref)
      :error -> :error
    end
  end

  @doc """
  Inserts a new handle `{ref, backend_ref, owner, mon_ref}` into the registry.

  When `owner` already has an active monitor, `mon_ref` must equal that existing
  monitor reference; otherwise `mon_ref` must not already belong to another owner.
  """
  @spec insert(t(), term(), term(), term(), term()) :: {:ok, t()} | {:error, insert_error()}
  def insert(
        %__MODULE__{refs: refs, backend_refs: backend_refs} = reg,
        ref,
        backend_ref,
        owner,
        mon_ref
      ) do
    cond do
      Map.has_key?(refs, ref) ->
        {:error, :duplicate_ref}

      Map.has_key?(backend_refs, backend_ref) ->
        {:error, :duplicate_backend_ref}

      true ->
        insert_with_monitor(reg, ref, backend_ref, owner, mon_ref)
    end
  end

  @doc """
  Removes the handle identified by `ref`.

  Returns `{:ok, entry, :demonitor, next_registry}` if `ref` was the last
  remaining handle for `entry.owner`, `{:ok, entry, :keep_monitor, next_registry}`
  if the owner still holds other handles, or `:error` if `ref` is unknown.
  """
  @spec cancel(t(), term()) :: {:ok, entry(), monitor_action(), t()} | :error
  def cancel(
        %__MODULE__{refs: refs, backend_refs: backend_refs, monitors: monitors, owners: owners} =
          reg,
        ref
      ) do
    case :maps.take(ref, refs) do
      :error ->
        :error

      {%{backend_ref: backend_ref, owner: owner, mon_ref: mon_ref} = entry, next_refs} ->
        next_backend_refs = Map.delete(backend_refs, backend_ref)

        {action, next_monitors, next_owners} =
          remove_owner_ref(monitors, owners, mon_ref, owner, ref)

        {:ok, entry, action,
         %{
           reg
           | refs: next_refs,
             backend_refs: next_backend_refs,
             monitors: next_monitors,
             owners: next_owners
         }}
    end
  end

  @doc """
  Removes all handles associated with an exited owner's `mon_ref`.

  Returns `{removed_entries, next_registry}` with entries ordered from oldest
  to newest insertion. Calling `owner_down/2` for an unknown or already-removed
  `mon_ref` is an idempotent no-op returning `{[], reg}`.
  """
  @spec owner_down(t(), term()) :: {[entry()], t()}
  def owner_down(
        %__MODULE__{refs: refs, backend_refs: backend_refs, monitors: monitors, owners: owners} =
          reg,
        mon_ref
      ) do
    case :maps.take(mon_ref, monitors) do
      :error ->
        {[], reg}

      {{owner, owner_refs}, next_monitors} ->
        next_owners = Map.delete(owners, owner)
        {entries, next_refs, next_backend_refs} = pop_refs(owner_refs, refs, backend_refs, [])

        {entries,
         %{
           reg
           | refs: next_refs,
             backend_refs: next_backend_refs,
             monitors: next_monitors,
             owners: next_owners
         }}
    end
  end

  defp insert_with_monitor(
         %__MODULE__{refs: refs, backend_refs: backend_refs, monitors: monitors, owners: owners} =
           reg,
         ref,
         backend_ref,
         owner,
         mon_ref
       ) do
    case Map.fetch(owners, owner) do
      {:ok, existing_mon} when existing_mon === mon_ref ->
        insert_existing_owner(reg, ref, backend_ref, owner, mon_ref)

      {:ok, _other_mon} ->
        {:error, :monitor_mismatch}

      :error ->
        if Map.has_key?(monitors, mon_ref) do
          {:error, :duplicate_monitor}
        else
          entry = %{ref: ref, backend_ref: backend_ref, owner: owner, mon_ref: mon_ref}

          {:ok,
           %{
             reg
             | refs: Map.put(refs, ref, entry),
               backend_refs: Map.put(backend_refs, backend_ref, ref),
               monitors: Map.put(monitors, mon_ref, {owner, [ref]}),
               owners: Map.put(owners, owner, mon_ref)
           }}
        end
    end
  end

  defp insert_existing_owner(
         %__MODULE__{refs: refs, backend_refs: backend_refs, monitors: monitors} = reg,
         ref,
         backend_ref,
         owner,
         mon_ref
       ) do
    case Map.fetch(monitors, mon_ref) do
      {:ok, {mon_owner, owner_refs}} when mon_owner === owner ->
        entry = %{ref: ref, backend_ref: backend_ref, owner: owner, mon_ref: mon_ref}

        {:ok,
         %{
           reg
           | refs: Map.put(refs, ref, entry),
             backend_refs: Map.put(backend_refs, backend_ref, ref),
             monitors: Map.put(monitors, mon_ref, {owner, [ref | owner_refs]})
         }}

      _ ->
        {:error, :invalid_state}
    end
  end

  defp remove_owner_ref(monitors, owners, mon_ref, owner, ref) do
    case Map.fetch(monitors, mon_ref) do
      {:ok, {mon_owner, owner_refs}} when mon_owner === owner ->
        case delete_ref(owner_refs, ref) do
          [] ->
            {:demonitor, Map.delete(monitors, mon_ref), Map.delete(owners, owner)}

          remaining ->
            {:keep_monitor, Map.put(monitors, mon_ref, {owner, remaining}), owners}
        end

      _ ->
        {:keep_monitor, monitors, owners}
    end
  end

  defp delete_ref([], _ref), do: []
  defp delete_ref([head | rest], ref) when head === ref, do: delete_ref(rest, ref)
  defp delete_ref([head | rest], ref), do: [head | delete_ref(rest, ref)]

  defp pop_refs([], refs, backend_refs, acc) do
    {acc, refs, backend_refs}
  end

  defp pop_refs([ref | rest], refs, backend_refs, acc) do
    case :maps.take(ref, refs) do
      {%{backend_ref: backend_ref} = entry, next_refs} ->
        pop_refs(rest, next_refs, Map.delete(backend_refs, backend_ref), [entry | acc])

      :error ->
        pop_refs(rest, refs, backend_refs, acc)
    end
  end
end
