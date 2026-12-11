class {{CTX}} {
public:
    {{CTX}}(const {{CTX}}&) = delete;
    {{CTX}}& operator=(const {{CTX}}&) = delete;
    // Closes the host first: a late answer from another thread may keep it alive a moment
    // longer, and no handler may run once the members below are gone.
    ~{{CTX}}() { host_->close(); }

{{CREATE_METHODS}}
    // Events and reverse calls are served by whoever runs the library's queue, on that
    // thread; calls such as the methods below serve it themselves while they wait.
    //   runLoop(): blocks this thread and serves until stop(), or until `done` returns
    //             true if you pass it. For an app with no loop:
    //               ctx->runLoop();   // or on a thread of yours, with stop() from another
    //   poll():    serves what is waiting and returns at once; call it once per
    //             iteration or tick of a loop of your own, or, in a loop with descriptor
    //             watchers (Qt, libuv, asio, ...), when fd() is readable.
    // Handlers must return quickly. host() is the underlying nim_ffi::Host, for the
    // slow-handler hook and anything the typed API does not cover. Do not set
    // host().onEvent(...): it replaces the hook the typed listeners are served through.
    // For epoll, kqueue and Windows wiring see nim_ffi_host.hpp.
#ifndef NIM_FFI_NO_RUNLOOP
    void runLoop(const std::function<bool()>& done = {}) { host_->runLoop(done); }
#endif
    size_t poll() { return host_->poll(); }
    void stop() { host_->stop(); }
    nim_ffi::Host& host() { return *host_; }
    int64_t fd() const { return host_->fd(); }

{{METHODS}}
    struct ListenerHandle { std::uint64_t id = 0; };

{{EVENT_METHODS}}
    // The handler does not run again after this. It also waits for a run in progress on
    // another thread, so what the handler uses is then safe to free; from inside any
    // handler it returns at once instead, since two such waits could never end.
    bool removeEventListener(ListenerHandle handle) {
        std::unique_lock<std::mutex> lock(listenersMu_);
        const auto it = std::find_if(listeners_.begin(), listeners_.end(), [&](const Listener_& l) { return l.id == handle.id; });
        if (it == listeners_.end()) return false;
        const auto slot = it->slot;
        slot->removed = true;
        listeners_.erase(it);
        if (nim_ffi_detail::runningHandlers() == 0) idle_.wait(lock, [&] { return slot->running == 0; });
        return true;
    }

{{EMIT_METHODS}}
{{REVERSE_NOTE}}
{{REVERSE_METHODS}}
private:
{{STATIC_HOST}}
    using EventFn_ = std::function<void(const std::uint8_t*, std::size_t)>;
    struct Slot_ { EventFn_ fn; int running = 0; bool removed = false; };  // the flags: under listenersMu_
    struct Listener_ { std::uint64_t id; std::uint64_t nameId; std::shared_ptr<Slot_> slot; };

    ListenerHandle addListener_(const char* wireName, EventFn_ fn) {
        std::lock_guard<std::mutex> lock(listenersMu_);
        const auto id = ++nextListenerId_;
        listeners_.push_back(Listener_{id, nimffi_name_id(wireName), std::make_shared<Slot_>(Slot_{std::move(fn)})});
        return ListenerHandle{id};
    }

    // Marks one run of a handler as over, also when it throws.
    struct Run_ {
        {{CTX}}& ctx;
        Slot_& slot;
        ~Run_() {
            --nim_ffi_detail::runningHandlers();
            std::lock_guard<std::mutex> lock(ctx.listenersMu_);
            --slot.running;
            ctx.idle_.notify_all();
        }
    };

    // Runs on the thread that pumps; the handlers are copied out so one may add or remove listeners.
    void dispatchEvent_(std::uint64_t nameId, const std::uint8_t* p, std::size_t n) {
        std::vector<std::shared_ptr<Slot_>> matched;
        {
            std::lock_guard<std::mutex> lock(listenersMu_);
            for (const auto& l : listeners_) if (l.nameId == nameId) matched.push_back(l.slot);
        }
        for (const auto& slot : matched) {
            {
                std::lock_guard<std::mutex> lock(listenersMu_);
                if (slot->removed) continue;
                ++slot->running;
            }
            ++nim_ffi_detail::runningHandlers();
            const Run_ run{*this, *slot};
            slot->fn(p, n);
        }
    }

{{REVERSE_DISPATCH}}
    {{CTX}}(std::shared_ptr<nim_ffi::Host> host, std::chrono::milliseconds timeout)
        : timeout_(timeout), host_(std::move(host)) {
        host_->onEvent([this](std::uint64_t id, const std::uint8_t* p, std::size_t n) { dispatchEvent_(id, p, n); });
{{REVERSE_HOOKUP}}
    }

    std::chrono::milliseconds timeout_;
    std::mutex listenersMu_;
    std::vector<Listener_> listeners_;
    std::uint64_t nextListenerId_ = 0;
    std::condition_variable idle_;  // a run of a handler ended
{{REVERSE_MEMBERS}}
    std::shared_ptr<nim_ffi::Host> host_;
};
