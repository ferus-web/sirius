import std/[options, posix, strformat]
from posix/linux import pipe2
import pkg/[chronicles, results, vmath]
import components/os/event_loop
import components/synapse/[decoder, master, types, transport/socketpairs]
import components/synapse/descriptors/master

proc testGraphicsFrame() =
  let sockets = createSocketPair().get()
  let peer = Process(trig: ipc(sockets.theirs()), kind: ProcessKind.Renderer)
  defer:
    discard posix.close(sockets.ours())
    peer.closeChannel()

  let sender = initClient(sockets.ours())
  let receiver = initClient(sockets.theirs())
  let dma = posix.open("/dev/null", O_RDONLY)
  doAssert dma >= 0
  defer:
    discard posix.close(dma)

  var lease: array[2, cint]
  doAssert pipe2(lease, O_CLOEXEC) == 0
  defer:
    discard posix.close(lease[0])

  let size = ivec2(37, 24)
  sender.useGraphicsFD(
    size, 256, 4096, 0x34324241'u32, 1'u64,
    FileDescriptor(dma), FileDescriptor(lease[1]),
  )
  discard posix.close(lease[1])

  let msg = receiver.blockForMessage(MasterOp).get()
  doAssert msg.op == MasterOp.UseGraphicsFD
  doAssert msg.fds.len == 2
  doAssert msg.fd(2).isNone
  let frame = msg.params(UseGraphicsFDParams).get()
  doAssert frame.size == size
  doAssert frame.stride == 256 and frame.offset == 4096
  doAssert frame.fourcc == 0x34324241'u32 and frame.modifier == 1
  doAssert posix.fcntl(cint(frame.dma), F_GETFD) >= 0
  discard posix.close(cint(frame.dma))

  var status = TPollfd(fd: lease[0])
  doAssert posix.poll(status.addr, 1, 0) == 0
  discard posix.close(cint(frame.release))
  doAssert posix.poll(status.addr, 1, 0) == 1
  doAssert (status.revents and POLLHUP) != 0

  sender.frameDrawn()
  let ack = receiver.blockForMessage(MasterOp).get()
  doAssert ack.op == MasterOp.FrameDrawn and ack.fd(0).isNone

  var queuedLease: array[2, cint]
  doAssert pipe2(queuedLease, O_CLOEXEC) == 0
  defer:
    discard posix.close(queuedLease[0])

  sender.useGraphicsFD(
    size, 256, 4096, 0x34324241'u32, 1'u64,
    FileDescriptor(dma), FileDescriptor(queuedLease[1]),
  )
  discard posix.close(queuedLease[1])
  status.fd = queuedLease[0]
  doAssert posix.poll(status.addr, 1, 0) == 0
  peer.closeChannel()
  doAssert posix.poll(status.addr, 1, 0) == 1
  doAssert (status.revents and POLLHUP) != 0

testGraphicsFrame()
