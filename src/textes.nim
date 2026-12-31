# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## JSON (chemins), XML (chemins simples), LIKE, recherche de mots.
import std/[bitops, json, math, strutils, unicode, sets, tables, algorithm, sequtils]
import valeurs, inverse, racines
export racines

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
type LikeFixe* = ref object
  ## modèle connu d'avance, fait de textes ASCII séparés par des « % » : cherché sans rien allouer
  bouts: seq[string]
  debut, fin: bool              ## le modèle commence, finit par un « % »
proc likeFixe*(p: string): LikeFixe =
  ## nil si le modèle est plus compliqué
  if not isAscii(p) or p.len > 200: return nil
  for c in p: (if c in {'[', '_'}: return nil)
  result = LikeFixe(debut: p.len > 0 and p[0] == '%', fin: p.len > 0 and p[^1] == '%')
  for x in p.split('%'): (if x.len > 0: result.bouts.add x.toLowerAscii)
proc essai*(m: LikeFixe, s: pointer, n: int): int =
  ## 1 : convient, 0 : non, -1 : à juger autrement (texte trop long ou pas en ASCII)
  const Max = 512
  if n > Max: return -1
  var b {.noinit.}: array[Max + 32, uint8]
  var u = 0'u8
  var haut = 0'u64
  let p = cast[ptr UncheckedArray[uint8]](s)
  {.push checks: off.}
  # huit lettres à la fois, dans un mot de 64 bits
  template lire(q: pointer): uint64 = (var w {.noinit.}: uint64; copyMem(addr w, q, 8); w)
  template minuscules(w: uint64): uint64 = w or (((w + 0x3f3f3f3f3f3f3f3f'u64) and not (w + 0x2525252525252525'u64) and 0x8080808080808080'u64) shr 2)
  var o = 0
  while o + 8 <= n:
    let w = lire(addr p[o])
    haut = haut or w
    let x = minuscules(w)
    copyMem(addr b[o], unsafeAddr x, 8)
    o += 8
  if (haut and 0x8080808080808080'u64) != 0: return -1
  for i in o ..< n:
    let c = p[i]
    u = u or c
    b[i] = c + (uint8(c - 65'u8 < 26'u8) shl 5)
  if u >= 128: return -1
  if m.bouts.len == 0: return int(m.debut or n == 0)
  var i = 0
  let dernier = m.bouts.high
  for k in 0 .. dernier:
    let x {.cursor.} = m.bouts[k]
    let l = x.len
    if n - i < l: return 0
    if k == 0 and not m.debut:
      if not equalMem(addr b[0], x.cstring, l): return 0
      i = l
      if k == dernier and not m.fin: return int(i == n)
      continue
    if k == dernier and not m.fin: return int(equalMem(addr b[n - l], x.cstring, l))
    let (c0, c1) = (x[0].uint64 * 0x0101010101010101'u64, x[l - 1].uint64 * 0x0101010101010101'u64)
    let fin = n - l
    var trouve = false
    while i <= fin and not trouve:
      # la première et la dernière lettre conviennent-elles à l'une de ces huit places ?
      let v = (lire(addr b[i]) xor c0) or (lire(addr b[i + l - 1]) xor c1)
      var z = (v - 0x0101010101010101'u64) and not v and 0x8080808080808080'u64
      while z != 0:
        let j = (when cpuEndian == littleEndian: countTrailingZeroBits(z) shr 3 else: countLeadingZeroBits(z) shr 3)
        if i + j > fin: break
        if equalMem(addr b[i + j], x.cstring, l): (trouve = true; i += j; break)
        z = z and (when cpuEndian == littleEndian: z - 1 else: not (1'u64 shl (63 - countLeadingZeroBits(z))))
      if not trouve: i += 8
    if not trouve: return 0
    i += l
  {.pop.}
  1
proc essai*(m: LikeFixe, s: string): int = m.essai(s.cstring, s.len)
proc likeMatch*(s, p: string, esc: Rune, hasEsc: bool, c = 0'i16): bool =
  let co = c
  if (c and (CollCS or CollBin)) == 0 and not hasEsc and isAscii(s) and isAscii(p) and '[' notin p: return likeSimple(s, p)
  var a = s.toRunes
  for r in a.mitems: r = plier(r, co)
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
    if hasEsc and c == esc and i + 1 < raw.len: inc i; pat.add Pt(k: 'c', r: plier(raw[i], co))
    elif c == Rune('%'): pat.add Pt(k: '%')
    elif c == Rune('_'): pat.add Pt(k: '_')
    elif c == Rune('['):
      var j = i + 1
      var x = Pt(k: '[')
      if j < raw.len and raw[j] == Rune('^'): x.neg = true; inc j
      let st = j
      while j < raw.len and (raw[j] != Rune(']') or j == st):
        if j + 2 < raw.len and raw[j+1] == Rune('-') and raw[j+2] != Rune(']'): x.rs.add (plier(raw[j], co), plier(raw[j+2], co)); j += 3
        else: x.rs.add (plier(raw[j], co), plier(raw[j], co)); inc j
      if j >= raw.len: return false
      pat.add x; i = j
    else: pat.add Pt(k: 'c', r: plier(c, co))
    inc i
  var (si, pi, star, mark) = (0, 0, -1, 0)
  proc one(x: Pt, r: Rune): bool =
    case x.k
    of 'c': x.r == r
    of '_': true
    of '[':
      var ok = false
      for (lo, hi) in x.rs:
        # sensible à la casse, l'intervalle suit l'ordre de la collation : [A-Z] contient aussi « b » à « z »
        if (co and CollCS) != 0 and lo != hi: (if cmpColl($lo, $r, co) <= 0 and cmpColl($r, $hi, co) <= 0: ok = true)
        elif lo.int <= r.int and r.int <= hi.int: ok = true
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
proc jtous*(j: JsonNode, p: string): seq[JsonNode] =
  ## comme jget, avec [*] : tous les éléments d'un tableau
  var l = @[j]
  let ps = p.split("[*]")
  for i, q in ps:
    var m: seq[JsonNode]
    for x in l:
      let y = (if q == "" or q == "$": x else: jget(x, (if i == 0 or q[0] == '$': q else: "$" & q)))
      if y == nil: continue
      if i < ps.high: (if y.kind == JArray: m.add y.elems) else: m.add y
    l = m
  l
proc jparse*(s: string): JsonNode =
  try: parseJson(s)
  except CatchableError: raise err(13609, "JSON text is not properly formatted. Unexpected character '" & (if s.strip.len > 0: s.strip[0..0] else: ".") & "' is found at position 0.")
proc jserre*(s: string): string {.nimcall, gcsafe.} =
  ## le document vérifié, sans ses blancs ; nombres et ordre des clés sont gardés tels quels
  let j = (try: jparse(s) except SqlErr as e: raise e)
  if j == nil: raise err(13609, "JSON text is not properly formatted.")
  var dedans = false
  var i = 0
  while i < s.len:
    if dedans:
      result.add s[i]
      if s[i] == '\\' and i + 1 < s.len: (inc i; result.add s[i])
      elif s[i] == '"': dedans = false
    elif s[i] notin Whitespace:
      result.add s[i]
      if s[i] == '"': dedans = true
    inc i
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
proc nomXml*(s: string): string =
  ## nom de colonne écrit en nom d'élément : ce qui n'y a pas sa place devient _xHHHH_
  var debut = true
  for r in runes(s):
    let c = r.int
    if c >= 128 or chr(c) in Letters + {'_'} or not debut and chr(c) in Digits + {'-', '.'}: result.add $r
    else: result.add "_x" & toHex(c, 4) & "_"
    debut = false
proc deNomXml(s: string): string =
  var i = 0
  while i < s.len:
    if s[i] == '_' and i + 6 < s.len and s[i + 1] == 'x' and s[i + 6] == '_' and s[i + 2 .. i + 5].allCharsInSet(HexDigits): (result.add $Rune(parseHexInt(s[i + 2 .. i + 5])); i += 7)
    else: (result.add s[i]; inc i)
proc elementsXml*(s: string): seq[(string, string)] =
  ## <a>1</a><b>2</b> -> (a, 1), (b, 2) : éléments simples à la suite, tels qu'en rend un COLUMN_SET
  var i = 0
  proc faux() = raise err(9400, "XML parsing: line 1, character " & $(i + 1) & ", unexpected end of input or element")
  while true:
    while i < s.len and s[i] in Whitespace: inc i
    if i >= s.len: return
    if s[i] != '<': faux()
    let f = s.find('>', i)
    if f < 0: faux()
    var n = s[i + 1 ..< f]
    let vide = n.endsWith("/")
    if vide: n.setLen n.len - 1
    let k = n.find(Whitespace)
    if k >= 0: n.setLen k                      # attributs (xml:space…) : ignorés
    i = f + 1
    if vide: (result.add (deNomXml(n), ""); continue)
    let g = s.find("</" & n & ">", i)
    if g < 0: faux()
    var t = s[i ..< g]
    if '<' in t: raise err(6966, "The column set value must contain only simple elements: '" & n & "'.")
    var j = 0
    while (j = t.find("&#", j); j >= 0):
      let e = t.find(';', j)
      if e < 0: break
      let c = (try: (if t[j + 2] in {'x', 'X'}: parseHexInt(t[j + 3 ..< e]) else: parseInt(t[j + 2 ..< e])) except ValueError: -1)
      if c < 0: (j = e; continue)
      t = t[0 ..< j] & $Rune(c) & t[e + 1 .. ^1]
      inc j
    result.add (deNomXml(n), t.multiReplace(("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&amp;", "&")))
    i = g + n.len + 3
proc xesc*(s: string): string =
  for c in s:
    case c
    of '&': result.add "&amp;"
    of '<': result.add "&lt;"
    of '>': result.add "&gt;"
    of '\r': result.add "&#x0D;"
    else: result.add c
# ---------------------------------------------------------------- texte intégral
proc words*(s: string): seq[string] =
  for m in mots(s): result.add m
type
  FtK = enum fMot, fEt, fOu, fNon, fPres, fPoids
  FtF* = ref object           ## condition de recherche analysée
    k: FtK
    mots: seq[string]         ## mot, ou mots d'une phrase
    pre: bool                 ## le dernier est un préfixe
    rac: seq[tuple[l: Langue, m: seq[string]]]      ## toutes les formes : racine de chaque mot, par langue
    a: seq[FtF]
    dist: int                 ## NEAR : mots permis entre le premier et le dernier ; -1 : sans limite
    ordre: bool
    poids: float
    docs*: int                ## lignes contenant ce terme
    n: int                    ## son rang parmi les termes
  FtDoc* = seq[seq[string]]   ## mots de chaque colonne
proc ftFeuilles*(f: FtF): seq[FtF] =
  var l: seq[FtF]
  proc go(f: FtF) = (if f.k == fMot: (f.n = l.len; l.add f) else: (for x in f.a: go(x)))
  go(f)
  l
proc rangDe*(f: FtF): int = f.n
proc vide*(f: FtF): bool = f.mots.len == 0
type Possibles* = tuple[tous: bool, l: seq[int32]]          ## lignes où la condition peut être vraie ; tous : l'index n'aide pas
proc reunion(a, b: seq[int32]): seq[int32] = (result = a & b; result.sort; result = result.deduplicate(isSorted = true))
proc lignesDe(f: FtF, mot: proc(m: seq[string], pre: bool): seq[int32]): seq[int32] =
  if f.mots.len == 0: return
  if f.rac.len == 0: return mot(f.mots, f.pre)
  # « \1 », langue, racine : l'index y répond par tous les mots de cette racine
  for r in f.rac: result = reunion(result, mot(r.m.mapIt("\1" & $r.l & it), false))
proc ftPossibles*(f: FtF, mot: proc(m: seq[string], pre: bool): seq[int32]): Possibles =
  case f.k
  of fMot: (false, f.lignesDe(mot))
  of fNon: (true, @[])
  of fEt, fPres:
    var r: Possibles = (true, @[])
    for x in f.a:
      let q = ftPossibles(x, mot)
      if q.tous: continue
      if r.tous: r = q
      else: (let h = q.l.toHashSet; r.l = r.l.filterIt(it in h))
    r
  of fOu, fPoids:
    var r: Possibles
    for x in f.a:
      let q = ftPossibles(x, mot)
      if q.tous: return q
      r.l = reunion(r.l, q.l)
    r
proc ftDesTermes*(l: seq[FtF], mot: proc(m: seq[string], pre: bool): seq[int32]): seq[int32] =
  ## lignes qui contiennent l'un des termes
  for f in l: (if f.mots.len > 0: result = reunion(result, f.lignesDe(mot)))
proc ftPositions(t: FtF, d: FtDoc): seq[int] =
  ## où se trouve le terme ; les colonnes sont éloignées les unes des autres
  if t.mots.len == 0: return
  for c, a in d:
    for i in 0 .. a.len - t.mots.len:
      var ok = true
      if t.rac.len > 0:
        ok = t.rac.anyIt(block:
          var oui = true
          for k in 0 ..< it.m.len: (if racine(a[i + k], it.l) != it.m[k]: (oui = false; break))
          oui)
        if ok: result.add c * 100_000_000 + i
        continue
      for k in 0 ..< t.mots.len:
        if a[i + k] != t.mots[k] and not (t.pre and k == t.mots.high and a[i + k].startsWith(t.mots[k])): (ok = false; break)
      if ok: result.add c * 100_000_000 + i
proc ftVrai*(f: FtF, d: FtDoc, pos: var seq[seq[int]]): bool =
  ## la ligne répond-elle ? pos reçoit les positions de chaque terme
  case f.k
  of fMot:
    if pos.len <= f.n: pos.setLen f.n + 1
    pos[f.n] = ftPositions(f, d)
    result = pos[f.n].len > 0
  of fEt: (result = true; (for x in f.a: (if not ftVrai(x, d, pos): result = false)))
  of fOu, fPoids: (for x in f.a: (if ftVrai(x, d, pos): result = true))
  of fNon: result = not ftVrai(f.a[0], d, pos)
  of fPres:
    for x in f.a: (if not ftVrai(x, d, pos): return false)
    # le choix de positions le plus serré : on part de chaque position du premier terme
    proc essai(k, mn, mx, prec: int, pos: seq[seq[int]]): bool =
      if k == f.a.len: return true
      for p in pos[f.a[k].n]:
        if f.ordre and p <= prec: continue
        let (a, b) = (min(mn, p), max(mx, p + f.a[k].mots.len - 1))
        if b div 100_000_000 != a div 100_000_000: continue
        var utiles = 0
        for q in 0 .. k: utiles += f.a[q].mots.len
        if f.dist >= 0 and b - a + 1 - utiles > f.dist: continue
        if essai(k + 1, a, b, p, pos): return true
    for p in pos[f.a[0].n]: (if essai(1, p, p + f.a[0].mots.len - 1, p, pos): return true)
const DeuxLangues* = @[lgFr, lgEn]
proc formes(t: FtF, lg: seq[Langue]): FtF =
  ## le terme, sous toutes ses formes
  result = t
  if t.pre: return
  for l in lg: t.rac.add (l, t.mots.mapIt(racine(it, l)))
proc ftLire*(q: string, libre: bool, lg = DeuxLangues): FtF =
  ## lg : langues dont les règles donnent les formes d'un mot ; aucune : le mot exact
  if libre:
    # FREETEXT : un mot suffit, sous ses formes voisines
    result = FtF(k: fOu)
    let l = words(q)
    # les mots vides ne comptent que s'il n'y a qu'eux
    var pleins: seq[string]
    for w in l: (if w.len > 1 and not lg.anyIt(motVide(w, it)): pleins.add w)
    for w in (if pleins.len > 0: pleins else: l): result.a.add formes(FtF(k: fMot, mots: @[w]), lg)
    return
  # or / and / and not / parenthèses / "…" / near / formsof / isabout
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
      while i < q.len and q[i] notin Whitespace + {'(', ')', '"', '&', '|', ',', '~'}: inc i
      tk.add q[st ..< i]
  var p = 0
  proc faux() = raise err(7630, "Syntax error near '" & (if p < tk.len: tk[p] else: "<end>") & "' in the full-text search condition '" & q & "'.", 15)
  proc est(x: string): bool = p < tk.len and tk[p].toUpperAscii == x
  proc pris(x: string): bool = (result = est(x); (if result: inc p))
  proc terme(): FtF =
    if p >= tk.len or tk[p] in ["(", ")", ",", "&", "|", "~"]: faux()
    let x = tk[p].strip(chars = {'"'})
    inc p
    FtF(k: fMot, mots: words(x), pre: tk[p - 1].startsWith("\"") and x.strip.endsWith("*"))
  proc orE(): FtF
  proc simple(): FtF =
    if pris("("): (result = orE(); (if not pris(")"): faux()); return)
    if est("FORMSOF") and p + 1 < tk.len and tk[p + 1] == "(":
      p += 2
      result = FtF(k: fOu)
      let toutes = pris("INFLECTIONAL")
      if not (toutes or pris("THESAURUS")): faux()
      while pris(","):
        let t = terme()
        result.a.add (if toutes: formes(t, lg) else: t)          # aucun thésaurus n'est fourni : le mot seul
      if not pris(")") or result.a.len == 0: faux()
      return
    if est("ISABOUT") and p + 1 < tk.len and tk[p + 1] == "(":
      p += 2
      result = FtF(k: fPoids)
      while true:
        let t = (if est("FORMSOF"): simple() else: terme())
        t.poids = 1.0
        if pris("WEIGHT"):
          if not pris("(") or p >= tk.len: faux()
          t.poids = (try: clamp(parseFloat(tk[p]), 0.0, 1.0) except ValueError: (faux(); 0.0))
          inc p
          if not pris(")"): faux()
        result.a.add t
        if not pris(","): break
      if not pris(")"): faux()
      return
    if est("NEAR") and p + 1 < tk.len and tk[p + 1] == "(":
      p += 2
      result = FtF(k: fPres, dist: -1)
      let groupe = pris("(")
      while true:
        result.a.add terme()
        if not pris(","): break
        if not groupe and p < tk.len and tk[p].toUpperAscii == "MAX": break
      if groupe:
        if not pris(")"): faux()
        if pris(","):
          if not pris("MAX"): (result.dist = (try: parseInt(tk[p]) except CatchableError: (faux(); 0)); inc p)
          if pris(","): (result.ordre = est("TRUE"); (if not (pris("TRUE") or pris("FALSE")): faux()))
      if not pris(")") or result.a.len < 2: faux()
      return
    terme()
  proc presE(): FtF =
    result = simple()
    if est("NEAR") or est("~"):
      result = FtF(k: fPres, dist: 50, a: @[result])
      while pris("NEAR") or pris("~"): (let t = simple(); (if t.k != fMot: faux()); result.a.add t)
      if result.a[0].k != fMot: faux()
  proc andE(): FtF =
    result = presE()
    while pris("AND") or pris("&"):
      let non = pris("NOT") or pris("!")
      let r = presE()
      result = FtF(k: fEt, a: @[result, (if non: FtF(k: fNon, a: @[r]) else: r)])
  proc orE(): FtF =
    result = andE()
    while pris("OR") or pris("|"): result = FtF(k: fOu, a: @[result, andE()])
  if tk.len == 0: raise err(7645, "Null or empty full-text predicate.", 15)
  if est("NOT"): faux()
  result = orE()
  if p < tk.len: faux()
proc ftDoc*(textes: seq[string]): FtDoc = (for t in textes: result.add words(t))
var ftDernier {.threadvar.}: tuple[q: string, libre: bool, lg: seq[Langue], f: FtF]
proc ftMatch*(texts: seq[string], q: string, free: bool, lg = DeuxLangues): bool =
  if ftDernier.f == nil or ftDernier.q != q or ftDernier.libre != free or ftDernier.lg != lg: (let f = ftLire(q, free, lg); discard ftFeuilles(f); ftDernier = (q, free, lg, f))
  var pos: seq[seq[int]]
  ftVrai(ftDernier.f, ftDoc(texts), pos)
proc ftOccurrences(m: int): float =
  ## nombre de mots du texte, arrondi comme le fait SQL Server
  for x in [16, 32, 128, 256, 512, 1024, 2048, 4096]: (if m <= x: return x.float)
  float(m)
proc ftRang*(f: FtF, pos: seq[seq[int]], d: FtDoc, lignes: int, moyenne: float, libre: bool): int =
  ## pertinence de 0 à 1000, selon les formules que Microsoft publie
  var mots = 0
  for x in d: mots += x.len
  if libre:                  # Okapi BM25
    var r = 0.0
    let k = 1.2 * (0.25 + 0.75 * mots.float / max(moyenne, 1.0))
    for t in f.a:
      let tf = (if t.n < pos.len: pos[t.n].len.float else: 0.0)
      if tf == 0: continue
      let w = max(0.05, log10((lignes.float - t.docs.float + 0.5) / (t.docs.float + 0.5) + 1.0))
      r += w * (2.2 * tf / (k + tf))
    return clamp(int(r * 100), 1, 1000)
  let mx = ftOccurrences(mots)
  # 16 fois la formule : l'arrondi à l'entier garderait sinon trop peu de degrés dans une petite table
  proc un(t: FtF): float = (if t.n >= pos.len: 0.0 else: min(1000.0, pos[t.n].len.float * 16 * log2((2 + lignes).float / max(1, t.docs).float) / mx * 16))
  proc go(f: FtF): float =
    case f.k
    of fMot: result = un(f)
    of fEt, fPres:
      result = 1000
      for x in f.a: (if x.k != fNon: result = min(result, go(x)))
    of fOu: (for x in f.a: result = max(result, go(x)))
    of fNon: result = 0
    of fPoids:
      var s, c, w = 0.0
      for x in f.a: (let r = go(x) / 1000; s += r * x.poids; c += r * r; w += x.poids * x.poids)
      result = (if c + w - s <= 0: 0.0 else: 1000 * s / (c + w - s))
  clamp(int(go(f)), 1, 1000)
