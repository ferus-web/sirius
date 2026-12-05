import std/[monotimes, deques, tables, unicode]
import pkg/[chroma, pixie, vmath]
import components/layout/[output_manager, types], components/os/fonts

type Backend* {.pure, size: sizeof(uint8).} = enum
  GLES

const ChosenBackend* =
  when defined(linux):
    Backend.GLES
  else:
    {.error: "Implement a backend for components::gfx for your platform".}
    # TODO: CPU rendering backend via pixie? :3
    default(Backend)

when ChosenBackend == Backend.GLES:
  import pkg/surfer/backend/wayland/bindings/[gles2]
  import components/impure/egl, components/impure/gbm/prelude as gbm

  type BufferExporter* = object
    fds*: array[4, int32]
    strides*: array[4, uint32]
    offsets*: array[4, uint32]
    modifier*: uint64
    numPlanes*: int32
    fourcc*: gbm.GBMFormat

type
  Operation* {.pure, size: sizeof(uint8).} = enum
    TextRun

  Command* = object
    # I know this seems like BS, but bear with me.
    # I'm just trying to minimize wastage here.
    v0*, v1*: vmath.Vec2
    c0*: chroma.ColorRGBA

    su0*, su1*, su2*: uint32

    case op*: Operation
    of Operation.TextRun:
      # v0 - run position
      # su0 - start index in rune pool
      # su1 - number of runes to read
      # su2 - font index
      discard

  RenderingContext* = ref object
    #!fmt: off
    # Begin backend-specific data
    when ChosenBackend == Backend.GLES:
      display*: egl.EGLDisplay
      egl*: egl.EGLContext

      device*: gbm.Device
      
      bufferObject*: gbm.BufferObject
      fbo*, outputTexture*: gles2.GLuint
      image*: egl.EGLImage

      exporter*: BufferExporter

    # End backend-specific data
    #!fmt: on
    renderSize*: vmath.IVec2
    tree*: LayoutNode

    cmd*: seq[Command]

    outputManager*: OutputManager
    fontProvider*: FontProvider

    viewerPosition*: vmath.Vec2
    scrollVelocity*: float32

    lastRender*: monotimes.MonoTime

    imageCache*: TableRef[string, pixie.Image]
    imageReuploadQueue*: Deque[string]

    paintDebugBounds*: bool
