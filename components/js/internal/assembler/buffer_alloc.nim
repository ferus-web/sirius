## This file contains routines to allocate memory buffers with the executable bit.
## **NOTE**: This should ONLY be used in tandem with a JIT's assembler and no other place!
##
## Copyright (C) 2025-2026 Trayambak Rai (xtrayambak at disroot dot org)

when defined(posix):
  import std/posix
  import components/impure/nix

import components/impure/libc

when defined(freebsd):
  # FreeBSD's malloc returns memory far away from the executable, but the JIT emits
  # rel32 calls and RIP-relative operands that must reach into it. Buffers are
  # mapped near the executable instead, with their mapping size stored in a header
  # page right before them.
  # https://man.freebsd.org/cgi/man.cgi?query=mmap&sektion=2
  const NearExecutableReach = 0x7000_0000
    ## How far from the executable's code a buffer may end, inside the ±2 GiB reach.

  proc executableAnchor() =
    ## Only used for its address, which lies in the executable's code.
    discard

  let
    MAP_FIXED {.importc, header: "<sys/mman.h>".}: cint
    MAP_EXCL {.importc, header: "<sys/mman.h>".}: cint

  proc allocateNearExecutable(size: uint64): pointer =
    let
      page = int(sysconf(SC_PAGESIZE))
      total = page + (int(size) + page - 1) div page * page
      anchor = cast[int](executableAnchor)
      step = 0x0100_0000 # 16 MiB

    # Probe addresses after the executable, then before it. MAP_EXCL fails instead
    # of replacing existing mappings, and ASLR ignores plain address hints.
    for i in 1 ..< (NearExecutableReach div step):
      for direction in [1, -1]:
        let candidate = ((anchor + direction * i * step) and not (page - 1))
        if candidate <= 0 or abs(candidate - anchor) + total > NearExecutableReach:
          continue

        let base = posix.mmap(
          cast[pointer](candidate),
          total,
          PROT_READ or PROT_WRITE,
          MAP_PRIVATE or MAP_ANONYMOUS or MAP_FIXED or MAP_EXCL,
          -1,
          0,
        )
        if base == MAP_FAILED:
          continue

        cast[ptr int](base)[] = total
        result = cast[pointer](cast[int](base) + page)
        discard mprotect(result, total - page, PROT_NONE)
        return

    raiseAssert "Cannot map a JIT buffer within reach of the executable"

  proc releaseNearExecutable(buffer: pointer) =
    let base = cast[pointer](cast[int](buffer) - int(sysconf(SC_PAGESIZE)))
    discard posix.munmap(base, cast[ptr int](base)[])

proc allocateExecutableBuffer*(size: uint64, readable, writable: bool): pointer =
  when defined(freebsd):
    allocateNearExecutable(size)
  elif defined(posix):
    var address: pointer
    discard posix_memalign(address.addr, sysconf(SC_PAGESIZE), size)
    discard mprotect(address, size.int32, PROT_NONE)

    address
  else:
    {.error: "Implement allocateExecutableBuffer() on your platform.".}

proc setBufferProtection*(
    address: pointer, size: int64, readable, writable, executable: bool
) =
  when defined(posix):
    assert(size > 0 and size < cast[int64](int32.high))

    var flags: int32 = PROT_NONE
    if readable:
      flags = flags or PROT_READ
    if writable:
      flags = flags or PROT_WRITE
    if executable:
      flags = flags or PROT_EXEC

    discard mprotect(address, cast[int32](size), flags)
  else:
    {.warn: "Cannot enforce W^X on this platform. Owie.".}

proc releaseExecutableBuffer*(buffer: pointer) =
  when defined(windows):
    return # TODO: Implement this on Windows
  elif defined(freebsd):
    releaseNearExecutable(buffer)
  else:
    libc.free(buffer)
