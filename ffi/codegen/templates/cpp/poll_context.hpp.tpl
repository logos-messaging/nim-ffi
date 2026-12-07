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
    // Handlers must return quickly. host() is the underlying nim_ffi::Host, for
    // reverse-call handlers (onReverseCall / reverseReply) and the slow-handler hook.
    // For epoll, kqueue and Windows wiring see nim_ffi_host.hpp.
#ifndef NIM_FFI_NO_RUNLOOP
    void runLoop() { host_->runLoop(); }
#endif
    size_t poll() { return host_->poll(); }
    void stop() { host_->stop(); }
    nim_ffi::Host& host() { return *host_; }
    int64_t fd() const { return host_->fd(); }

{{METHODS}}
//@reverse
    // The library asks the host questions: answer them with host().onReverseCall(...)
    // and host().reverseReply(...); a call with no handler is refused.

//@end
private:
    {{CTX}}(std::unique_ptr<nim_ffi::Host> host, std::chrono::milliseconds timeout)
        : timeout_(timeout), host_(std::move(host)) {
    }

    std::chrono::milliseconds timeout_;
    // Last, so the context is destroyed before the state its handlers use.
    std::unique_ptr<nim_ffi::Host> host_;
};
