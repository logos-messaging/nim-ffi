// The generated poll-mode client (pollfake.hpp, written by test_cpp_poll_codegen.nim)
// against a scripted fake `pollfake` library: create, a typed call, and an event
// that arrives ahead of the reply and is delivered to its typed listener.
#include "pollfake.hpp"

#include <cstdio>
#include <cstdlib>
#include <deque>
#include <atomic>
#include <mutex>
#include <thread>

#define CHECK(c) do { if (!(c)) { std::printf("FAIL line %d: %s\n", __LINE__, #c); std::exit(1); } } while (0)

struct Msg { uint32_t kind; uint64_t id; uint64_t name_id; int ret; std::vector<uint8_t> payload; };

static std::deque<Msg> queue;
static std::mutex qmu;  // runLoop() polls on another thread while main pushes
static PollResult cur;
static std::vector<uint8_t> curPayload;
static uint64_t nextId = 0;
static int fakeCtx = 1;

extern "C" {
int pollfake_create(const uint8_t*, size_t, void** ctx, uint64_t* id) {
  *ctx = &fakeCtx;
  *id = ++nextId;
  queue.push_back({NIMFFI_MSG_REPLY, *id, 0, NIMFFI_RET_OK, {}});
  return NIMFFI_RET_OK;
}
int pollfake_destroy(void*) { return NIMFFI_RET_OK; }
int pollfake_echo(void*, const uint8_t*, size_t, uint64_t* id) {
  *id = ++nextId;
  auto tick = encodeCborFFI(TickPayload{7});
  queue.push_back({NIMFFI_MSG_EVENT, 0, nimffi_name_id("on_tick"), NIMFFI_RET_OK, tick.value()});
  auto reply = encodeCborFFI(std::string("echoed"));
  queue.push_back({NIMFFI_MSG_REPLY, *id, 0, NIMFFI_RET_OK, reply.value()});
  return NIMFFI_RET_OK;
}
static int staticCtx = 2;
static int nextStaticCtx = 3;
static void* currentStaticCtx = &staticCtx;
static bool badReply = false;
static int64_t emitted = 0;
static std::atomic<int> staticCtxCalls{0};
// Not ready on the first call, as a library still starting up would be.
void* pollfake_static_ctx(void) { return staticCtxCalls++ == 0 ? nullptr : currentStaticCtx; }
int pollfake_emit_host_tick(void*, const uint8_t* p, size_t n) {
  auto req = decodeCborFFI<HostTickReq>(std::vector<uint8_t>(p, p + n));
  if (req.isErr()) return NIMFFI_RET_ERR;
  emitted = req.value().n;
  return NIMFFI_RET_OK;
}
int pollfake_ping(const uint8_t*, size_t, uint64_t* id) {
  *id = ++nextId;
  auto reply = badReply ? encodeCborFFI(TickPayload{1}) : encodeCborFFI(std::string("pong"));
  queue.push_back({NIMFFI_MSG_REPLY, *id, 0, NIMFFI_RET_OK, reply.value()});
  return NIMFFI_RET_OK;
}
int pollfake_poll(void*, int32_t timeoutMs, const PollResult** out) {
  std::unique_lock<std::mutex> guard(qmu);
  if (queue.empty()) {
    guard.unlock();
    std::this_thread::sleep_for(std::chrono::milliseconds(timeoutMs));
    return NIMFFI_RET_TIMEOUT;
  }
  Msg m = std::move(queue.front());
  queue.pop_front();
  curPayload = std::move(m.payload);
  cur = PollResult{};
  cur.struct_size = sizeof(PollResult);
  cur.kind = m.kind;
  cur.id = m.id;
  cur.name_id = m.name_id;
  cur.ret_code = m.ret;
  cur.payload = curPayload.data();
  cur.len = curPayload.size();
  *out = &cur;
  return NIMFFI_RET_OK;
}
int64_t pollfake_poll_fd(void*) { return 7; }
int pollfake_reverse_reply(void*, uint64_t, int, const uint8_t*, size_t) { return NIMFFI_RET_OK; }
int pollfake_shutdown(void) { return NIMFFI_RET_OK; }
}

int main() {
  auto created = FakeCtx::create(std::string("t"), std::chrono::milliseconds(500));
  CHECK(created.isOk());
  auto& ctx = *created.value();

  std::atomic<int64_t> seen{0};
  const auto handle = ctx.addOnTickListener([&](const TickPayload& t) { seen = t.n; });
  CHECK(handle.id != 0);

  auto reply = ctx.echo(std::string("hi"));
  CHECK(reply.isOk() && reply.value() == "echoed");
  CHECK(seen == 7);  // the event that came ahead of the reply

  CHECK(ctx.removeEventListener(handle));
  seen = 0;
  CHECK(ctx.echo(std::string("again")).isOk());
  CHECK(seen == 0);  // removed: no longer delivered
  auto early = FakeCtx::ping();  // the static context is not ready yet
  CHECK(early.isErr() && early.error().rfind("ping: ", 0) == 0);
  auto pong = FakeCtx::ping();   // attached on the next call: a failure is not remembered
  CHECK(pong.isOk() && pong.value() == "pong");
  currentStaticCtx = &nextStaticCtx;  // as after a shutdown: the library names a new one
  CHECK(FakeCtx::ping().isOk());
  currentStaticCtx = &staticCtx;  // threads that meet the change together all succeed
  {
    std::atomic<int> failed{0};
    std::vector<std::thread> callers;
    for (int t = 0; t < 8; ++t)
      callers.emplace_back([&] {
        for (int i = 0; i < 50; ++i)
          if (FakeCtx::ping().isErr()) ++failed;
      });
    for (auto& c : callers) c.join();
    CHECK(failed == 0);
  }
  badReply = true;
  auto garbled = FakeCtx::ping();
  CHECK(garbled.isErr() && garbled.error().rfind("ping: could not decode the reply: ", 0) == 0);
  badReply = false;
  CHECK(ctx.emitOnHostTick(5).isOk() && emitted == 5);
  // a liveness message reaches its typed listener
  bool queueFull = false;
  ctx.addOnNotRespondingListener([&](const NotRespondingEvent& e) {
    queueFull = e.reason == NotRespondingReason::queueFull;
  });
  {
    std::lock_guard<std::mutex> guard(qmu);
    queue.push_back({NIMFFI_MSG_NOT_RESPONDING_QUEUE_FULL, 0, 0, NIMFFI_RET_OK,
                     encodeCborFFI(NotRespondingEvent{NotRespondingReason::queueFull}).value()});
  }
  CHECK(ctx.poll() == 1 && queueFull);
  // poll() and runLoop() serve events on the calling thread
  {
    std::lock_guard<std::mutex> guard(qmu);
    queue.push_back({NIMFFI_MSG_EVENT, 0, nimffi_name_id("on_tick"), NIMFFI_RET_OK,
                     encodeCborFFI(TickPayload{11}).value()});
  }
  seen = 0;
  const auto handle2 = ctx.addOnTickListener([&](const TickPayload& t) { seen = t.n; });
  CHECK(ctx.poll() == 1 && seen == 11);
  {
    std::lock_guard<std::mutex> guard(qmu);
    queue.push_back({NIMFFI_MSG_EVENT, 0, nimffi_name_id("on_tick"), NIMFFI_RET_OK,
                     encodeCborFFI(TickPayload{12}).value()});
  }
  std::thread runner([&] { ctx.runLoop(); });
  for (int i = 0; i < 100 && seen != 12; ++i)
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  CHECK(seen == 12);
  ctx.stop();
  runner.join();
  CHECK(ctx.removeEventListener(handle2));
  auto tickNow = [] {
    std::lock_guard<std::mutex> guard(qmu);
    queue.push_back({NIMFFI_MSG_EVENT, 0, nimffi_name_id("on_tick"), NIMFFI_RET_OK,
                     encodeCborFFI(TickPayload{1}).value()});
  };
  // a handler that removes another: the delivery in flight skips it
  int second = 0;
  FakeCtx::ListenerHandle victim;
  const auto remover = ctx.addOnTickListener([&](const TickPayload&) {
    CHECK(ctx.removeEventListener(victim));
  });
  victim = ctx.addOnTickListener([&](const TickPayload&) { ++second; });
  tickNow();
  CHECK(ctx.poll() == 1 && second == 0);
  CHECK(ctx.removeEventListener(remover));
  // a removal from another thread waits for the handler that is running
  std::atomic<bool> entered{false}, left{false};
  const auto slow = ctx.addOnTickListener([&](const TickPayload&) {
    entered = true;
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    left = true;
  });
  tickNow();
  const auto idle = ctx.addOnRespondingListener([](const RespondingEvent&) {});
  std::thread server([&] { ctx.poll(); });
  while (!entered) std::this_thread::sleep_for(std::chrono::milliseconds(1));
  CHECK(ctx.removeEventListener(idle) && !left);  // not running: nothing to wait for
  CHECK(ctx.removeEventListener(slow));
  CHECK(left);
  server.join();
  // from inside a handler of another context it does not wait, or two could deadlock
  auto other = FakeCtx::create(std::string("u"), std::chrono::milliseconds(500));
  CHECK(other.isOk());
  entered = false;
  left = false;
  const auto slow2 = ctx.addOnTickListener([&](const TickPayload&) {
    entered = true;
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    left = true;
  });
  bool returnedAtOnce = false;
  other.value()->addOnTickListener([&](const TickPayload&) {
    returnedAtOnce = ctx.removeEventListener(slow2) && !left;
  });
  tickNow();
  std::thread server2([&] { ctx.poll(); });
  while (!entered) std::this_thread::sleep_for(std::chrono::milliseconds(1));
  tickNow();
  CHECK(other.value()->poll() == 1 && returnedAtOnce);
  server2.join();
  std::puts("ok");
  return 0;
}
