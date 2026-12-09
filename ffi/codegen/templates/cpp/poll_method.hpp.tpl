    Result<{{VALUE}}> {{NAME}}({{PARAMS}}) const {
        const auto ffi_req_ = {{REQ}};
        auto ffi_enc_ = encodeCborFFI(ffi_req_);
        if (ffi_enc_.isErr()) return Result<{{VALUE}}>::err("{{NAME}}: could not encode the request: " + ffi_enc_.error());
        const auto ffi_reply_ = host_->call(::{{PROC}}, ffi_enc_.value(), timeout_);
        if (ffi_reply_.ret != NIMFFI_RET_OK) return Result<{{VALUE}}>::err(ffiPollError_("{{NAME}}", ffi_reply_));
        auto ffi_value_ = decodeCborFFI<{{VALUE}}>(ffi_reply_.payload);
        if (ffi_value_.isErr()) return Result<{{VALUE}}>::err("{{NAME}}: could not decode the reply: " + ffi_value_.error());
        return ffi_value_;
    }
