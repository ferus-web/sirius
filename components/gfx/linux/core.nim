## Linux graphics backend (EGL+GLES)
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import components/gfx/types, components/impure/egl
import
  pkg/chronicles,
  pkg/surfer/backend/wayland/bindings/[gles2]
    # because somehow surfer provides the most convenient way to access these two. wonderful.

export EGLDisplay

logScope:
  topics = "gfx/linux/core"

proc initialize*(ctx: RenderingContext) =
  info "Initializing rendering context"
  ctx.display = egl.eglGetPlatformDisplay(
    egl.EGL_PLATFORM_SURFACELESS_MESA, egl.EGL_DEFAULT_DISPLAY, nil
  )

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
