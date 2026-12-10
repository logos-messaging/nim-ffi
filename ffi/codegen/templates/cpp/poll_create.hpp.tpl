    static Result<std::unique_ptr<{{CTX}}>> create({{PARAMS}}) {
        const auto ffi_req_ = {{REQ}};
        auto ffi_enc_ = encodeCborFFI(ffi_req_);
        if (ffi_enc_.isErr()) return Result<std::unique_ptr<{{CTX}}>>::err("create: could not encode the request: " + ffi_enc_.error());
        auto ffi_host_ = std::make_shared<nim_ffi::Host>(nim_ffi::Library{::{{PROC}}, ::{{LIB}}_destroy, ::{{LIB}}_poll, ::{{LIB}}_poll_fd, ::{{LIB}}_reverse_reply});
        const auto ffi_reply_ = ffi_host_->create(ffi_enc_.value(), timeout);
        if (ffi_reply_.ret != NIMFFI_RET_OK) return Result<std::unique_ptr<{{CTX}}>>::err(ffiPollError_("create", ffi_reply_));
        return Result<std::unique_ptr<{{CTX}}>>::ok(std::unique_ptr<{{CTX}}>(new {{CTX}}(std::move(ffi_host_), timeout)));
    }
