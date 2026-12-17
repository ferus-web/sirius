# Sirius — Agent Guidelines

## Formatting & Nim Style
- **Formatter:** Run `nph` on modified Nim files.
- **Block declarations:** Group adjacent `let`, `var`, or `const` declarations into a single block instead of repeating the keyword:

```nim
# Good
let
  x = 3
  y = 4

# Avoid
let x = 3
let y = 4
```

- **Moves:** Use `move()` or `ensureMove()` when possible and appropriate to avoid unnecessary copies.
- **Imports:** Group imports by origin in three blocks (`std`, `pkg`, then `components/*`):

```nim
import std/[strutils, strformat]
import pkg/[results, shakar, url]
import
  components/aux/pretty,
  components/os/event_loop,
  components/js/runtime/types
```

## Purity, Pragmas and Side Effects
- Use `func` when appropriate (when a function has no side-effects). Otherwise, use `proc`.
- Also, mark a function as `{.raises: [].}` if it raises no exceptions.
- If a function seems appropriate to inline, mark it as such via the pragma.

## Specifications
If dealing with logic regarding web specifications and implementing a function related to them, add the necessary spec citations and even the routine's related spec reference URL.

Example:
```nim
func HostJobMakeCallback*(callback: JSValue): JobCallback {.raises: [].} =
  ## https://tc39.es/ecma262/#sec-hostmakejobcallback
  ## The host-defined abstract operation HostMakeJobCallback takes argument callback (a function object) and returns a JobCallback Record.

  ## The default implementation of HostMakeJobCallback performs the following steps when called:

  # 1. Return the JobCallback Record { [[Callback]]: callback, [[HostDefined]]: empty }.
  JobCallback(callback: callback, hostDefined: none(JSValue))
```

Add the URLs for struct references too.
```nim
  PromiseCapabilityObj = object
    ## https://tc39.es/ecma262/#sec-promisecapability-records
    ## A PromiseCapability Record is a Record used to encapsulate a Promise or promise-like object along with the functions that are capable of resolving or rejecting that promise.
    ## PromiseCapability Records are produced by the NewPromiseCapability abstract operation.
    promise*: Promise
    resolve*, reject*: JSValue
```

## Error Handling
- **No exceptions.** Do not raise or rely on Nim exceptions.
- **Defects** (`Defect` / `doAssert` / `raiseAssert`) are acceptable *only* for fatal, unrecoverable errors.
- For all recoverable error paths, use `pkg/results`, `std/options`, and `pkg/shakar` instead.
- Prefer `shakar` operators when working with `Option` and `Result`:
  - `!x` — `isNone` / error check
  - `*x` — `isSome` / ok check
  - `&x` — `get()` / unwrap

## Architecture (`components/`)
Keep changes inside the appropriate module boundary:

| Directory | Responsibility |
| --- | --- |
| `components/aux` | Auxiliary code that is not web-engine specific |
| `components/css` | Static enums and values from CSS standards |
| `components/dom` | Real DOM implementation in Nim |
| `components/gfx` | Rendering logic and building render trees from layout output |
| `components/html` | HTML parser, data URL parser, element serialization, and form routines |
| `components/idl` | Compile-time WebIDL to Nim converter |
| `components/impure` | Bindings to non-Nim libraries/code |
| `components/js` | Bali JS engine (parser, lowering, VM, JIT, stdlib) |
| `components/layout` | Layout engine |
| `components/net` | Networking code |
| `components/os` | OS-level logic (event loop, font searching, etc.) |
| `components/sandbox` | Sandboxing layer (WIP) |
| `components/scripting` | Web API bindings generated from IDL |
| `components/style` | Style computation |
| `components/synapse` | Multiprocess IPC layer |
| `components/unicode` | Unicode-specific logic |

## WebIDL & Web API Workflow
1. Place `.webidl` files under `spec/` in the directory matching that spec (create a new folder if one does not exist).
2. Run the `niskriya` tool to generate the corresponding stubs into `components/scripting/`.
3. Implement the bindings on top of the generated stubs rather than hand-rolling boilerplate.
