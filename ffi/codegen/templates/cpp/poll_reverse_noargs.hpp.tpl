    // Sets the handler that answers the library's `{{WIRE}}` call, replacing any earlier one.
    void on{{PASCAL}}(std::function<void(Responder<{{REPLY}}>)> handler) {
        registerReverse_("{{WIRE}}", [this, h = std::move(handler)](std::uint64_t callId, const std::uint8_t*, std::size_t) {
            h(Responder<{{REPLY}}>(nim_ffi_detail::ResponderKey{}, host_, callId));
        });
    }
