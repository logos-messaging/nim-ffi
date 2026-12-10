    void on{{PASCAL}}(std::function<void(Responder<{{REPLY}}>)> handler) {
        registerReverse_("{{WIRE}}", [this, h = std::move(handler)](std::uint64_t callId, const std::uint8_t*, std::size_t) {
            h(Responder<{{REPLY}}>(host_, callId));
        });
    }
