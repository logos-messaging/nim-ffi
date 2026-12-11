    // Sets the handler that answers the library's `{{WIRE}}` call, replacing any earlier one.
    void on{{PASCAL}}(std::function<void(const {{ARGS}}&, Responder<{{REPLY}}>)> handler) {
        registerReverse_("{{WIRE}}", [this, h = std::move(handler)](std::uint64_t callId, const std::uint8_t* p, std::size_t n) {
            Responder<{{REPLY}}> responder(nim_ffi_detail::ResponderKey{}, host_, callId);
            auto args = decodeCborFFI<{{ARGS}}>(std::vector<std::uint8_t>(p, p + n));
            if (args.isErr()) {
                responder.err("{{WIRE}}: could not decode the arguments: " + args.error());
                return;
            }
            h(args.value(), std::move(responder));
        });
    }
