module IndexMetadataTest {
  import IndexMetadata.* from "./IndexMetadata"

  pure def liveTransfer(build: Build, index: Index): Transfer =
    { ...single(writtenLive(build, index)), snapshotIndexes: Set(index) }

  pure val oldZero = liveTransfer(Legacy, ZeroTagged)
  pure val newZero = liveTransfer(Main, ZeroTagged)
  pure val plain = liveTransfer(Main, OnePlain)
  pure val oldDelete = single(writtenDelete(Legacy, BeforeCutover, ZeroTagged))
  pure val oldBatch = { ...oldZero, unrelated: true }
  pure val higherOldBatch = { ...single(input(Bare, Live(ZeroTagged), 1)), unrelated: true }

  pure def expectedRejection(route: Route): Outcome = match route {
    | Restart => Exited
    | FullSyncDisk => Exited
    | FullSyncSocket => Retry
    | _ => Rejected
  }

  // Every writer/reader/route/index combination, from an empty receiver.
  run liveMatrixTest = builds.forall(writer => builds.forall(reader =>
    routes.forall(route => indexes.forall(index => {
      val transfer = liveTransfer(writer, index)
      val observed = receive(blank(reader), route, Ignore, transfer)
      val bareZero = index == ZeroTagged and Set(Legacy, Checked).contains(writer)
      val rejects =
        index == ZeroTagged and
        ((reader == Checked and not(bareZero))
          or (Set(Canonical, Main).contains(reader) and bareZero))
      val skipsCallback = route == Aof and Set(Legacy, Checked, Canonical, KeepAlias).contains(reader)
      val aborts = bareZero and Set(Legacy, Checked, AcceptOnly).contains(reader)
        and not(Set(Restart, FullSyncDisk, FullSyncSocket).contains(route)) and not(skipsCallback)
      if (rejects) observed.outcome == expectedRejection(route) and observed.entries.keys() == Set()
      else if (aborts) observed.outcome == CallbackAbort
      else observed.outcome == Applied and
        observed.indexes == (if (skipsCallback) Set() else Set(index))
    }))))

  // Control cases for all routes and engine error settings.
  run rejectionPoliciesTest = routes.forall(route => policies.forall(policy => {
    val observed = receive(blank(Main), route, policy, oldZero)
    val expected =
      if (Set(Aof, AofOnReplica).contains(route)
          and Set(SkipAof, SkipAofPanicReplica, SkipAofPanicAll).contains(policy)) Applied
      else if (route == Replica and not(Set(Ignore, SkipAof).contains(policy))) Exited
      else if (Set(Aof, AofOnReplica).contains(route) and policy == PanicAll) Exited
      else expectedRejection(route)
    observed.outcome == expected and observed.entries.keys() == Set() and observed.indexes == Set()
  }))

  run releaseFloorIsIndependentTest = routes.forall(route => {
    val transfer = { ...plain, compatibleFloor: false }
    val observed = receive(blank(Main), route, Ignore, transfer)
    if (Set(Restart, FullSyncDisk, FullSyncSocket, Peer).contains(route))
      observed.outcome == expectedRejection(route)
    else observed.outcome == Applied and observed.indexes == Set(OnePlain)
  })

  run rollbackRejectsNewBackupTest =
    setup(Main)
      .then(deliver(Replica, Ignore, newZero))
      .then(saveToDisk)
      .then(restartAs(Checked))
      .expect(receiver.outcome == Exited)

  run aofCallbackFixIsIndependentTest =
    receive(blank(Canonical), Aof, Ignore, newZero).indexes == Set()
    and receive(blank(Canonical), AofOnReplica, Ignore, newZero).indexes == Set(ZeroTagged)
    and receive(blank(Main), Aof, Ignore, newZero).indexes == Set(ZeroTagged)
    and receive(blank(Main), Aof, Ignore, oldZero).outcome == Rejected

  run oldAofRdbBaseBlocksCommandReplayTest =
    setup(Main)
      .then(deliver(Restart, Ignore, oldZero))
      .expect(receiver.outcome == Exited)
      .then(deliver(Aof, Ignore, plain).fail())

  run repairedAofBaseAllowsCommandsTest =
    setup(RepairAll)
      .then(deliver(Restart, Ignore, oldZero))
      .then(deliver(Aof, Ignore, plain))
      .expect(receiver.outcome == Applied and receiver.indexes == indexes)

  run rejectingBatchPreservesUnrelatedTest =
    setup(Main)
      .then(deliver(Replica, Ignore, plain))
      .then(deliver(Peer, Ignore, oldBatch))
      .expect(receiver.outcome == Rejected and not(receiver.unrelated)
        and receiver.indexes == Set(OnePlain) and receiver.entries.keys() == Set(Bare))

  run acceptingWithoutRekeyStillAbortsTest =
    setup(AcceptOnly)
      .then(deliver(Replica, Ignore, plain))
      .then(deliver(Peer, Ignore, higherOldBatch))
      .expect(receiver.outcome == CallbackAbort and receiver.indexes == Set(ZeroTagged))

  run acceptingWithoutRekeyCanRemoveWrongIndexAndErrorTest =
    setup(AcceptOnly)
      .then(deliver(Replica, Ignore, newZero))
      .then(deliver(Replica, Ignore, plain))
      .then(deliver(Peer, Ignore, higherOldBatch))
      .expect(receiver.outcome == Rejected and receiver.indexes == Set(ZeroTagged)
        and receiver.entries.keys() == Set(Bare, Escaped))

  run restoreUsesSchemaThenStampsByKeyTest = {
    val snapshot = { ...oldZero, snapshotIndexes: indexes }
    val old = receive(blank(Checked), Restart, Ignore, snapshot)
    val permissive = receive(blank(AcceptOnly), Restart, Ignore, snapshot)
    val fixed = receive(blank(RepairLive), Restart, Ignore, snapshot)
    all {
      old.outcome == Applied and old.indexes == indexes and old.stamped == Set(OnePlain),
      permissive.outcome == Applied and permissive.stamped == Set(OnePlain),
      fixed.outcome == Applied and fixed.indexes == indexes and fixed.stamped == Set(ZeroTagged),
      fixed.entries.keys() == Set(Escaped),
    }
  }

  run normalizeAndRepeatTest =
    setup(RepairAll)
      .then(deliver(Replica, Ignore, plain))
      .then(deliver(Peer, Ignore, oldBatch))
      .then(deliver(Peer, Ignore, newZero))
      .then(deliver(Peer, Ignore, oldBatch))
      .expect(receiver.outcome == Applied and receiver.indexes == indexes and receiver.unrelated
        and receiver.entries.keys() == Set(Bare, Escaped)
        and receiver.entries.get(Bare).payload == Live(OnePlain)
        and receiver.entries.get(Escaped).payload == Live(ZeroTagged))

  run diskRoundTripTest =
    setup(RepairAll)
      .then(deliver(Restart, Ignore, oldZero))
      .then(saveToDisk)
      .then(restartAs(RepairAll))
      .expect(receiver.outcome == Applied and receiver.indexes == Set(ZeroTagged)
        and receiver.stamped == Set(ZeroTagged) and receiver.entries.keys() == Set(Escaped))

  run failedStartupLeavesOldFileForRepairTest =
    setup(Main)
      .then(deliver(Restart, Ignore, oldZero))
      .expect(receiver.outcome == Exited and receiver.disk == List(oldZero))
      .then(restartAs(Main))
      .expect(receiver.outcome == Exited and receiver.disk == List(oldZero))
      .then(restartAs(RepairAll))
      .expect(receiver.outcome == Applied and receiver.indexes == Set(ZeroTagged))

  run disklessRejectWaitsForSuccessfulRetryTest =
    setup(Main)
      .then(deliver(FullSyncSocket, Ignore, oldZero))
      .then(deliver(Peer, Ignore, { ...plain, unrelated: true }))
      .expect(receiver.outcome == Retry and not(receiver.unrelated))
      .then(deliver(FullSyncSocket, Ignore, newZero))
      .expect(receiver.outcome == Applied and receiver.indexes == Set(ZeroTagged))

  run failedDiskSyncLeavesIncompatibleFileTest =
    setup(Main)
      .then(deliver(FullSyncDisk, Ignore, oldZero))
      .expect(receiver.outcome == Exited and receiver.disk == List(oldZero))
      .then(restartAs(Main))
      .expect(receiver.outcome == Exited)

  run snapshotDisagreementRequiresRecoveryTest =
    setup(RepairAll)
      .then(deliver(Restart, Ignore, { ...oldZero, snapshotIndexes: indexes }))
      .expect(receiver.outcome == NeedsRecovery and receiver.indexes == indexes
        and receiver.unresolved == Set(OnePlain) and not(mayPromote(receiver, true)))

  run keepingAliasesLeavesLiveEntryAfterDeleteTest =
    setup(KeepAlias)
      .then(deliver(Replica, Ignore, oldZero))
      .then(deliver(Replica, Ignore, newZero))
      .then(deliver(Peer, Ignore, oldDelete))
      .expect(receiver.indexes == Set() and receiver.entries.get(Escaped).payload == Live(ZeroTagged))

  run liveRepairStillDeletesWrongIndexTest =
    setup(RepairLive)
      .then(deliver(Peer, Ignore, oldZero))
      .then(deliver(Peer, Ignore, plain))
      .then(deliver(Peer, Ignore, oldDelete))
      .expect(receiver.indexes == Set(ZeroTagged))

  run oldDeletesAreIndistinguishableTest =
    writtenDelete(Legacy, BeforeCutover, ZeroTagged) ==
      writtenDelete(Legacy, BeforeCutover, OnePlain)

  run escapedKeyAndDbZeroDoNotProveIdentityTest =
    setup(RepairAll)
      .then(deliver(Replica, Ignore, newZero))
      .then(deliver(Replica, Ignore, single({
        ...input(Escaped, BareDelete, 1), evidence: OriginDbZero,
      })))
      .expect(receiver.outcome == NeedsRecovery and receiver.indexes == Set(ZeroTagged))

  // Exercise every build/route combination for historical and explicit
  // deletes with both possible targets present in the receiver fixture.
  run deleteMatrixTest = builds.forall(writer => builds.forall(reader =>
    routes.forall(route => indexes.forall(intended => Set(BeforeCutover, AfterCutover).forall(epoch => {
      val dropped = writtenDelete(writer, epoch, intended)
      val retained = indexes.exclude(Set(intended))
      val transfer = {
        ...single(dropped),
        snapshotIndexes: retained,
        generation: epoch,
      }
      val initial = { ...blank(reader), indexes: indexes }
      val observed = receive(initial, route, Ignore, transfer)
      val snapshot = Set(Restart, FullSyncDisk, FullSyncSocket).contains(route)
      val noRuntime = (route == Aof and Set(Legacy, Checked, Canonical, KeepAlias).contains(reader))
        or reader == KeepAlias
      val legacyKey = if (Set(Legacy, Checked).contains(writer) or intended == OnePlain)
        OnePlain else ZeroTagged
      if (reader == RepairAll and epoch == AfterCutover)
        observed.outcome == OldGeneration and observed.indexes == indexes
      else if (reader == RepairAll)
        observed.outcome == NeedsRecovery and observed.indexes == (if (snapshot) retained else indexes)
      else observed.outcome == Applied and
        observed.indexes == (if (snapshot) retained
          else if (noRuntime) indexes
          else indexes.exclude(Set(legacyKey)))
    })))))

  run unresolvedDeleteSurvivesRestartTest =
    setup(RepairAll)
      .then(deliver(Replica, Ignore, oldZero))
      .then(deliver(Replica, Ignore, plain))
      .then(deliver(Peer, Ignore, { ...oldDelete, unrelated: true }))
      .then(saveToDisk)
      .then(restartAs(RepairAll))
      .expect(receiver.outcome == NeedsRecovery and receiver.indexes == indexes
        and receiver.entries.keys() == Set(Bare, Escaped)
        and receiver.pendingDeletes == Set(oldDelete.records.head().record)
        and receiver.unresolved == indexes and receiver.unrelated
        and not(mayPromote(receiver, true)))
      .then(deliver(Peer, Ignore, oldBatch))
      .expect(receiver.outcome == NeedsRecovery and receiver.unresolved == indexes)

  run unresolvedDeleteBlocksDowngradeBeforeCutoverTest =
    setup(RepairAll)
      .then(deliver(Replica, Ignore, oldZero))
      .then(deliver(Peer, Ignore, oldDelete))
      .then(saveToDisk)
      .then(restartAs(Main).fail())

  run unresolvedDeleteRemainsAfterUnsavedRestartTest =
    setup(RepairAll)
      .then(deliver(Restart, Ignore, oldZero))
      .then(deliver(Peer, Ignore, oldDelete))
      .then(restartAs(RepairAll))
      .expect(receiver.unresolved == indexes and receiver.indexes == Set(ZeroTagged)
        and receiver.outcome == NeedsRecovery
        and receiver.pendingDeletes == Set(oldDelete.records.head().record))

  run proofFromOriginTargetsOneIndexTest =
    setup(RepairAll)
      .then(deliver(Replica, Ignore, oldZero))
      .then(deliver(Replica, Ignore, plain))
      .then(deliver(Aof, Ignore, single({
        ...oldDelete.records.head(), evidence: OriginPredecessor(ZeroTagged),
      })))
      .expect(receiver.outcome == Applied and receiver.indexes == Set(OnePlain)
        and receiver.entries.get(Escaped).payload == NamedDelete(ZeroTagged))

  run relayDoesNotSupplyOriginProofTest = {
    val sender = receive(blank(Legacy), Peer, Ignore, oldDelete)
    val relay = fetch(sender)
    val receiving = receive(blank(RepairAll), Replica, Ignore, oldZero)
    val observed = receive(receiving, Aof, Ignore, relay)
    all {
      relay.records.head().evidence == NoProof,
      observed.outcome == NeedsRecovery,
      observed.indexes == Set(ZeroTagged),
    }
  }

  run lateFetchHasNoTombstoneTest =
    setup(RepairAll)
      .then(deliver(Peer, Ignore, oldZero))
      .then(deliver(Peer, Ignore, { ...single({
        ...input(Bare, Live(OnePlain), 2), evidence: PriorPeerOwner(ZeroTagged),
      }), unrelated: true }))
      .expect(receiver.outcome == NeedsRecovery and receiver.indexes == indexes
        and receiver.unresolved == Set(ZeroTagged) and receiver.unrelated)

  run foreignRevisionCannotReplaceCanonicalEntryTest =
    setup(RepairAll)
      .then(deliver(Replica, Ignore, newZero))
      .then(deliver(Peer, Ignore, single({ ...input(Bare, Live(ZeroTagged), 10), commonHistory: false })))
      .expect(receiver.outcome == NeedsRecovery and receiver.unresolved == Set(ZeroTagged)
        and receiver.entries.get(Escaped).revision == 0)

  run beforeCutoverFencesStrictReaderTest =
    setup(RepairAll)
      .then(deliver(Restart, Ignore, oldZero))
      .expect(not(mayExport(receiver, Checked)) and mayExport(receiver, RepairAll))
      .expect(not(mayPromote(receiver, false)))
      .then(cutover(true, true, Set(ZeroTagged)))
      .expect(receiver.generation == AfterCutover and receiver.indexes == Set(ZeroTagged))
      .then(restartAs(Checked).fail())

  run incompatibleMembersBlockCutoverTest =
    setup(RepairAll).then(cutover(false, true, Set(ZeroTagged)).fail())

  run unknownInventoryBlocksCutoverTest =
    setup(RepairAll).then(cutover(true, false, Set(ZeroTagged)).fail())

  run namedDeleteSurvivesEmptyCatalogAndOldReplayTest =
    setup(RepairAll)
      .then(cutover(true, true, Set(ZeroTagged)))
      .then(deliver(Replica, Ignore, { ...single(writtenDelete(RepairAll, AfterCutover, ZeroTagged)),
        generation: AfterCutover }))
      .then(saveToDisk)
      .then(restartAs(RepairAll))
      .expect(receiver.indexes == Set() and receiver.entries.get(Escaped).payload == NamedDelete(ZeroTagged))
      .then(deliver(Peer, Ignore, single(input(Bare, Live(ZeroTagged), 10))))
      .expect(receiver.outcome == OldGeneration and receiver.indexes == Set())
      .then(deliver(Replica, Ignore, { ...newZero, generation: AfterCutover }))
      .expect(receiver.outcome == OldRevision and receiver.indexes == Set())

  run authorizedReplacementAdoptsCurrentSnapshotTest =
    setup(RepairAll)
      .then(adoptTrustedSnapshot(save(activate(blank(RepairAll), indexes)), true))
      .expect(receiver.generation == AfterCutover and receiver.indexes == indexes
        and receiver.outcome == Applied)

  run currentSnapshotRequiresAuthorizationTest =
    setup(RepairAll)
      .then(adoptTrustedSnapshot(save(activate(blank(RepairAll), indexes)), false).fail())

  run namedDeleteTargetsExactIndexOnEveryRouteTest =
    routes.forall(route => indexes.forall(index => policies.forall(policy => {
      val start = activate(blank(RepairAll), indexes)
      val marker = { ...single(writtenDelete(RepairAll, AfterCutover, index)),
        generation: AfterCutover }
      val source = receive(start, Replica, Ignore, marker)
      val wire =
        if (isSnapshot(route)) save(source)
        else if (route == Peer) fetch(source)
        else marker
      val observed = receive(start, route, policy, wire)
      observed.outcome == Applied and observed.indexes == indexes.exclude(Set(index))
        and observed.entries.get(currentKey(index)).payload == NamedDelete(index)
    })))

  run matchingGenerationStillRejectsUntypedDeleteTest =
    setup(RepairAll)
      .then(cutover(true, true, indexes))
      .then(deliver(Replica, Ignore, { ...oldDelete, generation: AfterCutover }))
      .expect(receiver.outcome == Rejected and receiver.indexes == indexes)

  run historicalEmptyCatalogLosesDeleteMarkerTest =
    setup(Main)
      .then(deliver(Replica, Ignore, newZero))
      .then(deliver(Replica, Ignore, single(writtenDelete(Main, BeforeCutover, ZeroTagged))))
      .expect(receiver.indexes == Set() and receiver.entries.keys() == Set(Escaped))
      .then(saveToDisk)
      .then(restartAs(Main))
      .expect(receiver.entries.keys() == Set())

  run repairRequiresCurrentConfirmationTest =
    { receiver' = { ...blank(RepairAll), generation: AfterCutover,
        indexes: indexes, unresolved: indexes } }
      .then(operatorDelete(ZeroTagged, false, true).fail())

  run confirmedRepairTargetsOneIndexTest =
    { receiver' = { ...blank(RepairAll), generation: AfterCutover,
        indexes: indexes, unresolved: indexes } }
      .then(operatorDelete(ZeroTagged, true, true))
      .expect(receiver.indexes == Set(OnePlain) and receiver.unresolved == Set(OnePlain)
        and receiver.entries.get(Escaped).payload == NamedDelete(ZeroTagged))
      .then(operatorDelete(ZeroTagged, true, true).fail())
}

module MetadataPairTest {
  import IndexMetadata.* from "./IndexMetadata"
  import MetadataPair.* from "./IndexMetadata"

  run oldPrimaryAndUpgradedReceiverTest =
    startPair(Legacy, Main)
      .then(writeIndex(ZeroTagged, false))
      .expect(pair.primary.indexes == Set(ZeroTagged))
      .then(fetchPeer)
      .expect(pair.follower.outcome == Rejected)
      .then(restartFollower(RepairAll))
      .then(fetchPeer)
      .expect(pair.follower.indexes == Set(ZeroTagged) and pair.follower.entries.keys() == Set(Escaped))

  run oldPrimaryDeletesDuringMixedModeTest =
    startPair(Legacy, RepairAll)
      .then(writeIndex(ZeroTagged, false))
      .then(replayNext)
      .then(writeIndex(ZeroTagged, true))
      .then(replayNext)
      .expect(pair.primary.indexes == Set() and pair.follower.indexes == Set(ZeroTagged)
        and pair.follower.unresolved == indexes)
      .then(promoteFollower.fail())

  run fullSyncFromOldPrimaryTest =
    startPair(Legacy, Main)
      .then(writeIndex(ZeroTagged, false))
      .then(fullSync(FullSyncSocket))
      .expect(pair.follower.outcome == Retry)
      .then(restartFollower(RepairAll))
      .then(fullSync(FullSyncSocket))
      .expect(pair.follower.outcome == Applied and pair.follower.indexes == Set(ZeroTagged))

  run latePeerFetchObservesRawKeyReuseTest =
    startPair(Legacy, RepairAll)
      .then(writeIndex(ZeroTagged, false))
      .then(fetchPeer)
      .then(writeIndex(ZeroTagged, true))
      .then(writeIndex(OnePlain, false))
      .then(fetchPeer)
      .expect(pair.primary.indexes == Set(OnePlain) and pair.follower.indexes == indexes
        and pair.follower.unresolved == Set(ZeroTagged))

  run mixedPairCannotCutOverTest =
    startPair(RepairAll, Checked).then(cutoverPair(true, indexes).fail())

  run oldPairUpgradesAndDropsQueuedOldUpdateTest =
    startPair(Legacy, Legacy)
      .then(writeIndex(ZeroTagged, false))
      .then(savePrimary)
      .then(restartFollower(RepairAll))
      .then(restartPrimary(RepairAll))
      .then(cutoverPair(true, Set(ZeroTagged)))
      .then(replayNext)
      .expect(pair.follower.outcome == OldGeneration
        and pair.follower.indexes == Set(ZeroTagged) and pair.stream.length() == 0)

  run upgradedPairCanCreateAndDeleteTest =
    startPair(RepairAll, RepairAll)
      .then(cutoverPair(true, Set()))
      .then(writeIndex(ZeroTagged, false))
      .then(replayNext)
      .then(writeIndex(OnePlain, false))
      .then(replayNext)
      .then(writeIndex(ZeroTagged, true))
      .then(replayNext)
      .expect(pairedGeneration and pair.primary.indexes == Set(OnePlain)
        and pair.follower.indexes == Set(OnePlain) and pair.primary.entries == pair.follower.entries)
      .then(promoteFollower)
      .then(writeIndex(OnePlain, true))
      .then(replayNext)
      .expect(pairedGeneration and pair.primary.indexes == Set() and pair.follower.indexes == Set()
        and pair.primary.entries == pair.follower.entries)
}
