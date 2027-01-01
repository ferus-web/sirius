## Different *NIX API bindings
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import std/posix

const
  SupportsLinuxPrctls* = defined(linux)
  SupportsEpoll* = defined(linux)
  SupportsKqueue* = defined(freebsd)
  SupportsFreeBSDProcctl* = defined(freebsd)
  SupportsProcDesc* = defined(freebsd)
    ## FreeBSD process descriptors (`pdfork(2)`), which stand in for Linux pidfds.
  SupportsPidfd* = defined(linux) or SupportsProcDesc
    ## Whether processes can be referred to by a file descriptor.

proc prctl*(
  op: int32,
  a2: uint64 = 0'u64,
  a3: uint64 = 0'u64,
  a4: uint64 = 0'u64,
  a5: uint64 = 0'u64,
): int32 {.importc, header: "<sys/prctl.h>", sideEffect.}

proc getauxval*(typ: uint64): uint64 {.importc, header: "<sys/auxv.h>", sideEffect.}
proc abort*() {.noReturn, importc, header: "<stdlib.h>".}

let
  AT_RANDOM* {.importc, header: "<elf.h>".}: uint64
  MSG_CMSG_CLOEXEC* {.importc, header: "<sys/socket.h>".}: int32

when SupportsLinuxPrctls:
  # We barely use any of these, but it's nice to have them here nonetheless.
  {.push header: "<linux/prctl.h>", importc.}
  let
    PR_CAP_AMBIENT*: int32
    PR_CAPBSET_READ*: int32
    PR_CAPBSET_DROP*: int32
    PR_SET_CHILD_SUBREAPER*: int32
    PR_GET_CHILD_SUBREAPER*: int32
    PR_SET_DUMPABLE*: int32
    PR_GET_DUMPABLE*: int32
    PR_SET_ENDIAN*: int32
    PR_GET_ENDIAN*: int32
    PR_SET_FP_MODE*: int32
    PR_GET_FP_MODE*: int32
    PR_SET_FPEMU*: int32
    PR_GET_FPEMU*: int32
    PR_SET_FPEXC*: int32
    PR_GET_FPEXC*: int32
    PR_SET_IO_FLUSHER*: int32
    PR_GET_IO_FLUSHER*: int32
    PR_SET_KEEPCAPS*: int32
    PR_GET_KEEPCAPS*: int32
    PR_MCE_KILL*: int32
    PR_MCE_KILL_GET*: int32
    PR_SET_MM*: int32
    PR_SET_VMA*: int32
    PR_SET_NAME*: int32
    PR_GET_NAME*: int32
    PR_SET_NO_NEW_PRIVS*: int32
    PR_GET_NO_NEW_PRIVS*: int32
    PR_PAC_RESET_KEYS*: int32
    PR_SET_PDEATHSIG*: int32
    PR_GET_PDEATHSIG*: int32
    PR_SET_PTRACER*: int32
    PR_SET_SECCOMP*: int32
    PR_GET_SECCOMP*: int32
    PR_SET_SECUREBITS*: int32
    PR_GET_SECUREBITS*: int32
    PR_GET_SPECULATION_CTRL*: int32
    PR_SET_SPECULATION_CTRL*: int32
    PR_SVE_SET_VL*: int32
    PR_SVE_GET_VL*: int32
    PR_SET_SYSCALL_USER_DISPATCH*: int32
    PR_SET_TAGGED_ADDR_CTRL*: int32
    PR_GET_TAGGED_ADDR_CTRL*: int32
    PR_TASK_PERF_EVENTS_DISABLE*: int32
    PR_TASK_PERF_EVENTS_ENABLE*: int32
    PR_SET_THP_DISABLE*: int32
    PR_GET_THP_DISABLE*: int32
    PR_GET_TID_ADDRESS*: int32
    PR_SET_TIMERSLACK*: int32
    PR_GET_TIMERSLACK*: int32
    PR_SET_TIMING*: int32
    PR_GET_TIMING*: int32
    PR_SET_TSC*: int32
    PR_GET_TSC*: int32
    PR_SET_UNALIGN*: int32
    PR_GET_UNALIGN*: int32
    PR_GET_AUXV*: int32
    PR_SET_MDWE*: int32
    PR_GET_MDWE*: int32
    PR_RISCV_SET_ICACHE_FLUSH_CTX*: int32
    PR_FUTEX_HASH*: int32
  {.pop.}

when SupportsEpoll:
  import std/epoll
  export epoll

when SupportsKqueue:
  import std/kqueue
  export kqueue

  proc newKqueue*(): int32 {.inline, sideEffect.} =
    ## Creates a new kqueue (the `kqueue` name alone is ambiguous with the module).
    kqueue.kqueue()

{.push header: "<sys/resource.h>", importc.}
let
  RLIMIT_NPROC*: int32
  RLIMIT_MSGQUEUE*: int32
  RLIMIT_CORE*: int32
{.pop.}

{.push importc, header: "<stdlib.h>".}
proc posix_memalign*(address: ptr pointer, alignment: int64, size: uint64): int32
{.pop.}

when SupportsPidfd:
  type Pidfd* = distinct int32
    ## A file descriptor referring to a process: a pidfd on Linux, or a
    ## process descriptor on FreeBSD.

when defined(linux):
  {.push importc, header: "<sys/pidfd.h>".}
  proc pidfd_open*(pid: posix.Pid, flags: int32): Pidfd
  proc pidfd_send_signal*(
    fd: Pidfd, sig: int32, info: ptr Siginfo, flags: uint32
  ): int32

  {.pop.}

when SupportsProcDesc:
  {.push importc, header: "<sys/procdesc.h>".}
  proc pdfork*(fdp: ptr int32, flags: int32): posix.Pid
  proc pdkill*(fd: int32, signum: int32): int32
  {.pop.}

when SupportsFreeBSDProcctl:
  {.push header: "<sys/procctl.h>", importc.}
  let
    P_PID*: int32
    PROC_PDEATHSIG_CTL*: int32
    PROC_NO_NEW_PRIVS_CTL*: int32
    PROC_NO_NEW_PRIVS_ENABLE*: int32
    PROC_TRACE_CTL*: int32
    PROC_TRACE_CTL_DISABLE*: int32

  proc procctl*(
    idtype: int32, id: posix.Id, cmd: int32, data: pointer
  ): int32 {.sideEffect.}

  {.pop.}

when defined(freebsd):
  proc pthread_set_name_np*(
    thread: posix.Pthread, name: cstring
  ) {.importc, header: "<pthread_np.h>", sideEffect.}

  proc arc4random_buf*(
    buf: pointer, nbytes: csize_t
  ) {.importc, header: "<stdlib.h>", sideEffect.}

  let MFD_CLOEXEC* {.importc, header: "<sys/mman.h>".}: uint32
  proc memfd_create*(
    name: cstring, flags: uint32
  ): int32 {.importc, header: "<sys/mman.h>", sideEffect.}

when SupportsPidfd:
  proc forkWithPidfd*(pidfd: var Pidfd): posix.Pid {.sideEffect.} =
    ## Forks the current process. In the parent, `pidfd` is set to a file
    ## descriptor referring to the child, or -1 if one could not be created.
    ##
    ## **Note**: On FreeBSD, the child is killed once every copy of its
    ## process descriptor is closed.
    pidfd = Pidfd(-1)
    when SupportsProcDesc:
      var fd = -1'i32
      result = pdfork(fd.addr, 0'i32)
      if result > 0:
        pidfd = Pidfd(fd)
    else:
      result = posix.fork()
      if result > 0:
        pidfd = pidfd_open(result, 0)

  proc signalPidfd*(fd: Pidfd, sig: int32): int32 {.sideEffect.} =
    ## Sends `sig` to the process that `fd` refers to.
    when SupportsProcDesc:
      pdkill(int32(fd), sig)
    else:
      pidfd_send_signal(fd, sig, nil, 0'u32)

proc setParentDeathSignal*(sig: int32): bool {.sideEffect.} =
  ## Asks the kernel to send `sig` to this process once its parent exits.
  ## Returns `false` if that failed or is unsupported on this platform.
  when SupportsLinuxPrctls:
    prctl(PR_SET_PDEATHSIG, cast[uint64](sig)) == 0
  elif SupportsFreeBSDProcctl:
    var signal = sig
    procctl(P_PID, 0, PROC_PDEATHSIG_CTL, signal.addr) == 0
  else:
    false
