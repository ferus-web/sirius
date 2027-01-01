## GTK4 browser shell implementation
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import std/[options, posix, strformat, unicode]
import pkg/[shakar, results, chronicles, vmath, url]
import components/synapse/types, components/impure/gtk
import components/css/types
import ../webview/[core, types], ../argparser

logScope:
  topics = "browser/app"

type
  BrowserTab = ref object
    id: TabID

    tabPage: ptr EGtkWidget
    container: ptr EGtkWidget
    viewport: ptr GtkPicture

    dead: bool
    frameAcked: bool
    viewportSize: vmath.IVec2

  BrowserState = ref object
    view: WebView
    args: argparser.Input

    window: ptr EGtkWidget
    mainBox: ptr EGtkWidget
    tabBar, tabView: ptr EGtkWidget
    urlBar: ptr EGtkWidget
    clipboard: ptr GdkClipboard

    statusBar*: ptr EGtkWidget
    statusLabel*: ptr EGtkWidget

    tabs: seq[BrowserTab]
    tab: BrowserTab

    scrollDelta: vmath.Vec2

proc userNavigationRequest(state: BrowserState, target: string) =
  # TODO: Document the algorithm behind this somewhere

  # 1. If `target` can be parsed as a URL with no errors, the happy path is to be executed: navigate directly to its parsed representation.
  let parsedHappy = tryParseURL(target)
  if *parsedHappy:
    state.view.loadURL(state.tab.id, &parsedHappy)
    return

  template navigateTo(src: string) =
    let parsed = tryParseURL(src)
    if *parsed:
      state.view.loadURL(state.tab.id, &parsed)
      return

  # 2. Otherwise, try to correct the input as per the error observed during initial parsing. This is mostly based off of my inference as to where most people go wrong (or even just slightly off) while typing URLs :P
  # a. If the scheme is missing, prepend "https://" to the URL.
  if parsedHappy.error() == ParseError.MissingSchemeNonRelativeUrl:
    navigateTo &"https://{target}"

  # TODO: maybe there are other common gotchas we could add here?

  # 3. If all normalization attempts fail, navigate to the user's preferred search engine,
  # with `target` becoming the search query.

  # TODO: do that.

type TextureFds = object
  dma, release: cint

proc releaseTexture(data: pointer) {.cdecl, raises: [].} =
  let fds = cast[ptr TextureFds](data)
  discard posix.close(fds.dma)
  discard posix.close(fds.release)
  deallocShared(fds)

type MappedTexture = object
  fds: ptr TextureFds
  address: pointer
  size: int

proc releaseMappedTexture(data: pointer) {.cdecl, raises: [].} =
  let mapped = cast[ptr MappedTexture](data)
  discard posix.munmap(mapped.address, mapped.size)
  releaseTexture(mapped.fds)
  deallocShared(mapped)

var dmabufImportUnavailable = defined(freebsd)
  ## Set once GTK fails to import a dmabuf. Frames are then mapped and uploaded
  ## from memory. FreeBSD's GTK has no dmabuf support, so its renderers send
  ## anonymous memory instead.

proc memoryFormatForFourcc(fourcc: uint32): Option[int32] =
  ## Maps little-endian DRM fourccs onto GDK memory formats.
  case fourcc
  of 0x34325241'u32:
    some(GDK_MEMORY_B8G8R8A8_PREMULTIPLIED)
  # AR24, ARGB8888
  of 0x34325258'u32:
    some(GDK_MEMORY_B8G8R8X8)
  # XR24, XRGB8888
  of 0x34324241'u32:
    some(GDK_MEMORY_R8G8B8A8_PREMULTIPLIED)
  # AB24, ABGR8888
  of 0x34324258'u32:
    some(GDK_MEMORY_R8G8B8X8)
  # XB24, XBGR8888
  else:
    none(int32)

proc buildMappedTexture(view: WebView, fds: ptr TextureFds): ptr GdkTexture =
  ## Maps a linear dmabuf and wraps it in a memory texture without copying it.
  ## The mapping and descriptors are released along with the texture.
  let format = memoryFormatForFourcc(view.bufferFourcc)
  if !format or view.bufferModifier != 0'u64:
    warn "Cannot map frame for this buffer layout",
      fourcc = view.bufferFourcc, modifier = view.bufferModifier
    return nil

  let
    offset = int(view.bufferOffset)
    size = offset + int(view.bufferStride) * int(view.bufferSize.y)
    address = posix.mmap(nil, size, PROT_READ, MAP_SHARED, fds.dma, 0)

  if address == MAP_FAILED:
    warn "Cannot map frame", error = $posix.strerror(posix.errno)
    return nil

  let mapped = cast[ptr MappedTexture](allocShared0(sizeof(MappedTexture)))
  mapped[] = MappedTexture(fds: fds, address: address, size: size)

  let bytes = g_bytes_new_with_free_func(
    cast[pointer](cast[uint](address) + uint(offset)),
    csize_t(size - offset),
    releaseMappedTexture,
    mapped,
  )
  result = gdk_memory_texture_new(
    view.bufferSize.x, view.bufferSize.y, &format, bytes, csize_t(view.bufferStride)
  )
  g_bytes_unref(bytes)

proc reconstructViewport(view: WebView, tab: BrowserTab) =
  if view.bufferFd < 0:
    return

  if view.bufferSize.x <= 0 or view.bufferSize.y <= 0:
    view.releaseGraphicsFrame()
    return

  let fds = cast[ptr TextureFds](allocShared0(sizeof(TextureFds)))
  fds[] = TextureFds(dma: view.bufferFd, release: view.bufferReleaseFd)
  view.bufferFd = -1
  view.bufferReleaseFd = -1

  if dmabufImportUnavailable:
    let texture = view.buildMappedTexture(fds)
    if texture != nil:
      gtk_picture_set_paintable(tab.viewport, texture)
      g_object_unref(texture)
    else:
      releaseTexture(fds)
    return

  let builder = gdk_dmabuf_texture_builder_new()
  defer:
    g_object_unref(builder)
  gdk_dmabuf_texture_builder_set_display(builder, gdk_display_get_default())
  gdk_dmabuf_texture_builder_set_width(builder, uint32(view.bufferSize.x))
  gdk_dmabuf_texture_builder_set_height(builder, uint32(view.bufferSize.y))
  gdk_dmabuf_texture_builder_set_fourcc(builder, view.bufferFourcc)
  gdk_dmabuf_texture_builder_set_modifier(builder, view.bufferModifier)
  gdk_dmabuf_texture_builder_set_n_planes(builder, 1)
  gdk_dmabuf_texture_builder_set_fd(builder, 0, fds.dma)
  gdk_dmabuf_texture_builder_set_stride(builder, 0, view.bufferStride)
  gdk_dmabuf_texture_builder_set_offset(builder, 0, view.bufferOffset)

  var err: pointer
  let texture = gdk_dmabuf_texture_builder_build(builder, releaseTexture, fds, err.addr)

  if texture != nil:
    gtk_picture_set_paintable(tab.viewport, texture)
    g_object_unref(texture)
  else:
    if err != nil:
      g_error_free(err)

    # Fall back to uploading the frame from memory, now and for later frames.
    warn "Cannot import frame as a dmabuf, uploading frames from memory instead"
    dmabufImportUnavailable = true
    let mappedTexture = view.buildMappedTexture(fds)
    if mappedTexture != nil:
      gtk_picture_set_paintable(tab.viewport, mappedTexture)
      g_object_unref(mappedTexture)
    else:
      releaseTexture(fds)

proc onFrameTick(
    widget: ptr EGtkWidget, frameClock: ptr GdkFrameClock, userData: pointer
): int32 {.cdecl.} =
  let browser = cast[BrowserState](userData)
  if widget != browser.tab.container:
    # If we're an unfocused tab, don't bother sending any IPC calls or anything.
    # let the renderer process rest :3
    return G_SOURCE_CONTINUE

  if browser.tab.dead:
    browser.view.step()
    return G_SOURCE_CONTINUE

  let currSize = ivec2(
    gtk_widget_get_width(cast[ptr EGtkWidget](browser.tab.viewport)),
    gtk_widget_get_height(cast[ptr EGtkWidget](browser.tab.viewport)) + 1,
  )

  if currSize.x == 0 or currSize.y == 0:
    return G_SOURCE_CONTINUE

  if browser.tab.frameAcked:
    if currSize != browser.tab.viewportSize:
      browser.view.resizeRenderTarget(browser.tab.id, currSize)
    else:
      browser.view.requestFrame(browser.tab.id)
    browser.tab.frameAcked = false

  if browser.scrollDelta.x != 0'f32 or browser.scrollDelta.y != 0'f32:
    # TODO: maybe if only one of them (likely) got changed, we can only send the one
    # changed via specialized horizontal/vertical IPC calls so we only ship one f32 instead
    # of two, even when not required?
    browser.view.scroll(browser.tab.id, browser.scrollDelta)
    browser.scrollDelta.reset()

  gtk_widget_queue_draw(cast[ptr EGtkWidget](browser.tab.viewport))
  browser.view.step()

  return G_SOURCE_CONTINUE

proc onScroll(widget: ptr EGtkWidget, dx, dy: float64, userData: pointer) {.cdecl.} =
  let browser = cast[BrowserState](userData)
  browser.scrollDelta += vec2(dx, dy)

proc onCursorMotion(
    widget: ptr EGtkWidget, x, y: float64, userData: pointer
) {.cdecl.} =
  let browser = cast[BrowserState](userData)
  browser.view.moveCursor(browser.tab.id, vec2(x, y))

proc onCursorClick(
    widget: ptr EGtkWidget, nPress: int32, x, y: float64, userData: pointer
) {.cdecl.} =
  let browser = cast[BrowserState](userData)
  browser.view.click(browser.tab.id)

proc keyvalToDomKey(keyval: uint32): string =
  if keyval == GDK_KEY_Return or keyval == GDK_KEY_KP_Enter:
    return "Enter"
  elif keyval == GDK_KEY_Escape:
    return "Escape"
  elif keyval == GDK_KEY_BackSpace:
    return "Backspace"
  elif keyval == GDK_KEY_Tab:
    return "Tab"
  elif keyval == GDK_KEY_Up:
    return "ArrowUp"
  elif keyval == GDK_KEY_Down:
    return "ArrowDown"
  elif keyval == GDK_KEY_Left:
    return "ArrowLeft"
  elif keyval == GDK_KEY_Right:
    return "ArrowRight"
  elif keyval == GDK_KEY_Shift_L or keyval == GDK_KEY_Shift_R:
    return "Shift"
  elif keyval == GDK_KEY_Control_L or keyval == GDK_KEY_Control_R:
    return "Control"
  elif keyval == GDK_KEY_Alt_L or keyval == GDK_KEY_Alt_R:
    return "Alt"
  else:
    let codepoint = gdk_keyval_to_unicode(keyval)
    if codepoint >= 0x20'u32 and codepoint != 0x7f'u32:
      return $Rune(codepoint)

    "Unidentified"

proc onKeyPress(
    widget: ptr EGtkWidget,
    keyval: uint32,
    keycode: uint32,
    state: uint32,
    userData: pointer,
): int32 {.cdecl.} =
  let browser = cast[BrowserState](userData)

  browser.view.pressKey(
    id = browser.tab.id,
    key = keyvalToDomKey(keyval),
    keycode = newString(0), # TODO
    repeat = false,
  )

proc interactionNewTab(browser: BrowserState) =
  let container = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)
  gtk_widget_set_hexpand(container, true)
  gtk_widget_set_vexpand(container, true)

  let tab = BrowserTab(
    id: browser.view.createTab(),
    container: container,
    viewport: cast[ptr GtkPicture](gtk_picture_new()),
    frameAcked: true,
  )
  browser.tabs &= tab
  browser.tab = tab

  gtk_widget_set_hexpand(cast[ptr EGtkWidget](tab.viewport), true)
  gtk_widget_set_vexpand(cast[ptr EGtkWidget](tab.viewport), true)
  gtk_picture_set_can_shrink(cast[ptr GtkPicture](tab.viewport), true)

  gtk_widget_set_focusable(cast[ptr EGtkWidget](tab.viewport), true)

  let scrollCtrl = gtk_event_controller_scroll_new(3)
  discard g_signal_connect_data(
    scrollCtrl, "scroll", cast[pointer](onScroll), cast[pointer](browser), nil, 0
  )
  gtk_widget_add_controller(cast[ptr EGtkWidget](tab.viewport), scrollCtrl)

  let motionCtrl = gtk_event_controller_motion_new()
  discard g_signal_connect_data(
    motionCtrl, "motion", cast[pointer](onCursorMotion), cast[pointer](browser), nil, 0
  )
  gtk_widget_add_controller(cast[ptr EGtkWidget](tab.viewport), motionCtrl)

  discard gtk_widget_add_tick_callback(
    tab.container, onFrameTick, cast[pointer](browser), nil
  )

  let clickGest = gtk_gesture_click_new()
  gtk_gesture_single_set_button(clickGest, GDK_BUTTON_PRIMARY)
  discard g_signal_connect_data(
    clickGest, "pressed", cast[pointer](onCursorClick), cast[pointer](browser), nil, 0
  )
  gtk_widget_add_controller(
    cast[ptr EGtkWidget](tab.viewport), cast[ptr GtkEventController](clickGest)
  )

  let keyCtrl = gtk_event_controller_key_new()
  discard g_signal_connect_data(
    keyCtrl, "key-pressed", cast[pointer](onKeyPress), cast[pointer](browser), nil, 0
  )
  gtk_widget_add_controller(cast[ptr EGtkWidget](tab.viewport), keyCtrl)

  gtk_box_append(
    cast[ptr EGtkWidget](tab.container), cast[ptr EGtkWidget](tab.viewport)
  )

  discard gtk_widget_grab_focus(cast[ptr EGtkWidget](tab.viewport))

  browser.tab.tabPage = adw_tab_view_append(browser.tabView, tab.container)
  adw_tab_page_set_title(browser.tab.tabPage, cstring("New Tab"))
  adw_tab_view_set_selected_page(browser.tabView, browser.tab.tabPage)

proc showDeadTabPage(browser: BrowserState)

proc interactionSwitchTab(browser: BrowserState, tab: BrowserTab) =
  browser.tab = tab

  if browser.tab.dead:
    showDeadTabPage(browser)
    return

proc setStatusText*(browser: BrowserState, text: Option[string] = none(string)) =
  if browser.statusBar == nil or browser.statusLabel == nil:
    return

  if *text:
    gtk_label_set_label(browser.statusLabel, cstring(&text))
    gtk_widget_set_visible(browser.statusBar, true)
  else:
    gtk_widget_set_visible(browser.statusBar, false)

proc interactionCloseTab*(browser: BrowserState, tab: BrowserTab) =
  browser.view.exit(tab.id)

proc onActivate(app: ptr AdwApplication, userData: pointer) {.cdecl.} =
  let browser = cast[BrowserState](userData)

  browser.window = adw_application_window_new(app)
  gtk_window_set_default_size(browser.window, 640, 480)

  let mainBox = gtk_box_new(1, 0)
  browser.mainBox = mainBox

  adw_application_window_set_content(browser.window, mainBox)

  let headerBar = adw_header_bar_new()

  let newTabBtn = gtk_button_new_from_icon_name("tab-new-symbolic")
  gtk_widget_set_tooltip_text(newTabBtn, "New Tab")
  adw_header_bar_pack_start(headerBar, newTabBtn)

  discard g_signal_connect_data(
    newTabBtn,
    "clicked",
    cast[pointer](proc(btn: ptr EGtkWidget, userData: pointer) {.cdecl.} =
      let browser = cast[BrowserState](userData)
      interactionNewTab(browser)),
    cast[pointer](browser),
    nil,
    0,
  )

  browser.urlBar = gtk_entry_new()
  gtk_entry_set_placeholder_text(browser.urlBar, "Enter URL")
  gtk_widget_set_size_request(browser.urlBar, 400, -1)
  gtk_widget_set_hexpand(browser.urlBar, true)
  gtk_widget_set_vexpand(browser.urlBar, false)

  discard g_signal_connect_data(
    browser.urlBar,
    "activate",
    cast[pointer](proc(entry: ptr EGtkWidget, userData: pointer) {.cdecl.} =
      let browser = cast[BrowserState](userData)
      let urlPtr = $gtk_editable_get_text(entry)

      browser.userNavigationRequest(urlPtr)),
    cast[pointer](browser),
    nil,
    0,
  )

  adw_header_bar_set_title_widget(headerBar, browser.urlBar)

  browser.tabView = adw_tab_view_new()
  gtk_widget_set_hexpand(browser.tabView, true)
  gtk_widget_set_vexpand(browser.tabView, true)

  discard g_signal_connect_data(
    browser.tabView,
    "notify::selected-page",
    cast[pointer](proc(
        tabView: ptr EGtkWidget, pspec: pointer, userData: pointer
    ) {.cdecl.} =
      let browser = cast[BrowserState](userData)
      let page = adw_tab_view_get_selected_page(tabView)
      if page == nil:
        return

      for tab in browser.tabs:
        if tab.tabPage == page:
          interactionSwitchTab(browser, tab)
          return
    ),
    cast[pointer](browser),
    nil,
    0,
  )

  discard g_signal_connect_data(
    browser.tabView,
    "close-page",
    cast[pointer](proc(
        tabView: ptr EGtkWidget, page: ptr EGtkWidget, userData: pointer
    ): bool {.cdecl.} =
      let browser = cast[BrowserState](userData)
      var tab: Option[BrowserTab]

      for browserTab in browser.tabs:
        if browserTab.tabPage == page:
          tab = some(browserTab)
          break

      assert(*tab, &"Invariant: No tab has `tabPage` as 0x{cast[uint64](page):X}")
      interactionCloseTab(cast[BrowserState](userData), &tab)

      false),
    cast[pointer](browser),
    nil,
    0,
  )

  browser.tabBar = adw_tab_bar_new()
  adw_tab_bar_set_view(browser.tabBar, browser.tabView)
  adw_tab_bar_set_autohide(browser.tabBar, true)

  gtk_box_append(mainBox, headerBar)
  gtk_box_append(mainBox, browser.tabBar)

  let overlay = gtk_overlay_new()
  gtk_widget_set_hexpand(overlay, true)
  gtk_widget_set_vexpand(overlay, true)

  gtk_overlay_set_child(overlay, browser.tabView)

  browser.statusBar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)

  gtk_widget_add_css_class(browser.statusBar, "osd")

  # Align to bottom-left
  gtk_widget_set_halign(browser.statusBar, GTK_ALIGN_START)
  gtk_widget_set_valign(browser.statusBar, GTK_ALIGN_END)

  gtk_widget_set_margin_start(browser.statusBar, 4)
  gtk_widget_set_margin_bottom(browser.statusBar, 4)

  browser.statusLabel = gtk_label_new(cstring(""))
  gtk_widget_set_margin_start(browser.statusLabel, 8)
  gtk_widget_set_margin_end(browser.statusLabel, 8)
  gtk_widget_set_margin_top(browser.statusLabel, 4)
  gtk_widget_set_margin_bottom(browser.statusLabel, 4)

  gtk_label_set_wrap(browser.statusLabel, false)
  gtk_label_set_max_width_chars(browser.statusLabel, 80)

  gtk_box_append(browser.statusBar, browser.statusLabel)

  gtk_overlay_add_overlay(overlay, browser.statusBar)
  gtk_box_append(mainBox, overlay)

  browser.setStatusText(none(string))

  # let windowTitle = adw_window_title_new("Sirius", "")
  # adw_header_bar_set_title_widget(headerBar, windowTitle)
  interactionNewTab(browser)

  if browser.args.command.len > 0:
    browser.view.loadURL(
      browser.tab.id, tryParseURL(browser.args.command).valueOr(parseURL("sirius:new"))
    )

  gtk_window_present(browser.window)

  let display = gtk_widget_get_display(browser.window)
  browser.clipboard = gdk_display_get_clipboard(display)

  # browser.headerBar = headerBar

proc setPageTitle(browser: BrowserState, tab: TabID, title: string) =
  let finalTitle = title.strip()

  if tab == browser.tab.id:
    gtk_window_set_title(browser.window, cstring(&"{finalTitle} — Sirius"))

  adw_tab_page_set_title(browser.tabs[cast[uint32](tab)].tabPage, cstring(finalTitle))

proc setPCursorShape*(browser: BrowserState, predef: CursorPredefined) =
  gtk_widget_set_cursor_from_name(
    cast[ptr EGtkWidget](browser.tab.viewport), cstring($predef)
  )

proc showDeadTabPage(browser: BrowserState) =
  browser.setPageTitle(browser.tab.id, "Oopsies.")

  if browser.tab.viewport == nil:
    return

  let parentBox = gtk_widget_get_parent(cast[ptr EGtkWidget](browser.tab.viewport))
  if parentBox == nil:
    return

  gtk_box_remove(parentBox, cast[ptr EgtkWidget](browser.tab.viewport))
  browser.tab.viewport = nil

  let crashBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 24)
  gtk_widget_set_hexpand(crashBox, true)
  gtk_widget_set_vexpand(crashBox, true)

  gtk_widget_set_halign(crashBox, GTK_ALIGN_CENTER)
  gtk_widget_set_valign(crashBox, GTK_ALIGN_CENTER)

  let icon = gtk_image_new_from_icon_name("computer-fail-symbolic")
  gtk_image_set_pixel_size(icon, 128)
  gtk_widget_add_css_class(icon, "dim-label")
  gtk_box_append(crashBox, icon)

  let label = gtk_label_new("Your tab crashed. Oopsies.")
  gtk_widget_add_css_class(label, "title-2")
  gtk_box_append(crashBox, label)

  gtk_box_append(parentBox, crashBox)

proc handleDeadChild(state: BrowserState, tabId: TabID, process: Process) =
  warn "Process has died unexpectedly.",
    tab = tabId, kind = process.kind, channel = process.trig.fd

  case process.kind
  of ProcessKind.Renderer:
    for tab in state.tabs:
      if tab.id == tabId:
        tab.dead = true
        if tab.viewport != nil:
          gtk_picture_set_paintable(tab.viewport, nil)

    if state.tab.id == tabId:
      showDeadTabPage(state)
  else:
    unreachable

proc showAlertMessage(state: BrowserState, tab: TabID, message: Option[string]) =
  let text =
    if *message:
      &message
    else:
      newString(0)

  let
    tab = state.view.master.tabs[cast[uint32](tab)]
    name = block:
      var nam: string

      case getSchemeType(tab.url)
      of SchemeType.File:
        nam = &tab.url.hostname & tab.url.pathname
      of SchemeType.Http, SchemeType.Https:
        if *tab.url.hostname:
          nam = &tab.url.hostname
      else:
        nam = "This page"

      ensureMove(nam)

    dialog = adw_alert_dialog_new(cstring(&"{name} says:"), cstring(text))

  adw_alert_dialog_add_response(dialog, "ok", "OK")

  adw_alert_dialog_set_default_response(dialog, "ok")
  adw_alert_dialog_set_close_response(dialog, "ok")

  #[ discard g_signal_connect_data(
    dialog, "response", cast[pointer](onAlertDismissed), cast[pointer](state), nil, 0
  )]#

  adw_dialog_present(dialog, state.window)

proc clipboardWriteText(
    state: BrowserState, tab: TabID, text: string, promiseId: uint32
) =
  # TODO: Guard this better. Maybe even sanitize `text`
  gdk_clipboard_set_text(state.clipboard, cstring(text))

  state.view.clipboardWriteAck(tab, promiseId)

proc clipboardReadText(state: BrowserState, tab: TabID, promiseId: uint32) =
  type ClipboardReadCallbackParams = object
    state: BrowserState
    tab: TabID
    promiseId: uint32

  proc callback(source: pointer, res: pointer, userData: pointer) {.cdecl.} =
    let
      params = cast[ptr ClipboardReadCallbackParams](userData)
      state = params.state
      tab = params.tab
      promiseId = params.promiseId

    var err: pointer
    let text = gdk_clipboard_read_text_finish(state.clipboard, res, err)

    if text != nil:
      state.view.clipboardReadAck(tab, promiseId, $text)

      g_free(text)
    else:
      warn "Cannot read clipboard data"
      state.view.clipboardReadNack(tab, promiseId)
      g_error_free(err)

    dealloc(params)

  let params =
    cast[ptr ClipboardReadCallbackParams](alloc0(sizeof(ClipboardReadCallbackParams)))
  params.state = state
  params.tab = tab
  params.promiseId = promiseId

  gdk_clipboard_read_text_async(state.clipboard, nil, callback, cast[pointer](params))

proc attachIPCEventHandlers(state: BrowserState) =
  state.view.onFrameDrawn = proc(view: WebView, tab: TabID) =
    for candidate in state.tabs:
      if candidate.id == tab:
        candidate.frameAcked = true
        break

  state.view.onReconstruct = proc(view: WebView, tab: TabID) =
    for candidate in state.tabs:
      if candidate.id == tab and not candidate.dead:
        view.reconstructViewport(candidate)
        return
    view.releaseGraphicsFrame()

  state.view.onResize = proc(view: WebView, tab: TabID, size: vmath.IVec2) =
    info "Render target resized", size = size, stride = view.bufferStride
    for candidate in state.tabs:
      if candidate.id == tab:
        candidate.viewportSize = size
        break

  state.view.onProcessFault = proc(view: WebView, tab: TabID, process: Process) =
    state.handleDeadChild(tab, process)

  state.view.onPageTitleChange = proc(view: WebView, tab: TabID, title: string) =
    state.setPageTitle(tab, title)

  state.view.onSetCursorShape = proc(
      view: WebView, tab: TabID, predef: CursorPredefined
  ) =
    state.setPCursorShape(predef)

  state.view.onAlert = proc(view: WebView, tab: TabID, msg: Option[string]) =
    state.showAlertMessage(tab, msg)

  state.view.onClipboardWriteText = proc(
      view: WebView, tab: TabID, text: string, promiseId: uint32
  ) =
    # TODO: Guard this
    state.clipboardWriteText(tab, text, promiseId)

  state.view.onClipboardReadText = proc(view: WebView, tab: TabID, promiseId: uint32) =
    # TODO: Guard this
    state.clipboardReadText(tab, promiseId)

  state.view.onStatusBarUpdate = proc(
      view: WebView, tab: TabID, status: Option[string]
  ) =
    # TODO: guard this as well
    state.setStatusText(status)

proc startBrowserShell*(view: WebView, args: argparser.Input) =
  let browser = BrowserState(args: args, view: view)
  let app = adw_application_new("xyz.xtrayambak.sirius", 0)

  discard g_signal_connect_data(
    app, "activate", cast[pointer](onActivate), cast[pointer](browser), nil, 0
  )

  attachIPCEventHandlers(browser)

  discard g_application_run(app, 0, nil)
  g_object_unref(app)
