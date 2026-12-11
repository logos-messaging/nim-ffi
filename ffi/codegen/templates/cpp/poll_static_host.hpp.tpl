    // Static procs reply on the library's own context: one host for the process,
    // reattached when the library names another one (not ready yet, or shut down).
    static nim_ffi::Host& staticHost_() {
        static nim_ffi::Host* host = new nim_ffi::Host(nim_ffi::Library{nullptr, nullptr, ::{{LIB}}_poll, ::{{LIB}}_poll_fd, ::{{LIB}}_reverse_reply});
        host->reattach(::{{LIB}}_static_ctx());
        return *host;
    }

