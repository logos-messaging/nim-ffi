## Compile fixture for the bindings of a poll-mode `{.ffiReverse.}` (see
## tests/unit/test_c_codegen_poll.nim): two parameters, so they ride in a named map.

import ffi, chronos

type ReverseArgsLib = ref object

{.emit: "void libreverseargsNimMain(void) {}".}
declareLibrary("reverseargs", ReverseArgsLib)

proc hostSum*(a, b: int): Future[Result[int, string]] {.ffiReverse.}

proc reverseargs_create*(): Future[Result[ReverseArgsLib, string]] {.ffiCtor.} =
  return ok(ReverseArgsLib())

proc reverseargs_sum*(
    lib: ReverseArgsLib, x: int
): Future[Result[int, string]] {.ffi.} =
  return await hostSum(x, x)

proc reverseargs_destroy*(lib: ReverseArgsLib) {.ffiDtor.} =
  discard

genBindings()
