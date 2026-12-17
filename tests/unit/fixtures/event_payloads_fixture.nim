## One event per payload kind with no struct of its own, where a raw Nim type name
## is not valid in the bindings (see tests/unit/test_event_payloads.nim).

import ffi, chronos, results

type EvtLib = object

declareLibrary("evtlib", EvtLib)

proc onBytes*(data: seq[byte]) {.ffiEvent.}
proc onText*(text: string) {.ffiEvent.}
proc onCount*(count: int) {.ffiEvent.}
proc onList*(items: seq[string]) {.ffiEvent.}
proc onMaybe*(value: Option[int]) {.ffiEvent.}

proc evtlibCreate*(): Future[Result[EvtLib, string]] {.ffiCtor.} =
  return ok(EvtLib())

proc evtlibDestroy*(lib: EvtLib) {.ffiDtor.} =
  discard

genBindings()
