## Initialization routines for sandboxing on FreeBSD
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import std/posix
import components/impure/nix
import pkg/[chronicles, results, shakar]

logScope:
  topics = "sandbox/freebsd/init"

proc posixError(): string {.inline.} =
  $posix.strerror(posix.errno)

proc applyProcctlCalls(): Result[void, string] =
  ## https://man.freebsd.org/cgi/man.cgi?query=procctl&sektion=2
  var noNewPrivs = nix.PROC_NO_NEW_PRIVS_ENABLE
  if nix.procctl(nix.P_PID, 0, nix.PROC_NO_NEW_PRIVS_CTL, noNewPrivs.addr) != 0:
    # We will _NEVER_ escalate our privileges, no matter what, under normal conditions
    return err(posixError())

  when defined(release):
    var trace = nix.PROC_TRACE_CTL_DISABLE
    if nix.procctl(nix.P_PID, 0, nix.PROC_TRACE_CTL, trace.addr) != 0:
      # We don't want others poking and prodding at our memory.
      return err(posixError())

  # FreeBSD has no per-process equivalent of Linux's memory-deny-write-execute.
  ok()

proc applyResourceLimits(): Result[void, string] =
  when defined(release):
    var lim: posix.RLimit

    # We don't want coredumps to be dumped to disk.
    lim.rlim_cur = 0
    lim.rlim_max = 0

    if posix.setrlimit(nix.RLIMIT_CORE, lim) != 0:
      return err(posixError())

  # FreeBSD has no RLIMIT_MSGQUEUE, so POSIX message queues are left alone.
  ok()

proc initSandboxFreeBSDImpl*(): Result[void, string] =
  ## Set up the process' state to make it ready for sandboxing.
  ##
  ## **Note**: This does not set up sandboxing on its own. It simply makes a lot of
  ## calls to disable certain things and harden the process.

  if (let procctlResult = applyProcctlCalls(); !procctlResult):
    return procctlResult

  if (let limitsResult = applyResourceLimits(); !limitsResult):
    return limitsResult

  ok()
