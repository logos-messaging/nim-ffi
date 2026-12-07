    // Static procs reply on the library's own context, which it owns: one host, kept for
    // the process, attached to it. Attached again whenever the library names another one
    // (it was not ready on the first call, or it was shut down since).
    static nim_ffi::Host& staticHost_() {
        static nim_ffi::Host* host = new nim_ffi::Host(nim_ffi::Library{nullptr, nullptr, ::{{LIB}}_poll, ::{{LIB}}_poll_fd, ::{{LIB}}_reverse_reply});
        host->reattach(::{{LIB}}_static_ctx());
        return *host;
    }

