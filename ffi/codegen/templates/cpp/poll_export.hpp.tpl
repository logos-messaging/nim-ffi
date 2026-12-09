int {{METHOD}}(void* ctx, const uint8_t* req_cbor, size_t req_cbor_len, uint64_t* req_id_out);
int {{STATIC}}(const uint8_t* req_cbor, size_t req_cbor_len, uint64_t* req_id_out);
int {{CTOR}}(const uint8_t* req_cbor, size_t req_cbor_len, void** ctx_out, uint64_t* req_id_out);
int {{DTOR}}(void* ctx);
