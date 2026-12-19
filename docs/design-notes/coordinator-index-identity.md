# Give coordinator metadata one identity per index

An upgrade should be able to load a backup made before the upgrade.
Older versions saved the index `{1}idx` in database 0 under the key `{1}idx`.
That same key also meant `idx` in database 1.
Newer versions use `{0}{1}idx` for the database 0 index so the two stay separate.
When a newer server sees the old key in a backup, it rejects the whole backup and exits.

The backup already stores the index's database and name.
We use those two fields to recognize the old key and replace it with the correct one as we load.
That keeps old backups usable and preserves the distinction between the two indexes.
[Issue #1837 (old backups rejected)](https://github.com/valkey-io/valkey-search/issues/1837)

## Old deletes can leave an index in memory

When Search drops an index, it leaves a note so a server that missed the drop will not bring the index back.
An old note might say only that `{1}idx` was dropped.
That could mean `{1}idx` in database 0 or `idx` in database 1.
Guessing could remove the wrong index.

New notes should include the database and index name.
Apply an old note when there is evidence of which index it meant.
Otherwise leave both indexes alone until recovery identifies which indexes should exist.
The cost is a possible memory leak. A stale copy of a dropped index can stay in memory until recovery removes it.

## Why the same bug shows up in different places

| Index | Key before the encoding fix | Key today |
|---|---|---|
| DB 0, `{1}idx` | `{1}idx` | `{0}{1}idx` |
| DB 1, `idx` | `{1}idx` | `{1}idx` |

The old key can name two indexes.
The metadata entry for a live index carries a schema with its database and name.
A deletion marker keeps its key and revision, and removes the schema.
[Index schema](../../src/index_schema.proto) · [Metadata entries](../../src/coordinator/coordinator.proto) · [Deletion and encoding](../../src/coordinator/metadata_manager.cc)

[PR #1770 (validate incoming metadata)](https://github.com/valkey-io/valkey-search/pull/1770) made readers compare the received key with what their encoder would write.
[PR #1746 (give DB 0 distinct keys)](https://github.com/valkey-io/valkey-search/pull/1746) changed that encoder.
The same key mismatch makes a peer reject its entire fetch and a live replica reject the individual metadata command.
A rollback to a build between the two PRs can reject the newer key.

An [early revision of the encoding fix](https://github.com/valkey-io/valkey-search/commit/dddc827aa9a592810ea84b1a0965c6734eb9fd35) used the live schema or the previous schema to identify the index.
It kept the old keys and looked up both forms.
That allowed one logical index to remain under two keys.
A model trace ends with equal metadata maps but different live indexes after one node deletes only one key.

## Use one key inside the coordinator

Keep the current `ObjName::Encode()` representation.
Resolve incoming index metadata before any lookup, merge, callback, or RDB stamp restoration.
The resolver returns an index identity with its canonical key, an unresolved legacy deletion, or a validation error.
Both the peer map and the individual replica command use that rule.
The RDB loader uses it before it stages the map.
Runtime callbacks receive the resolved database and name.

```text
ResolveSchemaEntry(raw key, entry, source evidence)
  -> resolved (ObjName, canonical key, live schema or deletion)
   | unresolved legacy deletion (raw key, version, possible identities)
   | validation error
```

| Received entry | Resolution |
|---|---|
| Live schema | Read the database and name from the schema. Accept the exact current key or the exact historical encoding of that identity. Store only the current key. Reject any other mismatch. |
| New deletion marker | Carry the database and name in a separate field. Require the accompanying key to match the current encoding. Keep the marker through save, restore, and relay, even if the last live index was deleted. |
| Old deletion marker with proof | Resolve from an unambiguous encoding, a known historical database restriction, or a proven immediately preceding live entry from the same originating history. |
| Old deletion marker without proof | Keep the raw marker separate from the resolved map. Report a recovery requirement for the possible identities. Do not use it to change a live index or let a conflicting stale update through. |

Use exact comparisons against the supported encodings.
Even a key that starts with `{0}` can be a literal name from an old DB 0 writer.
The receiver's prior local value and the sender's current binary version are insufficient proof of ownership.
Peer fetches can skip transitions, and replicas can receive forwarded peer updates.
An old writer can drop DB 0 `{1}idx` and reuse the same key for DB 1 `idx` before a peer fetches.
The peer then receives a live entry with no deletion marker.
When a known legacy key changes owners, apply the new identity and mark the earlier identity unresolved unless an identified delete or authoritative snapshot accounts for it.
The owner change alone cannot delete the earlier identity.
Allow unrelated entries in a valid peer response to proceed when a deletion remains unresolved.
Record that the affected identities still require synchronization.
[Peer merge and relay](../../src/coordinator/metadata_manager.cc) · [Replica command](../../src/commands/ft_internal_update.cc)

Preserve the live entry's schema and content fingerprint.
When two entries resolve to the same key, compare their revisions only if they share a history.
The old revision counter belonged to a raw key that could change owners.
Treat conflicting entries with uncertain histories as a recovery case.
Recompute the map fingerprint after rewriting keys, and derive the compatibility requirement from the retained entries.
The same candidate state must drive runtime updates and replication.
New senders replicate the committed identity.
Today `FT.INTERNAL_UPDATE` forwards its received arguments.
[Issue #1450 (metadata header invariants)](https://github.com/valkey-io/valkey-search/issues/1450) tracks the shared rules for deriving and publishing that state.

## Restore old data and define the cutover

An RDB snapshot saves live index schemas separately from the coordinator map.
Use those schemas to restore searchable indexes and normalize matching live entries without rebuilding their index data.
Keep unresolved deletion markers available for repair.
The recovered indexes can be served, while affected metadata changes remain fenced until the coordinator has consistent state.
The fence also covers peer imports that touch those identities.
Persist the unresolved markers if a recovered node saves another snapshot before repair.
Treat the fence as a cluster-wide cutover condition that survives a restart or promotion.
Matching fingerprints of the resolved map give no assurance that every node has cleared its unresolved markers.
An ambiguous deletion during append-only file replay needs a recovery error if replay cannot establish the resulting index set.
[RDB sections](../../src/rdb_section.proto) · [Index restore](../../src/schema_manager.cc) · [Metadata restore](../../src/coordinator/metadata_manager.cc)

Ship readers that accept old and new records before activating the new deletion format.
Fence affected metadata writes, exports, and promotions while incompatible readers remain.
The strict build between the two fixes can reject the corrected key even before a writer emits a new deletion marker.
Use a coordinated cutover. Install the same verified index inventory on every participating node.
Associate the installed snapshot with a new metadata generation.
Require that generation on peer fetches, replica updates, and later restores in that deployment.
Reject updates from before the cutover, even if their entry revisions are higher.
An explicit recovery from an older backup can establish a new generation through the same cutover.
A snapshot used for this step must contain the complete intended inventory for the affected indexes.
If no source can establish that inventory, keep the affected changes fenced for operator recovery.
Before activation, designate a rollback build that reads, preserves, and writes the active format after promotion.
Returning to an older incompatible build requires restoring a pre-cutover checkpoint.
Preserve any later metadata changes only through an explicit conversion.
The cutover needs a compatibility signal for the new format that remains set when the catalog contains only deletion markers.
Older binaries can ignore an unknown protobuf field, so field compatibility alone would let them apply the wrong delete.

### Let an operator name the index to remove

Provide an administrator-only recovery command for unresolved legacy deletes.
Show the possible databases and names before applying the repair.
Require the operator to name the exact database and index that should be absent.
Check that the unresolved record still matches the one shown to the operator before accepting the repair.

While ordinary changes are fenced, commit a new deletion marker with that exact identity in the active metadata generation.
Remove the stale index on every participating node and keep the marker so the index stays deleted after restart.
The repair must work even if the stale index has no live coordinator entry.
Today coordinated `FT.DROPINDEX` requires a live entry under the current key.
Use an explicit recovery action so ordinary `FT.DROPINDEX` keeps that behavior.
If the index should still exist and only one node holds a stale copy, refresh that node from a verified snapshot.
[Current drop path](../../src/coordinator/metadata_manager.cc)

The alternative is to preserve both keys and infer deletes from each receiver's copy.
That leaves the two-key failure in the original model and depends on every receiver observing the same predecessor.
A scoped snapshot-only repair can address startup sooner, but the same resolver should own peer and replica input when those paths are added.
Keep general schema validation in [issue #1771 (validate complete schemas)](https://github.com/valkey-io/valkey-search/issues/1771).

## Quint reassessment

The original `NumericTagRollout` model is still useful for testing the early compatibility design.
All eight scripted tests passed.
A run with seed `1837` sampled 5,000 traces of up to 15 steps over the two colliding identities.
It reached recovery, a stale index after a drop, removal of the wrong index, and a missing index.
The model's `safety` check found no violation in that run.
That check covers a modeled fixed node's crash and recovery, while the catalog failures are separate witnesses.
The archived gate model passed three reader-version tests and one test that expects a crash when only the version gate is present.

The model's `Fixed` node represents the early two-key revision.
It does not represent the strict entry check on current main.
`deliver` fetches one key at a time, so it cannot show a failed fetch blocking an unrelated entry in the same map.
`replace` starts with an empty node, so it cannot show an upgrade rejecting its own RDB.
The model also lacks ordered replica and append-only file replay, unknown deletion records from a relay, and downgrade.
The sampled results establish behavior in the model within its bounds.

Extend the model before implementing the format change.
Represent an unordered peer fetch as a map and ordered replay as a stream.
Add separate reader profiles for the old encoder, the old encoder with strict validation, current main, and the proposed reader.
Keep the intended delete identity in the test oracle when the actual message omits it.
Promote the following cases to checks that fail when the same bug returns.

| Case | Required result |
|---|---|
| Restore old RDB, then save and restore again | DB 0 `{1}idx` remains searchable, under one coordinator key. |
| Peer fetch with old DB 0 `{1}idx` and unrelated `orders`, local DB 1 `idx` | All three indexes are present. Repeating the fetch changes nothing. |
| Drop and reuse an old key, then fetch late | The fetch contains only the new live entry. Apply that entry to its own identity and keep the earlier identity unresolved until recovery supplies its outcome. |
| Replay a legacy delete via its originating stream or via a relay | Use predecessor evidence only when it proves which index was deleted. An unresolved delete leaves both indexes unchanged and keeps its fence after restart or promotion. |
| Delete either index after cutover, including the last live index | The other index stays intact when present. Save and restore retain the new marker so a delayed update cannot recreate the deleted index. |

Test operator recovery with both candidate indexes present and one stale index missing its live coordinator entry.
The repair removes only the explicitly chosen index, preserves the other index, and is safe to retry.

Run the current source against real cross-version RDB files, replica streams, and peer batches before declaring the proposal implemented.
The model gives the operation sequences and expected outcomes for those tests.
