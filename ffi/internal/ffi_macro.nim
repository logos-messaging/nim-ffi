import std/[macros, options, tables, strutils]
from std/compilesettings import querySetting, SingleValueSetting
import chronos
import ../ffi_types
import ../ffi_thread_request
import ../codegen/[meta, string_helpers, build_paths]
import ./ffi_route
import ./ffi_export
import ./ffi_codegen_common
when defined(ffiPollMode):
  import ./poll_ffi_reverse_macro
when defined(ffiGenBindings):
  import ../codegen/rust
  import ../codegen/cpp
  import ../codegen/c
  import ../codegen/cddl

proc requireLibraryDeclared(where: string) {.compileTime.} =
  ## Enforce that `declareLibrary(...)` ran before this annotation.
  if not libraryDeclared():
    error(
      where & ": declareLibrary(name, LibType) must be called before any FFI annotation"
    )

const AbiGoneHint = ". The `abi = ...` wire selector is gone; CBOR is the only wire."

proc resolveWireName(
    leading: seq[NimNode], userProcName: NimNode, where: string
): tuple[wireName: string, consumed: int] {.compileTime.} =
  ## A leading string literal is the explicit wire name; else derive from the proc.
  if leading.len > 0 and leading[0].kind in {nnkStrLit, nnkRStrLit, nnkTripleStrLit} and
      ($leading[0]).len > 0:
    let name = $leading[0]
    # Without this, a leftover `{.ffiEvent: "abi = cbor".}` names an event `abi = cbor`.
    if '=' in name:
      error(where & " wire name must not contain '=', got: " & name.repr & AbiGoneHint)
    # It becomes part of C symbols such as `<lib>_set_<wire>_impl`.
    if not name.validIdentifier():
      error(where & " wire name must be a C identifier, got: " & name.repr)
    (name, 1)
  else:
    (camelToSnakeCase($userProcName), 0)

proc takeOption(
    specs: var seq[NimNode], key: string, where: string
): Option[NimNode] {.compileTime.} =
  ## Removes `key = <expr>` from `specs` and returns `<expr>`; a repeat is an error.
  var found = none(NimNode)
  var rest: seq[NimNode] = @[]
  for arg in specs:
    if arg.kind == nnkExprEqExpr and arg[0].kind == nnkIdent and arg[0].eqIdent(key):
      if found.isSome():
        error(where & ": `" & key & "` given twice")
      found = some(arg[1])
    else:
      rest.add(arg)
  specs = rest
  return found

proc intLitValue(node: NimNode, where, key: string): int {.compileTime.} =
  ## Literal only: the value is also recorded in the meta registry for the bindings.
  if node.kind != nnkIntLit:
    error(where & ": `" & key & "` must be an integer literal, got: " & node.repr)
  return int(node.intVal)

proc requireBeforeGenBindings(where: string) {.compileTime.} =
  ## Enforce this annotation expands before `genBindings()`; anything registered
  ## afterwards never reaches the generator.
  if genBindingsEmitted():
    error(
      where &
        " appears after genBindings(); genBindings() must be the LAST FFI call in the compilation root, after every {.ffi.}/{.ffiCtor.}/{.ffiDtor.}/{.ffiEvent.} annotation"
    )

func overrideLooksLikeAbi(spec: string): bool =
  ## A leftover `"abi = c"` from the removed wire selector, so the error can say so.
  return '=' in spec and spec.split('=')[0].strip().toLowerAscii() == "abi"

proc rejectPragmaArgs(specs: seq[NimNode], where: string) {.compileTime.} =
  ## Every annotation takes the node alone; an event's wire name is handled by
  ## `resolveWireName` before this runs.
  if specs.len == 0:
    return

  let hint =
    if specs[0].kind in {nnkStrLit, nnkRStrLit, nnkTripleStrLit} and
        overrideLooksLikeAbi($specs[0]): AbiGoneHint else: ""
  error(where & " takes no pragma argument, got: " & specs[0].repr & hint)

proc isPtr(typ: NimNode): bool =
  ## True iff `typ` is a `ptr T` type expression.
  typ.kind == nnkPtrTy

proc rejectRawPtrType(typ: NimNode, where: string) =
  ## Reject `pointer`/`ptr T` at macro time: no unvalidatable raw address may
  ## cross the FFI boundary (only the framework-managed ctx handle may). `object`
  ## and `ref T` are fine — they flow as value copies through cbor_serialization.
  if typ.kind == nnkPtrTy:
    error(
      where & ": raw `ptr T` is not allowed across the FFI boundary " &
        "(only the ctx handle, managed by the framework, may be a pointer)"
    )
  if typ.kind == nnkIdent and $typ == "pointer":
    error(
      where & ": raw `pointer` is not allowed across the FFI boundary " &
        "(only the ctx handle, managed by the framework, may be a pointer)"
    )

proc enumWireName(rhs: NimNode, fieldName: string): string {.compileTime.} =
  ## What `$value` yields: the associated string if the enum declares one
  ## (`cRed = "red"` or `cRed = (3, "red")`), else the symbol name.
  case rhs.kind
  of nnkStrLit, nnkRStrLit, nnkTripleStrLit:
    $rhs
  of nnkTupleConstr, nnkPar:
    if rhs.len == 2 and rhs[1].kind in {nnkStrLit, nnkRStrLit, nnkTripleStrLit}:
      $rhs[1]
    else:
      fieldName
  else:
    fieldName

proc enumValueMetas(
    enumTy: NimNode, typeName: string
): seq[FFIEnumValueMeta] {.compileTime.} =
  ## Walks an `nnkEnumTy`, resolving each value's wire name and ordinal.
  var values: seq[FFIEnumValueMeta] = @[]
  var nextOrd = 0
  for child in enumTy:
    if child.kind == nnkEmpty:
      continue
    var name: string
    var wire: string
    var ordinal = nextOrd
    case child.kind
    of nnkIdent, nnkSym:
      name = $child
      wire = name
    of nnkEnumFieldDef:
      name = $child[0]
      wire = enumWireName(child[1], name)
      let explicitOrd =
        if child[1].kind == nnkIntLit:
          some(int(child[1].intVal))
        elif child[1].kind in {nnkTupleConstr, nnkPar} and child[1].len == 2 and
          child[1][0].kind == nnkIntLit:
          some(int(child[1][0].intVal))
        else:
          none(int)
      if explicitOrd.isSome():
        ordinal = explicitOrd.get()
    else:
      error("`.ffi.` enum " & typeName & ": unsupported enum value " & child.repr)
    values.add(FFIEnumValueMeta(name: name, wire: wire, ord: ordinal))
    nextOrd = ordinal + 1
  values

proc registerFFIEnumInfo(typeDef: NimNode, typeNameStr: string) {.compileTime.} =
  addFFIType(
    FFITypeMeta(name: typeNameStr, enumValues: enumValueMetas(typeDef[2], typeNameStr))
  )

proc registerFFITypeMeta(typeDef: NimNode) {.compileTime.} =
  ## Registers the type in ffiTypeRegistry.
  let typeName =
    if typeDef[0].kind == nnkPostfix:
      typeDef[0][1]
    else:
      typeDef[0]
  let typeNameStr = $typeName

  if typeDef[2].kind == nnkEnumTy:
    registerFFIEnumInfo(typeDef, typeNameStr)
    return

  var fieldMetas: seq[FFIFieldMeta] = @[]
  let objTy = typeDef[2]
  if objTy.kind == nnkObjectTy and objTy.len >= 3:
    let recList = objTy[2]
    if recList.kind == nnkRecList:
      for identDef in recList:
        if identDef.kind == nnkIdentDefs:
          let fieldType = identDef[^2]
          # `basename`, not `$`: an exported field is a postfix node, and `$` keeps
          # its `*`, which then lands in every generated binding's field name.
          for i in 0 ..< identDef.len - 2:
            rejectRawPtrType(
              fieldType, "{.ffi.} type " & typeNameStr & "." & $identDef[i].basename
            )
          let fieldTypeName =
            if fieldType.kind == nnkIdent:
              $fieldType
            else:
              fieldType.repr
          for i in 0 ..< identDef.len - 2:
            fieldMetas.add(
              FFIFieldMeta(name: $identDef[i].basename, typeName: fieldTypeName)
            )

  addFFIType(FFITypeMeta(name: typeNameStr, fields: fieldMetas))

proc registerFFITypeInfo(typeDef: NimNode): NimNode {.compileTime.} =
  ## Registers the type in ffiTypeRegistry and returns the clean typeDef.
  registerFFITypeMeta(typeDef)
  return typeDef

func extractDocComment(prc: NimNode): string {.compileTime.} =
  ## The proc's leading `##`, or "". Nim drops comments outside a proc body, so
  ## types and fields are unreachable from here.
  let body = prc[^1]
  if body.kind != nnkStmtList or body.len == 0:
    return ""
  if body[0].kind != nnkCommentStmt:
    return ""
  return body[0].strVal

proc nimTypeNameRepr(typ: NimNode): string =
  ## Stringifies a parameter or field type for the registry.
  case typ.kind
  of nnkIdent:
    $typ
  of nnkPtrTy:
    "ptr " & nimTypeNameRepr(typ[0])
  else:
    typ.repr

proc isHandleType(typ: NimNode): bool =
  ## True iff `typ` is an `{.ffiHandle.}` type — its wire form is `uint64`.
  typ.kind == nnkIdent and isFFIHandleTypeName($typ)

proc storageType(typ: NimNode): NimNode =
  ## In-Req-struct storage type: `cstring`->`string`, handle->`uint64`, else as-is.
  if typ.kind == nnkIdent and $typ == "cstring":
    return ident("string")
  if isHandleType(typ):
    return ident("uint64")
  typ

proc unpackReqField*(fieldIdent, userType, decodedIdent: NimNode): NimNode =
  ## Emits AST unpacking one field of a CBOR-decoded Req into a local of the
  ## user's original type. `cstring` (stored as `string`) is cast back on unpack,
  ## safe because `decodedIdent` outlives the cstring use in the generated body.
  let storedAsString = userType.kind == nnkIdent and $userType == "cstring"
  if not storedAsString:
    return newLetStmt(fieldIdent, newDotExpr(decodedIdent, fieldIdent))

  let fieldAccess = newDotExpr(decodedIdent, fieldIdent)
  let castExpr = newDotExpr(fieldAccess, ident("cstring"))
  return
    nnkLetSection.newTree(nnkIdentDefs.newTree(fieldIdent, ident("cstring"), castExpr))

proc unpackHandleField*(
    fieldIdent, userType, ctxIdent, decodedIdent: NimNode
): NimNode =
  ## Reconstitutes a handle param from its wire `uint64` via the ctx registry.
  let errPrefix = "ffiHandle for parameter '" & $fieldIdent & "': "
  quote:
    let `fieldIdent` = block:
      let ffiH = `ctxIdent`[].handles.lookup(`decodedIdent`.`fieldIdent`, $`userType`).valueOr:
        return err(`errPrefix` & error)
      cast[`userType`](ffiH)

proc cExportedParams(withCtx = true): seq[NimNode] =
  ## C-exported wrapper param list. The leading param is the host's opaque
  ## context token, which the guard resolves; a `{.ffiStatic.}` wrapper drops it.
  ## In poll mode the request is answered by a message the host polls for, so the
  ## call takes no callback and hands back the id that reply will carry.
  var params: seq[NimNode] = @[]
  params.add(ident("cint"))
  if withCtx:
    params.add(newIdentDefs(ident("ctxToken"), ident("FFICtxToken")))
  when not defined(ffiPollMode):
    params.add(newIdentDefs(ident("callback"), ident("FFICallBack")))
    params.add(newIdentDefs(ident("userData"), ident("pointer")))
  params.add(newIdentDefs(ident("reqCbor"), nnkPtrTy.newTree(ident("byte"))))
  params.add(newIdentDefs(ident("reqCborLen"), ident("csize_t")))
  when defined(ffiPollMode):
    params.add(newIdentDefs(ident("reqId"), nnkPtrTy.newTree(ident("uint64"))))
  return params

proc buildReqTypeFromFields(
    reqTypeName: NimNode, paramNames: seq[string], paramTypes: seq[NimNode]
): NimNode =
  ## Builds the exported per-proc Req `type Foo* = object` from parallel name/type
  ## lists. `cstring` fields become `string`; an empty param list gets a single
  ## `_placeholder: uint8` field since Nim rejects an empty object body here.
  var fields: seq[NimNode] = @[]
  for i in 0 ..< paramNames.len:
    let storedType = storageType(paramTypes[i])
    fields.add newTree(nnkIdentDefs, ident(paramNames[i]), storedType, newEmptyNode())

  let recList =
    if fields.len > 0:
      newTree(nnkRecList, fields)
    else:
      newTree(
        nnkRecList,
        newTree(nnkIdentDefs, ident("_placeholder"), ident("uint8"), newEmptyNode()),
      )

  let objTy = newTree(nnkObjectTy, newEmptyNode(), newEmptyNode(), recList)

  let typeName =
    if reqTypeName.kind == nnkPostfix:
      reqTypeName
    else:
      postfix(reqTypeName, "*")

  return
    newNimNode(nnkTypeSection).add(newTree(nnkTypeDef, typeName, newEmptyNode(), objTy))

proc buildRequestType(reqTypeName: NimNode, body: NimNode): NimNode =
  ## Builds the per-proc Req object type from a registerReqFFI lambda body,
  ## mirroring its param names and types (`cstring` -> `string`).
  var procNode = body
  if procNode.kind == nnkStmtList and procNode.len == 1:
    procNode = procNode[0]
  if procNode.kind != nnkLambda and procNode.kind != nnkProcDef:
    error "registerReqFFI expects a lambda proc, found: " & $procNode.kind

  let params = procNode[3]
  var paramNames: seq[string] = @[]
  var paramTypes: seq[NimNode] = @[]
  for p in params[1 .. ^1]:
    paramNames.add($p[0])
    paramTypes.add(p[1])

  let typeSection = buildReqTypeFromFields(reqTypeName, paramNames, paramTypes)

  when defined(ffiDumpMacros):
    echo typeSection.repr
  return typeSection

proc buildFFINewReqProc(reqTypeName, body: NimNode): NimNode =
  ## Builds ffiNewReq: packs the user's typed params into a Req, CBOR-encodes it,
  ## and constructs the FFIThreadRequest that owns the buffer.
  var formalParams = newSeq[NimNode]()

  var procNode: NimNode
  if body.kind == nnkStmtList and body.len == 1:
    procNode = body[0]
  else:
    procNode = body

  if procNode.kind != nnkLambda and procNode.kind != nnkProcDef:
    error "registerReqFFI expects a lambda definition. Found: " & $procNode.kind

  let
    typedescIdent = genSym(nskParam, "ffiReqType")
    callbackIdent = genSym(nskParam, "ffiCallback")
    userDataIdent = genSym(nskParam, "ffiUserData")
    typedescParam = newIdentDefs(
      typedescIdent, nnkBracketExpr.newTree(ident("typedesc"), reqTypeName)
    )
  formalParams.add(typedescParam)
  formalParams.add(newIdentDefs(callbackIdent, ident("FFICallBack")))
  formalParams.add(newIdentDefs(userDataIdent, ident("pointer")))

  # Handle params travel as their uint64 id; others keep the user's type.
  let procParams = procNode[3]
  for p in procParams[1 .. ^1]:
    if isHandleType(p[1]):
      formalParams.add(newIdentDefs(p[0], ident("uint64")))
      continue
    formalParams.add(p)

  let retType = newNimNode(nnkPtrTy)
  retType.add(ident("FFIThreadRequest"))

  formalParams = @[retType] & formalParams

  let reqObjIdent = genSym(nskVar, "ffiReqObj")
  var newBody = newStmtList()
  newBody.add(
    quote do:
      var `reqObjIdent`: `typedescIdent`
  )

  for p in procParams[1 .. ^1]:
    let fieldName = ident($p[0])
    let userType = p[1]
    let storeAsString = userType.kind == nnkIdent and $userType == "cstring"
    if storeAsString:
      newBody.add(
        quote do:
          `reqObjIdent`.`fieldName` = $`fieldName`
      )
    else:
      newBody.add(
        quote do:
          `reqObjIdent`.`fieldName` = `fieldName`
      )

  let
    reqNameLit = newLit($unwrapPostfix(reqTypeName))
    sharedDataIdent = genSym(nskLet, "ffiSharedData")
    sharedLenIdent = genSym(nskLet, "ffiSharedLen")
  newBody.add(
    quote do:
      # Encode into shared memory, avoiding a second seq[byte] copy.
      let (`sharedDataIdent`, `sharedLenIdent`) = cborEncodeShared(`reqObjIdent`)
      return FFIThreadRequest.initFromOwnedShared(
        `callbackIdent`,
        `userDataIdent`,
        cstring(`reqNameLit`),
        `sharedDataIdent`,
        `sharedLenIdent`,
      )
  )

  let newReqProc = newProc(
    name = postfix(ident("ffiNewReq"), "*"),
    params = formalParams,
    body = newBody,
    pragmas = newEmptyNode(),
  )

  when defined(ffiDumpMacros):
    echo newReqProc.repr
  return newReqProc

proc reqDecodePreamble(
    reqTypeName, typedescIdent, requestIdent, reqIdent, decodedIdent: NimNode
): NimNode =
  ## Materialise the typed Req from the request's CBOR payload.
  return quote:
    let `reqIdent`: ptr FFIThreadRequest = cast[ptr FFIThreadRequest](`requestIdent`)
    let `decodedIdent` = cborDecodePtr(
      cast[ptr UncheckedArray[byte]](`reqIdent`[].data),
      `reqIdent`[].dataLen,
      `reqTypeName`,
    ).valueOr:
      return err("CBOR decode failed for " & $`typedescIdent` & ": " & $error)

proc buildProcessFFIRequestProc(reqTypeName, reqHandler, body: NimNode): NimNode =
  ## FFI-thread processor: materialises the Req, unpacks fields, runs user body.
  if reqHandler.kind != nnkExprColonExpr:
    error(
      "Second argument must be a typed parameter, e.g., waku: ptr Waku. Found: " &
        $reqHandler.kind
    )

  let rhs = reqHandler[1]
  if rhs.kind != nnkPtrTy:
    error("Second argument must be a pointer type, e.g., waku: ptr Waku")

  var procNode = body
  if procNode.kind == nnkStmtList and procNode.len == 1:
    procNode = procNode[0]
  if procNode.kind != nnkLambda and procNode.kind != nnkProcDef:
    error "registerReqFFI expects a lambda definition. Found: " & $procNode.kind

  let
    typedescIdent = genSym(nskParam, "ffiReqType")
    requestIdent = genSym(nskParam, "ffiRequest")
    typedescParam = newIdentDefs(
      typedescIdent, nnkBracketExpr.newTree(ident("typedesc"), reqTypeName)
    )

  let procParams = procNode[3]
  var formalParams: seq[NimNode] = @[]
  formalParams.add(procParams[0])
  formalParams.add(typedescParam)
  formalParams.add(newIdentDefs(requestIdent, ident("pointer")))
  formalParams.add(newIdentDefs(reqHandler[0], rhs))

  let bodyNode =
    if procNode.body.kind == nnkStmtList:
      procNode.body
    else:
      newStmtList(procNode.body)

  let newBody = newStmtList()
  let reqIdent = genSym(nskLet, "ffiReq")
  let decodedIdent = genSym(nskLet, "decoded")

  newBody.add(
    reqDecodePreamble(reqTypeName, typedescIdent, requestIdent, reqIdent, decodedIdent)
  )

  for p in procParams[1 ..^ 1]:
    if isHandleType(p[1]):
      newBody.add unpackHandleField(p[0], p[1], reqHandler[0], decodedIdent)
      continue
    newBody.add unpackReqField(p[0], p[1], decodedIdent)

  newBody.add(bodyNode)

  let processProc = newProc(
    name = postfix(ident("processFFIRequest"), "*"),
    params = formalParams,
    body = newBody,
    procType = nnkProcDef,
    pragmas =
      if procNode.len >= 5:
        procNode[4]
      else:
        newEmptyNode(),
  )

  when defined(ffiDumpMacros):
    echo processProc.repr
  return processProc

proc replyEncode(typedResIdent, handlerCtxIdent: NimNode): NimNode =
  ## Lower the handler's typed value into the `seq[byte]` reply payload.
  return quote:
    # A `seq[byte]` result rides as CBOR like every other return: the C, C++ and
    # Rust decoders reject raw bytes with "value encoded in non-canonical form".
    when typeof(`typedResIdent`.value) is void:
      return ok(newSeq[byte]())
    elif typeof(`typedResIdent`.value) is FFIHandleRoot:
      return ok(
        encodeHandle(
          `handlerCtxIdent`[].handles.register(
            `typedResIdent`.value, $typeof(`typedResIdent`.value)
          )
        )
      )
    else:
      return ok(cborEncode(`typedResIdent`.value))

proc addNewRequestToRegistry(reqTypeName, reqHandler: NimNode): NimNode =
  ## Dispatcher the FFI thread calls: runs processFFIRequest and lowers the typed
  ## T value into the seq[byte] payload.
  let returnType = nnkBracketExpr.newTree(
    ident("Future"),
    nnkBracketExpr.newTree(
      ident("Result"),
      nnkBracketExpr.newTree(ident("seq"), ident("byte")),
      ident("string"),
    ),
  )

  let rhsType =
    if reqHandler.kind == nnkExprColonExpr:
      reqHandler[1]
    else:
      error "Second argument must be a typed parameter, e.g. waku: ptr Waku"

  let handlerCtxIdent = genSym(nskLet, "handlerCtx")

  let callExpr = newCall(
    newDotExpr(reqTypeName, ident("processFFIRequest")),
    ident("request"),
    handlerCtxIdent,
  )

  let typedResIdent = genSym(nskLet, "typedRes")

  var newBody = newStmtList()
  newBody.add quote do:
    let `handlerCtxIdent` = cast[`rhsType`](reqHandler)
    let `typedResIdent` = await `callExpr`
    if `typedResIdent`.isErr:
      return err(`typedResIdent`.error)

  newBody.add replyEncode(typedResIdent, handlerCtxIdent)

  let asyncProc = newProc(
    name = newEmptyNode(),
    params = @[
      returnType,
      newIdentDefs(ident("request"), ident("pointer")),
      newIdentDefs(ident("reqHandler"), ident("pointer")),
    ],
    body = newBody,
    pragmas = nnkPragma.newTree(ident("async")),
  )

  let key = newLit($reqTypeName)
  let regAssign =
    newAssignment(newTree(nnkBracketExpr, ident("registeredRequests"), key), asyncProc)

  when defined(ffiDumpMacros):
    echo regAssign.repr
  return regAssign

macro registerReqFFI*(reqTypeName, reqHandler, body: untyped): untyped =
  ## Registers a request handled by the FFI/working thread. The lambda takes only
  ## no-GC'ed params (cstring travels as `string`) and must return
  ## Future[Result[string, string]] {.async.}.
  let typeDef = buildRequestType(reqTypeName, body)
  let ffiNewReqProc = buildFFINewReqProc(reqTypeName, body)
  let processProc = buildProcessFFIRequestProc(reqTypeName, reqHandler, body)
  let addNewReqToReg = addNewRequestToRegistry(reqTypeName, reqHandler)
  let stmts = newStmtList(typeDef, ffiNewReqProc, processProc, addNewReqToReg)

  when defined(ffiDumpMacros):
    echo stmts.repr
  return stmts

macro processReq*(
    reqType, ctx, ctxGen, callback, userData: untyped, args: varargs[untyped]
): untyped =
  ## Expands T.processReq(ctx, ctxGen, callback, userData, args...) into a sendRequestToFFIThread call, reporting errors via `callback`.
  var callArgs = @[reqType, callback, userData]
  for a in args:
    callArgs.add a

  let newReqCall = newCall(ident("ffiNewReq"), callArgs)

  let sendCall = newCall(
    newDotExpr(ident("ffi_context"), ident("sendRequestToFFIThread")),
    ctx,
    newReqCall,
    ctxGen,
  )

  let blockExpr = quote:
    block:
      let res = `sendCall`
      if res.isErr():
        let msg = "error in sendRequestToFFIThread: " & res.error
        `callback`(RET_ERR, unsafeAddr msg[0], cast[csize_t](msg.len), `userData`)
        return RET_ERR
      return RET_OK

  when defined(ffiDumpMacros):
    echo blockExpr.repr
  return blockExpr

macro ffiRaw*(args: varargs[untyped]): untyped =
  ## Raw/legacy FFI proc: first three params (ctx, callback, userData) are explicit,
  ## extra no-GC'ed params travel as one CBOR blob, return is implied
  ## Future[Result[string, string]] {.async.}.
  when defined(ffiPollMode):
    # Its whole shape is (ctx, callback, userData), and in poll mode there is no
    # callback to hand it: the reply is a message the host polls for.
    error("`.ffiRaw.` has no meaning under -d:ffiPollMode; use `.ffi.`")
  requireBeforeGenBindings("`.ffiRaw.`")
  requireLibraryDeclared("`.ffiRaw.`")
  let prc = args[^1]
  rejectPragmaArgs(args[0 ..^ 2], "`.ffiRaw.`")

  let procName = prc[0]
  let formalParams = prc[3]
  let bodyNode = prc[^1]

  if formalParams.len < 2:
    error("`.ffiRaw.` procs require at least 1 parameter")

  let firstParam = formalParams[1]
  let paramIdent = firstParam[0]
  let paramType = firstParam[1]

  let libTypeName = paramType[0][1]
  let poolIdent = ident($libTypeName & "FFIPool")

  let reqName = ident($procName & "Req")
  let returnType = ident("cint")

  # The host holds an opaque token; the guard below resolves it into a context.
  var newParams = newSeq[NimNode]()
  newParams.add(returnType)
  newParams.add(newIdentDefs(ident("ctxToken"), ident("FFICtxToken")))
  for i in 2 ..< formalParams.len:
    newParams.add(newIdentDefs(formalParams[i][0], formalParams[i][1]))

  let futReturnType = quote:
    Future[Result[string, string]]

  var userParams = newSeq[NimNode]()
  userParams.add(futReturnType)
  if formalParams.len > 3:
    for i in 4 ..< formalParams.len:
      userParams.add(newIdentDefs(formalParams[i][0], formalParams[i][1]))

  let ctxIdent = formalParams[1][0]
  let ctxGenIdent = ident("ctxGen")
  var argsList = @[ctxIdent, ctxGenIdent]
  for i in 2 ..< formalParams.len:
    argsList.add(formalParams[i][0])

  let dotExpr = newTree(nnkDotExpr, reqName, ident"processReq")

  let callNode = newTree(nnkCall, dotExpr)
  for arg in argsList:
    callNode.add(arg)

  let ffiBody = newStmtList(
    quote do:
      initializeLibrary()
      if isNil(callback):
        return RET_MISSING_CALLBACK
      let `ctxIdent` = `poolIdent`.resolveCtx(ctxToken)
      if `ctxIdent`.isNil():
        let errStr = "ctx is not a valid FFI context"
        callback(RET_ERR, unsafeAddr errStr[0], cast[csize_t](errStr.len), userData)
        return RET_ERR
      let `ctxGenIdent` = ctxToken.tokenGeneration()
      `ctxIdent`[].userData = userData
  )

  ffiBody.add(callNode)

  let ffiProc = newProc(
    name = procName,
    params = newParams,
    body = ffiBody,
    pragmas = newTree(nnkPragma, ident "dynlib", ident "exportc", ident "cdecl"),
  )

  var anonymousProcNode = newProc(
    name = newEmptyNode(),
    params = userParams,
    body = newStmtList(bodyNode),
    pragmas = newTree(nnkPragma, ident"async"),
  )

  let registerReq = quote:
    registerReqFFI(`reqName`, `paramIdent`: `paramType`):
      `anonymousProcNode`

  let stmts = newStmtList(registerReq, ffiProc)

  when defined(ffiDumpMacros):
    echo stmts.repr
  return stmts

macro ffiHandle*(args: varargs[untyped]): untyped =
  ## Marks a `ref object` as an opaque FFI handle: it rides as a `uint64` id while
  ## the live object stays in the per-ctx registry.
  requireBeforeGenBindings("`.ffiHandle.`")
  requireLibraryDeclared("`.ffiHandle.`")
  let prc = args[^1]
  rejectPragmaArgs(args[0 ..^ 2], "`.ffiHandle.`")
  if prc.kind != nnkTypeDef:
    error("`.ffiHandle.` must be applied to a type definition")

  var clean = prc.copyNimTree()
  if clean[0].kind == nnkPragmaExpr:
    clean[0] = clean[0][0]

  let typeName =
    if clean[0].kind == nnkPostfix:
      clean[0][1]
    else:
      clean[0]

  let refTy = clean[2]
  if refTy.kind != nnkRefTy or refTy[0].kind != nnkObjectTy:
    error("`.ffiHandle.` type " & $typeName & " must be a `ref object`")
  let objTy = refTy[0]
  if objTy[1].kind != nnkEmpty:
    error("`.ffiHandle.` type " & $typeName & " must not already inherit a base")
  # Inherit the registry's storable base so handle refs share one static type.
  objTy[1] = nnkOfInherit.newTree(ident("FFIHandleRoot"))

  addFFIHandleTypeName($typeName)

  when defined(ffiDumpMacros):
    echo clean.repr
  return clean

proc registerFFIConst(nameNode: NimNode): NimNode {.compileTime.} =
  ## Emits the type guard plus the `static:` block that records the const's
  ## evaluated value; `$typeof` runs after the const is defined, so computed
  ## expressions (`3 * 7`) land in the registry as their result.
  let nameStr = newLit($nameNode)
  let unsupported = newLit(
    "`.ffiConst.` " & $nameNode &
      ": only integer, float, bool and string consts can cross the FFI boundary"
  )
  # bindSym: the emitted code lands in the user's module, which doesn't import meta.
  let registry = bindSym("addFFIConst")
  let metaType = bindSym("FFIConstMeta")
  quote:
    when not (`nameNode` is (SomeInteger | SomeFloat | bool | string)):
      {.error: `unsupported`.}
    static:
      `registry`(
        `metaType`(name: `nameStr`, typeName: $typeof(`nameNode`), value: $(`nameNode`))
      )

macro ffiConst*(args: varargs[untyped]): untyped =
  ## Exposes a Nim `const` to the generated bindings as a native constant
  ## (`static const` in C/C++, `pub const` in Rust).
  requireBeforeGenBindings("`.ffiConst.`")
  requireLibraryDeclared("`.ffiConst.`")
  let section = args[^1]
  rejectPragmaArgs(args[0 ..^ 2], "`.ffiConst.`")
  if section.kind != nnkConstSection:
    error("`.ffiConst.` must be applied to a `const` definition")

  # Nim splits the section so only the annotated defs reach this macro.
  var stmts = newStmtList(section.copyNimTree())
  for def in section:
    let nameNode =
      if def[0].kind == nnkPostfix:
        def[0][1]
      else:
        def[0]
    stmts.add(registerFFIConst(nameNode))

  when defined(ffiDumpMacros):
    echo stmts.repr
  return stmts

proc buildFFIProc(prc: NimNode, isStatic: bool): NimNode {.compileTime.} =
  ## Shared body of `{.ffi.}` and `{.ffiStatic.}`. A static has no library receiver:
  ## its wire params start at param 1 and its C wrapper binds the static context.
  let where = if isStatic: "`.ffiStatic.`" else: "`.ffi.`"

  let procName = prc[0]
  let formalParams = prc[3]
  let bodyNode = prc[^1]

  if not isStatic and formalParams.len < 2:
    error("`.ffi.` procs require at least 1 parameter (the library type)")

  var recvName, recvType: NimNode = newEmptyNode()
  var firstIsHandle = false
  if not isStatic:
    let firstParam = formalParams[1]
    recvName = firstParam[0]
    recvType = firstParam[1]
    firstIsHandle = isHandleType(recvType)
  if (firstIsHandle or isStatic) and currentLibType().len == 0:
    let why =
      if isStatic: " takes no library param" else: " has an {.ffiHandle.} receiver"
    error(
      where & " proc " & $procName & why & " but no library is declared; " &
        "call declareLibrary(name, LibType) first"
    )
  # Neither carries a library type, so fall back to the declared one.
  let libTypeName =
    if firstIsHandle or isStatic:
      ident(currentLibType())
    else:
      recvType

  let retTypeNode = formalParams[0]
  if retTypeNode.kind == nnkEmpty:
    error(
      where & " proc must have an explicit return type Future[Result[RetType, string]]"
    )
  if retTypeNode.kind != nnkBracketExpr or $retTypeNode[0] != "Future":
    error(
      where & " return type must be Future[Result[RetType, string]], got: " &
        retTypeNode.repr
    )
  let resultInner = retTypeNode[1]
  if resultInner.kind != nnkBracketExpr or $resultInner[0] != "Result":
    error(
      where & " return type must be Future[Result[RetType, string]], got: " &
        retTypeNode.repr
    )

  let resultRetType = resultInner[1]
  rejectRawPtrType(resultRetType, where & " proc " & $procName & " return type")
  # An {.ffiHandle.} lives in one ctx's registry, which a static proc cannot reach.
  if isStatic and isHandleType(resultRetType):
    error(
      where & " proc " & $procName & " returns the {.ffiHandle.} type " & $resultRetType &
        "; a handle belongs to a context. Make it an `{.ffi.}` method instead."
    )

  # A handle receiver rides the wire; a value-type lib receiver binds to ctx.myLib.
  var extraParamNames: seq[string] = @[]
  var extraParamTypes: seq[NimNode] = @[]
  let wireStart = if isStatic or firstIsHandle: 1 else: 2
  for i in wireStart ..< formalParams.len:
    let p = formalParams[i]
    for j in 0 ..< p.len - 2:
      rejectRawPtrType(p[^2], where & " proc " & $procName & " parameter " & $p[j])
      if isStatic and isHandleType(p[^2]):
        error(
          where & " proc " & $procName & " takes the {.ffiHandle.} parameter " & $p[j] &
            ": " & $p[^2] & "; a handle belongs to a context. " &
            "Make it an `{.ffi.}` method instead."
        )
      extraParamNames.add($p[j])
      extraParamTypes.add(p[^2])

  let procNameStr = block:
    let raw = $procName
    if raw.endsWith("*"):
      raw[0 ..^ 2]
    else:
      raw
  let cExportName = camelToSnakeCase(procNameStr)
  let camelName = snakeToPascalCase(procNameStr)

  let reqTypeName = ident(camelName & "Req")

  var userProcName = procName
  if procName.kind == nnkPostfix:
    userProcName = procName[1]
  # Nim proc and C wrapper share the user's name (resolved by overload); the wrapper's `{.exportc.}` keeps the foreign ABI symbol.
  let cExportProcName = userProcName

  proc wireParamMeta(pname: string, ptype: NimNode): FFIParamMeta =
    let isPointer = isPtr(ptype)
    let handle = isHandleType(ptype)
    let tn =
      if isPointer:
        nimTypeNameRepr(ptype[0])
      else:
        nimTypeNameRepr(ptype)
    FFIParamMeta(name: pname, typeName: tn, isPtr: isPointer, isHandle: handle)

  var wireParamMetas: seq[FFIParamMeta] = @[]
  for i in 0 ..< extraParamNames.len:
    wireParamMetas.add(wireParamMeta(extraParamNames[i], extraParamTypes[i]))

  let retTypeInner = resultInner[1]
  let retIsPtr = isPtr(retTypeInner)
  let retIsHandle = isHandleType(retTypeInner)
  let retTn =
    if retIsPtr:
      nimTypeNameRepr(retTypeInner[0])
    else:
      nimTypeNameRepr(retTypeInner)

  let procMeta = FFIProcMeta(
    procName: cExportName,
    libName: currentLibName(),
    kind: if isStatic: FFIKind.STATIC else: FFIKind.FFI,
    libTypeName: $libTypeName,
    extraParams: wireParamMetas,
    returnTypeName: retTn,
    returnIsPtr: retIsPtr,
    returnIsHandle: retIsHandle,
    doc: extractDocComment(prc),
  )

  let poolIdent = ident($libTypeName & "FFIPool")

  let targetIdent = ident("replyTo")

  proc buildCtxGuard(): NimNode =
    ## Binds the reply target and resolves the host token, refusing before a request exists. `ctxIdent`/`ctxGenIdent` are substituted so the send below sees them (`quote` gensyms).
    let ctxIdent = ident("ctx")
    let ctxGenIdent = ident("ctxGen")
    return quote:
      let `targetIdent` = replyTarget(reqId, callback, userData)
      if `targetIdent`.missing():
        return RET_MISSING_CALLBACK
      let `ctxIdent` = `poolIdent`.resolveCtx(ctxToken)
      if `ctxIdent`.isNil():
        return `targetIdent`.reject(RET_INVALID_CTX, "ctx is not a valid FFI context")
      let `ctxGenIdent` = ctxToken.tokenGeneration()

  proc buildStaticCtxGuard(): NimNode =
    ## Binds the reply target and the library's static context.
    let ctxIdent = ident("ctx")
    let ctxGenIdent = ident("ctxGen")
    return quote:
      let `targetIdent` = replyTarget(reqId, callback, userData)
      if `targetIdent`.missing():
        return RET_MISSING_CALLBACK
      let `ctxIdent` = `poolIdent`.staticFFIContext().valueOr:
        return `targetIdent`.reject(RET_ERR, "ffiStatic: " & error)
      # No token to carry a claim: the static context holds its slot for the life of the library.
      let `ctxGenIdent` = `ctxIdent`.currentGeneration()

  proc buildSendAndReply(reqPtrIdent: NimNode): NimNode =
    ## Hands `reqPtrIdent` to the FFI thread and maps the outcome to a C return code.
    return quote:
      return `targetIdent`.send(ctx, `reqPtrIdent`, ctxGen)

  proc buildCExportProc(params: seq[NimNode], body: NimNode): NimNode =
    ## The dynlib/exportc/cdecl C-ABI wrapper both wire paths emit. Its error replies allocate on a host thread, so it inits the runtime first.
    newProc(
      name = postfix(cExportProcName, "*"),
      params = params,
      body = newStmtList(newCall(ident("initializeLibrary")), body),
      pragmas = newTree(
        nnkPragma,
        ident("dynlib"),
        newTree(nnkExprColonExpr, ident("exportc"), newStrLitNode(cExportName)),
        ident("cdecl"),
        newTree(nnkExprColonExpr, ident("raises"), newTree(nnkBracket)),
      ),
    )

  proc buildAsyncHelperProc(): NimNode =
    ## Reproduces the user's exact signature so it stays callable from Nim.
    var helperParams = newSeq[NimNode]()
    helperParams.add(retTypeNode)
    let helperStart = if isStatic: 1 else: 2
    if not isStatic:
      helperParams.add(newIdentDefs(recvName, recvType))
    for i in helperStart ..< formalParams.len:
      let p = formalParams[i]
      for j in 0 ..< p.len - 2:
        helperParams.add(newIdentDefs(p[j], p[^2]))
    newProc(
      name = postfix(userProcName, "*"),
      params = helperParams,
      body = newStmtList(bodyNode),
      pragmas = newTree(nnkPragma, ident("async")),
    )

  proc asyncPath(): NimNode =
    ## Emits the C-exported wrapper and registers the FFI-thread handler.
    let helperProc = buildAsyncHelperProc()

    # registerReqFFI lambda: typed params, returns user's typed Result.
    let ctxHandlerName = ident("ffiCtxHandler")
    let ptrFFICtx =
      nnkPtrTy.newTree(nnkBracketExpr.newTree(ident("FFIContext"), libTypeName))

    var lambdaParams = newSeq[NimNode]()
    lambdaParams.add(retTypeNode)
    for i in 0 ..< extraParamNames.len:
      lambdaParams.add(newIdentDefs(ident(extraParamNames[i]), extraParamTypes[i]))

    let helperCall = newTree(nnkCall, userProcName)
    let bindsLib = not firstIsHandle and not isStatic
    if bindsLib:
      let ctxMyLib = newDotExpr(newTree(nnkDerefExpr, ctxHandlerName), ident("myLib"))
      helperCall.add(newTree(nnkDerefExpr, ctxMyLib))
    for name in extraParamNames:
      helperCall.add(ident(name))

    let lambdaBody = newStmtList()
    if bindsLib:
      lambdaBody.add(buildLibReadyGuard(ctxHandlerName, libTypeName))
    let retValIdent = ident("retVal")
    lambdaBody.add quote do:
      let `retValIdent` = (await `helperCall`).valueOr:
        return err($error)
      return ok(`retValIdent`)

    let lambdaNode = newProc(
      name = newEmptyNode(),
      params = lambdaParams,
      body = lambdaBody,
      pragmas = newTree(nnkPragma, ident("async")),
    )

    let registerReq = quote:
      registerReqFFI(`reqTypeName`, `ctxHandlerName`: `ptrFFICtx`):
        `lambdaNode`

    # C-exported wrapper: (ctx, callback, userData, reqCbor, reqCborLen).
    let exportedParams = cExportedParams(withCtx = not isStatic)

    let ffiBody = newStmtList()
    # Flattened: the guard's `let ctx` must be a sibling of the send to be in scope.
    let guard =
      if isStatic:
        buildStaticCtxGuard()
      else:
        buildCtxGuard()
    for stmt in guard:
      ffiBody.add(stmt)

    ffiBody.add quote do:
      let refusal = payloadRefusal(reqCbor, reqCborLen)
      if refusal.code != RET_OK:
        return `targetIdent`.reject(refusal.code, refusal.why)

    let reqPtrIdent = genSym(nskLet, "reqPtr")
    let reqNameLit = newLit($unwrapPostfix(reqTypeName))
    ffiBody.add quote do:
      let `reqPtrIdent` =
        `targetIdent`.newRequest(cstring(`reqNameLit`), reqCbor, int(reqCborLen))
    ffiBody.add buildSendAndReply(reqPtrIdent)

    let ffiProc = buildCExportProc(exportedParams, ffiBody)

    addFFIProc(procMeta)

    return newStmtList(helperProc, registerReq, ffiProc)

  let stmts = asyncPath()

  when defined(ffiDumpMacros):
    echo stmts.repr
  return stmts

proc buildFFIDtorProc(prc: NimNode): NimNode {.compileTime.}
proc buildFFIEventProc(prc: NimNode, leading: seq[NimNode]): NimNode {.compileTime.}

macro ffi*(args: varargs[untyped]): untyped =
  ## Simplified FFI macro for a type or a proc. A type registers for binding
  ## generation. For a proc, `routeFFIProc` reads the signature and picks the
  ## path: a context method, a static call, a synchronous export, a destructor,
  ## or an event. See `ffi/internal/ffi_route.nim` for the rules.
  requireBeforeGenBindings("`.ffi.`")
  # Annotated node is the last vararg; leading args are `"abi = ..."` specs.
  let prc = args[^1]
  let leading = args[0 ..^ 2]

  # A value type stands alone (no library required); its `c` companion is emitted later by `genBindings()`, since a type-pragma macro can only return a TypeDef.
  if prc.kind == nnkTypeDef:
    rejectPragmaArgs(leading, "`.ffi.` type")
    var cleanTypeDef = prc.copyNimTree()
    if cleanTypeDef[0].kind == nnkPragmaExpr:
      cleanTypeDef[0] = cleanTypeDef[0][0]
    return registerFFITypeInfo(cleanTypeDef)

  if prc.kind notin {nnkProcDef, nnkFuncDef}:
    error("`.ffi.` must be applied to a type or a proc definition")
  requireLibraryDeclared("`.ffi.`")

  case routeFFIProc(prc)
  of fpEvent:
    # An event leads with its wire name, so it reads `leading` itself.
    return buildFFIEventProc(prc, leading)
  of fpExport:
    rejectPragmaArgs(leading, "`.ffi.` synchronous export")
    return buildFFIExportProc(prc)
  of fpDtor:
    rejectPragmaArgs(leading, "`.ffi.` destructor")
    return buildFFIDtorProc(prc)
  of fpStatic:
    rejectPragmaArgs(leading, "`.ffi.` static proc")
    return buildFFIProc(prc, isStatic = true)
  of fpMethod:
    rejectPragmaArgs(leading, "`.ffi.` proc")
    return buildFFIProc(prc, isStatic = false)

macro ffiStatic*(args: varargs[untyped]): untyped =
  ## Context-independent `{.ffi.}`: no library receiver, and no `ctx` in the C
  ## wrapper, so a host calls it without constructing the library. `{.ffi.}`
  ## reaches the same path from the shape alone.
  requireBeforeGenBindings("`.ffiStatic.`")
  requireLibraryDeclared("`.ffiStatic.`")
  let prc = args[^1]
  rejectPragmaArgs(args[0 ..^ 2], "`.ffiStatic.`")
  if prc.kind notin {nnkProcDef, nnkFuncDef}:
    error("`.ffiStatic.` must be applied to a proc definition")
  assertFFIPath(prc, fpStatic)
  return buildFFIProc(prc, isStatic = true)

proc buildCtorRequestType(
    reqTypeName: NimNode, paramNames: seq[string], paramTypes: seq[NimNode]
): NimNode =
  ## Builds the ctor's Req object using the user's actual Nim types.
  var fields: seq[NimNode] = @[]
  for i in 0 ..< paramNames.len:
    let fieldName = ident(paramNames[i])
    let storedType = storageType(paramTypes[i])
    fields.add newTree(nnkIdentDefs, fieldName, storedType, newEmptyNode())

  let recList =
    if fields.len > 0:
      newTree(nnkRecList, fields)
    else:
      newTree(
        nnkRecList,
        newTree(nnkIdentDefs, ident("_placeholder"), ident("uint8"), newEmptyNode()),
      )

  let objTy = newTree(nnkObjectTy, newEmptyNode(), newEmptyNode(), recList)
  let typeName = postfix(reqTypeName, "*")
  let typeSection =
    newNimNode(nnkTypeSection).add(newTree(nnkTypeDef, typeName, newEmptyNode(), objTy))

  when defined(ffiDumpMacros):
    echo typeSection.repr
  return typeSection

proc buildCtorFFINewReqProc(reqTypeName: NimNode, paramNames: seq[string]): NimNode =
  ## Wraps a CBOR byte buffer into an FFIThreadRequest for the ctor request type.

  var formalParams = newSeq[NimNode]()

  let typedescParam =
    newIdentDefs(ident("T"), nnkBracketExpr.newTree(ident("typedesc"), reqTypeName))
  formalParams.add(typedescParam)
  when not defined(ffiPollMode):
    formalParams.add(newIdentDefs(ident("callback"), ident("FFICallBack")))
    formalParams.add(newIdentDefs(ident("userData"), ident("pointer")))
  formalParams.add(newIdentDefs(ident("reqCbor"), nnkPtrTy.newTree(ident("byte"))))
  formalParams.add(newIdentDefs(ident("reqCborLen"), ident("csize_t")))

  let retType = newTree(nnkPtrTy, ident("FFIThreadRequest"))
  formalParams = @[retType] & formalParams

  let reqNameLit = newLit($unwrapPostfix(reqTypeName))
  var newBody = newStmtList()
  when defined(ffiPollMode):
    newBody.add quote do:
      return FFIThreadRequest.initFromPtr(
        nil, nil, cstring(`reqNameLit`), reqCbor, int(reqCborLen)
      )
  else:
    newBody.add quote do:
      return FFIThreadRequest.initFromPtr(
        callback, userData, cstring(`reqNameLit`), reqCbor, int(reqCborLen)
      )

  let newReqProc = newProc(
    name = postfix(ident("ffiNewReq"), "*"),
    params = formalParams,
    body = newBody,
    pragmas = newEmptyNode(),
  )

  when defined(ffiDumpMacros):
    echo newReqProc.repr
  return newReqProc

proc buildCtorBodyProc(
    helperName: NimNode,
    paramNames: seq[string],
    paramTypes: seq[NimNode],
    libTypeName: NimNode,
    userBody: NimNode,
): NimNode =
  let innerRetType = nnkBracketExpr.newTree(
    ident("Future"),
    nnkBracketExpr.newTree(ident("Result"), libTypeName, ident("string")),
  )
  var innerParams = newSeq[NimNode]()
  innerParams.add(innerRetType)
  for i in 0 ..< paramNames.len:
    innerParams.add(newIdentDefs(ident(paramNames[i]), paramTypes[i]))

  let bodyProc = newProc(
    name = postfix(helperName, "*"),
    params = innerParams,
    body = newStmtList(userBody),
    pragmas = newTree(nnkPragma, ident("async")),
  )

  when defined(ffiDumpMacros):
    echo bodyProc.repr
  return bodyProc

proc buildCtorProcessFFIRequestProc(
    reqTypeName: NimNode,
    helperName: NimNode,
    paramNames: seq[string],
    paramTypes: seq[NimNode],
    libTypeName: NimNode,
): NimNode =
  ## Materialises the Req, runs the user body, stores the library value in ctx.myLib.
  let returnType = nnkBracketExpr.newTree(
    ident("Future"),
    nnkBracketExpr.newTree(ident("Result"), ident("string"), ident("string")),
  )

  let ctxType =
    nnkPtrTy.newTree(nnkBracketExpr.newTree(ident("FFIContext"), libTypeName))

  let
    typedescIdent = genSym(nskParam, "ffiReqType")
    requestIdent = genSym(nskParam, "ffiRequest")
    ctxIdent = genSym(nskParam, "ffiCtx")
    typedescParam = newIdentDefs(
      typedescIdent, nnkBracketExpr.newTree(ident("typedesc"), reqTypeName)
    )

  var formalParams: seq[NimNode] = @[]
  formalParams.add(returnType)
  formalParams.add(typedescParam)
  formalParams.add(newIdentDefs(requestIdent, ident("pointer")))
  formalParams.add(newIdentDefs(ctxIdent, ctxType))

  let newBody = newStmtList()
  let
    reqIdent = genSym(nskLet, "ffiReq")
    decodedIdent = genSym(nskLet, "ffiDecoded")

  newBody.add(
    reqDecodePreamble(reqTypeName, typedescIdent, requestIdent, reqIdent, decodedIdent)
  )

  for i in 0 ..< paramNames.len:
    newBody.add unpackReqField(ident(paramNames[i]), paramTypes[i], decodedIdent)

  let helperCallNode = newTree(nnkCall, helperName)
  for name in paramNames:
    helperCallNode.add(ident(name))

  let libValIdent = genSym(nskLet, "ffiLibValue")
  newBody.add quote do:
    let `libValIdent` = (await `helperCallNode`).valueOr:
      return err($error)

  let myLibIdent = newDotExpr(newTree(nnkDerefExpr, ctxIdent), ident("myLib"))
  let myLibOwnedIdent = newDotExpr(newTree(nnkDerefExpr, ctxIdent), ident("myLibOwned"))
  let myLibRefdIdent = newDotExpr(newTree(nnkDerefExpr, ctxIdent), ident("myLibRefd"))
  let libReadyIdent = newDotExpr(newTree(nnkDerefExpr, ctxIdent), ident("libReady"))
  newBody.add quote do:
    `myLibIdent` = createShared(`libTypeName`)
    `myLibIdent`[] = `libValIdent`
    `myLibOwnedIdent` = true
    # Root the ref lib under refc: it lives only via this ptr in non-GC
    # createShared memory, invisible to the cycle collector. freeLib unroots it.
    when defined(gcRefc):
      when `libTypeName` is ref:
        GC_ref(`myLibIdent`[])
        `myLibRefdIdent` = true
    # Set the flag after the store, so an observer never sees the fallback.
    `libReadyIdent`.store(true)

  when defined(ffiPollMode):
    # The host already has the token: it came back from the create call, and this
    # reply only says whether the construction worked.
    newBody.add quote do:
      return ok("")
  else:
    newBody.add quote do:
      return ok($cast[uint](`ctxIdent`.ffiToken()))

  let processProc = newProc(
    name = postfix(ident("processFFIRequest"), "*"),
    params = formalParams,
    body = newBody,
    procType = nnkProcDef,
    pragmas = newTree(nnkPragma, ident("async")),
  )

  when defined(ffiDumpMacros):
    echo processProc.repr
  return processProc

proc addCtorRequestToRegistry(reqTypeName, libTypeName: NimNode): NimNode =
  ## Wraps the ctor processFFIRequest result in a seq[byte] dispatcher; the ctor
  ## returns the ctx address as a CBOR-encoded decimal string.
  let ctxType =
    nnkPtrTy.newTree(nnkBracketExpr.newTree(ident("FFIContext"), libTypeName))

  let returnType = nnkBracketExpr.newTree(
    ident("Future"),
    nnkBracketExpr.newTree(
      ident("Result"),
      nnkBracketExpr.newTree(ident("seq"), ident("byte")),
      ident("string"),
    ),
  )

  let callExpr = newCall(
    newDotExpr(reqTypeName, ident("processFFIRequest")),
    ident("request"),
    newTree(nnkCast, ctxType, ident("reqHandler")),
  )

  let resIdent = genSym(nskLet, "ctorRes")
  let encodeRet = quote:
    return ok(cborEncode(`resIdent`.value))

  var newBody = newStmtList()
  let builtIdent = genSym(nskVar, "ctorBuilt")
  when not defined(ffiPollMode):
    # The callback host holds no token it can destroy with; a poll host does.
    newBody.add quote do:
      var `builtIdent` = false
      defer:
        if not `builtIdent`:
          recycleAfterFailedCtor(cast[`ctxType`](reqHandler))
  newBody.add quote do:
    let `resIdent` = await `callExpr`
    if `resIdent`.isErr:
      return err(`resIdent`.error)

  when not defined(ffiPollMode):
    newBody.add quote do:
      `builtIdent` = true
  newBody.add encodeRet

  let asyncProc = newProc(
    name = newEmptyNode(),
    params = @[
      returnType,
      newIdentDefs(ident("request"), ident("pointer")),
      newIdentDefs(ident("reqHandler"), ident("pointer")),
    ],
    body = newBody,
    pragmas = nnkPragma.newTree(ident("async")),
  )

  let key = newLit($reqTypeName)
  let regAssign =
    newAssignment(newTree(nnkBracketExpr, ident("registeredRequests"), key), asyncProc)

  when defined(ffiDumpMacros):
    echo regAssign.repr
  return regAssign

macro ffiCtor*(args: varargs[untyped]): untyped =
  ## C-exported constructor: creates an FFIContext and fills ctx.myLib async on the
  ## FFI thread. Takes Nim params (one CBOR blob), no ctx/callback/userData. Wrapper
  ## returns the ctx pointer sync (NULL on failure); callback fires with its address.
  ## Callback mode: a failed body frees the slot after its reply; a destroy with the token then returns RET_ERR.
  requireBeforeGenBindings("`.ffiCtor.`")
  requireLibraryDeclared("`.ffiCtor.`")
  let prc = args[^1]
  rejectPragmaArgs(args[0 ..^ 2], "`.ffiCtor.`")

  let procName = prc[0]
  let formalParams = prc[3]
  let bodyNode = prc[^1]

  let retTypeNode = formalParams[0]
  if retTypeNode.kind == nnkEmpty:
    error(
      "ffiCtor: proc must have an explicit return type Future[Result[LibType, string]]"
    )
  if retTypeNode.kind != nnkBracketExpr or $retTypeNode[0] != "Future":
    error(
      "ffiCtor: return type must be Future[Result[LibType, string]], got: " &
        retTypeNode.repr
    )
  let resultInner = retTypeNode[1]
  if resultInner.kind != nnkBracketExpr or $resultInner[0] != "Result":
    error(
      "ffiCtor: return type must be Future[Result[LibType, string]], got: " &
        retTypeNode.repr
    )
  let libTypeName = resultInner[1]

  var paramNames: seq[string] = @[]
  var paramTypes: seq[NimNode] = @[]
  for i in 1 ..< formalParams.len:
    let p = formalParams[i]
    for j in 0 ..< p.len - 2:
      rejectRawPtrType(p[^2], "`.ffiCtor.` proc " & $procName & " parameter " & $p[j])
      paramNames.add($p[j])
      paramTypes.add(p[^2])

  let procNameStr = $procName
  let cleanName =
    if procNameStr.endsWith("*"):
      procNameStr[0 ..^ 2]
    else:
      procNameStr
  let cExportName = camelToSnakeCase(cleanName)
  let reqTypeNameStr = snakeToPascalCase(cleanName) & "CtorReq"
  let reqTypeName = ident(reqTypeNameStr)

  let typeDef = buildCtorRequestType(reqTypeName, paramNames, paramTypes)
  let ffiNewReqProc = buildCtorFFINewReqProc(reqTypeName, paramNames)
  var userProcName = procName
  if procName.kind == nnkPostfix:
    userProcName = procName[1]
  # Nim ctor and C wrapper share the user's name as overloads; the wrapper's `{.exportc.}` keeps the ABI symbol.
  let cExportProcName = userProcName
  let helperProc =
    buildCtorBodyProc(userProcName, paramNames, paramTypes, libTypeName, bodyNode)
  let processProc = buildCtorProcessFFIRequestProc(
    reqTypeName, userProcName, paramNames, paramTypes, libTypeName
  )
  let addToReg = addCtorRequestToRegistry(reqTypeName, libTypeName)

  # C-exported proc: (reqCbor, reqCborLen, callback, userData) -> ctx token, or,
  # in poll mode, (reqCbor, reqCborLen, ctxOut, reqId) -> code. There the token
  # is handed out at once, so the host can poll the context for the constructor's
  # own reply.
  var exportedParams = newSeq[NimNode]()
  when defined(ffiPollMode):
    exportedParams.add(ident("cint"))
    exportedParams.add(newIdentDefs(ident("reqCbor"), nnkPtrTy.newTree(ident("byte"))))
    exportedParams.add(newIdentDefs(ident("reqCborLen"), ident("csize_t")))
    exportedParams.add(
      newIdentDefs(ident("ctxOut"), nnkPtrTy.newTree(ident("FFICtxToken")))
    )
    exportedParams.add(newIdentDefs(ident("reqId"), nnkPtrTy.newTree(ident("uint64"))))
  else:
    exportedParams.add(ident("FFICtxToken"))
    exportedParams.add(newIdentDefs(ident("reqCbor"), nnkPtrTy.newTree(ident("byte"))))
    exportedParams.add(newIdentDefs(ident("reqCborLen"), ident("csize_t")))
    exportedParams.add(newIdentDefs(ident("callback"), ident("FFICallBack")))
    exportedParams.add(newIdentDefs(ident("userData"), ident("pointer")))

  let ffiBody = newStmtList()

  ffiBody.add quote do:
    when declared(initializeLibrary):
      initializeLibrary()

  let ctxSym = genSym(nskLet, "ctx")
  let poolIdent = ident($libTypeName & "FFIPool")

  when defined(ffiPollMode):
    ffiBody.add quote do:
      if ctxOut.isNil() or reqId.isNil():
        setLastError("ctx_out and req_id must not be NULL")
        return RET_ERR
      ctxOut[] = FFICtxToken(nil)
      reqId[] = 0
      let refusal = payloadRefusal(reqCbor, reqCborLen)
      if refusal.code != RET_OK:
        setLastError("ffiCtor: " & refusal.why)
        return refusal.code
      let `ctxSym` = `poolIdent`.createFFIContext().valueOr:
        setLastError("ffiCtor: failed to create FFIContext: " & $error)
        return RET_ERR
      # Handed out before the request runs: the constructor answers on this very
      # context, so the host needs the token to poll for that answer.
      ctxOut[] = `ctxSym`.ffiToken()

    ffiBody.add quote do:
      block:
        let validateRes = cborDecodePtr(
          cast[ptr UncheckedArray[byte]](reqCbor), int(reqCborLen), `reqTypeName`
        )
        if validateRes.isErr():
          discard `poolIdent`.recycleFFIContext(`ctxSym`)
          ctxOut[] = FFICtxToken(nil)
          setLastError("ffiCtor: failed to decode request: " & $validateRes.error)
          return RET_ERR

    let pollReqCall =
      newCall(ident("ffiNewReq"), reqTypeName, ident("reqCbor"), ident("reqCborLen"))
    ffiBody.add quote do:
      let submitRes = ffi_context.submitRequest(
        `ctxSym`, `pollReqCall`, `ctxSym`.currentGeneration(), reqId
      )
      if submitRes != RET_OK:
        # Nothing will answer for this context, so it is not the host's to destroy.
        discard `poolIdent`.recycleFFIContext(`ctxSym`)
        ctxOut[] = FFICtxToken(nil)
        return submitRes
      return RET_OK
  else:
    let replyTo = genSym(nskLet, "replyTo")
    ffiBody.add quote do:
      let `replyTo` = replyTarget(nil, callback, userData)
      if `replyTo`.missing():
        setLastError("callback must not be NULL")
        return FFICtxToken(nil)
      let refusal = payloadRefusal(reqCbor, reqCborLen)
      if refusal.code != RET_OK:
        `replyTo`.refuse("ffiCtor: " & refusal.why)
        return FFICtxToken(nil)
      let `ctxSym` = `poolIdent`.createFFIContext().valueOr:
        `replyTo`.refuse("ffiCtor: failed to create FFIContext: " & $error)
        return FFICtxToken(nil)

    # Early validation: decode the CBOR payload to verify it parses cleanly.
    ffiBody.add quote do:
      block:
        let validateRes = cborDecodePtr(
          cast[ptr UncheckedArray[byte]](reqCbor), int(reqCborLen), `reqTypeName`
        )
        if validateRes.isErr():
          # The slot is already claimed and the caller gets nil, so nobody is left
          # to destroy it. The callback carries the real error; a failure here has
          # no channel left of its own.
          discard `poolIdent`.recycleFFIContext(`ctxSym`)
          `replyTo`.refuse("ffiCtor: failed to decode request: " & $validateRes.error)
          return FFICtxToken(nil)

    let newReqCall = newCall(
      ident("ffiNewReq"),
      reqTypeName,
      ident("callback"),
      ident("userData"),
      ident("reqCbor"),
      ident("reqCborLen"),
    )

    let sendCall =
      newCall(newDotExpr(ctxSym, ident("sendRequestToFFIThread")), newReqCall)

    let sendResIdent = genSym(nskLet, "sendRes")
    ffiBody.add quote do:
      let `sendResIdent` =
        try:
          `sendCall`
        except Exception as exc:
          Result[void, string].err("sendRequestToFFIThread exception: " & exc.msg)
      if `sendResIdent`.isErr():
        discard `poolIdent`.recycleFFIContext(`ctxSym`)
        `replyTo`.refuse("ffiCtor: failed to send request: " & $`sendResIdent`.error)
        return FFICtxToken(nil)

    ffiBody.add quote do:
      return `ctxSym`.ffiToken()

  let ffiProc = newProc(
    name = postfix(cExportProcName, "*"),
    params = exportedParams,
    body = ffiBody,
    pragmas = newTree(
      nnkPragma,
      ident("dynlib"),
      newTree(nnkExprColonExpr, ident("exportc"), newStrLitNode(cExportName)),
      ident("cdecl"),
      newTree(nnkExprColonExpr, ident("raises"), newTree(nnkBracket)),
    ),
  )

  block:
    var ctorExtraParams: seq[FFIParamMeta] = @[]
    for i in 0 ..< paramNames.len:
      let ptype = paramTypes[i]
      let isPointer = isPtr(ptype)
      let tn =
        if isPointer:
          nimTypeNameRepr(ptype[0])
        else:
          nimTypeNameRepr(ptype)
      ctorExtraParams.add(
        FFIParamMeta(name: paramNames[i], typeName: tn, isPtr: isPointer)
      )
    addFFIProc(
      FFIProcMeta(
        procName: cExportName,
        libName: currentLibName(),
        kind: FFIKind.CTOR,
        libTypeName: $libTypeName,
        extraParams: ctorExtraParams,
        returnTypeName: $libTypeName,
        returnIsPtr: false,
        doc: extractDocComment(prc),
      )
    )

  let poolDecl = quote:
    when not declared(`poolIdent`):
      var `poolIdent`: FFIContextPool[`libTypeName`]

  let stmts = newStmtList(
    typeDef, ffiNewReqProc, helperProc, processProc, addToReg, poolDecl, ffiProc
  )

  when defined(ffiDumpMacros):
    echo stmts.repr
  return stmts

proc buildFFIDtorProc(prc: NimNode): NimNode {.compileTime.} =
  ## Emits the C-exported FFIContext destructor. `{.ffi.}` and `{.ffiDtor.}`
  ## share it.
  let procName = prc[0]
  let formalParams = prc[3]
  let bodyNode = prc[^1]

  if formalParams.len < 2:
    error("ffiDtor: proc must have exactly one parameter (w: LibType)")

  let libParamName = formalParams[1][0]
  let libTypeName = formalParams[1][1]

  # A dtor is sync (no return) or async (`Future[void]`); reject anything else.
  let retTypeNode = formalParams[0]
  let retIsFutureVoid =
    retTypeNode.kind == nnkBracketExpr and $retTypeNode[0] == "Future" and
    retTypeNode.len == 2 and $retTypeNode[1] == "void"
  if retTypeNode.kind != nnkEmpty and not retIsFutureVoid:
    error(
      "ffiDtor: proc must return nothing (sync) or Future[void] (async), got: " &
        retTypeNode.repr
    )

  let procNameStr = block:
    let raw = $procName
    if raw.endsWith("*"):
      raw[0 ..^ 2]
    else:
      raw
  let cExportName = camelToSnakeCase(procNameStr)
  # The dtor only emits a C wrapper and uses the user's name directly (no Nim-facing helper to overload against).
  var cExportProcName = procName
  if procName.kind == nnkPostfix:
    cExportProcName = procName[1]

  let destroyResIdent = genSym(nskLet, "destroyRes")

  let ffiBody = newStmtList()

  ffiBody.add quote do:
    when declared(initializeLibrary):
      initializeLibrary()

  let poolIdent = ident($libTypeName & "FFIPool")
  let ctxSym = genSym(nskLet, "ctx")
  when defined(ffiPollMode):
    ffiBody.add quote do:
      let `ctxSym` = `poolIdent`.resolveCtx(ctx)
      # A context whose ctor has not run yet, or failed, is still a claimed slot:
      # the host got its token from the create call, and this is the only way to
      # give it back.
      if `ctxSym`.isNil():
        setLastError("ctx is not a valid FFI context")
        return RET_INVALID_CTX
  else:
    ffiBody.add quote do:
      let `ctxSym` = `poolIdent`.resolveCtx(ctx)
      if `ctxSym`.isNil() or `ctxSym`[].myLib.isNil:
        return RET_ERR

  let isNoop =
    bodyNode.kind == nnkEmpty or (
      bodyNode.kind == nnkStmtList and bodyNode.len == 1 and
      bodyNode[0].kind == nnkDiscardStmt
    )

  # Lift the body into an async `ffiTeardownHook` the FFI thread awaits at shutdown; the C wrapper no longer runs the body.
  let teardownImplName = genSym(nskProc, "ffiTeardownImpl")
  let teardownRegistration =
    if isNoop:
      newEmptyNode()
    else:
      quote:
        proc `teardownImplName`(lib: ptr `libTypeName`): Future[void] {.async.} =
          let `libParamName` = lib[]
          `bodyNode`

        ffiTeardownHook[`libTypeName`]() = `teardownImplName`

  ffiBody.add quote do:
    let `destroyResIdent` = `poolIdent`.recycleFFIContext(`ctxSym`)
    if `destroyResIdent`.isErr():
      when defined(ffiPollMode):
        setLastError($`destroyResIdent`.error)
      return RET_ERR

  ffiBody.add quote do:
    return RET_OK

  let ffiProc = newProc(
    name = postfix(cExportProcName, "*"),
    params = @[ident("cint"), newIdentDefs(ident("ctx"), ident("FFICtxToken"))],
    body = ffiBody,
    pragmas = newTree(
      nnkPragma,
      ident("dynlib"),
      newTree(nnkExprColonExpr, ident("exportc"), newStrLitNode(cExportName)),
      ident("cdecl"),
      newTree(nnkExprColonExpr, ident("raises"), newTree(nnkBracket)),
    ),
  )

  addFFIProc(
    FFIProcMeta(
      procName: cExportName,
      libName: currentLibName(),
      kind: FFIKind.DTOR,
      libTypeName: $libTypeName,
      extraParams: @[],
      returnTypeName: "",
      returnIsPtr: false,
      doc: extractDocComment(prc),
    )
  )

  let poolDecl = quote:
    when not declared(`poolIdent`):
      var `poolIdent`: FFIContextPool[`libTypeName`]

  let stmts = newStmtList(teardownRegistration, poolDecl, ffiProc)

  when defined(ffiDumpMacros):
    echo stmts.repr
  return stmts

macro ffiDtor*(args: varargs[untyped]): untyped =
  ## C-exported FFIContext destructor. Sync (no return) or async (`Future[void]`);
  ## a non-empty body becomes an async `ffiTeardownHook` the FFI thread awaits on
  ## the recycle and the shutdown path. The wrapper blocks its caller until the
  ## body finishes, up to `RecycleWaitTimeout` (15 s by default). Keep the body
  ## cancellable: one that ignores `TeardownTimeout` holds the recycle. RET_ERR
  ## on null/invalid ctx, and at once from a callback of the same ctx: a callback
  ## must not destroy its own context. `{.ffi.}` reaches the same path from the
  ## shape alone.
  requireBeforeGenBindings("`.ffiDtor.`")
  requireLibraryDeclared("`.ffiDtor.`")
  let prc = args[^1]
  rejectPragmaArgs(args[0 ..^ 2], "`.ffiDtor.`")
  assertFFIPath(prc, fpDtor)
  return buildFFIDtorProc(prc)

proc buildFFIEventProc(prc: NimNode, leading: seq[NimNode]): NimNode {.compileTime.} =
  ## Emits the event dispatcher. `{.ffi.}` and `{.ffiEvent.}` share it.
  ## One parameter rides the wire directly (a scalar, or an existing `{.ffi.}`
  ## object). Two or more are bundled into a synthesised, registered envelope
  ## object named `<WireNamePascalCase>Payload` whose fields are the parameters,
  ## so the foreign side still decodes one typed value.
  let procName = prc[0]
  var userProcName = procName
  if procName.kind == nnkPostfix:
    userProcName = procName[1]

  let (wireName, consumed) = resolveWireName(leading, userProcName, "`.ffiEvent.`")
  rejectPragmaArgs(leading[consumed ..^ 1], "`.ffiEvent.`")

  let formalParams = prc[3]

  if formalParams.len < 2:
    error("ffiEvent requires at least one parameter")

  # Flatten the parameter list (a grouped `a, b: T` expands to one entry each).
  var paramNames: seq[NimNode] = @[]
  var paramTypes: seq[NimNode] = @[]
  for i in 1 ..< formalParams.len:
    let p = formalParams[i]
    for j in 0 ..< p.len - 2:
      rejectRawPtrType(
        p[^2], "`.ffiEvent.` proc " & $userProcName & " parameter " & $p[j]
      )
      paramNames.add(p[j])
      paramTypes.add(p[^2])

  let wireNameLit = newStrLitNode(wireName)
  let resultStmts = newStmtList()

  var payloadTypeNameStr: string
  var dispatchPayload: NimNode

  if paramNames.len == 1:
    let payloadTypeNode = paramTypes[0]
    payloadTypeNameStr =
      if payloadTypeNode.kind == nnkIdent:
        $payloadTypeNode
      else:
        payloadTypeNode.repr
    dispatchPayload = paramNames[0]
  else:
    # Synthesise + register an envelope object, then dispatch an instance built
    # from the parameters.
    let payloadType = ident(snakeToPascalCase(wireName) & "Payload")
    payloadTypeNameStr = $payloadType

    var paramNameStrs: seq[string] = @[]
    for n in paramNames:
      paramNameStrs.add($n)
    let typeSection = buildCtorRequestType(payloadType, paramNameStrs, paramTypes)
    discard registerFFITypeInfo(typeSection[0])
    resultStmts.add(typeSection)

    let envelope = nnkObjConstr.newTree(payloadType)
    for i in 0 ..< paramNames.len:
      # `cstring` rides as `string` in the envelope (per storageType).
      let value =
        if paramTypes[i].kind == nnkIdent and $paramTypes[i] == "cstring":
          newCall(ident("$"), paramNames[i])
        else:
          paramNames[i]
      envelope.add(nnkExprColonExpr.newTree(paramNames[i], value))
    dispatchPayload = envelope

  let dispatchBody =
    newStmtList(newCall(ident("dispatchFFIEventCbor"), wireNameLit, dispatchPayload))

  var newParams = newSeq[NimNode]()
  newParams.add(formalParams[0])
  for i in 1 ..< formalParams.len:
    newParams.add(formalParams[i])

  let pragmas =
    if prc.len >= 5 and prc[4].kind != nnkEmpty:
      prc[4]
    else:
      newEmptyNode()

  let generated = newProc(
    name = procName,
    params = newParams,
    body = dispatchBody,
    procType = prc.kind,
    pragmas = pragmas,
  )
  resultStmts.add(generated)

  claimNameId(wireName, nkEvent)
  addFFIEvent(
    FFIEventMeta(
      wireName: wireName,
      nimProcName: $userProcName,
      libName: currentLibName(),
      payloadTypeName: payloadTypeNameStr,
      doc: extractDocComment(prc),
    )
  )

  when defined(ffiDumpMacros):
    echo resultStmts.repr
  return resultStmts

macro ffiEvent*(args: varargs[untyped]): untyped =
  ## Declares a library-initiated event: the empty-bodied proc is filled with a
  ## `dispatchFFIEventCbor` call. Wire name defaults to `camelToSnakeCase` of the
  ## proc name (a string literal overrides it) and is the cross-binding source of truth.
  ## `{.ffi.}` reaches the same path from the shape alone.
  requireBeforeGenBindings("`.ffiEvent.`")
  requireLibraryDeclared("`.ffiEvent.`")
  if args.len < 1:
    error("ffiEvent must be applied to a proc declaration")

  let prc = args[^1]
  if prc.kind notin {nnkProcDef, nnkFuncDef}:
    error("ffiEvent must be applied to a proc declaration")
  assertFFIPath(prc, fpEvent)
  return buildFFIEventProc(prc, args[0 ..^ 2])

proc skipDocstring(body: NimNode): seq[NimNode] {.compileTime.} =
  ## The statements of `body`, without its `##` doc comments.
  if body.kind == nnkEmpty:
    return @[]
  if body.kind != nnkStmtList:
    return @[body]
  var stmts: seq[NimNode] = @[]
  for child in body:
    if child.kind != nnkCommentStmt:
      stmts.add(child)
  return stmts

type ReversePragmaArgs = object
  wireName: string
  timeoutNode: NimNode
  timeoutMs: int

proc cdeclExportPragma(name: string): NimNode {.compileTime.} =
  return newTree(
    nnkPragma,
    ident("dynlib"),
    newTree(nnkExprColonExpr, ident("exportc"), newStrLitNode(name)),
    ident("cdecl"),
    newTree(nnkExprColonExpr, ident("raises"), newTree(nnkBracket)),
  )

proc resolveReversePragmaArgs(
    leading: seq[NimNode], userProcName: NimNode
): ReversePragmaArgs {.compileTime.} =
  ## Parses the optional wire-name literal and `timeout = <ms>`.
  const where = "`.ffiReverse.`"
  let (wireName, consumed) = resolveWireName(leading, userProcName, where)
  var rest = leading[consumed ..^ 1]
  let timeoutOpt = rest.takeOption("timeout", where)
  if rest.len > 0:
    error(
      where & ": unsupported argument " & rest[0].repr &
        "; expected an optional wire-name string literal and/or `timeout = <ms>`"
    )
  if timeoutOpt.isNone():
    return ReversePragmaArgs(
      wireName: wireName, timeoutNode: ident("ReverseCallTimeoutMs"), timeoutMs: 0
    )
  let timeoutMs = intLitValue(timeoutOpt.get(), where, "timeout")
  # 0 would fail every call at once: the deadline is the whole wait.
  if timeoutMs <= 0:
    error(where & ": `timeout` must be a positive number of ms, got: " & $timeoutMs)
  return ReversePragmaArgs(
    wireName: wireName, timeoutNode: timeoutOpt.get(), timeoutMs: timeoutMs
  )

proc buildFFIReverseProc(prc: NimNode, leading: seq[NimNode]): NimNode {.compileTime.} =
  ## Emits the async caller stub and the `<lib>_set_<wire>_impl` export.
  let procName = prc[0]
  var userProcName = procName
  if procName.kind == nnkPostfix:
    userProcName = procName[1]

  let pragmaArgs = resolveReversePragmaArgs(leading, userProcName)
  let wireName = pragmaArgs.wireName
  let timeoutNode = pragmaArgs.timeoutNode

  if prc.body.skipDocstring().len > 0:
    error(
      "`.ffiReverse.` proc " & $userProcName &
        " must have no body: the host registers the implementation at runtime via " &
        currentLibName() & "_set_" & wireName & "_impl"
    )

  let formalParams = prc[3]
  let ret = formalParams[0]
  var replyType: NimNode = nil
  if ret.kind == nnkBracketExpr and ret.len == 2 and ret[0].kind == nnkIdent and
      $ret[0] == "Future" and ret[1].kind == nnkBracketExpr and ret[1].len == 3 and
      $ret[1][0] == "Result" and ret[1][2].kind == nnkIdent and $ret[1][2] == "string":
    replyType = ret[1][1]
  else:
    error(
      "`.ffiReverse.` proc " & $userProcName &
        " must return Future[Result[T, string]] (T may be void)"
    )

  # Flatten the parameter list (a grouped `a, b: T` expands to one entry each).
  var paramNames: seq[NimNode] = @[]
  var paramTypes: seq[NimNode] = @[]
  for i in 1 ..< formalParams.len:
    let p = formalParams[i]
    for j in 0 ..< p.len - 2:
      rejectRawPtrType(
        p[^2], "`.ffiReverse.` proc " & $userProcName & " parameter " & $p[j]
      )
      if isHandleType(p[^2]):
        error(
          "`.ffiReverse.` proc " & $userProcName & " parameter " & $p[j] &
            ": an {.ffiHandle.} type cannot cross to the host in a reverse call"
        )
      paramNames.add(p[j])
      paramTypes.add(p[^2])

  let resultStmts = newStmtList()
  let wireNameLit = newStrLitNode(wireName)
  # The registry slot of this proc: its index among the library's reverse procs.
  var implId = 0
  for r in ffiReverseRegistry():
    if r.libName == currentLibName():
      if r.wireName == wireName:
        error(
          "`.ffiReverse.` proc " & $userProcName & ": wire name '" & wireName &
            "' is already used by " & r.nimProcName & "; each needs its own " &
            currentLibName() & "_set_<wire>_impl"
        )
      implId.inc()
  let implIdLit = newLit(implId)

  var paramMetas: seq[FFIParamMeta] = @[]
  for i in 0 ..< paramNames.len:
    paramMetas.add(
      FFIParamMeta(name: $paramNames[i], typeName: nimTypeNameRepr(paramTypes[i]))
    )

  var argsTypeName = ""
  var encodeExpr: NimNode
  if paramNames.len == 0:
    # An empty CBOR map: the args stay valid CBOR with nothing to decode.
    encodeExpr = quote:
      @[0xa0'u8]
  elif paramNames.len == 1:
    argsTypeName = nimTypeNameRepr(paramTypes[0])
    let p0 = paramNames[0]
    if paramTypes[0].kind == nnkIdent and $paramTypes[0] == "cstring":
      encodeExpr = quote:
        cborEncode($`p0`)
    else:
      encodeExpr = quote:
        cborEncode(`p0`)
  else:
    let argsType = ident(snakeToPascalCase(wireName) & "Args")
    argsTypeName = $argsType
    var paramNameStrs: seq[string] = @[]
    for n in paramNames:
      paramNameStrs.add($n)
    let typeSection = buildReqTypeFromFields(argsType, paramNameStrs, paramTypes)
    registerFFITypeMeta(typeSection[0])
    resultStmts.add(typeSection)
    let envelope = nnkObjConstr.newTree(argsType)
    for i in 0 ..< paramNames.len:
      # `cstring` rides as `string` in the envelope (per storageType).
      let value =
        if paramTypes[i].kind == nnkIdent and $paramTypes[i] == "cstring":
          newCall(ident("$"), paramNames[i])
        else:
          paramNames[i]
      envelope.add(nnkExprColonExpr.newTree(paramNames[i], value))
    encodeExpr = quote:
      cborEncode(`envelope`)

  let rawResIdent = genSym(nskLet, "rawRes")
  let stubBody = newStmtList()
  stubBody.add quote do:
    let `rawResIdent` =
      await ffiReverseCall(`implIdLit`, `wireNameLit`, `encodeExpr`, `timeoutNode`)
    if `rawResIdent`.isErr():
      return err("reverse call failed: " & `rawResIdent`.error)
  if replyType.kind == nnkIdent and $replyType == "void":
    stubBody.add quote do:
      return ok()
  else:
    let decodedIdent = genSym(nskLet, "decodedReply")
    stubBody.add quote do:
      let `decodedIdent` = cborDecode(`rawResIdent`.value, `replyType`).valueOr:
        return err("reverse reply decode failed for: " & `wireNameLit` & ": " & $error)
      return ok(`decodedIdent`)

  var stubPragmas = nnkPragma.newTree()
  if prc.len >= 5 and prc[4].kind == nnkPragma:
    for p in prc[4]:
      stubPragmas.add(p)
  stubPragmas.add(ident("async"))

  var newParams = newSeq[NimNode]()
  for i in 0 ..< formalParams.len:
    newParams.add(formalParams[i])

  resultStmts.add(
    newProc(
      name = procName,
      params = newParams,
      body = stubBody,
      procType = prc.kind,
      pragmas = stubPragmas,
    )
  )

  let setImplName = currentLibName() & "_set_" & wireName & "_impl"
  let poolIdent = ident(currentLibType & "FFIPool")
  let ctxIdent = ident("ctx")
  let regResIdent = genSym(nskLet, "regRes")
  # The params are spliced into the body as the same idents. A bare name in
  # `quote` is bound to what this module sees, and it imports chronos: `release`
  # became chronos' AsyncLock/AsyncSemaphore overloads, and with the proc in
  # another module than declareLibrary it no longer resolved to the param.
  let tokenParam = ident("ctxToken")
  let implParam = ident("impl")
  let userDataParam = ident("userData")
  let releaseParam = ident("release")
  let setBody = quote:
    when declared(initializeLibrary):
      initializeLibrary()
    let `ctxIdent` = `poolIdent`.resolveCtx(`tokenParam`)
    if `ctxIdent`.isNil():
      return RET_INVALID_CTX
    if `implParam`.isNil():
      `ctxIdent`[].reverse.unregisterImpl(`implIdLit`)
      return RET_OK
    # Refused: `userData` stays the caller's and `release` is never called for it.
    let `regResIdent` = `ctxIdent`[].reverse.registerImpl(
      `implIdLit`, `implParam`, `userDataParam`, `releaseParam`
    )
    if `regResIdent`.isErr():
      return `regResIdent`.error.toRetCode()
    return RET_OK

  resultStmts.add(
    newProc(
      name = postfix(ident(setImplName), "*"),
      params = @[
        ident("cint"),
        newIdentDefs(tokenParam, ident("FFICtxToken")),
        newIdentDefs(implParam, ident("FFIReverseImpl")),
        newIdentDefs(userDataParam, ident("pointer")),
        newIdentDefs(releaseParam, ident("FFIReverseRelease")),
      ],
      body = setBody,
      pragmas = cdeclExportPragma(setImplName),
    )
  )

  addFFIReverse(
    FFIReverseMeta(
      wireName: wireName,
      nimProcName: $userProcName,
      libName: currentLibName(),
      params: paramMetas,
      argsTypeName: argsTypeName,
      replyTypeName:
        if replyType.kind == nnkIdent and $replyType == "void":
          ""
        else:
          nimTypeNameRepr(replyType),
      timeoutMs: pragmaArgs.timeoutMs,
      doc: extractDocComment(prc),
    )
  )

  when defined(ffiDumpMacros):
    echo resultStmts.repr
  return resultStmts

when defined(ffiPollMode):
  proc registerPollReverse(
      prc, userProcName: NimNode, wireName: string, timeoutMs: int
  ) {.compileTime.} =
    ## What a generator needs to type the host's side of a poll-mode reverse call: the
    ## call, and the named map its arguments ride in (`<Name>HostCall`, as the macro writes it).
    var paramMetas: seq[FFIParamMeta] = @[]
    var fieldMetas: seq[FFIFieldMeta] = @[]
    for (name, typ) in reverseParams(prc):
      let typeName = nimTypeNameRepr(typ)
      paramMetas.add(FFIParamMeta(name: $name, typeName: typeName))
      fieldMetas.add(FFIFieldMeta(name: $name, typeName: typeName))
    var argsTypeName = ""
    if paramMetas.len > 0:
      argsTypeName = reverseArgsTypeName($userProcName)
      addFFIType(FFITypeMeta(name: argsTypeName, fields: fieldMetas))
    let replyType = reverseReplyType(prc)
    addFFIReverse(
      FFIReverseMeta(
        wireName: wireName,
        nimProcName: $userProcName,
        libName: currentLibName(),
        params: paramMetas,
        argsTypeName: argsTypeName,
        replyTypeName:
          if replyType.kind == nnkIdent and $replyType == "void":
            ""
          else:
            nimTypeNameRepr(replyType),
        timeoutMs: timeoutMs,
        doc: extractDocComment(prc),
      )
    )

macro ffiReverse*(args: varargs[untyped]): untyped =
  ## Declares a bodyless proc that the host implements at runtime.
  requireBeforeGenBindings("`.ffiReverse.`")
  requireLibraryDeclared("`.ffiReverse.`")
  if args.len < 1:
    error("ffiReverse must be applied to a proc declaration")
  let prc = args[^1]
  if prc.kind notin {nnkProcDef, nnkFuncDef}:
    error("ffiReverse must be applied to a proc declaration")
  when defined(ffiPollMode):
    # The host polls for the question instead of registering a callback.
    var userProcName = prc[0]
    if userProcName.kind == nnkPostfix:
      userProcName = userProcName[1]
    let pragmaArgs = resolveReversePragmaArgs(args[0 ..^ 2], userProcName)
    for (name, typ) in reverseParams(prc):
      let where = "`.ffiReverse.` proc " & $userProcName & " parameter " & $name
      rejectRawPtrType(typ, where)
      if isHandleType(typ):
        error(
          where & ": an {.ffiHandle.} type cannot cross to the host in a reverse call"
        )
    let pollStmts =
      buildPollFFIReverseProc(prc, pragmaArgs.wireName, pragmaArgs.timeoutNode)
    registerPollReverse(prc, userProcName, pragmaArgs.wireName, pragmaArgs.timeoutMs)
    return pollStmts
  else:
    return buildFFIReverseProc(prc, args[0 ..^ 2])

proc reverseImplId(wire: string): int {.compileTime.} =
  ## The impl id `buildFFIReverseProc` gave the library's `{.ffiReverse.}` proc
  ## with this wire name: its index among the library's reverse procs.
  var implId = 0
  for r in ffiReverseRegistry():
    if r.libName == currentLibName():
      if r.wireName == wire:
        return implId
      implId.inc()
  error(
    "no `.ffiReverse.` proc of " & currentLibName() & " has the wire name '" & wire &
      "' (declare the proc before checking it)"
  )

macro ffiReverseImplemented*(wire: static string): untyped =
  ## FFI thread only: `Result[bool, string]`, whether the host registered an
  ## impl for `wire` on this context; an error off an FFI thread. An unknown
  ## wire is a compile error.
  return newCall(ident("ffiReverseImplementedId"), newLit(reverseImplId(wire)))

macro ffiReverseMissing*(wires: static openArray[string]): untyped =
  ## FFI thread only: `Result[seq[string], string]`, the wires of `wires` the
  ## host has not implemented, in order; empty when the interface is fulfilled.
  ## Lets a library reject an unfulfilled interface up front instead of on its
  ## first call. Meaningful only in a request the host sends after registering
  ## its impls, never in the `{.ffiCtor.}`. An error off an FFI thread; an
  ## unknown wire is a compile error.
  var pairs = nnkBracket.newTree()
  for w in wires:
    pairs.add(
      nnkTupleConstr.newTree(
        nnkExprColonExpr.newTree(ident("wire"), newLit(w)),
        nnkExprColonExpr.newTree(ident("implId"), newLit(reverseImplId(w))),
      )
    )
  return newCall(ident("ffiReverseMissingIds"), pairs)

proc buildFFIReverseEventProc(
    prc: NimNode, leading: seq[NimNode]
): NimNode {.compileTime.} =
  ## Emits the user proc, its request handler and the `<lib>_emit_<wire>` export.
  let procName = prc[0]
  var userProcName = procName
  if procName.kind == nnkPostfix:
    userProcName = procName[1]

  let (wireName, consumed) =
    resolveWireName(leading, userProcName, "`.ffiReverseEvent.`")
  rejectPragmaArgs(leading[consumed ..^ 1], "`.ffiReverseEvent.`")

  let formalParams = prc[3]
  if formalParams[0].kind != nnkEmpty:
    error(
      "`.ffiReverseEvent.` proc " & $userProcName & " must not declare a return type"
    )
  if prc.body.skipDocstring().len == 0:
    error(
      "`.ffiReverseEvent.` proc " & $userProcName &
        " needs a body: it is the handler the host-emitted event runs on the " &
        "FFI processing thread"
    )

  var paramNames: seq[NimNode] = @[]
  var paramTypes: seq[NimNode] = @[]
  for i in 1 ..< formalParams.len:
    let p = formalParams[i]
    for j in 0 ..< p.len - 2:
      rejectRawPtrType(
        p[^2], "`.ffiReverseEvent.` proc " & $userProcName & " parameter " & $p[j]
      )
      paramNames.add(p[j])
      paramTypes.add(p[^2])

  let resultStmts = newStmtList()
  resultStmts.add(prc.copyNimTree())

  let reqType = ident(snakeToPascalCase(wireName) & "Req")

  # Codegen metadata only; registerReqFFI below emits the actual Req type.
  var paramNameStrs: seq[string] = @[]
  var paramMetas: seq[FFIParamMeta] = @[]
  for i in 0 ..< paramNames.len:
    paramNameStrs.add($paramNames[i])
    paramMetas.add(
      FFIParamMeta(name: $paramNames[i], typeName: nimTypeNameRepr(paramTypes[i]))
    )
  let metaTypeSection = buildReqTypeFromFields(reqType, paramNameStrs, paramTypes)
  registerFFITypeMeta(metaTypeSection[0])

  var lambdaParams = newSeq[NimNode]()
  lambdaParams.add(
    nnkBracketExpr.newTree(
      ident("Future"),
      nnkBracketExpr.newTree(ident("Result"), ident("void"), ident("string")),
    )
  )
  for i in 0 ..< paramNames.len:
    lambdaParams.add(newIdentDefs(paramNames[i], paramTypes[i]))

  let callUser = newCall(userProcName)
  for n in paramNames:
    callUser.add(n)
  let lambdaBody = newStmtList()
  lambdaBody.add(callUser)
  lambdaBody.add quote do:
    return ok()
  let lambdaNode = newProc(
    name = newEmptyNode(),
    params = lambdaParams,
    body = lambdaBody,
    procType = nnkLambda,
    pragmas = nnkPragma.newTree(ident("async")),
  )

  let ctxHandlerName = ident("ffiCtxHandler")
  let libTypeIdent = ident(currentLibType)
  let ptrFFICtx =
    nnkPtrTy.newTree(nnkBracketExpr.newTree(ident("FFIContext"), libTypeIdent))
  resultStmts.add quote do:
    registerReqFFI(`reqType`, `ctxHandlerName`: `ptrFFICtx`):
      `lambdaNode`

  # The return code reports the enqueue, never the handler.
  let emitName = currentLibName() & "_emit_" & wireName
  let poolIdent = ident(currentLibType & "FFIPool")
  let ctxIdent = ident("ctx")
  let ctxGenIdent = ident("ctxGen")
  let reqNameLit = newLit($reqType)
  let reqPtrIdent = genSym(nskLet, "reqPtr")
  let emitBody = quote:
    when declared(initializeLibrary):
      initializeLibrary()
    let `ctxIdent` = `poolIdent`.resolveCtx(ctxToken)
    if `ctxIdent`.isNil():
      return RET_INVALID_CTX
    if payloadTooLarge(payloadLen):
      return RET_TOO_LARGE
    if payloadCbor.isNil() and payloadLen > 0:
      return RET_INVALID_ARGUMENT
    let `ctxGenIdent` = ctxToken.tokenGeneration()
    let `reqPtrIdent` = FFIThreadRequest.initFromPtr(
      ffiNoopCallback, nil, cstring(`reqNameLit`), payloadCbor, int(payloadLen)
    )
    if `reqPtrIdent`.isNil():
      return RET_OUT_OF_MEMORY
    # A refusal has already set lastError (`sendRequestToFFIThread`).
    try:
      if ffi_context
          .sendRequestToFFIThread(`ctxIdent`, `reqPtrIdent`, `ctxGenIdent`)
          .isErr():
        return RET_ERR
    except Exception as e:
      setLastError(e.msg)
      return RET_ERR
    return RET_OK

  resultStmts.add(
    newProc(
      name = postfix(ident(emitName), "*"),
      params = @[
        ident("cint"),
        newIdentDefs(ident("ctxToken"), ident("FFICtxToken")),
        newIdentDefs(ident("payloadCbor"), nnkPtrTy.newTree(ident("byte"))),
        newIdentDefs(ident("payloadLen"), ident("csize_t")),
      ],
      body = emitBody,
      pragmas = cdeclExportPragma(emitName),
    )
  )

  addFFIReverseEvent(
    FFIReverseEventMeta(
      wireName: wireName,
      nimProcName: $userProcName,
      libName: currentLibName(),
      reqTypeName: $reqType,
      params: paramMetas,
      doc: extractDocComment(prc),
    )
  )

  when defined(ffiDumpMacros):
    echo resultStmts.repr
  return resultStmts

macro ffiReverseEvent*(args: varargs[untyped]): untyped =
  ## Declares a host-emitted event whose body runs on the FFI processing thread.
  requireBeforeGenBindings("`.ffiReverseEvent.`")
  requireLibraryDeclared("`.ffiReverseEvent.`")
  if args.len < 1:
    error("ffiReverseEvent must be applied to a proc declaration")
  let prc = args[^1]
  if prc.kind notin {nnkProcDef, nnkFuncDef}:
    error("ffiReverseEvent must be applied to a proc declaration")
  return buildFFIReverseEventProc(prc, args[0 ..^ 2])

proc bindingsOutputDir(lang, explicit, projectPath: string): string {.compileTime.} =
  ## Output dir for `lang`; defaults to `<lang>_bindings/` next to the compiled
  ## source. A relative -d:ffiOutputDir resolves against that same directory,
  ## because the compiler's working directory is not a stable base for it.
  if explicit.len == 0:
    return buildPath(projectPath, lang & "_bindings")
  if buildIsAbsolute(explicit):
    return explicit
  return buildPath(projectPath, explicit)

proc bindingsSrcPath(outDir, explicit, projectFull: string): string {.compileTime.} =
  ## Nim source path embedded in build files, relative to `outDir`; defaults to
  ## the compiled file, or an explicit -d:ffiSrcPath override. Derived for
  ## `buildOS`: the build files that carry it run on the build machine.
  if explicit.len > 0:
    explicit
  else:
    buildRelativePath(projectFull, outDir)

when defined(ffiGenBindings):
  template callbackReverseRegistry(): seq[FFIReverseMeta] =
    ## The generators that only know the callback model's reverse calls are given none
    ## under the poll model, where the C++ generator alone reads them. A template, not
    ## a proc: the registry is read where the generator is called.
    when defined(ffiPollMode):
      newSeq[FFIReverseMeta]()
    else:
      ffiReverseRegistry()

  template callbackTypeRegistry(): seq[FFITypeMeta] =
    ## The same generators' types: without a poll-mode reverse call, the map its
    ## arguments ride in would be a struct nothing uses.
    when defined(ffiPollMode):
      block:
        var argsTypes: seq[string] = @[]
        for r in ffiReverseRegistry():
          argsTypes.add(r.argsTypeName)
        var types: seq[FFITypeMeta] = @[]
        for t in ffiTypeRegistry():
          if t.name notin argsTypes:
            types.add(t)
        types
    else:
      ffiTypeRegistry()

  proc emitBindingsFor(
      lang: string, genProcs: seq[FFIProcMeta], libName, outDir, srcRel: string
  ) {.compileTime.} =
    ## Route one language token to its generator; unknown tokens error.
    case lang
    of "rust":
      generateRustCrate(
        genProcs,
        callbackTypeRegistry(),
        libName,
        outDir,
        srcRel,
        ffiEventRegistry(),
        ffiConstRegistry(),
        callbackReverseRegistry(),
        ffiReverseEventRegistry(),
      )
    of "cpp", "c++":
      generateCppBindings(
        genProcs,
        ffiTypeRegistry(),
        libName,
        outDir,
        srcRel,
        ffiEventRegistry(),
        ffiConstRegistry(),
        ffiReverseRegistry(),
        ffiReverseEventRegistry(),
      )
    of "c":
      generateCBindings(
        genProcs,
        callbackTypeRegistry(),
        libName,
        outDir,
        srcRel,
        ffiEventRegistry(),
        ffiConstRegistry(),
        callbackReverseRegistry(),
        ffiReverseEventRegistry(),
      )
    of "cddl":
      generateCddlBindings(genProcs, ffiTypeRegistry(), libName, outDir, srcRel)
    else:
      error(
        "genBindings: unknown targetLang '" & lang &
          "'. Use 'rust', 'cpp', 'c', or 'cddl'."
      )

macro genBindingsAt*(
    outputDir, nimSrcRelPath, projectPath, projectFull: static[string]
): untyped =
  markGenBindingsEmitted()

  # A ctor allocates a context; without a dtor the caller has no way to release
  # the underlying Nim library object, so require the pair (issue #3).
  let procs = ffiProcRegistry()
  let classified = classifyProcs(procs)
  if classified.ctors.len > 0 and classified.dtor.isNone():
    error(
      "genBindings: library '" & classified.ctors[0].libName &
        "' declares an {.ffiCtor.} (" & classified.ctors[0].procName &
        ") but no {.ffiDtor.}. Add a `proc <lib>_destroy(x: <LibType>) {.ffiDtor.}` " &
        "so the context it builds can be released."
    )

  when defined(ffiGenBindings):
    if querySetting(SingleValueSetting.command) == "check" and
        not compileOption("experimental", "vmopsDanger"):
      error(
        "genBindings: `nim check` suppresses compile-time filesystem writes. " &
          "Pass `--experimental:vmopsDanger`, or generate bindings with " &
          "`nim c --compileOnly`."
      )
    else:
      let libName = deriveLibName(procs)
      for rawLang in targetLang.split(','):
        let lang = string_helpers.toLower(rawLang.strip())
        if lang.len == 0:
          continue
        let outDir = bindingsOutputDir(lang, outputDir, projectPath)
        emitBindingsFor(
          lang,
          procs,
          libName,
          outDir,
          bindingsSrcPath(outDir, nimSrcRelPath, projectFull),
        )

  newStmtList()

# A template: under `--ic:on` a query inside the macro reads the project of ffi_macro.nim.
template genBindings*(outputDir = ffiOutputDir, nimSrcRelPath = ffiSrcPath) =
  ## Emits binding files from the compile-time FFI registries. MUST be called AFTER
  ## every {.ffi.}/{.ffiCtor.}/{.ffiDtor.} annotation, so place it at the compilation
  ## root's bottom. -d:targetLang picks languages; emission needs -d:ffiGenBindings.

  # `--ic:on` runs sem of each module in a `nim m` child; a sibling of a non-root call loses its annotations.
  when defined(ffiGenBindings) and not isMainModule and
      querySetting(SingleValueSetting.command) == "m":
    {.error: "genBindings() must be called from the compilation root".}
  genBindingsAt(
    outputDir,
    nimSrcRelPath,
    querySetting(SingleValueSetting.projectPath),
    querySetting(SingleValueSetting.projectFull),
  )
