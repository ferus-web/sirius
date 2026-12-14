## Property-related abstract routines
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import std/strformat
import
  components/js/stdlib/errors,
  components/js/runtime/vm/atom,
  components/js/runtime/[atom_helpers, types]
import pkg/[results, shakar]

proc DeletePropertyOrThrow*(rt: Runtime, o: JSValue, p: string) =
  ## 7.3.9 DeletePropertyOrThrow ( O, P )
  ## https://262.ecma-international.org/17.0/index.html#sec-deletepropertyorthrow

  # TODO: Implement these steps.
  # 1. Let success be ? O.[[Delete]](P).
  # 2. If success is false, throw a TypeError exception.
  # 3. Return unused.

  let success = o.deleteProperty(p)
  if !success:
    rt.typeError(&"Cannot delete property: {success.error()}")
    return

proc CreateDataProperty*(o: JSValue, p: string, v: JSValue): bool {.inline.} =
  ## 7.3.5 CreateDataProperty ( O, P, V )
  ## https://262.ecma-international.org/17.0/index.html#sec-createdataproperty

  # 1. Let newDesc be the PropertyDescriptor { [[Value]]: V, [[Writable]]: true, [[Enumerable]]: true, [[Configurable]]: true }.
  # 2. Return ? O.[[DefineOwnProperty]](P, newDesc).
  # TODO: IMPLEMENTME
  o.defineOwnProperty(
    name = p, value = v, writable = true, enumerable = true, configurable = true
  )

  true

proc CreateDataPropertyOrThrow*(rt: Runtime, o: JSValue, p: string, v: JSValue) =
  ## 7.3.6 CreateDataPropertyOrThrow ( O, P, V )
  ## https://262.ecma-international.org/17.0/index.html#sec-createdatapropertyorthrow

  # 1. Let success be ? CreateDataProperty(O, P, V).
  let success = CreateDataProperty(o, p, v)

  # 2. If success is false, throw a TypeError exception.
  if unlikely(not success):
    rt.typeError("Cannot create Data Property")
    return

  # 3. Return unused.
