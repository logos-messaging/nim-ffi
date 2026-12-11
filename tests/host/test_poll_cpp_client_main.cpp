// The generated poll-mode client (pollfake.hpp, written by test_cpp_poll_codegen.nim)
// against a scripted fake `pollfake` library: create, a typed call, and an event
// that arrives ahead of the reply and is delivered to its typed listener.
#include "pollfake.hpp"

#include <cstdio>
#include <cstdlib>
#include <deque>
#include <algorithm>
#include <atomic>
#include <mutex>
#include <optional>
#include <thread>

#define CHECK(c) do { if (!(c)) { std::printf("FAIL line %d: %s\n", __LINE__, #c); std::exit(1); } } while (0)

static int fakeCtx = 1;
// `ctx` is whose queue the message is in.
struct Msg { uint32_t kind; uint64_t id; uint64_t name_id; int ret; std::vector<uint8_t> payload; void* ctx = &fakeCtx; };

static std::deque<Msg> queue;
static std::mutex qmu;
static std::atomic<uint64_t> nextId{0};
static std::atomic<int> destroyed{0};
static std::atomic<bool> holdReply{false}, replyHeld{false};

extern "C" {
int pollfake_create(const uint8_t*, size_t, void** ctx, uint64_t* id) {
  *ctx = &fakeCtx;
  *id = ++nextId;
  queue.push_back({NIMFFI_MSG_REPLY, *id, 0, NIMFFI_RET_OK, {}});
  return NIMFFI_RET_OK;
}
int pollfake_destroy(void*) { ++destroyed; return NIMFFI_RET_OK; }
int pollfake_echo(void*, const uint8_t*, size_t, uint64_t* id) {
  *id = ++nextId;
  auto tick = encodeCborFFI(TickPayload{7});
  std::lock_guard<std::mutex> guard(qmu);
  queue.push_back({NIMFFI_MSG_EVENT, 0, nimffi_name_id("on_tick"), NIMFFI_RET_OK, tick.value()});
  auto reply = encodeCborFFI(std::string("echoed"));
  queue.push_back({NIMFFI_MSG_REPLY, *id, 0, NIMFFI_RET_OK, reply.value()});
  return NIMFFI_RET_OK;
}
static int staticCtx = 2;
static int nextStaticCtx = 3;
static void* currentStaticCtx = &staticCtx;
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
  auto reply = encodeCborFFI(std::string("pong"));
  std::lock_guard<std::mutex> guard(qmu);
  queue.push_back({NIMFFI_MSG_REPLY, *id, 0, NIMFFI_RET_OK, reply.value(), currentStaticCtx});
  return NIMFFI_RET_OK;
}
int pollfake_poll(void* ctx, int32_t timeoutMs, const PollResult** out) {
  // One result per thread: two contexts are polled from two threads at once.
  static thread_local PollResult cur;
  static thread_local std::vector<uint8_t> curPayload;
  std::unique_lock<std::mutex> guard(qmu);
  const auto next = std::find_if(queue.begin(), queue.end(), [&](const Msg& q) { return q.ctx == ctx; });
  if (next == queue.end()) {
    guard.unlock();
    std::this_thread::sleep_for(std::chrono::milliseconds(timeoutMs));
    return NIMFFI_RET_TIMEOUT;
  }
  Msg m = std::move(*next);
  queue.erase(next);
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
struct ReverseAnswerSeen { uint64_t call; int ret; std::vector<uint8_t> payload; };
static std::mutex revMu;
static std::vector<ReverseAnswerSeen> revAnswers;
int pollfake_reverse_reply(void*, uint64_t call, int ret, const uint8_t* payload, size_t len) {
  while (holdReply) {
    replyHeld = true;
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
  std::lock_guard<std::mutex> guard(revMu);
  revAnswers.push_back({call, ret, std::vector<uint8_t>(payload, payload + len)});
  return NIMFFI_RET_OK;
}
int pollfake_shutdown(void) { return NIMFFI_RET_OK; }
}

int main() {
  auto created = FakeCtx::create(std::string("t"), std::chrono::milliseconds(500));
  CHECK(created.isOk());
  auto owner = std::move(created.value());
  auto& ctx = *owner;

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
  auto tickNow = [] {
    std::lock_guard<std::mutex> guard(qmu);
    queue.push_back({NIMFFI_MSG_EVENT, 0, nimffi_name_id("on_tick"), NIMFFI_RET_OK,
                     encodeCborFFI(TickPayload{1}).value()});
  };
  // a removal from another thread waits for the handler that is running
  std::atomic<bool> entered{false}, left{false};
  const auto slow = ctx.addOnTickListener([&](const TickPayload&) {
    entered = true;
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    left = true;
  });
  tickNow();
  std::thread server([&] { ctx.poll(); });
  while (!entered) std::this_thread::sleep_for(std::chrono::milliseconds(1));
  CHECK(ctx.removeEventListener(slow));
  CHECK(left);
  server.join();
  // Reverse calls: the library asks, the typed handler answers through a Responder.
  const auto pushReverse = [](uint64_t call, const char* wire, std::vector<uint8_t> args) {
    std::lock_guard<std::mutex> guard(qmu);
    queue.push_back({NIMFFI_MSG_REVERSE_CALL, call, nimffi_name_id(wire), NIMFFI_RET_OK, std::move(args)});
  };
  const auto lastAnswer = [] {
    std::lock_guard<std::mutex> guard(revMu);
    return revAnswers.back();
  };
  const auto answerCount = [] {
    std::lock_guard<std::mutex> guard(revMu);
    return revAnswers.size();
  };
  const auto text = [](const std::vector<uint8_t>& payload) {
    return std::string(payload.begin(), payload.end());
  };

  ctx.onFetchHost([](const FetchHostHostCall& a, Responder<std::string> respond) {
    respond.ok("body of " + a.url);
  });
  pushReverse(500, "fetch_host", encodeCborFFI(FetchHostHostCall{"u"}).value());
  CHECK(ctx.poll() == 1);
  CHECK(lastAnswer().call == 500 && lastAnswer().ret == NIMFFI_RET_OK);
  CHECK(decodeCborFFI<std::string>(lastAnswer().payload).value() == "body of u");

  // answered later, from another thread: the pump is free in between
  std::optional<Responder<std::string>> held;
  std::atomic<bool> haveHeld{false};
  ctx.onFetchHost([&](const FetchHostHostCall&, Responder<std::string> respond) {
    held = respond;
    haveHeld = true;
  });
  const auto before = answerCount();
  pushReverse(503, "fetch_host", encodeCborFFI(FetchHostHostCall{"later"}).value());
  CHECK(ctx.poll() == 1 && haveHeld.load());
  CHECK(answerCount() == before);  // nothing answered yet
  std::thread([held] { held->ok("late"); }).join();
  CHECK(lastAnswer().call == 503 && decodeCborFFI<std::string>(lastAnswer().payload).value() == "late");
  held->err("a second answer is ignored");
  CHECK(lastAnswer().call == 503 && lastAnswer().ret == NIMFFI_RET_OK);

  // a handler that drops its Responder: the library hears at once
  ctx.onFetchHost([](const FetchHostHostCall&, Responder<std::string>) {});
  pushReverse(504, "fetch_host", encodeCborFFI(FetchHostHostCall{"y"}).value());
  CHECK(ctx.poll() == 1);
  CHECK(lastAnswer().call == 504 && lastAnswer().ret == NIMFFI_RET_ERR);
  CHECK(text(lastAnswer().payload).find("dropped") != std::string::npos);

  // a call nobody handles
  pushReverse(506, "unknown_call", {0xa0});
  CHECK(ctx.poll() == 1);
  CHECK(lastAnswer().call == 506 && lastAnswer().ret == NIMFFI_RET_ERR);
  CHECK(text(lastAnswer().payload).find("no handler") != std::string::npos);

  // no arguments, and nothing to return
  ctx.onHostTick([](Responder<std::string> respond) { respond.ok("tock"); });
  pushReverse(507, "host_tick", {0xa0});
  CHECK(ctx.poll() == 1);
  CHECK(lastAnswer().call == 507 && decodeCborFFI<std::string>(lastAnswer().payload).value() == "tock");
  ctx.onHostNotify([](const FetchHostHostCall&, Responder<void> respond) { respond.ok(); });
  pushReverse(508, "host_notify", encodeCborFFI(FetchHostHostCall{"n"}).value());
  CHECK(ctx.poll() == 1);
  CHECK(lastAnswer().call == 508 && lastAnswer().ret == NIMFFI_RET_OK);
  CHECK(lastAnswer().payload == std::vector<uint8_t>{0xf6});

  // two listeners on one event; a handler removes the other and adds a third
  int first = 0, second = 0, third = 0;
  FakeCtx::ListenerHandle one, two;
  one = ctx.addOnTickListener([&](const TickPayload&) {
    if (++first == 2) {
      CHECK(ctx.removeEventListener(two));
      ctx.addOnTickListener([&](const TickPayload&) { ++third; });
    }
  });
  two = ctx.addOnTickListener([&](const TickPayload&) { ++second; });
  tickNow();
  CHECK(ctx.poll() == 1 && first == 1 && second == 1);
  tickNow();
  CHECK(ctx.poll() == 1 && first == 2 && second == 1 && third == 0);
  tickNow();
  CHECK(ctx.poll() == 1 && first == 3 && second == 1 && third == 1);
  CHECK(ctx.removeEventListener(one));

  // runLoop(done) returns on its own condition, with nobody calling stop()
  int checks = 0;
  ctx.runLoop([&] { return ++checks > 1; });
  CHECK(checks == 2);

  // static calls while another thread serves the instance
  std::atomic<int> ticks{0};
  ctx.addOnTickListener([&](const TickPayload&) { ++ticks; });
  std::thread loop([&] { ctx.runLoop(); });
  for (int i = 0; i < 20; ++i) {
    tickNow();
    const auto answer = FakeCtx::ping();
    CHECK(answer.isOk() && answer.value() == "pong");
  }
  while (ticks < 20) std::this_thread::sleep_for(std::chrono::milliseconds(1));

  // the context is destroyed while another thread is in the middle of answering
  holdReply = true;
  std::optional<Responder<std::string>> parked;
  std::atomic<bool> haveParked{false};
  ctx.onFetchHost([&](const FetchHostHostCall&, Responder<std::string> respond) {
    parked = respond;
    haveParked = true;
  });
  pushReverse(509, "fetch_host", encodeCborFFI(FetchHostHostCall{"z"}).value());
  while (!haveParked) std::this_thread::sleep_for(std::chrono::milliseconds(1));
  std::thread late([&] { parked->ok("too late"); });
  while (!replyHeld) std::this_thread::sleep_for(std::chrono::milliseconds(1));
  CHECK(destroyed == 0);
  owner.reset();
  CHECK(destroyed == 1);  // now, not when the answering thread lets go of the host
  loop.join();            // and nobody serves the queue any more
  holdReply = false;
  late.join();
  std::puts("ok");
  return 0;
}
