# Changelog

All notable changes to this project are documented in this file.

## [Unreleased]

Breaking release. The `abi = c` wire is gone and CBOR is the only wire; the C
binding drops `NimFfiStr` for `const char*` and renames `NIMFFI_RET_ERROR` to
`NIMFFI_RET_ERR`; the event-queue defines gain an `ffi` prefix; an event-queue
overflow drops and counts instead of wedging the context; and `not_responding`
/ `responding` carry a `reason`.

New surface: the poll mode (`-d:ffiPollMode`) with C and C++ hosts and a typed
C++ client, reverse FFI (`{.ffiReverse.}`, `{.ffiReverseEvent.}`), `{.ffi.}`
routing by signature shape, pooled contexts that are recycled,
`<lib>_shutdown()`, and per-call timeouts and progress callbacks in the Rust and
C++ bindings. The poll mode and reverse FFI are experimental.

### Added
- **The poll mode (`-d:ffiPollMode`), experimental.** The same source exports a
  second ABI with no callbacks: a request export returns a request id, and the
  host reads replies, events and reverse calls as messages from `<lib>_poll()`,
  on its own thread. `<lib>_poll_fd()` gives a handle to wait on, for a host
  with its own event loop. The context starts no event thread and emits no
  listener exports. The poll ABI and its hosts can still change between minor
  releases.
- **A typed C++ client for the poll mode.** Under `-d:ffiPollMode` the C++
  generator emits the poll-shaped declarations and a `<Lib>Ctx` class over
  `nim_ffi::Host`: `create(...)`, one typed method per proc (static ones
  included), `addOn<Event>Listener` per event, `emit<Name>` per
  `{.ffiReverseEvent.}`, `on<Name>(handler)` with a one-shot `Responder<T>` per
  `{.ffiReverse.}`, and the host's `runLoop()`, `poll()`, `stop()` and `fd()`.
  It writes `nim_ffi_host.hpp` and `nim_ffi.h` beside the header, and its
  `CMakeLists.txt` builds the library with `-d:ffiPollMode`.
- **Poll-mode liveness reports carry their `reason`.** The three liveness
  messages now hold the CBOR of `{reason}`, and `nim_ffi::Host` hands them to
  `onEvent` as `not_responding` and `responding`. `Host::reattach()` moves an
  attached host to another context in one step.
- **CMake knobs for the shared library build.** `nim_ffi_lib.cmake` takes
  `NIM_FFI_MODE_ARGS` and `NIM_FFI_LIB_OUT_DIR`, and on macOS a first build
  gets its build rpath.
- **The C header of the poll-mode host.** `ffi/poll_host/c/nim_ffi.h` declares what a
  `-d:ffiPollMode` library hands out to a host: the `PollResult` message and its
  `NIMFFI_MSG_*` kinds, the `NIMFFI_RET_*` codes and `nimffi_name_id()`. A test
  keeps it equal to `ffi/ret_codes.nim` and `ffi/ffi_msg.nim`.
- **C++ host for poll mode** (`ffi/poll_host/cpp/nim_ffi_host.hpp`). A header-only C++17
  wrapper over `ffi/poll_host/c/nim_ffi.h` that drains a context's message queue for you,
  so C++ apps don't have to write that loop themselves. It never starts a thread.
  - `call()` sends a request and waits for its reply on the calling thread;
    `submit()` sends one and delivers the reply to a callback later.
  - Events and reverse calls are handled by `runLoop()` (blocks until `stop()`,
    for apps without an event loop) or `poll()` (handles what's waiting and
    returns, for apps with their own loop; call it each tick or when `fd()` is
    readable).
  - `attach()` uses a context the library owns (e.g. its static context)
    without destroying it.
  - Handlers running longer than 50 ms trigger `onSlowHandler` (logs to stderr
    by default; limit set with `setSlowHandlerLimit`), since they delay every
    message behind them.
  - Define `NIM_FFI_NO_RUNLOOP` to drop `runLoop()` and its `<poll.h>` /
    `<windows.h>` include.
- Under `-d:ffiPollMode` the generated `<lib>.h` declares the poll shape (the
  message, every export as `(ctx, req, len, id_out)`, the fixed exports, the
  codecs) instead of the callback ABI.
- Two event names, or two reverse-call names, of one library that hash to the same
  `nameId` are now a compile error: a polled message carries that id instead of
  the name, so the host could not tell them apart.
- **Typed listeners for the liveness events.** The C, C++ and Rust bindings now
  have a typed registration for `not_responding` and `responding`, with no
  `{.ffiEvent.}` declared: C `<lib>_ctx_add_not_responding_listener`, C++
  `addOnNotRespondingListener`, Rust `add_not_responding_listener`. They share the
  decoder of declared events. Both payloads carry `reason` (`NotRespondingReason`:
  `heartbeat` or `queueFull`), so a host tells a wedged FFI thread from a sustained
  queue overflow. The builtin C typedefs are guarded, so two library headers fit in
  one translation unit. The CDDL schema does not list the builtin types. The raw
  `add_event_listener` still works, and stays the way to receive
  `reverse_worker_blocked` and `reverse_worker_recovered`.
- **Rust: per-call timeout.** `ctx.with_timeout(Some(d)).echo(..)` and
  `.echo_async(..)` override the ctx default for one call; `with_timeout(None)`
  waits for the terminal `RET_OK`/`RET_ERR` with no Rust-side limit. Instance
  methods now live on a generated `<Lib>Calls` view the ctx derefs to, so
  existing `ctx.echo(..)` calls are unchanged. A Rust-side timeout only stops
  the wait: the Nim handler runs to completion. Statics and `create` /
  `new_async` still take a plain `Duration` (always bounded).
- **C++: per-call timeout, same shape as Rust.** `ctx->withTimeout(limit)`
  returns a `<Lib>Calls` view whose sync and `*Async` calls use `limit`;
  `std::nullopt` waits with no limit. The ctx derives from the view, so
  `ctx->echo(..)` is unchanged. `*Async` no longer runs the sync call on a
  thread: the callback settles the future, and a shared timer enforces a limit.
  Statics and `create` still take a plain `milliseconds`.
- **Progress callback (Rust and C++).** `with_progress(f)` (Rust) and
  `withProgress(f)` (C++) on a ctx or a calls view call `f(elapsed)` each time a
  handler still runs (`RET_STALE_WARN`, about every 5 s). The callback runs on a
  library thread and may still fire after a timeout, until the handler ends.
- `ffi/ffi_wake.nim`: a level-triggered wake signal whose handle a host can wait
  on, built on each OS's own primitive (eventfd on Linux, a kqueue with an
  `EVFILT_USER` event on macOS and the BSDs, a manual-reset Event on Windows).
  The poll mode uses it to tell a host that a message waits.
- `declareLibrary` exports `<lib>_shutdown()`, declared in the generated C and
  C++ headers and wrapped by the Rust crate as `<Lib>Ctx::shutdown()`. It stops
  every context the pool still holds, the `{.ffiStatic.}` one included, and
  returns 0 when they all stopped. A context the host still owned runs its
  `{.ffiDtor.}` on the way out and is then quarantined, so a later call on it
  fails instead of queueing to a thread that is gone.
- Experimental reverse FFI (#153). `{.ffiReverse.}` declares a bodyless proc
  that the host implements at runtime through `<lib>_set_<wire>_impl` and
  answers through `<lib>_reverse_reply`, under a per-call deadline.
  `{.ffiReverseEvent.}` declares a handler that runs when the host calls
  `<lib>_emit_<wire>`. The C, C++ and Rust bindings get typed helpers: the C
  ones that encode return `NIMFFI_RET_ERR` with the reason in a `char** err`,
  and the C++ and Rust ones return `Result<void>` / `Result<(), String>` whose
  error names the operation, the wire name and the encode error or
  `NIMFFI_RET_*` code.
- Host implementations run on per-context reverse worker threads
  (`-d:ffiReverseWorkers`, default 1), never on the FFI thread, and may block.
  An implementation is called with `(ctx, call_id, args, args_len, user_data)`,
  where `ctx` is the token of the context that made the call; the C reply
  helpers take it, so a reply deferred past a destroy fails cleanly. At most
  `-d:ffiReverseQueueDepth` calls (default 1024) wait for one. A worker stuck past
  `ReverseWorkerStallMs` emits `reverse_worker_blocked`; an unanswered or
  queue-full call emits `reverse_call_timeout`. A recycle that
  outlasts a running implementation quarantines the slot with
  `RecycleFailure.ReverseImplBlocked`.
- `<lib>_set_<wire>_impl` takes a `release` callback: the library owns
  `user_data` and releases it after the last running invocation, so replacing
  an implementation from any thread, or from inside itself, is safe. The C++
  and Rust bindings use it, and catch an exception or a panic in the
  implementation. Replies are first-wins, lengths are checked before use, and
  a reverse call fails at once once a recycle or shutdown has begun.
- `ffiReverseImplemented(wire)` and `ffiReverseMissing(wires)` tell code on the
  FFI processing thread which host implementations are registered, so a library
  can reject an unfulfilled interface up front instead of on its first call.
  They return a `Result`, an error off the FFI thread, and are meaningful in a
  request the host sends after registering, not in the `{.ffiCtor.}`. Wire
  names resolve to impl ids at compile time.
- Each `{.ffi.}` proc's `##` doc comment reaches the generated C header as a
  `/** ... */` block above the declaration and its wrapper.
- `genBindings()` fails compilation when a library declares an `{.ffiCtor.}` but
  no `{.ffiDtor.}`, so the context a constructor builds always has a way to be
  released.
- `{.ffiEvent.}` now accepts multiple parameters. The macro synthesises and
  registers an envelope object (`<WireNamePascalCase>Payload`) whose fields are
  the parameters and dispatches an instance of it, so multi-field events no
  longer need a hand-written payload type. A single parameter still rides the
  wire directly (a scalar, or an existing `{.ffi.}` object). The foreign
  bindings gain the envelope as a first-class struct plus a typed handler.
- `{.ffiExport.}`, for simple synchronous C exports, from the 0.2 line. Each
  wrapper carries `raises: []` and catches every exception of the body, because
  an exception must not cross the C ABI. A return type with no C ABI mapping is
  a compile error. `int` maps to `long long`, so a 64-bit value keeps its full
  width. A `string` return rides in a buffer that belongs to the calling thread
  and stays valid until that thread calls another string export.
- Pooled FFI contexts are recycled instead of destroyed. Each slot builds its
  worker thread, its event thread and its signal fds once, then reuses them, so
  repeated create/destroy no longer churns fds past `FD_SETSIZE`. The `ffiDtor`
  asks the FFI thread to drain the in-flight handlers, free the library and
  return the slot, while the threads stay alive. A recycle also fails every
  request still queued for that slot, because such a request carries the
  `userData` of a host that is gone.
- `{.ffi.}` now picks the path from the shape of the signature. One pragma
  covers the context method, the static call, the synchronous export, the
  destructor and the event. `ffi/internal/ffi_route.nim` holds the rules:

  | Shape | Path |
  |---|---|
  | The first parameter is the library type or an `{.ffiHandle.}` type | Context method |
  | No receiver, and the result is `Future[Result[T, string]]` | Static call |
  | No parameters, and the result is a plain Nim type | Synchronous export |
  | A library receiver, and no result or `Future[void]` | Destructor |
  | A payload parameter, and no result | Event |

  Every shape that the router claims failed to compile under any other pragma
  before, so the router only turns a compile error into the intended meaning.

  `{.ffiStatic.}`, `{.ffiExport.}`, `{.ffiDtor.}` and `{.ffiEvent.}` still work.
  Each one now asserts its shape and names the right pragma when the shape does
  not match.

  `{.ffiCtor.}` stays explicit, because its shape is not free. A ctor differs
  from a static call by one token: the type inside `Result`. A static call that
  returns the library type builds today and exports a working C symbol, so a
  router would silently give it the ctor ABI instead.

### Changed
- **`not_responding` and `responding` carry a `reason`.** `heartbeat` means the
  FFI thread stalled and the context needs a recreate. `queueFull` means
  sustained event-queue overflow, which recovers on its own. Each reason latches
  and emits its own pair, so a `responding` ends only its own reason. The CBOR
  payload gains a `reason` field; a decoder that rejects unknown fields must
  update. Poll mode already had separate `not_responding` kinds
  (`MsgNotRespondingHeartbeat`, `MsgNotRespondingQueueFull`); its one
  `MsgResponding` kind names the reason that ends in its payload.
- **C++: declared event listeners keep the first letter of the event name.**
  An `{.ffiEvent.}` name with no `On` prefix lost its first two letters:
  `fooBar` gave `addOnOBarListener`. It now gives `addOnFooBarListener`. A name with
  the `On` prefix keeps its old method name. Rename the call sites of the
  affected listeners.
- **An event-queue overflow drops and counts; it no longer wedges the context.**
  A full queue used to set a sticky flag that refused every later request until
  the context was recycled. Now the event is dropped and counted per reason
  (`ringFull`, `byteCapExceeded`, `allocFailed`), and requests keep running.
  `dispatchFFIEvent` and `dispatchFFIEventCbor` yield a discardable `EnqueueResult`, so the producer can
  react to a drop. `eventDrops(ctx)` returns the counts since the current owner
  claimed the context.
- **The event queue has a byte cap.** `-d:ffiMaxEventQueueBytes` (default 4 MiB)
  limits the name and payload bytes queued at once, beside the slot count.
- **`not_responding` fires on sustained overflow only.** Drops must go on for
  `-d:ffiEventOverflowSustainMs` (default 1000) before the notice, and a burst
  gives none. `responding` follows when the drops stop for the same time. The
  event thread drains one ring's worth or a quarter of that window per pass,
  whichever ends first, so a full ring or a slow listener cannot starve the
  check.
- **`ffi_poll` is exported from `ffi` only under `-d:ffiPollMode`.** It was
  exported in every mode; nothing in the repo used it outside poll mode.
- **Poll-mode C exports return a request id instead of taking a callback.** A
  request export is `(ctx, req, len, req_id)` and returns a code; a ctor is
  `(req, len, ctx_out, req_id)` and hands the token back at once. A refusal
  says why through the new `<lib>_last_error()` (thread-local), and
  `<lib>_static_ctx()` names the context `{.ffiStatic.}` replies arrive on.
  `{.ffiRaw.}` is a compile error under `-d:ffiPollMode`.
- **FFI parameter names no longer collide with generated request internals.**
  Names such as `callback`, `userData`, `T`, and `request` remain available to
  user APIs and keep their original CBOR field names.
- **Cross-compiled bindings now land in `ffiOutputDir`.** `genBindings` joined
    paths with the target OS's separator, so building for another OS wrote
    backslash-named files into the working directory. `nim check` now fails with a
    diagnostic instead of silently skipping generation; pass
    `--experimental:vmopsDanger`, or generate with `nim c --compileOnly`.
- **The generated `NIMFFI_RET_*` codes come from the Nim constants.** The four
  codes were typed by hand in the C template, the C++ template and the Rust
  generator, and they had already drifted: the C header defined
  `NIMFFI_RET_ERROR` where every other copy defined `NIMFFI_RET_ERR`. All three
  generators now render their block from `ffi/ret_codes.nim`, so the C header
  spells the failure code `NIMFFI_RET_ERR` and the Rust crate gains the
  `NIMFFI_RET_ERR` constant it lacked. A C host that used the old name must
  rename it.
- **`<lib>_ctx_destroy` now takes the library's threads down with the last
  context.** A destroy still recycles, handing the slot's thread pair to the next
  owner; once no context is live the pool joins that pair, and the next create
  restarts it. Before, those threads outlived every destroy, so the C runtime
  finalized the library under them and the process crashed at exit. A cycle still
  costs no fd: the slot keeps its `ThreadSignalPtr`s, and each thread closes its
  chronos dispatcher on the way out.
- **The event-queue defines are `ffi`-prefixed.** `-d:EventQueueCapacity`,
  `-d:MaxEventPayloadBytes` and `-d:MaxEventNameBytes` are now
  `-d:ffiEventQueueCapacity`, `-d:ffiMaxEventPayloadBytes` and
  `-d:ffiMaxEventNameBytes`, so they cannot collide with another package's
  defines. The Nim constant names are unchanged.
- **A submit is rejected once its queue is full.** The ingress queue took every
  request a producer offered, so a producer faster than the FFI thread, or any
  producer once that thread is wedged, grew memory without bound. A submit is
  now rejected once its ingress queue holds `-d:ffiRequestQueueDepth` (1024)
  requests. Ingress is sharded over 16 queues, so a context holds at most 16384
  requests. The rejection comes back as the error the submit already returns,
  which the generated entry points report as `RET_ERR` through the callback.
  `-d:ffiMaxRequestPayloadBytes` caps the CBOR buffer of one request. It
  defaults to `0` (unlimited): the size bound is a host responsibility, and a
  host that forwards untrusted bytes must cap them.

### Removed
- **`NimFfiStr` and its `nimffi_str()` wrapper are gone from the C binding.** A
  Nim `string`/`cstring` now maps to a plain `const char*`, so a request field
  takes a string literal directly (`EchoRequest req = {"hello"}`) and a reply
  string is read without `.data`. The pointer-to-length pair only ever carried
  a length C could already get from `strlen`, at the cost of a wrapper call at
  every call site. The one behaviour lost is a string carrying embedded NUL
  bytes, which now truncates at the first one — `seq[byte]`/`NimFfiBytes`
  remains the binary-safe type. C++, Rust and Go bindings are unaffected; they
  never used these types.
- **The `abi = c` wire is gone; CBOR is the only wire.** `declareLibrary` takes
  the library name and its type alone, and no annotation accepts an
  `"abi = ..."` argument. With it go the `_CWire` companions and their codec
  (`c_macro_helpers.nim`, `c_wire.nim`), the CBOR-free scalar fast path
  (`ffi_scalar.nim`, `-d:ffiAllowScalarSkip`), the second C header shape
  (`generateCAbiLibHeader`), `examples/echo/c_abi_bindings/`, and the
  `*_c_abi_*` tasks, tests and CI jobs, along with the `bench_codec` benchmark
  that compared the two wires. A 0.3.x library that declared `abi = c` moves to
  CBOR by dropping the argument and regenerating its bindings.
- **`ffi/logging.nim`**, 98 vendored lines that every FFI thread called on
  start. Each call re-installed the process-global chronicles writer, so up to
  32 threads raced on it, and the module reconfigured the log level of the host
  that loads the library. The repo compiles with a single chronicles sink, so
  the writer install was a no-op anyway and only the level change survived.
  A host configures chronicles itself.
- `declareLibrary`'s `headerBanner` argument, which nothing passed.
- `SharedSeq` / `allocSharedSeq` / `deallocSharedSeq` / `toSeq` from
  `ffi/alloc.nim`, `cborFreeShared`, `eventQueueLen`, and the `git_version`
  define: no call sites outside their own tests.
- Nimble tasks `genbindings_example`, `test_alloc`, `test_ffi`, `test_serial`
  and `bench_codec`, plus the unused `taskpools` dependency in `ffi.nimble` and
  both example `.nimble` files. The example `.nimble` files keep `build` only:
  their `genbindings_*` copies duplicated the root tasks.

### Fixed
- **An `{.ffiEvent.}` payload that is not a struct generates valid bindings**
  (#176). With a `seq[byte]`, `seq[T]`, `Option[T]`, `string` or `int` payload the
  C, C++ and Rust generators wrote the Nim type name, so the bindings did not
  compile. The payload now maps like any other field, e.g. `seq[byte]` is
  `NimFfiBytes` in C, and the Rust crate gets its `serde_bytes` dependency. The
  crate also gets it for a `{.ffiReverse.}` call whose args or reply is bytes.
- **A bad request buffer is refused instead of crashing the host** (#211). A
  `{.ffiCtor.}` export read through a NULL pointer that came with a non-zero
  length, and a length above `int.high` raised a `RangeDefect`, which a host could
  read as `RET_OK` for a call that was never answered. Every `{.ffi.}`,
  `{.ffiStatic.}` and `{.ffiCtor.}` export now checks the buffer first. Callback
  hosts get `RET_ERR` (a NULL token from a ctor) and the reason in the callback.
  Poll-mode hosts get `RET_TOO_LARGE` or `RET_INVALID_ARGUMENT`, and the reason in
  `<lib>_last_error()`. A method or static call that passes NULL with a length is
  no longer read as an empty request.
- **A library builds with `--ic:on` on Nim 2.4** (#255). `--ic:on` compiles each
  module in its own process, so a `{.compileTime.}` var did not cross modules: a
  `.ffi.` proc did not see a `declareLibrary` in an imported module, and
  `genBindings()` did not see an annotation in an imported module. The FFI state
  now lives in `std/macrocache`. `genBindings()` reads the project path at its
  call site, so the default output dir and the embedded source path follow the
  compiled file. Under `--ic:on`, a binding build that calls `genBindings()`
  outside the root module is now a compile error, because `--ic:on` drops
  annotations of the sibling modules without one. A warm `--ic:on` cache skips
  sem, so a rebuild with no source change does not regenerate the bindings:
  delete the nimcache dir after you change the bindings dir, `-d:targetLang` or
  `-d:ffiOutputDir`.
- **A failed callback-mode ctor gives its pool slot back.** The ctor body
  runs after `<lib>_create` returns the token, and the generated wrappers drop
  that token. Each failed construction thus kept a slot, and after 32 failures
  every create failed with "FFI context pool exhausted". The FFI thread now
  recycles the context after the error reply. The token then stops resolving,
  and a destroy with it returns `RET_ERR` and does nothing.
- **A callback-mode ctor refuses a NULL callback.** `<lib>_create(req, len,
  NULL, NULL)` returned a token, and the FFI thread later called address 0.
  The ctor now returns NULL and claims no slot.
- **A generated C wrapper returns non-zero when the send fails.** The method
  wrapper returned 0 after the Nim side had rejected the request and fired the
  error reply. A caller thus could not tell a sent request from a failed one.
  The wrapper now returns the `RET_*` code. `<lib>_ctx_create` returns -1 when
  the constructor gives back no context. In both cases the reply has already
  fired, so the caller must not release its `user_data` again.
- **A project that depends on nim-ffi without its lock file can compile again.**
  Without the lock file, nimble resolves a chronos tag, and no tag (v4.4.1
  included) has the `closeThreadDispatcher` that `ffi_context.nim` calls. With
  such a chronos, the build stops with an error that names the fix. Pass
  `-d:ignoreLeakCloseDispatcher` to accept the leak: each FFI thread then leaks
  its dispatcher at thread exit, and a warning says so. A new CI job builds
  without `nimble.lock`.
- **A rejected `{.ffi.}` call from a foreign thread returns `RET_ERR` under
  `--mm:refc` instead of a segfault** (#225). The C wrapper set up the GC of
  the caller thread only for a nil context. An over-cap payload, a full queue
  or a recycle then built its error string on a thread with no GC. The wrapper
  now calls `initializeLibrary()` before anything else.
- **Cross-compiled `genBindings` no longer needs `-d:ffiSrcPath`.** The embedded
  source path was derived with `std/os.relativePath`, which judges absoluteness
  and joins separators by the TARGET's rules. Cross-compiling to Windows from a
  POSIX builder, a build path like `/tmp/out` is not absolute under Windows
  rules, so the derivation fell back to the current directory and the compile
  died with `cannot 'importc' variable at compile time; getCurrentDirectoryW`.
  It is now derived for `buildOS`, and never consults the working directory.
- **A relative `-d:ffiOutputDir` resolves against the compiled source**, not the
  compiler's working directory, which is not a stable base: the same flag wrote
  to a different place depending on where the build was invoked from.
- An `{.ffi.}` object with exported fields (`name*: string`) generated
  `name*` as the C/C++/Rust field name and CBOR key; it is now `name`.
- C++ bindings: `uint32_t`, `uint16_t`, `uint8_t`, `int16_t`, `int8_t` and
  `float` fields and params get CBOR codecs (they were ambiguous or missing);
  the narrow decoders refuse out-of-range values. Raw calls are `::`-qualified,
  so a method named like its export (`waku_relay_publish`) no longer hides it.
  A `create()` that times out destroys the context the ctor still settles.
- `<lib>_set_<wire>_impl` compiles when its `{.ffiReverse.}` proc is in
  another module than `declareLibrary`; `release` resolved to chronos'
  `AsyncLock` / `AsyncSemaphore` overloads instead of the export's parameter.
- **A call that carries a nil or stale handle before the library is initialized
  no longer segfaults.** The context guard of every `{.ffi.}` proc answers a
  token it cannot resolve with `RET_ERR` and the message `ctx is not a valid FFI
  context` — a Nim string, so the error path's first act is an allocation. A
  host whose very first call passes an uninitialized or already-destroyed handle
  gets there before any `{.ffiCtor.}` or `{.ffiStatic.}` call has run
  `initializeLibrary()`, so under `--mm:refc` that allocation reaches a
  collector that was never started and dies in `collectCT`. The guard now
  initializes the library on that path, as the static guard already did.
  `--mm:orc` never showed it: the literal does not go through the collector.
- **A context whose teardown did not finish is quarantined, not recycled.**
  `recycleContext` gated the slot release on the request drain alone, and
  `runTeardown` returned nothing: a `{.ffiDtor.}` cut short by
  `TeardownTimeout`, or one that raised, still had its library freed and its slot
  handed to the next owner, while `requestRecycle` reported success. Whatever
  async work the abandoned teardown never cancelled keeps running on that
  thread's chronos dispatcher — and chronos exposes no way to enumerate, let
  alone cancel, the futures of a thread outside a debug build, so the runtime
  cannot clean up after a teardown that gave up. Reuse is only safe when the
  previous owner is provably gone from the thread, and the only proof is its
  teardown having run to the end. A recycle now releases the slot only when the
  drain succeeded **and** the teardown either completed or had nothing to do.
  Otherwise the slot stays claimed for the life of the process, the library is
  kept alive (the orphans still hold pointers into it), the terminal
  `RecycleFailed` records a `RecycleFailure` reason, and `requestRecycle`
  returns that reason as an error. A recycle that finishes after the caller's own
  `RecycleWaitTimeout` expired is quarantined too: that caller was already told
  it failed. `FFIContextPool.quarantinedSlots()` reports how many slots this has
  cost, and the pool-exhausted error names the count.
- **A recycled slot no longer carries the previous owner's stuck-queue flag.**
  `eventQueueStuck` is set on event-queue overflow and cleared only in
  `initContextResources`, which a reused slot skips, so one overflow left the
  slot rejecting every request of every later owner — including the constructor,
  which made `createFFIContext` hand out the same poisoned slot again and again.
  The recycle reset clears it.
- **A claim and the generation it opens are one atomic operation.** `tryClaim`
  set `inUse` and bumped `generation` in two steps, and between them a token of
  the previous owner passed both checks in `resolveCtx`: `inUse` was already
  true, and `generation` still held the value the token carried. The claim
  marker is now the parity of the generation itself, seqlock style: even is
  free, odd is claimed, and one CAS moves a slot from one to the other, so no
  token can observe a half-claimed slot. Bumping the generation first was not
  the answer: a claim that loses the race would then move the generation while
  the winner holds a token issued under the old value. `inUse` is gone, and
  `ctx.isInUse()` reads the parity.
- **A request carries the claim it was submitted under.** Every entry point
  resolved its token once and then enqueued with no second check, so a request
  that landed in the queue during the recycle window survived into the next
  claim, and the new library ran it and answered the callback of the old host.
  `FFIThreadRequest` gains a `generation` field that the entry point stamps from
  the resolved token. `sendRequestToFFIThread` rejects a stamp that no longer
  matches the live claim, and the FFI thread drops a dequeued request whose
  stamp does not match, without calling its callback: that callback carries
  `userData` the old host frees as soon as its recycle returns ok. A host that
  races a submit against its own recycle therefore loses that request silently,
  which is the safe side of the trade.
- **A losing `requestRecycle` can no longer swallow the drain failure of the
  winner.** The `recycleFailed` flag was cleared before the lifecycle CAS, so a
  concurrent caller could clear it between the moment the recycle handler set it
  and the moment the winner read it, and the winner then returned ok for a
  failed drain. A clear after the CAS races too, because the FFI thread polls
  and can finish the whole recycle in between. The flag is gone: the outcome now
  lives in the lifecycle state machine as the terminal `RecycleFailed`, which
  only the recycle handler writes and nothing clears. A later `requestRecycle`
  on such a slot gets the existing "not Active" error, which is the right answer
  for a wedged slot.
- **A recycled pool slot is reset before it serves the next owner.** The recycle
  handler computed whether its in-flight handlers had drained and then tore down
  regardless: it freed the library and returned the slot to the pool while
  handlers still ran, and each of those answers a callback carrying `userData`
  the host frees once teardown reports success. A drain that runs out of both
  rounds now aborts the recycle, so `requestRecycle` (and the generated
  `<lib>_destroy`) returns an error, the library stays alive and the slot stays
  claimed. A host that sees that error must keep the `userData` of its in-flight
  requests alive. The drain also counted the dispatcher rather than the handler,
  and the dispatcher unwound as soon as the cancel reached its `race`;
  `awaitWithStaleWarnings` now waits out the handler, which is never cancelled by
  design. The reset clears the handle registry as well: ids are monotonic from 1,
  so the next owner of a slot could pass id `1` and read an object of the
  previous one.
- A `{.ffi.}` constructor that failed after `createFFIContext` returned nil and
  left its slot claimed for the life of the process. Both ABI paths now recycle
  the slot before they return.
- Every `c_malloc` result in the runtime is checked. An out-of-memory condition
  used to become a nil dereference; it now becomes an error the host receives
  through its callback.
- A `{.ffiDtor.}` body now runs when the context is recycled. Only the
  thread-exit epilogue awaited the teardown hook, and the emitted C destructor
  never takes that path, so a dtor body was dead code and the library kept every
  loop it had spawned on the pooled worker. The recycle handler now awaits the
  hook between the drain and `freeLib`, once a constructor has stored a library.
  A body that overruns `-d:ffiTeardownTimeoutMs` (10 s) is cancelled, so keep the
  dtor cancellable; the slot is released on every exit path. Consumers shipping a
  non-empty dtor body should read it again: it is live now.
- A `{.ffi.}` call against a `ref` library type whose `{.ffiCtor.}` never stored
  a library (it failed, or none ran) no longer crashes. Without a constructed
  library the FFI thread points `myLib` at a default-valued fallback; for an
  `object` that is a usable zero value, but for a `ref` it is `nil`, so the user
  body faulted on its first field access. Such a request is now rejected with
  `library is not initialized: the constructor failed or has not run yet`
  through the callback. The check is emitted only for `ref` library types, and
  it runs on the FFI thread behind any queued constructor, so a host that issues
  a call without awaiting the create callback is unaffected.
- A listener callback that calls `<lib>_remove_event_listener` or
  `<lib>_add_event_listener` no longer deadlocks the event thread. The dispatch
  held the non-reentrant registry lock across the callbacks, so a listener that
  dropped itself waited on the thread it ran on. The dispatch now calls the
  listeners off a snapshot with the lock released. A remove from another thread
  still waits the delivery out, so the `userData` of a listener stays safe to
  free as soon as the remove returns. A remove from inside a callback returns at
  once, and the dispatch in flight skips a listener that is no longer
  registered (#249), so a callback can remove a sibling listener too.
- **A `<lib>_destroy` of a context from one of its own callbacks fails at once**
  (#250). Reply callbacks run on the FFI thread of their context and listeners
  on its event thread, so that destroy waited on itself: it stalled for 15 s,
  returned `RET_ERR` and quarantined the slot. It now returns `RET_ERR` at once
  and the context stays usable. A callback can still destroy another context.
- **A context token stays clear of the first page** (#189). The first tokens of
  a process were values like `0x20`, and a host in a garbage-collected language
  holds the token in a pointer variable: Go ended the process with `invalid
  pointer found on stack`.
- **Nim 2.2.12 and later: no heap corruption after a callback under ORC**
  (#167). The foreign-thread GC teardown ran on the FFI and event threads, which
  keep allocating afterwards, and Nim 2.2.12 made that teardown release the
  thread's memory region. It is skipped there.
- **Recycles under churn** (#190, #191, #192, #194). With many threads creating
  and destroying contexts, a completed recycle could be reported as failed, or
  wait out its 15 s and quarantine a healthy slot. The first request of the next
  owner of a slot could be rejected as recycled, or wait 100 ms. A recycle now
  ends when the caller's own claim ends, rejects only the requests of the owner
  being recycled, and the FFI thread drains its queue before it waits.
- **Poll mode: the next owner of a slot no longer polls a rejected reply of the
  previous one** (#281).
- **A `{.ffi.}` call after `<lib>_shutdown` and a new create no longer reads
  freed memory** (#282). The `{.ffiStatic.}` context left `myLib` pointing into
  its ended FFI thread, and a reused slot kept that address.

## [0.3.0] - 2026-07-24

[Full changelog](https://github.com/logos-messaging/nim-ffi/compare/v0.2.0...v0.3.0)

Breaking release. `declareLibrary` is now required before any FFI annotation;
the per-request handler timeout and its `{.ffi: "timeout = <ms>".}` override are
replaced by the non-terminal `RET_STALE_WARN` progress callback; reaching an
`enum` from an `abi = c` type or proc is a compile error; and the generated C
`<lib>_ctx_destroy()` returns `int` instead of `void`.

New surface: `{.ffiStatic.}` for context-independent procs, `{.ffiConst.}`,
`{.ffi.}` enums, doc-comment propagation into the generated bindings, a C
binding generator (`-d:targetLang=c`), and a CBOR-free `abi = c` path in both
directions. Internally the watchdog thread is gone — the heartbeat now runs on
the dedicated event thread that also isolates user callbacks from the FFI thread.

### Changed
- **The host holds an opaque context token, not the address of a pool slot.** A
  slot keeps its address across a recycle, so a pointer from an earlier owner
  passed validation again as soon as a new owner claimed the same slot, and then
  dispatched onto the library of that new owner. A context now carries a
  generation that every claim opens, and the value the constructors hand back is
  an `FFICtxToken` packing the slot index and that generation; `resolveCtx`
  rejects a token whose generation no longer matches. The two event-listener
  entry points went through the same change — they used to dereference the host
  pointer behind a nil check alone. **The C ABI is unchanged**: the token is
  pointer-sized and the generated headers still declare `void* ctx`, so the
  bindings are byte-identical and no foreign consumer changes. A Nim consumer
  passes `ctx.ffiToken()` into a generated entry point and turns a token back
  into a context with `<Lib>FFIPool.resolveCtx(token)`; `FFICtxToken` is a
  distinct type, so every site is a compile error until it is updated.
- `FFIHandleRegistry.release` takes the handle's `typeName` and applies the same
  type-tag check as `lookup`, so a release cannot cross types.
- **`abi = c` non-scalar procs no longer marshal through CBOR.** The foreign
  surface is unchanged — the generated headers and exported symbols are
  byte-identical — but the hop between the caller and the FFI thread now carries
  the packed `_CWire` struct itself instead of CBOR-encoding it and decoding it
  back. A request is packed into a `malloc`'d owned copy on the calling thread
  and unpacked (then freed) on the FFI thread; an object reply rides back as its
  `_CWire` image and a `string` reply as raw UTF-8, so the round trip through
  `cborEncodeShared`/`cborDecodePtr` is gone from both directions. Only the
  scalar fast path was CBOR-free before
  ([#131](https://github.com/logos-messaging/nim-ffi/issues/131)).
- `_CWire` seq/Option payload buffers are allocated with libc `malloc`
  (`cwireAllocBuf`) rather than `allocShared`, so a wire packed on the calling
  thread can be freed on the FFI thread — the cross-thread ownership the
  CBOR-free request path relies on, and consistent with the libc-backed request
  envelope.
- The generated C `<lib>_ctx_destroy()` now returns `int` instead of `void`,
  propagating the exported `<lib>_destroy()` status code (`NIMFFI_RET_OK` on
  success, `RET_ERR` on a null/invalid context or a failed context teardown)
  instead of discarding it, so a host can observe a failed teardown. Existing
  callers that invoke it as a statement are unaffected
  ([#133](https://github.com/logos-messaging/nim-ffi/issues/133)).
- A failed `<lib>_ctx_destroy()` no longer frees the event-listener boxes. A
  non-`NIMFFI_RET_OK` teardown leaves the worker threads live, and they still
  hold each box as callback `user_data`; the boxes are now leaked rather than
  freed out from under a running event thread. The context struct and the
  listener array are still freed unconditionally.
- User event callbacks now run on a dedicated event thread fed by a
  bounded SPSC queue (default capacity 1024), so a slow listener can no
  longer block the FFI thread or concurrent `add_event_listener` /
  `remove_event_listener` calls
  ([#6](https://github.com/logos-messaging/nim-ffi/issues/6)).
- Replaced the dedicated watchdog thread with a heartbeat check that
  runs on the event thread. The FFI thread advances an atomic heartbeat
  each loop iteration; if it stalls for more than 1s past the start-up
  grace window, the event thread emits the `not_responding` event.
- `declareLibrary` no longer emits the shared-library `soname` /
  `install_name` linker flags when building as an executable (`--app:lib`
  guard), so FFI code can be unit-tested as a plain binary — fatal on macOS,
  where `-install_name` requires `-dynamiclib`.

### Added
- **`{.ffiStatic.}`**: exports a context-independent proc — no library param, and
  no `ctx` in its wrapper, so a host can call a stateless utility (key generation,
  parsing, a version string) without constructing the library
  ([#134](https://github.com/logos-messaging/nim-ffi/issues/134)). Wired for both
  the `cbor` and `c` ABIs across all four backends: the C header emits
  `<lib>_static_<proc>(...)`, C++ and Rust an associated function on the ctx type
  taking the `timeout` a method reads from its ctx. Handlers run on the library's
  *static context*, created on the first such call and held for the rest of the
  process, so that call starts a thread pair nothing tears down —
  `destroyFFIContext` refuses it; `destroyStaticFFIContext` is the Nim-side
  teardown for process shutdown and tests, with no foreign equivalent. An
  `{.ffiHandle.}` parameter or return is rejected at macro time: a handle belongs
  to the context that created it, which a static proc cannot reach.
- `{.ffi.}` now accepts an `enum` type, emitting a native enum in every target
  (C `enum`, C++ `enum class`, Rust enum, CDDL string choice). Values cross the
  wire as the text `$value` yields — the associated string if declared, else the
  symbol name — matching what `cbor_serialization` writes. Enums are supported
  on the CBOR wire only; reaching one from an `abi = c` type or proc is now a
  compile error naming the type, where it previously registered as a
  fieldless struct and silently dropped the value.
- `{.ffiConst.}` exposes a Nim `const` to every generated binding as a native
  constant (`static const` in C, `constexpr` in C++, `pub const` in Rust).
  Integer, float, `bool` and `string` values are supported, computed
  expressions arrive folded, and names are re-cased to `UPPER_SNAKE`.
- `{.ffiEvent.}` no longer requires an explicit wire-name string: when omitted
  it is derived from the proc name via `camelToSnakeCase`
  (`onPeerConnected` → `on_peer_connected`), matching how `{.ffi.}` derives its
  C export symbol. Pass a string literal only to override it.
- Doc comments (`##`) on `{.ffi.}` / `{.ffiCtor.}` / `{.ffiDtor.}` procs are now
  propagated to the generated bindings — `/** ... */` on the C declarations,
  `///` on the C++ class methods and Rust `pub fn`s, and `;` comments in the
  CDDL schema — so the exported API is documented once, in the Nim source
  ([#127](https://github.com/logos-messaging/nim-ffi/issues/127)). Editing a
  `##` comment now changes the generated bindings, so `nimble check_bindings`
  flags them stale until regenerated; an undocumented proc still generates
  byte-identical output.
- FFI annotations (`{.ffi.}`, `{.ffiStatic.}`, `{.ffiCtor.}`, `{.ffiDtor.}`,
  `{.ffiEvent.}`, `{.ffiHandle.}`, `{.ffiRaw.}`) that expand after `genBindings()` now produce a
  loud compile error instead of being silently dropped from the generated
  bindings.
- **C binding generator** (`-d:targetLang=c`): emits a header-only C binding
  (`<lib>.h`) plus a `CMakeLists.txt`, alongside the existing Rust / C++ / CDDL
  backends. Requests/responses travel as CBOR using the same vendored TinyCBOR
  the C++ backend uses. C has no generics or overloading, so each `seq[T]` /
  `Option[T]` is monomorphised into its own struct + encode/decode/free triple.
  The high-level `<lib>_ctx_*` API is asynchronous: each method/constructor
  takes a typed result callback and the binding owns and reclaims all reply
  data and error strings (valid only for the duration of the callback), so the
  caller never frees anything — there is no blocking wait and no manual-free
  contract. Shared codegen helpers were extracted
  into `ffi/codegen/common.nim` (used by both the C and C++ backends). New
  `nimble genbindings_c` / `genbindings_c_echo` / `check_bindings_c` /
  `test_c_e2e` tasks, a `tests/e2e/c` ctest harness, and a
  `tests/unit/test_c_codegen.nim` unit suite.
- Non-terminal `RET_STALE_WARN` (3) progress callback in place of a handler
  timeout: nim-ffi never times a handler out (a hard-cancel mid-call into the
  underlying library can leave it half-applied). Instead, while a request is
  still in flight its result callback receives a `RET_STALE_WARN` every 5s
  (Android's ANR interval; override with `-d:ffiStaleWarnIntervalMs=<ms>`), with
  the payload carrying the elapsed milliseconds as a decimal string. The request
  always ends with exactly one terminal `RET_OK` / `RET_ERR`; the dev decides
  what to do with a slow one. Replaces the never-released per-proc
  `{.ffi: "timeout = <ms>".}` override and the `defaultRequestTimeout` context
  field ([#126](https://github.com/logos-messaging/nim-ffi/issues/126),
  supersedes [#93](https://github.com/logos-messaging/nim-ffi/issues/93)).
- Per-interaction ABI-format annotations: `declareLibrary` now takes an
  optional `defaultABIFormat` (`"cbor"` default, or `"c"`) that every
  `{.ffi.}` / `{.ffiCtor.}` / `{.ffiDtor.}` / `{.ffiRaw.}` / `{.ffiEvent.}`
  inherits, and each annotation can override it with an `"abi = c"` /
  `"abi = cbor"` spec (e.g. `{.ffi: "abi = cbor".}`). `declareLibrary` is now
  required before any FFI annotation
  ([#78](https://github.com/logos-messaging/nim-ffi/issues/78)).
- `c` (`abi = c` C-struct) ABI **codec**: every `{.ffi: "abi = c".}` type gets a
  `<T>_CWire` companion plus `cwirePack` / `cwireUnpack` / `cwireFree`. This
  first slice covers the `abi = c` path — POD scalars and `string` (as `cstring`);
  composite fields follow. (`c` events remain CBOR-only.)
- **CBOR-free (`abi = c`) C bindings, emitted by the single `c` target**
  (`-d:targetLang=c`): the one `c` generator now picks its output from the
  library's ABI format — the `abi = c` header or the CBOR header. The `abi = c`
  header is a single self-contained `<lib>.h` whose `_CWire` structs *are* the C
  ABI, so the C consumer passes native structs and links no CBOR at all. The `c`
  proc-dispatch path is wired end-to-end: the generated exported wrappers
  `cwireUnpack` the request into a Nim object, reuse the existing CBOR thread
  transport internally, and a Nim reply trampoline `cwirePack`s the response
  back into a `_CWire` struct for the caller's typed callback.
  `abiCodegenImplemented` accepts `c` for proc/ctor/dtor annotations (events
  remain CBOR-only). New `examples/echo/c_abi_bindings/` (checked in beside the
  CBOR `c_bindings/` for comparison), `nimble genbindings_c_abi_echo` /
  `check_bindings_c_abi` / `test_c_abi_e2e` / `test_c_abi_e2e_sanitized`
  tasks, and a `tests/e2e/c_abi` ctest harness
  ([#105](https://github.com/logos-messaging/nim-ffi/issues/105)).
- `tests/bench/bench_codec.nim` (+ `nimble bench_codec`): a single-process
  microbenchmark comparing the `cbor` and `c` codecs across payload shapes,
  isolating codec cost from the (identical) thread/callback round-trip.
- Queue-overflow handling: when the bounded event queue is full, the
  library sets a sticky "stuck" flag, logs an error, fires
  `not_responding` from the event thread, and rejects subsequent
  `sendRequestToFFIThread` calls with `event queue stuck - library
  cannot accept new requests`.

## [0.2.0] - 2026-06-04

Major release introducing the CBOR-based wire format, CBOR-backed FFI events
with a multi-listener registry, multi-language binding generation (C++, Rust,
CDDL), CI hardening with sanitizers, and several robustness fixes around
context lifetime and memory safety.

### Added
- **CBOR serialization** as the FFI wire format, replacing the previous
  JSON/string-based `serial.nim`
  ([#23](https://github.com/logos-messaging/nim-ffi/pull/23)).
- **CBOR-backed FFI events**: event payloads are now serialized with CBOR
  ([#39](https://github.com/logos-messaging/nim-ffi/pull/39)).
- **Multi-listener event registry** (`FFIEventRegistry`) and its wiring into
  `FFIContext`
  ([#45](https://github.com/logos-messaging/nim-ffi/pull/45),
  [#49](https://github.com/logos-messaging/nim-ffi/pull/49)).
- **Event-listener ABI** with per-event typed listeners
  ([#50](https://github.com/logos-messaging/nim-ffi/pull/50)).
- **C++ typed per-event listeners** in the generated bindings
  ([#51](https://github.com/logos-messaging/nim-ffi/pull/51)).
- **Rust per-event typed listeners** (`add_on_<x>_listener` + wildcard
  `add_event_listener`)
  ([#52](https://github.com/logos-messaging/nim-ffi/pull/52)) and Rust event
  example bindings/clients
  ([#53](https://github.com/logos-messaging/nim-ffi/pull/53)).
- **C++ binding generator** with end-to-end tests driven by CMake/CTest
  ([#27](https://github.com/logos-messaging/nim-ffi/pull/27)), later expanded
  with multi-context, cross-library, pipeline, and stress tests
  ([#42](https://github.com/logos-messaging/nim-ffi/pull/42)).
- **CDDL schema generator** for the FFI types
  ([#24](https://github.com/logos-messaging/nim-ffi/pull/24)).
- **CI pipeline**: parallel test execution
  ([#26](https://github.com/logos-messaging/nim-ffi/pull/26)),
  AddressSanitizer / UndefinedBehaviorSanitizer / ThreadSanitizer jobs
  ([#34](https://github.com/logos-messaging/nim-ffi/pull/34)), and a
  cross-platform OS matrix for the C++ e2e suite
  ([#38](https://github.com/logos-messaging/nim-ffi/pull/38)).
- CBOR type-coverage tests
  ([#41](https://github.com/logos-messaging/nim-ffi/pull/41)).

### Changed
- Removed the redundant `ffiType` macro; the `ffi` macro is now the single
  authoring entry point
  ([#22](https://github.com/logos-messaging/nim-ffi/pull/22)).
- Generated C++ avoids move constructors and assignment operators
  ([#36](https://github.com/logos-messaging/nim-ffi/pull/36)) and no longer
  throws exceptions across the binding boundary
  ([#46](https://github.com/logos-messaging/nim-ffi/pull/46)).
- Removed the wildcard event listener; event dispatch is now strictly
  per-event ([#70](https://github.com/logos-messaging/nim-ffi/pull/70)).

### Fixed
- Use-after-free in the event/context lifetime path
  ([#47](https://github.com/logos-messaging/nim-ffi/pull/47)).

## [0.1.4] - 2026-05-13

[Full changelog](https://github.com/logos-messaging/nim-ffi/compare/v0.1.3...v0.1.4)

### Added

- Simplified FFI authoring with auto-generated C++ and Rust language bindings,
  including new `ffi/codegen/cpp.nim`, `ffi/codegen/rust.nim` and shared
  `ffi/codegen/meta.nim` helpers (#15).
- Rust example bindings and clients under `examples/nim_timer/` (`rust_bindings`
  and `rust_client`, the latter with a Tokio async variant) (#15).
- JSON/string-based FFI (de)serialization via `ffi/serial.nim`
  (`ffiSerialize`/`ffiDeserialize`), with `tests/test_serial.nim` coverage.
  (CBOR replaced this layer later, in 0.2.0.)
- FFI context pool (`ffi/ffi_context_pool.nim`) using a fixed array of contexts.
- Test suite expansion: `test_alloc.nim`, `test_ctx_validation.nim`,
  `test_ffi_context.nim`, `test_gc_compat.nim`.
- Continuous integration pipeline (#12).

### Fixed

- Context buffer overflow (#21).
- Use a fixed array of contexts to avoid consuming all file descriptors (#14).
- Memory leaks (#11).
- Add `install_name` for macOS shared libraries (#8).

### Changed

- Run tests with the `refc` garbage collector (#20).
- Remove `CatchableError` usage (#19).
- Update license files to comply with Logos licensing requirements.

## [0.1.3] - 2026-01-23

### Fixed
- Properly import and re-export `chronicles` so downstream packages get the
  logging macros transitively.

## [0.1.2] - 2026-01-23

### Fixed
- Re-export `chronicles` and `std/tables` when the `ffi` module is imported,
  so generated code resolves these symbols at the call site.

## [0.1.1] - 2026-01-23

Initial tagged release.

### Added
- Core `ffi` macro for declaring procs exposed across the FFI boundary.
- `FFIContext` with a dedicated worker thread, request dispatch, and a
  watchdog with configurable timeout
  ([#7](https://github.com/logos-messaging/nim-ffi/pull/7)).
- License files updated to comply with Logos licensing requirements.
