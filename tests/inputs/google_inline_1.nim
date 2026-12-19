import components/style/parser
import components/aux/pretty

const input = "margin:0;padding:5px 8px 0 6px;vertical-align:top;color:#1f1f1f"

let parsr = newParser(newParserInput(input))
let ss = parsr.parseInlineRules()

print ss
