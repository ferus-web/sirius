## Checks the host event loop with a Unix socket pair.
import std/[posix, unittest]
import pkg/[results, shakar]
import components/os/event_loop

proc socketPair(): array[2, cint] =
  doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, result) == 0

proc eventsFor(loop: EventLoop, trigger: Trigger): set[EventMode] =
  # Poll a few times, since each wait only blocks briefly.
  for _ in 0 ..< 100:
    let events = loop.wait()
    doAssert *events, events.error()
    for event in &events:
      if event.trigger == trigger:
        result = result + event.modes
    if result.len > 0:
      return

suite "event loop":
  test "reports input, output and hangups":
    let
      loop = &initEventLoop()
      fds = socketPair()
      reader = ipc(fds[0])

    check *loop.register(reader, {EventMode.Input, EventMode.Hangup})
    check not *loop.register(ipc(fds[0]), {EventMode.Input})

    check loop.eventsFor(reader).len == 0

    var byte = 'x'
    check posix.write(fds[1], byte.addr, 1) == 1
    check EventMode.Input in loop.eventsFor(reader)

    check posix.read(fds[0], byte.addr, 1) == 1
    discard posix.close(fds[1])
    check EventMode.Hangup in loop.eventsFor(reader)

    check *loop.unregister(reader)
    check not *loop.unregister(reader)
    discard posix.close(fds[0])

  test "reports writable descriptors":
    let
      loop = &initEventLoop()
      fds = socketPair()
      writer = ipc(fds[1])

    check *loop.register(writer, {EventMode.Output})
    let modes = loop.eventsFor(writer)
    check EventMode.Output in modes
    check EventMode.Input notin modes

    check *loop.unregister(writer)
    discard posix.close(fds[0])
    discard posix.close(fds[1])
