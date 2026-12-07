// ============================================================
// C FFI declarations (poll mode)
// ============================================================

#include "nim_ffi_host.hpp"

extern "C" {
{{PROC_DECLS}}
int {{LIB}}_poll(void* ctx, int32_t timeout_ms, const PollResult** msg);
int64_t {{LIB}}_poll_fd(void* ctx);
int {{LIB}}_reverse_reply(void* ctx, uint64_t call_id, int ret, const uint8_t* payload, size_t len);
void* {{LIB}}_static_ctx(void);
{{SHUTDOWN_DOC}}
int {{LIB}}_shutdown(void);
} // extern "C"

#ifndef NIM_FFI_POLL_ERROR_HPP_INCLUDED
#define NIM_FFI_POLL_ERROR_HPP_INCLUDED
namespace {
inline std::string ffiPollError_(const char* what, const nim_ffi::Reply& r) {
    return std::string(what) + ": " +
           (r.error.empty() ? "return code: " + std::to_string(r.ret) : r.error);
}
} // namespace
#endif // NIM_FFI_POLL_ERROR_HPP_INCLUDED

#ifndef NIM_FFI_RUNNING_HANDLERS_HPP_INCLUDED
#define NIM_FFI_RUNNING_HANDLERS_HPP_INCLUDED
namespace nim_ffi_detail {
// Event handlers running on this thread, of any context of any library.
inline int& runningHandlers() {
    static thread_local int running = 0;
    return running;
}
} // namespace nim_ffi_detail
#endif // NIM_FFI_RUNNING_HANDLERS_HPP_INCLUDED
