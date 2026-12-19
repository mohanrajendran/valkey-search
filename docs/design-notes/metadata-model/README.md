# Index metadata compatibility model

The model follows two indexes. An old writer can give both indexes the key
`{1}idx`. A current writer gives them separate keys.

| Index | Old key | Current key |
|---|---|---|
| Database 0, `{1}idx` | `{1}idx` | `{0}{1}idx` |
| Database 1, `idx` | `{1}idx` | `{1}idx` |

[Quint state machine](IndexMetadata.qnt) · [Checks and example traces](IndexMetadataTest.qnt) · [Design proposal](../coordinator-index-identity.md)

## Which behavior changes in each version

| Model build | What it does |
|---|---|
| `Legacy` | Writes the old key and decodes the incoming key without checking it against the schema. |
| `Checked` | Adds [#1770 (metadata validation)](https://github.com/valkey-io/valkey-search/pull/1770). Compares the incoming key with the old encoder. |
| `Canonical` | Adds [#1746 (index key encoding)](https://github.com/valkey-io/valkey-search/pull/1746). Writes the new key and expects it on input. |
| `Main` | Adds [#1774 (AOF callbacks)](https://github.com/valkey-io/valkey-search/pull/1774). A primary replaying its append-only file also installs accepted schemas. |
| `AcceptOnly` | Tests a possible change that accepts both live keys without rewriting them. |
| `KeepAlias` | Represents the [early two-key design](https://github.com/valkey-io/valkey-search/commit/dddc827aa9a592810ea84b1a0965c6734eb9fd35). Reads live identity from the schema and keeps the received key. Its old-delete callback uses the receiver's previous entry. |
| `RepairLive` | Verifies and rewrites incoming live keys before use. Applies old deletes by decoding their key. |
| `RepairAll` | Also requires evidence for old deletes, carries identity on new deletes, and separates changes made before and after cutover. |

## What happens to an old live entry

This table follows database 0 `{1}idx` written under `{1}idx`.
The callback rows assume the receiving node starts without that index.
If the receiving node already has it, the old callback can remove database 1
`idx` and return an error instead of aborting.

| Reader | Restart or full sync from disk | Direct-socket full sync | Peer fetch or live replica | Primary append-only command replay |
|---|---|---|---|---|
| `Legacy`, `Checked` | Loads the schema. The metadata stamp lookup uses the wrong key. | Same as disk for this input. | The callback can abort. | The metadata entry loads. No schema callback runs. |
| `Canonical`, `Main` | Rejects the file and exits. | Rejects the snapshot. The process can retry. | Rejects the peer batch or replica update. | Rejects the command. |
| `AcceptOnly` | Loads the schema with the same stamp lookup problem. | Same as disk for this input. | The callback can still abort. | The callback can abort. |
| `KeepAlias` | Loads and stamps the schema. Keeps the old key. | Same as disk for this input. | Installs the index. Keeps the old key. | The metadata entry loads. No schema callback runs. |
| `RepairLive`, `RepairAll` before cutover | Loads and stamps the schema under the current key. | Same as disk for this input. | Installs the index under the current key. | Installs the index under the current key. |

The reverse direction also matters. A `Checked` reader rejects a newer
`{0}{1}idx` backup. Its old decoder could read the new key, but the validator
compares the key before the decoder runs.

The table uses the engine's default handling for propagation errors.
The checks also exercise configurations that panic on a rejected replica
or append-only file command and the option to skip an invalid append-only
file command. The live replica route assumes a read-only replica. A callback
abort is a separate failure.
An append-only file that starts with an RDB snapshot must load that snapshot
before replaying commands. A disk-backed full sync installs the received file
before loading it, so the rejected file can fail the next restart too.

[Issue #1837 (old backups rejected)](https://github.com/valkey-io/valkey-search/issues/1837) · [Schema validation and callback](../../../src/schema_manager.cc) · [Receive, load, and apply paths](../../../src/coordinator/metadata_manager.cc)

## What each proposed change prevents

1. **Rewrite verified live keys.** Stops a strict reader from rejecting the
   old key and stops a permissive reader from applying it to the wrong index.
   A second delivery of the same entry uses the same stored key.
2. **Resolve old deletes with evidence.** Bare old deletes of the two indexes
   can have identical keys and revisions. Reading only the local copy cannot
   distinguish those histories. Leave the indexes in place when proof is
   missing. Record the unresolved delete so it survives a restart.
3. **Name the target on new deletes and retain those records.** The intended
   index stays deleted after save and reload, including when it was the last
   live index. Retrying a repair cannot accidentally delete the other index.
4. **Separate old and new generations.** After a verified cutover, refuse
   delayed old updates even if their revisions are higher. Keep incompatible
   readers out of the new generation, including on rollback.

The tests cover a peer that never receives the old delete. An old writer drops
one index and reuses the shared key for the other index before the peer fetches.
The peer can apply the new live entry. It needs separate evidence to settle the
earlier index's state. A peer relay also cannot prove that an earlier schema in
its local replay stream was the original writer's predecessor.

## What the model checks

The model tracks a receiver, each received record, the live indexes and their
metadata stamps, a saved snapshot, unresolved identities, and the current
generation. Writer builds produce records. A saved snapshot keeps its records
when a restart fails. A peer can relay a saved entry without proving its origin.
A peer response has a separate flag for whether an unrelated entry was accepted.

The paired model follows a primary and a receiver through local writes,
ordered replication, peer fetches, full sync, restart, cutover, and promotion.
A pair can remember who owned the shared key at its previous peer fetch.
That observation can flag a missed change but cannot prove a delete.
The old pair upgrades both sides before cutover. A delayed command queued by
the old writer cannot change the new generation.

The direct live matrix exhaustively checks 896 combinations of writer, reader,
route, and index under default error handling. The direct delete matrix checks
1,792 combinations of writer, reader, route, intended index, and generation.
Those are exact checks of the specified inputs. The scripted traces test ordered
sequences such as upgrade, save, restart, delayed replay, cutover, and rollback.
The receiver and paired test modules contain 47 checks in total.
The simulation checks that the repaired map uses one correct key per identity
and that a successful repair agrees with the live index list. It compares an
applied delete with the writer's intended index, which the reader cannot see.
It also checks that unresolved records block promotion, incompatible readers
cannot enter the active new generation, and the repaired callback does not
abort.
Apalache checked all receiver traces up to two transitions and found no
violation. Both model variants passed 1,000 sampled traces of up to 12
transitions. Longer sequences have scripted and sampled coverage.

The Kiro Fable 5.2 review found that the first safety check missed a snapshot
whose live indexes disagreed with the map. It also found that a downgrade
could hide a pending delete. The checks now cover both failures, including
an unknown delete observed after the last saved snapshot. An explicit
authorization is required to install a newer-generation snapshot.

Run these checks from the repository root.

```fish
quint typecheck docs/design-notes/metadata-model/IndexMetadata.qnt
quint test docs/design-notes/metadata-model/IndexMetadataTest.qnt --main IndexMetadataTest --seed 1837
quint test docs/design-notes/metadata-model/IndexMetadataTest.qnt --main MetadataPairTest --seed 1837
quint run docs/design-notes/metadata-model/IndexMetadata.qnt --max-samples 1000 --max-steps 12 --seed 1837 --invariant safety
quint run docs/design-notes/metadata-model/IndexMetadata.qnt --main MetadataPair --init initPair --step stepPair --max-samples 1000 --max-steps 12 --seed 1837 --invariant pairedGeneration
quint verify docs/design-notes/metadata-model/IndexMetadata.qnt --max-steps 2 --invariant safety
```

This scope covers the two keys above and the coordinator-enabled path. It abstracts
engine file serialization, ties between different schemas for the same index,
simultaneous writes on multiple primaries, and the implementation of verified
history and a durable cutover. The history of unresolved deletes is durable
control state in the model. A production implementation must supply that
durability. The peer receive model starts after gossip selects a peer map, and
the snapshot floor represents the outer RDB version check. Deriving and
comparing all map header fields belongs to
[issue #1450 (metadata header invariants)](https://github.com/valkey-io/valkey-search/issues/1450).
Other tag forms and a database 0 name that literally starts with `{0}{1}` need
a larger key set. A DB 0 hint alone leaves an old delete under `{0}{1}idx`
unresolved. The model does not establish progress when the history of a delete
is unavailable.
