class {{CTX}} {
public:
    {{CTX}}(const {{CTX}}&) = delete;
    {{CTX}}& operator=(const {{CTX}}&) = delete;

{{CREATE_METHODS}}
    // Events and reverse calls are served by whoever runs the library's queue, on that
    // thread; calls such as the methods below serve it themselves while they wait.
    //   runLoop(): blocks this thread and serves until stop(). For an app with no loop:
    //               ctx->runLoop();   // or on a thread of yours, with stop() from another
    //   poll():    serves what is waiting and returns at once; call it once per
    //             iteration or tick of a loop of your own, or, in a loop with descriptor
    //             watchers (Qt, libuv, asio, ...), when fd() is readable.
    // Handlers must return quickly. host() is the underlying nim_ffi::Host, for the
    // slow-handler hook and anything the typed API does not cover.
    // For epoll, kqueue and Windows wiring see nim_ffi_host.hpp.
    // One of these that shares its name with a method of the library is left out:
    // reach it through host(), which is ffiHost() when the library has a `host` method.
//@pump_runLoop
#ifndef NIM_FFI_NO_RUNLOOP
    void runLoop() { host_->runLoop(); }
#endif
//@end
//@pump_poll
    size_t poll() { return host_->poll(); }
//@end
//@pump_stop
    void stop() { host_->stop(); }
//@end
//@pump_host
    nim_ffi::Host& host() { return *host_; }
//@end
//@pump_ffiHost
    nim_ffi::Host& ffiHost() { return *host_; }
//@end
//@pump_fd
    int64_t fd() const { return host_->fd(); }
//@end

{{METHODS}}
//@events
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

//@end
//@emit
    // Events the host sends the library ({.ffiReverseEvent.}); ok() means queued.
{{EMIT_METHODS}}
//@end
//@reverse
    // Reverse calls: the library asks the host something and waits. Register one handler
    // per call. It runs on the thread that serves the queue, so it must return quickly:
    // answer through the Responder, now or later from any thread. A call with no handler
    // is refused. These handlers set host().onReverseCall(...), so do not set both.

{{REVERSE_METHODS}}
//@end
private:
//@static
    // Static procs reply on the library's own context, which it owns: one host, kept for
    // the process, attached to it. Attached again whenever the library names another one
    // (it was not ready on the first call, or it was shut down since).
    static nim_ffi::Host& staticHost_() {
        static nim_ffi::Host* host = new nim_ffi::Host(nim_ffi::Library{nullptr, nullptr, ::{{LIB}}_poll, ::{{LIB}}_poll_fd, ::{{LIB}}_reverse_reply});
        host->reattach(::{{LIB}}_static_ctx());
        return *host;
    }

//@end
//@events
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

//@end
//@reverse
    using ReverseFn_ = std::function<void(std::uint64_t, const std::uint8_t*, std::size_t)>;

    void registerReverse_(const char* wireName, ReverseFn_ fn) {
        std::lock_guard<std::mutex> lock(reverseMu_);
        reverseHandlers_[nimffi_name_id(wireName)] = std::make_shared<ReverseFn_>(std::move(fn));
    }

    // Runs on the thread that serves the queue; the handler is copied out so it may register others.
    void dispatchReverse_(std::uint64_t callId, std::uint64_t nameId, const std::uint8_t* p, std::size_t n) {
        std::shared_ptr<ReverseFn_> fn;
        {
            std::lock_guard<std::mutex> lock(reverseMu_);
            const auto it = reverseHandlers_.find(nameId);
            if (it != reverseHandlers_.end()) fn = it->second;
        }
        if (fn) {
            (*fn)(callId, p, n);
        } else {
            host_->reverseReply(callId, NIMFFI_RET_ERR, std::string("no handler for this reverse call"));
        }
    }

//@end
    {{CTX}}(std::shared_ptr<nim_ffi::Host> host, std::chrono::milliseconds timeout)
        : timeout_(timeout), host_(std::move(host)) {
//@events
        host_->onEvent([this](std::uint64_t id, const std::uint8_t* p, std::size_t n) { dispatchEvent_(id, p, n); });
//@end
//@reverse
        host_->onReverseCall([this](std::uint64_t callId, std::uint64_t nameId, const std::uint8_t* p, std::size_t n) { dispatchReverse_(callId, nameId, p, n); });
//@end
    }

    std::chrono::milliseconds timeout_;
//@events
    std::mutex listenersMu_;
    std::vector<Listener_> listeners_;
    std::uint64_t nextListenerId_ = 0;
    std::condition_variable idle_;  // a run of a handler ended
//@end
//@reverse
    std::mutex reverseMu_;
    std::unordered_map<std::uint64_t, std::shared_ptr<ReverseFn_>> reverseHandlers_;
//@end
    // Last, so the context is destroyed before the state its handlers use.
    std::shared_ptr<nim_ffi::Host> host_;
};
