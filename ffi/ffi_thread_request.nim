## Request blob passed main→FFI thread. Uses libc malloc/free (not Nim
## allocShared) so a producer thread exiting before the FFI thread frees can't
## dangle into reclaimed per-thread ORC TLS.

import system/ansi_c
import results
import chronos
import ./ffi_types, ./alloc, ./cbor_serial

const EmptyErrorMarker = "unknown error"
  ## RET_ERR fallback message; keeps the callback msg ptr non-nil.

const MaxRequestPayloadBytes* {.intdefine: "ffiMaxRequestPayloadBytes".} = 0
  ## Largest CBOR `data` a submit accepts; 0 = unlimited. Opt in with
  ## `-d:ffiMaxRequestPayloadBytes=<n>`.

func payloadTooLarge*(len: csize_t): bool =
  ## Checked on the csize_t, before an int conversion can raise a RangeDefect.
  return
    len > csize_t(high(int)) or
    (MaxRequestPayloadBytes > 0 and len > csize_t(MaxRequestPayloadBytes))

proc payloadRefusal*(data: ptr byte, len: csize_t): tuple[code: cint, why: string] =
  ## Why a C export must refuse the host's buffer; `RET_OK` when it is usable and
  ## `len` fits an int. Runs before any conversion: a Defect in an export reaches
  ## the host as a 0 return, which reads as `RET_OK`.
  if payloadTooLarge(len):
    let cap =
      if MaxRequestPayloadBytes > 0:
        MaxRequestPayloadBytes
      else:
        high(int)
    return (
      RET_TOO_LARGE,
      "request payload exceeds the byte cap of: " & $cap & ", its length is: " & $len,
    )
  if data.isNil() and len > 0:
    return (RET_INVALID_ARGUMENT, "request payload is NULL but its length is: " & $len)
  return (RET_OK, "")

type
  QueueLink* = object
    ## Where a request sits in one outbound queue; it is its own node, so a
    ## queue needs no allocation. A request has one per queue it can be in.
    next*: ptr FFIThreadRequest
    seqNum*: uint64 ## Place among the context's messages (see `nextSeq`).
    queued*: bool

  FFIThreadRequest* = object
    callback*: FFICallBack
    userData*: pointer
    reqId*: cstring ## Req type name used to look up the handler.
    data*: ptr UncheckedArray[byte] ## Owned, CBOR-encoded request payload.
    dataLen*: int
    next*: ptr FFIThreadRequest
      ## Intrusive queue link; request doubles as its own node so enqueue needs no
      ## ORC-heap alloc.
    responded*: bool
      ## De-dupes the callback across timeout/completion; both on FFI thread, no race.
    generation*: uint
      ## Claim the submitter resolved its context under; the FFI thread drops the request when the slot has since changed owner.
    id*: uint64
      ## What the host was handed at submit; the reply it polls carries the same
      ## number. 0 for a request nobody can wait for.
    retCode*: cint ## Set with the reply, for a host that polls for it.
    reply*: QueueLink ## The answered request waiting for the host.
    stale*: QueueLink
      ## A stale report waits for the poller. One per request: a newer one overwrites it.
    staleElapsedMs*: int64

proc freeRequest*(request: ptr FFIThreadRequest) =
  ## Frees the envelope only. A request counted against the outstanding limit
  ## goes through `deleteRequest` on its outbound instead.
  if request.isNil():
    return
  if not request[].data.isNil:
    c_free(request[].data)
  if not request[].reqId.isNil:
    c_free(cast[pointer](request[].reqId))
  c_free(request)

proc allocBaseRequest(
    callback: FFICallBack, userData: pointer, reqId: cstring
): ptr FFIThreadRequest =
  ## c_calloc the envelope and set routing fields; payload set by a helper below.
  ## Nil when the allocation fails; every caller passes that nil on, and
  ## `sendRequestToFFIThread` turns it into an error for the host.
  let ret = cast[ptr FFIThreadRequest](c_calloc(1, csize_t(sizeof(FFIThreadRequest))))
  if ret.isNil():
    return nil
  ret[].callback = callback
  ret[].userData = userData
  ret[].reqId = reqId.alloc()
  return ret

proc copySharedPayload(req: ptr FFIThreadRequest, data: ptr byte, dataLen: int): bool =
  ## c_malloc a fresh buffer and copy `dataLen` bytes in; empty payload is a
  ## no-op. False only when the allocation fails.
  if dataLen <= 0 or data.isNil():
    return true
  let buf = cast[ptr UncheckedArray[byte]](c_malloc(csize_t(dataLen)))
  if buf.isNil():
    return false
  copyMem(buf, data, dataLen)
  req[].data = buf
  req[].dataLen = dataLen
  return true

proc adoptOwnedSharedPayload(
    req: ptr FFIThreadRequest, data: ptr UncheckedArray[byte], dataLen: int
) =
  ## Embed an already-c_malloc'd buffer without copying; frees a zero-length
  ## non-nil buffer so it doesn't leak.
  if dataLen > 0 and not data.isNil():
    req[].data = data
    req[].dataLen = dataLen
  elif not data.isNil():
    c_free(data)

proc initFromPtr*(
    T: typedesc[FFIThreadRequest],
    callback: FFICallBack,
    userData: pointer,
    reqId: cstring,
    data: ptr byte,
    dataLen: int,
): ptr type T =
  ## Copies raw ptr+len into a fresh buffer owned by the returned request.
  ## Nil when an allocation fails.
  var ret = allocBaseRequest(callback, userData, reqId)
  if ret.isNil():
    return nil
  if not copySharedPayload(ret, data, dataLen):
    freeRequest(ret)
    return nil
  return ret

proc init*(
    T: typedesc[FFIThreadRequest],
    callback: FFICallBack,
    userData: pointer,
    reqId: cstring,
    data: openArray[byte],
): ptr type T =
  ## Like `initFromPtr` but from a Nim openArray.
  let dataPtr =
    if data.len > 0:
      cast[ptr byte](unsafeAddr data[0])
    else:
      nil
  initFromPtr(T, callback, userData, reqId, dataPtr, data.len)

proc initFromOwnedShared*(
    T: typedesc[FFIThreadRequest],
    callback: FFICallBack,
    userData: pointer,
    reqId: cstring,
    data: ptr UncheckedArray[byte],
    dataLen: int,
): ptr type T =
  ## Adopts an already-c_malloc'd buffer (no copy); `freeRequest` c_frees it.
  ## Pass `(nil, 0)` for an empty payload. Nil when the allocation fails, in which
  ## case it frees the adopted buffer: nobody else owns it any more.
  var ret = allocBaseRequest(callback, userData, reqId)
  if ret.isNil():
    if not data.isNil():
      c_free(data)
    return nil
  adoptOwnedSharedPayload(ret, data, dataLen)
  return ret

proc fireCallback*(res: Result[seq[byte], string], request: ptr FFIThreadRequest) =
  ## Answers the foreign callback at most once (timeout and completion both call
  ## it). Does NOT free the request; `handleRes` does.
  if request[].responded:
    return
  request[].responded = true
  if res.isErr():
    foreignThreadGc:
      let msg = if res.error.len > 0: res.error else: EmptyErrorMarker
      request[].callback(
        RET_ERR, unsafeAddr msg[0], cast[csize_t](msg.len), request[].userData
      )
    return

  foreignThreadGc:
    let bytes = res.get()
    if bytes.len > 0:
      request[].callback(
        RET_OK,
        cast[ptr cchar](unsafeAddr bytes[0]),
        cast[csize_t](bytes.len),
        request[].userData,
      )
    else:
      # Always hand the callback a real buffer; CBOR null marks "no value".
      var sentinel = CborNullByte
      request[].callback(
        RET_OK, cast[ptr cchar](addr sentinel), 1.csize_t, request[].userData
      )

proc fireStaleWarn*(request: ptr FFIThreadRequest, elapsedMs: int64) =
  ## In-flight ping; leaves `responded` unset and may fire many times — the
  ## terminal RET_OK/RET_ERR is still owed.
  if request[].responded:
    return
  foreignThreadGc:
    let msg = $elapsedMs
    request[].callback(
      RET_STALE_WARN,
      cast[ptr cchar](unsafeAddr msg[0]),
      cast[csize_t](msg.len),
      request[].userData,
    )

proc setReply*(
    request: ptr FFIThreadRequest, res: Result[seq[byte], string]
) {.raises: [].} =
  ## Swaps the request bytes for the reply: the CBOR value, or the UTF-8 error
  ## text. c_malloc'd because the poller is a host thread. When that allocation
  ## fails the reply is a RET_ERR without text.
  if not request[].data.isNil():
    c_free(request[].data)
  request[].data = nil
  request[].dataLen = 0

  var src: pointer = nil
  var n = 0
  # A reply always carries a value; CBOR null marks "no value".
  var noValue = CborNullByte
  if res.isOk():
    request[].retCode = RET_OK
    n = res.value.len
    if n > 0:
      src = unsafeAddr res.value[0]
    else:
      src = addr noValue
      n = 1
  else:
    request[].retCode = RET_ERR
    n = res.error.len
    if n > 0:
      src = unsafeAddr res.error[0]
  if n == 0:
    return

  let buf = cast[ptr UncheckedArray[byte]](c_malloc(csize_t(n)))
  if buf.isNil():
    request[].retCode = RET_ERR
    return
  copyMem(buf, src, n)
  request[].data = buf
  request[].dataLen = n

proc handleRes*(res: Result[seq[byte], string], request: ptr FFIThreadRequest) =
  ## Terminal step: delivers the response and frees the request exactly once.
  defer:
    freeRequest(request)
  fireCallback(res, request)

proc nilProcess*(reqId: cstring): Future[Result[seq[byte], string]] {.async.} =
  return err("This request type is not implemented: " & $reqId)
