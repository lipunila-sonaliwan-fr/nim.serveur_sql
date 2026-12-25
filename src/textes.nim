# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## JSON (chemins), XML (chemins simples), LIKE, recherche de mots.
import std/[json, strutils, unicode, sets, tables, xmlparser, xmltree, streams, parsexml, strtabs]
import valeurs

proc likeSimple(s, p: string): bool =
  ## textes et modèle ASCII, sans crochets : aucune allocation
  var (si, pi, star, mark) = (0, 0, -1, 0)
  while si < s.len:
    if pi < p.len and p[pi] == '%': star = pi; mark = si; inc pi
    elif pi < p.len and (p[pi] == '_' or toLowerAscii(p[pi]) == toLowerAscii(s[si])): inc si; inc pi
    elif star >= 0: pi = star + 1; inc mark; si = mark
    else: return false
  while pi < p.len and p[pi] == '%': inc pi
  pi == p.len
proc likeMatch*(s, p: string, esc: Rune, hasEsc: bool): bool =
  if not hasEsc and isAscii(s) and isAscii(p) and '[' notin p: return likeSimple(s, p)
  let a = fold(s & "\1").toRunes[0 .. ^2]     # conserve les espaces finaux
  let raw = p.toRunes
  type Pt = object
    k: char            # 'c' caractère, '_' , '%', '['
    r: Rune
    neg: bool
    rs: seq[(Rune, Rune)]
  var pat: seq[Pt]
  var i = 0
  while i < raw.len:
    let c = raw[i]
    if hasEsc and c == esc and i + 1 < raw.len: inc i; pat.add Pt(k: 'c', r: raw[i].toLower)
    elif c == Rune('%'): pat.add Pt(k: '%')
    elif c == Rune('_'): pat.add Pt(k: '_')
    elif c == Rune('['):
      var j = i + 1
      var x = Pt(k: '[')
      if j < raw.len and raw[j] == Rune('^'): x.neg = true; inc j
      let st = j
      while j < raw.len and (raw[j] != Rune(']') or j == st):
        if j + 2 < raw.len and raw[j+1] == Rune('-') and raw[j+2] != Rune(']'): x.rs.add (raw[j].toLower, raw[j+2].toLower); j += 3
        else: x.rs.add (raw[j].toLower, raw[j].toLower); inc j
      if j >= raw.len: return false
      pat.add x; i = j
    else: pat.add Pt(k: 'c', r: c.toLower)
    inc i
  var (si, pi, star, mark) = (0, 0, -1, 0)
  proc one(x: Pt, r: Rune): bool =
    case x.k
    of 'c': x.r == r
    of '_': true
    of '[':
      var ok = false
      for (lo, hi) in x.rs: (if lo.int <= r.int and r.int <= hi.int: ok = true)
      ok != x.neg
    else: false
  while si < a.len:
    if pi < pat.len and pat[pi].k == '%': star = pi; mark = si; inc pi
    elif pi < pat.len and one(pat[pi], a[si]): inc si; inc pi
    elif star >= 0: pi = star + 1; inc mark; si = mark
    else: return false
  while pi < pat.len and pat[pi].k == '%': inc pi
  pi == pat.len

# ---------------------------------------------------------------- JSON
type JStep = tuple[key: string, idx: int]
proc jpath*(p: string): tuple[strict: bool, st: seq[JStep]] =
  var s = p.strip
  if s.toLowerAscii.startsWith("lax "): s = s[4..^1].strip
  elif s.toLowerAscii.startsWith("strict "): result.strict = true; s = s[7..^1].strip
  if s.len == 0 or s[0] != '$': raise err(13607, "JSON path is not properly formatted. Unexpected character '" & (if s.len > 0: s[0..0] else: ".") & "' is found at position 0.")
  var i = 1
  while i < s.len:
    if s[i] == '.':
      inc i
      var k = ""
      if i < s.len and s[i] == '"':
        inc i
        while i < s.len and s[i] != '"': k.add s[i]; inc i
        inc i
      else:
        while i < s.len and s[i] notin {'.', '['}: k.add s[i]; inc i
      result.st.add (k, -1)
    elif s[i] == '[':
      inc i
      var n = 0
      while i < s.len and s[i] in Digits: n = n * 10 + ord(s[i]) - 48; inc i
      inc i
      result.st.add ("", n)
    else: raise err(13607, "JSON path is not properly formatted. Unexpected character '" & $s[i] & "' is found at position " & $i & ".")
proc jget*(j: JsonNode, p: string): JsonNode =
  result = j
  let q = jpath(p)
  for (k, i) in q.st:
    if result == nil: break
    if i >= 0: result = (if result.kind == JArray and i < result.len: result[i] else: nil)
    else: result = (if result.kind == JObject and result.hasKey(k): result[k] else: nil)
  if result == nil and q.strict: raise err(13608, "Property cannot be found on the specified JSON path.")
proc jparse*(s: string): JsonNode =
  try: parseJson(s)
  except CatchableError: raise err(13609, "JSON text is not properly formatted. Unexpected character '" & (if s.strip.len > 0: s.strip[0..0] else: ".") & "' is found at position 0.")
proc jstr*(s: string): string =
  for c in s:
    case c
    of '"': result.add "\\\""
    of '\\': result.add "\\\\"
    of '/': result.add "\\/"
    of '\n': result.add "\\n"
    of '\r': result.add "\\r"
    of '\t': result.add "\\t"
    of '\b': result.add "\\b"
    of '\f': result.add "\\f"
    else: (if c < ' ': result.add "\\u" & toHex(c.ord, 4).toLowerAscii else: result.add c)
proc jraw*(j: JsonNode): string =
  case j.kind
  of JString: "\"" & jstr(j.str) & "\""
  of JObject:
    var r = "{"
    for k, v in j: (if r.len > 1: r.add ","); r.add "\"" & jstr(k) & "\":" & jraw(v)
    r & "}"
  of JArray:
    var r = "["
    for v in j: (if r.len > 1: r.add ","); r.add jraw(v)
    r & "]"
  else: $j
proc jscalar*(j: JsonNode): string =
  case j.kind
  of JString: j.str
  of JNull: ""
  else: jraw(j)
proc jset*(j: JsonNode, p: string, v: JsonNode, app, del: bool) =
  let q = jpath(p[(if p.toLowerAscii.startsWith("append "): 7 else: 0)..^1])
  var n = j
  for k in 0 ..< q.st.len - 1:
    let (nm, i) = q.st[k]
    let nx = if i >= 0: (if n.kind == JArray and i < n.len: n[i] else: nil) else: n.getOrDefault(nm)
    if nx == nil: return
    n = nx
  if q.st.len == 0: return
  let (nm, i) = q.st[^1]
  if app:
    let a = if i >= 0: n[i] else: n.getOrDefault(nm)
    if a != nil and a.kind == JArray: a.add v
    elif i < 0: n[nm] = %[v]
  elif i >= 0: (if n.kind == JArray and i < n.len: n.elems[i] = v)
  elif del: (if n.kind == JObject and n.hasKey(nm): n.delete(nm))
  else: n[nm] = v

# ---------------------------------------------------------------- XML
proc xesc*(s: string): string =
  for c in s:
    case c
    of '&': result.add "&amp;"
    of '<': result.add "&lt;"
    of '>': result.add "&gt;"
    of '\r': result.add "&#x0D;"
    else: result.add c
proc xparse*(s: string): XmlNode =
  ## racine artificielle : un fragment peut avoir plusieurs éléments
  var t = s.strip
  if t.startsWith("<?"): t = t[t.find("?>") + 2 .. ^1]
  let noeud = t.startsWith("\x02")   # nœud issu de .nodes() : le contexte est l'élément lui-même
  if noeud: t = t[1 .. ^1]
  try:
    result = parseXml(newStringStream("<_r_>" & t & "</_r_>"), {reportWhitespace})
    if noeud and result.len > 0: result = result[0]
  except CatchableError: raise err(9455, "XML parsing: line 1, character 1, illegal qualified name character")
proc xtext*(n: XmlNode): string =
  case n.kind
  of xnText, xnCData, xnVerbatimText: result = n.text
  of xnElement: (for c in n: result.add xtext(c))
  else: discard
type XRes* = object
  n*: XmlNode
  attr*: bool
  s*: string
proc xsel*(ctx: seq[XmlNode], path: string): seq[XRes] =
  ## /a/b[2]/@c, //x, ., text(), prédicats [@a="x"], [b="x"], [n], sql:variable non géré
  var p = path.strip
  while p.startsWith("("):
    let k = p.rfind(')')
    let rest = p[k+1 .. ^1].strip
    let inner = xsel(ctx, p[1 ..< k])
    if rest.startsWith("["):
      let i = parseInt(rest[1 ..< rest.find(']')])
      return (if i <= inner.len and i > 0: @[inner[i-1]] else: @[])
    return inner
  var cur = ctx
  var i = 0
  if p == ".": (for n in cur: result.add XRes(n: n)); return
  while i < p.len:
    var deep = false
    if p[i] == '/': inc i
    if i < p.len and p[i] == '/': deep = true; inc i
    var j = i
    var d = 0
    while j < p.len and (p[j] != '/' or d > 0):
      if p[j] == '[': inc d
      if p[j] == ']': dec d
      inc j
    let st = p[i ..< j]
    i = j
    if st == "" or st == ".": continue
    let b = st.find('[')
    var nm = (if b >= 0: st[0 ..< b] else: st).strip
    if ':' in nm and not nm.startsWith("@"): nm = nm.split(':')[^1]
    if nm.startsWith("@"):
      for n in cur:
        if n.kind == xnElement and n.attrs != nil:
          for k, v in n.attrs: (if nm == "@*" or k == nm[1..^1]: result.add XRes(attr: true, s: v))
      return
    if nm == "text()":
      for n in cur:
        for c in n: (if c.kind in {xnText, xnCData}: result.add XRes(attr: true, s: c.text))
      return
    var nx: seq[XmlNode]
    proc walk(n: XmlNode, all: bool, acc: var seq[XmlNode]) =
      for c in n:
        if c.kind == xnElement:
          if nm == "*" or c.tag == nm or c.tag.split(':')[^1] == nm: acc.add c
          if all: walk(c, all, acc)
    for n in cur:
      var g: seq[XmlNode]
      walk(n, deep, g)
      if b >= 0:
        for pr in st[b+1 .. ^1].split('['):
          let q = pr.strip(chars = {']', ' '})
          if q.len > 0 and q.allCharsInSet(Digits): (let k = parseInt(q); g = (if k <= g.len: @[g[k-1]] else: @[]))
          else:
            let eq = q.split('=', 1)
            var f: seq[XmlNode]
            for x in g:
              let r = xsel(@[x], eq[0].strip)
              if eq.len == 1: (if r.len > 0: f.add x)
              else:
                let w = eq[1].strip.strip(chars = {'"', '\''})
                for y in r: (if (if y.attr: y.s else: xtext(y.n)) == w: (f.add x; break))
            g = f
      nx.add g
    cur = nx
  for n in cur: result.add XRes(n: n)
proc xmlOut*(n: XmlNode): string =
  case n.kind
  of xnElement:
    result = "<" & n.tag
    if n.attrs != nil: (for k, v in n.attrs: result.add " " & k & "=\"" & xesc(v).replace("\"", "&quot;") & "\"")
    if n.len == 0: result.add "/>"
    else:
      result.add ">"
      for c in n: result.add xmlOut(c)
      result.add "</" & n.tag & ">"
  of xnText, xnCData: result = xesc(n.text)
  else: discard

# ---------------------------------------------------------------- texte intégral
proc words*(s: string): seq[string] =
  var w = ""
  for r in runes(fold(s)):
    if r.isAlpha or (r.int < 128 and chr(r.int) in Digits + {'_'}): w.add $r
    elif w != "": result.add w; w = ""
  if w != "": result.add w
proc ftMatch*(texts: seq[string], q: string, free: bool): bool =
  var all: seq[seq[string]]
  for t in texts: all.add words(t)
  proc phrase(p: string): bool =
    var x = p.strip.strip(chars = {'"'})
    let pre = x.endsWith("*")
    let ws = words(x)
    if ws.len == 0: return false
    for a in all:
      for i in 0 .. a.len - ws.len:
        var ok = true
        for k in 0 ..< ws.len:
          if a[i+k] != ws[k] and not (pre and k == ws.high and a[i+k].startsWith(ws[k])): ok = false; break
        if ok: return true
  if free:
    for w in words(q):
      if w.len > 2 and phrase(w): return true
      if w.len > 4:
        for a in all: (for x in a: (if x.startsWith(w[0 .. ^2]) or w.startsWith(x) and x.len > 3: return true))
    return false
  # grammaire : or / and / and not / parenthèses / "..." / near
  var tk: seq[string]
  var i = 0
  while i < q.len:
    if q[i] in Whitespace: inc i
    elif q[i] == '"':
      let e = q.find('"', i + 1)
      tk.add q[i .. (if e < 0: q.high else: e)]; i = (if e < 0: q.len else: e + 1)
    elif q[i] in {'(', ')', '&', '|', ',', '~'}: tk.add $q[i]; inc i
    else:
      let st = i
      while i < q.len and q[i] notin Whitespace + {'(', ')', '"', '&', '|', ','}: inc i
      tk.add q[st ..< i]
  var p = 0
  proc orE(): bool
  proc atom(): bool =
    if p >= tk.len: raise err(7630, "Syntax error near the end of the full-text search condition '" & q & "'.", 15)
    if tk[p].toUpperAscii == "NOT": inc p; return not atom()
    if tk[p] == "(": inc p; result = orE(); inc p; return
    if tk[p].toUpperAscii == "FORMSOF":
      p += 2
      while p < tk.len and tk[p] != ")":
        if tk[p] != "," and tk[p].toUpperAscii notin ["INFLECTIONAL", "THESAURUS"]:
          let w = tk[p].strip(chars = {'"'})
          if phrase((if w.len > 4: w[0 .. ^2] else: w) & "*"): result = true
        inc p
      inc p; return
    result = phrase(tk[p]); inc p
    while p < tk.len and tk[p].toUpperAscii in ["NEAR", "~"]: inc p; result = atom() and result
  proc andE(): bool =
    result = atom()
    while p < tk.len and tk[p].toUpperAscii in ["AND", "&"]: inc p; (let r = atom(); result = result and r)
  proc orE(): bool =
    result = andE()
    while p < tk.len and tk[p].toUpperAscii in ["OR", "|"]: inc p; (let r = andE(); result = result or r)
  orE()
