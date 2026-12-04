## The C++ client generated for a `-d:ffiPollMode` library is accepted by a C++
## compiler, with no Nim library built.

import std/[os, osproc]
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
      procName: "pollfake_ping",
      libName: "pollfake",
      kind: FFIKind.STATIC,
      libTypeName: "Fake",
      extraParams: @[],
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
  types = @[
    FFITypeMeta(name: "TickPayload", fields: @[field("n", "int")]),
    FFITypeMeta(name: "HostTickReq", fields: @[field("n", "int")]),
  ]
  reverseEvents = @[
    FFIReverseEventMeta(
      wireName: "host_tick",
      nimProcName: "onHostTick",
      libName: "pollfake",
      reqTypeName: "HostTickReq",
      params: @[param("n", "int")],
    )
  ]
  events = @[
    FFIEventMeta(
      wireName: "on_tick",
      nimProcName: "onTick",
      libName: "pollfake",
      payloadTypeName: "TickPayload",
    )
  ]

suite "generateCppHeader: the poll mode":
  test "the generated header compiles":
    when defined(windows):
      skip() # runs a POSIX c++; the C++ E2E jobs cover Windows
    else:
      let dir = getTempDir() / ("nim_ffi_poll_cpp_" & $getCurrentProcessId())
      createDir(dir)
      defer:
        removeDir(dir)
      writeFile(
        dir / "pollfake.hpp",
        generateCppHeader(
          procs,
          types,
          "pollfake",
          declaredEvents = events,
          reverseEvents = reverseEvents,
        ),
      )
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
