## Routines for WebView's Renderer process
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import
  std/[
    algorithm, monotimes, options, posix, streams, strformat, strutils, sequtils,
    tables, os,
  ]
from posix/linux import pipe2
import ./[branding, cookie_jar, hit_testing, flags, types]
import pkg/[chronicles, chroma, pixie, results, shakar, url, vmath]
import pkg/figdraw/[figrender, common/sharedframes]
import
  components/aux/[pretty, stream_utils],
  components/gfx/[core, init, painter, font_loader],
  components/dom/[dom, tags],
  components/css/types,
  components/html/[parser, dom_utils, data_parser, meta],
  components/html/form/[owner, encoder, types],
  components/style/[parser, matching],
  components/layout/[flow, node_builder, output_manager, types],
  components/os/[assets, event_loop, fonts, threads],
  components/net/[cookie, cookie_parser, core, mime],
  components/net/loader/core,
  components/net/ws/[client, types],
  components/js/runtime/
    [arguments, bridge, common, construction, microtasks, wrapping, types],
  components/js/runtime/vm/atom,
  components/js/runtime/vm/heap/manager,
  components/js/runtime/compiler/base,
  components/js/runtime/prelude,
  components/js/stdlib/prelude,
  components/scripting/[executor, embedding, types],
  components/scripting/dom/[mouse_event, keyboard_event],
  components/scripting/websocket/[close_event, websocket],
  components/scripting/clipboard/clipboard,
  components/scripting/url as jsurl,
  components/synapse/[client, encoder, decoder, types, transport/socketpairs],
  components/synapse/descriptors/[renderer, master]

when hasJITSupport:
  import components/js/internal/assembler/amd64

const ShareFramesThroughMemory = defined(freebsd)
  ## FreeBSD's GTK is built without dmabuf import support and its DRM drivers refuse
  ## to map exported dmabufs, so frames are read back and shared as anonymous memory.

when ShareFramesThroughMemory:
  import components/impure/nix

logScope:
  topics = "webview/renderer"

proc loadUrl(view: WebRenderer, url: URL)

proc fireEmbeddingCall(
    renderer: WebRenderer, rt: Runtime, meth: string, arguments: seq[JSValue]
) =
  renderer.client.encoder.encode(MasterOp.CallEmbedBinding)

  renderer.client.encoder.push(meth)
  for arg in arguments:
    case arg.kind
    of Integer:
      renderer.client.encoder.push(arg.integer)
    of Boolean:
      renderer.client.encoder.push(arg.state)
    else:
      renderer.client.encoder.push(rt.ToString(arg))

  discard renderer.client.send()

proc getHostScriptingCallbacks(renderer: WebRenderer): HostScriptingCallbacks =
  HostScriptingCallbacks(
    window: WindowHostCallbacks(
      alert: proc(message: Option[string]) {.gcsafe.} =
        # TODO: Ideally, we should block here too in a way that JS doesn't continue executing, but other stuff like resizing does.
        # TODO: Also, in the future, we should probably implement a rate-limiter here. Currently, a rogue script can keep spamming `window.alert()` until the entire surface is covered.
        renderer.client.encoder.encode(MasterOp.AlertMessage)
        if *message:
          renderer.client.encoder.push(&message)

        discard renderer.client.send()
    ),
    websocket: WebSocketHostCallbacks(
      createWebSocket: proc(
          url: url.URL,
          onopen: proc(ws: WebSocket) {.gcsafe.},
          onrecv: proc(ws: WebSocket, buffer: string) {.gcsafe.},
          onerror: proc(ws: WebSocket, error: string) {.gcsafe.},
          onclose: proc(ws: WebSocket, event: CloseEvent) {.gcsafe.},
      ): Result[WebSocket, string] {.gcsafe.} =
        # TODO/EASY: Move this into a dedicated function. It's getting too big for an anonymous proc
        # TODO: We need to probably forbid stuff like localhost sockets, or atleast limit them drastically. A rogue remotely fetched guest script can probe ports very easily right now.

        if renderer.websockets.len > flags.MaximumConcurrentWebSocketConnections:
          return err("Maximum concurrent WebSocket connections limit reached")

        let targetNode = WebSocket(url: url) # TODO: Protocols
        let ws = newWebSocket(renderer.loader, url)
        ws.callbacks.opened = proc(_: WebSocketClient) {.gcsafe.} =
          let fd = ws.getFd()

          if !fd:
            warn "Failed to register WebSocket, initialization seems to have failed"
            return

          let registerRes =
            renderer.eventLoop.register(websocket(&fd), {EventMode.Input})

          if !registerRes:
            warn "Failed to register WebSocket file descriptor into event loop, continuing anyways.",
              url = ws.url, state = ws.state, msg = registerRes.error()

          # HACK: I'm sure there's a better way to plug in web API bindings' dispatchers
          onopen(targetNode)

        ws.callbacks.textFrame = proc(_: WebSocketClient, text: string) =
          onrecv(targetNode, text)

        ws.callbacks.error = proc(_: WebSocketClient, error: string) =
          onerror(targetNode, error)

        ws.callbacks.closed = proc(
            _: WebSocketClient, wasClean: bool, code: uint16, reason: string
        ) {.gcsafe.} =
          onclose(
            targetNode, CloseEvent(wasClean: wasClean, code: code, reason: reason)
          )

        renderer.websockets[targetNode] = ws

        ok(targetNode),
      getReadyState: proc(node: WebSocket): WSClientState {.gcsafe.} =
        assert(
          renderer.websockets.contains(node),
          "Invariant: WebSocketHostCallbacks::getReadyState() got an unregistered WebSocket target given to it.",
        )

        renderer.websockets[node].state,
      send: proc(node: WebSocket, data: string) {.gcsafe.} =
        assert(
          renderer.websockets.contains(node),
          "Invariant: WebSocketHostCallbacks::send() got an unregistered WebSocket target given to it.",
        )

        let ws = renderer.websockets[node]
        if (let res = ws.send(data); !res):
          ws.failure(res.error())
      ,
    ),
    clipboard: ClipboardHostCallbacks(
      writeText: proc(promise: JSValue, rt: Runtime, text: string) =
        renderer.clipboardPromises &= ClipboardPromise(rt: rt, promise: promise)

        renderer.client.encoder.encode(MasterOp.ClipboardWriteText)
        renderer.client.encoder.push(text)
        renderer.client.encoder.push(cast[uint32](renderer.clipboardPromises.len - 1))

        discard renderer.client.send(),
      readText: proc(promise: JSValue, rt: Runtime) =
        renderer.clipboardPromises &= ClipboardPromise(rt: rt, promise: promise)

        renderer.client.encoder.encode(MasterOp.ClipboardReadText)
        renderer.client.encoder.push(cast[uint32](renderer.clipboardPromises.len - 1))

        discard renderer.client.send(),
    ),
    getTimeOrigin: proc(): int64 =
      # NOTE: This doesn't account for any new realms being created, whenever that works.
      renderer.timeOrigin,
    embedding: EmbeddingHostCallbacks(
      fire: proc(rt: Runtime, meth: string, arguments: seq[JSValue]) =
        assert(renderer.opts.embedding.enabled)
        renderer.fireEmbeddingCall(rt, meth, arguments)
    ),
  )

proc initCoreScript(view: WebRenderer) =
  proc registerCoreBindings(view: WebRenderer) =
    view.coreScript.script.rt.defineFn(
      "loadURL",
      proc() =
        {.cast(gcsafe).}:
          # I'll take my ACM Turing award tomorrow, thank you
          view.loadURL(
            view.coreScript.script.rt.toNativeURL(
              &view.coreScript.script.rt.argument(1, required = true)
            )
          ),
    )

  let stream = &view.assetProvider.openAssetStream("scripts/core.js")

  view.coreScript = HTMLScriptElement(
    script: Script(
      baseURL: parseURL("file://assets/scripts/core.js"),
      document: view.dom,
      rt: newRuntime(file = "sirius::core", ast = nil),
    )
  )
  view.registerCoreBindings()
  view.coreScript.executeScript(
    readAll(stream),
    getHostScriptingCallbacks(view),
    embeddingOpts = view.opts.embedding,
  )
  stream.close()

proc initRenderer*(ipcChannel: int32, opts: WebViewOpts): WebRenderer =
  debug "Initialize Renderer", channel = ipcChannel
  setThreadName("WebRenderer")

  when defined(siriusRendererAttachPeriod):
    let processId = getCurrentProcessId()
    for i in countDown(20, 1):
      echo &"#{i}: sudo gdb -p {processId}" # imagine using doas ;)
      sleep(1000)

  let webview = WebRenderer(
    outputManager: OutputManager(),
    client: initClient(ipcChannel),
    imageCache: newTable[string, pixie.Image](),
    failedPlaceholderImage: newImage(64, 64),
    cookieJar: loadCookieJar(),
    renderCtx: newRenderingContext(vec2(640, 480)),
    opts: opts,
  )

  webview.cookieJar.collect()
  webview.failedPlaceholderImage.fill(rgb(255, 0, 0))

  webview.fontProvider = initFontProvider(getLoaderImplementation())
  webview.assetProvider = initAssetProvider(
    AssetProviderImplementation(
      openAssetStream: proc(name: string): Option[FileStream] =
        # TODO: Proper asset providers (debug/release)
        let stream = newFileStream(&"assets/{name}")
        if stream == nil:
          warn "Cannot open asset stream", name = name
          return none(FileStream)

        debug "Opened asset stream", name = name
        some(stream)
    )
  )

  initCoreScript(webview)

  webview.renderCtx.outputManager = webview.outputManager
  webview.renderCtx.fontProvider = webview.fontProvider

  webview.loader = newResourceLoader(
    newNetworkClient(
      userAgent =
        "Mozilla/5.0 Sirius (+https://github.com/ferus-web/sirius; Wayland; Linux x86_64; rv: 0.1.0)"
    )
  )

  webview

proc getDocumentTitle(doc: dom.Document): Option[string] =
  proc walk(node: dom.Node): tuple[canContinue: bool, title: Option[string]] =
    if node of dom.Element and Element(node).tagType == TAG_TITLE:
      for child in node.childList:
        if child of dom.Text:
          return (canContinue: false, title: some(Text(child).data))

      return (canContinue: false, title: none(string)) # We must end the search anyways.

    for child in node.childList:
      let res = walk(child)
      if *res.title:
        return res
      elif not res.canContinue:
        return res

    (canContinue: true, title: none(string))

  walk(doc).title

proc resolveURLSegment*(
    view: WebRenderer, segment: string
): Result[url.URL, url.ParseError] =
  ## Given a portion of the URL (e.g `/style.css`, `index.html`, etc.) or a full,
  ## absolute URL (e.g `https://foobar.lol/style.css`), resolve a full qualified URL.
  ##
  ## If the segment is not absolute, the view's base URL's scheme and host will be prefixed to the segment.
  tryParseURL(segment, some(view.target))

proc reflow(view: WebRenderer) =
  if view.dom == nil:
    return

  let htmlElemFiltered =
    view.dom.childList.filterIt(it of dom.Element and tagType(Element(it)) == TAG_HTML)
  if htmlElemFiltered.len < 1:
    # if the DOM is empty, don't attempt to reflow it
    return

  let htmlElem = htmlElemFiltered[0] # HACK: This is stupid. Do it properly.

  view.styleMap =
    resolveStyling(htmlElem, view.dom.factory, view.userAgent, view.stylesheets)
  view.tree =
    buildLayoutTree(htmlElem, view.styleMap, view.fontProvider, view.imageCache)
  propagateStyles(view.tree, view.styleMap, view.fontProvider)

  view.renderCtx.tree = view.tree.clone()
  computeLayout(
    FlowContext(
      document: view.dom,
      availableWidth: float32(view.renderCtx.renderSize.x),
      outputManager: view.outputManager,
      fontProvider: view.fontProvider,
      parentExplicitHeight: none(float32),
      bfc: BlockFloatingContext(),
    ),
    node = view.renderCtx.tree,
    parent = vec2(0, 0),
  )
  # debugEcho dump(view.renderCtx.tree)

  view.renderCtx.imageCache = view.imageCache
  view.renderCtx.invalidate()

proc insertStyle(view: WebRenderer, element: HTMLStyleElement) =
  if view.opts.disableStyling:
    return

  let parser = newParser(newParserInput(element.textContent()))
  view.stylesheets &= parseStylesheet(parser)

proc handleHTMLLinkElement(
    view: WebRenderer, element: dom.Element, factory: dom.AtomFactory
) =
  let
    rel = element.getAttr(factory, "rel")
    href = element.getAttr(factory, "href")

  if (!rel or !href) or &rel != "stylesheet":
    return

  let relURL = view.resolveURLSegment(&href)

  info "Found external stylesheet", href = relURL
  discard view.loader.getAsyncStream(
    &relURL,
    finalize = proc(resp: Response, err: TransportError) =
      if resp.code == 200:
        let style = resp.body.stream.readAll()
        if not view.opts.disableExternalStylesheets:
          view.stylesheets &= parseStylesheet(newParser(newParserInput(style)))
          view.reflow()
      else:
        warn "Failed to fetch stylesheet, got non-200 response code.",
          code = resp.code, url = resp.url
    ,
  )

proc fetchHTMLImageResource(
    view: WebRenderer, element: tags.HTMLImageElement, factory: dom.AtomFactory
) =
  if view.opts.disableImageLoading:
    return

  let
    srcRaw = element.getAttr(factory, "src")
    src = view.resolveURLSegment(&srcRaw)

  element.src = srcRaw
  element.width = element.getUintAttr(factory, "width")
  element.height = element.getUintAttr(factory, "height")

  let dataUrlOpt = parseDataURL(&srcRaw)

  if !dataUrlOpt:
    discard view.loader.getAsyncStream(
      &src,
      finalize = proc(resp: Response, err: TransportError) =
        if err.kind != TransportErrorKind.None:
          error "Failed to fetch image", src = src, err = err.kind
          view.imageCache[&srcRaw] = view.failedPlaceholderImage
          view.renderCtx.reuploadImage(&srcRaw)
          view.reflow()
          return

        debug "Fetched image", src = &src, size = resp.body.stream.data.len
        try:
          view.imageCache[&srcRaw] = decodeImage(resp.body.stream.readAll())
        except pixie.PixieError as exc:
          error "Failed to decode image, it will not be shown!",
            err = exc.msg, src = &src, size = resp.body.stream.data.len
          view.imageCache[&srcRaw] = view.failedPlaceholderImage

        view.renderCtx.reuploadImage(&srcRaw)
        view.reflow(),
    )
  else:
    let dataUrl = &dataUrlOpt

    try:
      let decodedData = dataUrl.decodeBase64()

      if *decodedData:
        view.imageCache[&srcRaw] = decodeImage(&decodedData)
        view.renderCtx.reuploadImage(&srcRaw)
        element.document.state = NodeState.Dirty
          # TODO: Ideally, we should only mark the element that needed this as dirty. But it doesn't really matter since the document being non-clean triggers a full, untargetted reflow anyways.
      else:
        warn "Image element has data URL, but its content could not be decoded as base64.",
          failure = decodedData.error()
    except pixie.PixieError as exc:
      error "Failed to decode image, it will not be shown!",
        err = exc.msg, src = &srcRaw
      view.imageCache[&srcRaw] = view.failedPlaceholderImage

proc executeScript(
    view: WebRenderer, element: tags.HTMLScriptElement, document: dom.Document
) =
  if view.opts.disableScripting:
    return

  let srcAttr = element.getAttr(element.document.factory, "src")
  let isInline = !srcAttr

  var codeBuffer: string # TODO: Prealloc somehow?

  element.script = Script(baseURL: view.target, document: document)

  if isInline:
    for child in element.childList:
      if child of dom.Text:
        codeBuffer &= Text(child).data
  else:
    let
      resolved = view.resolveURLSegment(&srcAttr)
      async = *element.getAttr(element.document.factory, "async")

    assert(*resolved, &srcAttr)

    if not async:
      warn "TODO: Sync script fetch not supported yet, loading script asynchronously",
        src = &srcAttr

    discard view.loader.getAsyncStream(
      &resolved,
      finalize = proc(resp: Response, err: TransportError) =
        if resp.code == 200:
          if not view.opts.disableScripting:
            element.script = Script(baseURL: &resolved, document: document)
            element.executeScript(
              codeBuffer = resp.body.stream.readAll(),
              callbacks = getHostScriptingCallbacks(view),
              embeddingOpts = view.opts.embedding,
            )
            view.scripts &= element
      ,
    )

  if isInline:
    element.executeScript(
      codeBuffer = ensureMove(codeBuffer),
      callbacks = getHostScriptingCallbacks(view),
      embeddingOpts = view.opts.embedding,
    )
    view.scripts &= element

proc handleHTMLMetaElement(view: WebRenderer, element: HTMLMetaElement) =
  if !element.httpEquiv:
    return # TODO: We should probably handle other metadata tags too..

  let httpEquiv = &element.httpEquiv
  case httpEquiv
  of HTTPEquiv.Refresh:
    let dataOpt = parseRefreshData(&element.content, some(view.target))
    if !dataOpt:
      warn "Cannot handle Refresh metadata, failed to parse metadata content",
        message = dataOpt.error(), metadata = &element.content
      return

    let data = &dataOpt
    view.coreScript.script.rt.callNoRetval(
      &view.coreScript.script.rt.get("handleRefreshMeta"),
      @[
        view.coreScript.script.rt.wrap(data.time),
        view.coreScript.script.rt.transposeUrlToObject(data.urlRecord, $data.urlRecord),
      ],
    )
  else:
    warn "Ignoring unhandled http-equiv for <meta> tag", value = httpEquiv

proc loadHTMLStream(view: WebRenderer, stream: Stream) =
  let userAgent = &view.assetProvider.openAssetStream("user-agent.css")

  view.stylesheets.reset()

  view.userAgent = parseStylesheet(newParser(newParserInput(userAgent.readAll())))
  view.dom = parseHTML(
    stream,
    callbacks = MiniDOMBuilderCallbacks(
      insertStyle: proc(element: HTMLStyleElement) =
        view.insertStyle(element),
      handleLinkElement: proc(element: dom.Element, factory: dom.AtomFactory) =
        view.handleHTMLLinkElement(element, factory),
      fetchImageResource: proc(
          element: tags.HTMLImageElement, factory: dom.AtomFactory
      ) =
        view.fetchHTMLImageResource(element, factory),
      executeScript: proc(element: tags.HTMLScriptElement, document: dom.Document) =
        view.executeScript(element, document),
      handleMetaElement: proc(element: tags.HTMLMetaElement) =
        view.handleHTMLMetaElement(element),
    ),
  )
  view.dom.url = view.target

  #!fmt: off
  view.dom.cookies = view.cookieJar
    .match(view.target)
    .sortedByIt(it.path.len)
    .reversed()
  #!fmt: on

  userAgent.close()

  let title = getDocumentTitle(view.dom)
  if *title:
    view.client.setPageTitle(&title)

  # if *title:
  #  view.app.setTitle(&"{&title} — Sirius")

  if (let htmlElem = view.dom.html(); *htmlElem) and
      (let langAttrib = getAttr(&htmlElem, view.dom.factory, "lang"); *langAttrib):
    view.dom.language = langAttrib

  view.reflow()
  view.renderCtx.viewerPosition = vec2(0, 0)

  # view.app.setCursorShape(Shape.Default)

  stream.close()

proc loadImageStream(view: WebRenderer, title: string, stream: StringStream) =
  let imageViewerTemplate =
    &view.assetProvider.openAssetStream("resources/image-viewer.html")
  let viewerTemplate = imageViewerTemplate.readAll() % [title, stream.encodeBase64()]

  imageViewerTemplate.close()

  view.loadHTMLStream(newStringStream(viewerTemplate))

proc loadSiriusURL(view: WebRenderer, path: string) =
  var pageStream: Stream
  if path == "new":
    pageStream = &view.assetProvider.openAssetStream("resources/new-tab.html")
  else:
    pageStream =
      &view.assetProvider.openAssetStream("resources/invalid-internal-page.html")

  loadHTMLStream(
    view,
    newStringStream(
      pageStream.readAll().multiReplace(
        {
          "{agent.name}": branding.AgentName,
          "{agent.version}": branding.AgentVersion,
          "{view.destination}": &"sirius:{path}",
        }
      )
    ),
  )
  pageStream.close()
  return

proc loadFile(view: WebRenderer, path: string) =
  if not fileExists(path):
    loadHTMLStream(
      view,
      newStringStream(
        (&view.assetProvider.openAssetStream("resources/file-not-found.html"))
          .readAll()
          .multiReplace(
            {"{agent.name}": branding.AgentName, "{view.destination}": path}
          )
      ),
    ) # it'd be so ironic if this file didn't exist in of itself
    return

  let extension = path.splitFile().ext.strip(chars = {'.'})

  if extension == "html":
    loadHTMLStream(view, openFileStream(path))
  elif extension in ["png", "jpg", "jpeg", "webp", "gif"]:
    # NOTE: WebP support comes in later once pixie gets an update :)
    loadImageStream(view, path, newStringStream(openFileStream(path).readAll()))
  else:
    warn "Unhandled extension", ext = extension, path = path

proc showTransportErrorPage(view: WebRenderer, url: URL, err: TransportError) =
  let errorTemplateFile = &view.assetProvider.openAssetStream(
    case err.kind
    of TransportErrorKind.DNS: "resources/dns-error.html"
    of TransportErrorKind.TLS: "resources/tls-error.html"
    else: "resources/network-error.html"
  )
  var errorTemplate =
    errorTemplateFile.readAll() %
    [err.message, &"TransportErrorKind::{err.kind}", &url.hostname()]
  errorTemplateFile.close()

  loadHTMLStream(view, newStringStream(ensureMove(errorTemplate)))

proc cleanup(view: WebRenderer) =
  debug "Cleaning up resources from previous page"
  if view.dom == nil:
    debug "Nothing to cleanup."
    return

  # TODO: Ideally, we should handle this in Bali alongside freeing the JIT buffers
  for scriptElement in view.scripts:
    # Free memory used by JIT assemblers
    when hasJITSupport and defined(amd64):
      scriptElement.script.rt.vm.baseline.s.release()
      scriptElement.script.rt.vm.midtier.s.release()

  view.realm.heap.release()
  view.scripts.reset()

proc parseAndHandleCookie(view: WebRenderer, cookieStr: string) =
  let parsed = parseCookie(view.target, cookieStr)
  if !parsed:
    warn "Failed to parse cookie! Is it malformed?", buffer = cookieStr
    return

  view.dom.cookies &= &parsed

proc handleResponseHeaders(view: WebRenderer, headers: HttpHeaders) =
  for hdr in headers:
    if cmpIgnoreCase(hdr.name, "set-cookie") == 0:
      view.parseAndHandleCookie(hdr.value)

proc loadStream(view: WebRenderer, resp: Response) =
  view.handleResponseHeaders(resp.headers)

  let contentType = resp.contentType()

  if !contentType:
    # If there's no Content-Type, we're probably best off assuming this is HTML.
    view.loadHTMLStream(resp.body.stream)
    return

  view.renderCtx.invalidate()

  case &contentType
  of MimeType.HTML:
    view.loadHTMLStream(resp.body.stream)
    return
  of MimeType.JPEG, MimeType.PNG, MimeType.WebP:
    view.loadImageStream((&resp.url).pathname.strip(chars = {'/'}), resp.body.stream)
  else:
    warn "Unhandled content type", typ = &contentType

proc buildRequestHeaders(view: WebRenderer, url: URL): HttpHeaders =
  let cookies = view.cookieJar.match(url)
  var cookieBuffer: string # TODO: Preallocate

  let cookiesList = reversed(cookies.sortedByIt(it.path.len))

  for i, cookie in cookiesList:
    cookieBuffer &= cookie.serialize(last = i == cookiesList.len - 1)

  var headers = emptyHttpHeaders()
  headers["Set-Cookie"] = ensureMove(cookieBuffer)

  ensureMove(headers)

proc loadUrl(view: WebRenderer, url: URL) =
  info "Loading page", dest = url

  view.target = url
  # view.app.setCursorShape(Shape.Progress)

  view.dom = Document(url: url)
  discard view.loader.getAsyncStream(
    url = url,
    timeoutMs = 60000,
    headers = view.buildRequestHeaders(url),
    finalize = proc(resp: Response, err: TransportError) =
      if err.kind == TransportErrorKind.None:
        info "Loaded document", dest = url
        view.loadStream(resp)
      else:
        error "An error occurred while fetching the requested content",
          message = err.message
        view.showTransportErrorPage(url, err),
  )

proc loadNotSpecialURL(view: WebRenderer, target: URL) =
  # It'd be so much nicer if these were called special URLs, but sadly I didn't write this spec. :(

  if target.scheme == "sirius":
    loadSiriusURL(view, target.pathname)

proc loadPage*(view: WebRenderer, target: url.URL) =
  view.target = target
  view.realm = newRealm()
    # TODO: Can all scripts in the same context share one realm, hopefully?
  view.timeOrigin = getMonoTime().ticks()
    # The time of origin is basically whenever we created the realm.
  debug "Load page", target = view.target, scheme = view.target.scheme

  view.client.updateNavigation(view.target)

  case getSchemeType(view.target)
  of SchemeType.Ws, SchemeType.Ftp, SchemeType.Wss:
    assert off, "Not supported"
  of SchemeType.NotSpecial:
    loadNotSpecialURL(view, view.target)
  of SchemeType.Http, SchemeType.Https:
    loadURL(view, view.target)
  of SchemeType.File:
    loadFile(
      view,
      view.target.host &
        (if view.target.pathname.len > 1: view.target.pathname
        else: newString(0)),
    )

proc applyCursorState(view: WebRenderer, layoutNode: LayoutNode) =
  if !layoutNode.cursor:
    return

  # HACK: This is just here to handle button input elements for now. Fix it once the CSS side can handle this.
  if layoutNode.domNode of tags.HTMLInputElement and
      HTMLInputElement(layoutNode.domNode).kind in
      [some(InputKind.Submit), some(InputKind.Button)]:
    view.client.setPCursorShape(cast[uint8](CursorPredefined.Grabbing))
    return

  let cursor = &layoutNode.cursor
  if *cursor.predefined:
    let predef = &cursor.predefined
    if view.lastCursorPredef != predef:
      view.lastCursorPredef = predef
      view.client.setPCursorShape(cast[uint8](predef))

proc submitInputElement(view: WebRenderer, element: HTMLInputElement) =
  let ownerOpt = element.resetFormOwner()

  if !ownerOpt:
    return

  # FIXME: This isn't compliant yet. It just works for some cases.

  let owner = &ownerOpt

  if dispatchEvent(owner, "submit", undefined(view.realm.heap)):
    return

  let meth = owner.meth.get(otherwise = FormMethod.Get)
  var target =
    if *owner.action:
      &view.resolveURLSegment(&owner.action)
    else:
      view.target

  case meth
  of FormMethod.Get:
    target.query = some(&collectAndEncodeForm(owner))

    view.loadURL(ensureMove(target))
      # sigh... i know this isn't the right way. want to fight me about it?
  else:
    warn "Unhandled form method, ignoring submission attempt",
      meth = meth, action = target

proc handleFocusedDomElement(
    view: WebRenderer,
    layoutNode: LayoutNode,
    element: dom.Element,
    clicked: bool = false,
): bool {.discardable.} =
  applyCursorState(view, layoutNode)
  let coords = ivec2(view.cursor)

  discard dispatchEvent(
    layoutNode.domNode,
    "mousemove",
    newMouseEvent(
      screenCoords = coords,
      clientCoords = coords,
      layerCoords = coords,
      button = 0,
      buttons = 1,
    ),
  )

  var statusText: Option[string]
  if view.dom.factory != nil and layoutNode.domNode != nil and
      layoutNode.domNode of dom.Element and
      Element(layoutNode.domNode).tagType() == TAG_A:
    # TODO: rate-limit this.
    let href = Element(layoutNode.domNode).getAttr(view.dom.factory, "href")

    if *href:
      statusText = some(serialize(&view.resolveURLSegment(&href)))

  view.client.updateStatusBar(text = ensureMove(statusText))

  if clicked:
    if dispatchEvent(
      layoutNode.domNode,
      "click",
      newMouseEvent(
        screenCoords = coords,
        clientCoords = coords,
        layerCoords = coords,
        button = 0, # TODO: Make this and `buttons` non-magicky...
        buttons = 1,
      ),
    ):
      # If JS code ends up handling this event and asks us to prevent
      # default behavior, we must comply (albeit this is not fully implemented yet) 
      return

    if element of tags.HTMLAnchorElement:
      let anchorElement = HTMLAnchorElement(element)
      if *anchorElement.href:
        # TODO: The styling engine needs to support :not so that if an anchor element
        # doesn't have a href, it should _NOT_ appear as clickable due to `cursor: pointer`
        # in Sirius' UA stylesheet globally applied to all anchors.
        loadURL(view, &view.resolveURLSegment(&anchorElement.href))
    elif element of tags.HTMLInputElement:
      let inputElement = HTMLInputElement(element)
      let kind =
        if *inputElement.kind:
          &inputElement.kind
        else:
          InputKind.Text

      case kind
      of InputKind.Submit:
        submitInputElement(view, inputElement)
      else:
        discard

    view.keyboardFocusedElement = some(element)
    return true

proc handleFocusedElement(view: WebRenderer, clicked: bool = false) =
  if !view.focusedElement:
    return

  let elem = &view.focusedElement
  if elem.domNode of dom.Element:
    handleFocusedDomElement(view, elem, Element(elem.domNode), clicked = clicked)

proc handleWindowResize(view: WebRenderer, viewportSize: IVec2) =
  view.renderCtx.resize(vec2(viewportSize))
  view.reflow()

proc executeOneMacrotask(view: WebRenderer) =
  let currTime = getMonoTime()
  if view.coreScript.script.rt.macrotaskQueue.len > 0 and (
    let front = view.coreScript.script.rt.macrotaskQueue.peekFirst().addr
    front.deadline <= currTime
  ):
    view.coreScript.script.rt.callNoRetval(front.callback)

    if not front.flags.contains(TaskFlag.Immortal):
      discard view.coreScript.script.rt.macrotaskQueue.popFirst()

  for scriptElem in view.scripts:
    if scriptElem.script.rt.macrotaskQueue.len > 0 and (
      let front = scriptElem.script.rt.macrotaskQueue.peekFirst().addr
      front.deadline <= currTime
    ):
      scriptElem.script.rt.callNoRetval(front.callback)
      front.deadline = currTime + front.delay

      if not front.flags.contains(TaskFlag.Immortal):
        discard scriptElem.script.rt.macrotaskQueue.popFirst()

proc executeMicrotasks(view: WebRenderer) =
  # TODO: Ideally, we should comply to the spec and call this at specific boundaries, but this'll suffice for now. :P

  for scriptElem in view.scripts:
    # debugEcho $scriptElem.script.baseUrl & " has " &
    #  $scriptElem.script.rt.microtaskQueue.len & " tasks"
    scriptElem.script.rt.drainMicrotasks()

proc poll*(view: WebRenderer) =
  view.loader.poll()
  view.progress = view.loader.pendingAssets.len > 0 or view.loader.retryQueue.len > 0

  view.executeOneMacrotask()
  view.executeMicrotasks()

proc handleKeyboardEvent(view: WebRenderer, key, keycode: string, repeat: bool) =
  if *view.keyboardFocusedElement:
    let element = &view.keyboardFocusedElement

    if dispatchEvent(
      element, "keydown", newKeyboardEvent(key = key, code = keycode, repeat = repeat)
    ):
      return

    if element of HTMLInputElement:
      let inputElement = HTMLInputElement(element)
      if key == "Backspace":
        if inputElement.inputBuffer.len > 0:
          inputElement.inputBuffer =
            inputElement.inputBuffer[0 ..< inputElement.inputBuffer.len - 1]

          view.reflow()
        return

      if key notin [
        "Enter", "Escape", "Backspace", "Tab", "ArrowUp", "ArrowDown", "ArrowLeft",
        "ArrowRight", "Shift", "Control", "Alt",
      ]:
        inputElement.inputBuffer &= key
        view.reflow()

  if key == "Tab":
    view.renderCtx.paintDebugBounds = not view.renderCtx.paintDebugBounds
    view.reflow()

proc handleClipboardWriteAck(view: WebRenderer, promiseId: uint32) =
  let promise = view.clipboardPromises[promiseId]
  FulfillPromise(promise.rt, promise.promise, undefined(promise.rt))

  view.clipboardPromises.delete(promiseId)

proc handleClipboardReadAck(view: WebRenderer, promiseId: uint32, data: string) =
  let promise = view.clipboardPromises[promiseId]

  # 1. Resolve p with v.
  # 2. Return p.
  FulfillPromise(promise.rt, promise.promise, promise.rt.wrap(data))

  view.clipboardPromises.delete(promiseId)

proc handleClipboardWriteNack(view: WebRenderer, promiseId: uint32) =
  let promise = view.clipboardPromises[promiseId]
  RejectPromise(promise.rt, promise.promise, promise.rt.wrap("Operating system error"))
    # TODO: Maybe give proper errors?

  view.clipboardPromises.delete(promiseId)

proc handleClipboardReadNack(view: WebRenderer, promiseId: uint32) =
  let promise = view.clipboardPromises[promiseId]
  RejectPromise(promise.rt, promise.promise, promise.rt.wrap("Operating system error"))
    # TODO: Same as above.

  view.clipboardPromises.delete(promiseId)

when ShareFramesThroughMemory:
  const AB24Fourcc = 0x34324241'u32
    ## DRM_FORMAT_ABGR8888: R, G, B, A bytes in memory, like Pixie's `ColorRGBX`.

  proc copyFrameToMemory(image: Image): int32 =
    ## Copies `image` into a new anonymous memory file, returning its descriptor or -1.
    let
      bytes = image.width * image.height * sizeof(ColorRGBX)
      fd = nix.memfd_create("sirius-frame", nix.MFD_CLOEXEC)

    if fd < 0:
      warn "Could not create frame memory", error = osErrorMsg(osLastError())
      return -1

    if posix.ftruncate(fd, Off(bytes)) != 0:
      warn "Could not size frame memory", error = osErrorMsg(osLastError())
      discard posix.close(fd)
      return -1

    let address = posix.mmap(nil, bytes, PROT_READ or PROT_WRITE, MAP_SHARED, fd, 0)
    if address == MAP_FAILED:
      warn "Could not map frame memory", error = osErrorMsg(osLastError())
      discard posix.close(fd)
      return -1

    copyMem(address, image.data[0].addr, bytes)
    discard posix.munmap(address, bytes)
    fd

  proc drawMemoryFrame(view: WebRenderer) =
    ## Reads the rendered frame back and shares it with the master as anonymous memory.
    var image: Image
    try:
      let frame = view.renderCtx.fig.takeSharedFrame()
        # waits for rendering to finish; the dmabuf itself is not needed
      frame.close()
      image = view.renderCtx.fig.takeScreenshot(readFront = false)
    except CatchableError as exc:
      warn "Could not read back frame", error = exc.msg
      return

    if image.width <= 0 or image.height <= 0:
      return

    let fd = copyFrameToMemory(image)
    if fd < 0:
      return
    defer:
      discard posix.close(fd) # the master receives its own copy

    # The consumer closes the write end when its imported texture is destroyed.
    var releasePipe: array[2, cint]
    if pipe2(releasePipe, O_CLOEXEC) != 0:
      warn "Could not create graphics lease pipe", error = osErrorMsg(osLastError())
      return
    defer:
      discard posix.close(releasePipe[1])

    let
      size = ivec2(image.width.int32, image.height.int32)
      stride = uint32(image.width * sizeof(ColorRGBX))

    if size != view.lastFrameSize:
      view.lastFrameSize = size
      view.client.targetResized(size, stride)

    view.client.useGraphicsFD(
      size,
      stride,
      0'u32,
      AB24Fourcc,
      0'u64,
      FileDescriptor(fd),
      FileDescriptor(releasePipe[1]),
    )
    view.frameLeases.add((SharedFrame(nil), releasePipe[0]))

proc drawSharedFrame(view: WebRenderer) =
  defer:
    view.client.frameDrawn()

  var i = view.frameLeases.high
  while i >= 0:
    let (frame, releaseFd) = view.frameLeases[i]
    var status = TPollfd(fd: releaseFd)
    if posix.poll(status.addr, 1, 0) > 0 and (status.revents and POLLHUP) != 0:
      frame.close()
      discard posix.close(releaseFd)
      view.frameLeases.del(i)
    dec i

  if view.dom != nil and view.dom.state != NodeState.None:
    view.reflow()
    view.dom.state = NodeState.None

  try:
    view.renderCtx.drawTree()
  except SharedFrameBusyError:
    # GTK still holds both buffers. The next frame request can retry.
    return

  when ShareFramesThroughMemory:
    view.drawMemoryFrame()
    return

  let frame = view.renderCtx.fig.takeSharedFrame()
  let info = frame.sharedDescriptor().dmabuf
  let size = ivec2(info.width.int32, info.height.int32)

  # The consumer closes the write end when its imported texture is destroyed.
  var releasePipe: array[2, cint]
  if pipe2(releasePipe, O_CLOEXEC) != 0:
    warn "Could not create graphics lease pipe", error = osErrorMsg(osLastError())
    frame.close()
    return
  defer:
    discard posix.close(releasePipe[1])

  if size != view.lastFrameSize:
    view.lastFrameSize = size
    view.client.targetResized(size, info.stride)

  view.client.useGraphicsFD(
    size,
    info.stride,
    info.offset,
    info.fourcc,
    info.modifier,
    FileDescriptor(info.fd),
    FileDescriptor(releasePipe[1]),
  )
  view.frameLeases.add((frame, releasePipe[0]))

proc handleIPCMessage(view: WebRenderer) =
  let msgOpt = view.client.blockForMessage(RenderOp)
  if !msgOpt:
    # The master exited, we probably should, too.
    view.running = false
    return

  let msg = &msgOpt
  case msg.op
  of RenderOp.GotoURL:
    view.loadPage(&msg.argument(0, url.URL))
  of RenderOp.DrawFrame, RenderOp.SendGraphicsFD:
    view.drawSharedFrame()
  of RenderOp.Close:
    view.running = false
  of RenderOp.ResizeRenderTarget:
    let dims = &msg.argument(0, vmath.IVec2)
    if dims.x > 0 and dims.y > 0 and vec2(dims) != view.renderCtx.renderSize:
      handleWindowResize(view, dims)
    view.drawSharedFrame()
  of RenderOp.ViewportScroll:
    let scrollVel = &msg.argument(0, vmath.Vec2)
    view.renderCtx.scrollVelocity = scrollVel.y * 0.25'f32 # TODO: horizontal scrolling
  of RenderOp.CursorMotion:
    let cursorPos = &msg.argument(0, vmath.Vec2)
    view.cursor = cursorPos

    let lastFocused = view.focusedElement
    if view.renderCtx.tree != nil:
      view.focusedElement = hitTest(view, view.renderCtx.tree, view.cursor)

    handleFocusedElement(view, clicked = false)
  of RenderOp.CursorClick:
    handleFocusedElement(view, clicked = true)
  of RenderOp.KeyPressed:
    handleKeyboardEvent(
      view,
      key = &msg.argument(0, string),
      keycode = &msg.argument(1, string),
      repeat = &msg.argument(2, bool),
    )
  of RenderOp.ClipboardWriteAck:
    let promiseId = &msg.argument(0, uint32)

    handleClipboardWriteAck(view, promiseId)
  of RenderOp.Exit:
    view.running = false
  of RenderOp.InsertScript:
    assert(view.opts.embedding.enabled)

    executor.executeScript(
      element = HTMLScriptElement(
        script: Script(baseURL: &msg.argument(0, url.URL), document: view.dom)
      ),
      codeBuffer = &msg.argument(1, string),
      callbacks = getHostScriptingCallbacks(view),
      embeddingOpts = view.opts.embedding,
    )
  of RenderOp.ClipboardReadAck:
    let
      promiseId = &msg.argument(0, uint32)
      data = &msg.argument(1, string)

    handleClipboardReadAck(view, promiseId, data)
  of RenderOp.ClipboardReadNack:
    let promiseId = &msg.argument(0, uint32)
    handleClipboardReadNack(view, promiseId)
  of RenderOp.ClipboardWriteNack:
    let promiseId = &msg.argument(0, uint32)
    handleClipboardWriteNack(view, promiseId)

proc loop*(view: WebRenderer): int =
  info "Entering main loop"

  let loop = initEventLoop()
  if !loop:
    fatal "initEventLoop() has failed.", msg = loop.error()
    return -1

  view.eventLoop = &loop
  if (let res = view.eventLoop.register(ipc(view.client.fd), {EventMode.Input}); !res):
    fatal "Failed to register IPC channel into event loop", msg = res.error()
    return -1

  view.running = true

  while view.running:
    view.poll()

    let events = view.eventLoop.wait()
    if !events:
      warn "EventLoop::wait() failed!", msg = events.error()
      continue

    for event in &events:
      case event.trigger.kind
      of TriggerKind.IPC:
        handleIPCMessage(view)
      of TriggerKind.WebSocket:
        for _, ws in view.websockets:
          if &ws.getFd() == event.trigger.fd:
            ws.handleMessage()
            break

  info "Exiting main loop"
  for (frame, releaseFd) in view.frameLeases:
    frame.close()
    discard posix.close(releaseFd)
  view.frameLeases.setLen(0)
  view.renderCtx.fig.closeSharedFrameRenderer()

  if view.dom != nil:
    print view.dom.cookies
    if *view.target.hostname:
      view.cookieJar.domains[&view.target.hostname] = view.dom.cookies

  view.cookieJar.collect()
  view.cookieJar.write()
  return 0
