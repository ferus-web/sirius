## Core routines for graphics
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import pkg/[vmath]
import components/gfx/[painter, types]

when types.ChosenBackend == Backend.GLES:
  import components/gfx/linux/core

proc resize*(ctx: RenderingContext, size: vmath.IVec2) =
  ctx.renderSize = size

  when types.ChosenBackend == Backend.GLES:
    ctx.resizeImpl(size)

  ctx.invalidate()
