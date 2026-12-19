module IndexMetadata {
  // ZeroTagged is DB 0 "{1}idx"; OnePlain is DB 1 "idx".
  type Index = ZeroTagged | OnePlain
  // Bare is "{1}idx"; Escaped is "{0}{1}idx".
  type Key = Bare | Escaped

  type Build = Legacy | Checked | Canonical | Main
             | AcceptOnly | KeepAlias | RepairLive | RepairAll
  type Route = Restart | FullSyncDisk | FullSyncSocket | Peer | Replica | Aof | AofOnReplica
  type ErrorPolicy = Ignore | PanicReplica | PanicAll | SkipAof
                   | SkipAofPanicReplica | SkipAofPanicAll
  type Generation = BeforeCutover | AfterCutover
  type Payload = Live(Index) | BareDelete | NamedDelete(Index)
  type Evidence = NoProof | OriginPredecessor(Index) | OriginDbZero | PriorPeerOwner(Index)
  type Outcome = Idle | Applied | Rejected | Exited | Retry
               | CallbackAbort | NeedsRecovery | OldGeneration | OldRevision

  type Record = { key: Key, payload: Payload, revision: int }
  type Incoming = { record: Record, evidence: Evidence, commonHistory: bool }
  type Transfer = {
    records: List[Incoming],
    snapshotIndexes: Set[Index],
    snapshotUnresolved: Set[Index],
    snapshotPendingDeletes: Set[Record],
    unrelated: bool,
    generation: Generation,
    compatibleFloor: bool,
  }
  type Receiver = {
    build: Build,
    generation: Generation,
    entries: Key -> Record,
    indexes: Set[Index],
    stamped: Set[Index],
    unresolved: Set[Index],
    pendingDeletes: Set[Record],
    unrelated: bool,
    outcome: Outcome,
    disk: List[Transfer],
    deleteObservation: List[(Index, Set[Index])],
  }

  pure val indexes = Set(ZeroTagged, OnePlain)
  pure val builds = Set(Legacy, Checked, Canonical, Main,
                       AcceptOnly, KeepAlias, RepairLive, RepairAll)
  pure val routes = Set(Restart, FullSyncDisk, FullSyncSocket, Peer, Replica, Aof, AofOnReplica)
  pure val policies = Set(Ignore, PanicReplica, PanicAll, SkipAof, SkipAofPanicReplica, SkipAofPanicAll)
  pure val evidenceOptions = Set(NoProof, OriginPredecessor(ZeroTagged),
                                 OriginPredecessor(OnePlain), OriginDbZero)

  pure def currentKey(index: Index): Key = if (index == ZeroTagged) Escaped else Bare
  pure def decoded(key: Key): Index = if (key == Escaped) ZeroTagged else OnePlain
  pure def writerKey(build: Build, index: Index): Key =
    if (Set(Legacy, Checked).contains(build)) Bare else currentKey(index)

  pure def blank(build: Build): Receiver = {
    build: build,
    generation: BeforeCutover,
    entries: Map(),
    indexes: Set(),
    stamped: Set(),
    unresolved: Set(),
    pendingDeletes: Set(),
    unrelated: false,
    outcome: Idle,
    disk: List(),
    deleteObservation: List(),
  }

  pure def input(key: Key, payload: Payload, revision: int): Incoming =
    { record: { key: key, payload: payload, revision: revision },
      evidence: NoProof, commonHistory: true }

  pure def single(entry: Incoming): Transfer = {
    records: List(entry), snapshotIndexes: Set(), snapshotUnresolved: Set(),
    snapshotPendingDeletes: Set(), unrelated: false,
    generation: BeforeCutover, compatibleFloor: true,
  }

  pure def writtenLive(build: Build, index: Index): Incoming =
    input(writerKey(build, index), Live(index), 0)

  pure def writtenDelete(build: Build, generation: Generation, index: Index): Incoming =
    input(writerKey(build, index),
      if (build == RepairAll and generation == AfterCutover) NamedDelete(index)
      else BareDelete, 1)

  pure def isSnapshot(route: Route): bool =
    Set(Restart, FullSyncDisk, FullSyncSocket).contains(route)

  pure def isAof(route: Route): bool = Set(Aof, AofOnReplica).contains(route)

  pure def isLive(payload: Payload): bool = match payload {
    | Live(_) => true
    | _ => false
  }

  pure def acceptsOldKey(record: Record, index: Index): bool =
    record.key == currentKey(index) or record.key == writerKey(Legacy, index)

  pure def acceptsRecord(build: Build, record: Record): bool = match record.payload {
    | BareDelete => true
    | NamedDelete(index) => build != RepairAll or record.key == currentKey(index)
    | Live(index) =>
        if (build == Legacy) true
        else if (Set(AcceptOnly, KeepAlias, RepairLive, RepairAll).contains(build))
          acceptsOldKey(record, index)
        else record.key == writerKey(build, index)
  }

  pure def reject(route: Route, policy: ErrorPolicy): Outcome =
    if (Set(Restart, FullSyncDisk).contains(route)) Exited
    else if (route == FullSyncSocket) Retry
    else if (route == Replica and Set(PanicReplica, PanicAll, SkipAofPanicReplica, SkipAofPanicAll).contains(policy)) Exited
    else if (isAof(route) and Set(PanicAll, SkipAofPanicAll).contains(policy)) Exited
    else Rejected

  pure def failure(r: Receiver, route: Route, policy: ErrorPolicy): Receiver =
    if (isAof(route) and Set(SkipAof, SkipAofPanicReplica, SkipAofPanicAll).contains(policy))
      { ...r, outcome: Applied }
    else { ...r, outcome: reject(route, policy) }

  pure def candidates(key: Key): Set[Index] =
    if (key == Bare) indexes else Set(ZeroTagged)

  pure def provedDelete(entry: Incoming): Set[Index] = match entry.evidence {
    | NoProof => Set()
    | PriorPeerOwner(_) => Set()
    | OriginDbZero => if (entry.record.key == Bare) Set(ZeroTagged) else Set()
    | OriginPredecessor(index) => candidates(entry.record.key).intersect(Set(index))
  }

  pure def earlierOwners(evidence: Evidence): Set[Index] = match evidence {
    | OriginPredecessor(index) => Set(index)
    | PriorPeerOwner(index) => Set(index)
    | _ => Set()
  }

  pure def typedRecord(record: Record, index: Index): Record =
    { ...record, key: currentKey(index), payload: NamedDelete(index) }

  pure def resolvesLive(build: Build): bool = Set(RepairLive, RepairAll).contains(build)

  // Historical peer merge compares versions. On equal versions this abstraction
  // gives live content precedence over a deletion, and has no schema fingerprints.
  pure def wins(build: Build, route: Route, incoming: Record, previous: Record): bool =
    if (build != RepairAll and route != Peer) true
    else incoming.revision > previous.revision
      or (incoming.revision == previous.revision
          and isLive(incoming.payload) and not(isLive(previous.payload)))

  pure def store(r: Receiver, record: Record): Receiver =
    { ...r, entries: r.entries.put(record.key, record) }

  pure def hasAofCallbacks(build: Build): bool =
    Set(Main, AcceptOnly, RepairLive, RepairAll).contains(build)

  pure def appliesCallback(r: Receiver, route: Route): bool =
    not(isSnapshot(route)) and (route != Aof or hasAofCallbacks(r.build))

  pure def stamp(r: Receiver, record: Record): Receiver = {
    val targets =
      if (r.build == KeepAlias or r.build == RepairAll) match record.payload {
        | Live(index) => Set(index)
        | _ => Set()
      }
      else Set(decoded(record.key))
    { ...r, stamped: r.stamped.union(targets.intersect(r.indexes)) }
  }

  pure def applyLive(r: Receiver, route: Route, policy: ErrorPolicy,
                     record: Record, index: Index): Receiver =
    if (isSnapshot(route)) stamp(store(r, record), record)
    else if (not(appliesCallback(r, route))) store(r, record)
    else {
      val target =
        if (r.build == KeepAlias or resolvesLive(r.build)) index else decoded(record.key)
      val removed = r.indexes.exclude(Set(target))
      if (removed.contains(index)) failure({ ...r, indexes: removed }, route, policy)
      else if (target != index)
        { ...r, indexes: removed.union(Set(index)), outcome: CallbackAbort }
      else store({ ...r, indexes: removed.union(Set(index)) }, record)
    }

  pure def applyDelete(r: Receiver, route: Route, record: Record): Receiver =
    if (isSnapshot(route)) stamp(store(r, record), record)
    else if (not(appliesCallback(r, route))) store(r, record)
    else {
      val target =
        if (r.build == RepairAll) match record.payload {
          | NamedDelete(index) => Set(index)
          | _ => Set()
        }
        else if (r.build == KeepAlias)
          if (not(r.entries.keys().contains(record.key))) Set()
          else match r.entries.get(record.key).payload {
            | Live(index) => Set(index)
            | _ => Set()
          }
        else Set(decoded(record.key))
      store({ ...r, indexes: r.indexes.exclude(target) }, record)
    }

  pure def applyResolved(r: Receiver, route: Route, policy: ErrorPolicy,
                         entry: Incoming, record: Record, identity: Index): Receiver = {
    val pending =
      if (r.build == RepairAll and entry.record.key == Bare and isLive(record.payload))
        r.unresolved.union(earlierOwners(entry.evidence).exclude(Set(identity)))
      else r.unresolved
    val withPending = { ...r, unresolved: pending }
    if (r.build == RepairAll and pending.contains(identity) and not(isSnapshot(route)))
      { ...withPending, outcome: NeedsRecovery }
    else if (r.build == RepairAll and r.generation == BeforeCutover and not(entry.commonHistory)
            and r.entries.keys().contains(record.key) and r.entries.get(record.key) != record)
      { ...withPending, unresolved: pending.union(Set(identity)), outcome: NeedsRecovery }
    else if (r.entries.keys().contains(record.key)
            and not(wins(r.build, route, record, r.entries.get(record.key)))) {
      if (r.build == RepairAll and (route == Replica or isAof(route))
          and record != r.entries.get(record.key)) { ...withPending, outcome: OldRevision }
      else withPending
    }
    else match record.payload {
      | Live(index) => applyLive(withPending, route, policy, record, index)
      | _ => applyDelete(withPending, route, record)
    }
  }

  pure def applyEntry(r: Receiver, route: Route, policy: ErrorPolicy, entry: Incoming): Receiver = {
    val record = entry.record
    if (r.build == RepairAll and record.payload == BareDelete) {
      val proved = provedDelete(entry)
      if (proved.size() == 0)
        { ...r, unresolved: r.unresolved.union(candidates(record.key)),
          pendingDeletes: r.pendingDeletes.union(Set(record)), outcome: NeedsRecovery }
      else if (proved.contains(ZeroTagged))
        applyResolved(r, route, policy, entry, typedRecord(record, ZeroTagged), ZeroTagged)
      else applyResolved(r, route, policy, entry, typedRecord(record, OnePlain), OnePlain)
    } else match record.payload {
      | Live(index) =>
          applyResolved(r, route, policy, entry,
            if (resolvesLive(r.build)) { ...record, key: currentKey(index) } else record, index)
      | NamedDelete(index) => applyResolved(r, route, policy, entry, record, index)
      | BareDelete => applyResolved(r, route, policy, entry, record, decoded(record.key))
    }
  }

  pure def liveInMap(r: Receiver): Set[Index] =
    r.entries.keys().fold(Set(), (live, key) => match r.entries.get(key).payload {
      | Live(index) => live.union(Set(index))
      | _ => live
    })

  pure def group(r: Receiver, route: Route, policy: ErrorPolicy, transfer: Transfer): Receiver = {
    val initial =
      if (isSnapshot(route)) {
        ...blank(r.build),
        generation: r.generation,
        indexes: transfer.snapshotIndexes,
        unresolved: if (r.build == RepairAll) r.unresolved.union(transfer.snapshotUnresolved) else Set(),
        pendingDeletes: if (r.build == RepairAll) r.pendingDeletes.union(transfer.snapshotPendingDeletes) else Set(),
        outcome: Applied,
        disk: r.disk,
      } else { ...r, outcome: Applied }
    val result = transfer.records.foldl(initial, (current, entry) =>
      if (Set(Applied, NeedsRecovery).contains(current.outcome))
        applyEntry(current, route, policy, entry)
      else current)
    if (Set(Applied, NeedsRecovery).contains(result.outcome)) {
      val pending =
        if (r.build == RepairAll and isSnapshot(route)) {
          val metadataIndexes = liveInMap(result)
          result.unresolved.union(result.indexes.exclude(metadataIndexes))
            .union(metadataIndexes.exclude(result.indexes))
        } else result.unresolved
      { ...result, unresolved: pending, unrelated: initial.unrelated or transfer.unrelated,
        outcome: if (pending.size() == 0) Applied else NeedsRecovery }
    }
    else if (route == Peer) { ...result, entries: r.entries }
    else result
  }

  pure def receive(profile: Receiver, route: Route, policy: ErrorPolicy, transfer: Transfer): Receiver = {
    val initial = { ...profile, deleteObservation: List() }
    if (initial.outcome == Retry and not(isSnapshot(route))) initial
    else if (initial.build == RepairAll and initial.generation != transfer.generation)
      { ...initial, outcome: OldGeneration }
    else {
      val r = if (Set(Restart, FullSyncDisk).contains(route))
        { ...initial, disk: List(transfer) } else initial
      if ((isSnapshot(route) or route == Peer) and not(transfer.compatibleFloor))
        failure(r, route, policy)
      else if (transfer.records.select(entry =>
        not(acceptsRecord(r.build, entry.record))
          or (r.build == RepairAll and r.generation == AfterCutover and entry.record.payload == BareDelete)
      ).length() != 0) failure(r, route, policy)
      else group(r, route, policy, transfer)
    }
  }

  pure def transferOf(r: Receiver, selected: Set[Key]): Transfer = {
    val records = List(Bare, Escaped).foldl(List(), (items, key) =>
      if (selected.contains(key))
        items.append({ record: r.entries.get(key), evidence: NoProof, commonHistory: false })
      else items)
    { records: records, snapshotIndexes: r.indexes, snapshotUnresolved: r.unresolved,
      snapshotPendingDeletes: r.pendingDeletes,
      unrelated: r.unrelated,
      generation: r.generation, compatibleFloor: true }
  }

  pure def save(r: Receiver): Transfer =
    transferOf(r, if (r.build == RepairAll or r.unrelated
                     or r.entries.keys().exists(key => isLive(r.entries.get(key).payload)))
      r.entries.keys() else Set())

  pure def fetch(r: Receiver): Transfer = transferOf(r, r.entries.keys())

  pure def mayExport(r: Receiver, target: Build): bool =
    r.build != RepairAll or target == RepairAll
      or (r.generation == BeforeCutover and r.entries.keys().size() == 0
          and r.unresolved.size() == 0)

  pure def mayPromote(r: Receiver, everyoneReady: bool): bool =
    r.build != RepairAll
      or (everyoneReady and r.unresolved.size() == 0
          and Set(Idle, Applied).contains(r.outcome))

  pure def mayRestartAs(r: Receiver, target: Build): bool =
    target == RepairAll or (r.generation == BeforeCutover and r.unresolved.size() == 0
      and (r.disk.length() == 0 or (r.disk.head().snapshotUnresolved.size() == 0
        and (r.build != RepairAll or r.disk.head().records.select(entry =>
          not(acceptsRecord(target, entry.record))).length() == 0))))

  pure def replacement(r: Receiver, target: Build): Receiver =
    if (not(mayRestartAs(r, target))) r
    else {
      val restarting = { ...blank(target), generation: r.generation,
        unresolved: r.unresolved, pendingDeletes: r.pendingDeletes }
      if (r.disk.length() == 0)
        if (r.generation == AfterCutover) { ...restarting, outcome: Retry }
        else if (r.unresolved.size() != 0) { ...restarting, outcome: NeedsRecovery }
        else restarting
      else receive(restarting, Restart, Ignore, r.disk.head())
    }

  pure def activate(r: Receiver, authority: Set[Index]): Receiver = {
    val newEntries = indexes.mapBy(index =>
      if (authority.contains(index))
        writtenLive(RepairAll, index).record
      else writtenDelete(RepairAll, AfterCutover, index).record)
    val installed = { ...r, generation: AfterCutover, indexes: authority,
      entries: Set(Bare, Escaped).mapBy(key => newEntries.get(decoded(key))),
      stamped: authority, unresolved: Set(), pendingDeletes: Set(),
      outcome: Applied, deleteObservation: List() }
    { ...installed, disk: List(save(installed)) }
  }

  pure def manualDelete(r: Receiver, chosen: Index): Receiver = {
    val key = currentKey(chosen)
    val revision = if (r.entries.keys().contains(key)) r.entries.get(key).revision + 1 else 1
    val pending = r.unresolved.exclude(Set(chosen))
    { ...store(r, { key: key, revision: revision, payload: NamedDelete(chosen) }),
      indexes: r.indexes.exclude(Set(chosen)), stamped: r.stamped.exclude(Set(chosen)),
      unresolved: pending, deleteObservation: List(),
      pendingDeletes: if (pending.size() == 0) Set() else r.pendingDeletes,
      outcome: if (pending.size() == 0) Applied else NeedsRecovery }
  }

  var receiver: Receiver

  action setup(build: Build): bool = receiver' = blank(build)

  action init = {
    nondet build = builds.oneOf()
    setup(build)
  }

  action deliver(route: Route, policy: ErrorPolicy, transfer: Transfer): bool = all {
    not(Set(Exited, CallbackAbort).contains(receiver.outcome)),
    receiver' = receive(receiver, route, policy, transfer),
  }

  // The author's intended index is visible to the checker, outside receive().
  action deliverDelete(route: Route, policy: ErrorPolicy, transfer: Transfer, intended: Index): bool = all {
    not(Set(Exited, CallbackAbort).contains(receiver.outcome)),
    receiver' = {
      ...receive(receiver, route, policy, transfer),
      deleteObservation: if (isSnapshot(route)) List() else List((intended, receiver.indexes)),
    },
  }

  action restartAs(target: Build): bool = all {
    mayRestartAs(receiver, target),
    receiver' = replacement(receiver, target),
  }

  action adoptTrustedSnapshot(transfer: Transfer, authorized: bool): bool = all {
    receiver.build == RepairAll,
    receiver.generation == BeforeCutover,
    transfer.generation == AfterCutover,
    authorized,
    receiver' = receive({ ...blank(RepairAll), generation: AfterCutover }, Restart, Ignore, transfer),
  }

  action saveToDisk: bool = all {
    not(Set(Exited, CallbackAbort, Retry).contains(receiver.outcome)),
    receiver' = { ...receiver, disk: List(save(receiver)) },
  }

  action cutover(everyoneCompatible: bool, authoritative: bool, authority: Set[Index]): bool = all {
    receiver.build == RepairAll,
    receiver.generation == BeforeCutover,
    everyoneCompatible,
    authoritative,
    receiver' = activate(receiver, authority),
  }

  action operatorDelete(index: Index, stillCurrent: bool, everyoneCompatible: bool): bool = all {
    receiver.build == RepairAll,
    receiver.generation == AfterCutover,
    receiver.unresolved.contains(index),
    not(Set(Exited, CallbackAbort, Retry).contains(receiver.outcome)),
    stillCurrent,
    everyoneCompatible,
    receiver' = manualDelete(receiver, index),
  }

  action liveStep = {
    nondet source = builds.oneOf()
    nondet index = indexes.oneOf()
    nondet route = routes.oneOf()
    nondet policy = policies.oneOf()
    nondet epoch = Set(BeforeCutover, AfterCutover).oneOf()
    nondet floor = Set(true, false).oneOf()
    nondet commonHistory = Set(true, false).oneOf()
    nondet revision = 0.to(2).oneOf()
    val live = writtenLive(source, index)
    val wire = { ...single({ ...live, record: { ...live.record, revision: revision },
        commonHistory: commonHistory }),
      snapshotIndexes: Set(index),
      generation: if (source == RepairAll) epoch else BeforeCutover,
      compatibleFloor: floor,
    }
    any {
      deliver(route, policy, wire),
      deliver(Peer, policy, { ...wire, unrelated: true }),
    }
  }

  action deleteStep = {
    nondet source = builds.oneOf()
    nondet index = indexes.oneOf()
    nondet route = routes.oneOf()
    nondet policy = policies.oneOf()
    nondet proofOffered = evidenceOptions.oneOf()
    nondet epoch = Set(BeforeCutover, AfterCutover).oneOf()
    nondet revision = 0.to(2).oneOf()
    val drop = writtenDelete(source, epoch, index)
    val direct = Set(Replica, Aof, AofOnReplica).contains(route)
    val evidence = if ((direct and proofOffered == OriginPredecessor(index))
                      or (index == ZeroTagged and proofOffered == OriginDbZero))
      proofOffered else NoProof
    deliverDelete(route, policy, { ...single({ ...drop, evidence: evidence,
        record: { ...drop.record, revision: revision } }),
      generation: if (source == RepairAll) epoch else BeforeCutover }, index)
  }

  action step = any {
    liveStep,
    deleteStep,
    deliver(Peer, Ignore, {
      ...single(writtenLive(Main, ZeroTagged)),
      records: List(writtenLive(Main, ZeroTagged), writtenLive(Legacy, ZeroTagged)),
      unrelated: true,
    }),
    { nondet target = builds.oneOf(); restartAs(target) },
    saveToDisk,
    { nondet authority = indexes.powerset().oneOf(); cutover(true, true, authority) },
    { nondet index = indexes.oneOf(); operatorDelete(index, true, true) },
  }

  val canonicalMap = receiver.build != RepairAll or receiver.entries.keys().forall(key =>
    match receiver.entries.get(key).payload {
      | Live(index) => key == currentKey(index)
      | NamedDelete(index) => key == currentKey(index)
      | BareDelete => false
    })

  val postCutoverVersion = receiver.generation != AfterCutover or receiver.build == RepairAll
  val unresolvedBlocksPromotion = receiver.unresolved.size() == 0 or not(mayPromote(receiver, true))
  val repairDoesNotAbortCallback = receiver.build != RepairAll or receiver.outcome != CallbackAbort
  val recoveredCatalogueMatches =
    receiver.build != RepairAll or receiver.outcome != Applied or receiver.indexes == liveInMap(receiver)
  val noUnrelatedDelete =
    receiver.build != RepairAll or receiver.deleteObservation.length() == 0 or {
      val (intended, before) = receiver.deleteObservation.head()
      before.exclude(Set(intended)) == receiver.indexes.exclude(Set(intended))
    }
  val pendingDeletesKeepRecoveryOpen = receiver.pendingDeletes.size() == 0
    or receiver.unresolved.size() != 0
  val safety = canonicalMap and postCutoverVersion and unresolvedBlocksPromotion
    and repairDoesNotAbortCallback and recoveredCatalogueMatches and noUnrelatedDelete
    and pendingDeletesKeepRecoveryOpen

  val callbackAbortSeen = receiver.outcome == CallbackAbort
  val diskExitSeen = receiver.outcome == Exited
  val socketRetrySeen = receiver.outcome == Retry
  val unresolvedSeen = receiver.unresolved.size() != 0
  val activeSeen = receiver.generation == AfterCutover
  val staleGenerationSeen = receiver.outcome == OldGeneration
}

module MetadataPair {
  import IndexMetadata.*

  type Pair = {
    primary: Receiver,
    follower: Receiver,
    stream: List[Transfer],
    observedBareOwner: Set[Index],
  }

  var pair: Pair

  pure def primaryCanWrite(s: Pair): bool =
    not(Set(Exited, CallbackAbort, Retry).contains(s.primary.outcome))
      and (s.primary.build != RepairAll
        or (s.primary.generation == AfterCutover and s.follower.build == RepairAll
          and s.primary.unresolved.size() == 0))

  pure def localRecord(node: Receiver, index: Index, deleting: bool): Record = {
    val key = writerKey(node.build, index)
    val revision = if (node.entries.keys().contains(key)) node.entries.get(key).revision + 1 else 0
    val entry = if (deleting) writtenDelete(node.build, node.generation, index)
      else writtenLive(node.build, index)
    { ...entry.record, revision: revision }
  }

  pure def changePrimary(s: Pair, index: Index, deleting: bool): Pair = {
    val record = localRecord(s.primary, index, deleting)
    val primary = {
      ...store(s.primary, record),
      indexes: if (deleting) s.primary.indexes.exclude(Set(index)) else s.primary.indexes.union(Set(index)),
      outcome: Applied,
    }
    val wire = { ...single({ record: record, evidence: NoProof, commonHistory: true }),
      generation: primary.generation }
    { ...s, primary: primary, stream: s.stream.append(wire) }
  }

  action startPair(writer: Build, reader: Build): bool =
    pair' = { primary: blank(writer), follower: blank(reader), stream: List(), observedBareOwner: Set() }

  action writeIndex(index: Index, deleting: bool): bool = {
    val key = writerKey(pair.primary.build, index)
    val liveEntryExists = pair.primary.entries.keys().contains(key)
      and isLive(pair.primary.entries.get(key).payload)
    all {
      primaryCanWrite(pair),
      pair.stream.length() < 3,
      if (deleting) liveEntryExists and pair.primary.indexes.contains(index) else not(liveEntryExists),
      pair' = changePrimary(pair, index, deleting),
    }
  }

  pure def observePeer(s: Pair): Pair = {
    val incoming = fetch(s.primary)
    val records = incoming.records.foldl(List(), (batch, entry) =>
      if (entry.record.key == Bare and s.observedBareOwner.size() == 1)
        batch.append({ ...entry, evidence: PriorPeerOwner(
          if (s.observedBareOwner.contains(ZeroTagged)) ZeroTagged else OnePlain) })
      else batch.append(entry))
    val follower = receive(s.follower, Peer, Ignore, { ...incoming, records: records })
    val owner =
      if (s.primary.entries.keys().contains(Bare))
        match s.primary.entries.get(Bare).payload {
          | Live(index) => Set(index)
          | _ => s.observedBareOwner
        }
      else s.observedBareOwner
    { ...s, follower: follower, observedBareOwner: owner }
  }

  action fetchPeer: bool = all {
    mayExport(pair.primary, pair.follower.build),
    not(Set(Exited, CallbackAbort, Retry).contains(pair.primary.outcome)),
    not(Set(Exited, CallbackAbort, Retry).contains(pair.follower.outcome)),
    pair' = observePeer(pair),
  }

  action replayNext: bool = all {
    pair.stream.length() > 0,
    not(Set(Exited, CallbackAbort, Retry).contains(pair.follower.outcome)),
    (pair.stream.head().generation == BeforeCutover or pair.follower.build == RepairAll),
    pair' = { ...pair, stream: pair.stream.tail(),
      follower: receive(pair.follower, Replica, Ignore, pair.stream.head()) },
  }

  action fullSync(route: Route): bool = all {
    Set(FullSyncDisk, FullSyncSocket).contains(route),
    mayExport(pair.primary, pair.follower.build),
    not(Set(Exited, CallbackAbort, Retry).contains(pair.primary.outcome)),
    not(Set(Exited, CallbackAbort).contains(pair.follower.outcome)),
    pair' = { ...pair, follower: receive(pair.follower, route, Ignore, save(pair.primary)),
      stream: List() },
  }

  action restartFollower(target: Build): bool = all {
    mayRestartAs(pair.follower, target),
    pair' = { ...pair, follower: replacement(pair.follower, target) },
  }

  action savePrimary: bool = all {
    not(Set(Exited, CallbackAbort, Retry).contains(pair.primary.outcome)),
    pair' = { ...pair, primary: { ...pair.primary, disk: List(save(pair.primary)) } },
  }

  action restartPrimary(target: Build): bool = all {
    mayRestartAs(pair.primary, target),
    pair' = { ...pair, primary: replacement(pair.primary, target) },
  }

  action cutoverPair(authoritative: bool, catalog: Set[Index]): bool = all {
    authoritative,
    pair.primary.build == RepairAll,
    pair.follower.build == RepairAll,
    pair.primary.generation == BeforeCutover,
    pair.follower.generation == BeforeCutover,
    not(Set(Exited, CallbackAbort, Retry).contains(pair.primary.outcome)),
    not(Set(Exited, CallbackAbort, Retry).contains(pair.follower.outcome)),
    pair' = { ...pair, primary: activate(pair.primary, catalog),
      follower: activate(pair.follower, catalog), observedBareOwner: Set() },
  }

  action promoteFollower: bool = all {
    pair.stream.length() == 0,
    not(Set(Exited, CallbackAbort, Retry).contains(pair.follower.outcome)),
    mayPromote(pair.follower, pair.primary.build == RepairAll and pair.primary.unresolved.size() == 0),
    pair' = { ...pair, primary: pair.follower, follower: pair.primary, observedBareOwner: Set() },
  }

  action initPair = {
    nondet writer = builds.oneOf()
    nondet reader = builds.oneOf()
    startPair(writer, reader)
  }

  action stepPair = any {
    { nondet index = indexes.oneOf(); nondet deleting = Set(true, false).oneOf(); writeIndex(index, deleting) },
    fetchPeer,
    replayNext,
    fullSync(FullSyncDisk),
    fullSync(FullSyncSocket),
    promoteFollower,
    savePrimary,
    { nondet target = builds.oneOf(); restartPrimary(target) },
    { nondet target = builds.oneOf(); restartFollower(target) },
    { nondet catalog = indexes.powerset().oneOf(); cutoverPair(true, catalog) },
  }

  val pairedGeneration =
    pair.primary.generation == pair.follower.generation
    and (pair.primary.generation == BeforeCutover
         or (pair.primary.build == RepairAll and pair.follower.build == RepairAll))
}
