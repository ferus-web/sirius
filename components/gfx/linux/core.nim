## Linux graphics backend (EGL+GLES)
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import std/[strutils, posix]
import components/gfx/types, components/impure/egl, components/impure/gbm/prelude as gbm
import
  pkg/[chronicles, shakar, vmath],
  pkg/surfer/backend/wayland/bindings/[gles2]
    # because somehow surfer provides the most convenient way to access this. wonderful.

export EGLDisplay

logScope:
  topics = "gfx/linux/core"

proc setupRenderBuffers(ctx: RenderingContext) =
  debug "Set up rendering buffers"
  assert(ctx.renderSize.x > 0'i32 and ctx.renderSize.y > 0'i32)

  ctx.bufferObject = &ctx.device.allocateBuffer(
    cast[uint32](ctx.renderSize.x),
    cast[uint32](ctx.renderSize.y),
    BufferObjectFormat.ARGB8888,
    {BufferFlags.UseRendering, BufferFlags.UseLinear},
  )

  let
    fd = ctx.bufferObject.getFd()
    stride = ctx.bufferObject.stride()
    offset = ctx.bufferObject.offset()
    modifier = ctx.bufferObject.modifier()
    fourcc = GBMFormat.ABGR8888

  #!fmt: off
  var imageAttribs = [
    egl.EGL_WIDTH, ctx.renderSize.x,
    egl.EGL_HEIGHT, ctx.renderSize.y, 
    egl.EGL_LINUX_DRM_FOURCC_EXT, cast[int32](fourcc),
    egl.EGL_DMA_BUF_PLANE0_FD_EXT, fd,
    egl.EGL_DMA_BUF_PLANE0_OFFSET_EXT, cast[int32](offset),
    egl.EGL_DMA_BUF_PLANE0_PITCH_EXT, cast[int32](stride),
    egl.EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT, cast[int32](modifier and 0xFFFF_FFFF'u64),
    egl.EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT, cast[int32](modifier shr 32),
    egl.EGL_NONE
  ]
  #!fmt: on

  ctx.image = egl.eglCreateImageKHR(
    ctx.display,
    egl.EGL_NO_CONTEXT,
    egl.EGL_LINUX_DMA_BUF_EXT,
    cast[egl.EGLClientBuffer](nil),
    imageAttribs[0].addr,
  )
  assert(cast[pointer](ctx.image) != nil)

  glGenTextures(1, ctx.outputTexture.addr)
  glBindTexture(GL_TEXTURE_2D, ctx.outputTexture)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR)
  glEGLImageTargetTexture2DOES(GL_TEXTURE_2D, ctx.image)

  glGenFramebuffers(1, addr ctx.fbo)
  glBindFramebuffer(GL_FRAMEBUFFER, ctx.fbo)
  glFramebufferTexture2D(
    GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, ctx.outputTexture, 0
  )
  assert(
    glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE,
    "Cannot create FBO",
  )

  ctx.exporter.fds = [fd, -1'i32, -1'i32, -1'i32]
  ctx.exporter.strides = [stride, 0'u32, 0'u32, 0'u32]
  ctx.exporter.offsets = [offset, 0'u32, 0'u32, 0'u32]
  ctx.exporter.modifier = modifier
  ctx.exporter.numPlanes = 1
  ctx.exporter.fourcc = fourcc

  info "Exported buffers",
    numPlanes = ctx.exporter.numPlanes,
    fourcc = toHex(cast[int32](ctx.exporter.fourcc)),
    modifier = toHex(ctx.exporter.modifier),
    stride0 = ctx.exporter.strides[0],
    offset0 = ctx.exporter.offsets[0]

proc destroyRenderBuffers(ctx: RenderingContext) =
  for i in 0 ..< 4:
    if ctx.exporter.fds[i] >= 0'i32:
      discard posix.close(ctx.exporter.fds[i])
      ctx.exporter.fds[i] = -1'i32

  if cast[pointer](ctx.image) != nil:
    discard egl.eglDestroyImageKHR(ctx.display, ctx.image)
    ctx.image = cast[EGLImage](nil)

  if ctx.fbo != 0'u32:
    glDeleteFramebuffers(1, ctx.fbo.addr)
    ctx.fbo = cast[GLuint](0)

  if ctx.outputTexture != 0'u32:
    glDeleteTextures(1, ctx.outputTexture.addr)
    ctx.outputTexture = cast[GLuint](0)

  ctx.bufferObject.destroy()

proc initialize*(ctx: RenderingContext) =
  info "Initializing rendering context"
  ctx.display = egl.eglGetPlatformDisplay(
    egl.EGL_PLATFORM_SURFACELESS_MESA, egl.EGL_DEFAULT_DISPLAY, nil
  )

  ctx.device = &gbm.openDevice("/dev/dri/renderD128")
    # TODO: Use a better way to select the rendering device?

  info "Opened rendering device (GBM)",
    backend = ctx.device.backend, fd = ctx.device.getFd()

  assert(ctx.display != egl.EGL_NO_DISPLAY, "Could not get platform display")

  var major, minor: int32
  assert(
    egl.eglInitialize(ctx.display, major.addr, minor.addr), "EGL initialization failed!"
  )

  info "Initialized EGL successfully.", major = major, minor = minor

  var
    configAttribs = [
      egl.EGL_SURFACE_TYPE, 0'i32, egl.EGL_RENDERABLE_TYPE, egl.EGL_OPENGL_ES3_BIT,
      egl.EGL_NONE,
    ]
    config: EGLConfig
    nConfigs: int32

  assert(
    egl.eglChooseConfig(
      ctx.display, configAttribs[0].addr, config.addr, 1, nConfigs.addr
    ),
    "EGL config-choosing failed!",
  )
  assert(
    cast[pointer](config) != nil, "eglChooseConfig() did not overwrite config dest?"
  )
  assert(nConfigs >= 1'i32, "eglChooseConfig() set nConfigs to " & $nConfigs)

  var contextAttribs = [egl.EGL_CONTEXT_CLIENT_VERSION, 3, egl.EGL_NONE]

  ctx.egl = egl.eglCreateContext(
    ctx.display, config, egl.EGL_NO_CONTEXT, contextAttribs[0].addr
  )
  assert(ctx.egl != egl.EGL_NO_CONTEXT, "Could not create EGL context!")

  assert(
    egl.eglMakeCurrent(ctx.display, egl.EGL_NO_SURFACE, egl.EGL_NO_SURFACE, ctx.egl),
    "Could not make context current!",
  )

  info "EGL context created",
    vendor = glGetString(GL_VENDOR),
    renderer = glGetString(GL_RENDERER),
    extensions = glGetString(GL_EXTENSIONS)

  ctx.setupRenderBuffers()

proc presentDisplayList*(ctx: RenderingContext) =
  assert(ctx.renderSize.x > 0'i32 and ctx.renderSize.y > 0'i32)

  glBindFramebuffer(GL_FRAMEBUFFER, ctx.fbo)
  glViewport(0, 0, ctx.renderSize.x, ctx.renderSize.y)

  glClearColor(1.0'f32, 0.0'f32, 1.0'f32, 1.0'f32)
  glClear(GL_COLOR_BUFFER_BIT)

  glFinish()

proc resizeImpl*(ctx: RenderingContext, size: vmath.IVec2) =
  ctx.destroyRenderBuffers()
  ctx.setupRenderBuffers()
