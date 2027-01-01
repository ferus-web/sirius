## `socketpair(2)`-based IPC transport
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import std/[options, posix, strformat]
import components/synapse/[decoder, encoder, types]

{.push warning[UnusedImport]: off.}
import components/impure/nix
{.pop.}

import pkg/[chronicles, results, shakar]

logScope:
  topics = "ipc/transport/socketpairs"

const
  MaxPacketSize* = 65536 # source: trust me bro
  MaxFDs* = 2 # A shared frame carries its DMA-BUF and its lease pipe.

type
  IPCDefect* = object of Defect
    ## Unrecoverable IPC initialization errors (atleast, for now)

  SocketPair* = array[2, int32]

func ours*(socks: SocketPair): int32 {.inline, raises: [].} =
  socks[0]
func theirs*(socks: SocketPair): int32 {.inline, raises: [].} =
  socks[1]
func swap*(socks: var SocketPair) {.inline, raises: [].} =
  swap(socks[0], socks[1])

proc blockForMessage*[O: SomeOrdinal](
    client: Client | Master, op: typedesc[O], fd: Option[int32] = none(int32)
): Option[Message[O]] =
  let buffer = client.decoder.writeHandle(MaxPacketSize) # ensure the buffer is 64KB
  zeroMem(buffer, MaxPacketSize)

  var
    iov = posix.IOVec(iov_base: buffer, iov_len: MaxPacketSize)
    ctrlBuf = newString(posix.CMSG_SPACE(cast[uint64](sizeof(int32)) * MaxFDs))
    msg = posix.TMsgHdr(
      msg_iov: iov.addr,
      msg_iovlen: 1,
      msg_control: ctrlBuf[0].addr,
      msg_controllen: cast[posix.SockLen](ctrlBuf.len),
    )

  let
    targetFd =
      when client is Client:
        client.fd
      else:
        &fd

    readCount = posix.recvmsg(SocketHandle(targetFd), msg.addr, nix.MSG_CMSG_CLOEXEC)

  if readCount < 0:
    warn "Failed to read message from file descriptor",
      fd = targetFd, errno = posix.errno, message = posix.strerror(posix.errno)
    return
  elif readCount == 0:
    when client is Client:
      client.running = false
    return

  discard client.decoder.writeHandle(cast[uint64](readCount))

  var message = client.decoder.decode(op)

  var cmsg = posix.CMSG_FIRSTHDR(msg.addr)
  while cmsg != nil:
    if cmsg.cmsg_level == posix.SOL_SOCKET and cmsg.cmsg_type == posix.SCM_RIGHTS:
      let
        payloadSize = csize_t(cmsg.cmsg_len) - posix.CMSG_LEN(0)
        numFds = payloadSize div csize_t(sizeof(cint))
        fdList = cast[ptr UncheckedArray[int32]](posix.CMSG_DATA(cmsg))

      for i in 0 ..< numFds:
        if *message:
          message.applyThis:
            this.fds.add(fdList[i])
        else:
          discard posix.close(fdList[i])

    cmsg = posix.CMSG_NXTHDR(msg.addr, cmsg)

  ensureMove(message)

proc createSocketPair*(): Result[SocketPair, string] {.sideEffect.} =
  var fds: SocketPair

  if posix.socketpair(posix.AF_UNIX, posix.SOCK_SEQPACKET or posix.SOCK_CLOEXEC, 0, fds) !=
      0:
    return err($posix.strerror(posix.errno))

  info "Created socket pair", master = fds.ours(), other = fds.theirs()
  ok(ensureMove(fds))

proc send*(
    fd: int32, sharedFds: seq[int32], buffer: EncodedBuffer
): Result[void, string] =
  if sharedFds.len > MaxFDs:
    return err("Too many file descriptors for one IPC message")

  let buffer = cast[string](buffer)
  var
    iov = posix.IOVec(
      iov_base: cast[pointer](buffer[0].addr), iov_len: cast[uint64](buffer.len)
    )
    msg = posix.TMsgHdr(msg_iov: iov.addr, msg_iovlen: 1)
    ctrlBuf: seq[char]

  if sharedFds.len > 0:
    let payloadSize = csize_t(sharedFds.len * sizeof(cint))
    ctrlBuf = newSeq[char](posix.CMSG_SPACE(payloadSize))
    msg.msg_control = ctrlBuf[0].addr
    msg.msg_controllen = cast[posix.SockLen](ctrlBuf.len)

    let cmsg = posix.CMSG_FIRSTHDR(msg.addr)
    cmsg.cmsg_level = SOL_SOCKET
    cmsg.cmsg_type = SCM_RIGHTS
    cmsg.cmsg_len = typeof(cmsg.cmsg_len)(CMSG_LEN(payloadSize))
      # `cmsg_len` is a `size_t` on Linux but a `socklen_t` on the BSDs

    let fds = cast[ptr UncheckedArray[int32]](CMSG_DATA(cmsg))
    for i, fd in sharedFds:
      fds[i] = fd

  let flags =
    when defined(freebsd):
      # FreeBSD only ends a SOCK_SEQPACKET record at MSG_EOR. Without it,
      # back-to-back messages are read as one.
      posix.MSG_NOSIGNAL or posix.MSG_EOR
    else:
      posix.MSG_NOSIGNAL

  if posix.sendmsg(SocketHandle(fd), msg.addr, flags) < 1:
    return err(&"{posix.strerror(posix.errno)} (errno {posix.errno})")

  ok()

proc initClient*(master: int32): Client =
  # TODO: move this elsewhere.
  Client(
    running: true,
    fd: master,
    decoder: initDecoder(MaxPacketSize),
    encoder: initEncoder(MaxPacketSize),
  )
