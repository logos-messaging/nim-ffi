## The C++ client generated for a `-d:ffiPollMode` library is shaped for the poll
## ABI and accepted by a C++ compiler, with no Nim library built.

import std/[os, osproc, strutils]
import unittest2
import ffi/codegen/[meta, cpp]

const
  repoDir = currentSourcePath().parentDir().parentDir().parentDir()
  hostDir = repoDir / "ffi" / "poll_host"
  vendorDir = repoDir / "ffi" / "codegen" / "templates" / "cpp" / "vendor"

proc field(n, t: string): FFIFieldMeta =
  FFIFieldMeta(name: n, typeName: t)

proc param(n, t: string): FFIParamMeta =
  FFIParamMeta(name: n, typeName: t)

let
  procs = @[
    FFIProcMeta(
      procName: "pollfake_create",
      libName: "pollfake",
      kind: FFIKind.CTOR,
      libTypeName: "Fake",
      extraParams: @[param("name", "string")],
      returnTypeName: "Fake",
    ),
    FFIProcMeta(
      procName: "pollfake_echo",
      libName: "pollfake",
      kind: FFIKind.FFI,
      libTypeName: "Fake",
      extraParams: @[param("msg", "string")],
      returnTypeName: "string",
    ),
    FFIProcMeta(
      procName: "pollfake_destroy",
      libName: "pollfake",
      kind: FFIKind.DTOR,
      libTypeName: "Fake",
      extraParams: @[],
      returnTypeName: "",
    ),
  ]
  types = @[FFITypeMeta(name: "TickPayload", fields: @[field("n", "int")])]
suite "generateCppHeader: the poll mode":
  let header = generateCppHeader(procs, types, "pollfake")

  test "the exports have the poll shape and no callback machinery":
    check "int pollfake_echo(void* ctx, const uint8_t* req_cbor, size_t req_cbor_len, uint64_t* req_id_out);" in
      header
    check "int pollfake_poll(void* ctx, int32_t timeout_ms, const PollResult** msg);" in
      header
    check "FFICallback" notin header
    check "pollfake_add_event_listener" notin header

  test "the CMake build compiles the library for the poll mode":
    let cmake = generateCppCMakeLists("pollfake", "pollfake.nim")
    check "set(NIM_FFI_MODE_ARGS -d:ffiPollMode)" in cmake
    check "CACHE" notin cmake.split("NIM_FFI_MODE_ARGS")[1].split("include(")[0]

  test "the shared error helper is guarded for a second library header":
    check "#ifndef NIM_FFI_POLL_ERROR_HPP_INCLUDED" in header

  test "the client is built on nim_ffi::Host":
    check "#include \"nim_ffi_host.hpp\"" in header
    check "nim_ffi::Host" in header
    check "Result<std::string> echo(" in header

  test "the generated header compiles":
    when defined(windows):
      skip() # runs a POSIX c++; the C++ E2E jobs cover Windows
    else:
      let dir = getTempDir() / ("nim_ffi_poll_cpp_" & $getCurrentProcessId())
      createDir(dir)
      defer:
        removeDir(dir)
      writeFile(dir / "pollfake.hpp", header)
      copyFile(hostDir / "cpp" / "nim_ffi_host.hpp", dir / "nim_ffi_host.hpp")
      copyFile(hostDir / "c" / "nim_ffi.h", dir / "nim_ffi.h")
      writeFile(dir / "main.cpp", "#include \"pollfake.hpp\"\n")
      let (output, code) = execCmdEx(
        getEnv("CXX", "c++") & " -std=c++20 -Wall -Wextra -fsyntax-only -I" &
          quoteShell(dir) & " -I" & quoteShell(vendorDir) & " " &
          quoteShell(dir / "main.cpp")
      )
      check code == 0
      if code != 0:
        echo output
