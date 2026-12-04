## Events reach the host through `poll`: payload shape, order, lifetime, the
## single-consumer rule, the wake handle and the event-queue overflow. Built with
## `-d:ffiPollMode` (see the .cfg beside this file), which is the mode where the
## library hands its messages out instead of calling the host.

import std/[atomics, locks, monotimes, os, strutils]
import unittest2
import results
import ffi
import ffi/ffi_wake
import ./helpers, ./host_wait

type TestPollLib = object

type MessageSentBody* {.ffi.} = object
  requestId*: string
  messageHash*: string

type LatchPayload* {.ffi.} = object
  iter*: int

template withPool(ctxIdent: untyped, body: untyped) =
  var pool: FFIContextPool[TestPollLib]
  let ctxIdent = pool.createFFIContext().valueOr:
    check false
    return
  defer:
    discard pool.destroyFFIContext(ctxIdent)
  body

registerReqFFI(EmitCborEventRequest, lib: ptr TestPollLib):
  proc(): Future[Result[string, string]] {.async.} =
    dispatchFFIEventCbor(
      "message_sent", MessageSentBody(requestId: "req-1", messageHash: "0xdeadbeef")
    )
    return ok("emitted")

registerReqFFI(EmitRawBytesEventRequest, lib: ptr TestPollLib):
  proc(): Future[Result[string, string]] {.async.} =
    dispatchFFIEvent("raw_bytes"):
      @[byte 0x01, 0x02, 0x03]
    return ok("emitted")

registerReqFFI(EmitOversizeRequest, lib: ptr TestPollLib):
  proc(size: int): Future[Result[string, string]] {.async.} =
    var body = newSeq[byte](size)
    for i in 0 ..< size:
      body[i] = byte(i and 0xFF)
    dispatchFFIEvent("oversize"):
      body
    return ok("emitted")

registerReqFFI(BurstEmit, lib: ptr TestPollLib):
  proc(count: int): Future[Result[string, string]] {.async.} =
    for i in 0 ..< count:
      dispatchFFIEventCbor("latch", LatchPayload(iter: i))
    return ok("bursted")

var gFlooding: Atomic[bool]

registerReqFFI(FloodFor, lib: ptr TestPollLib):
  proc(ms: int): Future[Result[string, string]] {.async.} =
    gFlooding.store(true)
    defer:
      gFlooding.store(false)
    let deadline = Moment.now() + ms.milliseconds
    while Moment.now() < deadline:
      for i in 0 ..< EventQueueCapacity:
        dispatchFFIEventCbor("latch", LatchPayload(iter: i))
      # Yield so the heartbeat keeps beating and only the overflow reports.
      await sleepAsync(1.milliseconds)
    return ok("flooded")

registerReqFFI(EmitLater, lib: ptr TestPollLib):
  proc(delayMs: int): Future[Result[string, string]] {.async.} =
    await sleepAsync(delayMs.milliseconds)
    dispatchFFIEventCbor("latch", LatchPayload(iter: 7))
    return ok("emitted")

registerReqFFI(Ping, lib: ptr TestPollLib):
  proc(): Future[Result[string, string]] {.async.} =
    return ok("pong")

registerReqFFI(FailRequest, lib: ptr TestPollLib):
  proc(): Future[Result[string, string]] {.async.} =
    return err("handler said no")

registerReqFFI(SlowRequest, lib: ptr TestPollLib):
  proc(delayMs: int): Future[Result[string, string]] {.async.} =
    await sleepAsync(delayMs.milliseconds)
    return ok("slept")

var gBlocking: Atomic[bool]

registerReqFFI(BlockThread, lib: ptr TestPollLib):
  proc(ms: int): Future[Result[string, string]] {.async.} =
    gBlocking.store(true)
    # Blocks the whole FFI thread, so a request sent now waits in the ingress queue.
    os.sleep(ms)
    return ok("blocked")

type PolledMsg = object
  ret: cint
  kind: uint32
  seqNum: uint64
  id: uint64
  nameId: uint64
  durationMs: uint64
  retCode: int32
  payload: seq[byte]

proc pollMsg[T](
    ctx: ptr FFIContext[T], generation: uint, timeoutMs: int
): PolledMsg {.gcsafe.} =
  var msg: ptr PollResult
  var got = PolledMsg(ret: pollContext(ctx, generation, timeoutMs, addr msg))
  if not msg.isNil():
    got.kind = msg.kind
    got.seqNum = msg.seqNum
    got.id = msg.id
    got.nameId = msg.nameId
    got.durationMs = msg.durationMs
    got.retCode = msg.retCode
    got.payload = newSeq[byte](int(msg.len))
    if msg.len > 0:
      copyMem(addr got.payload[0], msg.payload, int(msg.len))
  return got

proc pollMsg[T](ctx: ptr FFIContext[T], timeoutMs = 5000): PolledMsg {.gcsafe.} =
  return pollMsg(ctx, ctx.currentGeneration(), timeoutMs)

template submit(ctx: untyped, reqType: untyped) =
  ## Every request is answered by a message the host polls for, so a test sends
  ## and then reads; nothing here waits on a callback.
  check sendRequestToFFIThread(ctx, reqType.ffiNewReq(noopCallback, nil)).isOk()

template submit(ctx: untyped, reqType: untyped, arg: untyped) =
  check sendRequestToFFIThread(ctx, reqType.ffiNewReq(noopCallback, nil, arg)).isOk()

template expectReply(ctx: untyped) =
  ## The reply of the request just sent, once its events have been read.
  block:
    let reply = pollMsg(ctx)
    check reply.ret == RET_OK
    check reply.kind == MsgReply
    check reply.retCode == RET_OK
    check reply.id != 0'u64

template waitUntil(cond: untyped) =
  block:
    let deadline = Moment.now() + 5.seconds
    while not (cond) and Moment.now() < deadline:
      os.sleep(2)
    check cond

suite "events through poll":
  test "a typed event carries its name id and the bare CBOR payload":
    withPool(ctx):
      submit(ctx, EmitCborEventRequest)

      let got = pollMsg(ctx)
      check got.ret == RET_OK
      check got.kind == MsgEvent
      check got.nameId == nameId("message_sent")
      let decoded = cborDecode(got.payload, MessageSentBody)
      check decoded.isOk()
      check decoded.value.requestId == "req-1"
      check decoded.value.messageHash == "0xdeadbeef"
      expectReply(ctx)

  test "a raw event body arrives as is":
    withPool(ctx):
      submit(ctx, EmitRawBytesEventRequest)

      let got = pollMsg(ctx)
      check got.ret == RET_OK
      check got.nameId == nameId("raw_bytes")
      check got.payload == @[byte 0x01, 0x02, 0x03]
      expectReply(ctx)

  test "a payload above the slab budget arrives intact":
    withPool(ctx):
      let size = MaxEventPayloadBytes + 64
      submit(ctx, EmitOversizeRequest, size)

      let got = pollMsg(ctx)
      check got.ret == RET_OK
      check got.payload.len == size
      var intact = true
      for i in 0 ..< got.payload.len:
        if got.payload[i] != byte(i and 0xFF):
          intact = false
      check intact
      expectReply(ctx)

  test "events arrive in the order they were produced":
    withPool(ctx):
      const Count = 50
      submit(ctx, BurstEmit, Count)

      var lastSeq = 0'u64
      for i in 0 ..< Count:
        let got = pollMsg(ctx)
        check got.ret == RET_OK
        check got.seqNum > lastSeq
        lastSeq = got.seqNum
        check cborDecode(got.payload, LatchPayload).value.iter == i
      # The reply is the youngest message of the three the handler produced.
      expectReply(ctx)
      check pollMsg(ctx, 0).ret == RET_TIMEOUT

suite "poll timeouts":
  test "a timeout of 0 never blocks":
    withPool(ctx):
      let start = Moment.now()
      check pollMsg(ctx, 0).ret == RET_TIMEOUT
      check Moment.now() - start < 100.milliseconds

  test "a positive timeout waits that long":
    withPool(ctx):
      let start = Moment.now()
      check pollMsg(ctx, 150).ret == RET_TIMEOUT
      let took = Moment.now() - start
      check took >= 100.milliseconds
      check took < 2.seconds

  test "an event produced later wakes a blocked poll":
    withPool(ctx):
      submit(ctx, EmitLater, 100)
      let start = Moment.now()
      let got = pollMsg(ctx, 5000)
      check got.ret == RET_OK
      check got.kind == MsgEvent
      check Moment.now() - start < 4.seconds
      expectReply(ctx)

suite "message lifetime":
  test "a message stays valid until the next poll, whatever the producer does":
    withPool(ctx):
      submit(ctx, EmitRawBytesEventRequest)

      var msg: ptr PollResult
      check pollContext(ctx, ctx.currentGeneration(), 1000, addr msg) == RET_OK
      check msg.kind == MsgEvent
      # The producer now reuses the ring slot the held event came from.
      submit(ctx, BurstEmit, EventQueueCapacity div 2)
      waitUntil(ctx[].eventQueue.count == EventQueueCapacity div 2)
      check msg.len == 3
      let held = cast[ptr UncheckedArray[byte]](msg.payload)
      check held[0] == 0x01
      check held[1] == 0x02
      check held[2] == 0x03

type BlockedPoll = object
  ctx: ptr FFIContext[TestPollLib]
  generation: uint
  entered: Atomic[bool]
  ret: Atomic[int]

proc blockedPollBody(args: ptr BlockedPoll) {.thread.} =
  var msg: ptr PollResult
  args.entered.store(true)
  args.ret.store(int(pollContext(args.ctx, args.generation, 5000, addr msg)))

suite "one consumer at a time":
  test "a second poller gets RET_BUSY while the first one waits":
    withPool(ctx):
      var blocked = BlockedPoll(ctx: ctx, generation: ctx.currentGeneration())
      blocked.ret.store(-1)
      var th: Thread[ptr BlockedPoll]
      createThread(th, blockedPollBody, addr blocked)
      check waitFlag(blocked.entered)
      os.sleep(100) # let it reach the wait

      check pollMsg(ctx, 0).ret == RET_BUSY

      submit(ctx, EmitRawBytesEventRequest)
      joinThread(th)
      check blocked.ret.load() == int(RET_OK)

suite "tokens":
  test "a generation that is not the live claim is refused":
    withPool(ctx):
      check pollMsg(ctx, ctx.currentGeneration() + 2, 0).ret == RET_INVALID_CTX

  test "a stale generation is refused at once, even while the live owner polls":
    withPool(ctx):
      var blocked = BlockedPoll(ctx: ctx, generation: ctx.currentGeneration())
      blocked.ret.store(-1)
      var th: Thread[ptr BlockedPoll]
      createThread(th, blockedPollBody, addr blocked)
      check waitFlag(blocked.entered)
      os.sleep(100) # let it reach the wait, holding the poll lock

      let start = Moment.now()
      check pollMsg(ctx, ctx.currentGeneration() + 2, 0).ret == RET_INVALID_CTX
      check Moment.now() - start < 1.seconds

      submit(ctx, EmitRawBytesEventRequest)
      joinThread(th)

  test "a nil message is an error":
    withPool(ctx):
      check pollContext(ctx, ctx.currentGeneration(), 0, nil) == RET_ERR

suite "wake handle":
  test "the handle is ready while a message waits, and the host owns its copy":
    withPool(ctx):
      let handle = pollContextHandle(ctx)
      check handle != WakeNoHandle
      check pollMsg(ctx, 0).ret == RET_TIMEOUT
      check not hostSeesReady(handle, 0)

      submit(ctx, BurstEmit, 3)
      check hostSeesReady(handle, 2000)

      # The host loop: wait on the handle, then drain until RET_TIMEOUT.
      var events = 0
      var replies = 0
      while events + replies < 4:
        check hostSeesReady(handle, 2000)
        while true:
          let got = pollMsg(ctx, 0)
          if got.ret != RET_OK:
            check got.ret == RET_TIMEOUT
            break
          if got.kind == MsgEvent:
            events.inc()
          else:
            check got.kind == MsgReply
            replies.inc()
      check events == 3
      check replies == 1
      check not hostSeesReady(handle, 0)

      # Closing the host's copy leaves the library's wake working.
      closeHostHandle(handle)
      submit(ctx, EmitRawBytesEventRequest)
      check pollMsg(ctx, 2000).ret == RET_OK

suite "event queue overflow":
  test "a burst overflow drops and counts, requests still run, no notice":
    withPool(ctx):
      submit(ctx, BurstEmit, EventQueueCapacity + 8)
      waitUntil(ctx.eventDrops().ringFull == 8)
      check ctx[].eventQueue.count == EventQueueCapacity
      submit(ctx, Ping)
      # The events that fit are ahead of it in the queue.
      var replies = 0
      while true:
        let got = pollMsg(ctx, 2 * EventOverflowSustainMs)
        if got.ret != RET_OK:
          break
        check got.kind in [MsgEvent, MsgReply]
        if got.kind == MsgReply:
          check got.retCode == RET_OK
          replies.inc()
      check replies == 2

  test "sustained drops report not_responding once, then responding":
    withPool(ctx):
      submit(ctx, FloodFor, 3 * EventOverflowSustainMs)
      var reports = 0
      var recovered = false
      var replied = false
      while not recovered:
        let got = pollMsg(ctx, 2 * EventOverflowSustainMs)
        check got.ret == RET_OK
        if got.ret != RET_OK:
          break
        case got.kind
        of MsgNotRespondingQueueFull:
          check not replied
          check cborDecode(got.payload, NotRespondingEvent).value.reason ==
            NotRespondingReason.queueFull
          reports.inc()
        of MsgResponding:
          check cborDecode(got.payload, RespondingEvent).value.reason ==
            NotRespondingReason.queueFull
          recovered = true
        of MsgReply:
          check got.retCode == RET_OK
          replied = true
        else:
          check got.kind == MsgEvent
          waitNextDrop(ctx[].eventQueue, gFlooding)
      check reports == 1
      check replied
      check ctx.eventDrops().ringFull > 0

suite "liveness payloads":
  test "the written-out CBOR is what the encoder gives for each reason":
    for reason in NotRespondingReason:
      let encoded = cborEncode(NotRespondingEvent(reason: reason))
      var text = newString(encoded.len)
      for i, b in encoded:
        text[i] = char(b)
      check LivenessPayloads[reason] == text

suite "replies through poll":
  test "a reply carries the id of its request and the CBOR return value":
    withPool(ctx):
      submit(ctx, Ping)
      let reply = pollMsg(ctx)
      check reply.ret == RET_OK
      check reply.kind == MsgReply
      check reply.retCode == RET_OK
      check cborDecode(reply.payload, string).value == "pong"

  test "each request gets an id of its own, and it never repeats":
    withPool(ctx):
      var seen: seq[uint64] = @[]
      for _ in 0 ..< 5:
        submit(ctx, Ping)
        let reply = pollMsg(ctx)
        check reply.kind == MsgReply
        check reply.id != 0'u64
        check not seen.contains(reply.id)
        seen.add(reply.id)

  test "a handler that fails answers with its text, not a value":
    withPool(ctx):
      submit(ctx, FailRequest)
      let reply = pollMsg(ctx)
      check reply.kind == MsgReply
      check reply.retCode == RET_ERR
      var text = ""
      for b in reply.payload:
        text.add(char(b))
      check text.contains("handler said no")

  test "replies arrive in the order the handlers finished":
    withPool(ctx):
      for _ in 0 ..< 20:
        submit(ctx, Ping)
      var lastSeq = 0'u64
      for _ in 0 ..< 20:
        let reply = pollMsg(ctx)
        check reply.kind == MsgReply
        check reply.seqNum > lastSeq
        lastSeq = reply.seqNum

  test "a reply stays valid until the next poll":
    withPool(ctx):
      submit(ctx, Ping)
      var msg: ptr PollResult
      check pollContext(ctx, ctx.currentGeneration(), 5000, addr msg) == RET_OK
      check msg.kind == MsgReply
      # More replies queue up behind it; the held one is a node of its own.
      for _ in 0 ..< 20:
        submit(ctx, Ping)
      os.sleep(50)
      var bytes = newSeq[byte](int(msg.len))
      copyMem(addr bytes[0], msg.payload, int(msg.len))
      check cborDecode(bytes, string).value == "pong"

suite "a request still running":
  test "a stale warning names the request and is not repeated per poll":
    withPool(ctx):
      ctx.staleWarnInterval = 50.milliseconds
      submit(ctx, SlowRequest, 400)

      let warn = pollMsg(ctx)
      check warn.ret == RET_OK
      check warn.kind == MsgStale
      check warn.id != 0'u64
      check warn.durationMs >= 50'u64

      # The reply is still owed, and it carries the same id.
      var msg = pollMsg(ctx)
      while msg.ret == RET_OK and msg.kind == MsgStale:
        check msg.id == warn.id
        msg = pollMsg(ctx)
      check msg.kind == MsgReply
      check msg.id == warn.id
      check msg.retCode == RET_OK

suite "a host that stops collecting":
  test "a submit is refused once too many replies are uncollected":
    withPool(ctx):
      var refused = ""
      # Far more submits than the cap; a full ingress queue only means waiting
      # for the FFI thread to take the next batch.
      for _ in 0 ..< 8 * MaxOutstandingRequests:
        let res = sendRequestToFFIThread(ctx, Ping.ffiNewReq(noopCallback, nil))
        if res.isOk():
          continue
        if res.error.contains("wait for the host to poll"):
          refused = res.error
          break
        os.sleep(1)
      check refused.contains("wait for the host to poll")

      # Collecting frees the room again.
      var drained = 0
      while pollMsg(ctx, 200).ret == RET_OK:
        drained.inc()
      check drained > 0
      check sendRequestToFFIThread(ctx, Ping.ffiNewReq(noopCallback, nil)).isOk()

type SlowPoller = object
  ctx: ptr FFIContext[TestPollLib]
  generation: uint
  events: Atomic[int]

proc slowPollerBody(args: ptr SlowPoller) {.thread.} =
  ## Collects until the context ends, a little slower than the library produces.
  var msg: ptr PollResult
  while pollContext(args.ctx, args.generation, 2000, addr msg) == RET_OK:
    if msg.kind == MsgEvent:
      args.events.atomicInc()
    os.sleep(2)

suite "destroy":
  test "a poller still collects what was queued before the context ended":
    const Count = 200
    var pool: FFIContextPool[TestPollLib]
    let created = pool.createFFIContext()
    check created.isOk()
    if created.isOk():
      let ctx = created.value
      var poller = SlowPoller(ctx: ctx, generation: ctx.currentGeneration())
      var th: Thread[ptr SlowPoller]
      createThread(th, slowPollerBody, addr poller)
      submit(ctx, BurstEmit, Count)
      # The handler queues every event in one go, so the first one seen means all are queued.
      for _ in 0 ..< 500:
        if poller.events.load() > 0:
          break
        os.sleep(2)

      check pool.destroyFFIContext(ctx).isOk()
      joinThread(th)
      check poller.events.load() == Count

  test "a poll under a torn-down queue does not read its drop counters":
    const
      ProbeDrops = 5'u64
      MsPerTick = 1_000_000'i64
    withPool(ctx):
      let generation = ctx.currentGeneration()
      let outb = addr ctx[].outbound
      # A live drop episode: one more read of the counters (0 drops) reports it as sustained.
      let nowMs = getMonoTime().ticks div MsPerTick
      outb.watch = HeartbeatWatch(generation: generation, startedAt: getMonoTime())
      check outb.watch.overflow.step(ProbeDrops, nowMs - EventOverflowSustainMs) ==
        OverflowChange.NoChange
      check outb.watch.overflow.step(ProbeDrops + 1, nowMs - EventOverflowSustainMs) ==
        OverflowChange.NoChange
      withLock outb.pollLock:
        outb.queueLive = false
      let got = pollMsg(ctx, generation, 0)
      withLock outb.pollLock:
        outb.queueLive = true
      check got.ret == RET_TIMEOUT

suite "recycle":
  test "a reused slot never hands its next owner a reply of the old one":
    const BlockMs = 200
    var pool: FFIContextPool[TestPollLib]
    let first = pool.createFFIContext().valueOr:
      raiseAssert "create the first context: " & error
    # Keeps a context live, so the recycle keeps the slot and its queues.
    let other = pool.createFFIContext().valueOr:
      raiseAssert "create the second context: " & error
    defer:
      discard pool.destroyFFIContext(other)

    submit(first, BlockThread, BlockMs)
    waitUntil(gBlocking.load())
    submit(first, Ping)
    check pool.recycleFFIContext(first).isOk()

    let next = pool.createFFIContext().valueOr:
      raiseAssert "create the next context: " & error
    defer:
      discard pool.destroyFFIContext(next)
    check next == first
    let got = pollMsg(next, 100)
    check got.ret == RET_TIMEOUT
