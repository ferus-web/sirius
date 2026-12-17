## Implementation of `Blob`
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)

import components/js/runtime/prelude
import pkg/[chronicles, shakar]

logScope:
  topics = "file_api/blob"

type
  BlobStorageObj* = object
    data*: ptr UncheckedArray[uint8]
    offset*: uint64
    length*: uint64
    mediaType*: string

  BlobStorage* = ptr BlobStorageObj
  Blob* = object

proc sizeGetter(rt: Runtime, this: JSValue): JSValue =
  warn "IMPLEMENTME: Blob.size getter"
  undefined(rt)

proc typeGetter(rt: Runtime, this: JSValue): JSValue =
  warn "IMPLEMENTME: Blob.type getter"
  undefined(rt)

proc newBlob*(rt: Runtime, blobParts: JSValue, options: JSValue): Blob =
  ## https://www.w3.org/TR/FileAPI/#constructorBlob
  Blob()

proc slice(
    rt: Runtime, this: JSValue, start: int64, en: int64, contentType: JSValue
): JSValue =
  warn "IMPLEMENTME: Blob::slice()",
    start = start, en = en, contentType = rt.ToString(contentType)
  undefined(rt)

proc stream(rt: Runtime, this: JSValue): JSValue =
  warn "IMPLEMENTME: Blob::stream()"
  undefined(rt)

proc text(rt: Runtime, this: JSValue): JSValue =
  warn "IMPLEMENTME: Blob::text()"
  undefined(rt)

proc arrayBuffer(rt: Runtime, this: JSValue): JSValue =
  warn "IMPLEMENTME: Blob::arrayBuffer()"
  undefined(rt)

proc textStream(rt: Runtime, this: JSValue): JSValue =
  warn "IMPLEMENTME: Blob::textStream()"
  undefined(rt)

proc bytes(rt: Runtime, this: JSValue): JSValue =
  warn "IMPLEMENTME: Blob::bytes()"
  undefined(rt)

proc generateBindings*(runtime: Runtime) =
  runtime.registerType("Blob", Blob)

  runtime.defineAccessor(
    Blob,
    "size",
    FieldAccessor(
      getter: proc(this: JSValue) =
        ret sizeGetter(rt = runtime, this = this)
    ),
  )
  runtime.defineAccessor(
    Blob,
    "type",
    FieldAccessor(
      getter: proc(this: JSValue) =
        ret typeGetter(rt = runtime, this = this)
    ),
  )

  runtime.definePrototypeFn(
    Blob,
    "slice",
    proc(this: JSValue) =
      let start =
        int64(&getFloat(runtime.ToNumeric(&runtime.argument(1, required = false))))
      let en =
        int64(&getFloat(runtime.ToNumeric(&runtime.argument(2, required = false))))
      let contentType = &runtime.argument(3, required = false)
      ret slice(
        rt = runtime, this = this, start = start, en = en, contentType = contentType
      )
    ,
  )

  runtime.definePrototypeFn(
    Blob,
    "stream",
    proc(this: JSValue) =
      ret stream(rt = runtime, this = this)
    ,
  )

  runtime.definePrototypeFn(
    Blob,
    "text",
    proc(this: JSValue) =
      ret text(rt = runtime, this = this)
    ,
  )

  runtime.definePrototypeFn(
    Blob,
    "arrayBuffer",
    proc(this: JSValue) =
      ret arrayBuffer(rt = runtime, this = this)
    ,
  )

  runtime.definePrototypeFn(
    Blob,
    "textStream",
    proc(this: JSValue) =
      ret textStream(rt = runtime, this = this)
    ,
  )

  runtime.definePrototypeFn(
    Blob,
    "bytes",
    proc(this: JSValue) =
      ret bytes(rt = runtime, this = this)
    ,
  )
