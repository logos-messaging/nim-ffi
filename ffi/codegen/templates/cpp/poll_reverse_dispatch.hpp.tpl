    // Routes each incoming reverse call to the right handler.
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

