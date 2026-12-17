## C99 binding generator: emits the three CBOR headers. C lacks generics, so
## each distinct `seq[T]`/`Option[T]` is monomorphised per type.

import std/[strutils, tables, sets, options, sequtils]
import
  ./meta,
  ./string_helpers,
  ./c_cpp_common,
  ./types_ir,
  ./consts,
  ./build_paths,
  ../ret_codes

when defined(ffiPollMode):
  import ../ffi_msg

## Fixed 64-bit wire type for any Nim `ptr T`/`pointer` (mirrors CppPtrType).
const CPtrType* = "uint64_t"

## Nim `string`/`cstring` crosses as a plain NUL-terminated C string: borrowed
## on the request side, binding-owned on the response side.
const CStrType* = "const char*"

const
  HeaderPreludeTpl = staticRead("templates/c/header_prelude.h.tpl")
  CborHelpersTpl = staticRead("templates/c/cbor_helpers.h.tpl")
  CMakeListsTpl = staticRead("templates/c/CMakeLists.txt.tpl")
  FindRepoRootTpl = staticRead("templates/find_repo_root.cmake.part")
  ReverseDeclsTpl = staticRead("templates/c/reverse_decls.h.tpl")
  ReverseReplyDeclTpl = staticRead("templates/c/reverse_reply_decl.h.tpl")
  ReverseEmitDocTpl = staticRead("templates/c/reverse_emit_doc.h.tpl")
  ReverseReplyErrTpl = staticRead("templates/c/reverse_reply_err.h.tpl")
  ReverseSetImplTpl = staticRead("templates/c/reverse_set_impl.h.tpl")
  ReverseDecodeArgsTpl = staticRead("templates/c/reverse_decode_args.h.tpl")
  ReverseReplyTpl = staticRead("templates/c/reverse_reply.h.tpl")
  ReverseReplyVoidTpl = staticRead("templates/c/reverse_reply_void.h.tpl")
  ReverseEmitTpl = staticRead("templates/c/reverse_emit.h.tpl")

  # Shared header names; must match the include guards baked into the templates.
  PreludeHeaderName* = "nim_ffi_prelude.h"
  CborHeaderName* = "nim_ffi_cbor.h"

const scalarCInfoTable: array[ScalarKind, tuple[cType, suffix: string]] = [
  skBool: ("bool", "bool"),
  skI8: ("int8_t", "i8"),
  skI16: ("int16_t", "i16"),
  skI32: ("int32_t", "i32"),
  skI64: ("int64_t", "i64"),
  skU8: ("uint8_t", "u8"),
  skU16: ("uint16_t", "u16"),
  skU32: ("uint32_t", "u32"),
  skU64: ("uint64_t", "u64"),
  skF32: ("float", "f32"),
  skF64: ("double", "f64"),
]

func leafSuffix(cType: string): string =
  ## Leaf codec suffix for `cType`; "" for composites.
  for s in ScalarKind:
    if scalarCInfoTable[s].cType == cType:
      return scalarCInfoTable[s].suffix
  return
    case cType
    of CStrType: "str"
    of "NimFfiBytes": "bytes"
    else: ""

func byPtrConst(cType: string): string =
  ## Read-only by-pointer spelling of `cType`; the string leaf already carries
  ## its own `const`, so the pointer itself is what gains one.
  if cType == CStrType:
    return CStrType & " const*"
  return "const " & cType & "*"

func cToken(cType: string): string =
  ## PascalCase token for monomorphised names.
  let suffix = leafSuffix(cType)
  if suffix.len > 0:
    return capitalizeFirstLetter(suffix)
  return cType

type CTypeReg = object
  libName: string ## snake_case symbol prefix
  libType: string ## PascalCase container-name prefix
  typeTable: Table[string, FFITypeMeta]
  emitted: HashSet[string]
  owns: Table[string, bool] ## C type name → owns-heap-memory
  decls: seq[string]
  codecs: seq[string]
  shared: HashSet[string]
    ## builtin types every lib header defines; guarded once per translation unit.

func encFn(reg: CTypeReg, cType: string): string =
  let suffix = leafSuffix(cType)
  if suffix.len > 0:
    return "nimffi_enc_" & suffix
  return reg.libName & "_enc_" & cType

func decFn(reg: CTypeReg, cType: string): string =
  let suffix = leafSuffix(cType)
  if suffix.len > 0:
    return "nimffi_dec_" & suffix
  return reg.libName & "_dec_" & cType

func freeStmt(reg: CTypeReg, cType, lvalue: string): string =
  ## Statement reclaiming `lvalue`, or "" when `cType` owns no heap memory.
  ## The string leaf frees in place, nulling the pointer so freeing the owning
  ## struct twice stays a no-op as it is for every other leaf; the cast drops
  ## the `const` it was decoded with, and `do/while` keeps the pair a single
  ## statement for the brace-less seq free loop.
  return
    case cType
    of CStrType:
      "do { free((void*)" & lvalue & "); " & lvalue & " = NULL; } while (0);"
    of "NimFfiBytes":
      "nimffi_free_bytes(&" & lvalue & ");"
    else:
      if leafSuffix(cType).len > 0:
        ""
      elif reg.owns.getOrDefault(cType, false):
        reg.libName & "_free_" & cType & "(&" & lvalue & ");"
      else:
        ""

proc emitSeqType(reg: var CTypeReg, name, elemC: string) =
  let eEnc = encFn(reg, elemC)
  let eDec = decFn(reg, elemC)
  let eFree = freeStmt(reg, elemC, "v->data[i]")
  reg.decls.add(
    "typedef struct {\n    " & elemC & "* data;\n    size_t len;\n} " & name & ";"
  )
  var body: seq[string] = @[]
  body.add("static inline CborError " & reg.libName & "_enc_" & name & "(")
  body.add("        CborEncoder* e, const " & name & "* v) {")
  body.add("    CborEncoder arr;")
  body.add("    CborError err = cbor_encoder_create_array(e, &arr, v->len);")
  body.add("    if (err) return err;")
  body.add("    for (size_t i = 0; i < v->len; i++) {")
  body.add("        err = " & eEnc & "(&arr, &v->data[i]);")
  body.add("        if (err) return err;")
  body.add("    }")
  body.add("    return cbor_encoder_close_container(e, &arr);")
  body.add("}")
  body.add("static inline CborError " & reg.libName & "_dec_" & name & "(")
  body.add("        CborValue* it, " & name & "* out) {")
  body.add("    if (!cbor_value_is_array(it)) return CborErrorImproperValue;")
  body.add("    size_t len = 0;")
  body.add("    CborError err = cbor_value_get_array_length(it, &len);")
  body.add("    if (err) return err;")
  body.add(
    "    out->data = (" & elemC & "*)calloc(len ? len : 1, sizeof(" & elemC & "));"
  )
  body.add("    if (!out->data) return CborErrorOutOfMemory;")
  body.add("    out->len = len;")
  body.add("    CborValue inner;")
  body.add("    err = cbor_value_enter_container(it, &inner);")
  body.add("    if (err) return err;")
  body.add("    for (size_t i = 0; i < len; i++) {")
  body.add("        err = " & eDec & "(&inner, &out->data[i]);")
  body.add("        if (err) return err;")
  body.add("    }")
  body.add("    return cbor_value_leave_container(it, &inner);")
  body.add("}")
  body.add(
    "static inline void " & reg.libName & "_free_" & name & "(" & name & "* v) {"
  )
  body.add("    if (!v || !v->data) return;")
  if eFree.len > 0:
    body.add("    for (size_t i = 0; i < v->len; i++) " & eFree)
  body.add("    free(v->data);")
  body.add("    v->data = NULL;")
  body.add("    v->len = 0;")
  body.add("}")
  reg.codecs.add(body.join("\n"))
  reg.owns[name] = true

proc emitOptType(reg: var CTypeReg, name, elemC: string, elemOwns: bool) =
  let eEnc = encFn(reg, elemC)
  let eDec = decFn(reg, elemC)
  let eFree = freeStmt(reg, elemC, "v->value")
  reg.decls.add(
    "typedef struct {\n    bool has_value;\n    " & elemC & " value;\n} " & name & ";"
  )
  var body: seq[string] = @[]
  body.add("static inline CborError " & reg.libName & "_enc_" & name & "(")
  body.add("        CborEncoder* e, const " & name & "* v) {")
  body.add("    if (!v->has_value) return cbor_encode_null(e);")
  body.add("    return " & eEnc & "(e, &v->value);")
  body.add("}")
  body.add("static inline CborError " & reg.libName & "_dec_" & name & "(")
  body.add("        CborValue* it, " & name & "* out) {")
  body.add("    if (cbor_value_is_null(it)) {")
  body.add("        out->has_value = false;")
  body.add("        memset(&out->value, 0, sizeof(out->value));")
  body.add("        return cbor_value_advance(it);")
  body.add("    }")
  body.add("    out->has_value = true;")
  body.add("    return " & eDec & "(it, &out->value);")
  body.add("}")
  if elemOwns and eFree.len > 0:
    body.add(
      "static inline void " & reg.libName & "_free_" & name & "(" & name & "* v) {"
    )
    body.add("    if (!v || !v->has_value) return;")
    body.add("    " & eFree)
    body.add("    v->has_value = false;")
    body.add("}")
  reg.codecs.add(body.join("\n"))
  reg.owns[name] = elemOwns

proc ensureCType(reg: var CTypeReg, nimType: string): tuple[cType: string, owns: bool]

func enumConstName*(typeName, valueName: string): string =
  ## C/CDDL-safe constant name for an enum value, e.g. ("Color", "cRed") → COLOR_C_RED.
  return identToUpperSnake(typeName) & "_" & identToUpperSnake(valueName)

func addTypeDecl(reg: var CTypeReg, name, decl: string) =
  if name notin reg.shared:
    reg.decls.add(decl)
    return

  let guard = "NIM_FFI_BUILTIN_" & identToUpperSnake(name) & "_DEFINED"
  reg.decls.add("#ifndef " & guard & "\n#define " & guard & "\n" & decl & "\n#endif")

proc emitEnumType(reg: var CTypeReg, t: FFITypeMeta) =
  ## A `{.ffi.}` enum becomes a C enum whose codec maps to the CBOR text form
  ## (the value's Nim symbol name, or its associated string) that
  ## cbor_serialization writes.
  var members: seq[string] = @[]
  for v in t.enumValues:
    members.add("    " & enumConstName(t.name, v.name) & " = " & $v.ord & ",")
  members[^1].removeSuffix(',')
  reg.addTypeDecl(
    t.name, "typedef enum {\n" & members.join("\n") & "\n} " & t.name & ";"
  )

  var longest = 0
  for v in t.enumValues:
    longest = max(longest, v.wire.len)

  var body: seq[string] = @[]
  body.add("static inline CborError " & reg.libName & "_enc_" & t.name & "(")
  body.add("        CborEncoder* e, const " & t.name & "* v) {")
  body.add("    switch (*v) {")
  for v in t.enumValues:
    body.add(
      "    case " & enumConstName(t.name, v.name) &
        ": return cbor_encode_text_stringz(e, \"" & v.wire & "\");"
    )
  body.add("    }")
  body.add("    return CborErrorImproperValue;")
  body.add("}")

  body.add("static inline CborError " & reg.libName & "_dec_" & t.name & "(")
  body.add("        CborValue* it, " & t.name & "* out) {")
  body.add("    if (!cbor_value_is_text_string(it)) return CborErrorImproperValue;")
  body.add("    size_t len = 0;")
  body.add("    CborError err = cbor_value_get_string_length(it, &len);")
  body.add("    if (err) return err;")
  body.add("    char buf[" & $(longest + 1) & "];")
  body.add("    if (len >= sizeof(buf)) return CborErrorImproperValue;")
  body.add("    size_t copied = sizeof(buf);")
  body.add("    err = cbor_value_copy_text_string(it, buf, &copied, NULL);")
  body.add("    if (err) return err;")
  body.add("    buf[len] = '\\0';")
  for v in t.enumValues:
    body.add(
      "    if (strcmp(buf, \"" & v.wire & "\") == 0) { *out = " &
        enumConstName(t.name, v.name) & "; return cbor_value_advance(it); }"
    )
  body.add("    return CborErrorImproperValue;")
  body.add("}")

  reg.codecs.add(body.join("\n"))
  reg.owns[t.name] = false

proc emitStructType(reg: var CTypeReg, t: FFITypeMeta) =
  var fieldDecls: seq[string] = @[]
  var members: seq[tuple[name, cType: string, owns: bool]] = @[]
  for f in t.fields:
    let (cType, owns) = ensureCType(reg, f.typeName)
    fieldDecls.add("    " & cType & " " & f.name & ";")
    members.add((f.name, cType, owns))
  if members.len == 0:
    fieldDecls.add("    char _nimffi_empty; /* C forbids empty structs */")
  reg.addTypeDecl(
    t.name, "typedef struct {\n" & fieldDecls.join("\n") & "\n} " & t.name & ";"
  )

  var body: seq[string] = @[]
  body.add("static inline CborError " & reg.libName & "_enc_" & t.name & "(")
  body.add("        CborEncoder* e, const " & t.name & "* v) {")
  if members.len == 0:
    body.add("    (void)v;")
  body.add("    CborEncoder m;")
  body.add("    CborError err = cbor_encoder_create_map(e, &m, " & $members.len & ");")
  body.add("    if (err) return err;")
  for mem in members:
    body.add("    err = cbor_encode_text_stringz(&m, \"" & mem.name & "\");")
    body.add("    if (err) return err;")
    body.add("    err = " & encFn(reg, mem.cType) & "(&m, &v->" & mem.name & ");")
    body.add("    if (err) return err;")
  body.add("    return cbor_encoder_close_container(e, &m);")
  body.add("}")

  body.add("static inline CborError " & reg.libName & "_dec_" & t.name & "(")
  body.add("        CborValue* it, " & t.name & "* out) {")
  body.add("    if (!cbor_value_is_map(it)) return CborErrorImproperValue;")
  if members.len == 0:
    body.add("    (void)out;")
    body.add("    return cbor_value_advance(it);")
  else:
    body.add("    CborValue field;")
    body.add("    CborError err;")
    for mem in members:
      body.add("    err = cbor_value_map_find_value(it, \"" & mem.name & "\", &field);")
      body.add("    if (err) return err;")
      body.add("    if (!cbor_value_is_valid(&field)) return CborErrorImproperValue;")
      body.add(
        "    err = " & decFn(reg, mem.cType) & "(&field, &out->" & mem.name & ");"
      )
      body.add("    if (err) return err;")
    body.add("    return cbor_value_advance(it);")
  body.add("}")

  var owns = false
  for mem in members:
    if mem.owns:
      owns = true
  if owns:
    body.add(
      "static inline void " & reg.libName & "_free_" & t.name & "(" & t.name & "* v) {"
    )
    body.add("    if (!v) return;")
    for mem in members:
      let ff = freeStmt(reg, mem.cType, "v->" & mem.name)
      if mem.owns and ff.len > 0:
        body.add("    " & ff)
    body.add("}")
  reg.codecs.add(body.join("\n"))
  reg.owns[t.name] = owns

proc ensureCType(reg: var CTypeReg, t: FFIType): tuple[cType: string, owns: bool] =
  ## Lowers an `FFIType` to a C type, monomorphising each `seq[T]`/`Option[T]`
  ## on first sight. `owns` marks a type the caller must free.
  case t.kind
  of ftPtr:
    return (CPtrType, false)
  of ftScalar:
    return (scalarCInfoTable[t.scalar].cType, false)
  of ftStr:
    return (CStrType, true)
  of ftBytes:
    return ("NimFfiBytes", true)
  of ftSeq:
    let (elemC, _) = ensureCType(reg, t.elem)
    let name = reg.libType & "Seq_" & cToken(elemC)
    if name notin reg.emitted:
      reg.emitted.incl(name)
      emitSeqType(reg, name, elemC)
    return (name, true)
  of ftOpt:
    let (elemC, elemOwns) = ensureCType(reg, t.elem)
    let name = reg.libType & "Opt_" & cToken(elemC)
    if name notin reg.emitted:
      reg.emitted.incl(name)
      emitOptType(reg, name, elemC, elemOwns)
    return (name, reg.owns.getOrDefault(name, false))
  of ftStruct:
    let name = t.name
    if name notin reg.emitted:
      reg.emitted.incl(name)
      if name in reg.typeTable:
        let meta = reg.typeTable[name]
        if meta.isEnum():
          emitEnumType(reg, meta)
        else:
          emitStructType(reg, meta)
      else:
        reg.decls.add("/* unknown type referenced: " & name & " */")
    return (name, reg.owns.getOrDefault(name, false))

proc ensureCType(reg: var CTypeReg, nimType: string): tuple[cType: string, owns: bool] =
  return ensureCType(reg, parseFFIType(nimType))

proc reqTypeMeta(p: FFIProcMeta): FFITypeMeta =
  ## Synthesises the per-proc Req struct; pointer/handle params ride as uint64.
  var fields: seq[FFIFieldMeta] = @[]
  for ep in p.extraParams:
    let typeName = if ep.ridesAsPtr(): "pointer" else: ep.typeName
    fields.add(FFIFieldMeta(name: ep.name, typeName: typeName))
  return FFITypeMeta(name: reqStructName(p), fields: fields)

func paramByValue(reg: CTypeReg, nimType: string, ridesAsPtr: bool): bool =
  ## Scalars/pointers/string views and enums pass by value; aggregates by const pointer.
  if ridesAsPtr:
    return true
  let t = parseFFIType(nimType)
  if t.kind == ftStruct and reg.typeTable.getOrDefault(t.name).isEnum():
    return true
  return t.kind in {ftScalar, ftStr, ftPtr}

proc cReturnType(reg: var CTypeReg, p: FFIProcMeta): string =
  if p.returnRidesAsPtr():
    return CPtrType
  return ensureCType(reg, p.returnTypeName).cType

proc buildReqParams(
    reg: var CTypeReg, eps: seq[FFIParamMeta]
): tuple[params, assigns: seq[string]] =
  var params: seq[string] = @[]
  var assigns: seq[string] = @[]
  for ep in eps:
    let rides = ep.ridesAsPtr()
    let cType =
      if rides:
        CPtrType
      else:
        ensureCType(reg, ep.typeName).cType
    if paramByValue(reg, ep.typeName, rides):
      params.add(cType & " " & ep.name)
      assigns.add("    ffi_req." & ep.name & " = " & ep.name & ";")
    else:
      params.add("const " & cType & "* " & ep.name)
      assigns.add("    ffi_req." & ep.name & " = *" & ep.name & ";")
  return (params, assigns)

proc evNames(
    libType, libName: string, ev: FFIEventMeta
): tuple[fnType, boxType, tramp, regName: string] =
  let pascal = capitalizeFirstLetter(ev.nimProcName)
  let snake = camelToSnakeCase(ev.nimProcName)
  return (
    libType & pascal & "Fn",
    libType & pascal & "Box",
    libName & "_" & snake & "_trampoline",
    libName & "_ctx_add_" & snake & "_listener",
  )

proc emitEventMachinery(
    lines: var seq[string],
    reg: var CTypeReg,
    libType, libName: string,
    events: seq[FFIEventMeta],
) =
  if events.len == 0:
    return
  lines.add("/* Event listener machinery */")
  for ev in events:
    let n = evNames(libType, libName, ev)
    let payC = ensureCType(reg, ev.payloadTypeName).cType
    let payFree = freeStmt(reg, payC, "payload")
    lines.add(
      "typedef void (*" & n.fnType & ")(" & byPtrConst(payC) & " evt, void* user_data);"
    )
    lines.add(
      "typedef struct { " & n.fnType & " fn; void* user_data; } " & n.boxType & ";"
    )
    lines.add(
      "static void " & n.tramp & "(int ret, const char* msg, size_t len, void* ud) {"
    )
    lines.add("    if (!ud || ret != 0 || !msg || len == 0) return;")
    lines.add("    " & n.boxType & "* box = (" & n.boxType & "*)ud;")
    lines.add("    if (!box->fn) return;")
    lines.add("    CborParser parser;")
    lines.add("    CborValue it;")
    lines.add(
      "    if (cbor_parser_init((const uint8_t*)msg, len, 0, &parser, &it) != CborNoError) return;"
    )
    lines.add("    if (!cbor_value_is_map(&it)) return;")
    lines.add("    CborValue payloadField;")
    lines.add(
      "    if (cbor_value_map_find_value(&it, \"payload\", &payloadField) != CborNoError) return;"
    )
    lines.add("    " & payC & " payload;")
    lines.add("    memset(&payload, 0, sizeof(payload));")
    lines.add(
      "    if (" & decFn(reg, payC) & "(&payloadField, &payload) != CborNoError) return;"
    )
    lines.add("    box->fn(&payload, box->user_data);")
    if payFree.len > 0:
      lines.add("    " & payFree)
    lines.add("}")
    lines.add("")

proc emitContextStruct(
    lines: var seq[string], ctxType: string, events: seq[FFIEventMeta]
) =
  lines.add("/* ============================================================ */")
  lines.add("/* High-level context wrapper                                   */")
  lines.add("/* ============================================================ */")
  if events.len > 0:
    lines.add("typedef struct {")
    lines.add("    uint64_t id;")
    lines.add("    void* box;")
    lines.add("} " & ctxType & "Listener;")
    lines.add("")
  lines.add("typedef struct {")
  lines.add("    void* ptr;")
  if events.len > 0:
    lines.add("    " & ctxType & "Listener* listeners;")
    lines.add("    size_t listeners_len;")
    lines.add("    size_t listeners_cap;")
  lines.add("} " & ctxType & ";")
  lines.add("")

proc emitCallBox(lines: var seq[string], fnType, boxType: string) =
  lines.add("typedef struct { " & fnType & " fn; void* user_data; } " & boxType & ";")

proc emitReplyTrampolineHead(lines: var seq[string], tramp, boxType, fallback: string) =
  ## Opens a reply trampoline: recover the box, fail if no callback, deliver a
  ## non-zero `ret` as an error (msg/len isn't NUL-terminated, so copy it).
  lines.add(
    "static void " & tramp & "(int ret, const char* msg, size_t len, void* ud) {"
  )
  lines.add("    " & boxType & "* box = (" & boxType & "*)ud;")
  lines.add(
    "    /* Non-terminal progress ping: keep the box for the terminal reply. */"
  )
  lines.add("    if (ret == NIMFFI_RET_STALE_WARN) return;")
  lines.add("    if (!box->fn) {")
  lines.add("        free(box);")
  lines.add("        return;")
  lines.add("    }")
  lines.add("    if (ret != 0) {")
  lines.add("        char* em = nimffi_dup_cstr_n(msg ? msg : \"\", msg ? len : 0);")
  lines.add(
    "        box->fn(ret, NULL, em ? em : \"" & fallback & "\", box->user_data);"
  )
  lines.add("        free(em);")
  lines.add("        free(box);")
  lines.add("        return;")
  lines.add("    }")

proc emitConstructors(
    lines: var seq[string],
    reg: var CTypeReg,
    ctxType, libType, libName: string,
    ctors: seq[FFIProcMeta],
) =
  if ctors.len == 0:
    return
  let fnType = libType & "CreateFn"
  let boxType = libType & "CreateBox"
  let tramp = libName & "_create_trampoline"
  lines.add(
    "typedef void (*" & fnType & ")(int err_code, " & ctxType &
      "* ctx, const char* err_msg, void* user_data);"
  )
  emitCallBox(lines, fnType, boxType)
  emitReplyTrampolineHead(lines, tramp, boxType, "FFI create failed")
  lines.add("    char* err = NULL;")
  lines.add("    " & CStrType & " addr;")
  lines.add("    memset(&addr, 0, sizeof(addr));")
  lines.add(
    "    if (nimffi_decode_from_buf(" & libName &
      "_decv_Str, (const uint8_t*)msg, len, &addr, &err) != 0) {"
  )
  lines.add("        box->fn(-1, NULL, err ? err : \"decode failed\", box->user_data);")
  lines.add("        free(err);")
  lines.add("        free(box);")
  lines.add("        return;")
  lines.add("    }")
  lines.add("    char* endp = NULL;")
  lines.add("    unsigned long long a = addr ? strtoull(addr, &endp, 10) : 0;")
  lines.add("    bool ok = addr && addr[0] != '\\0' && endp && *endp == '\\0';")
  lines.add("    free((void*)addr);")
  lines.add("    if (!ok) {")
  lines.add(
    "        box->fn(-1, NULL, \"FFI create returned non-numeric address\", box->user_data);"
  )
  lines.add("        free(box);")
  lines.add("        return;")
  lines.add("    }")
  lines.add(
    "    " & ctxType & "* ctx = (" & ctxType & "*)calloc(1, sizeof(" & ctxType & "));"
  )
  lines.add("    if (!ctx) {")
  lines.add("        box->fn(-1, NULL, \"out of memory\", box->user_data);")
  lines.add("        free(box);")
  lines.add("        return;")
  lines.add("    }")
  lines.add("    ctx->ptr = (void*)(uintptr_t)a;")
  lines.add("    box->fn(NIMFFI_RET_OK, ctx, NULL, box->user_data);")
  lines.add("    free(box);")
  lines.add("}")
  lines.add("")
  for ctor in ctors:
    let reqName = reqStructName(ctor)
    let (params, assigns) = buildReqParams(reg, ctor.extraParams)
    let head = "static inline int " & libName & "_ctx_create("
    let sig =
      if params.len > 0:
        head & params.join(", ") & ", " & fnType & " on_created, void* user_data) {"
      else:
        head & fnType & " on_created, void* user_data) {"
    lines.add(renderBlockDocComment(ctor.doc))
    lines.add(sig)
    lines.add("    " & reqName & " ffi_req;")
    lines.add("    memset(&ffi_req, 0, sizeof(ffi_req));")
    for a in assigns:
      lines.add(a)
    lines.add("    uint8_t* req_buf = NULL;")
    lines.add("    size_t req_len = 0;")
    lines.add("    char* err = NULL;")
    lines.add(
      "    if (nimffi_encode_to_buf(" & libName & "_encv_" & cToken(reqName) &
        ", &ffi_req, &req_buf, &req_len, &err) != 0) {"
    )
    lines.add(
      "        if (on_created) on_created(-1, NULL, err ? err : \"encode failed\", user_data);"
    )
    lines.add("        free(err);")
    lines.add("        return -1;")
    lines.add("    }")
    lines.add(
      "    " & boxType & "* box = (" & boxType & "*)malloc(sizeof(" & boxType & "));"
    )
    lines.add("    if (!box) {")
    lines.add("        free(req_buf);")
    lines.add(
      "        if (on_created) on_created(-1, NULL, \"out of memory\", user_data);"
    )
    lines.add("        return -1;")
    lines.add("    }")
    lines.add("    box->fn = on_created;")
    lines.add("    box->user_data = user_data;")
    lines.add(
      "    void* tok = " & ctor.procName & "(req_buf, req_len, " & tramp & ", box);"
    )
    lines.add("    free(req_buf);")
    lines.add("    return tok ? 0 : -1;")
    lines.add("}")
    lines.add("")

proc emitDestructor(
    lines: var seq[string],
    ctxType, libName: string,
    dtor: Option[FFIProcMeta],
    events: seq[FFIEventMeta],
) =
  if dtor.isSome():
    lines.add(renderBlockDocComment(dtor.get().doc))
  lines.add("static inline int " & libName & "_ctx_destroy(" & ctxType & "* ctx) {")
  lines.add("    if (!ctx) return NIMFFI_RET_OK;")
  lines.add("    int rc = NIMFFI_RET_OK;")
  if dtor.isSome():
    lines.add(
      "    if (ctx->ptr) { rc = " & dtor.get().procName &
        "(ctx->ptr); ctx->ptr = NULL; }"
    )
  if events.len > 0:
    # A failed teardown leaves the worker threads live (ffi_context.nim:
    # stopAndJoinThreads), and they still hold each box as callback user_data.
    # Leaking a box beats handing a running event thread a dangling pointer.
    lines.add("    if (rc == NIMFFI_RET_OK) {")
    lines.add(
      "        for (size_t i = 0; i < ctx->listeners_len; i++) free(ctx->listeners[i].box);"
    )
    lines.add("    }")
    lines.add("    free(ctx->listeners);")
  lines.add("    free(ctx);")
  lines.add("    return rc;")
  lines.add("}")
  lines.add("")

proc emitListenerApi(
    lines: var seq[string], ctxType, libType, libName: string, events: seq[FFIEventMeta]
) =
  if events.len == 0:
    return
  for ev in events:
    let n = evNames(libType, libName, ev)
    lines.add(renderBlockDocComment(ev.doc))
    lines.add(
      "static inline uint64_t " & n.regName & "(" & ctxType & "* ctx, " & n.fnType &
        " fn, void* user_data) {"
    )
    lines.add(
      "    " & n.boxType & "* box = (" & n.boxType & "*)malloc(sizeof(" & n.boxType &
        "));"
    )
    lines.add("    if (!box) return 0;")
    lines.add("    box->fn = fn;")
    lines.add("    box->user_data = user_data;")
    lines.add(
      "    uint64_t id = " & libName & "_add_event_listener(ctx->ptr, \"" & ev.wireName &
        "\", " & n.tramp & ", box);"
    )
    lines.add("    if (id == 0) { free(box); return 0; }")
    lines.add("    if (ctx->listeners_len == ctx->listeners_cap) {")
    lines.add("        size_t ncap = ctx->listeners_cap ? ctx->listeners_cap * 2 : 4;")
    lines.add(
      "        " & ctxType & "Listener* grown = (" & ctxType &
        "Listener*)realloc(ctx->listeners, ncap * sizeof(" & ctxType & "Listener));"
    )
    lines.add(
      "        if (!grown) { " & libName &
        "_remove_event_listener(ctx->ptr, id); free(box); return 0; }"
    )
    lines.add("        ctx->listeners = grown;")
    lines.add("        ctx->listeners_cap = ncap;")
    lines.add("    }")
    lines.add("    ctx->listeners[ctx->listeners_len].id = id;")
    lines.add("    ctx->listeners[ctx->listeners_len].box = box;")
    lines.add("    ctx->listeners_len++;")
    lines.add("    return id;")
    lines.add("}")
    lines.add("")
  lines.add(renderBlockDocComment(CtxRemoveListenerDoc))
  lines.add(
    "static inline bool " & libName & "_ctx_remove_event_listener(" & ctxType &
      "* ctx, uint64_t id) {"
  )
  lines.add("    if (id == 0) return false;")
  lines.add("    int rc = " & libName & "_remove_event_listener(ctx->ptr, id);")
  lines.add("    for (size_t i = 0; i < ctx->listeners_len; i++) {")
  lines.add("        if (ctx->listeners[i].id == id) {")
  lines.add("            free(ctx->listeners[i].box);")
  lines.add("            ctx->listeners[i] = ctx->listeners[ctx->listeners_len - 1];")
  lines.add("            ctx->listeners_len--;")
  lines.add("            break;")
  lines.add("        }")
  lines.add("    }")
  lines.add("    return rc == 0;")
  lines.add("}")
  lines.add("")

proc emitReverseMachinery(
    lines: var seq[string],
    reg: var CTypeReg,
    ctxType, libName: string,
    reverse: seq[FFIReverseMeta],
    reverseEvents: seq[FFIReverseEventMeta],
) =
  if reverse.len == 0 and reverseEvents.len == 0:
    return
  lines.add("/* Reverse FFI helpers (typed sugar over the raw exports above) */")
  if reverse.len > 0:
    lines.add(ReverseReplyErrTpl.fillTpl(("{{LIB}}", libName), ("{{CTX}}", ctxType)))
    lines.add("")
  for r in reverse:
    lines.add(renderBlockDocComment(r.doc))
    lines.add(
      ReverseSetImplTpl.fillTpl(
        ("{{LIB}}", libName), ("{{WIRE}}", r.wireName), ("{{CTX}}", ctxType)
      )
    )
    if r.argsTypeName.len > 0:
      let (argsC, _) = ensureCType(reg, r.argsTypeName)
      # Same ownership rules as every other decoded value (see `freeStmt`).
      let freeNote =
        if argsC == CStrType:
          "; free `*out` with free()"
        elif argsC == "NimFfiBytes":
          "; free `out` with nimffi_free_bytes()"
        elif reg.owns.getOrDefault(argsC, false):
          "; free `out` with " & libName & "_free_" & argsC & "()"
        else:
          ""
      lines.add(
        ReverseDecodeArgsTpl.fillTpl(
          ("{{WIRE}}", r.wireName),
          ("{{FREE_NOTE}}", freeNote),
          ("{{LIB}}", libName),
          ("{{ARGS}}", argsC),
          ("{{TOKEN}}", cToken(argsC)),
        )
      )
    if r.replyTypeName.len > 0:
      let (replyC, _) = ensureCType(reg, r.replyTypeName)
      lines.add(
        ReverseReplyTpl.fillTpl(
          ("{{LIB}}", libName),
          ("{{WIRE}}", r.wireName),
          ("{{CTX}}", ctxType),
          ("{{REPLY}}", replyC),
          ("{{TOKEN}}", cToken(replyC)),
        )
      )
    else:
      lines.add(
        ReverseReplyVoidTpl.fillTpl(
          ("{{LIB}}", libName), ("{{WIRE}}", r.wireName), ("{{CTX}}", ctxType)
        )
      )
    lines.add("")
  for rev in reverseEvents:
    let (reqC, _) = ensureCType(reg, rev.reqTypeName)
    lines.add(renderBlockDocComment(rev.doc))
    lines.add(
      ReverseEmitTpl.fillTpl(
        ("{{LIB}}", libName),
        ("{{WIRE}}", rev.wireName),
        ("{{CTX}}", ctxType),
        ("{{REQ}}", reqC),
        ("{{TOKEN}}", cToken(reqC)),
      )
    )
    lines.add("")

proc emitProcWrapper(
    lines: var seq[string],
    reg: var CTypeReg,
    ctxType, libType, libName: string,
    m: FFIProcMeta,
) =
  ## Reply trampoline + wrapper: `<lib>_ctx_<name>`, or `<lib>_static_<name>` for a
  ## static; `<lib>_<name>` itself is the raw symbol the dylib exports.
  let isStatic = m.isStatic()
  let stripped = stripLibPrefix(m.procName, libName)
  let reqName = reqStructName(m)
  let retC = cReturnType(reg, m)
  let retFree = freeStmt(reg, retC, "out")
  let (params, assigns) = buildReqParams(reg, m.extraParams)
  let methodPascal = snakeToPascalCase(stripped)
  let fnType = libType & methodPascal & "ReplyFn"
  let boxType = libType & methodPascal & "CallBox"
  let tramp = libName & "_" & stripped & "_reply_trampoline"

  lines.add(
    "typedef void (*" & fnType & ")(int err_code, " & byPtrConst(retC) &
      " reply, const char* err_msg, void* user_data);"
  )
  emitCallBox(lines, fnType, boxType)
  emitReplyTrampolineHead(lines, tramp, boxType, "FFI call failed")
  lines.add("    char* err = NULL;")
  lines.add("    " & retC & " out;")
  lines.add("    memset(&out, 0, sizeof(out));")
  lines.add(
    "    int dec = nimffi_decode_from_buf(" & libName & "_decv_" & cToken(retC) &
      ", (const uint8_t*)msg, len, &out, &err);"
  )
  lines.add("    if (dec != 0) {")
  lines.add("        box->fn(-1, NULL, err ? err : \"decode failed\", box->user_data);")
  lines.add("        free(err);")
  # Reclaim fields a partial decode allocated (out is zeroed).
  if retFree.len > 0:
    lines.add("        " & retFree)
  lines.add("        free(box);")
  lines.add("        return;")
  lines.add("    }")
  lines.add("    box->fn(NIMFFI_RET_OK, &out, NULL, box->user_data);")
  if retFree.len > 0:
    lines.add("    " & retFree)
  lines.add("    free(box);")
  lines.add("}")

  let head =
    if isStatic:
      "static inline int " & libName & "_static_" & stripped & "("
    else:
      "static inline int " & libName & "_ctx_" & stripped & "(const " & ctxType &
        "* ctx, "
  let sig =
    if params.len > 0:
      head & params.join(", ") & ", " & fnType & " on_reply, void* user_data) {"
    else:
      head & fnType & " on_reply, void* user_data) {"
  lines.add(renderBlockDocComment(m.doc))
  lines.add(sig)
  lines.add("    " & reqName & " ffi_req;")
  lines.add("    memset(&ffi_req, 0, sizeof(ffi_req));")
  for a in assigns:
    lines.add(a)
  lines.add("    uint8_t* req_buf = NULL;")
  lines.add("    size_t req_len = 0;")
  lines.add("    char* err = NULL;")
  lines.add(
    "    if (nimffi_encode_to_buf(" & libName & "_encv_" & cToken(reqName) &
      ", &ffi_req, &req_buf, &req_len, &err) != 0) {"
  )
  lines.add(
    "        if (on_reply) on_reply(-1, NULL, err ? err : \"encode failed\", user_data);"
  )
  lines.add("        free(err);")
  lines.add("        return -1;")
  lines.add("    }")
  lines.add(
    "    " & boxType & "* box = (" & boxType & "*)malloc(sizeof(" & boxType & "));"
  )
  lines.add("    if (!box) {")
  lines.add("        free(req_buf);")
  lines.add("        if (on_reply) on_reply(-1, NULL, \"out of memory\", user_data);")
  lines.add("        return -1;")
  lines.add("    }")
  lines.add("    box->fn = on_reply;")
  lines.add("    box->user_data = user_data;")
  let ctxArg = if isStatic: "" else: "ctx->ptr, "
  lines.add(
    "    int ret = " & m.procName & "(" & ctxArg & tramp & ", box, req_buf, req_len);"
  )
  lines.add("    free(req_buf);")
  lines.add("    if (ret == NIMFFI_RET_MISSING_CALLBACK) {")
  lines.add(
    "        if (on_reply) on_reply(-1, NULL, \"RET_MISSING_CALLBACK (internal error)\", user_data);"
  )
  lines.add("        free(box);")
  lines.add("        return -1;")
  lines.add("    }")
  lines.add("    return ret;")
  lines.add("}")
  lines.add("")

proc newCTypeReg(
    libName, libType: string, types: seq[FFITypeMeta], procs: seq[FFIProcMeta]
): CTypeReg =
  var reg = CTypeReg(libName: libName, libType: libType)
  for t in types:
    reg.typeTable[t.name] = t
  for p in procs:
    if p.kind != FFIKind.DTOR:
      let rt = reqTypeMeta(p)
      reg.typeTable[rt.name] = rt
  return reg

proc monomorphiseAll(
    reg: var CTypeReg,
    types: seq[FFITypeMeta],
    procs, replyProcs: seq[FFIProcMeta],
    events: seq[FFIEventMeta],
): tuple[reqTypes, respTypes: seq[string]] =
  ## Runs every type, Req, return type and event payload through ensureCType,
  ## returning the Req and response C type names the buffer adapters need.
  for t in types:
    discard ensureCType(reg, t.name)
  var reqTypes: seq[string] = @[]
  for p in procs:
    if p.kind != FFIKind.DTOR:
      let n = reqStructName(p)
      discard ensureCType(reg, n)
      reqTypes.add(n)
  var respTypes: seq[string] = @[]
  for p in replyProcs:
    respTypes.add(cReturnType(reg, p))
  for ev in events:
    discard ensureCType(reg, ev.payloadTypeName)
  return (reqTypes, respTypes)

func constDeclLines(consts: seq[FFIConstMeta]): seq[string] =
  ## `{.ffiConst.}` values as typed `static const` definitions.
  if consts.len == 0:
    return @[]
  var lines = @[
    "/* ============================================================ */",
    "/* Generated constants                                          */",
    "/* ============================================================ */", "",
  ]
  for c in consts:
    let t = parseFFIType(c.typeName)
    let name = identToUpperSnake(c.name)
    let value = cConstValue(t, c.value)
    case t.kind
    of ftStr:
      lines.add("static const char* const " & name & " = " & value & ";")
    of ftScalar:
      lines.add(
        "static const " & scalarCInfoTable[t.scalar].cType & " " & name & " = " & value &
          ";"
      )
    else:
      discard
  lines.add("")
  return lines

func generateCPreludeHeader*(): string =
  ## The library-agnostic `nim_ffi_prelude.h`, emitted verbatim.
  return HeaderPreludeTpl & "\n"

func generateCCborHeader*(): string =
  ## The library-agnostic `nim_ffi_cbor.h`.
  return CborHelpersTpl.replace("{{RET_CODES}}", cRetCodeDefines()) & "\n"

proc generateCLibHeader*(
    procs: seq[FFIProcMeta],
    declaredTypes: seq[FFITypeMeta],
    libName: string,
    declaredEvents: seq[FFIEventMeta] = @[],
    consts: seq[FFIConstMeta] = @[],
    reverse: seq[FFIReverseMeta] = @[],
    reverseEvents: seq[FFIReverseEventMeta] = @[],
): string =
  ## The `<lib>.h` header: structs, codecs and the C ABI, plus the typed async
  ## wrappers of the callback model.
  let events = withBuiltinEvents(libName, declaredEvents)
  let types = withBuiltinTypes(declaredTypes)
  let classified = classifyProcs(procs)
  let ctors = classified.ctors
  let libType = libTypeName(ctors, libName)
  let ctxType = libType & "Ctx"

  var reg = newCTypeReg(libName, libType, types, procs)
  let declaredNames = declaredTypes.mapIt(it.name)
  for t in builtinTypes():
    if t.name notin declaredNames:
      reg.shared.incl(t.name)
  let (reqTypes, respTypes) =
    monomorphiseAll(reg, types, procs, classified.replyProcs(), events)

  # The host decodes reverse args and encodes replies, so these need the opposite adapters.
  var revDecTypes: seq[string] = @[]
  var revEncTypes: seq[string] = @[]
  for r in reverse:
    if r.argsTypeName.len > 0:
      revDecTypes.add(ensureCType(reg, r.argsTypeName).cType)
    if r.replyTypeName.len > 0:
      revEncTypes.add(ensureCType(reg, r.replyTypeName).cType)
  for rev in reverseEvents:
    revEncTypes.add(ensureCType(reg, rev.reqTypeName).cType)

  let guard = "NIM_FFI_LIB_" & libName.toUpperAscii() & "_H_INCLUDED"
  var lines: seq[string] = @[]
  lines.add("#ifndef " & guard)
  lines.add("#define " & guard)
  lines.add("#include \"" & CborHeaderName & "\"")
  lines.add("")

  lines.add(constDeclLines(consts))

  lines.add("/* ============================================================ */")
  lines.add("/* Generated types (user-declared + per-proc request envelopes) */")
  lines.add("/* ============================================================ */")
  lines.add("")
  for decl in reg.decls:
    lines.add(decl)
  lines.add("")
  for codec in reg.codecs:
    lines.add(codec)
  lines.add("")

  when defined(ffiPollMode):
    # Poll mode: every export answers with a message read from `<lib>_poll`, so
    # the header declares that message instead of the callback wrappers; a host
    # brings its own loop (see `ffi/poll_host/`).
    lines.add("/* ============================================================ */")
    lines.add("/* The poll mode: every export submits a CBOR request (a map    */")
    lines.add("/* keyed by the proc's parameter names) and, when it returns     */")
    lines.add("/* NIMFFI_RET_OK, promises exactly one REPLY message carrying    */")
    lines.add("/* *req_id_out. Replies, events and the library's own questions  */")
    lines.add(
      "/* (REVERSE_CALL) come out of " & libName & "_poll(); " & libName &
        "_poll_fd() */"
    )
    lines.add("/* is readable while a message waits. Any host thread may poll   */")
    lines.add(
      "/* and any may answer with " & libName & "_reverse_reply().            */"
    )
    lines.add("/* ============================================================ */")
    lines.add(cMsgDecl())
    lines.add("")
  lines.add("/* ============================================================ */")
  lines.add("/* C ABI declarations (symbols exported by the Nim dylib)       */")
  lines.add("/* ============================================================ */")
  lines.add("#ifdef __cplusplus")
  lines.add("extern \"C\" {")
  lines.add("#endif")
  lines.add("")
  when defined(ffiPollMode):
    for p in procs:
      lines.add(renderBlockDocComment(p.doc))
      case p.kind
      of FFIKind.FFI:
        lines.add(
          "int " & p.procName &
            "(void* ctx, const uint8_t* req_cbor, size_t req_cbor_len, " &
            "uint64_t* req_id_out);"
        )
      of FFIKind.STATIC:
        lines.add(
          "int " & p.procName & "(const uint8_t* req_cbor, size_t req_cbor_len, " &
            "uint64_t* req_id_out);"
        )
      of FFIKind.CTOR:
        lines.add(
          "int " & p.procName & "(const uint8_t* req_cbor, size_t req_cbor_len, " &
            "void** ctx_out, uint64_t* req_id_out);"
        )
      of FFIKind.DTOR:
        lines.add("int " & p.procName & "(void* ctx);")
    lines.add(
      "int " & libName & "_poll(void* ctx, int32_t timeout_ms, const PollResult** msg);"
    )
    lines.add("int64_t " & libName & "_poll_fd(void* ctx);")
    lines.add(
      "int " & libName & "_reverse_reply(void* ctx, uint64_t call_id, int ret, " &
        "const uint8_t* payload, size_t len);"
    )
    lines.add("const char* " & libName & "_last_error(void);")
    lines.add("void* " & libName & "_static_ctx(void);")
    lines.add(renderBlockDocComment(ShutdownDoc))
    lines.add("int " & libName & "_shutdown(void);")
    lines.add("")
    lines.add("#ifdef __cplusplus")
    lines.add("} /* extern \"C\" */")
    lines.add("#endif")
    lines.add("")
    lines.add("#endif /* " & guard & " */")
    return lines.join("\n") & "\n"
  else:
    for p in procs:
      lines.add(renderBlockDocComment(p.doc))
      case p.kind
      of FFIKind.FFI:
        lines.add(
          "int " & p.procName & "(void* ctx, FFICallback callback, void* user_data, " &
            "const uint8_t* req_cbor, size_t req_cbor_len);"
        )
      of FFIKind.STATIC:
        lines.add(
          "int " & p.procName & "(FFICallback callback, void* user_data, " &
            "const uint8_t* req_cbor, size_t req_cbor_len);"
        )
      of FFIKind.CTOR:
        lines.add(
          "void* " & p.procName & "(const uint8_t* req_cbor, size_t req_cbor_len, " &
            "FFICallback callback, void* user_data);"
        )
      of FFIKind.DTOR:
        lines.add("int " & p.procName & "(void* ctx);")
    lines.add(
      "uint64_t " & libName & "_add_event_listener(void* ctx, const char* event_name, " &
        "FFICallback callback, void* user_data);"
    )
    lines.add(renderBlockDocComment(RemoveListenerDoc))
    lines.add(
      "int " & libName & "_remove_event_listener(void* ctx, uint64_t listener_id);"
    )
    if reverse.len > 0 or reverseEvents.len > 0:
      lines.add("")
      lines.add("/* Reverse FFI: host-implemented interfaces + host-emitted events */")
    if reverse.len > 0:
      lines.add(ReverseDeclsTpl.strip(leading = false))
      for r in reverse:
        lines.add(renderBlockDocComment(r.doc))
        lines.add(
          "int " & libName & "_set_" & r.wireName &
            "_impl(void* ctx, FFIReverseImpl impl, void* user_data, " &
            "FFIReverseRelease release);"
        )
      lines.add(ReverseReplyDeclTpl.fillTpl(("{{LIB}}", libName)))
    if reverseEvents.len > 0:
      lines.add(ReverseEmitDocTpl.fillTpl())
    for rev in reverseEvents:
      lines.add(renderBlockDocComment(rev.doc))
      lines.add(
        "int " & libName & "_emit_" & rev.wireName &
          "(void* ctx, const uint8_t* payload_cbor, size_t payload_len);"
      )
    lines.add(renderBlockDocComment(ShutdownDoc))
    lines.add("int " & libName & "_shutdown(void);")
    lines.add("")
    lines.add("#ifdef __cplusplus")
    lines.add("} /* extern \"C\" */")
    lines.add("#endif")
    lines.add("")

    # Per-Req encode / per-response decode void* adapters for the buffer drivers.
    var adaptersDone = initHashSet[string]()
    lines.add("/* CBOR buffer adapters (typed codec → void* driver signature) */")
    for n in reqTypes:
      let tok = cToken(n)
      if ("enc" & tok) notin adaptersDone:
        adaptersDone.incl("enc" & tok)
        lines.add(
          "static inline CborError " & libName & "_encv_" & tok &
            "(CborEncoder* e, const void* v) { return " & reg.libName & "_enc_" & n &
            "(e, (const " & n & "*)v); }"
        )
    for n in revEncTypes:
      let tok = cToken(n)
      if ("enc" & tok) notin adaptersDone:
        adaptersDone.incl("enc" & tok)
        lines.add(
          "static inline CborError " & libName & "_encv_" & tok &
            "(CborEncoder* e, const void* v) { return " & encFn(reg, n) & "(e, (const " &
            n & "*)v); }"
        )
    var respSet = respTypes
    respSet.add(CStrType) # ctor address payload
    respSet.add(revDecTypes)
    for n in respSet:
      let tok = cToken(n)
      if ("dec" & tok) notin adaptersDone:
        adaptersDone.incl("dec" & tok)
        lines.add(
          "static inline CborError " & libName & "_decv_" & tok &
            "(CborValue* it, void* v) { return " & decFn(reg, n) & "(it, (" & n &
            "*)v); }"
        )
    lines.add("")

    emitEventMachinery(lines, reg, libType, libName, events)
    emitContextStruct(lines, ctxType, events)
    emitConstructors(lines, reg, ctxType, libType, libName, ctors)
    emitDestructor(lines, ctxType, libName, classified.dtor, events)
    emitListenerApi(lines, ctxType, libType, libName, events)
    emitReverseMachinery(lines, reg, ctxType, libName, reverse, reverseEvents)
    for m in classified.replyProcs():
      emitProcWrapper(lines, reg, ctxType, libType, libName, m)

    lines.add("#endif /* " & guard & " */")
    return lines.join("\n") & "\n"

proc generateCCMakeLists*(libName, nimSrcRelPath: string): string =
  let src = nimSrcRelPath.replace("\\", "/")
  return CMakeListsTpl.multiReplace(
    ("{{LIB}}", libName),
    ("{{SRC}}", src),
    ("{{FIND_REPO_ROOT}}", FindRepoRootTpl.strip(leading = false)),
  )

proc generateCBindings*(
    procs: seq[FFIProcMeta],
    types: seq[FFITypeMeta],
    libName: string,
    outputDir: string,
    nimSrcRelPath: string,
    events: seq[FFIEventMeta] = @[],
    consts: seq[FFIConstMeta] = @[],
    reverse: seq[FFIReverseMeta] = @[],
    reverseEvents: seq[FFIReverseEventMeta] = @[],
) =
  ## Emits the C binding for `libName`.
  ensureOutputDir(outputDir)
  writeOutputFile(buildPath(outputDir, PreludeHeaderName), generateCPreludeHeader())
  writeOutputFile(buildPath(outputDir, CborHeaderName), generateCCborHeader())
  writeOutputFile(
    buildPath(outputDir, libName & ".h"),
    generateCLibHeader(procs, types, libName, events, consts, reverse, reverseEvents),
  )
  writeOutputFile(
    buildPath(outputDir, "CMakeLists.txt"), generateCCMakeLists(libName, nimSrcRelPath)
  )
