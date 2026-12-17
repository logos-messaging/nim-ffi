## An `{.ffiEvent.}` payload that is not a struct must reach the bindings as the
## target language's type. The Nim name used to leak, e.g. `seq[byte] payload;` in C.

import std/[os, osproc, strutils]
import unittest2
import ./fixture_gen

const
  Fixture = "event_payloads_fixture"
  vendorDir =
    currentSourcePath().parentDir().parentDir().parentDir() / "ffi" / "codegen" /
    "templates" / "cpp" / "vendor"

proc checkCompiles(compiler, flags, outDir, header, ext: string) =
  let exe = findExe(compiler)
  if exe.len == 0:
    skip()
    return
  let tu = outDir / ("include_check" & ext)
  writeFile(tu, "#include \"" & header & "\"\nint main(void) { return 0; }\n")
  let (output, code) = execCmdEx(
    quoteShell(exe) & " " & flags & " -fsyntax-only -I" & quoteShell(outDir) & " -I" &
      quoteShell(vendorDir) & " " & quoteShell(tu)
  )
  checkpoint(output)
  check code == 0

suite "event payloads that are not structs":
  test "C":
    let gen = genFixtureBindings(Fixture, "c")
    require gen.exitCode == 0
    let header = readFile(gen.outDir / "evtlib.h")
    for payload in [
      "const NimFfiBytes* evt", "const char* const* evt", "const int64_t* evt",
      "const EvtLibSeq_Str* evt", "const EvtLibOpt_I64* evt",
    ]:
      checkpoint(payload)
      check payload in header
    check "nimffi_free_bytes(&payload);" in header
    checkCompiles("cc", "-std=c11", gen.outDir, "evtlib.h", ".c")

  test "C++":
    let gen = genFixtureBindings(Fixture, "cpp")
    require gen.exitCode == 0
    let header = readFile(gen.outDir / "evtlib.hpp")
    for payload in [
      "std::vector<uint8_t>", "std::string", "int64_t", "std::vector<std::string>",
      "std::optional<int64_t>",
    ]:
      checkpoint(payload)
      check "typedTrampoline<" & payload & ">, raw);" in header
    checkCompiles("c++", "-std=c++20", gen.outDir, "evtlib.hpp", ".cpp")

  test "C++ in the poll mode":
    let gen = genFixtureBindings(Fixture, "cpp", ["-d:ffiPollMode"])
    require gen.exitCode == 0
    check "decodeCborFFI<std::vector<uint8_t>>(" in readFile(gen.outDir / "evtlib.hpp")
    checkCompiles("c++", "-std=c++20", gen.outDir, "evtlib.hpp", ".cpp")

  test "Rust, with the serde_bytes dependency that a bytes payload needs":
    let gen = genFixtureBindings(Fixture, "rust")
    require gen.exitCode == 0
    let api = readFile(gen.outDir / "src" / "api.rs")
    for payload in [
      "serde_bytes::ByteBuf", "String", "i64", "Vec<String>", "Option<i64>"
    ]:
      checkpoint(payload)
      check "struct Envelope { payload: " & payload & " }" in api
      check "Fn(&" & payload & ")" in api
    check "serde_bytes" in readFile(gen.outDir / "Cargo.toml")
