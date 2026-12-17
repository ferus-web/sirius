## Routines related to `List`
## **Note**: These are incredibly naive storage types (basically an overglorified fat pointer). Avoid using them unless absolutely necessary.
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import
  components/js/runtime/vm/atom,
  components/js/runtime/vm/heap/manager,
  components/js/runtime/types

export atom.List
iterator items*(list: atom.List): JSValue =
  for i in list.data:
    yield i

proc add*(list: atom.List, value: JSValue) {.inline.} =
  list.data.add(value)

proc reset*(list: atom.List) =
  list.data.reset()

proc newListOfCap*(rt: Runtime, capacity: uint32): atom.List =
  let list = rt.realm.heap.allocate(atom.ListObj)
  list.data = newSeqOfCap[JSValue](capacity)

  list
