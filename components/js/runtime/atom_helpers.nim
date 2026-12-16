## Atom (JSValue) functions and helper routines
##
## Copyright (C) 2024-2026 Trayambak Rai (xtrayambak@disroot.org)

import std/[options, tables, hashes]
import components/js/runtime/vm/atom, components/js/runtime/vm/heap/manager
import pkg/[shakar, results]

# TODO: Stop using exceptions here.

type Hidden*[T: ref object | ptr object] = distinct T
  ## Hidden state that you do not wish for JavaScript code to access.

{.push warning[UnreachableCode]: off, inline.}

func isUndefined*(atom: MAtom | JSValue): bool =
  atom.kind == Undefined

func isObject*(atom: JSValue): bool =
  atom.kind == Object

func isNull*(atom: JSValue): bool =
  atom.kind == Null

func isNumber*(atom: JSValue): bool =
  atom.kind == Integer or atom.kind == Float

func isBigInt*(atom: JSValue): bool =
  atom.kind == BigInteger

proc defineOwnProperty*(
    atom: JSValue,
    name: string,
    value: sink JSValue,
    writable, enumerable, configurable: bool,
) =
  if atom.kind != Object:
    raise newException(ValueError, $atom.kind & " does not have field access methods")

  if not atom.objFields.contains(name):
    atom.objValues &= ensureMove(value)
    atom.objFields[name] =
      Property(isAccessor: false, index: cast[uint32](atom.objValues.len) - 1'u32)
  elif not atom.objFields[name].isAccessor:
    atom.objValues[atom.objFields[name].index] = ensureMove(value)
  else:
    raise newException(
      ValueError, "Cannot set field on property '" & name & "' as it is an accessor."
    )

proc `[]=`*(atom: JSValue, name: string, value: sink JSValue) =
  atom.defineOwnProperty(
    name, value, writable = false, enumerable = false, configurable = false
  )

proc deleteProperty*(value: JSValue, name: string): Result[void, string] =
  if value.kind != Object:
    return err("Not an Object")

  if not value.objFields.contains(name):
    return ok() # NOTE: Should this error-out?

  let property = value.objFields[name]
  if not property.isAccessor:
    # TODO: Ideally, we should remove it entirely. But that'd require a lot more housekeeping and rearranging the indices ahead. Do so later.
    discard

  value.objFields.del(name)

  ok()

proc getSimpleProperty*(atom: JSValue, name: string): JSValue =
  ## Simple property access, doesn't resolve getter/setters

  atom.objValues[atom.objFields[name].index]

proc setHiddenField*(atom: JSValue, name: string, value: sink JSValue) =
  if atom.kind != Object:
    raise newException(ValueError, $atom.kind & " does not have field access methods")

  atom.objValues &= ensureMove(value)
  atom.objHiddenFields[name] = cast[uint32](atom.objValues.len) - 1'u32

proc getHiddenField*(atom: JSValue, name: string): Option[JSValue] =
  if atom.kind != Object or name notin atom.objHiddenFields:
    return none(JSValue)

  some(atom.objValues[atom.objHiddenFields[name]])

proc createField*(atom: JSValue, field: string, heap: HeapManager) =
  atom[field] = undefined(heap)

proc contains*(atom: JSValue, name: string): bool =
  atom.objFields.contains(name)

proc tagged*(atom: JSValue, tag: string): Option[JSValue] =
  getHiddenField(atom, tag)

proc tag*(atom: JSValue, tag: string, value: JSValue) =
  atom.setHiddenField(tag, value)

proc isA*[T: object](atom: JSValue, typ: typedesc[T]): bool =
  if atom.kind != Object:
    return false

  let objTypOpt = atom.tagged("bali_object_type")

  if !objTypOpt:
    return false

  if (&objTypOpt).kind != Integer:
    return false

  let objTyp = &getInt(&objTypOpt)

  objTyp == cast[int64](hash($typ))

{.pop.}
