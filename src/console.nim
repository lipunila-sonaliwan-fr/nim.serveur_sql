# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Console SQL plein écran : explorateur d'objets, éditeur, résultats, arbre d'exécution, débogueur pas à pas.
import std/unicode except splitWhitespace, strip, split
import std/[strutils, sequtils, tables, sets, os, monotimes, times]
from std/terminal import readPasswordFromStdin
import licence, ecran, clienttds, tls
from geo as formes import nil          # affichage des formes en WKT

# ---------------------------------------------------------------- thème
func col(fg, bg: int32, bold = false, under = false): Style = Style(fg: fg, bg: bg, bold: bold, under: under)
const
  cFond = 0x15181D'i32
  cPan = 0x1B1F26'i32
  cBarre = 0x252B35'i32
  cTexte = 0xD3D8DF'i32
  cGris = 0x7C8694'i32
  cAcc = 0x5FB3D9'i32
  cSel = 0x2C4A63'i32
  cLigne = 0x1E232B'i32
  cExec = 0x54461A'i32
  cRouge = 0xE4685F'i32
  cVert = 0x8DBF77'i32
  cJaune = 0xE3C169'i32
type Tk = enum tkTxt, tkKw, tkFn, tkStr, tkCom, tkNum, tkVar, tkTmp, tkId
const TkCol: array[Tk, int32] = [cTexte, 0x6FB0E6'i32, 0xC9A3E0'i32, 0xD99A78'i32, 0x7F9B6E'i32, 0xC7B877'i32, 0x9CD3C4'i32, 0xE0B0C0'i32, cTexte]
let Kws = toHashSet(splitWhitespace("""add all alter and any apply as asc authorization backup begin between break browse bulk by cascade case catch check checkpoint close clustered
  collate column columnstore commit compute constraint contains continue convert create cross cube current cursor data_compression database dbcc deallocate declare default delete deny desc disable
  distinct drop else enable end escape except exec execute exists exit external fetch file fillfactor filter first following for foreign from full function go goto grant group grouping having hash holdlock identity
  if in include index inner insert instead intersect into is join key last left like local lock_timeout matched maxrecursion memory_optimized merge next nocount nolock nonclustered not null of off offset on online only open
  option or order out outer output over partition path percent persisted pivot plan preceding primary print proc procedure public raiserror range read readonly rebuild recompile references rename return returns revert revoke
  right rollback rollup row rows rowcount root save schema schemabinding scheme scroll select sequence set sets source start static statistics switch synonym system_time table target then throw ties to top tran transaction
  trigger truncate try type unbounded unlock lucene audit collection distributed logon specification union unique unpivot update use using values view waitfor when where while with within work xact_abort
  bigint binary bit char date datetime datetime2 datetimeoffset decimal float image int money nchar ntext numeric nvarchar real smalldatetime smallint smallmoney sql_variant sysname text time timestamp tinyint uniqueidentifier varbinary varchar xml json vector geography geometry max
  bulk openrowset formatfile datafiletype errorfile maxerrors firstrow lastrow codepage keepidentity keepnulls checkpoint dbcc checkident reseed synonym login password schemabinding xmlnamespaces""").mapIt(it))
let Fns = toHashSet(splitWhitespace("""abs ascii avg cast ceiling char charindex checksum choose coalesce concat concat_ws containstable count count_big cume_dist datalength dateadd datediff datediff_big datefromparts datename decryptbypassphrase
  datepart day db_id db_name dense_rank difference date_bucket datetrunc decompress compress edit_distance encryptbypassphrase eomonth error_line error_message error_number error_procedure error_severity error_state exp first_value floor eventdata format freetexttable generate_series getdate getutcdate greatest grouping_id hashbytes iif isdate isjson
  isnull isnumeric json_array json_arrayagg json_contains json_modify json_object json_objectagg json_path_exists json_query json_value lag last_value lead loginproperty lucene least left_shift len log lower ltrim max min month newid newsequentialid ntile nullif openquery object_id object_name openjson parse patindex percent_rank power quotename rand rank replace
  regexp_count regexp_instr regexp_like regexp_matches regexp_replace regexp_split_to_table regexp_substr replicate reverse right_shift round row_number rtrim scope_identity serverproperty sign space sqrt square stdev string_agg string_split stuff substring sum switchoffset sysdatetime sysdatetimeoffset sysutcdatetime translate trim try_cast
  try_convert try_parse unicode unistr base64_encode base64_decode bit_count get_bit set_bit soundex upper var vector_distance vector_norm vector_normalize vector_search vectorproperty xact_state year xml_schema_namespace fn_get_audit_file freetext contains opendatasource collationproperty"""))

# ---------------------------------------------------------------- modèles
type
  Bp = object
    line: int
    cond: string
  Batch = object
    sql, tag: string                ## tag : "" normal, "cache" silencieux, "conseils"
    line: int                       ## première ligne dans le document (0 = première)
  Grid = ref object
    cols: seq[Kol]
    rows: seq[seq[string]]
    w: seq[int]
    y, x, top, left: int
    total: int64
    title: string
    marks: HashSet[int]             ## lignes mises en évidence
  Msg = object
    text: string
    err: bool
    line: int                       ## ligne du document, -1 inconnue
    prc: string
  Shared = object
    inq: Channel[string]
    outq: Channel[Ev]
    host, user, pwd, db: string
    port: int
    net: Canal
  Wk = ref object
    sh: ptr Shared
    th: Thread[ptr Shared]
    spid: int
    ready, dead: bool
  Doc = ref object
    name, path, module: string      ## module : source affichée par le débogueur
    db: string
    L: seq[seq[Rune]]
    cx, cy, top, left: int
    ax, ay: int                     ## ancre de sélection ; ay < 0 : aucune
    dirty, ro: bool
    undo, redo: seq[tuple[t: string, x, y: int]]
    lastOp: string
    bps: seq[Bp]
    st: seq[int]                    ## état de coloration en début de ligne
    kd: seq[seq[Tk]]
    valid: int
    wk: Wk
    res: seq[Grid]
    cur: int
    msgs: seq[Msg]
    mtop, my: int
    tree, adv: Grid
    q: seq[Batch]
    b: Batch
    running, debug, failed: bool
    t0: MonoTime
    dur: Duration
    got: int
  Focus = enum fEdit, fExpl, fPanel
  Pan = enum pRes = "Résultats", pMsg = "Messages", pTree = "Arbre", pAdv = "Conseils", pDbg = "Débogage"
  Node = ref object
    kind, label, db, sch, name, extra: string
    depth: int
    open, loaded: bool
    kids: seq[Node]
  Modal = enum mNone, mPrompt, mMenu, mHelp, mCell
  Item = tuple[label, ins, kind: string]

const MaxRows = 200_000
var
  scr = Screen()
  docs: seq[Doc]
  di: int
  ctl: Client                       ## connexion de l'explorateur, de la saisie assistée et du débogueur
  host = "127.0.0.1"
  port = 1433
  user = "sa"
  pwd, db0: string
  isNim: bool                       ## serveur Nim : arbre, conseils et débogueur disponibles
  focus = fEdit
  pan = pRes
  sect: int                         ## partie du volet Débogage
  expl = true
  ew = 32
  ph = 12
  stats: bool
  root: Node
  ey, etop: int
  note: string
  noteErr: bool
  noteT: MonoTime
  quit0 = false
  clip: string
  modal: Modal
  mLabel, mText: string
  mPos: int
  mHide: bool
  mDone: proc(t: string) {.closure.}
  mItems: seq[Item]
  mSel, mTop: int
  mPick: proc(i: int) {.closure.}
  cItems: seq[Item]                 ## saisie assistée
  cPick, cTop, cStart: int
  metaDb: string
  metaObj: seq[Item]
  metaCol: Table[string, seq[Item]]
  dDoc: Doc                         ## document débogué
  dSt: Table[string, string]
  dPaused: bool
  dLevel: int
  dVars, dStack, dFlux, dPts: Grid
  dPrev: Table[string, string]
  dAll: seq[seq[string]]
  dTabs: seq[seq[string]]
  dSeq: int
  dFluxN: int
  exDoc: Doc                        ## instruction en cours : document et zone
  exA, exB: tuple[y, x: int]
  watches: seq[string]
  found: string
  tourne: int

proc d(): Doc = docs[di]
proc say(t: string, err = false) = (note = t.splitLines[0]; noteErr = err; noteT = getMonoTime())
proc ident(c: Rune): bool = c == Rune('_') or c == Rune('@') or c == Rune('#') or c == Rune('$') or c.isAlpha or (c.int in 48..57)
proc br(x: string): string = "[" & x.replace("]", "]]") & "]"
proc lit(x: string): string = "N'" & x.replace("'", "''") & "'"
proc rw(t: string): int = (for r in runes(t): result += width(r))

# ---------------------------------------------------------------- texte des documents
proc text(d: Doc): string =
  for i, l in d.L: (if i > 0: result.add '\n'); (for r in l: result.add r)
proc setText(d: Doc, t: string) =
  d.L = @[]
  for l in t.replace("\r\n", "\n").split('\n'): d.L.add toRunes(l.replace("\t", "    "))
  if d.L.len == 0: d.L.add @[]
  d.valid = 0
proc newDoc(name: string, t = "", path = ""): Doc =
  result = Doc(name: name, path: path, ay: -1, db: (if di < docs.len and docs.len > 0: docs[di].db else: db0))
  result.setText t
proc hl(d: Doc, y: int) =
  ## colore jusqu'à la ligne y ; état : 0 normal, n > 0 commentaire imbriqué, -1 chaîne, -2 [identificateur], -3 "identificateur"
  if d.st.len != d.L.len + 1: (d.st.setLen d.L.len + 1; d.kd.setLen d.L.len)
  while d.valid <= y and d.valid < d.L.len:
    let l = d.L[d.valid]
    var k = newSeq[Tk](l.len)
    var s = d.st[d.valid]
    var i = 0
    while i < l.len:
      let c = l[i].int
      let n = if i + 1 < l.len: l[i+1].int else: 0
      if s > 0:
        k[i] = tkCom
        if c == 42 and n == 47: (k[i+1] = tkCom; i += 2; dec s; continue)
        if c == 47 and n == 42: (k[i+1] = tkCom; i += 2; inc s; continue)
        inc i
      elif s == -1:
        k[i] = tkStr
        if c == 39: (if n == 39: (k[i+1] = tkStr; inc i) else: s = 0)
        inc i
      elif s in [-2, -3]:
        k[i] = tkId
        if c == (if s == -2: 93 else: 34): s = 0
        inc i
      elif c == 45 and n == 45: (for j in i ..< l.len: k[j] = tkCom); i = l.len
      elif c == 47 and n == 42: (k[i] = tkCom; k[i+1] = tkCom; i += 2; s = 1)
      elif c == 39: (k[i] = tkStr; inc i; s = -1)
      elif c == 91: (k[i] = tkId; inc i; s = -2)
      elif c == 34: (k[i] = tkId; inc i; s = -3)
      elif c in 48..57 and (i == 0 or not ident(l[i-1])):
        while i < l.len and (l[i].int in 48..57 or l[i].int in [46, 120, 88] or l[i].isAlpha): (k[i] = tkNum; inc i)
      elif ident(l[i]):
        let a = i
        while i < l.len and ident(l[i]): inc i
        let w = toLowerAscii($l[a ..< i])
        let t = if w[0] == '@': tkVar elif w[0] == '#': tkTmp elif a > 0 and l[a-1].int == 46: tkTxt elif w in Kws: tkKw elif w in Fns: tkFn else: tkTxt
        for j in a ..< i: k[j] = t
        if t == tkTxt and i < l.len and l[i].int == 39 and w == "n": (for j in a ..< i: k[j] = tkStr)
      else: inc i
    d.kd[d.valid] = k
    if s == -3: s = 0
    if d.st[d.valid + 1] != s: d.st[d.valid + 1] = s
    inc d.valid
proc save(d: Doc, op: string) =
  ## point d'annulation ; les frappes consécutives n'en font qu'un
  if op != "" and op == d.lastOp: return
  d.undo.add (d.text, d.cx, d.cy)
  if d.undo.len > 300: d.undo.delete 0
  d.redo = @[]
  d.lastOp = op
proc touch(d: Doc, y: int) =
  d.dirty = true; d.valid = min(d.valid, max(0, y))
proc hasSel(d: Doc): bool = d.ay >= 0 and (d.ax != d.cx or d.ay != d.cy)
proc selRange(d: Doc): tuple[a, b: tuple[y, x: int]] =
  result = ((d.ay, d.ax), (d.cy, d.cx))
  if result.b < result.a: swap(result.a, result.b)
proc selText(d: Doc): string =
  if not d.hasSel: return
  let (a, b) = d.selRange
  for y in a.y .. b.y:
    let l = d.L[y]
    if y > a.y: result.add '\n'
    for x in (if y == a.y: a.x else: 0) ..< (if y == b.y: b.x else: l.len): result.add l[x]
proc shiftBps(d: Doc, y, n: int) =
  ## les points d'arrêt suivent leurs lignes
  var o: seq[Bp]
  for b in d.bps:
    if b.line < y: o.add b
    elif n < 0 and b.line < y - n: discard
    else: o.add Bp(line: b.line + n, cond: b.cond)
  d.bps = o
proc delSel(d: Doc) =
  if not d.hasSel: (d.ay = -1; return)
  let (a, b) = d.selRange
  d.L[a.y] = d.L[a.y][0 ..< a.x] & d.L[b.y][b.x .. ^1]
  for _ in a.y + 1 .. b.y: d.L.delete a.y + 1
  if b.y > a.y: d.shiftBps(a.y + 1, a.y - b.y)
  d.cy = a.y; d.cx = a.x; d.ay = -1
  d.st = @[]; d.kd = @[]; d.valid = 0
  d.touch 0
proc insert(d: Doc, t: string) =
  d.delSel
  let p = t.split('\n')
  let tail = d.L[d.cy][d.cx .. ^1]
  let y0 = d.cy
  d.L[d.cy] = d.L[d.cy][0 ..< d.cx] & toRunes(p[0].replace("\t", "    "))
  if p.len > 1:
    var ins: seq[seq[Rune]]
    for i in 1 ..< p.len: ins.add toRunes(p[i].replace("\t", "    "))
    d.L.insert(ins, d.cy + 1)
    d.shiftBps(d.cy + (if d.cx == 0 and p[0] == "": 0 else: 1), p.len - 1)
    d.cy += p.len - 1
    d.st = @[]; d.kd = @[]; d.valid = 0
  d.cx = d.L[d.cy].len
  d.L[d.cy].add tail
  d.touch y0
proc restore(d: Doc, frm, to: var seq[tuple[t: string, x, y: int]]) =
  if frm.len == 0: say("Rien à annuler ou à rétablir."); return
  to.add (d.text, d.cx, d.cy)
  let u = frm.pop
  d.setText u.t
  d.st = @[]; d.kd = @[]
  d.cy = min(u.y, d.L.len - 1); d.cx = min(u.x, d.L[d.cy].len); d.ay = -1; d.lastOp = ""; d.dirty = true
proc wordAt(d: Doc): string =
  ## nom complet sous le curseur, avec schéma et crochets
  let l = d.L[d.cy]
  proc ok(r: Rune): bool = ident(r) or r.int in [46, 91, 93]
  var (a, b) = (min(d.cx, l.len), min(d.cx, l.len))
  while a > 0 and ok(l[a-1]): dec a
  while b < l.len and ok(l[b]): inc b
  $l[a ..< b]

# ---------------------------------------------------------------- lots
type Mot = object
  s: string                       ## sans crochets ni guillemets
  pos: int
  q: bool                         ## était entre crochets ou guillemets
proc mots(t: string): seq[Mot] =
  ## découpe en mots et symboles, sans commentaires ni chaînes
  var i = 0
  while i < t.len:
    let c = t[i]
    if c in Whitespace: inc i
    elif t.continuesWith("--", i): (while i < t.len and t[i] != '\n': inc i)
    elif t.continuesWith("/*", i): (let e = t.find("*/", i + 2); i = (if e < 0: t.len else: e + 2))
    elif c == '\'': (let e = t.find('\'', i + 1); i = (if e < 0: t.len else: e + 1))
    elif c in {'[', '"'}:
      let e = t.find((if c == '[': ']' else: '"'), i + 1)
      let f = if e < 0: t.len else: e
      result.add Mot(s: t[i + 1 ..< f], pos: i, q: true); i = f + 1
    elif c in IdentChars + {'@', '#', '$', '\x80' .. '\xFF'}:
      let a = i
      while i < t.len and t[i] in IdentChars + {'@', '#', '$', '\x80' .. '\xFF'}: inc i
      result.add Mot(s: t[a ..< i], pos: a)
    else: (result.add Mot(s: $c, pos: i); inc i)
proc isGo(s: string): bool =
  let w = s.split("--")[0].splitWhitespace
  w.len in 1 .. 2 and cmpIgnoreCase(w[0], "go") == 0 and (w.len == 1 or w[1].allCharsInSet(Digits))
proc batches(d: Doc, whole = true): seq[Batch] =
  if not whole and d.hasSel:
    # la sélection peut contenir des GO
    let x = newDoc("", d.selText)
    result = x.batches
    let a = d.selRange.a
    for b in result.mitems: b.line += a.y
    return
  d.hl(d.L.len)
  var b = Batch(line: 0)
  var any = false
  for y, l in d.L:
    let s = $l
    if d.st[y] == 0 and s.isGo:
      if any: result.add b
      b = Batch(line: y + 1); any = false
    else:
      if y > b.line: b.sql.add '\n'
      b.sql.add s
      if s.strip != "": any = true
  if any: result.add b
proc modHead(sql: string): tuple[at: int, orAlter: bool, name: string] =
  ## en-tête CREATE / ALTER d'un module : position du verbe, OR ALTER, « schéma.nom » en minuscules
  let m = mots(sql)
  proc w(i: int): string = (if i < m.len and not m[i].q: m[i].s.toLowerAscii else: "")
  if w(0) notin ["create", "alter"]: return
  var i = 1
  if w(1) == "or" and w(2) == "alter": (result.orAlter = true; i = 3)
  if w(i) notin ["proc", "procedure", "function", "trigger", "view"] or i + 1 >= m.len: return
  result.at = m[0].pos
  let a = m[i + 1].s.toLowerAscii
  result.name = (if w(i + 2) == "." and i + 3 < m.len: a & "." & m[i + 3].s.toLowerAscii else: "dbo." & a)
proc modOf(sql: string): string = modHead(sql).name

# ---------------------------------------------------------------- exécution en arrière-plan
proc worker(sh: ptr Shared) {.thread.} =
  {.cast(gcsafe).}:
    var c: Client
    try:
      c = connect(sh.host, sh.port, sh.user, sh.pwd, sh.db)
      sh.net = c.net
      sh.outq.send Ev(k: evHello, n: c.spid, msg: c.db)
    except CatchableError as e:
      sh.outq.send Ev(k: evLost, msg: e.msg); return
    while true:
      let sql = sh.inq.recv
      if sql == "\0": break
      try:
        c.exec(sql, proc(e: sink Ev) = sh.outq.send e)
        sh.outq.send Ev(k: evEnd)
      except CatchableError as e:
        sh.outq.send Ev(k: evLost, msg: e.msg); break
    c.close
proc open(d: Doc) =
  let w = Wk(sh: createShared(Shared))
  w.sh.inq.open; w.sh.outq.open
  w.sh.host = host; w.sh.port = port; w.sh.user = user; w.sh.pwd = pwd; w.sh.db = d.db
  createThread(w.th, worker, w.sh)
  d.wk = w
proc grid(cols: seq[Kol], title = ""): Grid =
  result = Grid(cols: cols, title: title)
  for c in cols: result.w.add clamp(rw(c.name) + (if c.name == "": 14 else: 0), 4, 40)
proc addRow(g: Grid, r: seq[string]) =
  if g.rows.len < 2000: (for i, x in r: (if i < g.w.len: g.w[i] = max(g.w[i], min(60, rw(if x == NullCell: "NULL" else: x)))))
  g.rows.add r
proc toGrid(r: Res, title = ""): Grid =
  result = grid(r.cols, title)
  for x in r.rows: result.addRow x
  result.total = r.rows.len
proc msg(d: Doc, t: string, err = false, line = -1, prc = "") =
  for x in t.splitLines: d.msgs.add Msg(text: x, err: err, line: line, prc: prc)
  if d.my >= d.msgs.len - 1 - t.countLines or true: d.my = d.msgs.len - 1
proc ctlTry(sql: string): seq[Res] =
  ## connexion de service, rétablie si elle est tombée
  try: result = ctl.query(sql)
  except IOError, OSError:
    ctl = connect(host, port, user, pwd, db0)
    result = ctl.query(sql)
proc pushBps(d: Doc, b: Batch, first: bool) =
  ## points d'arrêt : ceux du lot, relatifs à sa première ligne, et ceux des modules ouverts
  let sp = $d.wk.spid
  discard ctlTry("exec sp_debug_point " & sp & ", ''")
  if first:
    for x in docs:
      if x.module != "": (for p in x.bps: discard ctlTry("exec sp_debug_point " & sp & ", " & lit(x.module) & ", " & $(p.line + 1) & ", " & lit(p.cond)))
      else:
        for q in x.batches:
          let m = modOf(q.sql)
          if m == "": continue
          let n = q.sql.countLines
          for p in x.bps: (if p.line in q.line ..< q.line + n: discard ctlTry("exec sp_debug_point " & sp & ", " & lit(m) & ", " & $(p.line - q.line + 1) & ", " & lit(p.cond)))
  if modOf(b.sql) == "":
    let n = b.sql.countLines
    for p in d.bps: (if p.line in b.line ..< b.line + n: discard ctlTry("exec sp_debug_point " & sp & ", '', " & $(p.line - b.line + 1) & ", " & lit(p.cond)))
proc next(d: Doc) =
  if d.q.len == 0:
    d.running = false
    d.dur = getMonoTime() - d.t0
    if d.debug:
      d.debug = false; dPaused = false; exDoc = nil
      try: discard ctlTry("exec sp_debug_commande " & $d.wk.spid & ", 'detacher'") except CatchableError: discard
      let k = docs.find(d)
      if k >= 0: di = k
      for i in countdown(docs.len - 1, 0):       # sources ouvertes par le débogueur
        if docs[i].module != "" and docs[i].ro and docs[i].bps.len == 0:
          docs.delete i
          if di > i: dec di
    say((if d.failed: "Terminé avec des erreurs" else: "Terminé") & " en " & formatFloat(d.dur.inMicroseconds.float / 1e6, ffDecimal, 3) & " s — " & $d.res.len & " résultat(s)", d.failed)
    return
  d.b = d.q[0]; d.q.delete 0
  if d.debug and d.b.tag == "": d.pushBps(d.b, false)
  d.wk.sh.inq.send d.b.sql
proc run(d: Doc, debug = false) =
  if d.running: say("Une exécution est déjà en cours (Échap pour l'annuler).", true); return
  if d.module != "" and d.ro: say("Source affichée par le débogueur : lancez l'exécution depuis votre script.", true); return
  if debug and not isNim: say("Le débogueur demande le serveur SQL en Nim : SQL Server n'offre pas ce protocole.", true); return
  if debug and dDoc != nil and dDoc.debug: say("Un débogage est déjà en cours.", true); return
  let bs = d.batches(whole = debug)
  if bs.len == 0: say("Rien à exécuter."); return
  d.res = @[]; d.msgs = @[]; d.tree = nil; d.adv = nil; d.cur = 0; d.my = 0; d.mtop = 0; d.failed = false; d.got = 0
  d.q = bs
  if d.wk == nil or d.wk.dead: d.open
  d.running = true; d.debug = debug; d.t0 = getMonoTime()
  if debug:
    dDoc = d; dPaused = false; dSeq = 0; dFluxN = 0; dPrev.clear; dLevel = 0
    dFlux = grid(@[Kol(name: "Lig.", num: true), Kol(name: "Instruction"), Kol(name: "Lues", num: true), Kol(name: "Touchées", num: true), Kol(name: "ms", num: true), Kol(name: "Module")])
    dVars = grid(@[]); dStack = grid(@[]); dPts = grid(@[])
    pan = pDbg; sect = 0
  elif stats:
    let k = if isNim: "TREE" else: "PROFILE"
    d.q.insert(Batch(sql: "SET STATISTICS " & k & " ON", tag: "cache"), 0)
    d.q.add Batch(sql: "SET STATISTICS " & k & " OFF", tag: "cache")
    if isNim: d.q.add Batch(sql: "EXEC sp_atlas_conseils", tag: "conseils")
  if d.wk.ready:
    if debug: (discard ctlTry("exec sp_debug_attacher " & $d.wk.spid); d.pushBps(d.q[0], true))
    d.next
proc pump(d: Doc): bool =
  ## événements reçus du fil d'exécution
  if d.wk == nil: return
  for _ in 0 ..< 400:
    let (ok, e) = d.wk.sh.outq.tryRecv
    if not ok: break
    result = true
    case e.k
    of evHello:
      d.wk.spid = e.n.int; d.wk.ready = true; d.db = e.msg
      if d.running:
        if d.debug: (discard ctlTry("exec sp_debug_attacher " & $d.wk.spid); d.pushBps(d.q[0], true))
        d.next
    of evDb: d.db = e.msg
    of evMeta:
      let g = grid(e.cols)
      if e.cols.len > 3 and e.cols[0].name == "Noeud" and e.cols[3].name == "Arbre": d.tree = g
      elif d.b.tag == "conseils": d.adv = g
      else: (d.res.add g; (if d.res.len == 1 and pan notin {pDbg}: pan = pRes))
    of evRows:
      let g = if d.b.tag == "conseils": d.adv elif d.tree != nil and d.tree.rows.len == 0 and (d.res.len == 0 or d.res[^1].total > 0 or e.rows[0].len == d.tree.cols.len): d.tree elif d.res.len > 0 and e.rows[0].len == d.res[^1].cols.len: d.res[^1] else: d.tree
      if g != nil:
        for r in e.rows: (if g.rows.len < MaxRows: g.addRow r)
        g.total += e.rows.len
    of evDone: (if d.b.tag == "" and not d.debug: d.msg($e.n & " ligne(s) concernée(s)"))
    of evErr:
      if d.b.tag == "":
        d.failed = true
        let l = if e.prc == "": d.b.line + e.line - 1 else: -1
        d.msg("Msg " & $e.num & ", niveau " & $e.sev & (if e.prc != "": ", procédure " & e.prc & ", ligne " & $e.line else: ", ligne " & $(l + 1)), true, l, e.prc)
        d.msg(e.msg, true, l, e.prc)
        if not d.debug: pan = pMsg
    of evInfo: (if d.b.tag == "" and e.num notin [5701, 5703]: d.msg(e.msg))
    of evEnd:
      if d.b.tag == "" and d.res.len == 0 and pan == pRes: pan = pMsg
      if d.running: d.next
    of evLost:
      d.wk.dead = true; d.running = false; d.debug = false; dPaused = false; exDoc = nil
      d.msg("Connexion perdue : " & e.msg, true); pan = pMsg
      say("Connexion perdue : " & e.msg, true)
    else: discard
proc cancel(d: Doc) =
  if not d.running: return
  d.q = @[]
  if d.debug: discard ctlTry("exec sp_debug_commande " & $d.wk.spid & ", 'arreter'")
  elif d.wk.sh.net != nil: sendAttention(d.wk.sh.net)
  say("Annulation demandée…")

# ---------------------------------------------------------------- débogueur
proc posAt(t: string, off: int): tuple[y, x: int] =
  ## position (ligne, caractère) d'un décalage en octets
  for r in runes(t[0 ..< min(off, t.len)]): (if r.int == 10: (inc result.y; result.x = 0) else: inc result.x)
proc evalDbg(sql: string): seq[Res] = ctlTry("exec sp_debug_evaluer " & $dDoc.wk.spid & ", " & lit(sql) & ", " & $dLevel)
proc showVars() =
  dVars = grid(@[Kol(name: "Nom"), Kol(name: "Valeur"), Kol(name: "Type")])
  var now: Table[string, string]
  for w in watches:
    var v = ""
    try: (let r = evalDbg(w); v = (if r.len > 0 and r[0].rows.len > 0: r[0].rows[0][0] else: "(vide)")) except CatchableError as e: v = "! " & e.msg
    dVars.addRow @["= " & w, v, "espion"]
  for r in dAll:
    if r[0] != $dLevel: continue
    now[r[1]] = r[3]
    if r[1] in dPrev and dPrev[r[1]] != r[3]: dVars.marks.incl dVars.rows.len
    dVars.addRow @[r[1], r[3], r[2]]
  for t in dTabs: (if t[0] == $dLevel: dVars.addRow @[t[1], t[2] & " ligne(s)", "table temporaire : " & t[3]])
  dVars.addRow @["@@rowcount", dSt.getOrDefault("LignesTouchees"), "système"]
  dVars.addRow @["@@error", dSt.getOrDefault("DerniereErreur"), "système"]
  dVars.addRow @["@@trancount", dSt.getOrDefault("Transactions"), "système"]
  dVars.addRow @["@@fetch_status", dSt.getOrDefault("EtatCurseur"), "système"]
  dPrev = now
proc showFrame() =
  ## ouvre la source du niveau choisi et place le repère d'exécution
  let r = dStack.rows[dLevel]
  let m = r[0]
  let ln = parseInt(r[1])
  var t: Doc
  var base = 0
  if m == "(lot)": (t = dDoc; base = dDoc.b.line)
  else:
    let s = ctlTry("exec sp_debug_source " & $dDoc.wk.spid & ", " & $dLevel)[0].rows[0][1]
    for x in docs: (if x.module == m: t = x)
    if t == nil:
      t = newDoc(m, s); t.module = m; t.ro = true
      docs.add t
    elif m == "(SQL dynamique)": (t.setText s; t.st = @[]; t.kd = @[])
  di = docs.find(t)
  exDoc = t
  let y = clamp(base + ln - 1, 0, t.L.len - 1)
  exA = (y, 0); exB = (y, t.L[y].len)
  if dLevel == 0:
    let src = (if m == "(lot)": dDoc.b.sql else: t.text)
    let (a, b) = (posAt(src, parseInt(dSt["Position"])), posAt(src, parseInt(dSt["Fin"])))
    if a.y == ln - 1: (exA = (base + a.y, a.x); exB = (min(base + b.y, t.L.len - 1), b.x))
  t.cy = y; t.cx = min(exA.x, t.L[y].len); t.ay = -1
proc poll(wait: int): bool =
  ## interroge la session déboguée ; vrai si l'affichage doit changer
  if dDoc == nil or not dDoc.debug or dDoc.wk == nil or not dDoc.wk.ready or dPaused: return
  var r: seq[Res]
  try: r = ctlTry("exec sp_debug_etat " & $dDoc.wk.spid & ", " & $wait & ", " & $dSeq)
  except CatchableError as e: say(e.msg, true); return
  if r.len < 6: return
  for i, c in r[0].cols: dSt[c.name] = r[0].rows[0][i]
  for x in r[3].rows:
    dSeq = max(dSeq, parseInt(x[0]))
    dFlux.addRow @[x[3], repeat(" ", min(6, parseInt(x[1]))) & (if x[7] != "0": "✗ " else: "") & x[4].strip, x[5], (if x[6] == NullCell: "" else: x[6]), x[8], x[2]]
    result = true
  dFlux.total = dFlux.rows.len; dFlux.y = max(0, dFlux.rows.len - 1)
  dPts = toGrid(r[5])
  if dSt["Etat"] != "pause": return
  result = true
  dPaused = true
  dStack = grid(@[Kol(name: "Module"), Kol(name: "Lig.", num: true), Kol(name: "Instruction")])
  for x in r[1].rows: dStack.addRow @[x[1], x[2], x[3]]
  dAll = r[2].rows; dTabs = r[4].rows
  dLevel = 0
  if dSt["Erreur"] != "": (say(dSt["Erreur"], true)) else: say("En pause : " & dSt["Motif"] & " — " & dStack.rows[0][0] & ", ligne " & dStack.rows[0][1])
  showFrame(); showVars()
proc dbgCmd(c: string) =
  if dDoc == nil or not dDoc.debug: say("Aucun débogage en cours (Alt+F5 pour démarrer)."); return
  if c == "pause": (discard ctlTry("exec sp_debug_commande " & $dDoc.wk.spid & ", 'pause'"); return)
  if c == "arreter": (dDoc.q = @[])
  if not dPaused and c != "arreter": say("La session s'exécute (Alt+P pour l'interrompre)."); return
  dPaused = false; exDoc = nil
  discard ctlTry("exec sp_debug_commande " & $dDoc.wk.spid & ", " & lit(c))
  discard poll(120)
proc toggleBp(d: Doc, y: int, cond = "\0") =
  if d.module != "":                 # source affichée par le débogueur : le point appartient à l'onglet d'origine s'il existe
    for x in docs:
      if x.module != "": continue
      for q in x.batches:
        if modOf(q.sql) == d.module.toLowerAscii: (x.toggleBp(q.line + y, cond); return)
  var had = false
  for i in 0 ..< d.bps.len:
    if d.bps[i].line == y: (had = true; (if cond == "\0": d.bps.delete i else: d.bps[i].cond = cond); break)
  if not had: d.bps.add Bp(line: y, cond: (if cond == "\0": "" else: cond))
  if dDoc != nil and dDoc.debug and dDoc.wk.ready:
    # effet immédiat sur la session en cours
    let sp = $dDoc.wk.spid
    let on = d.bps.anyIt(it.line == y)
    var (m, l) = ("", 0)
    if d.module != "": (m = d.module; l = y + 1)
    else:
      for q in d.batches: (if y >= q.line and y < q.line + q.sql.countLines: (m = modOf(q.sql); l = y - q.line + 1))
      if m == "" and (d != dDoc or y < d.b.line): return
    if l > 0: discard ctlTry("exec sp_debug_point " & sp & ", " & lit(m) & ", " & $l & ", " & lit(if cond == "\0": "" else: cond) & ", " & (if on: "'1'" else: "'0'"))
    dPts = toGrid(ctlTry("exec sp_debug_etat " & sp & ", 0, " & $dSeq)[5])

# ---------------------------------------------------------------- explorateur
proc folder(p: Node, kind, label: string) = p.kids.add Node(kind: kind, label: label, db: p.db, sch: p.sch, name: p.name, depth: p.depth + 1)
proc load(n: Node) =
  n.kids = @[]; n.loaded = true
  proc q(sql: string): seq[seq[string]] = ctlTry((if n.db != "": "use " & br(n.db) & " " else: "") & sql)[^1].rows
  let oid = "object_id(" & lit(br(n.sch) & "." & br(n.name)) & ")"
  proc obj(kind, sql: string) = (for r in q(sql): n.kids.add Node(kind: kind, label: r[0] & "." & r[1], db: n.db, sch: r[0], name: r[1], depth: n.depth + 1))
  proc leaf(kind, sql: string) = (for r in q(sql): n.kids.add Node(kind: kind, label: r[0], extra: (if r.len > 1: r[1] else: ""), db: n.db, sch: n.sch, name: r[0], depth: n.depth + 1, loaded: true))
  case n.kind
  of "serveur":
    (for r in q("select name from sys.databases order by case when name in ('master','tempdb','model','msdb') then 1 else 0 end, name"): n.kids.add Node(kind: "base", label: r[0], db: r[0], depth: 1))
    (for (k, l) in [("dcompte", "Comptes"), ("daudit", "Audits"), ("dlie", "Serveurs liés"), ("dtsrv", "Déclencheurs du serveur"), ("dagent", "Travaux de l'Agent")]: n.folder(k, l))
  of "base": (for (k, l) in [("dtable", "Tables"), ("dvue", "Vues"), ("dproc", "Procédures stockées"), ("dfonc", "Fonctions"), ("dseq", "Séquences"), ("dsyn", "Synonymes"), ("dxsd", "Schémas XML"), ("dluc", "Index Lucene"), ("dtdb", "Déclencheurs de la base"), ("dutil", "Utilisateurs et rôles")]:
    if k != "dluc" or isNim: n.folder(k, l))
  of "dtable": obj("table", "select schema_name(schema_id), name from sys.tables order by 1, 2")
  of "dvue": obj("vue", "select schema_name(schema_id), name from sys.views order by 1, 2")
  of "dproc": obj("proc", "select schema_name(schema_id), name from sys.procedures order by 1, 2")
  of "dfonc": obj("fonc", "select schema_name(schema_id), name from sys.objects where type in ('FN','IF','TF') order by 1, 2")
  of "dseq": obj("seq", "select schema_name(schema_id), name from sys.sequences order by 1, 2")
  of "dsyn": leaf("syn", "select name, 'vers ' + base_object_name from sys.synonyms order by 1")
  of "dxsd": (for r in q("select schema_name(schema_id), name from sys.xml_schema_collections where name <> 'sys' order by 1, 2"): n.kids.add Node(kind: "xsd", label: r[0] & "." & r[1], db: n.db, sch: r[0], name: r[1], depth: n.depth + 1, loaded: true))
  of "dluc": leaf("luc", "select name, 'sur ' + object_name + isnull(', ' + cast(documents as varchar(20)) + ' lignes, ' + cast(size_on_disk / 1024 as varchar(20)) + ' Ko', '') from sys.lucene_indexes order by 1")
  of "dtdb": leaf("tdb", "select name, case when is_disabled = 1 then 'désactivé' else '' end from sys.triggers t where parent_class = 0 and not exists (select * from sys.server_triggers s where s.name = t.name) order by 1")
  of "dutil": leaf("util", "select name, lower(replace(type_desc, '_', ' ')) from sys.database_principals order by case when type = 'R' then 1 else 0 end, name")
  of "dcompte": leaf("compte", "select name, case when type = 'R' then 'rôle' when is_disabled = 1 then 'désactivé' when loginproperty(name, 'IsLocked') = 1 then 'BLOQUÉ' else '' end from sys.server_principals where name not like '##%' order by case when type = 'R' then 1 else 0 end, name")
  of "daudit": leaf("audit", "select name, case when is_state_enabled = 1 then 'actif' else 'arrêté' end from sys.server_audits order by 1")
  of "dlie": leaf("lie", "select name, isnull(data_source, '') from sys.servers where is_linked = 1 order by 1")
  of "dagent": leaf("travail", "select j.name, case when j.enabled = 0 then 'suspendu' when a.start_execution_date is not null and a.stop_execution_date is null then 'EN COURS' else case v.last_run_outcome when 0 then 'échec' when 1 then 'réussi' when 3 then 'arrêté' else 'jamais lancé' end + isnull(', prochain ' + convert(varchar(16), msdb.dbo.agent_datetime(n.d, n.t), 120), '') end from msdb.dbo.sysjobs j left join msdb.dbo.sysjobservers v on v.job_id = j.job_id left join msdb.dbo.sysjobactivity a on a.job_id = j.job_id and a.session_id = (select max(session_id) from msdb.dbo.syssessions) outer apply (select top 1 x.next_run_date d, x.next_run_time t from msdb.dbo.sysjobschedules x where x.job_id = j.job_id and x.next_run_date > 0 order by 1, 2) n order by 1")
  of "dtsrv": leaf("tsrv", "select name, case when is_disabled = 1 then 'désactivé' else '' end from sys.server_triggers order by 1")
  of "table": (for (k, l) in [("dcol", "Colonnes"), ("dix", "Index"), ("dcle", "Clés étrangères"), ("dtrig", "Déclencheurs")]: n.folder(k, l))
  of "vue": n.folder("dcol", "Colonnes")
  of "proc", "fonc": n.folder("dpar", "Paramètres")
  of "dcol": leaf("col", "select c.name, t.name + case when t.name like '%char' or t.name like '%binary' then '(' + case when c.max_length = -1 then 'max' else cast(case when t.name like 'n%' then c.max_length/2 else c.max_length end as varchar(9)) end + ')' when t.name in ('decimal','numeric') then '(' + cast(c.precision as varchar(9)) + ',' + cast(c.scale as varchar(9)) + ')' else '' end + case when c.is_nullable = 1 then ', null' else ', non null' end + case when c.is_identity = 1 then ', identité' else '' end from sys.columns c join sys.types t on t.user_type_id = c.user_type_id where c.object_id = " & oid & " order by c.column_id")
  of "dix": leaf("ix", "select i.name, lower(i.type_desc) + case when i.is_primary_key = 1 then ', clé primaire' when i.is_unique = 1 then ', unique' else '' end from sys.indexes i where i.name is not null and i.object_id = " & oid & " order by i.index_id")
  of "dcle": leaf("fk", "select name, 'vers ' + object_name(referenced_object_id) from sys.foreign_keys where parent_object_id = " & oid & " order by 1")
  of "dtrig": (for r in q("select name from sys.triggers where parent_id = " & oid & " order by 1"): n.kids.add Node(kind: "trig", label: r[0], db: n.db, sch: n.sch, name: r[0], depth: n.depth + 1, loaded: true))
  of "dpar": leaf("par", "select p.name, t.name + case when p.is_output = 1 then ', sortie' else '' end from sys.parameters p join sys.types t on t.user_type_id = p.user_type_id where p.name <> '' and p.object_id = " & oid & " order by p.parameter_id")
  else: discard
proc flat(): seq[Node] =
  var o: seq[Node]
  proc go(n: Node) = (o.add n; (if n.open: (for k in n.kids: go(k))))
  go(root)
  o
proc toggle(n: Node) =
  if n.kind in ["col", "ix", "fk", "par", "trig", "seq", "luc", "ft", "xsd", "syn", "tdb", "tsrv", "util", "compte", "audit", "lie", "travail"]: return
  if not n.open and not n.loaded:
    try: n.load except CatchableError as e: say(e.msg, true); return
  n.open = not n.open
proc addDoc(name, t, base: string) =
  let x = newDoc(name, t)
  if base != "": x.db = base
  docs.add x; di = docs.len - 1; focus = fEdit
proc source(base, sch, name: string): string =
  let r = ctlTry("use " & br(base) & " select definition from sys.sql_modules where object_id = object_id(" & lit(br(sch) & "." & br(name)) & ")")[^1].rows
  if r.len == 0 or r[0][0] == NullCell: raise newException(ValueError, "Définition introuvable : " & sch & "." & name)
  r[0][0]
proc openSource(base, sch, name: string) =
  ## ouvre le module en version ALTER, sans changer le nombre de lignes
  var t = source(base, sch, name)
  let h = modHead(t)
  if h.name != "" and not h.orAlter: t = t[0 ..< h.at] & "ALTER" & t[h.at + 6 .. ^1]
  addDoc(sch & "." & name & ".sql", t, base)
proc scriptTable(n: Node): string =
  let oid = "object_id(" & lit(br(n.sch) & "." & br(n.name)) & ")"
  let c = ctlTry("use " & br(n.db) & " select c.name, t.name, c.max_length, c.precision, c.scale, c.is_nullable, c.is_identity, d.definition, cc.definition from sys.columns c join sys.types t on t.user_type_id = c.user_type_id left join sys.default_constraints d on d.parent_object_id = c.object_id and d.parent_column_id = c.column_id left join sys.computed_columns cc on cc.object_id = c.object_id and cc.column_id = c.column_id where c.object_id = " & oid & " order by c.column_id")[^1].rows
  var l: seq[string]
  for r in c:
    var t = r[1]
    let n0 = parseInt(r[2])
    if t.endsWith("char") or t.endsWith("binary"): t.add "(" & (if n0 < 0: "max" elif t[0] == 'n': $(n0 div 2) else: $n0) & ")"
    elif t in ["decimal", "numeric"]: t.add "(" & r[3] & "," & r[4] & ")"
    if r[8] != NullCell: l.add "    " & br(r[0]) & " as " & r[8]
    else: l.add "    " & br(r[0]) & " " & t & (if r[6] == "1": " identity" else: "") & (if r[5] == "1": " null" else: " not null") & (if r[7] != NullCell: " default " & r[7] else: "")
  let x = ctlTry("use " & br(n.db) & " select i.name, i.is_primary_key, i.is_unique, i.type_desc, c.name, k.is_descending_key, k.is_included_column from sys.indexes i join sys.index_columns k on k.object_id = i.object_id and k.index_id = i.index_id join sys.columns c on c.object_id = k.object_id and c.column_id = k.column_id where i.object_id = " & oid & " order by i.index_id, k.is_included_column, k.index_column_id")[^1].rows
  var ix: OrderedTable[string, tuple[h: string, k, i: seq[string], pk: bool]]
  for r in x:
    if r[0] notin ix: ix[r[0]] = ((if r[1] == "1": "constraint " & br(r[0]) & " primary key " & r[3].toLowerAscii else: "create " & (if r[2] == "1": "unique " else: "") & r[3].toLowerAscii & " index " & br(r[0]) & " on " & br(n.sch) & "." & br(n.name)), @[], @[], r[1] == "1")
    if r[6] == "1": ix[r[0]].i.add br(r[4]) else: ix[r[0]].k.add br(r[4]) & (if r[5] == "1": " desc" else: "")
  var after = ""
  for v in ix.values:
    if v.pk: l.add "    " & v.h & " (" & v.k.join(", ") & ")"
    else: after.add v.h & (if v.k.len > 0: " (" & v.k.join(", ") & ")" else: "") & (if v.i.len > 0 and v.k.len > 0: " include (" & v.i.join(", ") & ")" else: "") & ";\n"
  "create table " & br(n.sch) & "." & br(n.name) & " (\n" & l.join(",\n") & "\n);\n" & after
proc ask(label, def: string, cb: proc(t: string) {.closure.}, hide = false) =
  modal = mPrompt; mLabel = label; mText = def; mPos = def.runeLen; mHide = hide; mDone = cb
proc menu(label: string, it: seq[Item], cb: proc(i: int) {.closure.}) =
  modal = mMenu; mLabel = label; mItems = it; mSel = 0; mTop = 0; mPick = cb
# ---- modèles : un onglet prêt à compléter, jamais exécuté d'office
proc clefEtTextes(n: Node): tuple[cle: string, textes: seq[string]] =
  let oid = "object_id(" & lit(br(n.sch) & "." & br(n.name)) & ")"
  for r in ctlTry("use " & br(n.db) & " select c.name, t.name, case when exists (select * from sys.indexes i join sys.index_columns k on k.object_id = i.object_id and k.index_id = i.index_id where i.object_id = c.object_id and i.is_unique = 1 and k.column_id = c.column_id) then 1 else 0 end from sys.columns c join sys.types t on t.user_type_id = c.user_type_id where c.object_id = " & oid & " order by c.column_id")[^1].rows:
    if r[2] == "1" and result.cle == "": result.cle = r[0]
    elif r[1] in ["char", "varchar", "nchar", "nvarchar", "text", "ntext", "xml"]: result.textes.add r[0]
  if result.cle == "": result.cle = "cle"
  if result.textes.len == 0: result.textes = @["champ"]
proc creerLucene(n: Node): string =
  let (k, t) = n.clefEtTextes
  let nom = "lx_" & n.name
  "create lucene index " & br(nom) & " on " & br(n.sch) & "." & br(n.name) & "\n    (" & br(k) & ", " & t.mapIt(br(it)).join(", ") & ");\ngo\n-- +mot exigé, -mot exclu, champ:mot, mot*, mot~1, \"une phrase\"\nselect *\nfrom lucene(" & br(nom) & ", N'mot', 1)\norder by score desc;"
proc importer(n: Node, quoi: string): string =
  let full = br(n.sch) & "." & br(n.name)
  "-- le fichier est lu par le serveur ; un chemin relatif part de son dossier d'imports\nbulk insert " & full & " from '" & (case quoi
    of "csv": n.name & ".csv'\nwith (format = 'CSV', firstrow = 2, fieldterminator = ';', maxerrors = 0);"
    of "natif": n.name & ".bcp'\nwith (datafiletype = 'native', keepidentity);   -- fichier de « bcp … out -n »"
    of "fmt": n.name & ".txt'\nwith (formatfile = '" & n.name & ".fmt');   -- .fmt de bcp, ou format XML"
    else: n.name & ".parquet'\nwith (format = 'PARQUET');   -- Zstandard, LZ4, Snappy, Gzip ou aucune compression")
proc aere(x: string): string =
  ## un document XML d'une seule ligne, mis en retrait pour la lecture
  if '\n' in x or "><" notin x: return x
  var p = 0
  var i = 0
  while i < x.len:
    let f = x.find('>', i)
    if f < 0: (result.add x[i .. ^1]; break)
    let deb = x.find('<', i)
    if deb < 0 or deb > f: (result.add x[i .. f]; i = f + 1; continue)
    result.add x[i ..< deb]
    let fin = x[deb + 1] == '/'
    if fin: p = max(0, p - 1)
    if deb == i and result.len > 0 and result[^1] == '>': (result.add '\n'; result.add repeat("  ", p))
    result.add x[deb .. f]
    if not fin and x[f - 1] != '/' and x[deb + 1] notin {'?', '!'}: inc p
    i = f + 1
const SqlJournal = "declare @f nvarchar(200) = N'{nom}_journal_' + format(sysdatetime(), 'yyyyMMdd_HHmmss');\nbackup log {base} to disk = @f;"
const SqlInstant = "restore headeronly from disk = '{nom}';\n-- la complète, la différentielle s'il y en a une, puis chaque journal dans l'ordre\nrestore database {copie} from disk = '{nom}' with norecovery;\n-- restore database {copie} from disk = '{nom}_diff' with norecovery;\nrestore log {copie} from disk = '{nom}_journal_…' with norecovery;\nrestore log {copie} from disk = '{nom}_journal_…' with stopat = '2026-01-01T12:00:00', recovery;"
const TravailSql = """exec msdb.dbo.sp_add_job @job_name = N'Entretien de nuit';
exec msdb.dbo.sp_add_jobstep @job_name = N'Entretien de nuit', @step_name = N'sauvegarde',
    @database_name = N'MaBase', @on_success_action = 3,   -- étape suivante
    @command = N'backup database MaBase to disk = ''MaBase'' with init;';
exec msdb.dbo.sp_add_jobstep @job_name = N'Entretien de nuit', @step_name = N'contrôle',
    @database_name = N'MaBase', @command = N'dbcc checkdb;';
exec msdb.dbo.sp_add_jobschedule @job_name = N'Entretien de nuit', @name = N'chaque nuit',
    @freq_type = 4, @freq_interval = 1, @active_start_time = 23000;   -- 02:30:00
exec msdb.dbo.sp_add_jobserver @job_name = N'Entretien de nuit';
-- essai immédiat : exec msdb.dbo.sp_start_job N'Entretien de nuit';"""
proc nodeMenu(n: Node) =
  let full = br(n.sch) & "." & br(n.name)
  var it: seq[Item]
  case n.kind
  of "table", "vue": it = @[("Lire les 1000 premières lignes", "top", ""), ("Compter les lignes", "count", ""), ("Modèle INSERT", "ins", ""), ("Modèle UPDATE", "upd", "")]
  of "proc": it = @[("Modifier (ALTER)", "alter", ""), ("Exécuter", "exec", ""), ("Déboguer", "dbg", "")]
  of "fonc", "trig": it = @[("Modifier (ALTER)", "alter", "")]
  of "base":
    it = @[("Nouveau script dans cette base", "new", ""), ("Sauvegarder", "sauve", ""), ("Sauvegarde différentielle", "sauvediff", ""), ("Sauvegarder le journal", "sauvelog", ""),
      ("Restaurer sous un autre nom", "restaure", ""), ("Revenir à un instant", "instant", ""), ("Contrôler (DBCC CHECKDB)", "controle", "")]
    if isNim: it.add ("Recompacter le fichier de données", "compacte", "")
    it.add ("Interroger un fichier du serveur", "fichier", "")
  of "serveur": it = @[("Nouveau script", "new", "")]
  of "luc": it = @[("Chercher…", "cherche", ""), ("Exemples de recherche", "exemples", ""), ("Script DROP", "dropluc", "")]
  of "dluc": it = @[("Créer un index Lucene", "newluc", "")]
  of "xsd": it = @[("Voir le schéma", "voirxsd", ""), ("Contrôler un document", "essaixsd", ""), ("Script DROP", "dropxsd", "")]
  of "dxsd": it = @[("Créer une collection de schémas", "newxsd", "")]
  of "syn": it = @[("Lire les 1000 premières lignes", "topsyn", ""), ("Script DROP", "dropsyn", "")]
  of "tdb", "tsrv": it = @[("Voir la définition", "deft", ""), ("Désactiver ou activer", "actif", ""), ("Script DROP", "dropt", "")]
  of "dtdb": it = @[("Créer un déclencheur DDL", "newddl", "")]
  of "dtsrv": it = @[("Créer un déclencheur de connexion", "newlogon", "")]
  of "compte":
    if n.extra != "rôle": it = @[("Débloquer", "debloque", ""), ("Changer le mot de passe", "mdp", ""), ("Désactiver", "desact", "")]
  of "dcompte": it = @[("Créer un compte", "newcompte", "")]; (if isNim: it.add ("Échecs et blocages en cours", "blocages", ""))
  of "audit": it = @[("Lire le journal", "lireaudit", ""), ((if n.extra == "actif": "Arrêter" else: "Démarrer"), "etataudit", ""), ("Script DROP", "dropaudit", "")]
  of "travail": it = @[("Lancer maintenant", "lance", ""), ("Arrêter", "stoppe", ""), ("Historique", "histo", ""), ("Étapes et planifications", "etapes", ""), ((if n.extra == "suspendu": "Reprendre" else: "Suspendre"), "suspend", ""), ("Script DROP", "droptrav", "")]
  of "dagent": it = @[("Créer un travail planifié", "newtrav", "")]
  of "daudit": it = @[("Créer un audit", "newaudit", "")]
  of "lie": it = @[("Interroger", "liequery", ""), ("Transaction répartie", "lietran", ""), ("Script DROP", "droplie", "")]
  of "dlie": it = @[("Lier un serveur", "newlie", "")]; (if isNim: it.add ("Transactions réparties en cours", "reparties", ""))
  else: discard
  if n.kind == "vue": it.add ("Modifier (ALTER)", "alter", "")
  if n.kind == "table":
    it.add ("Script CREATE TABLE", "create", "")
    if isNim: it.add ("Occupation sur disque", "disk", "")
    it.add ("Importer un CSV", "imp:csv", "")
    it.add ("Importer un Parquet", "imp:parquet", "")
    it.add ("Importer un fichier natif de bcp", "imp:natif", "")
    it.add ("Importer avec un fichier de format", "imp:fmt", "")
    it.add ("Compteur IDENTITY", "ident", "")
  if n.kind in ["table", "vue"] and isNim: it.add ("Créer un index Lucene", "luc", "")
  if n.kind == "table": it.add ("Créer un index plein texte", "ft", "")
  if n.kind in ["table", "vue", "proc", "fonc", "trig"]: it.add ("Script DROP", "drop", "")
  it.add ("Actualiser", "ref", "")
  menu(n.label, it, proc(i: int) =
    try:
      case it[i].ins
      of "top": (addDoc(n.name & ".sql", "select top (1000) *\nfrom " & full & ";", n.db); d().run)
      of "count": (addDoc(n.name & ".sql", "select count_big(*) as Lignes\nfrom " & full & ";", n.db); d().run)
      of "disk": (addDoc(n.name & ".sql", "exec sp_atlas_stockage " & lit(n.name) & ";", n.db); d().run)
      of "ins", "upd":
        let c = ctlTry("use " & br(n.db) & " select name from sys.columns where is_computed = 0 and object_id = object_id(" & lit(full) & ") order by column_id")[^1].rows.mapIt(br(it[0]))
        if it[i].ins == "ins": addDoc(n.name & ".sql", "insert into " & full & "\n    (" & c.join(", ") & ")\nvalues\n    (" & c.mapIt("null").join(", ") & ");", n.db)
        else: addDoc(n.name & ".sql", "update " & full & "\nset " & c.mapIt(it & " = " & it).join(",\n    ") & "\nwhere 1 = 0;", n.db)
      of "alter": openSource(n.db, n.sch, n.name)
      of "create": addDoc(n.name & ".sql", scriptTable(n), n.db)
      of "drop": addDoc("suppression.sql", "drop " & (case n.kind
        of "table": "table"
        of "vue": "view"
        of "proc": "procedure"
        of "fonc": "function"
        else: "trigger") & " " & full & ";", n.db)
      of "exec", "dbg":
        let p = ctlTry("use " & br(n.db) & " select p.name, t.name, p.is_output from sys.parameters p join sys.types t on t.user_type_id = p.user_type_id where p.name <> '' and p.object_id = object_id(" & lit(full) & ") order by p.parameter_id")[^1].rows
        var t = ""
        for r in p: (if r[2] == "1": t.add "declare " & r[0] & " sql_variant;\n")
        t.add "exec " & full
        for j, r in p: t.add (if j > 0: "," else: "") & "\n    " & r[0] & " = " & (if r[2] == "1": r[0] & " output" else: "null") & (if j < p.len - 1: "" else: ";") & "   -- " & r[1]
        t = t.replace(";   --", "   --")
        addDoc(n.name & ".sql", t, n.db)
        if it[i].ins == "dbg": (if p.len == 0: d().run(debug = true) else: say("Renseignez les paramètres, puis Alt+F5 pour déboguer."))
      of "luc": addDoc("lucene_" & n.name & ".sql", creerLucene(n), n.db)
      of "newluc": addDoc("lucene.sql", "create lucene index lx_nom on dbo.MaTable\n    (Id, Titre, Texte);   -- la clé, puis les champs", n.db)
      of "ft":
        let (_, t) = n.clefEtTextes
        let k = ctlTry("use " & br(n.db) & " select top 1 i.name from sys.indexes i where i.is_unique = 1 and i.object_id = object_id(" & lit(full) & ") order by i.index_id")[^1].rows
        addDoc("texte_" & n.name & ".sql", "create fulltext index on " & full & " (" & t.mapIt(br(it)).join(", ") & ")\n    key index " & (if k.len > 0: br(k[0][0]) else: "index_unique") & ";\ngo\nselect *\nfrom " & full & "\nwhere contains(*, N'mot');", n.db)
      of "imp:csv", "imp:parquet", "imp:natif", "imp:fmt": addDoc("import_" & n.name & ".sql", importer(n, it[i].ins[4 .. ^1]), n.db)
      of "ident": addDoc("identity_" & n.name & ".sql", "dbcc checkident(" & lit(full)[1 .. ^1] & ", noreseed);\n-- dbcc checkident(" & lit(full)[1 .. ^1] & ", reseed, 0);", n.db)
      of "sauve": addDoc("sauvegarde.sql", "backup database " & br(n.db) & "\nto disk = '" & n.db & "'\nwith init, stats = 10;", n.db)
      of "sauvediff": addDoc("sauvegarde.sql", "backup database " & br(n.db) & "\nto disk = '" & n.db & "_diff'\nwith differential, init, stats = 10;", n.db)
      of "sauvelog": addDoc("journal.sql", SqlJournal.multiReplace(("{base}", br(n.db)), ("{nom}", n.db)), n.db)
      of "instant": addDoc("restauration.sql", SqlInstant.multiReplace(("{copie}", br(n.db & "_copie")), ("{nom}", n.db)), "master")
      of "restaure": addDoc("restauration.sql", "restore database " & br(n.db & "_copie") & "\nfrom disk = '" & n.db & "'\nwith stats = 10;", "master")
      of "controle": addDoc("controle.sql", "dbcc checkdb;   -- tables, index, index inversés", n.db)
      of "compacte": addDoc("compactage.sql", "exec sp_atlas_compacter;", n.db)
      of "fichier": addDoc("fichier.sql", "select top (100) *\nfrom openrowset(bulk 'fichier.parquet', format = 'PARQUET') as f;\ngo\nselect top (100) *\nfrom openrowset(bulk 'fichier.csv', format = 'CSV', firstrow = 2, fieldterminator = ';')\n    with (Code int, Libelle nvarchar(100), Prix decimal(9,2)) as f;", n.db)
      of "cherche": ask("Recherche Lucene dans " & n.name, "", proc(t: string) =
        if t.strip != "": (addDoc("recherche.sql", "select *\nfrom lucene(" & br(n.name) & ", " & lit(t.strip) & ", 1)\norder by score desc;", n.db); d().run))
      of "exemples":
        let c = ctlTry("use " & br(n.db) & " select c.column_name from sys.lucene_index_columns c join sys.lucene_indexes i on i.index_id = c.index_id where i.name = " & lit(n.name) & " and c.is_key = 0 order by c.index_column_id")[^1].rows
        let f = (if c.len > 0: c[0][0] else: "champ")
        var t = ""
        for (q, m) in [("chat", "le mot, dans n'importe quel champ"), ("+chat -chien", "l'un exigé, l'autre exclu"), (f & ":chat AND " & f & ":noir", "dans un champ précis"), ("\"chat noir\"~2", "les mots à deux places l'un de l'autre"), ("chat*", "les mots qui commencent ainsi"), ("chta~1", "à une faute près"), (f & ":chat^3 OR chien", "le premier compte triple")]:
          t.add "-- " & m & "\nselect * from lucene(" & br(n.name) & ", " & lit(q) & ", 1) order by score desc;\n"
        addDoc("exemples.sql", t, n.db)
      of "dropluc":
        let o = ctlTry("use " & br(n.db) & " select object_name from sys.lucene_indexes where name = " & lit(n.name))[^1].rows
        addDoc("suppression.sql", "drop lucene index " & br(n.name) & " on " & (if o.len > 0: o[0][0].split('.').mapIt(br(it)).join(".") else: "?") & ";", n.db)
      of "voirxsd": addDoc(n.name & ".xsd", aere(ctlTry("use " & br(n.db) & " select cast(xml_schema_namespace(" & lit(n.sch) & ", " & lit(n.name) & ") as nvarchar(max))")[^1].rows[0][0]), n.db)
      of "essaixsd": addDoc("controle_" & n.name & ".sql", "declare @x xml(" & full & ") = N'<racine/>';\nselect @x as Document;", n.db)
      of "dropxsd": addDoc("suppression.sql", "drop xml schema collection " & full & ";", n.db)
      of "newxsd": addDoc("schema.sql", "create xml schema collection dbo.Commandes as N'\n<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\">\n  <xs:element name=\"commandes\"><xs:complexType><xs:sequence>\n      <xs:element name=\"commande\" maxOccurs=\"unbounded\"><xs:complexType>\n        <xs:attribute name=\"id\" type=\"xs:int\" use=\"required\"/>\n        <xs:attribute name=\"jour\" type=\"xs:date\"/>\n      </xs:complexType></xs:element>\n    </xs:sequence></xs:complexType>\n" & (if isNim: "    <xs:unique name=\"Numero\"><xs:selector xpath=\"commande\"/><xs:field xpath=\"@id\"/></xs:unique>\n" else: "") & "  </xs:element>\n</xs:schema>';", n.db)
      of "topsyn": (addDoc(n.name & ".sql", "select top (1000) *\nfrom " & br(n.name) & ";", n.db); d().run)
      of "dropsyn": addDoc("suppression.sql", "drop synonym " & br(n.name) & ";", n.db)
      of "deft": addDoc(n.name & ".sql", ctlTry((if n.db != "": "use " & br(n.db) else: "use master") & " select m.definition from sys." & (if n.kind == "tsrv" and not isNim: "server_sql_modules m join sys.server_triggers" else: "sql_modules m join sys.triggers") & " t on t.object_id = m.object_id where t.name = " & lit(n.name))[^1].rows[0][0], n.db)
      of "actif": addDoc("declencheur.sql", (if n.extra == "désactivé": "enable" else: "disable") & " trigger " & br(n.name) & " on " & (if n.kind == "tdb": "database" else: "all server") & ";", n.db)
      of "dropt": addDoc("suppression.sql", "drop trigger " & br(n.name) & " on " & (if n.kind == "tdb": "database" else: "all server") & ";", n.db)
      of "newddl": addDoc("declencheur.sql", "create trigger garde on database\nfor drop_table, alter_table\nas\nbegin\n    print eventdata().value('(/EVENT_INSTANCE/TSQLCommand/CommandText)[1]', 'nvarchar(max)');\nend;", n.db)
      of "newlogon": addDoc("connexion.sql", "-- s'il refuse tout le monde : relancer le serveur avec --declencheurs_connexion=non\ncreate trigger filtre on all server\nfor logon\nas\nif original_login() = 'invite' and datepart(hour, getdate()) not between 8 and 18\n    rollback;", "master")
      of "debloque": ask("Nouveau mot de passe de " & n.name & " (vide : garder l'actuel)", "", proc(t: string) =
        try:
          if t == "":
            if not isNim: raise newException(ValueError, "SQL Server exige un mot de passe pour débloquer.")
            discard ctlTry("exec sp_atlas_blocages @liberer = " & lit(n.name))
          else: discard ctlTry("alter login " & br(n.name) & " with password = " & lit(t) & " unlock")
          say("Compte débloqué : " & n.name)
        except CatchableError as e: say(e.msg, true), hide = true)
      of "mdp": ask("Nouveau mot de passe de " & n.name, "", proc(t: string) =
        try: (if t != "": (discard ctlTry("alter login " & br(n.name) & " with password = " & lit(t)); say("Mot de passe changé : " & n.name)))
        except CatchableError as e: say(e.msg, true), hide = true)
      of "desact": addDoc("compte.sql", "alter login " & br(n.name) & " disable;", "master")
      of "newcompte": addDoc("compte.sql", "create login lecteur with password = N'à changer';\ngo\nuse MaBase;\ncreate user lecteur for login lecteur;\nalter role db_datareader add member lecteur;", "master")
      of "blocages": (addDoc("blocages.sql", "exec sp_atlas_blocages;   -- @liberer = N'compte', une adresse, ou '*'", "master"); d().run)
      of "lireaudit":
        let r = ctlTry("select log_file_path, log_file_name from sys.server_file_audits where name = " & lit(n.name))[^1].rows
        let f = (if r.len > 0: r[0][0] else: "")
        addDoc("audit_" & n.name & ".sql", "select top (1000) event_time, action_id, succeeded, server_principal_name, database_name, object_name, statement\nfrom sys.fn_get_audit_file(" & lit(f & (if f != "" and f[^1] notin {'/', '\\'}: "/" else: "") & n.name & "*.sqlaudit") & ", default, default)\norder by event_time desc;", "master"); d().run
      of "etataudit": addDoc("audit.sql", "alter server audit " & br(n.name) & " with (state = " & (if n.extra == "actif": "off" else: "on") & ");", "master")
      of "lance": (addDoc("travail.sql", "exec msdb.dbo.sp_start_job " & lit(n.name) & ";", "msdb"); d().run)
      of "stoppe": (addDoc("travail.sql", "exec msdb.dbo.sp_stop_job " & lit(n.name) & ";", "msdb"); d().run)
      of "histo": (addDoc("historique.sql", "select top (200) msdb.dbo.agent_datetime(h.run_date, h.run_time) as Debut, h.step_id as Etape, h.step_name as Nom,\n    choose(h.run_status + 1, 'échec', 'réussi', 'reprise', 'arrêté') as Issue, h.run_duration as Duree, h.message as Message\nfrom msdb.dbo.sysjobhistory h\njoin msdb.dbo.sysjobs j on j.job_id = h.job_id\nwhere j.name = " & lit(n.name) & "\norder by h.instance_id desc;", "msdb"); d().run)
      of "etapes": (addDoc("etapes.sql", "exec msdb.dbo.sp_help_jobstep @job_name = " & lit(n.name) & ";\nexec msdb.dbo.sp_help_jobschedule @job_name = " & lit(n.name) & ";", "msdb"); d().run)
      of "suspend": addDoc("travail.sql", "exec msdb.dbo.sp_update_job @job_name = " & lit(n.name) & ", @enabled = " & (if n.extra == "suspendu": "1" else: "0") & ";", "msdb")
      of "droptrav": addDoc("suppression.sql", "exec msdb.dbo.sp_delete_job @job_name = " & lit(n.name) & ";", "msdb")
      of "newtrav": addDoc("travail.sql", TravailSql, "msdb")
      of "dropaudit": addDoc("suppression.sql", "alter server audit " & br(n.name) & " with (state = off);\ndrop server audit " & br(n.name) & ";", "master")
      of "newaudit": addDoc("audit.sql", "create server audit Suivi\n    to file (filepath = 'audits', maxsize = 50 MB, max_rollover_files = 10);\ncreate server audit specification SuiviServeur for server audit Suivi\n    add (failed_login_group), add (server_principal_change_group)\n    with (state = on);\nalter server audit Suivi with (state = on);\ngo\nuse MaBase;\ncreate database audit specification SuiviBase for server audit Suivi\n    add (delete, update on dbo.MaTable by public)\n    with (state = on);", "master")
      of "liequery": addDoc(n.name & ".sql", "select * from openquery(" & br(n.name) & ", 'select name from sys.databases');\n-- ou : select * from " & br(n.name) & ".MaBase.dbo.MaTable;", d().db)
      of "lietran": addDoc(n.name & ".sql", "set xact_abort on;\nbegin distributed transaction;\n    update dbo.Compte set Solde = Solde - 100 where Id = 1;\n    update " & br(n.name) & ".MaBase.dbo.Compte set Solde = Solde + 100 where Id = 1;\ncommit;", d().db)
      of "droplie": addDoc("suppression.sql", "exec sp_dropserver @server = " & lit(n.name) & ", @droplogins = 'droplogins';", "master")
      of "newlie": addDoc("serveur_lie.sql", "exec sp_addlinkedserver @server = N'DISTANT', @srvproduct = N'', @provider = N'MSOLEDBSQL', @datasrc = N'127.0.0.1,1433';\nexec sp_addlinkedsrvlogin @rmtsrvname = N'DISTANT', @useself = 'false', @rmtuser = N'sa', @rmtpassword = N'à changer';", "master")
      of "reparties": (addDoc("reparties.sql", "exec sp_atlas_reparties;", "master"); d().run)
      of "new": addDoc("Script " & $(docs.len + 1), "", n.db)
      else: (n.load; n.open = true)
    except CatchableError as e: say(e.msg, true))

# ---- F2 : outils
type Outil = tuple[label, nom, sql: string, nim, lance: bool]
let Outils: array[3, tuple[titre: string, l: seq[Outil]]] = [
  ("Surveiller", @[("Sessions et verrous", "verrous", "exec sp_atlas_verrous;", true, true), ("Transactions ouvertes", "transactions", "exec sp_atlas_transactions;", true, true),
    ("Transactions réparties", "reparties", "exec sp_atlas_reparties;", true, true), ("Requêtes les plus coûteuses", "historique", "exec sp_atlas_historique;", true, true),
    ("Échecs de connexion et blocages", "blocages", "exec sp_atlas_blocages;", true, true), ("Index Lucene : lignes, taille, retard", "lucene", "select name, object_name, fields, documents, size_on_disk / 1024 as Ko, pending as a_relire\nfrom sys.lucene_indexes;", true, true),
    ("Sauvegardes faites", "sauvegardes", "select database_name, type, backup_finish_date, backup_size / 1024 as Ko, physical_device_name\nfrom msdb.dbo.backupset b join msdb.dbo.backupmediafamily m on m.media_set_id = b.media_set_id\norder by backup_set_id desc;", false, true),
    ("Espace occupé", "espace", "exec sp_atlas_stockage;", true, true), ("Connexions en cours", "connexions", "select session_id, login_name, host_name, program_name, status\nfrom sys.dm_exec_sessions;", false, true)]),
  ("Entretenir", @[("Contrôler la base", "controle", "dbcc checkdb;", false, false), ("Point de contrôle", "point", "checkpoint;", false, false), ("Recompacter le fichier de données", "compactage", "exec sp_atlas_compacter;", true, false),
    ("Sauvegarder la base", "sauvegarde", "backup database {base} to disk = '{nom}' with init, stats = 10;", false, false),
    ("Sauvegarder les changements seuls", "differentielle", "backup database {base} to disk = '{nom}_diff' with differential, init, stats = 10;", false, false),
    ("Sauvegarder le journal", "journal", SqlJournal, false, false), ("Revenir à un instant", "instant", SqlInstant, false, false),
    ("Restaurer un .bak de SQL Server", "bak", "restore headeronly from disk = 'C:\\chemin\\base.bak';\nrestore filelistonly from disk = 'C:\\chemin\\base.bak';\nrestore database MaBase from disk = 'C:\\chemin\\base.bak' with stats = 10;", true, false)]),
  ("Modèles", @[("Interroger un fichier Parquet ou CSV", "fichier", "select top (100) *\nfrom openrowset(bulk 'fichier.parquet', format = 'PARQUET') as f;\ngo\nselect top (100) *\nfrom openrowset(bulk 'fichier.csv', format = 'CSV', firstrow = 2, fieldterminator = ';')\n    with (Code int, Libelle nvarchar(100), Prix decimal(9,2)) as f;", false, false),
    ("Fichier de format (.fmt)", "modele.fmt", "14.0\n3\n1  SQLCHAR  0  0  \";\"     1  Code     \"\"\n2  SQLCHAR  0  0  \";\"     0  Ignore   \"\"\n3  SQLCHAR  0  0  \"\\r\\n\"  2  Libelle  French_CI_AS\n", false, false),
    ("Contrôler du XML : validate", "validate", "declare @x xml(dbo.Commandes) = N'<commandes><commande id=\"1\"/></commandes>';\nselect @x.query('validate {<commandes><commande id=\"{2 + 3}\"/></commandes>}') as Controle;", true, false),
    ("Choisir selon un type : typeswitch", "typeswitch", "declare @x xml = N'<r><n>5</n><n>douze</n></r>';\nselect @x.query('for $n in /r/n return\n    typeswitch (if (number($n) = number($n)) then number($n) else string($n))\n        case $v as xs:double return <nombre>{$v}</nombre>\n        default $v return <texte>{$v}</texte>') as Resultat;", false, false),
    ("Colonne json : lire, modifier, chercher", "json", "create table dbo.Fiche(Id int primary key, Doc json not null);\ninsert dbo.Fiche values (1, N'{\"nom\":\"Ada\",\"tags\":[\"vip\",\"paris\"],\"age\":36}');\nupdate dbo.Fiche set Doc.modify('$.age', 37) where Id = 1;\nselect json_value(Doc, '$.nom') as Nom, json_value(Doc, '$.age' returning int) as Age, json_contains(Doc, 'vip', '$.tags[*]') as Vip\nfrom dbo.Fiche\nwhere json_value(Doc, '$.age' returning int) between 30 and 40;", false, false),
    ("Vecteurs : les plus proches", "vecteurs", "declare @q vector(3) = '[1, 0.1, 0]';\nselect a.Id, s.distance\nfrom vector_search(table = dbo.Article as a, column = Sens, similar_to = @q, metric = 'cosine', top_n = 10) as s\norder by s.distance;", false, false),
    ("Index de vecteurs, de formes et de JSON", "index", "create vector index vx_Sens on dbo.Article(Sens) with (metric = 'cosine', type = 'DiskANN');\ncreate spatial index gx_Pos on dbo.Lieu(Pos);\ncreate json index jx_Doc on dbo.Fiche(Doc) for ('$.nom', '$.tags');", false, false),
    ("Toutes les formes d'un mot", "racines", "create fulltext index on dbo.Article(Titre language 1036) key index PK_Article;\ngo\nselect * from dbo.Article where freetext(Titre, N'chanter');   -- chante, chantait, chanteront…\nselect * from dbo.Article where contains(Titre, N'formsof(inflectional, cheval)');", false, false),
    ("Plan au format de SQL Server", "plan", "set showplan_xml on;\ngo\nselect name from sys.tables order by name;   -- montrée, non exécutée ; enregistrée en .sqlplan, SSMS la dessine\ngo\nset showplan_xml off;", false, false),
    ("Travail planifié (SQL Agent)", "travail", TravailSql, false, false),
    ("Géographie : distances et zones", "geographie", "declare @ici geography = geography::Point(48.8566, 2.3522, 4326);   -- latitude, longitude\ndeclare @zone geography = @ici.STBuffer(5000);                       -- mètres\nselect Nom, Pos.Lat as Latitude, Pos.Long as Longitude, Pos.STDistance(@ici) as Metres, Pos.STAsText() as Texte\nfrom dbo.Lieu\nwhere Pos.STIntersects(@zone) = 1\norder by Metres;\n-- les trois plus proches : un index spatial suffit, sans filtre\nselect top (3) Nom, Pos.STDistance(@ici) as Metres from dbo.Lieu\nwhere Pos.STDistance(@ici) is not null order by Pos.STDistance(@ici);", false, false),
    ("Transaction répartie", "repartie", "set xact_abort on;\nbegin distributed transaction;\n    update dbo.Compte set Solde = Solde - 100 where Id = 1;\n    update DISTANT.MaBase.dbo.Compte set Solde = Solde + 100 where Id = 1;\ncommit;", false, false),
    ("Modifier sous un curseur", "curseur", "declare c cursor for select Id, Prix from dbo.Produit for update of Prix;\ndeclare @id int, @p decimal(9,2);\nopen c;\nfetch next from c into @id, @p;\nwhile @@fetch_status = 0\nbegin\n    update dbo.Produit set Prix = @p * 1.1 where current of c;\n    fetch next from c into @id, @p;\nend;\nclose c; deallocate c;", false, false),
    ("Chiffrer par phrase secrète", "chiffrer", "declare @c varbinary(8000) = encryptbypassphrase(N'ma phrase', N'un secret');\nselect @c as Chiffre, cast(decryptbypassphrase(N'ma phrase', @c) as nvarchar(100)) as Clair;", false, false)])]
proc outils() =
  menu("Outils", Outils.mapIt((it.titre, "", "")), proc(i: int) =
    let l = Outils[i].l.filterIt(isNim or not it.nim)
    menu(Outils[i].titre, l.mapIt((it.label, "", "")), proc(j: int) =
      let b = d().db
      let o = l[j]
      addDoc((if '.' in o.nom: o.nom else: o.nom & ".sql"), o.sql.multiReplace(("{base}", br(b)), ("{nom}", b), ("{copie}", br(b & "_copie"))), b)
      if o.lance: d().run))

# ---------------------------------------------------------------- saisie assistée
proc loadMeta(base: string) =
  if metaDb == base: return
  metaDb = base; metaObj = @[]; metaCol.clear
  try:
    let r = ctlTry("use " & br(base) & " select schema_name(schema_id), name, type from sys.objects where type in ('U','V','P','FN','IF','TF') order by 2; select schema_name(o.schema_id), o.name, c.name, t.name from sys.columns c join sys.objects o on o.object_id = c.object_id join sys.types t on t.user_type_id = c.user_type_id where o.type in ('U','V') order by o.name, c.column_id")
    let k = r.len - 2
    for x in r[k].rows: metaObj.add ((if x[0] == "dbo": x[1] else: x[0] & "." & x[1]), (if x[0] == "dbo": "dbo." & x[1] else: x[0] & "." & x[1]), (case x[2].strip
      of "U": "table"
      of "V": "vue"
      of "P": "procédure"
      else: "fonction"))
    for x in r[k + 1].rows: (for n in [x[1].toLowerAscii, x[0].toLowerAscii & "." & x[1].toLowerAscii]: metaCol.mgetOrPut(n, @[]).add (x[2], x[2], x[3]))
    for (k, q) in [("index Lucene", (if isNim: "select '', name from sys.lucene_indexes" else: "")), ("schéma XML", "select schema_name(schema_id), name from sys.xml_schema_collections where name <> 'sys'"), ("synonyme", "select '', name from sys.synonyms"), ("serveur lié", "select '', name from sys.servers where is_linked = 1")]:
      if q == "": continue
      for x in ctlTry("use " & br(base) & " " & q)[^1].rows: metaObj.add ((if x[0] in ["", "dbo"]: x[1] else: x[0] & "." & x[1]), (if x[0] == "": x[1] else: x[0] & "." & x[1]), k)
  except CatchableError as e: say(e.msg, true)
proc aliasesOf(t: string): Table[string, string] =
  let m = mots(t)
  var i = 0
  while i < m.len:
    if not m[i].q and m[i].s.toLowerAscii in ["from", "join", "update", "into", "merge", ","] and i + 1 < m.len and (m[i+1].q or m[i+1].s[0] in IdentStartChars + {'#', '@'}):
      var j = i + 1
      var n = m[j].s.toLowerAscii
      while j + 2 < m.len and m[j+1].s == "." and not m[j+1].q: (n.add "." & m[j+2].s.toLowerAscii; j += 2)
      if m[i].s != "," or j + 1 < m.len and (m[j+1].s.toLowerAscii notin Kws and m[j+1].s[0] in IdentStartChars):
        result[n.split('.')[^1]] = n
        if j + 1 < m.len and m[j+1].s.toLowerAscii == "as": inc j
        if j + 1 < m.len and (m[j+1].q or m[j+1].s[0] in IdentStartChars and m[j+1].s.toLowerAscii notin Kws): result[m[j+1].s.toLowerAscii] = n
      i = j + 1
    else: inc i
proc complete() =
  let d = d()
  loadMeta(d.db)
  let l = d.L[d.cy]
  var a = d.cx
  while a > 0 and ident(l[a-1]): dec a
  let w = toLowerAscii($l[a ..< d.cx])
  var pool: seq[Item]
  let all = d.text
  var more = false
  if a > 0 and l[a-1].int == 46:
    var b = a - 1
    while b > 0 and (ident(l[b-1]) or l[b-1].int in [91, 93]): dec b
    let q = toLowerAscii($l[b ..< a-1]).multiReplace(("[", ""), ("]", ""))
    let t = aliasesOf(all).getOrDefault(q, q)
    pool = metaCol.getOrDefault(t, metaCol.getOrDefault(t.split('.')[^1]))
    if pool.len == 0: (for o in metaObj: (if o.ins.toLowerAscii.startsWith(q & "."): pool.add (o.ins[q.len + 1 .. ^1], o.ins[q.len + 1 .. ^1], o.kind)))
  else:
    var seen: HashSet[string]
    for v in mots(all).filterIt(it.s[0] in {'@', '#'} and it.s.len > 1).mapIt(it.s): (if not seen.containsOrIncl(v.toLowerAscii) and v.toLowerAscii != w: pool.add (v, v, (if v[0] == '@': "variable" else: "table temporaire")))
    for t in aliasesOf(all).values: (for c in metaCol.getOrDefault(t): (if not seen.containsOrIncl(c.label.toLowerAscii): pool.add c))
    pool.add metaObj
    for k in Kws: pool.add (k, k, "mot-clé")
    for k in Fns: pool.add (k, k & "(", "fonction")
    more = true
  cItems = @[]
  for p in pool: (if p.label.toLowerAscii.startsWith(w): cItems.add p)
  if w != "": (for p in pool: (if not p.label.toLowerAscii.startsWith(w) and w in p.label.toLowerAscii: cItems.add p))
  if more and w == "": (var o: seq[Item]; (for x in cItems: (if x.kind != "mot-clé": o.add x)); cItems = o)
  if cItems.len > 300: cItems.setLen 300
  cPick = 0; cTop = 0; cStart = a
  if cItems.len == 0: say("Aucune proposition.")
proc accept() =
  let d = d()
  d.save("")
  d.L[d.cy] = d.L[d.cy][0 ..< cStart] & d.L[d.cy][d.cx .. ^1]
  d.cx = cStart
  d.insert cItems[cPick].ins
  cItems = @[]

# ---------------------------------------------------------------- affichage
proc drawGrid(g: Grid, x, y, w, h: int, act: bool, nulls = true) =
  scr.fill(x, y, w, h, col(cTexte, cFond))
  if g == nil or g.cols.len == 0 or h < 2: return
  g.y = clamp(g.y, 0, max(0, g.rows.len - 1)); g.x = clamp(g.x, 0, g.cols.len - 1)
  g.top = clamp(g.top, max(0, g.y - (h - 2)), g.y)
  g.left = min(g.left, g.x)
  while true:        # la colonne choisie doit être visible
    var s = 0
    for i in g.left .. g.x: s += g.w[i] + 2
    if s <= w or g.left >= g.x: break
    inc g.left
  var cx = x
  for i in g.left ..< g.cols.len:
    if cx >= x + w: break
    let lw = min(g.w[i] + 2, x + w - cx)
    let last = i == g.cols.len - 1
    scr.text(cx, y, (if last: x + w - cx else: lw), " " & (if g.cols[i].name == "": "(sans nom)" else: g.cols[i].name), col(cAcc, cBarre, bold = true))
    for j in 0 ..< h - 1:
      let r = g.top + j
      if r >= g.rows.len: break
      let v = if i < g.rows[r].len: g.rows[r][i] else: ""
      let here = act and r == g.y
      let bg = if here and i == g.x: cSel elif here: cLigne elif j mod 2 == 1: 0x181C22'i32 else: cFond
      let nul = v == NullCell
      scr.fill(cx, y + 1 + j, (if last: x + w - cx else: lw), 1, col(cTexte, bg))
      let st = col((if nul: cGris elif r in g.marks: cJaune else: cTexte), bg, bold = r in g.marks)
      if g.cols[i].num and not last: scr.text(cx, y + 1 + j, lw - 1, (if nul: "NULL" else: v), st, right = true)
      else: scr.put(cx + 1, y + 1 + j, (if nul: "NULL" else: v), st, (if last: x + w - cx - 1 else: lw - 1))
    cx += lw
proc drawTree(g: Grid, x, y, w, h: int, act: bool) =
  ## arbre d'exécution : colonnes choisies, barre de durée propre
  scr.fill(x, y, w, h, col(cTexte, cFond))
  if g == nil: scr.put(x + 2, y + 1, "Activez les statistiques (F7), puis exécutez : l'arbre des volumes s'affiche ici.", col(cGris, cFond)); return
  if g.rows.len == 0 or h < 2: return
  var ix: Table[string, int]
  for i, c in g.cols: ix[c.name] = i
  g.y = clamp(g.y, 0, g.rows.len - 1); g.top = clamp(g.top, max(0, g.y - (h - 3)), g.y)
  const cs = [("Executions", "Exéc.", 7), ("LignesLues", "Lues", 11), ("LignesFiltrees", "Filtrées", 11), ("LignesProduites", "Produites", 11), ("CumulLignesLues", "Σ lues", 12), ("CumulPagesDisque", "Σ disque", 9), ("DureeMs", "ms", 10), ("DureePropreMs", "propre", 9)]
  var rest = 0
  for c in cs: rest += c[2]
  let tw = max(24, w - rest - 7)
  scr.fill(x, y, w, 1, col(cAcc, cBarre))
  scr.put(x + 1, y, "Opération", col(cAcc, cBarre, bold = true), tw)
  var cx = x + tw
  for c in cs: (scr.text(cx, y, c[2], c[1], col(cAcc, cBarre, bold = true), right = true); cx += c[2])
  var tot = 0.001
  for r in g.rows: tot = max(tot, parseFloat(r[ix["DureePropreMs"]]))
  for j in 0 ..< h - 2:
    let k = g.top + j
    if k >= g.rows.len: break
    let r = g.rows[k]
    let bg = if act and k == g.y: cSel else: cFond
    scr.fill(x, y + 1 + j, w, 1, col(cTexte, bg))
    let own = parseFloat(r[ix["DureePropreMs"]])
    let hot = own / tot
    let st = col((if hot > 0.5: cRouge elif hot > 0.15: cJaune else: cTexte), bg)
    scr.put(x + 1, y + 1 + j, r[ix["Arbre"]].replace("|-- ", "└ "), st, tw - 2)
    cx = x + tw
    for c in cs:
      let v = (let q = ix.getOrDefault(c[0], -1); (if q < 0: "" elif r[q] == "0" or r[q] == "0.000": "·" else: r[q]))
      scr.text(cx, y + 1 + j, c[2], v, col((if v == "·": cGris else: st.fg), bg), right = true); cx += c[2]
    scr.put(cx + 1, y + 1 + j, repeat("█", int(hot * 5 + 0.5)), col(st.fg, bg), 5)
  let r = g.rows[g.y]
  var dt = r[ix["Detail"]]
  if dt == NullCell: dt = ""
  let pv = r[ix["Provenance"]]
  scr.text(x, y + h - 1, w, " " & dt.replace("\n", " ") & (if pv != NullCell and pv != "": "   ← " & pv else: ""), col(cTexte, cBarre))
proc drawMsgs(d: Doc, x, y, w, h: int, act: bool) =
  scr.fill(x, y, w, h, col(cTexte, cFond))
  d.my = clamp(d.my, 0, max(0, d.msgs.len - 1))
  d.mtop = clamp(d.mtop, max(0, d.my - h + 1), d.my)
  for j in 0 ..< h:
    let k = d.mtop + j
    if k >= d.msgs.len: break
    let m = d.msgs[k]
    let bg = if act and k == d.my: cSel else: cFond
    scr.text(x, y + j, w, " " & m.text, col((if m.err: cRouge else: cTexte), bg))
proc drawDbg(x, y, w, h: int, act: bool) =
  if dVars == nil: (scr.fill(x, y, w, h, col(cTexte, cFond)); scr.put(x + 2, y + 1, "Alt+F5 démarre le débogage du script ; F9 pose un point d'arrêt.", col(cGris, cFond)); return)
  let gs = [dVars, dStack, dFlux, dPts]
  const ts = ["Variables", "Pile d'appels", "Flux", "Points d'arrêt"]
  proc one(i, x, y, w, h: int) =
    if i == 2 and dFlux.w.len > 4: dFlux.w[1] = max(16, w - dFlux.w[0] - dFlux.w[2] - dFlux.w[3] - dFlux.w[4] - 10)     # les volumes restent visibles
    let on = act and sect == i
    scr.text(x, y, w, " " & ts[i] & (if i == 2 and dFlux.rows.len > 0: " (" & $dFlux.rows.len & (if dFlux.rows.len > 1: " instructions)" else: " instruction)") else: ""), col((if on: cFond else: cTexte), (if on: cAcc else: cBarre), bold = true))
    drawGrid(gs[i], x, y + 1, w, h - 1, on)
  if w >= 100 and h >= 8:
    let a = w * 33 div 100
    let b = w * 23 div 100
    one(0, x, y, a, h)
    let hp = max(4, h * 6 div 10)
    one(1, x + a + 1, y, b, hp); one(3, x + a + 1, y + hp, b, h - hp)
    one(2, x + a + b + 2, y, w - a - b - 2, h)
    for j in 0 ..< h: (scr.put(x + a, y + j, "│", col(cBarre, cFond)); scr.put(x + a + b + 1, y + j, "│", col(cBarre, cFond)))
  else: one(sect, x, y, w, h)
var geo: tuple[ex, ey, ew, eh, gx, py, pp: int]       ## éditeur (x, y, l, h), marge, onglets du volet, volet
proc drawEditor(x, y, w, h: int) =
  let d = d()
  let gw = max(3, ($d.L.len).len) + 4
  geo = (x + gw, y, w - gw, h, x, geo.py, geo.pp)
  let vw = w - gw
  if focus == fEdit or exDoc == d:
    d.top = clamp(d.top, max(0, d.cy - h + 1), d.cy)
    if exDoc == d and dPaused and d.cy - d.top > h - 4: d.top = min(d.cy, max(0, d.cy - h div 2))
    d.left = clamp(d.left, max(0, d.cx - vw + 2), d.cx)
  d.hl(min(d.L.len, d.top + h) - 1)
  let (a, b) = d.selRange
  let sel = d.hasSel
  for j in 0 ..< h:
    let k = d.top + j
    let ex = exDoc == d and k in exA.y .. exB.y
    let bg = if ex: cExec elif k == d.cy and focus == fEdit: cLigne else: cFond
    scr.fill(x, y + j, w, 1, col(cTexte, (if k < d.L.len: bg else: cFond)))
    if k >= d.L.len: continue
    scr.fill(x, y + j, gw - 1, 1, col(cGris, cPan))
    var bp = ""
    for p in d.bps: (if p.line == k: bp = (if p.cond == "": "●" else: "◆"))
    if bp == "" and d.module != "" and dPts != nil and dDoc != nil and dDoc.debug:      # point posé depuis un autre onglet
      for r in dPts.rows: (if r[0] == d.module.toLowerAscii and r[1] == $(k + 1): bp = (if r[2] == "" or r[2] == NullCell: "●" else: "◆"))
    if bp != "": scr.put(x, y + j, bp, col(cRouge, cPan, bold = true))
    if exDoc == d and k == exA.y: scr.put(x + 1, y + j, (if dLevel == 0: "▶" else: "▷"), col(cJaune, cPan, bold = true))
    scr.text(x + 2, y + j, gw - 4, $(k + 1), col((if k == d.cy: cTexte else: cGris), cPan), right = true)
    var cx = 0
    let l = d.L[k]
    for i in d.left ..< l.len:
      if cx >= vw: break
      let ins = sel and (k, i) >= a and (k, i) < b
      let hot = ex and (k, i) >= exA and (k, i) < exB
      let t = d.kd[k][i]
      cx += scr.put(x + gw + cx, y + j, $l[i], col(TkCol[t], (if ins: cSel elif ex and not hot: cLigne else: bg), bold = t == tkKw))
    if sel and k >= a.y and k < b.y and l.len >= d.left: scr.put(x + gw + cx, y + j, " ", col(cTexte, cSel))
  if focus == fEdit and modal == mNone:
    var cx = 0
    for i in d.left ..< min(d.cx, d.L[d.cy].len): cx += width(d.L[d.cy][i])
    scr.cx = min(x + w - 1, x + gw + cx); scr.cy = y + d.cy - d.top
    if scr.cy < y or scr.cy >= y + h: scr.cx = -1
proc drawExpl(x, y, w, h: int) =
  scr.fill(x, y, w, h, col(cTexte, cPan))
  let f = flat()
  ey = clamp(ey, 0, f.len - 1); etop = clamp(etop, max(0, ey - h + 1), ey)
  for j in 0 ..< h:
    let k = etop + j
    if k >= f.len: break
    let n = f[k]
    let on = k == ey
    let bg = if on and focus == fExpl: cSel elif on: cBarre else: cPan
    scr.fill(x, y + j, w, 1, col(cTexte, bg))
    let lf = n.kind in ["col", "ix", "fk", "par", "trig", "seq"]
    let p = x + 1 + n.depth * 2
    scr.put(p, y + j, (if lf: "·" elif n.open: "▾" else: "▸"), col(cGris, bg), x + w - p)
    let c = if n.kind[0] == 'd': cGris elif n.kind == "base": cAcc elif n.kind == "serveur": cVert else: cTexte
    let u = scr.put(p + 2, y + j, n.label, col(c, bg, bold = n.kind in ["serveur", "base"]), x + w - p - 2)
    if n.extra != "": scr.put(p + 3 + u, y + j, n.extra, col(cGris, bg), x + w - p - 3 - u)
proc box(w0, h0: int, title: string): tuple[x, y, w, h: int] =
  let (w, h) = (min(w0, scr.w - 4), min(h0, scr.h - 2))
  let (x, y) = ((scr.w - w) div 2, max(1, (scr.h - h) div 3))
  scr.fill(x, y, w, h, col(cTexte, cBarre))
  scr.text(x, y, w, " " & title, col(cFond, cAcc, bold = true))
  (x + 2, y + 2, w - 4, h - 3)
const Aide = """
Exécuter
  F5, Ctrl+E       exécuter le script, ou la sélection
  Échap            annuler l'exécution en cours
  F7               statistiques : arbre des volumes et conseils
Déboguer
  Alt+F5           démarrer pas à pas
  F9               point d'arrêt        Maj+F9    condition du point
  F10, Alt+N       pas principal        F11, Alt+I  entrer
  Maj+F11, Alt+O   sortir du module     F5        continuer
  Maj+F5           arrêter              Alt+P     interrompre
  Alt+E            évaluer une expression ou une requête
  Alt+W            espionner une expression
  Entrée           sur une variable : la modifier ; sur la pile : voir l'appelant
Outils
  F2               surveiller, entretenir, modèles de scripts
  Espace           dans l'explorateur : actions sur l'objet choisi
Écran
  F6               zone suivante        F8        explorateur
  Alt+1 à Alt+5    volet du bas         Alt+Haut, Alt+Bas  sa hauteur
  Alt+Gauche, Alt+Droite                onglet précédent, suivant
Éditer
  Ctrl+Espace      saisie assistée      F12       définition de l'objet
  Ctrl+N O S W     nouveau, ouvrir, enregistrer, fermer
  Ctrl+Z Y         annuler, rétablir    Ctrl+C X V  presse-papiers
  Ctrl+F, F3       chercher, suivant    Ctrl+G    aller à la ligne
  Ctrl+K           commenter            Tab, Maj+Tab  décaler la sélection
Résultats
  Entrée           cellule entière      Ctrl+S    exporter (csv, json, tsv)
  < et >           résultat précédent, suivant
Ctrl+Q             quitter
"""
proc draw() =
  scr.cx = -1
  let d = d()
  # barre de titre
  scr.fill(0, 0, scr.w, 1, col(cTexte, cBarre))
  var x = scr.put(1, 0, "Console SQL", col(cAcc, cBarre, bold = true)) + 3
  x += scr.put(x, 0, user & "@" & host & "," & $port & "  ·  " & d.db & (if d.wk != nil and d.wk.ready: "  ·  session " & $d.wk.spid else: ""), col(cTexte, cBarre), scr.w - x) + 2
  if stats: x += scr.put(x, 0, " STATISTIQUES ", col(cFond, cVert, bold = true)) + 1
  if d.running and not (d.debug and dPaused):
    const sp = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    x += scr.put(x, 0, sp[tourne mod 10] & " " & formatFloat((getMonoTime() - d.t0).inMilliseconds.float / 1000, ffDecimal, 1) & " s", col(cJaune, cBarre)) + 1
  if dDoc != nil and dDoc.debug: x += scr.put(x, 0, (if dPaused: " DÉBOGAGE : EN PAUSE " else: " DÉBOGAGE "), col(cFond, cJaune, bold = true))
  let h = scr.h - 2
  let ex = if expl: min(ew, scr.w div 3) else: 0
  if expl: drawExpl(0, 1, ex, h)
  # onglets
  let w = scr.w - ex
  scr.fill(ex, 1, w, 1, col(cGris, cPan))
  var p = ex
  for i, q in docs:
    let t = " " & (if q.running: "▷ " else: "") & q.name & (if q.dirty: " *" else: "") & " "
    if p + rw(t) < scr.w: p += scr.put(p, 1, t, (if i == di: col(cTexte, cFond, bold = true) else: col(cGris, cPan)))
  let hp = clamp(ph, 4, h - 5)
  let eh = h - 1 - hp - 1
  drawEditor(ex, 2, w, eh)
  # volet du bas
  let y = 2 + eh
  geo.py = y; geo.pp = ex
  scr.fill(ex, y, w, 1, col(cGris, cPan))
  p = ex
  for q in Pan:
    let nb = (case q
      of pRes: (if d.res.len > 1: " " & $(d.cur + 1) & "/" & $d.res.len else: "")
      of pMsg: (if d.msgs.len > 0: " " & $d.msgs.len else: "")
      of pAdv: (if d.adv != nil: " " & $d.adv.rows.len else: "")
      else: "")
    p += scr.put(p, y, " " & $q & nb & " ", (if q == pan: col((if focus == fPanel: cFond else: cTexte), (if focus == fPanel: cAcc else: cFond), bold = true) else: col(cGris, cPan)))
  let act = focus == fPanel
  case pan
  of pRes:
    if d.res.len > 0:
      d.cur = clamp(d.cur, 0, d.res.len - 1)
      let g = d.res[d.cur]
      let t = $g.total & " ligne(s)" & (if g.total > g.rows.len: ", " & $g.rows.len & " affichées" else: "") & (if g.cols.len > 0: "  " & g.cols[min(g.x, g.cols.len - 1)].typ else: "") & " "
      scr.put(scr.w - rw(t), y, t, col(cGris, cPan))
      drawGrid(g, ex, y + 1, w, hp, act)
    else:
      scr.fill(ex, y + 1, w, hp, col(cTexte, cFond))
      scr.put(ex + 2, y + 2, (if d.running: "Exécution en cours…" else: "F5 exécute le script. F1 affiche l'aide."), col(cGris, cFond))
  of pMsg: d.drawMsgs(ex, y + 1, w, hp, act)
  of pTree: drawTree(d.tree, ex, y + 1, w, hp, act)
  of pAdv:
    if d.adv == nil: (scr.fill(ex, y + 1, w, hp, col(cTexte, cFond)); scr.put(ex + 2, y + 2, "Activez les statistiques (F7), puis exécutez : les améliorations proposées s'affichent ici.", col(cGris, cFond)))
    else: drawGrid(d.adv, ex, y + 1, w, hp, act)
  of pDbg: drawDbg(ex, y + 1, w, hp, act)
  # barre d'état
  let sy = scr.h - 1
  scr.fill(0, sy, scr.w, 1, col(cTexte, cBarre))
  let fresh = note != "" and (getMonoTime() - noteT).inSeconds < 12
  let hint = (if dDoc != nil and dDoc.debug and dPaused: "F10 pas  F11 entrer  Maj+F11 sortir  F5 continuer  Maj+F5 arrêter  Alt+E évaluer"
    elif focus == fExpl: "Entrée ouvrir  Espace actions  F5 actualiser  F6 éditeur"
    elif focus == fPanel: "Entrée détail  Ctrl+C copier  Ctrl+S exporter  F6 zone suivante"
    else: "F5 exécuter  Alt+F5 déboguer  F9 point d'arrêt  F7 statistiques  F2 outils  F1 aide")
  scr.put(1, sy, (if fresh: note else: hint), col((if fresh and noteErr: cRouge elif fresh: cTexte else: cGris), cBarre), scr.w - 22)
  let pos = "Lig " & $(d.cy + 1) & ", Col " & $(d.cx + 1) & " "
  scr.put(scr.w - rw(pos), sy, pos, col(cGris, cBarre))
  # saisie assistée
  if cItems.len > 0 and focus == fEdit:
    var iw = 20
    for q in cItems: iw = clamp(rw(q.label) + rw(q.kind) + 5, iw, 60)
    let n = min(10, cItems.len)
    var py = scr.cy + 1
    if py + n > sy: py = max(1, scr.cy - n)
    let px = clamp(scr.cx - (d.cx - cStart), 0, scr.w - iw)
    cTop = clamp(cTop, max(0, cPick - n + 1), cPick)
    for j in 0 ..< n:
      let q = cItems[cTop + j]
      let bg = if cTop + j == cPick: cSel else: cBarre
      scr.text(px, py + j, iw, " " & q.label, col(cTexte, bg))
      scr.put(px + iw - rw(q.kind) - 1, py + j, q.kind, col(cGris, bg))
  # fenêtres
  case modal
  of mNone: discard
  of mPrompt:
    let b = box(80, 5, mLabel)
    let rs = toRunes(mText)
    let off = max(0, mPos - b.w + 2)
    scr.text(b.x, b.y, b.w, (if mHide: repeat("•", rs.len) else: $rs[off .. ^1]), col(cTexte, cFond))
    scr.cx = b.x + mPos - off; scr.cy = b.y
  of mMenu:
    var iw = rw(mLabel) + 4
    for q in mItems: iw = max(iw, rw(q.label) + 8)
    let b = box(iw, mItems.len + 3, mLabel)
    mTop = clamp(mTop, max(0, mSel - b.h + 1), mSel)
    for j in 0 ..< min(b.h, mItems.len): scr.text(b.x - 1, b.y + j - 1, b.w + 2, " " & mItems[mTop + j].label, col(cTexte, (if mTop + j == mSel: cSel else: cBarre)))
  of mHelp:
    let l = Aide.strip.splitLines
    let pied = produit("Console", VersionProduit).strip.splitLines
    let b0 = box(87, l.len + pied.len + 4, "Aide")
    # le pied reste visible pendant le défilement, sauf sur un écran trop bas
    let np = (if b0.h > pied.len + 6: pied.len + 1 else: 0)
    if np > 0: (for j, t in pied: scr.put(b0.x, b0.y + b0.h - pied.len + j, t.strip.indent(if j == 0: 0 else: 4), col((if j == 0: cAcc else: cGris), cBarre, bold = j == 0), b0.w))
    let b = (x: b0.x, y: b0.y, w: b0.w, h: b0.h - np)
    mTop = clamp(mTop, 0, max(0, l.len - b.h))
    for j in 0 ..< b.h: (if mTop + j < l.len: (let t = l[mTop + j]; scr.put(b.x, b.y + j - 1, t, col((if t.startsWith("  "): cTexte else: cAcc), cBarre, bold = not t.startsWith("  ")), b.w)))
  of mCell:
    let b = box(scr.w * 4 div 5, scr.h * 3 div 4, mLabel)
    var l: seq[string]
    for t in mText.splitLines:
      var c = ""
      var k = 0
      for r in runes(t): (if k + width(r) > b.w: (l.add c; c = ""; k = 0)); (c.add r; k += width(r))
      l.add c
    mTop = clamp(mTop, 0, max(0, l.len - b.h))
    for j in 0 ..< b.h: (if mTop + j < l.len: scr.put(b.x, b.y + j - 1, l[mTop + j], col(cTexte, cBarre), b.w))
  scr.show

# ---------------------------------------------------------------- actions
proc exportGrid(g: Grid, f: string) =
  proc c(x: string): string = (if x == NullCell: "" else: x)
  let ext = f.splitFile.ext.toLowerAscii
  var o: string
  if ext == ".json":
    proc j(x: string): string =
      result = "\""
      for ch in x: result.add (case ch
        of '"': "\\\""
        of '\\': "\\\\"
        of '\n': "\\n"
        of '\r': "\\r"
        of '\t': "\\t"
        else: (if ch < ' ': "\\u00" & toHex(ch.ord, 2) else: $ch))
      result.add '"'
    o = "["
    for i, r in g.rows:
      o.add (if i > 0: ",\n {" else: "\n {")
      for k, x in r: o.add (if k > 0: ", " else: "") & j(g.cols[k].name) & ": " & (if x == NullCell: "null" elif g.cols[k].num: x else: j(x))
      o.add "}"
    o.add "\n]\n"
  else:
    let sep = if ext == ".tsv": "\t" else: ";"
    proc q(x: string): string = (if sep in x or '"' in x or '\n' in x: "\"" & x.replace("\"", "\"\"") & "\"" else: x)
    o = "\xEF\xBB\xBF" & g.cols.mapIt(q(it.name)).join(sep) & "\n"
    for r in g.rows: o.add r.mapIt(q(c(it))).join(sep) & "\n"
  writeFile(f, o)
  say($g.rows.len & " ligne(s) écrites dans " & f)
proc saveDoc(d: Doc) =
  proc w(f: string) =
    if f == "": return
    try: (writeFile(f, d.text); d.path = f; d.name = extractFilename(f); d.dirty = false; say("Enregistré : " & f)) except IOError, OSError: say("Écriture impossible : " & f, true)
  if d.ro: say("Source affichée par le débogueur, non modifiable.", true)
  elif d.path != "": w(d.path)
  else: ask("Enregistrer sous", (if d.name.endsWith(".sql"): d.name else: d.name.replace(" ", "_") & ".sql"), w)
proc openFile(f: string) =
  try:
    var t = readFile(f)
    if t.startsWith("\xEF\xBB\xBF"): t = t[3 .. ^1]
    let x = newDoc(extractFilename(f), t, f)
    if docs.len == 1 and docs[0].path == "" and docs[0].text == "" and docs[0].wk == nil: docs[0] = x
    else: (docs.add x; di = docs.len - 1)
    focus = fEdit
  except IOError, OSError: say("Lecture impossible : " & f, true)
proc shut(d: Doc) =
  if d.wk != nil and not d.wk.dead: (if d.running: d.cancel); d.wk.sh.inq.send "\0"
proc closeDoc() =
  let x = d()
  proc go() =
    x.shut
    let i = docs.find(x)
    docs.delete i
    if exDoc == x: exDoc = nil
    if docs.len == 0: docs.add newDoc("Script 1")
    di = clamp(di, 0, docs.len - 1)
  if x.dirty and x.text.strip != "": menu("Fermer « " & x.name & " » sans enregistrer ?", @[("Garder ouvert", "", ""), ("Fermer et perdre les modifications", "", "")], proc(i: int) = (if i == 1: go()))
  else: go()
proc leave() =
  if docs.anyIt(it.dirty and it.text.strip != ""): menu("Des scripts ne sont pas enregistrés. Quitter ?", @[("Rester", "", ""), ("Quitter et perdre les modifications", "", "")], proc(i: int) = (if i == 1: quit0 = true))
  else: quit0 = true
proc search(again: bool) =
  proc go(t: string) =
    if t == "": return
    found = t
    let d = d()
    let k = toRunes(unicode.toLower(t))
    for n in 0 .. d.L.len:
      let y = (d.cy + n) mod d.L.len
      let l = d.L[y].mapIt(it.toLower)
      for x in (if n == 0: d.cx else: 0) .. l.len - k.len:
        if l[x ..< x + k.len] == k: (d.cy = y; d.cx = x + k.len; d.ay = y; d.ax = x; return)
    say("Introuvable : " & t)
  if again and found != "": go(found)
  else: ask("Chercher", found, go)
proc definition() =
  let w = d().wordAt.multiReplace(("[", ""), ("]", ""))
  if w == "": return
  let p = w.split('.')
  try:
    let r = ctlTry("use " & br(d().db) & " select schema_name(schema_id), name, type from sys.objects where object_id = object_id(" & lit(w) & ")")[^1].rows
    if r.len == 0: say("Objet inconnu : " & w, true)
    elif r[0][2].strip == "U": addDoc(p[^1] & ".sql", scriptTable(Node(db: d().db, sch: r[0][0], name: r[0][1])), d().db)
    else: openSource(d().db, r[0][0], r[0][1])
  except CatchableError as e: say(e.msg, true)
proc evalAsk() =
  if dDoc == nil or not dPaused: say("L'évaluation demande une session en pause."); return
  let s = d().selText
  ask("Évaluer (expression, requête ou SET @x = …)", (if '\n' in s: "" else: s), proc(t: string) =
    if t.strip == "": return
    try:
      let r = evalDbg(t)
      if r.len == 0: say("Exécuté.")
      elif r[0].rows.len == 1 and r[0].cols.len == 1: say(t & " = " & (if r[0].rows[0][0] == NullCell: "NULL" else: r[0].rows[0][0]))
      else: (d().res = @[]; (for x in r: d().res.add toGrid(x)); d().cur = 0; pan = pRes)
      let keep = dSeq
      dPaused = false; discard poll(0); dSeq = keep
      if d().res.len > 0 and r.len > 0 and (r[0].rows.len != 1 or r[0].cols.len != 1): pan = pRes
    except CatchableError as e: say(e.msg, true))
proc editKey(k: Key) =
  let d = d()
  proc mv(shift: bool) = (if shift: (if d.ay < 0: (d.ay = d.cy; d.ax = d.cx)) else: d.ay = -1); d.lastOp = ""
  proc rw0(): bool =
    if d.ro: say("Source affichée par le débogueur, non modifiable.")
    not d.ro
  template line(): untyped = d.L[d.cy]
  case k.k
  of kUp: (mv(k.shift); (if d.cy > 0: dec d.cy); d.cx = min(d.cx, line.len))
  of kDown: (mv(k.shift); (if d.cy < d.L.len - 1: inc d.cy); d.cx = min(d.cx, line.len))
  of kLeft:
    mv(k.shift)
    if k.ctrl: (while d.cx > 0 and not ident(line[d.cx-1]): dec d.cx); (while d.cx > 0 and ident(line[d.cx-1]): dec d.cx)
    elif d.cx > 0: dec d.cx
    elif d.cy > 0: (dec d.cy; d.cx = line.len)
  of kRight:
    mv(k.shift)
    if k.ctrl: (while d.cx < line.len and ident(line[d.cx]): inc d.cx); (while d.cx < line.len and not ident(line[d.cx]): inc d.cx)
    elif d.cx < line.len: inc d.cx
    elif d.cy < d.L.len - 1: (inc d.cy; d.cx = 0)
  of kHome:
    mv(k.shift)
    if k.ctrl: (d.cy = 0; d.cx = 0)
    else: (var i = 0; (while i < line.len and line[i].int == 32: inc i); d.cx = (if d.cx == i: 0 else: i))
  of kEnd: (mv(k.shift); (if k.ctrl: d.cy = d.L.len - 1); d.cx = line.len)
  of kPgUp: (mv(k.shift); d.cy = max(0, d.cy - geo.eh + 1); d.cx = min(d.cx, line.len))
  of kPgDn: (mv(k.shift); d.cy = min(d.L.len - 1, d.cy + geo.eh - 1); d.cx = min(d.cx, line.len))
  of kEnter:
    if rw0():
      d.save("")
      var i = 0
      while i < line.len and i < d.cx and line[i].int == 32: inc i
      let w = ($line[0 ..< d.cx]).strip.toLowerAscii
      d.insert("\n" & repeat(' ', i + (if w == "begin" or w.endsWith(" begin") or w.endsWith("begin try") or w.endsWith("begin catch"): 4 else: 0)))
  of kBack:
    if rw0():
      if d.hasSel: (d.save(""); d.delSel)
      elif d.cx > 0:
        d.save("eff")
        var n = 1
        if d.cx mod 4 == 0 and line[0 ..< d.cx].allIt(it.int == 32): n = 4      # retour d'indentation
        d.L[d.cy] = line[0 ..< d.cx - n] & line[d.cx .. ^1]; d.cx -= n; d.touch d.cy
      elif d.cy > 0: (d.save(""); d.ay = d.cy; d.ax = 0; dec d.cy; d.cx = line.len; d.delSel)
  of kDel:
    if rw0():
      d.save("sup")
      if d.hasSel: d.delSel
      elif d.cx < line.len: (d.L[d.cy] = line[0 ..< d.cx] & line[d.cx + 1 .. ^1]; d.touch d.cy)
      elif d.cy < d.L.len - 1: (d.ay = d.cy + 1; d.ax = 0; d.delSel)
  of kTab:
    if rw0():
      if d.hasSel and d.ay != d.cy or k.shift:
        d.save("")
        let (a, b) = (if d.hasSel: d.selRange else: ((d.cy, 0), (d.cy, 1)))
        for y in a.y .. (if b.x == 0 and b.y > a.y: b.y - 1 else: b.y):
          if k.shift: (var n = 0; (while n < 4 and n < d.L[y].len and d.L[y][n].int == 32: inc n); d.L[y] = d.L[y][n .. ^1])
          elif d.L[y].len > 0: d.L[y] = toRunes("    ") & d.L[y]
        d.cx = min(d.cx, line.len)
        if d.ay >= 0: d.ax = min(d.ax, d.L[d.ay].len)
        d.touch a.y
      else: (d.save("tab"); d.insert(repeat(' ', 4 - d.cx mod 4)))
  of kPaste: (if rw0(): (d.save(""); d.insert(k.text)))
  of kChar:
    if k.ctrl:
      case char(k.ch.int and 127)
      of 'a': (d.ay = 0; d.ax = 0; d.cy = d.L.len - 1; d.cx = line.len)
      of 'c': (if d.hasSel: (clip = d.selText; toClipboard(clip); say("Copié.")))
      of 'x': (if d.hasSel and rw0(): (d.save(""); clip = d.selText; toClipboard(clip); d.delSel))
      of 'v': (if clip != "" and rw0(): (d.save(""); d.insert clip))
      of 'z': (if rw0(): d.restore(d.undo, d.redo))
      of 'y': (if rw0(): d.restore(d.redo, d.undo))
      of 'f': search(false)
      of 'g': ask("Aller à la ligne", "", proc(t: string) = (try: (d.cy = clamp(parseInt(t.strip) - 1, 0, d.L.len - 1); d.cx = 0; d.ay = -1) except ValueError: discard))
      of 'k', '_':
        if rw0():
          d.save("")
          let (a, b) = (if d.hasSel: d.selRange else: ((d.cy, 0), (d.cy, 1)))
          let e = (if b.x == 0 and b.y > a.y: b.y - 1 else: b.y)
          let all = toSeq(a.y .. e).allIt(($d.L[it]).strip.startsWith("--") or ($d.L[it]).strip == "")
          for y in a.y .. e:
            let s = $d.L[y]
            if s.strip == "": continue
            if all: (let i = s.find("--"); d.L[y] = toRunes(s[0 ..< i] & s[i + 2 + ord(s[i + 2 .. ^1].startsWith(" ")) .. ^1]))
            else: d.L[y] = toRunes("-- " & s)
          d.cx = min(d.cx, line.len)
          if d.ay >= 0: d.ax = min(d.ax, d.L[d.ay].len)
          d.touch a.y
      of ' ': (if rw0(): complete())
      else: discard
    elif not k.alt and rw0():
      if d.hasSel: d.save("") else: d.save("mot" & $(if ident(k.ch): 1 else: 0))
      d.insert($k.ch)
      if cItems.len > 0: (if ident(k.ch): complete() else: cItems = @[])
      if k.ch.int == 46: (complete(); (if cItems.len == 0: note = ""))
  else: discard
proc gridOf(): Grid =
  let d = d()
  case pan
  of pRes: (if d.res.len > 0: d.res[d.cur] else: nil)
  of pTree: d.tree
  of pAdv: d.adv
  of pDbg: (if dVars == nil: nil else: [dVars, dStack, dFlux, dPts][sect])
  of pMsg: nil
proc panelKey(k: Key) =
  let d = d()
  let pg = max(1, ph - 3)
  if pan == pMsg:
    case k.k
    of kUp: dec d.my
    of kDown: inc d.my
    of kPgUp: d.my -= pg
    of kPgDn: d.my += pg
    of kHome: d.my = 0
    of kEnd: d.my = d.msgs.len - 1
    of kEnter: (if d.my < d.msgs.len and d.msgs[d.my].line >= 0: (d.cy = min(d.msgs[d.my].line, d.L.len - 1); d.cx = 0; d.ay = -1; focus = fEdit))
    of kChar: (if k.ctrl and k.ch.int == ord('c'): (clip = d.msgs.mapIt(it.text).join("\n"); toClipboard(clip); say("Messages copiés.")))
    else: discard
    return
  let g = gridOf()
  if k.k == kTab and pan == pDbg: (sect = (sect + (if k.shift: 3 else: 1)) mod 4; return)
  if g == nil: return
  case k.k
  of kUp: dec g.y
  of kDown: inc g.y
  of kLeft: dec g.x
  of kRight: inc g.x
  of kPgUp: g.y -= pg
  of kPgDn: g.y += pg
  of kHome: (if k.ctrl: g.y = 0 else: g.x = 0)
  of kEnd: (if k.ctrl: g.y = g.rows.len - 1 else: g.x = g.cols.len - 1)
  of kEnter:
    if g.rows.len == 0: return
    if pan == pDbg and sect == 1 and dPaused:
      dLevel = g.y; dPrev.clear
      try: (showFrame(); showVars()) except CatchableError as e: say(e.msg, true)
      return
    if pan == pDbg and sect == 0 and dPaused and g.rows[g.y][0].startsWith("@") and not g.rows[g.y][0].startsWith("@@"):
      let n = g.rows[g.y][0]
      let v = g.rows[g.y][1]
      let txt = g.rows[g.y][2].contains("char") or g.rows[g.y][2].contains("date") or g.rows[g.y][2].contains("time")
      ask("Nouvelle valeur de " & n & " (expression SQL)", (if v == NullCell: "null" elif txt: lit(v) else: v), proc(t: string) =
        try: (discard evalDbg("set " & n & " = " & t); dPaused = false; dPrev[n] = v; discard poll(0); say(n & " modifiée.")) except CatchableError as e: say(e.msg, true))
      return
    if pan == pDbg and sect == 0 and g.rows[g.y][2] == "espion":
      watches.delete g.y; (if dPaused: showVars()); return
    if pan == pDbg and sect == 3: return
    mTop = 0; modal = mCell
    if pan in {pAdv, pTree}:
      mLabel = (if pan == pAdv: "Conseil" else: "Nœud")
      mText = ""
      for i, c in g.cols: (if g.rows[g.y][i] != NullCell and g.rows[g.y][i] != "": mText.add c.name & " : " & g.rows[g.y][i] & "\n")
      if pan == pAdv: (clip = (let q = g.cols.mapIt(it.name).find("Script"); if q >= 0 and g.rows[g.y][q] != NullCell: g.rows[g.y][q] else: clip); (if clip != "": say("Script copié : Ctrl+V dans l'éditeur.")))
    else: (mLabel = g.cols[g.x].name & " (" & g.cols[g.x].typ & ")"; mText = (let v = g.rows[g.y][g.x]; if v == NullCell: "NULL" elif v.startsWith("<"): aere(v) else: v))
  of kChar:
    if k.ctrl and k.ch.int == ord('c'):
      if g.rows.len > 0: (let v = g.rows[g.y][g.x]; clip = (if v == NullCell: "" else: v); toClipboard(clip); say("Cellule copiée."))
    elif k.ctrl and k.ch.int == ord('s'): ask("Exporter dans (csv, tsv ou json)", "resultat.csv", proc(t: string) = (if t.strip != "": (try: g.exportGrid(t.strip) except IOError, OSError: say("Écriture impossible : " & t, true))))
    elif pan == pRes and k.ch.int == ord('>'): d.cur = min(d.res.len - 1, d.cur + 1)
    elif pan == pRes and k.ch.int == ord('<'): d.cur = max(0, d.cur - 1)
  else: discard
proc explKey(k: Key) =
  let f = flat()
  let n = f[clamp(ey, 0, f.len - 1)]
  case k.k
  of kUp: dec ey
  of kDown: inc ey
  of kPgUp: ey -= scr.h - 4
  of kPgDn: ey += scr.h - 4
  of kHome: ey = 0
  of kEnd: ey = f.len - 1
  of kRight: (if not n.open: n.toggle)
  of kLeft:
    if n.open: n.open = false
    else: (for i in countdown(ey, 0): (if f[i].depth < n.depth: (ey = i; break)))
  of kEnter:
    if n.kind in ["proc", "fonc", "trig"]: (try: openSource(n.db, n.sch, n.name) except CatchableError as e: say(e.msg, true))
    else: n.toggle
  of kChar:
    if k.ch.int == 32: nodeMenu(n)
    else:           # première lettre
      for i in 1 .. f.len:
        let j = (ey + i) mod f.len
        if f[j].label.split('.')[^1].toLowerAscii.startsWith(($k.ch).toLowerAscii): (ey = j; break)
  else: discard
proc modalKey(k: Key) =
  case modal
  of mPrompt:
    var rs = toRunes(mText)
    case k.k
    of kEsc: modal = mNone
    of kEnter: (modal = mNone; mDone(mText))
    of kLeft: mPos = max(0, mPos - 1)
    of kRight: mPos = min(rs.len, mPos + 1)
    of kHome: mPos = 0
    of kEnd: mPos = rs.len
    of kBack: (if mPos > 0: (rs.delete mPos - 1; dec mPos; mText = $rs))
    of kDel: (if mPos < rs.len: (rs.delete mPos; mText = $rs))
    of kPaste: (let t = toRunes(k.text.split('\n')[0]); rs.insert(t, mPos); mPos += t.len; mText = $rs)
    of kChar:
      if k.ctrl and k.ch.int == ord('v'): (let t = toRunes(clip.split('\n')[0]); rs.insert(t, mPos); mPos += t.len; mText = $rs)
      elif not k.ctrl and not k.alt: (rs.insert(k.ch, mPos); inc mPos; mText = $rs)
    else: discard
  of mMenu:
    case k.k
    of kEsc: modal = mNone
    of kUp: mSel = (mSel + mItems.len - 1) mod mItems.len
    of kDown: mSel = (mSel + 1) mod mItems.len
    of kEnter: (modal = mNone; mPick(mSel))
    else: discard
  else:
    case k.k
    of kUp: dec mTop
    of kDown: inc mTop
    of kPgUp: mTop -= 15
    of kPgDn: mTop += 15
    of kMouse: (if k.btn == 64: mTop -= 3 elif k.btn == 65: mTop += 3 elif k.btn == 0: modal = mNone)
    of kEsc, kEnter, kF: modal = mNone
    else: discard
proc mouse(k: Key) =
  let ex = if expl: min(ew, scr.w div 3) else: 0
  let d = d()
  let wheel = if k.btn == 64: -3 elif k.btn == 65: 3 else: 0
  if k.btn notin [0, 32, 64, 65]: return
  if k.x < ex and k.y >= 1 and k.y < scr.h - 1:
    if wheel != 0: (ey += wheel; return)
    if k.btn != 0: return
    let i = etop + k.y - 1
    let f = flat()
    if i < f.len: (let same = i == ey and focus == fExpl; ey = i; focus = fExpl; (if same or k.x <= 2 + f[i].depth * 2: f[i].toggle))
  elif k.y == 1 and k.btn == 0:
    var p = ex
    for i, q in docs:
      let w = rw(" " & (if q.running: "▷ " else: "") & q.name & (if q.dirty: " *" else: "") & " ")
      if k.x in p ..< p + w: (di = i; focus = fEdit; return)
      p += w
  elif k.y >= geo.ey and k.y < geo.ey + geo.eh:
    if wheel != 0: (d.cy = clamp(d.cy + wheel, 0, d.L.len - 1); d.cx = min(d.cx, d.L[d.cy].len); return)
    let y = min(d.top + k.y - geo.ey, d.L.len - 1)
    if k.x < geo.ex:
      if k.btn == 0: d.toggleBp(y)
      return
    var cx = 0
    var i = d.left
    while i < d.L[y].len and cx + width(d.L[y][i]) <= k.x - geo.ex: (cx += width(d.L[y][i]); inc i)
    if k.btn == 32 or k.shift: (if d.ay < 0: (d.ay = d.cy; d.ax = d.cx)) else: d.ay = -1
    focus = fEdit; d.cy = y; d.cx = i; d.lastOp = ""; cItems = @[]
  elif k.y == geo.py and k.btn == 0:
    var p = ex
    for q in Pan:
      let w = rw(" " & $q & " ") + 2
      if k.x in p ..< p + w: (pan = q; focus = fPanel; return)
      p += w
  elif k.y > geo.py and k.y < scr.h - 1:
    if pan == pMsg: (if wheel != 0: d.my += wheel elif k.btn == 0: (d.my = d.mtop + k.y - geo.py - 1; focus = fPanel)); return
    if pan == pDbg and k.btn == 0:
      let w = scr.w - ex
      let (a, b) = (ex + w * 33 div 100, ex + w * 56 div 100)
      if w >= 100: sect = (if k.x < a: 0 elif k.x > b: 2 elif k.y - geo.py - 1 >= max(4, clamp(ph, 4, scr.h - 7) * 6 div 10): 3 else: 1)
    let g = gridOf()
    if g == nil: return
    if wheel != 0: (g.y += wheel; return)
    focus = fPanel
    if k.btn == 0 and pan in {pRes, pAdv} and k.y > geo.py + 1:
      g.y = min(g.rows.len - 1, g.top + k.y - geo.py - 2)
      var cx = ex
      for i in g.left ..< g.cols.len: (if k.x in cx ..< cx + g.w[i] + 2 or i == g.cols.len - 1: (g.x = i; break)); cx += g.w[i] + 2
    elif k.btn == 0 and pan == pTree: g.y = g.top + k.y - geo.py - 2
    elif k.btn == 0 and pan == pDbg: g.y = max(0, g.top + k.y - geo.py - 3 - (if sect == 3 and scr.w - ex >= 100: max(4, clamp(ph, 4, scr.h - 7) * 6 div 10) else: 0))
proc key(k: Key) =
  if modal != mNone: (modalKey(k); return)
  if k.k == kMouse: (mouse(k); return)
  if cItems.len > 0:
    case k.k
    of kUp: (cPick = (cPick + cItems.len - 1) mod cItems.len; return)
    of kDown: (cPick = (cPick + 1) mod cItems.len; return)
    of kPgDn: (cPick = min(cItems.len - 1, cPick + 9); return)
    of kPgUp: (cPick = max(0, cPick - 9); return)
    of kEnter, kTab:
      let l = d().L[d().cy]
      let deja = cStart <= d().cx and cmpIgnoreCase($l[cStart ..< d().cx], cItems[cPick].ins) == 0      # mot déjà complet
      if not deja: (accept(); return)
      cItems = @[]
    of kEsc: (cItems = @[]; return)
    of kBack: (editKey(k); (if d().cx < cStart or d().cx == 0: cItems = @[] else: complete()); return)
    of kChar: discard
    else: cItems = @[]
  let dbg = dDoc != nil and dDoc.debug
  if k.k == kF:
    case k.f
    of 1: (modal = mHelp; mTop = 0)
    of 2: outils()
    of 3: search(true)
    of 5:
      if k.shift: (if dbg: dbgCmd("arreter") else: d().cancel)
      elif k.alt or k.ctrl: d().run(debug = true)
      elif dbg: dbgCmd("continuer")
      elif focus == fExpl: (let f = flat(); let n = f[ey]; (try: (n.load; n.open = true; metaDb = "") except CatchableError as e: say(e.msg, true)))
      else: (metaDb = ""; d().run)
    of 6: focus = (if k.shift: (if focus == fEdit: fPanel elif focus == fPanel and expl: fExpl else: fEdit) else: (if focus == fEdit: fPanel elif focus == fPanel and expl: fExpl else: fEdit))
    of 7: (stats = not stats; say(if stats: "Statistiques activées : arbre et conseils à la prochaine exécution." else: "Statistiques désactivées."))
    of 8: (expl = not expl; focus = (if expl: fExpl else: fEdit))
    of 9:
      let x = d()
      if k.shift: (var c = ""; (for b in x.bps: (if b.line == x.cy: c = b.cond)); let y = x.cy; ask("Condition du point d'arrêt (ligne " & $(y + 1) & "), par exemple @i = 10", c, proc(t: string) = x.toggleBp(y, t.strip)))
      else: x.toggleBp(x.cy)
    of 10: dbgCmd("pas")
    of 11: dbgCmd(if k.shift: "sortir" else: "entrer")
    of 12: definition()
    else: discard
    return
  if k.alt:
    case k.k
    of kLeft: (di = (di + docs.len - 1) mod docs.len; return)
    of kRight: (di = (di + 1) mod docs.len; return)
    of kUp: (ph = min(scr.h - 7, ph + 1); return)
    of kDown: (ph = max(4, ph - 1); return)
    of kChar:
      case char(k.ch.int and 127)
      of '1' .. '5': (pan = Pan(k.ch.int - ord('1')); focus = fPanel)
      of 'n': dbgCmd("pas")
      of 'i': dbgCmd("entrer")
      of 'o': dbgCmd("sortir")
      of 'p': dbgCmd("pause")
      of 'e': evalAsk()
      of 'w':
        let s = d().selText
        ask("Expression à surveiller", (if '\n' in s: "" else: s), proc(t: string) = (if t.strip != "": (watches.add t.strip; (if dPaused: showVars()))))
      else: discard
      return
    else: discard
  if k.ctrl:
    case k.k
    of kPgUp: (di = (di + docs.len - 1) mod docs.len; return)
    of kPgDn: (di = (di + 1) mod docs.len; return)
    of kChar:
      case char(k.ch.int and 127)
      of 'q': (leave(); return)
      of 'n': (addDoc("Script " & $(docs.len + 1), "", ""); return)
      of 'o': (ask("Ouvrir", "", proc(t: string) = (if t.strip != "": openFile(t.strip))); return)
      of 'w': (closeDoc(); return)
      of 'e': (metaDb = ""; d().run; return)
      of 's': (if focus == fEdit: (saveDoc(d()); return))
      else: discard
    else: discard
  if k.k == kEsc:
    if d().running and not (d().debug and dPaused): d().cancel
    elif focus != fEdit: focus = fEdit
    else: d().ay = -1
    return
  case focus
  of fEdit: editKey(k)
  of fExpl: explKey(k)
  of fPanel: panelKey(k)

# ---------------------------------------------------------------- mode ligne de commande
proc batchMode(sql: string): int =
  ## exécute puis affiche en texte : « -Q » ou « -i »
  let c = connect(host, port, user, pwd, db0)
  var bad = 0
  for b0 in newDoc("", sql).batches:
    let b = b0
    var g: Grid
    proc out0() =
      if g == nil: return
      var h, s = ""
      for i, k in g.cols: (h.add alignLeft(k.name, g.w[i]) & "  "; s.add repeat('-', g.w[i]) & "  ")
      echo h.strip(leading = false); echo s.strip
      for r in g.rows:
        var o = ""
        for i, x in r: (let v = (if x == NullCell: "NULL" else: x); let p = repeat(' ', max(0, g.w[i] - rw(v))); o.add (if g.cols[i].num: p & v else: v & p) & "  ")
        echo o.strip(leading = false)
      echo "(", g.rows.len, " ligne(s))\n"
      g = nil
    c.exec(b.sql, proc(e: sink Ev) =
      case e.k
      of evMeta: (out0(); g = grid(e.cols))
      of evRows: (for r in e.rows: g.addRow r)
      of evErr: (out0(); inc bad; stderr.writeLine "Msg " & $e.num & ", niveau " & $e.sev & ", ligne " & $(b.line + e.line) & (if e.prc != "": " (" & e.prc & ")" else: "") & "\n" & e.msg)
      of evInfo: (if e.num notin [5701, 5703]: (out0(); echo e.msg))
      else: discard)
    out0()
  c.close
  (if bad > 0: 1 else: 0)

proc main() =
  var files: seq[string]
  var q, inp = ""
  var i = 1
  proc arg(): string = (inc i; (if i > paramCount(): quit("Valeur manquante après " & paramStr(i - 1), 2)); paramStr(i))
  pwd = getEnv("SQLNIM_MDP")
  var src = ""
  while i <= paramCount():
    let a = paramStr(i)
    case a
    of "-S":
      let p = arg().replace(':', ',').split(',')
      host = (if p[0] in ["", ".", "(local)", "localhost"]: "127.0.0.1" else: p[0])
      if p.len > 1: (try: port = parseInt(p[1]) except ValueError: quit("Port invalide : " & p[1], 2))
    of "-U": user = arg()
    of "-P": pwd = arg()
    of "-d": db0 = arg()
    of "-Q": q = arg()
    of "-i": inp = arg()
    of "-N", "-Nm": tlsMode = "exige"
    of "-Ns": tlsMode = "strict"
    of "-Nn": tlsMode = "non"
    of "-C": tlsConfiance = true
    of "--certificat": (tlsCertificat = arg(); if not fileExists(tlsCertificat): quit("Certificat introuvable : " & tlsCertificat, 2))
    of "--openssl": dossierSsl = arg()
    of "--sources": src = arg()
    of "--licence", "--license": (echo Licence; quit 0)
    of "-h", "--help", "--aide":
      echo "console [-S serveur,port] [-U utilisateur] [-P mot_de_passe] [-d base] [fichiers.sql…]\n        [-Q \"requête\" | -i fichier.sql]   exécute et affiche en texte\nLe mot de passe peut venir de la variable SQLNIM_MDP ; sinon il est demandé.\n        [-N]   connexion chiffrée exigée, certificat vérifié (-Ns : mode strict TDS 8, -Nn : jamais de chiffrement)\n        [-C]   avec -N : accepte le certificat sans le vérifier\n        [--certificat fichier.pem]   n'accepte que ce certificat\n        [--openssl DOSSIER]   où trouver OpenSSL\n        [--sources DOSSIER]   copie les sources du serveur joint\n        [--licence]   licence AGPL-3.0 et avis de non-affiliation à Microsoft"
      return
    else: (if a.startsWith("-"): quit("Option inconnue : " & a & " (--aide)", 2)); files.add a
    inc i
  if tlsCertificat != "" and tlsMode == "auto": tlsMode = "exige"
  if pwd == "": pwd = readPasswordFromStdin("Mot de passe de " & user & " : ")
  if src != "":
    try:
      let c = connect(host, port, user, pwd, db0)
      var fs: seq[(string, string)]
      for r in c.query("exec sp_sources")[0].rows: fs.add (r[0], r[2])
      c.close
      echo ecrireSources(src, fs), " fichiers écrits dans ", absolutePath(src)
      quit 0
    except CatchableError as e: quit("Erreur : " & e.msg, 1)
  if q != "" or inp != "":
    try: quit batchMode(if q != "": q else: (var t = readFile(inp); if t.startsWith("\xEF\xBB\xBF"): t[3 .. ^1] else: t))
    except CatchableError as e: quit("Erreur : " & e.msg, 1)
  try: ctl = connect(host, port, user, pwd, db0)
  except CatchableError as e: quit("Connexion à " & host & "," & $port & " impossible : " & e.msg, 1)
  if db0 == "": db0 = ctl.db
  isNim = (try: ctl.query("select serverproperty('moteur')")[0].rows[0][0] != NullCell except CatchableError: false)
  root = Node(kind: "serveur", label: host & "," & $port)
  root.toggle
  for n in root.kids: (if n.db.toLowerAscii == db0.toLowerAscii and db0 notin ["master"]: n.toggle)
  docs.add newDoc("Script 1")
  for f in files: openFile(f)
  scr.start
  try:
    var dirty = true
    while not quit0:
      # une erreur interne s'affiche en bas de l'écran : les scripts ouverts ne sont pas perdus
      try:
        if scr.resize: dirty = true
        let ds = docs                  # la fin d'un débogage ferme des onglets
        for x in ds: (if x.pump: dirty = true)
        if poll(0): dirty = true
        let busy = docs.anyIt(it.running and not (it.debug and dPaused))
        if busy or (note != "" and (getMonoTime() - noteT).inMilliseconds in 12000 .. 12400): (inc tourne; dirty = true)
        if dirty: (dirty = false; draw())
        var k = readKey(if busy: 40 else: 250)
        while k.k != kNone:            # touches déjà reçues : traitées avant de redessiner
          dirty = true
          key(k)
          k = readKey(0)
      except CatchableError, Defect:
        say(getCurrentExceptionMsg(), true); dirty = true
  finally:
    scr.stop
    for x in docs: x.shut
main()
