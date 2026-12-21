## A host that passes a bad (pointer, length) pair gets an error reply: no
## RangeDefect, no NULL read, and no call that looks accepted but is never answered.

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
  (isNull: false, len: csize_t.high, why: "byte cap"),
  (isNull: false, len: csize_t(int.high) + 1, why: "byte cap"),
  (isNull: true, len: csize_t(5), why: "NULL"),
  (isNull: true, len: csize_t.high, why: "byte cap"),
]

proc bufPtr(isNull: bool): ptr byte =
  if isNull:
    return nil
  return addr oneByte[0]

template checkRefused(d: var CallbackData, why: string) =
  check d.wasCalled()
  check d.retCode == RET_ERR
  check why in d.rawText()

proc createCtx(): FFICtxToken =
  setupCallbackData(d)
  var req = cborEncode(ReqbufCreateCtorReq(name: "n"))
  let token = reqbuf_create(encodedPtr(req), req.len.csize_t, testCallback, addr d)
  check not token.isNil()
  check waitCallbackTimeout(d, 5000)
  check d.retCode == RET_OK
  return token

suite "a bad request buffer is refused":
  test "by a method, and the context still works":
    let token = createCtx()
    defer:
      check reqbuf_destroy(token) == RET_OK
    for bad in BadBuffers:
      setupCallbackData(d)
      check reqbuf_echo(token, testCallback, addr d, bufPtr(bad.isNull), bad.len) ==
        RET_ERR
      checkRefused(d, bad.why)

    setupCallbackData(d)
    var req = cborEncode(ReqbufEchoReq(note: "hi"))
    check reqbuf_echo(token, testCallback, addr d, encodedPtr(req), req.len.csize_t) ==
      RET_OK
    check waitCallbackTimeout(d, 5000)
    check d.okString() == "hi"

  test "by a static call":
    for bad in BadBuffers:
      setupCallbackData(d)
      check reqbuf_version(testCallback, addr d, bufPtr(bad.isNull), bad.len) == RET_ERR
      checkRefused(d, bad.why)

  test "by a constructor, which claims no slot":
    for _ in 0 ..< MaxFFIContexts:
      for bad in BadBuffers:
        setupCallbackData(d)
        check reqbuf_create(bufPtr(bad.isNull), bad.len, testCallback, addr d).isNil()
        checkRefused(d, bad.why)
    check reqbuf_destroy(createCtx()) == RET_OK

  test "an empty buffer stays a decode error, not a refusal":
    setupCallbackData(d)
    check reqbuf_version(testCallback, addr d, nil, 0) == RET_OK
    check waitCallbackTimeout(d, 5000)
    check d.retCode == RET_ERR
    check "decode" in d.rawText()

suite "cborDecodePtr":
  test "NULL with a length is an error":
    check cborDecodePtr(nil, 5, string).isErr()
