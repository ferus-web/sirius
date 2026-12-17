## MAtoms are a dynamic-ish type used by all of Mirage to pass around values from the emitter to the interpreter, 
## to the calling Nim code itself.

import std/[tables, hashes, options]
import pkg/[shakar]
import components/js/runtime/vm/heap/manager
import components/impure/gmp/prelude

type
  MAtomKind* {.size: sizeof(uint8).} = enum
    Null = 0
    String = 1
    Integer = 2
    Boolean = 3
    Object = 4
    Float = 5
    BigInteger = 6
    BytecodeCallable = 7
    NativeCallable = 8
    Undefined = 9

  FieldDescriptor* {.pure, size: sizeof(uint8).} = enum
    Writable = 0
    Enumerable
    Configurable

  Accessor* = object
    getter*, setter*: JSValue

  FieldIndex = uint32
    # If you somehow have more than 2^32 - 1 entries, you should probably never be allowed to touch a computer again.

  Property* = object
    descriptors*: set[FieldDescriptor]
    case isAccessor*: bool
    of true:
      accessor*: Accessor
    of false:
      index*: FieldIndex

  ListObj* = object
    data*: seq[JSValue]

  List* = ptr ListObj
    ## A `List` is basically used to hold multiple `JSValue`(s). It is backed by the runtime heap.

  MAtom* = object
    case kind*: MAtomKind
    of String:
      str*: string
    of Integer:
      integer*: int
    of Boolean:
      state*: bool
    of Object:
      objFields*: Table[string, Property]
      objHiddenFields*: Table[string, FieldIndex]
      objValues*: seq[JSValue]

      prototype*: JSValue
    of Undefined: discard
    of Float:
      floatVal*: float64
    of BigInteger:
      bigint*: BigInt
    of BytecodeCallable:
      clauseName*: string
    of NativeCallable:
      fn*: proc() {.gcsafe.}
    of Null: discard

  JSValue* = ptr MAtom

proc hash*(atom: MAtom): Hash =
  var h: Hash

  h = h !& atom.kind.int

  case atom.kind
  of String:
    h = h !& atom.str.hash()
  of Integer:
    h = h !& atom.integer.hash()
  of Object:
    for k, v in atom.objFields:
      h = h !& k.hash()
      h = h !& v.hash()

    h = h !& atom.objValues.hash()
  of Boolean:
    h = h !& atom.state.hash()
  of Float:
    h = h !& atom.floatVal.hash()
  of NativeCallable:
    h = h !& atom.fn.hash()
  of BytecodeCallable:
    h = h !& atom.clauseName.hash()
  of Null, Undefined:
    discard
  of BigInteger:
    h = h !& cast[Hash](atom.bigint)

  !$h

proc hash*(value: ptr MAtom): Hash {.inline.} =
  hash(value[])

proc crush*(
    atom: MAtom | JSValue, id: string = "", quote: bool = true
): string {.inline.} =
  case atom.kind
  of String:
    if quote:
      result &= '"' & atom.str & '"'
    else:
      result &= atom.str
  of Integer:
    result &= $atom.integer
  of Boolean:
    result &= $atom.state
  of Float:
    result &= $atom.floatVal
  of Null:
    return "NULL"
  of BigInteger:
    return $atom.bigint
  of Object:
    return "Object"
  of BytecodeCallable:
    return "Callable [" & atom.clauseName & ']'
  of NativeCallable:
    return "Native Callable"
  of Undefined:
    return "Undefined"

proc getStr*(atom: MAtom | JSValue): Option[string] {.inline.} =
  if atom.kind == String:
    return some(atom.str)

  none(string)

proc getInt*(atom: MAtom | JSValue): Option[int] {.inline.} =
  if atom.kind == Integer:
    return some(atom.integer)

  none(int)

proc getBool*(atom: MAtom | JSValue): Option[bool] {.inline.} =
  if atom.kind == Boolean:
    return some atom.state

  none(bool)

proc getFloat*(atom: MAtom | JSValue): Option[float64] {.cdecl.} =
  if atom.kind == Float:
    return some atom.floatVal

  none(float64)

proc getNumeric*(atom: MAtom | JSValue): Option[float64] {.inline.} =
  if atom.kind == Integer:
    return some(float(&atom.getInt()))
  elif atom.kind == Float:
    return some(&atom.getFloat())

  none(float64)

proc getNativeCallable*(atom: MAtom | JSValue): Option[proc()] {.inline.} =
  if atom.kind == NativeCallable:
    return some(atom.fn)

  none(proc())

proc newJSValue*(heap: HeapManager, kind: MAtomKind): JSValue =
  ## Allocate a new `JSValue` using Bali's garbage collector.
  ## A `JSValue` is a pointer to an atom.
  assert heap != nil, "CRITICAL: newJSValue() was passed an uninit'd HeapManager!"

  var mem = cast[JSValue](heap.allocate(uint16(sizeof(MAtom))))

  {.cast(uncheckedAssign).}:
    mem[].kind = kind

  ensureMove(mem)

proc atomToJSValue*(heap: HeapManager, atom: MAtom): JSValue =
  var value = newJSValue(heap, atom.kind)

  case atom.kind
  of Null, Undefined:
    discard
  of String:
    value.str = atom.str
  of Integer:
    value.integer = atom.integer
  of Boolean:
    value.state = atom.state
  of Object:
    value.objFields = atom.objFields
    value.objValues = atom.objValues
    value.objHiddenFields = atom.objHiddenFields
      # TODO: this might be dangerous. perhaps we should run `atomToJSValue` on all the objvalues too.
  of Float:
    value.floatval = atom.floatVal
  of BigInteger:
    value.bigint = atom.bigint
  of BytecodeCallable:
    value.clauseName = atom.clauseName
  of NativeCallable:
    value.fn = atom.fn

  move(value)

proc str*(heap: HeapManager, s: string): JSValue {.inline, cdecl.} =
  var mem = newJSValue(heap, String)
  mem.str = s

  mem

func stackStr*(s: string): MAtom =
  ## Allocate a String atom on the stack.
  ## This is used by the parser.
  MAtom(kind: String, str: s)

proc integer*(
    heap: HeapManager, value: int, inRuntime: bool = false
): JSValue {.inline, cdecl.} =
  var mem = newJSValue(heap, Integer)
  mem.integer = value

  ensureMove(mem)

proc integer*(
    heap: HeapManager, value: uint, inRuntime: bool = false
): JSValue {.inline, cdecl.} =
  var mem = newJSValue(heap, Integer)
  mem.integer = int(value)

  ensureMove(mem)

func stackInteger*(value: int): MAtom =
  ## Allocate a Integer atom on the stack.
  ## This is used by the parser.
  MAtom(kind: Integer, integer: value)

func stackInteger*(value: uint): MAtom =
  ## Allocate a Integer atom on the stack.
  ## This is used by the parser.
  MAtom(kind: Integer, integer: int(value))

proc boolean*(
    heap: HeapManager, b: bool, inRuntime: bool = false
): JSValue {.inline, cdecl.} =
  var mem = newJSValue(heap, Boolean)
  mem.state = b

  ensureMove(mem)

proc nativeCallable*(
    heap: HeapManager, fn: proc() {.gcsafe.}
): JSValue {.inline, cdecl.} =
  var mem = newJSValue(heap, NativeCallable)
  mem.fn = fn

  ensureMove(mem)

func stackBoolean*(b: bool): MAtom =
  MAtom(kind: Boolean, state: b)

proc bytecodeCallable*(heap: HeapManager, clause: string): JSValue {.cdecl.} =
  var mem = newJSValue(heap, BytecodeCallable)
  mem.clauseName = clause

  ensureMove(mem)

func stackBytecodeCallable*(clause: string): MAtom =
  MAtom(kind: BytecodeCallable, clauseName: clause)

proc getBytecodeClause*(atom: JSValue): Option[string] =
  if atom.kind == BytecodeCallable:
    return some(atom.clauseName)

  none(string)

proc floating*(heap: HeapManager, value: float64): JSValue {.cdecl.} =
  var mem = newJSValue(heap, Float)
  mem.floatVal = value

  mem

func stackFloating*(value: float64): MAtom =
  MAtom(kind: Float, floatVal: value)

proc undefined*(heap: HeapManager): JSValue {.inline, cdecl.} =
  newJSValue(heap, Undefined)

func stackUndefined*(): MAtom =
  MAtom(kind: Undefined)

proc null*(heap: HeapManager): JSValue {.inline, cdecl.} =
  newJSValue(heap, Null)

func stackNull*(): MAtom =
  MAtom(kind: Null)

proc bigint*(
    heap: HeapManager, value: SomeSignedInt | string
): JSValue {.inline, cdecl.} =
  var mem = newJSValue(heap, BigInteger)
  mem.bigint = initBigInt(value)

  ensureMove(mem)

proc obj*(heap: HeapManager): JSValue {.inline, cdecl.} =
  var mem = newJSValue(heap, Object)
  mem.objFields = initTable[string, Property]()
  mem.objValues = newSeq[JSValue]()

  ensureMove(mem)

proc stackObj*(): MAtom {.inline, cdecl.} =
  MAtom(kind: Object)
