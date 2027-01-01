## Routines for handling script execution
## 
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import std/[strformat]
import
  components/scripting/types,
  components/dom/tags,
  components/js/grammar/prelude,
  components/js/runtime/prelude,
  components/js/runtime/vm/interpreter/interpreter
import
  components/scripting/dom/[
    document, element, event, event_target, exception, mouse_event, keyboard_event, node
  ],
  components/scripting/[url, timeouts],
  components/scripting/html/
    [htmldocument, navigator, performance, window, htmlelement, message_event],
  components/scripting/html/element/[head, input],
  components/scripting/websocket/[close_event, websocket],
  components/scripting/clipboard/[clipboard],
  components/scripting/embedding,
  components/scripting/xhr/[request_upload, request],
  components/scripting/file_api/[blob]

when defined(unix):
  import components/impure/nix

import pkg/[chronicles, shakar], pkg/url as urlparser

logScope:
  topics = "scripting/executor"

type HostScriptingCallbacks* = object
  ## Callbacks that the host exposes for bindings to call, in order to talk to it.
  window*: WindowHostCallbacks
  websocket*: WebSocketHostCallbacks
  clipboard*: ClipboardHostCallbacks
  embedding*: EmbeddingHostCallbacks

  getTimeOrigin*: proc(): int64

export WindowHostCallbacks

proc registerWebBindings(
    elem: tags.HTMLScriptElement,
    callbacks: HostScriptingCallbacks,
    embeddingOpts: embedding.EmbeddingOpts,
) =
  ## Register all the types for web specifications that we support.

  # we have to register ECMA types earlier, as otherwise bindings below would fail as they rely on ECMA primitives existing
  elem.script.rt.registerEcmaTypes()

  exception.generateBindings(elem.script.rt)
  event_target.generateBindings(elem.script.rt)
  node.generateBindings(elem.script.rt)
  element.generateBindings(elem.script.rt)
  htmlelement.generateBindings(elem.script.rt)

  document.generateBindings(elem.script.rt)
  htmldocument.generateBindings(elem.script.rt)

  let doc = document.generateGlobal(elem.script.rt, elem.script.document)

  head.generateBindings(elem.script.rt)
  input.generateBindings(elem.script.rt)

  timeouts.generateBindings(elem.script.rt)

  navigator.generateBindings(elem.script.rt)
  let navig = navigator.generateGlobal(elem.script.rt)

  window.generateBindings(elem.script.rt, callbacks.window)
  let window = window.generateGlobal(elem.script.rt, doc)

  url.generateBindings(elem.script.rt)

  event.generateBindings(elem.script.rt)
  mouse_event.generateBindings(elem.script.rt)
  keyboard_event.generateBindings(elem.script.rt)
  message_event.generateBindings(elem.script.rt)
  close_event.generateBindings(elem.script.rt)

  performance.generateBindings(elem.script.rt)
  performance.generateGlobal(elem.script.rt, callbacks.getTimeOrigin())

  websocket.generateBindings(elem.script.rt, callbacks.websocket)

  clipboard.generateBindings(elem.script.rt, callbacks.clipboard)
  clipboard.generateGlobal(elem.script.rt, navig)

  request_upload.generateBindings(elem.script.rt)
  request.generateBindings(elem.script.rt, doc)

  blob.generateBindings(elem.script.rt)

  if embeddingOpts.enabled:
    embedding.generateBindings(elem.script.rt, callbacks.embedding)
    embedding.generateGlobal(
      elem.script.rt, namespace = embeddingOpts.namespace, window = window
    )

proc setupRandomState(rng: out uint64) =
  when defined(freebsd):
    # FreeBSD's auxiliary vector has no AT_RANDOM, so ask the kernel's CSPRNG instead.
    rng = 0'u64
    nix.arc4random_buf(rng.addr, csize_t(sizeof(rng)))
  elif defined(unix):
    # NOTE: Is this available on OSX?

    # We're basically just going to mix the two u64s we can derive from
    # the auxiliary vector. We're going to use both of them because why not? :^)
    let
      rand = cast[ptr UncheckedArray[uint64]](nix.getauxval(nix.AT_RANDOM))
      v1 = rand[0]
      v2 = rand[1]

    rng = v1 xor v2
  else:
    # TODO: Implement this for Windows and stuff. For now, we'll let the state be zero.
    rng = 0'u64

proc executeScript*(
    element: tags.HTMLScriptElement,
    codeBuffer: string,
    callbacks: HostScriptingCallbacks,
    embeddingOpts: embedding.EmbeddingOpts,
) =
  echo codeBuffer.repr
  let parser = newParser(codeBuffer)
  element.script.ast = parser.parse()
  if element.script.rt == nil:
    element.script.rt = newRuntime(
      file =
        if element.script.baseURL.pathname == "/":
          "<inline-script>"
        else:
          element.script.baseURL.pathname
        # TODO: We can probably use more descriptive names?
    )

  setupRandomState(element.script.rt.rng)
  element.script.rt.ast = element.script.ast
  element.script.rt.opts = InterpreterOpts(
    test262: false,
    repl: false,
    dumpBytecode: true,
    insertDebugHooks: true,
    codegen: CodegenOpts(aggressivelyFreeRetvals: false, jitCompiler: true),
    jit: JITOpts(),
  )
  element.script.rt.deathCallback = proc(vm: Interpreter) =
    error "Script execution error"
    echo &"{element.script.rt.ir.name} on {serialize(element.script.baseURL)}"
    echo &"  pc: {vm.currIndex}; jit: {vm.runningCompiled}; vcount: {vm.stack.len}; exccount: {vm.errors.len}"
    echo &"  halt: {vm.halt}; trace: 0x{cast[uint64](vm.trace):X}"

    echo "  registers:"
    if *vm.registers.retVal:
      echo &" > retval: 0x{cast[uint64](&vm.registers.retval):X}"

    if *vm.registers.error:
      echo &" > error: 0x{cast[uint64](&vm.registers.error):X}"

    stdout.write "    > callargs:"
    for arg in vm.registers.callArgs:
      stdout.write &"\n      0x{cast[uint64](arg):X} ({(if arg != nil: $arg.kind else: \"\")})"
    stdout.write('\n')

    if *vm.registers.this:
      stdout.write &"    > this-binding: 0x{cast[uint64](&vm.registers.this):X} ({(&vm.registers.this).kind})\n"

  registerWebBindings(element, callbacks, embeddingOpts)
  element.script.rt.run()
