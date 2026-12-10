// nim-ffi poll mode: the host side, once.
//
// A poll-mode library never calls the host back. Method replies, events and the
// library's own questions (REVERSE_CALL) all come out of one queue per context, and
// fd() is readable while that queue is not empty. nim_ffi::Host owns the queue for
// one context and starts no thread.
//
// Header-only; requires nim_ffi.h (../c in this repository) on the include path. This is the low-level API: payloads are
// bytes (the CBOR, or the UTF-8 of a text reply, is yours to decode), and a generated
// typed client is meant to wrap it.
//
//   nim_ffi::Host host({my_create, my_destroy, my_poll, my_poll_fd, my_reverse_reply});
//   host.onReverseCall([&](uint64_t call, uint64_t name, const uint8_t* args, size_t len) {
//     /* answer, from any thread: */ host.reverseReply(call, NIMFFI_RET_OK, cbor_bytes);
//   });
//   host.create(cbor_of({{"configJson", "{}"}}), 5s);
//   auto r = host.call(my_send, cbor_of({{"messageJson", msg}}), 30s);
//
// Serving events and reverse calls. Nothing runs until someone serves the queue, and
// handlers run on that thread, so they must return quickly (Host calls onSlowHandler
// past setSlowHandlerLimit, 50 ms by default; set both before the first message).
//   - no loop of its own:  runLoop() blocks the calling thread until stop().
//   - a loop you can call each iteration:  poll() serves what is waiting and returns.
//   - a loop with descriptor watchers (Qt, libuv, asio, epoll, kqueue, ...): watch fd()
//     and call poll() when it is readable.
// fd() is level-triggered and is an epoll descriptor on Linux, a kqueue on macOS and
// the BSDs, an Event HANDLE on Windows (reinterpret_cast<HANDLE>(host.fd())). Only
// watch it: never read, write or kevent into it; poll() is what clears it.
//
// Threads. Any thread may call(), submit() and reverseReply() at any time: calls on
// one context run side by side, and each one's timeout counts from its own start.
// One thread serves the queue at a time. A thread waiting in call() or create()
// serves it when no other does, so a handler runs on whichever thread that is, and
// poll() returns at once while another thread serves. destroy() waits for the
// handler that is running, and ends the calls still waiting with NIMFFI_RET_CLOSED.
#ifndef NIM_FFI_HOST_HPP
#define NIM_FFI_HOST_HPP

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

// runLoop() waits on the library's wake handle with the OS's own call, which needs
// <poll.h> or <windows.h>. Define NIM_FFI_NO_RUNLOOP before including this header to
// leave runLoop() out and keep those headers (and their names) out of your code.
#ifndef NIM_FFI_NO_RUNLOOP
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <poll.h>
#endif
#endif

#include "nim_ffi.h"

namespace nim_ffi {

// The five fixed exports of one library, bound by the host.
struct Library {
  int (*create)(const uint8_t* req, size_t len, void** ctx_out, uint64_t* id_out);
  int (*destroy)(void* ctx);
  int (*poll)(void* ctx, int32_t timeout_ms, const PollResult** msg);
  int64_t (*poll_fd)(void* ctx);
  int (*reverse_reply)(void* ctx, uint64_t call_id, int ret, const uint8_t* payload, size_t len);
};

using Method = int (*)(void* ctx, const uint8_t* req, size_t len, uint64_t* id_out);
// A `{.ffiStatic.}` export: no context argument; its reply comes out of the
// library's static context, which a Host attach()es to.
using StaticMethod = int (*)(const uint8_t* req, size_t len, uint64_t* id_out);
using Bytes = std::vector<uint8_t>;

// A request's outcome. `ret` is the library's code; on NIMFFI_RET_OK `payload`
// is the reply's CBOR, otherwise `error` is the library's text (or the host's,
// for a submit that was not accepted or a wait that ran out).
struct Reply {
  int ret = NIMFFI_RET_ERR;
  Bytes payload;
  std::string error;
};

class Host {
 public:
  // An event: its wire name id and its payload, borrowed for the call. The liveness
  // messages arrive here too, named "not_responding" and "responding".
  using EventHandler = std::function<void(uint64_t name_id, const uint8_t* payload, size_t len)>;
  // A question from the library: answer it, from any thread, with reverseReply.
  using ReverseHandler =
      std::function<void(uint64_t call_id, uint64_t name_id, const uint8_t* args, size_t len)>;
  // A reply nobody waits for, handed on arrival (see submit).
  using Done = std::function<void(const Reply&)>;

  // A handler or callback that ran longer than the limit: what it was, and how long.
  using SlowHandler = std::function<void(const char* what, std::chrono::milliseconds took)>;

  explicit Host(Library lib) : lib_(lib) {
    on_slow_ = [](const char* what, std::chrono::milliseconds took) {
      std::fprintf(stderr,
                   "nim_ffi: %s blocked the pump for %lld ms; return quickly and answer later\n",
                   what, static_cast<long long>(took.count()));
    };
  }
  // A thread inside runLoop() is told to stop, calls still waiting are ended, and
  // both are waited for, so the Host is never freed under them. Not from a handler:
  // that handler runs on a thread this would wait for.
  ~Host() {
    stop_ = true;
    waitLoopExit();
    destroy();
    std::unique_lock<std::mutex> state(state_mu_);
    changed_.wait(state, [&] { return in_flight_ == 0; });
  }
  Host(const Host&) = delete;
  Host& operator=(const Host&) = delete;

  void onSlowHandler(SlowHandler h) { on_slow_ = std::move(h); }
  void setSlowHandlerLimit(std::chrono::milliseconds limit) { slow_limit_ = limit; }
  void onEvent(EventHandler h) { on_event_ = std::move(h); }
  void onReverseCall(ReverseHandler h) { on_reverse_ = std::move(h); }

  // Creates the context and pumps until the constructor's reply. On a
  // non-OK reply the context is destroyed again and alive() stays false.
  // A call() or submit() from another thread meanwhile waits for it.
  Reply create(const Bytes& req, std::chrono::milliseconds timeout) {
    const auto deadline = std::chrono::steady_clock::now() + timeout;
    InFlight in_flight(*this);
    auto waiter = std::make_shared<Waiter>();
    void* ctx = nullptr;
    uint64_t id = 0;
    {
      std::lock_guard<std::mutex> state(state_mu_);
      if (ctx_ || creating_) return failure(NIMFFI_RET_ERR, "context already created");
      const int rc = lib_.create(req.data(), req.size(), &ctx, &id);
      if (rc != NIMFFI_RET_OK || !ctx) {
        return failure(rc, "create: not accepted, rc=" + std::to_string(rc));
      }
      waiting_[id] = waiter;
      owned_ = true;
      ++epoch_;
      ctx_ = ctx;
      creating_ = true;
      creator_ = std::this_thread::get_id();
    }
    Creating creating(*this);
    Reply r = waitFor(id, waiter, deadline, timeout);
    if (r.ret != NIMFFI_RET_OK && ctx_.load() == ctx) destroy();
    return r;
  }

  // Serves an existing context the library owns (`<lib>_static_ctx()`) instead of
  // creating one: destroy() and the destructor then leave it alone. False when
  // this host already has a context or `ctx` is null.
  bool attach(void* ctx) {
    std::lock_guard<std::mutex> state(state_mu_);
    if (ctx_ || !ctx) return false;
    owned_ = false;
    ++epoch_;
    ctx_ = ctx;
    return true;
  }

  // Moves an attach()ed host on to `ctx`, the context the library names now (null:
  // none). One step under the lock, so threads that race here cannot drop each
  // other's attach. A host that already serves `ctx`, or owns its context, stays.
  void reattach(void* ctx) {
    if (ctx_.load() == ctx) return;
    Pending pending;
    {
      std::lock_guard<std::mutex> state(state_mu_);
      if (ctx_ == ctx || (ctx_ && owned_)) return;
      if (ctx_) pending = closeLocked("context replaced");
      if (ctx) {
        owned_ = false;
        ++epoch_;
        ctx_ = ctx;
      }
    }
    tellClosed(pending, "context replaced");
  }

  void destroy() {
    void* ctx = nullptr;
    bool owned = false;
    Pending pending;
    {
      std::lock_guard<std::mutex> state(state_mu_);
      ctx = ctx_.load();
      owned = owned_;
      pending = closeLocked("context destroyed");
    }
    if (ctx && owned) {
      std::lock_guard<std::recursive_mutex> pump(lock_);  // no thread is inside poll
      lib_.destroy(ctx);
    }
    tellClosed(pending, "context destroyed");
  }

  bool alive() const { return ctx_.load() != nullptr; }
  void* ctx() const { return ctx_.load(); }
  // Readable while a message waits; -1 without a context.
  int64_t fd() const {
    void* ctx = ctx_.load();
    return ctx ? lib_.poll_fd(ctx) : -1;
  }

  // Submits `method` and waits for its reply, or `timeout`. The queue is served
  // from this thread whenever no other thread is serving it.
  Reply call(Method method, const Bytes& req, std::chrono::milliseconds timeout) {
    return callWith(
        [&](void* ctx, uint64_t* id) { return method(ctx, req.data(), req.size(), id); }, timeout);
  }

  // The same for a static export, on a host attach()ed to the static context.
  Reply call(StaticMethod method, const Bytes& req, std::chrono::milliseconds timeout) {
    return callWith([&](void*, uint64_t* id) { return method(req.data(), req.size(), id); },
                    timeout);
  }

  // Submits without waiting and hands the reply to `done` when the pump sees
  // it. Returns the library's code; `done` never runs unless it is OK.
  int submit(Method method, const Bytes& req, Done done) {
    InFlight in_flight(*this);
    int rc = NIMFFI_RET_INVALID_CTX;
    {
      std::unique_lock<std::mutex> state(state_mu_);
      awaitCreate(state, std::chrono::steady_clock::time_point::max());
      if (!ctx_) return rc;
      uint64_t id = 0;
      rc = method(ctx_, req.data(), req.size(), &id);
      if (rc == NIMFFI_RET_OK) done_[id] = done ? std::move(done) : [](const Reply&) {};
    }
    poll();  // whatever is already queued, including a reply that came at once
    return rc;
  }

  // Answers a REVERSE_CALL. Any thread. `payload` is the reply's CBOR on
  // NIMFFI_RET_OK, otherwise UTF-8 text.
  void reverseReply(uint64_t call_id, int ret, const uint8_t* payload, size_t len) {
    void* ctx = ctx_.load();  // no lock: replies come from other threads
    if (!ctx) return;
    lib_.reverse_reply(ctx, call_id, ret, payload, len);
  }
  void reverseReply(uint64_t call_id, int ret, const Bytes& payload) {
    reverseReply(call_id, ret, payload.data(), payload.size());
  }
  void reverseReply(uint64_t call_id, int ret, const std::string& text) {
    reverseReply(call_id, ret, reinterpret_cast<const uint8_t*>(text.data()), text.size());
  }

  // Dispatches every message queued right now and returns how many it served; never
  // blocks. Call it once per iteration or tick of a loop of your own, or when fd()
  // is readable in a loop that watches descriptors.
  size_t poll() {
    InFlight in_flight(*this);
    if (!lock_.try_lock()) return 0;  // another thread is serving already
    Serving serving(*this);
    return serveLocked();
  }

#ifndef NIM_FFI_NO_RUNLOOP
  // Blocks the calling thread, serving messages as they arrive, until stop() or the
  // context closes. A stop() that arrives while nothing is running ends the next
  // runLoop() at once; each stop() ends one runLoop().
  void runLoop() {
    {
      std::lock_guard<std::mutex> guard(loop_mu_);
      looping_ = true;
      loop_thread_ = std::this_thread::get_id();
    }
    while (ctx_ && !stop_.exchange(false)) {
      void* c = ctx_.load();
      if (!c) break;
      waitReadable(lib_.poll_fd(c), kWaitSliceMs);
      {
        std::unique_lock<std::mutex> state(state_mu_);
        if (!lock_.try_lock()) {
          // Another thread is serving the queue; sleep until it lets go.
          changed_.wait_for(state, std::chrono::milliseconds(kWaitSliceMs));
          continue;
        }
      }
      Serving serving(*this);
      serveLocked();  // also without a wake: a missed signal costs one slice
    }
    {
      std::lock_guard<std::mutex> guard(loop_mu_);
      looping_ = false;
    }
    loop_cv_.notify_all();
  }
#endif

  // Ends the running runLoop(), or the next one to start. Any thread, including a handler.
  void stop() { stop_ = true; }

 private:
  // A call() or create() waiting for its reply. Guarded by state_mu_.
  struct Waiter {
    Reply reply;
    bool ready = false;
  };
  // The `submit` callbacks left to tell that their context is gone.
  using Pending = std::map<uint64_t, Done>;

  // Counts a thread that is inside the Host, for the destructor to wait on.
  struct InFlight {
    Host& host;
    explicit InFlight(Host& h) : host(h) {
      std::lock_guard<std::mutex> state(host.state_mu_);
      ++host.in_flight_;
    }
    ~InFlight() {
      std::lock_guard<std::mutex> state(host.state_mu_);
      --host.in_flight_;
      host.changed_.notify_all();
    }
  };
  // Holds the serving lock, taken by the caller, and wakes the waiters on release.
  struct Serving {
    Host& host;
    explicit Serving(Host& h) : host(h) {}
    ~Serving() {
      host.lock_.unlock();
      std::lock_guard<std::mutex> state(host.state_mu_);
      host.changed_.notify_all();
    }
  };
  struct Creating {
    Host& host;
    explicit Creating(Host& h) : host(h) {}
    ~Creating() {
      std::lock_guard<std::mutex> state(host.state_mu_);
      host.creating_ = false;
      host.changed_.notify_all();
    }
  };
  // Forgets a waiter that gives up, so that its late reply is dropped on arrival.
  struct Waiting {
    Host& host;
    uint64_t id;
    const std::shared_ptr<Waiter>& waiter;
    ~Waiting() {
      std::lock_guard<std::mutex> state(host.state_mu_);
      const auto it = host.waiting_.find(id);
      if (it != host.waiting_.end() && it->second == waiter) host.waiting_.erase(it);
    }
  };

  // Time slice of one blocking poll while waiting: long enough to stay idle
  // cheaply, short enough that the deadline is honoured.
  static constexpr int32_t kSliceMs = 50;

  static std::string timeoutText(std::chrono::milliseconds t) {
    return "no reply within " + std::to_string(t.count()) + " ms";
  }

  static Reply failure(int ret, std::string error) {
    Reply r;
    r.ret = ret;
    r.error = std::move(error);
    return r;
  }

  static Reply decodeReply(const PollResult* m) {
    Reply r;
    r.ret = m->ret_code;
    if (m->ret_code == NIMFFI_RET_OK) {
      r.payload.assign(m->payload, m->payload + m->len);
    } else {
      r.error.assign(reinterpret_cast<const char*>(m->payload), m->len);
    }
    return r;
  }

  // Takes one message of the current context out, waiting up to `ms` for it, and
  // dispatches it. Only the thread that holds lock_.
  int serveOne(int32_t ms) {
    void* ctx = nullptr;
    uint64_t epoch = 0;
    {
      std::lock_guard<std::mutex> state(state_mu_);
      ctx = ctx_.load();
      epoch = epoch_;
    }
    if (!ctx) return NIMFFI_RET_CLOSED;
    const PollResult* m = nullptr;
    const int rc = lib_.poll(ctx, ms, &m);
    if (rc == NIMFFI_RET_OK && m) {
      dispatch(m, epoch);
    } else if (rc == NIMFFI_RET_CLOSED || rc == NIMFFI_RET_INVALID_CTX) {
      markClosed(epoch);
    }
    return rc == NIMFFI_RET_OK && !m ? NIMFFI_RET_TIMEOUT : rc;
  }

  size_t serveLocked() {
    size_t served = 0;
    while (ctx_ && serveOne(0) == NIMFFI_RET_OK) ++served;
    return served;
  }

  void waitLoopExit() {
    std::unique_lock<std::mutex> guard(loop_mu_);
    if (looping_ && loop_thread_ != std::this_thread::get_id()) {
      loop_cv_.wait(guard, [&] { return !looping_; });
    }
  }

  // Runs `f`, a handler or callback of the host's, and reports it when it kept
  // the pump longer than the limit.
  template <class F>
  void timed(const char* what, F&& f) {
    const auto start = std::chrono::steady_clock::now();
    f();
    const auto took = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - start);
    if (slow_limit_.count() > 0 && took > slow_limit_ && on_slow_) on_slow_(what, took);
  }

#ifndef NIM_FFI_NO_RUNLOOP
  static constexpr int kWaitSliceMs = 50;  // how soon runLoop() notices stop()

  // Waits up to `ms` for the library's wake handle. The handle is already an epoll
  // descriptor, a kqueue or an Event, so a plain poll() or wait is enough.
  static void waitReadable(int64_t fd, int ms) {
#ifdef _WIN32
    if (WaitForSingleObject(reinterpret_cast<HANDLE>(fd), static_cast<DWORD>(ms)) ==
        WAIT_FAILED) {
      std::this_thread::sleep_for(std::chrono::milliseconds(ms));  // bad handle: do not spin
    }
#else
    pollfd p{static_cast<int>(fd), POLLIN, 0};
    const int n = ::poll(&p, 1, ms);
    if (n > 0 && !(p.revents & POLLIN)) {
      std::this_thread::sleep_for(std::chrono::milliseconds(ms));  // error: do not spin
    }
#endif
  }
#endif

  template <class Submit>
  Reply callWith(Submit submit, std::chrono::milliseconds timeout) {
    const auto deadline = std::chrono::steady_clock::now() + timeout;
    InFlight in_flight(*this);
    auto waiter = std::make_shared<Waiter>();
    uint64_t id = 0;
    {
      // Held over the submit, so the reply cannot be dispatched before it has a waiter.
      std::unique_lock<std::mutex> state(state_mu_);
      awaitCreate(state, deadline);
      if (!ctx_) return failure(NIMFFI_RET_INVALID_CTX, "no context");
      const int rc = submit(ctx_.load(), &id);
      // no reply will come for this call; the code says why
      if (rc != NIMFFI_RET_OK) return failure(rc, "not accepted, rc=" + std::to_string(rc));
      waiting_[id] = waiter;
    }
    return waitFor(id, waiter, deadline, timeout);
  }

  // Lets the thread that is creating, and so its handlers, through at once.
  void awaitCreate(std::unique_lock<std::mutex>& state,
                   std::chrono::steady_clock::time_point deadline) {
    while (creating_ && creator_ != std::this_thread::get_id() &&
           std::chrono::steady_clock::now() < deadline) {
      changed_.wait_for(state, std::chrono::milliseconds(kSliceMs));
    }
  }

  // The context is gone: nothing more will come, and every waiter is told so
  // instead of waiting for a reply that cannot arrive. The caller holds state_mu_,
  // and hands the result to tellClosed() once it has let go of it.
  Pending closeLocked(const char* text) {
    ctx_ = nullptr;
    ++epoch_;
    for (auto& entry : waiting_) {
      entry.second->reply = failure(NIMFFI_RET_CLOSED, text);
      entry.second->ready = true;
    }
    waiting_.clear();
    Pending pending = std::move(done_);
    done_.clear();
    changed_.notify_all();
    return pending;
  }

  static void tellClosed(const Pending& pending, const char* text) {
    const Reply r = failure(NIMFFI_RET_CLOSED, text);
    for (const auto& entry : pending) entry.second(r);
  }

  // Closes the context of `epoch`, unless the host has moved on from it.
  void markClosed(uint64_t epoch) {
    Pending pending;
    {
      std::lock_guard<std::mutex> state(state_mu_);
      if (epoch != epoch_) return;
      pending = closeLocked("context closed");
    }
    tellClosed(pending, "context closed");
  }

  // Waits for `waiter` to be answered, serving the queue whenever no other thread
  // does. A timeout is the host's own deadline running out, so a library reply
  // that itself carries NIMFFI_RET_TIMEOUT is not mistaken for it.
  Reply waitFor(uint64_t id, const std::shared_ptr<Waiter>& waiter,
                std::chrono::steady_clock::time_point deadline, std::chrono::milliseconds timeout) {
    Waiting waiting{*this, id, waiter};
    for (;;) {
      int32_t slice = 0;
      {
        std::unique_lock<std::mutex> state(state_mu_);
        if (waiter->ready) return std::move(waiter->reply);
        const auto left = std::chrono::duration_cast<std::chrono::milliseconds>(
            deadline - std::chrono::steady_clock::now());
        if (left.count() <= 0) return failure(NIMFFI_RET_TIMEOUT, timeoutText(timeout));
        slice = static_cast<int32_t>(std::min<int64_t>(left.count(), kSliceMs));
        // try_lock only, so taking it with state_mu_ held cannot deadlock.
        if (!lock_.try_lock()) {
          changed_.wait_for(state, std::chrono::milliseconds(slice));
          continue;
        }
      }
      int rc = NIMFFI_RET_OK;
      {
        Serving serving(*this);
        rc = serveOne(slice);
      }
      if (rc != NIMFFI_RET_OK && rc != NIMFFI_RET_TIMEOUT) {
        std::lock_guard<std::mutex> state(state_mu_);
        if (waiter->ready) return std::move(waiter->reply);
        return failure(rc, "poll rc=" + std::to_string(rc));
      }
    }
  }

  void event(uint64_t name_id, const PollResult* m) {
    if (on_event_) {
      timed("an event handler", [&] { on_event_(name_id, m->payload, m->len); });
    }
  }

  void dispatch(const PollResult* m, uint64_t epoch) {
    switch (m->kind) {
      case NIMFFI_MSG_REPLY: {
        Done done;
        {
          std::lock_guard<std::mutex> state(state_mu_);
          if (epoch != epoch_) break;  // ids start over in another context
          if (auto it = waiting_.find(m->id); it != waiting_.end()) {
            it->second->reply = decodeReply(m);
            it->second->ready = true;
            waiting_.erase(it);
            changed_.notify_all();
          } else if (auto cb = done_.find(m->id); cb != done_.end()) {
            done = std::move(cb->second);
            done_.erase(cb);
          }
        }
        if (done) timed("a submit callback", [&] { done(decodeReply(m)); });
        break;
      }
      case NIMFFI_MSG_EVENT:
        event(m->name_id, m);
        break;
      case NIMFFI_MSG_NOT_RESPONDING_HEARTBEAT:
      case NIMFFI_MSG_NOT_RESPONDING_QUEUE_FULL:
        event(nimffi_name_id("not_responding"), m);
        break;
      case NIMFFI_MSG_RESPONDING:
        event(nimffi_name_id("responding"), m);
        break;
      case NIMFFI_MSG_REVERSE_CALL:
        if (on_reverse_) {
          timed("a reverse-call handler",
                [&] { on_reverse_(m->id, m->name_id, m->payload, m->len); });
        } else {
          reverseReply(m->id, NIMFFI_RET_ERR, std::string("no handler for reverse calls"));
        }
        break;
      case NIMFFI_MSG_CLOSED:
        markClosed(epoch);  // waiters see NIMFFI_RET_CLOSED
        break;
      default:
        break;  // STALE: the deadline decides
    }
  }

  Library lib_;
  std::atomic<void*> ctx_{nullptr};  // read from any thread; written under state_mu_
  std::chrono::milliseconds slow_limit_{50};
  SlowHandler on_slow_;
  std::atomic<bool> stop_{false};
  std::mutex loop_mu_;  // looping_ and loop_thread_: whether, and on which thread, runLoop() runs
  std::condition_variable loop_cv_;
  bool looping_ = false;
  std::thread::id loop_thread_;
  std::recursive_mutex lock_;  // the queue is served from one thread at a time
  // state_mu_ guards everything below it. It is never held while a handler or a
  // `submit` callback runs, nor while waiting inside the library's poll.
  std::mutex state_mu_;
  std::condition_variable changed_;  // a reply, a close, or the serving lock let go
  std::map<uint64_t, std::shared_ptr<Waiter>> waiting_;
  std::map<uint64_t, Done> done_;  // replies handed to a callback
  uint64_t epoch_ = 0;             // moves on with every change of context
  bool owned_ = true;              // false for an attach()ed context: the library owns it
  bool creating_ = false;
  std::thread::id creator_;
  int in_flight_ = 0;
  EventHandler on_event_;
  ReverseHandler on_reverse_;
};

}  // namespace nim_ffi

#endif  // NIM_FFI_HOST_HPP
