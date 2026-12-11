    ListenerHandle {{NAME}}(std::function<void(const {{PAYLOAD}}&)> handler) {
        return addListener_("{{WIRE}}", [h = std::move(handler)](const std::uint8_t* p, std::size_t n) {
            auto decoded = decodeCborFFI<{{PAYLOAD}}>(std::vector<std::uint8_t>(p, p + n));
            if (decoded.isOk()) {
                h(decoded.value());
            } else {
                std::fprintf(stderr, "nim_ffi: event {{WIRE}}: could not decode the payload: %s\n", decoded.error().c_str());
            }
        });
    }
