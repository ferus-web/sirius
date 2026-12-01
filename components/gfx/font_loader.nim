## Font loader implementation, plugs FontProvider into the graphics backend
##
## Copyright (C) 2026 Trayambak Rai (xtrayambak@disroot.org)
import std/options
import components/os/fonts as osfonts, components/css/types
import pkg/[chronicles, vmath, harfbuzzy]

logScope:
  topics = "gfx/font_loader"

proc getLoaderImplementation*(): LoaderImplementation =
  LoaderImplementation(
    loadFont: proc(name: string, path: string): Option[harfbuzzy.Typeface] =
      debug "Parse and load font", name = name, path = path
      some(typefaceFromFile(path)),
    measureTextBounds: proc(
        font: harfbuzzy.Typeface,
        availableSize: Vec2,
        fontSize: float32,
        alignment: TextAlignment,
        lang: Option[string],
        text: string,
    ): GlyphArrangement {.closure.} =
      # TODO: Rename this to `measureGlyphArrangement` or something like that, this name has outgrown its job
      #[ typeset(
        rect(0, 0, availableSize.x, availableSize.y),
        [
          (
            FontStyle(
              font: FigFont(
                typefaceId: cast[TypefaceId](font.impl),
                size: fontSize, # language: lang.get(otherwise = newString(0)),
              )
            ),
            text,
          )
        ],
        hAlign = (
          case alignment
          of TextAlignment.Start, TextAlignment.Left: FontHorizontal.Left
          of TextAlignment.End, TextAlignment.Right: FontHorizontal.Right
          of TextAlignment.Center: FontHorizontal.Center
          else: FontHorizontal.Left
        ),
          # TODO: Handle others, also the Start/End ones aren't computed correctly afaik.
        vAlign = Top, # TODO: Probably should do something about this
        wrap = false,
        minContent = true,
      ) ]#
      return ,
  )
