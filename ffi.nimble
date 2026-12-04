# ffi.nimble

version = "0.3.0"
author = "Institute of Free Technology"
description = "FFI framework with custom header generation"
license = "MIT or Apache License 2.0"

packageName = "ffi"

requires "nim >= 2.2.6"
requires "chronos"
requires "chronicles"
requires "cbor_serialization == 0.3.0"

const nimFlagsOrc = "--mm:orc -d:chronicles_log_level=WARN"
const nimFlagsRefc = "--mm:refc -d:chronicles_log_level=WARN"

const timerSrc = "examples/timer/timer.nim"
const echoSrc = "examples/echo/echo.nim"
const perfbenchSrc = "tests/perf/benchlib/perfbench.nim"
const tickerSrc = "tests/e2e/ticker/ticker.nim"

import std/[algorithm, os, strutils]

proc discoverUnitTests(): seq[string] =
  # `listFiles` returns both .nim sources and any compiled binaries left in
  # the dir from prior local runs — filter to .nim so we don't run a test
  # twice (and don't try to `nim c -r` a stale binary).
  var names: seq[string] = @[]
  for path in listFiles(thisDir() / "tests/unit"):
    if path.endsWith(".nim"):
      let name = path.extractFilename.changeFileExt("")
      if name.startsWith("test_"):
        names.add(name)
  names.sort()
  return names

let unitTests = discoverUnitTests()

proc runOrQuit(cmd: string) =
  # Workaround for newer nimble (shipping with Nim 2.2.10+) printing the
  # OSError from a failed `exec` but exiting 0, which causes CI to report
  # green on actual build/test failures. Echo the command first so the log
  # makes clear which step failed.
  try:
    exec cmd
  except OSError as e:
    echo "command failed: ", cmd
    echo "error: ", e.msg
    quit(QuitFailure)

proc checkBindingsDiff(regenCmd: string, paths: openArray[string]) =
  # On a diff, print a remediation hint instead of a bare diff wall. Re-quitting
  # non-zero also dodges the nimble ≥2.2.10 exit-0-on-failure footgun (runOrQuit).
  try:
    exec "git diff --exit-code -- " & paths.join(" ")
  except OSError:
    echo "Checked-in bindings are stale. Run `" & regenCmd & "` and commit the result."
    quit(QuitFailure)

proc sanFlags(san: string): string =
  # Each --passC / --passL adds one literal flag to the C compiler / linker
  # invocation — avoids any quoting ambiguity that arises from putting
  # space-separated flags inside a single --passC argument.
  #
  # `asan-ubsan` enables LeakSanitizer too: ASan includes LSan, so leaks are
  # reported when ASAN_OPTIONS=detect_leaks=1 (set from tests/e2e/sanitizer.env).
  case san
  of "none", "":
    ""
  of "asan-ubsan":
    " --passC:-fsanitize=address,undefined" & " --passC:-fno-sanitize-recover=all" &
      " --passC:-fno-omit-frame-pointer" & " --passC:-g" &
      " --passL:-fsanitize=address,undefined"
  of "tsan":
    " --passC:-fsanitize=thread" & " --passC:-fno-omit-frame-pointer" & " --passC:-g" &
      " --passC:-O1" & " --passL:-fsanitize=thread"
  else:
    raise newException(ValueError, "unknown NIM_FFI_SAN: " & san)

proc assertSanitizerLinked(bin, san: string) =
  ## Fails the task when the already-built `bin` carries no sanitizer runtime.
  if sanFlags(san).len == 0:
    return

  when defined(windows):
    return

  let nm = findExe("nm")
  if nm.len == 0:
    echo "nm not found: skipping the sanitizer link check"
    return

  let sym = if san == "tsan": "__tsan_" else: "__asan_"
  let scan =
    "\"" & nm & "\" -D \"" & bin & "\" 2>/dev/null | grep -q " & sym & " || \"" & nm &
    "\" \"" & bin & "\" 2>/dev/null | grep -q " & sym
  try:
    exec scan
  except OSError:
    echo "SANITIZER_NOT_LINKED: " & bin & " references no " & sym & "* symbol: sanFlags(" &
      san & ") no longer links the sanitizer"
    quit(QuitFailure)

proc mmModes(): seq[string] =
  ## Memory-management modes to build under, selected by NIM_FFI_MM (empty = both).
  case getEnv("NIM_FFI_MM", "")
  of "orc":
    @[nimFlagsOrc]
  of "refc":
    @[nimFlagsRefc]
  else:
    @[nimFlagsOrc, nimFlagsRefc]

func sanitizerEnvKeys(san: string): seq[string] =
  case san
  of "asan-ubsan":
    @["ASAN_OPTIONS", "UBSAN_OPTIONS", "LSAN_OPTIONS"]
  of "tsan":
    @["TSAN_OPTIONS"]
  else:
    @[]

func envFileValue(lines: openArray[string], key: string): string =
  for line in lines:
    if line.startsWith(key & "="):
      return line[key.len + 1 .. ^1]
  ""

proc applySanitizerEnv(san: string) =
  ## Sets the tests/e2e/sanitizer.env options for `san`; a key the env already sets wins.
  let envFile = thisDir() & "/tests/e2e/sanitizer.env"
  let lines = readFile(envFile).splitLines()
  for key in sanitizerEnvKeys(san):
    let value = lines.envFileValue(key)
    if value.len == 0:
      echo envFile & " has no " & key
      quit(QuitFailure)

    if not existsEnv(key):
      putEnv(key, value.replace("@REPO_ROOT@", thisDir()))
    echo key & "=" & getEnv(key)

proc hostTriple(): string =
  let info = thisDir() / "tests/e2e/ticker/rust_bindings/rustc-vV.txt"
  exec "rustc -vV > " & quoteShell(info)
  for line in readFile(info).splitLines():
    if line.startsWith("host: "):
      return line["host: ".len .. ^1]
  echo "rustc -vV reported no host triple"
  quit(QuitFailure)

proc genBindingsCmd(flags, src: string, langs = "rust", outDir = ""): string =
  ## One `nim c` that emits `langs` (comma-separated) from `src`. Output dir and
  ## embedded source path default to `<lang>_bindings/` next to `src`; `outDir`
  ## overrides every language. `--compileOnly` is enough because the binding
  ## files are written during macro expansion — nothing is linked.
  var cmd =
    "nim c " & flags & " -d:ffiGenBindings -d:targetLang=" & langs & " --compileOnly"
  if outDir.len > 0:
    cmd.add " -d:ffiOutputDir=" & outDir
  cmd.add " " & src
  cmd

proc checkCrossTargetCodegenPaths() =
  ## Code generation runs inside the compiler process, so its filesystem paths
  ## must follow the build OS even when the generated library targets another OS.
  let testRoot = getTempDir() / "nim_ffi_cross_codegen"
  let workDir = testRoot / "work"
  let outDir = testRoot / "bindings"
  let nimcache = testRoot / "nimcache"
  let source = thisDir() / echoSrc
  let targetOs = when defined(windows): "linux" else: "windows"

  rmDir(testRoot)
  mkDir(workDir)

  withDir(workDir):
    # No -d:ffiSrcPath: the embedded source path is derived for the build OS,
    # so a cross target must not need an override to get a usable one.
    runOrQuit genBindingsCmd(
      nimFlagsOrc & " --os:" & targetOs & " --cpu:amd64 --nimcache:" & nimcache,
      source,
      "c,cpp,rust,cddl",
      outDir,
    )

  let expected = [
    "echo.h", "nim_ffi_prelude.h", "nim_ffi_cbor.h", "echo.hpp", "CMakeLists.txt",
    "Cargo.toml", "build.rs", "src/lib.rs", "src/ffi.rs", "src/types.rs", "src/api.rs",
    "echo.cddl",
  ]
  var missing: seq[string]
  for path in expected:
    if not fileExists(outDir / path):
      missing.add(path)

  rmDir(testRoot)
  if missing.len > 0:
    echo "Cross-target codegen wrote files outside ffiOutputDir: " & missing.join(", ")
    quit(QuitFailure)

task buildffi, "Compile the library":
  runOrQuit "nim c " & nimFlagsOrc & " --app:lib --noMain ffi.nim"

task test, "Run all tests under --mm:orc and --mm:refc":
  for flags in [nimFlagsOrc, nimFlagsRefc]:
    for t in unitTests:
      runOrQuit "nim c -r " & flags & " tests/unit/" & t & ".nim"

task bench_ffi_submit,
  "Concurrent-submit stress + scaling gate for sendRequestToFFIThread":
  # Honors NIM_FFI_SAN / NIM_FFI_MM like test_sanitized so CI drives it under
  # asan-ubsan and tsan; FFI_SUBMIT_PER_THREAD sets per-thread volume.
  let san = getEnv("NIM_FFI_SAN", "none")
  let extra = sanFlags(san)
  applySanitizerEnv(san)
  for flags in mmModes():
    runOrQuit "nim c -r " & flags & " -d:danger" & extra &
      " tests/bench/bench_ffi_submit.nim"

proc buildPerfbenchLib(flags: string) =
  ## Builds libperfbench for the perf harness. The cpp_bindings cmake template
  ## builds Nim libs as debug orc — useless for perf numbers — so the harness
  ## builds the dylib itself: -d:danger to match the tests/bench methodology,
  ## `flags` supplying the mm.
  mkDir "tests/perf/build"
  var cmd =
    "nim c " & flags & " -d:danger --app:lib --noMain --nimMainPrefix:libperfbench"
  when defined(windows):
    # mingw gcc emits no import library unless told to; MSVC consumers need it.
    cmd.add " --passL:-Wl,--out-implib,tests/perf/build/perfbench.lib"
    cmd.add " -o:tests/perf/build/perfbench.dll"
  elif defined(macosx):
    cmd.add " -o:tests/perf/build/libperfbench.dylib"
  else:
    cmd.add " -o:tests/perf/build/libperfbench.so"
  cmd.add " " & perfbenchSrc
  runOrQuit cmd

task genbindings_cpp_perfbench, "Generate C++ bindings for the perf bench library":
  runOrQuit genBindingsCmd(nimFlagsOrc, perfbenchSrc, "cpp")

task perf_cpp_e2e,
  "Build and run the C++ e2e perf harness (NIM_FFI_MM matrix, -d:danger; NIM_FFI_PERF_* knobs)":
  # Not part of `test` — timing is a measurement, not a gate. The driver still
  # exits non-zero on any correctness failure (bad reply, lost event).
  runOrQuit "nimble genbindings_cpp_perfbench"
  for flags in mmModes():
    echo "\n=== perf_cpp_e2e: " & flags & " (danger) ==="
    buildPerfbenchLib(flags)
    runOrQuit "cmake -S tests/perf/cpp -B tests/perf/cpp/build -DCMAKE_BUILD_TYPE=Release"
    runOrQuit "cmake --build tests/perf/cpp/build --config Release"
    when defined(windows):
      runOrQuit "tests/perf/build/perf_driver.exe"
    else:
      runOrQuit "tests/perf/build/perf_driver"

task test_cpp_e2e, "Build and run the C++ end-to-end tests for the timer example":
  # Regenerate the C++ bindings so the suite always runs against fresh codegen.
  runOrQuit "nimble genbindings_cpp"
  runOrQuit "nimble genbindings_cpp_echo"
  runOrQuit "nimble genbindings_ticker"
  # Reset the cache: a previous *_sanitized configure left the sanitizer on.
  runOrQuit "cmake -S tests/e2e/cpp -B tests/e2e/cpp/build" &
    " -DNIM_FFI_MM=orc -DNIM_FFI_SANITIZER=none"
  runOrQuit "cmake --build tests/e2e/cpp/build --config Debug"
  # `-C Debug` is required on Windows multi-config generators because
  # gtest_discover_tests(PRE_TEST) loads per-config include files; harmless on
  # single-config generators (Make/Ninja) on Linux/macOS.
  runOrQuit "ctest --test-dir tests/e2e/cpp/build --output-on-failure -C Debug"

task test_c_e2e, "Build and run the C end-to-end tests (timer + echo)":
  # Regenerate the C bindings so the suite always runs against fresh codegen.
  runOrQuit "nimble genbindings_c"
  runOrQuit "nimble genbindings_c_echo"
  # Reset the cache: a previous *_sanitized configure left the sanitizer on.
  runOrQuit "cmake -S tests/e2e/c -B tests/e2e/c/build" &
    " -DNIM_FFI_MM=orc -DNIM_FFI_SANITIZER=none"
  runOrQuit "cmake --build tests/e2e/c/build --config Debug"
  runOrQuit "ctest --test-dir tests/e2e/c/build --output-on-failure -C Debug"

proc runExample(dir: string, exe = "my_timer_example") =
  runOrQuit "cmake -S " & dir & " -B " & dir & "/build"
  runOrQuit "cmake --build " & dir & "/build --config Debug"
  # Visual Studio is multi-config: the binary lands under build/Debug/.
  when defined(windows):
    runOrQuit dir & "/build/Debug/" & exe & ".exe"
  else:
    runOrQuit dir & "/build/" & exe

task run_examples, "Build and run the C and C++ example programs":
  runOrQuit "nimble genbindings_c"
  runOrQuit "nimble genbindings_cpp"
  runExample("examples/timer/c_bindings")
  runExample("examples/timer/cpp_bindings")
  runOrQuit "nimble genbindings_cpp_poll"
  runExample("examples/timer/cpp_poll_bindings")

task run_examples_poll, "Build and run the poll-mode C++ example program":
  runOrQuit "nimble genbindings_cpp_poll"
  runExample("examples/timer/cpp_poll_bindings")

task run_examples_rust, "Build and run the Rust example programs":
  const manifest = "examples/timer/rust_bindings/Cargo.toml"
  for example in ["sync_main", "sync_client", "tokio_main", "tokio_client"]:
    runOrQuit "cargo run --locked --manifest-path " & manifest & " --example " & example

task test_rust_e2e,
  "Run the Rust listener-lifetime tests against the ticker fixture, under ASan when NIM_FFI_SAN=asan-ubsan":
  runOrQuit "nimble genbindings_ticker"
  var cmd =
    "cargo test --locked --manifest-path tests/e2e/ticker/rust_bindings/Cargo.toml"
  if getEnv("NIM_FFI_SAN", "none") == "asan-ubsan":
    applySanitizerEnv("asan-ubsan")
    # The sanitizer flag is nightly-only; RUSTC_BOOTSTRAP unlocks it on stable.
    putEnv("RUSTC_BOOTSTRAP", "1")
    putEnv("RUSTFLAGS", "-Zsanitizer=address")
    # LSan then sees the Nim heap, which still points at the boxes that a failed destroy keeps.
    putEnv("NIM_FFI_EXTRA_ARGS", "-d:useMalloc")
    # Rust links the LLVM ASan runtime, which prints raw offsets without llvm-symbolizer, and lsan.supp then matches no frame.
    let symbolizer = findExe("llvm-symbolizer")
    if symbolizer.len == 0:
      echo "llvm-symbolizer is not on PATH; the LSan suppressions need symbolized frames"
      quit(QuitFailure)
    putEnv("ASAN_SYMBOLIZER_PATH", symbolizer)
    # An explicit target keeps the flag off build.rs and the proc macros.
    cmd.add " --target " & hostTriple()
  runOrQuit cmd

task test_sanitized,
  "Run all unit tests under a sanitizer (NIM_FFI_SAN) and mm (NIM_FFI_MM)":
  let san = getEnv("NIM_FFI_SAN", "none")
  let extra = sanFlags(san)
  applySanitizerEnv(san)
  for flags in mmModes():
    for t in unitTests:
      runOrQuit "nim c -r " & flags & extra & " tests/unit/" & t & ".nim"
      assertSanitizerLinked("tests/unit/" & t, san)

task test_cpp_e2e_sanitized,
  "Build and run the C++ e2e tests with a sanitizer (NIM_FFI_SAN) and mm (NIM_FFI_MM)":
  let mm = getEnv("NIM_FFI_MM", "orc")
  let san = getEnv("NIM_FFI_SAN", "none")
  applySanitizerEnv(san)
  runOrQuit "nimble genbindings_cpp"
  runOrQuit "nimble genbindings_cpp_echo"
  runOrQuit "nimble genbindings_ticker"
  runOrQuit "cmake -S tests/e2e/cpp -B tests/e2e/cpp/build" & " -DNIM_FFI_MM=" & mm &
    " -DNIM_FFI_SANITIZER=" & san
  runOrQuit "cmake --build tests/e2e/cpp/build --config Debug -j"
  runOrQuit "ctest --test-dir tests/e2e/cpp/build --output-on-failure -C Debug"

task test_c_e2e_sanitized,
  "Build and run the C e2e tests (timer + echo) with a sanitizer (NIM_FFI_SAN) and mm (NIM_FFI_MM)":
  let mm = getEnv("NIM_FFI_MM", "orc")
  let san = getEnv("NIM_FFI_SAN", "none")
  applySanitizerEnv(san)
  runOrQuit "nimble genbindings_c"
  runOrQuit "nimble genbindings_c_echo"
  runOrQuit "cmake -S tests/e2e/c -B tests/e2e/c/build" & " -DNIM_FFI_MM=" & mm &
    " -DNIM_FFI_SANITIZER=" & san
  runOrQuit "cmake --build tests/e2e/c/build --config Debug -j"
  runOrQuit "ctest --test-dir tests/e2e/c/build --output-on-failure -C Debug"

task genbindings_rust, "Generate Rust bindings for the timer example":
  runOrQuit genBindingsCmd(nimFlagsOrc, timerSrc, "rust")
  runOrQuit genBindingsCmd(nimFlagsRefc, timerSrc, "rust")

task genbindings_cddl, "Generate CDDL schema for the timer example":
  runOrQuit genBindingsCmd(nimFlagsOrc, timerSrc, "cddl")

task genbindings_cpp, "Generate C++ bindings for the timer example":
  runOrQuit genBindingsCmd(nimFlagsOrc, timerSrc, "cpp")
  runOrQuit genBindingsCmd(nimFlagsRefc, timerSrc, "cpp")

task genbindings_cpp_poll,
  "Generate the timer example's C++ bindings for the poll model":
  # The same source as the callback bindings; only the model differs.
  runOrQuit genBindingsCmd(
    nimFlagsOrc & " -d:ffiPollMode", timerSrc, "cpp", "cpp_poll_bindings"
  )

task genbindings_cpp_echo, "Generate C++ bindings for the echo example":
  runOrQuit genBindingsCmd(nimFlagsOrc, echoSrc, "cpp")
  runOrQuit genBindingsCmd(nimFlagsRefc, echoSrc, "cpp")

task genbindings_ticker, "Generate C++ and Rust bindings for the ticker e2e fixture":
  runOrQuit genBindingsCmd(nimFlagsOrc, tickerSrc, "cpp,rust")

task genbindings_c, "Generate C bindings for the timer example":
  runOrQuit genBindingsCmd(nimFlagsOrc, timerSrc, "c")
  runOrQuit genBindingsCmd(nimFlagsRefc, timerSrc, "c")

task genbindings_c_echo, "Generate C bindings for the echo example":
  runOrQuit genBindingsCmd(nimFlagsOrc, echoSrc, "c")
  runOrQuit genBindingsCmd(nimFlagsRefc, echoSrc, "c")

task test_cross_target_codegen_paths,
  "Verify cross-target codegen writes through build-OS paths":
  checkCrossTargetCodegenPaths()

task check_bindings_rust, "Verify checked-in Rust bindings match Nim source":
  runOrQuit "nimble genbindings_rust"
  checkBindingsDiff(
    "nimble genbindings_rust",
    [
      "examples/timer/rust_bindings/Cargo.toml",
      "examples/timer/rust_bindings/build.rs",
      "examples/timer/rust_bindings/src",
      # Hand-written, but inside the generated tree: diff them so codegen can
      # never overwrite or drop the crate examples CI runs.
      "examples/timer/rust_bindings/examples",
    ],
  )

task check_bindings_cpp, "Verify checked-in C++ bindings match Nim source":
  runOrQuit "nimble genbindings_cpp"
  runOrQuit "nimble genbindings_cpp_echo"
  checkBindingsDiff(
    "nimble genbindings_cpp && nimble genbindings_cpp_echo",
    [
      "examples/timer/cpp_bindings/my_timer.hpp",
      "examples/timer/cpp_bindings/CMakeLists.txt",
      "examples/echo/cpp_bindings/echo.hpp", "examples/echo/cpp_bindings/CMakeLists.txt",
    ],
  )

task check_bindings_c, "Verify checked-in C bindings match Nim source":
  runOrQuit "nimble genbindings_c"
  runOrQuit "nimble genbindings_c_echo"
  checkBindingsDiff(
    "nimble genbindings_c && nimble genbindings_c_echo",
    [
      "examples/timer/c_bindings/my_timer.h",
      "examples/timer/c_bindings/nim_ffi_prelude.h",
      "examples/timer/c_bindings/nim_ffi_cbor.h",
      "examples/timer/c_bindings/CMakeLists.txt", "examples/echo/c_bindings/echo.h",
      "examples/echo/c_bindings/nim_ffi_prelude.h",
      "examples/echo/c_bindings/nim_ffi_cbor.h",
      "examples/echo/c_bindings/CMakeLists.txt",
    ],
  )

task check_bindings_cddl, "Verify the checked-in CDDL schema matches Nim source":
  runOrQuit "nimble genbindings_cddl"
  checkBindingsDiff(
    "nimble genbindings_cddl", ["examples/timer/cddl_bindings/my_timer.cddl"]
  )

task check_bindings, "Verify all checked-in example bindings match Nim source":
  runOrQuit "nimble test_cross_target_codegen_paths"
  runOrQuit "nimble check_bindings_rust"
  runOrQuit "nimble check_bindings_cpp"
  runOrQuit "nimble check_bindings_c"
  runOrQuit "nimble check_bindings_cddl"
