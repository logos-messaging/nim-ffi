## `test_request_buffer` for the poll ABI, where the code says what was wrong.
## Built with `-d:ffiPollMode` (see the .cfg).

import std/strutils
import unittest2
import results
import ffi
import ./helpers

type BufLib = object

{.emit: "void libreqbufNimMain(void) {}".}

declareLibrary("reqbuf", BufLib)

proc reqbuf_create*(name: string): Future[Result[BufLib, string]] {.ffiCtor.} =
  return ok(BufLib())

proc reqbuf_destroy*(lib: BufLib) {.ffiDtor.} =
  discard

proc reqbuf_echo*(lib: BufLib, note: string): Future[Result[string, string]] {.ffi.} =
  return ok(note)

proc reqbuf_version*(note: string): Future[Result[string, string]] {.ffiStatic.} =
  return ok(note)

var oneByte = [byte 0xa0]

const BadBuffers = [
  (isNull: false, len: csize_t.high, code: RET_TOO_LARGE),
  (isNull: false, len: csize_t(MaxRequestPayloadBytes) + 1, code: RET_TOO_LARGE),
  (isNull: true, len: csize_t(5), code: RET_INVALID_ARGUMENT),
]

proc bufPtr(isNull: bool): ptr byte =
  if isNull:
    return nil
  return addr oneByte[0]

suite "a bad request buffer is refused in poll mode":
  test "by a method":
    var req = cborEncode(ReqbufCreateCtorReq(name: "n"))
    var token: FFICtxToken
    var reqId: uint64
    check reqbuf_create(encodedPtr(req), req.len.csize_t, addr token, addr reqId) ==
      RET_OK
    defer:
      check reqbuf_destroy(token) == RET_OK
    for bad in BadBuffers:
      reqId = 7
      check reqbuf_echo(token, bufPtr(bad.isNull), bad.len, addr reqId) == bad.code
      check reqId == 0'u64
      check "request payload" in $lastError()

  test "by a static call":
    for bad in BadBuffers:
      var reqId = 7'u64
      check reqbuf_version(bufPtr(bad.isNull), bad.len, addr reqId) == bad.code
      check reqId == 0'u64

  test "by a constructor, which hands out no token":
    for _ in 0 ..< MaxFFIContexts:
      for bad in BadBuffers:
        var token: FFICtxToken
        var reqId = 7'u64
        check reqbuf_create(bufPtr(bad.isNull), bad.len, addr token, addr reqId) ==
          bad.code
        check token.isNil()
        check reqId == 0'u64
