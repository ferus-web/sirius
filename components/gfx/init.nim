import pkg/[chronicles, vmath]
import components/gfx/types

when types.ChosenBackend == Backend.GLES:
  import components/gfx/linux/core

logScope:
  topics = "gfx/init"

proc newRenderingContext*(renderSize: vmath.IVec2): RenderingContext =
  debug "Creating new rendering context"
  let ctx = RenderingContext(renderSize: renderSize)
  ctx.initialize()

  # drawTree(ctx)
  # We also need to push through an initial frame to start off the event chain

  ctx
