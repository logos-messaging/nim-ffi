int {{METHOD}}(void* ctx, const uint8_t* req_cbor, size_t req_cbor_len, uint64_t* req_id_out);
int {{STATIC}}(const uint8_t* req_cbor, size_t req_cbor_len, uint64_t* req_id_out);
int {{CTOR}}(const uint8_t* req_cbor, size_t req_cbor_len, void** ctx_out, uint64_t* req_id_out);
int {{DTOR}}(void* ctx);
// EMIT: a {.ffiReverseEvent.}, sent by the host into the library. This comment is not generated.
int {{LIB}}_emit_{{EMIT}}(void* ctx, const uint8_t* payload_cbor, size_t payload_len);
