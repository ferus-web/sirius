import pkg/[chronicles, vmath]
import pkg/figdraw/figrender
import components/gfx/types

logScope:
  topics = "gfx/init"

proc newRenderingContext*(renderSize: vmath.Vec2): RenderingContext =
  debug "Creating new rendering context"
  RenderingContext(
    fig: newSharedFrameRenderer(atlasSize = 2048), renderSize: renderSize
  )
