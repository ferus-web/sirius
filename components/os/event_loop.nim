## Implementation of a basic event loop abstraction with host primitives
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import std/[hashes, sets, strformat]
import pkg/results

const
  UsingEpoll* = defined(linux)
  UsingKqueue* = defined(freebsd)
  UsingFdTriggers* = UsingEpoll or UsingKqueue
  EventPreallocCount* = 16

when UsingFdTriggers:
  import std/posix
  import components/impure/nix

import pkg/[chronicles]

logScope:
  topics = "os/event_loop"

type
  EventMode* {.pure, size: sizeof(uint8).} = enum
    Input = 0
    Output = 1
    Hangup = 2

  TriggerKind* {.pure, size: sizeof(uint8).} = enum
    ## All the different kind of event loop triggers, for now.
    IPC
    WebSocket

  Trigger* = ref object
    kind*: TriggerKind

    when UsingFdTriggers:
      fd*: int32

    when UsingKqueue:
      modes: set[EventMode] ## the modes this trigger was registered with

  Event* = object
    trigger*: Trigger
    modes*: set[EventMode]

  EventLoopObj = object
    when UsingEpoll:
      fd: int32 ## the epoll file descriptor
      epollBuffer: seq[nix.EpollEvent]
    elif UsingKqueue:
      fd: int32 ## the kqueue file descriptor
      kqueueBuffer: seq[nix.KEvent]

    triggers: HashSet[Trigger]
    buffer: seq[Event]
      ## list of all triggers that are ready for one type of event or the other

  EventLoop* = ref EventLoopObj

proc `=destroy`*(loop: EventLoopObj) =
  info "Destroying EventLoop instance"

  when UsingEpoll:
    debug "Closing epoll instance", epollFd = loop.fd
    discard posix.close(loop.fd)
  elif UsingKqueue:
    debug "Closing kqueue instance", kqueueFd = loop.fd
    discard posix.close(loop.fd)

func hash*(trigger: Trigger): Hash =
  hash(trigger.fd)

func `==`*(a, b: Trigger): bool =
  if a.isNil or b.isNil:
    a.isNil and b.isNil
  else:
    a.fd == b.fd

func ipc*(fd: int32): Trigger =
  Trigger(kind: TriggerKind.IPC, fd: fd)

func websocket*(fd: int32): Trigger =
  Trigger(kind: TriggerKind.WebSocket, fd: fd)

when UsingKqueue:
  proc kqueueChanges(
      trigger: Trigger, modes: set[EventMode], flags: uint16
  ): seq[nix.KEvent] =
    ## Builds the kqueue changes for `modes`. kqueue reports hangups as `EV_EOF`
    ## on the read filter, so `Hangup` needs that filter too.
    let udata = cast[pointer](trigger)
    if EventMode.Input in modes or EventMode.Hangup in modes:
      var change: nix.KEvent
      nix.EV_SET(
        change.addr,
        uint(trigger.fd),
        cshort(nix.EVFILT_READ),
        cushort(flags),
        0.cuint,
        0,
        udata,
      )
      result.add(change)

    if EventMode.Output in modes:
      var change: nix.KEvent
      nix.EV_SET(
        change.addr,
        uint(trigger.fd),
        cshort(nix.EVFILT_WRITE),
        cushort(flags),
        0.cuint,
        0,
        udata,
      )
      result.add(change)

  proc applyKqueueChanges(loop: EventLoop, changes: var seq[nix.KEvent]): int32 =
    if changes.len < 1:
      return 0

    nix.kevent(loop.fd, changes[0].addr, cint(changes.len), nil, 0, nil)

proc unregister*(loop: EventLoop, trigger: Trigger): Result[void, string] =
  when UsingKqueue:
    if not loop.triggers.contains(trigger):
      return err(
        &"Trigger <{trigger.fd}> was never registered prior on this event loop, or it has already been unregistered."
      )

    debug "Unregistering trigger from event loop", kind = trigger.kind, fd = trigger.fd

    var changes = kqueueChanges(trigger, trigger.modes, nix.EV_DELETE)
    if applyKqueueChanges(loop, changes) != 0 and posix.errno notin [ENOENT, EBADF]:
      # kqueue already drops the filters of a descriptor once it is closed.
      return err(
        &"Failed to detach trigger <{trigger.fd}> from loop <{loop.fd}>: {posix.strerror(posix.errno)} ({posix.errno})"
      )

    GC_unref(trigger)
      # don't leak the trigger since we artificially inc'd the refcount once below in EventLoop::register()

    loop.triggers.excl(trigger)
    loop.buffer = newSeqOfCap[Event](loop.triggers.len)
      # reallocate the buffer with the new number of active triggers

    ok()
  elif UsingEpoll:
    if not loop.triggers.contains(trigger):
      return err(
        &"Trigger <{trigger.fd}> was never registered prior on this event loop, or it has already been unregistered."
      )

    debug "Unregistering trigger from event loop", kind = trigger.kind, fd = trigger.fd

    var event: nix.EpollEvent
    if nix.epoll_ctl(loop.fd, nix.EPOLL_CTL_DEL, trigger.fd, event.addr) != 0:
      return err(
        &"Failed to detach trigger <{trigger.fd}> from loop <{loop.fd}>: {posix.strerror(posix.errno)} ({posix.errno})"
      )

    GC_unref(trigger)
      # don't leak the trigger since we artificially inc'd the refcount once below in EventLoop::register()

    loop.triggers.excl(trigger)
    loop.buffer = newSeqOfCap[Event](loop.triggers.len)
      # reallocate the buffer with the new number of active triggers

    ok()
  else:
    {.error: "Implement EventLoop::unregister() for your platform!".}

proc register*(
    loop: EventLoop, trigger: Trigger, modes: set[EventMode]
): Result[void, string] =
  when UsingKqueue:
    if trigger.fd < 0'i32:
      return err(&"Invalid file descriptor: {trigger.fd}")

    if loop.triggers.contains(trigger):
      return err(
        &"Cannot register trigger on same descriptor twice! Unregister the preceding trigger first."
      )

    debug "Registering trigger to event loop", kind = trigger.kind, fd = trigger.fd

    # As with epoll, the trigger itself is stored as the event's user data.
    GC_ref(trigger)
    trigger.modes = modes
    var changes = kqueueChanges(trigger, modes, nix.EV_ADD)
    if applyKqueueChanges(loop, changes) != 0:
      GC_unref(trigger)
      return err(
        &"Failed to attach trigger <{trigger.fd}> to loop <{loop.fd}>: {posix.strerror(posix.errno)} ({posix.errno})"
      )

    loop.triggers.incl(trigger)

    ok()
  elif UsingEpoll:
    if trigger.fd < 0'i32:
      return err(&"Invalid file descriptor: {trigger.fd}")

    if loop.triggers.contains(trigger):
      return err(
        &"Cannot register trigger on same descriptor twice! Unregister the preceding trigger first."
      )

    debug "Registering trigger to event loop", kind = trigger.kind, fd = trigger.fd

    var eventsSet: uint32
    if EventMode.Input in modes:
      eventsSet = eventsSet or nix.EPOLLIN

    if EventMode.Output in modes:
      eventsSet = eventsSet or nix.EPOLLOUT

    if EventMode.Hangup in modes:
      eventsSet = eventsSet or nix.EPOLLHUP

    # OPTIMIZATION: we'll stuff the trigger into the epoll listener data so we don't need to do silly lookups every time an event is polled for it
    # NOTE: ensure that this can _NEVER_ blow up or cause problems.
    GC_ref(trigger)
    var event =
      nix.EpollEvent(events: eventsSet, data: nix.EpollData(u64: cast[uint64](trigger)))

    if nix.epoll_ctl(loop.fd, nix.EPOLL_CTL_ADD, trigger.fd, event.addr) != 0:
      return err(
        &"Failed to attach trigger <{trigger.fd}> to loop <{loop.fd}>: {posix.strerror(posix.errno)} ({posix.errno})"
      )

    loop.triggers.incl(trigger)

    ok()
  else:
    {.error: "Implement EventLoop::register() for your platform!".}

proc wait*(loop: EventLoop): Result[seq[Event], string] {.raises: [].} =
  when UsingKqueue:
    # Each trigger can have a read and a write filter.
    loop.kqueueBuffer.setLen(2 * (1 + loop.triggers.len))

    var timeout = posix.Timespec(tv_sec: posix.Time(0), tv_nsec: 1_000_000)
      # TODO: do something about the timeout
    let eventCount = nix.kevent(
      loop.fd,
      nil,
      0,
      loop.kqueueBuffer[0].addr,
      cint(loop.kqueueBuffer.len),
      timeout.addr,
    )

    if eventCount < 0'i32:
      return err(
        &"Failed to wait on loop <{loop.fd}>: {posix.strerror(posix.errno)} ({posix.errno})"
      )

    # Merge the read and write events of a trigger into one event, like epoll.
    loop.buffer.setLen(0)
    for i in 0 ..< eventCount:
      let
        event = loop.kqueueBuffer[i]
        trigger = cast[Trigger](event.udata)

      var modes: set[EventMode]
      if event.filter == cshort(nix.EVFILT_READ):
        if EventMode.Input in trigger.modes:
          modes.incl(EventMode.Input)
      elif event.filter == cshort(nix.EVFILT_WRITE):
        modes.incl(EventMode.Output)

      if (event.flags and cushort(nix.EV_EOF)) != 0:
        modes.incl(EventMode.Hangup)

      var merged = false
      for existing in loop.buffer.mitems:
        if existing.trigger == trigger:
          existing.modes = existing.modes + modes
          merged = true
          break

      if not merged:
        loop.buffer.add(Event(trigger: trigger, modes: modes))

    ok(loop.buffer)
  elif UsingEpoll:
    loop.epollBuffer.setLen(1 + loop.triggers.len)

    let eventCount = nix.epoll_wait(
      loop.fd,
      loop.epollBuffer[0].addr,
      maxevents = cast[int32](loop.epollBuffer.len),
      timeout = 1'i32,
    ) # TODO: do something about the timeout

    if eventCount < 0'i32:
      return err(
        &"Failed to wait on loop <{loop.fd}>: {posix.strerror(posix.errno)} ({posix.errno})"
      )

    loop.buffer.setLen(eventCount)
    for i in 0 ..< eventCount:
      let event = loop.epollBuffer[i]

      var modes: set[EventMode]
      if (event.events and nix.EPOLLIN) != 0'u32:
        modes.incl(EventMode.Input)

      if (event.events and nix.EPOLLOUT) != 0'u32:
        modes.incl(EventMode.Output)

      if (event.events and nix.EPOLLHUP) != 0'u32:
        modes.incl(EventMode.Hangup)

      loop.buffer[i] = Event(trigger: cast[Trigger](event.data.u64), modes: modes)

    ok(loop.buffer)
  else:
    {.error: "Implement EventLoop::wait() for your platform!".}

proc initEventLoop*(): Result[EventLoop, string] =
  when UsingKqueue:
    let kfd = nix.newKqueue()
    if kfd < 0'i32:
      return
        err(&"Cannot create event loop: {posix.strerror(posix.errno)} ({posix.errno})")

    ok(
      EventLoop(
        fd: kfd,
        triggers: initHashSet[Trigger](EventPreallocCount),
        buffer: newSeqOfCap[Event](EventPreallocCount),
        kqueueBuffer: newSeqOfCap[nix.KEvent](2 * EventPreallocCount),
      )
    )
  elif UsingEpoll:
    let efd = nix.epoll_create1(0)
    if efd < 0'i32:
      return
        err(&"Cannot create event loop: {posix.strerror(posix.errno)} ({posix.errno})")

    ok(
      EventLoop(
        fd: efd,
        triggers: initHashSet[Trigger](EventPreallocCount),
        buffer: newSeqOfCap[Event](EventPreallocCount),
        epollBuffer: newSeqOfCap[nix.EpollEvent](EventPreallocCount),
      )
    )
  else:
    {.error: "Implement initEventLoop() for your platform!".}
