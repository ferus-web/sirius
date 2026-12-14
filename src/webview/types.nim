## Types for WebView
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import std/[options, tables]
import pkg/[chronicles, pixie, url, vmath]
import pkg/figdraw/common/sharedframes
import
  components/gfx/types,
  components/dom/[dom, tags],
  components/style/types,
  components/layout/[output_manager, types],
  components/os/[assets, event_loop, fonts],
  components/net/ws/types,
  components/js/runtime/prelude as js,
  components/synapse/types,
  components/synapse/descriptors/master,
  components/css/types,
  components/scripting/websocket/websocket,
  components/net/loader/types,
  components/scripting/embedding
import ./[cookie_jar]

export embedding.EmbeddingOpts

logScope:
  topics = "webview/types"

type
  WebViewOpts* = object
    disableImageLoading*, disableExternalStylesheets*, disableStyling*,
      disableScripting*: bool

    embedding*: embedding.EmbeddingOpts

  WebRendererObj = object
    renderCtx*: RenderingContext

    client*: Client
    opts*: WebViewOpts

    fontProvider*: FontProvider
    assetProvider*: AssetProvider

    dom*: Document
    target*: URL
    realm*: js.Realm
    timeOrigin*: int64
    scripts*: seq[HTMLScriptElement]
    coreScript*: HTMLScriptElement

    userAgent*: Stylesheet
    styleMap*: StyleMap
    tree*: LayoutNode

    outputManager*: OutputManager

    loader*: ResourceLoader

    stylesheets*: seq[Stylesheet]

    cursor*: vmath.Vec2
    focusedElement*: Option[LayoutNode]
    keyboardFocusedElement*: Option[dom.Element]

    imageCache*: TableRef[string, pixie.Image]
    failedPlaceholderImage*: pixie.Image

    progress*: bool
      # FIXME: There's probably some DOM API we can implement that shares the same thing instead of this hack

    cookieJar*: CookieJar

    frameLeases*: seq[(SharedFrame, cint)]
    lastFrameSize*: vmath.IVec2
    running*: bool

    lastCursorPredef*: CursorPredefined

    websockets*: Table[WebSocket, WebSocketClient]
    eventLoop*: EventLoop

    clipboardPromises*: seq[ClipboardPromise]

  ClipboardPromise* = object
    rt*: Runtime
    promise*: JSValue

  WebRenderer* = ref WebRendererObj

  TabID* = distinct uint32 # TODO: move this into the actual tab system?

  FrameDrawnCallback* = proc(view: WebView, tab: TabID)
  ReconstructCallback* = proc(view: WebView, tab: TabID)
  ResizeCallback* = proc(view: WebView, tab: TabID, size: vmath.IVec2)
  ProcessFaultCallback* = proc(view: WebView, tab: TabID, process: Process)
  PageTitleCallback* = proc(view: WebView, tab: TabID, title: string)
  CursorShapeCallback* = proc(view: WebView, tab: TabID, predef: CursorPredefined)
  AlertCallback* = proc(view: WebView, tab: TabID, message: Option[string])
  NavigationUpdateCallback* = proc(view: WebView, tab: TabID, target: url.URL)
  StatusBarUpdateCallback* = proc(view: WebView, tab: TabID, status: Option[string])
  EmbeddedFunctionCallback* = proc(view: WebView, message: Message[MasterOp])
  ClipboardWriteCallback* =
    proc(view: WebView, tab: TabID, text: string, promiseId: uint32)
  ClipboardReadCallback* = proc(view: WebView, tab: TabID, promiseId: uint32)

  WebViewCallbacks* = object
    onFrameDrawn*: FrameDrawnCallback
    onReconstruct*: ReconstructCallback
    onResize*: ResizeCallback
    onProcessFault*: ProcessFaultCallback
    onPageTitleChange*: PageTitleCallback
    onSetCursorShape*: CursorShapeCallback
    onAlert*: AlertCallback
    onNavigationUpdate*: NavigationUpdateCallback
    onStatusBarUpdate*: StatusBarUpdateCallback

    onClipboardWriteText*: ClipboardWriteCallback
    onClipboardReadText*: ClipboardReadCallback

  WebViewObj = object
    master*: Master
    opts*: WebViewOpts
    callbacks*: WebViewCallbacks

    bufferFd*, bufferReleaseFd*: int32
    bufferTab*: TabID
    bufferSize*: vmath.IVec2
    bufferStride*, bufferOffset*, bufferFourcc*: uint32
    bufferModifier*: uint64

    loop*: EventLoop

    routedFns: Table[string, EmbeddedFunctionCallback]

  WebView* = ref WebViewObj

{.push inline, raises: [].}
func `onFrameDrawn=`*(view: WebView, cb: FrameDrawnCallback) =
  view.callbacks.onFrameDrawn = cb

func `onReconstruct=`*(view: WebView, cb: ReconstructCallback) =
  view.callbacks.onReconstruct = cb

func `onResize=`*(view: WebView, cb: ResizeCallback) =
  view.callbacks.onResize = cb

func `onProcessFault=`*(view: WebView, cb: ProcessFaultCallback) =
  view.callbacks.onProcessFault = cb

func `onPageTitleChange=`*(view: WebView, cb: PageTitleCallback) =
  view.callbacks.onPageTitleChange = cb

func `onSetCursorShape=`*(view: WebView, cb: CursorShapeCallback) =
  view.callbacks.onSetCursorShape = cb

func `onAlert=`*(view: WebView, cb: AlertCallback) =
  view.callbacks.onAlert = cb

func `onNavigationUpdate=`*(view: WebView, cb: NavigationUpdateCallback) =
  view.callbacks.onNavigationUpdate = cb

func `onClipboardWriteText=`*(view: WebView, cb: ClipboardWriteCallback) =
  view.callbacks.onClipboardWriteText = cb

func `onClipboardReadText=`*(view: WebView, cb: ClipboardReadCallback) =
  view.callbacks.onClipboardReadText = cb

func `onStatusBarUpdate=`*(view: WebView, cb: StatusBarUpdateCallback) =
  view.callbacks.onStatusBarUpdate = cb

{.pop.}

converter u32*(id: TabID): uint32 =
  cast[uint32](id)

proc `=destroy`*(view: WebViewObj) =
  debug "~WebView()"
