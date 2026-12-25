# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Stockage en colonnes, index, catalogue, journal (WAL), transactions et verrous de table.
import std/[tables, strutils, hashes, algorithm, os, sets, times]
import valeurs, analyse, pages, lignes, coeurs
export pages, coeurs
when defined(posix): import std/posix
when defined(windows): import std/winlean

type
  ColInfo* = ref object
    name*: string
    typ*: SqlType
    nullable*, identity*, computed*, persisted*, rowGuid*: bool
    seed*, incr*: int64
    def*: Expr
    defName*, gen*: string
    udt*: string
  Index* = ref object
    name*: string
    id*: int
    unique*, pk*, uq*, clustered*, column*, hashIx*, disabled*: bool
    keys*: seq[tuple[c: int, desc: bool]]
    incl*: seq[int]
    filter*: Expr
    compress*: string
    onPart*: seq[string]
    heads*: Table[Hash, int32]
    next*: seq[int32]
    built*: bool
    tree*: Tree                 ## B+tree sur disque ; nil : index en mémoire (tables temporaires)
    sorted*: seq[int32]
    sver*: int
    seeks*, scans*, updates*: int
  Fk* = ref object
    name*: string
    cols*: seq[int]
    refT*: seq[string]
    refCols*: seq[string]
    onDel*, onUpd*: string
    disabled*: bool
  Check* = ref object
    name*: string
    e*: Expr
    disabled*: bool
  LkMode* = enum lkIS = "IS", lkIX = "IX", lkS = "S", lkU = "U", lkX = "X", lkSch = "Sch-M"
  RowLk* = object               ## verrou d'une ligne
    x*: int32                   ## session qui détient U ou X ; 0 : aucune
    xm*: bool                   ## X (sinon U)
    s*: seq[int32]              ## sessions qui détiennent S
  Chg* = object                 ## ligne modifiée par une transaction en cours
    who*, ix*: int32            ## session ; rang de l'image d'avant, -1 si la ligne n'existait pas
    im*: Rows
  Vers* = object                ## avant la validation ts, la ligne valait ceci
    ts*: int64
    ix*: int32
    im*: Rows
  ImgSet* = ref object          ## images d'avant de tout un traitement sous verrou de table, évinçables
    who*, n*: int
    ts*: int64                  ## validation ; 0 = en cours
    ix*: ColData                ## ligne -> rang de l'image + 1 ; -1 : n'existait pas ; 0 : intacte
    im*: Rows
    sp*: TempSpace
  TblLk* = object
    who*: int
    m*: set[LkMode]
  RangeLk* = object
    who*: int
    ix*: Index
    lo*, hi*: string
  Tbl* = ref object
    id*: int
    schema*, name*: string
    cols*: seq[ColInfo]
    data*: seq[ColData]
    alive*: Bits
    live*, ver*: int
    ixs*: seq[Index]
    fks*: seq[Fk]
    checks*: seq[Check]
    lastId*: int64
    idUsed*, isTemp*, isVar*, isView*, memOpt*, schemaOnly*: bool
    compress*: string
    part*: seq[string]          ## schéma de partition, colonne
    period*: seq[string]
    hist*: seq[string]
    ftCols*: seq[string]
    tl*: seq[TblLk]
    rl*: Table[int32, RowLk]
    chg*: Table[int32, Chg]
    vers*: Table[int32, seq[Vers]]
    rg*: seq[RangeLk]
    mass*: ImgSet               ## modification en cours sous verrou de table, base à versions
    anc*: seq[ImgSet]           ## les mêmes, validées, tant qu'un instantané peut les lire
    vDel*: bool                 ## depuis la première image gardée : lignes supprimées ; colonnes modifiées
    vCols*: seq[int]
    nlk*: Table[int, int]       ## verrous de lignes par session
    nOld*, noImg*: int          ## images d'avant gardées ; session qui modifie sous verrou de table, sans images
    db*: Db
    maker*: int                 ## session créatrice d'une ##table
    autoIx*: Table[string, Index]
    probes*: Table[string, int]
    bytes*: int64
  ObjK* = enum oTable, oView, oProc, oFunc, oTrig, oSeq, oPF, oPS, oType
  Obj* = ref object
    id*: int
    k*: ObjK
    schema*, name*: string
    tbl*: Tbl                   ## table, ou matérialisation d'une vue indexée
    stamp*: string              ## versions des tables sources de la vue indexée
    st*: Stmt
    text*: string
    parent*: string
    disabled*: bool
    created*, modified*: int64
    cur*, inc*, mn*, mx*, start*: int64
    cycle*, used*: bool
    typ*: SqlType
    bounds*: seq[Value]
    right*: bool
    pf*: string
  Db* = ref object
    name*: string
    id*: int
    schemas*: seq[string]
    objs*: OrderedTable[string, Obj]
    created*: int64
    compat*: int
    rcsi*, snap*: bool            ## READ_COMMITTED_SNAPSHOT, ALLOW_SNAPSHOT_ISOLATION
  UndoK* = enum uIns, uDel, uUpd, uProc
  Undo* = object
    k*: UndoK
    t*: Tbl
    row*: int32
    old*: Row
    cols*: seq[int]
    p*: proc() {.closure.}
  Config* = ref object
    dir*, host*, user*, password*, version*, texteVersion*, collation*, serverName*: string
    port*: int
    memOltpMb*, bufferMb*, maxRowsMemo*, checkpointMb*: int   ## bufferMb : 0 = sans limite
    fsync*, repair*: bool
    txKb*: int                ## journal d'une transaction gardé en mémoire avant d'aller sur disque
    escal*: int               ## verrous de lignes par table et par session avant escalade ; 0 = jamais
    workKb*: int              ## mémoire d'un tri ou d'une jointure ; 0 = le quart du cache
    tempMb*: int              ## espace temporaire par session ; 0 = sans limite
    tempDirs*: seq[string]
    sauveDir*: string         ## dossier des sauvegardes, pour un chemin relatif
    seuilPar*: int            ## lignes à partir desquelles un opérateur se répartit sur plusieurs cœurs
  Server* = ref object
    cfg*: Config
    dbs*: OrderedTable[string, Db]
    nextId*, nextSess*: int
    wal*: File
    walSize*: int64             ## octets du journal courant
    plein*: bool                ## le journal n'a pas pu grandir : libérer de la place dès que possible
    ckptDes*: int64             ## après un point de contrôle manqué : taille du journal avant de réessayer
    lastTx*: int64              ## numéro des transactions écrites en plusieurs morceaux
    walGen*: int64
    ckpts*: int
    started*: int64
    memOltp*: int64
    activeTx*: int
    waits*: Table[int, int]     ## session -> session attendue
    versions*: bool             ## au moins une base garde des versions de lignes
    cts*, lockMs*: int64        ## compteur de validations ; attente cumulée
    verTbls*: seq[Tbl]
    nVers*, nextPurge*, lockWaits*, deadlocks*, escalades*: int
    clock*: int64

var
  srv*: Server
  compileHook*: proc(t: Tbl, e: Expr): proc(r: Row): Value

proc lc*(s: string): string {.inline.} = toLowerAscii(s)
proc newId*(): int = atomicInc(srv.nextId)

# ---------------------------------------------------------------- colonnes
proc colKind(t: SqlType): ColK =
  case t.id
  of tBit, tTiny, tSmall, tInt, tBig, tDate, tTime, tSmallDT, tDateTime, tDateTime2: kInt
  of tReal, tFloat: kFlt
  of tDec, tMoney, tSmallMoney, tVariant, tDTO, tNull, tTable, tCursor: kVal
  else: kDict
proc newCol*(t: SqlType, main = false, pin = false): ColData =
  ColData(k: colKind(t), bin: t.id in Bins or t.id == tGuid, dt: t.id in Dates, bit: t.id == tBit, main: main, pin: pin)
proc durable*(t: Tbl): bool = not (t.isTemp or t.isVar or t.isView or t.schemaOnly)   ## conservée dans le fichier de données
proc glob*(t: Tbl): bool = t.isTemp and t.name.startsWith("##")        ## table temporaire globale, visible de toutes les sessions
proc common*(t: Tbl): bool = t.isView or t.schemaOnly or t.glob
proc colFor*(t: Tbl, typ: SqlType): ColData =
  result = newCol(typ, t.durable, t.memOpt)
  result.shared = t.common

proc rowBytes*(t: Tbl): int =
  ## taille moyenne d'une ligne SQL Server (pour estimer les pages de 8 Ko)
  result = 9
  for c in t.cols:
    let m = c.typ.maxLen
    result += (if c.typ.id in Strs + Bins and c.typ.id notin {tChar, tNChar, tBinary, tTimestamp}: (if m < 0: 100 else: min(m div 2, 60)) + 2 else: m)
proc pages*(t: Tbl, rows: int): int = (if rows == 0: 0 else: max(1, rows * t.rowBytes div 8060 + 1))
proc fullName*(t: Tbl): string = (if t.isTemp or t.isVar or t.schema == "": t.name else: t.schema & "." & t.name)
proc colIdx*(t: Tbl, n: string): int =
  for i, c in t.cols: (if ciEq(c.name, n): return i)
  -1
proc identName*(t: Tbl): string = (for c in t.cols: (if c.identity: return c.name))
proc getRow*(t: Tbl, i: int): Row =
  result = newSeq[Value](t.cols.len)
  for c in 0 ..< t.cols.len: result[c] = t.data[c].get(i)

# ---------------------------------------------------------------- index
# Tables permanentes et temporaires : B+tree paginé. Variables de type table, index temporaires et index HASH
# des tables en mémoire : table de hachage et tableau trié.
proc onTree*(t: Tbl, ix: Index): bool =
  if ix.id < 0 or not (t.durable or t.isTemp) or ix.column or (t.memOpt and ix.hashIx): return false
  for k in ix.keys: (if t.cols[k.c].typ.id in {tVariant, tXml}: return false)
  true
proc treeKey*(t: Tbl, ix: Index, v: openArray[Value], side = 0, ok: var bool): string =
  ## préfixe de clé pour les v.len premières colonnes
  for j, x in v:
    let k = ix.keys[j]
    if not encKey(result, t.cols[k.c].typ, colKind(t.cols[k.c].typ), x, k.desc, (if j == v.high: side else: 0)): ok = false
proc rowKey(t: Tbl, ix: Index, row: int): string =
  var v = newSeq[Value](ix.keys.len)
  for j, k in ix.keys: v[j] = t.data[k.c].get(row)
  var ok = true
  result = t.treeKey(ix, v, 0, ok)
  if result.len > 2700: raise err(1946, "Operation failed. The index entry of length " & $result.len & " bytes for the index '" & ix.name & "' exceeds the maximum length of 1700 bytes for nonclustered indexes.")
  result.addRid row
proc ixHash(t: Tbl, ix: Index, row: int): Hash =
  for k in ix.keys: result = result !& hashV(t.data[k.c].get(row))
  result = !$result
proc ixMettre(t: Tbl, ix: Index, row: int) =
  if ix.tree != nil: ix.tree.insert(t.rowKey(ix, row)); return
  let h = t.ixHash(ix, row)
  while ix.next.len <= row: ix.next.add -1
  ix.next[row] = ix.heads.getOrDefault(h, -1)
  ix.heads[h] = row.int32
proc ixAdd(t: Tbl, ix: Index, row: int) {.inline.} = (if ix.built: t.ixMettre(ix, row))
proc ixDel(t: Tbl, ix: Index, row: int) =
  if not ix.built: return
  if ix.tree != nil: ix.tree.delete(t.rowKey(ix, row)); return
  let h = t.ixHash(ix, row)
  var r = ix.heads.getOrDefault(h, -1)
  if r == row.int32:
    if ix.next[row] < 0: ix.heads.del h else: ix.heads[h] = ix.next[row]
  else:
    while r >= 0:
      if ix.next[r] == row.int32: ix.next[r] = ix.next[row]; break
      r = ix.next[r]
proc batir(t: Tbl, ix: Index) =
  ix.heads = initTable[Hash, int32](); ix.next = @[]; ix.tree = nil
  if t.onTree(ix):
    var ks = newSeqOfCap[string](t.live)
    for r in 0 ..< t.alive.len: (if t.alive[r]: ks.add t.rowKey(ix, r))
    ix.tree = bulk(t.durable, ks, t.common)
    return
  ix.heads = initTable[Hash, int32](max(16, t.live))
  ix.next = newSeqOfCap[int32](t.alive.len)
  for r in 0 ..< t.alive.len:
    if t.alive[r]: t.ixMettre(ix, r)
proc build*(t: Tbl, ix: Index) =
  ## construit l'index à sa première utilisation ; un seul fil s'en charge
  if atomicLoadN(addr ix.built, ATOMIC_ACQUIRE) or ix.column: return
  prendreIndex()
  try:
    if not ix.built:
      t.batir(ix)
      atomicStoreN(addr ix.built, true, ATOMIC_RELEASE)
  finally: rendreIndex()
proc inTree*(t: Tbl, ix: Index, row: int): bool = (let k = t.rowKey(ix, row); (for r in ix.tree.scan(k, k): return true))
proc bornes*(t: Tbl, ix: Index, pre: openArray[Value], lo, hi: Value): tuple[ok: bool, a, b: string] =
  ## B+tree : égalité sur les premières colonnes, puis intervalle facultatif sur la suivante (bornes nulles = absentes).
  ## Les bornes sont incluses ; l'appelant revérifie ses prédicats.
  t.build(ix)
  result.ok = true
  let p = t.treeKey(ix, pre, 0, result.ok)
  if result.ok:
    var (a, b) = (p, p)
    if not lo.isNull or not hi.isNull:
      let k = ix.keys[pre.len]
      let ck = colKind(t.cols[k.c].typ)
      let tp = t.cols[k.c].typ
      if k.desc:
        if not hi.isNull: discard encKey(a, tp, ck, hi, true, 1)
        if not lo.isNull: discard encKey(b, tp, ck, lo, true, -1) else: b.add '\xFE'    # NULL (0xFF) exclu
      else:
        if not lo.isNull: discard encKey(a, tp, ck, lo, false, -1) else: a.add '\1'     # NULL (0x00) exclu
        if not hi.isNull: discard encKey(b, tp, ck, hi, false, 1)
    result.a = a; result.b = b
proc bornesPrefixe*(t: Tbl, ix: Index, pre: openArray[Value], x: string): tuple[ok: bool, a, b: string] =
  ## égalité sur les premières colonnes, puis textes commençant par x sur la suivante
  t.build(ix)
  result.ok = true
  result.a = t.treeKey(ix, pre, 0, result.ok)
  result.a.prefKey(x, ix.keys[pre.len].desc)
  result.b = result.a
iterator seek*(t: Tbl, ix: Index, k: openArray[Value]): int =
  ## égalité sur toutes les colonnes de l'index (ou, pour un B+tree, sur les premières)
  t.build(ix)
  if ix.tree != nil:
    var ok = true
    let p = t.treeKey(ix, k, 0, ok)
    if ok: (for r in ix.tree.scan(p, p): yield r.int)
  else:
    var r = ix.heads.getOrDefault(hashRow(k), -1)
    while r >= 0:
      if t.alive[r]:
        var ok = true
        for j, c in ix.keys: (if not eqV(t.data[c.c].get(r), k[j]): (ok = false; break))
        if ok: yield r.int
      r = ix.next[r]
proc density*(t: Tbl, ix: Index, m: int): float =
  ## nombre moyen de lignes par valeur des m premières colonnes, estimé sur quelques clés
  t.build(ix)
  if ix.tree == nil or t.live == 0: return t.live.float
  var tot, k = 0
  for i in 0 ..< 8:
    let r = (i * 2 + 1) * t.alive.len div 16
    if not t.alive[r]: continue
    var v: seq[Value]
    for j in 0 ..< m: v.add t.data[ix.keys[j].c].get(r)
    var ok = true
    let p = t.treeKey(ix, v, 0, ok)
    var c = 0
    for x in ix.tree.scan(p, p): (inc c; (if c > 20000: break))
    tot += c; inc k
  if k == 0: 1.0 else: tot / k
proc sortedRows*(t: Tbl, ix: Index): lent seq[int32] =
  if atomicLoadN(addr ix.sver, ATOMIC_ACQUIRE) != t.ver or ix.sorted.len == 0:
   prendreIndex()
   try:
    if ix.sver == t.ver and ix.sorted.len > 0: return ix.sorted
    ix.sorted = newSeqOfCap[int32](t.live)
    for r in 0 ..< t.alive.len: (if t.alive[r]: ix.sorted.add r.int32)
    var ks: seq[tuple[d: ColData, desc: bool]]
    for k in ix.keys: ks.add (t.data[k.c], k.desc)
    ix.sorted.sort(proc(a, b: int32): int =
      for k in ks:
        result = compare(k.d.get(a), k.d.get(b))
        if result != 0: return (if k.desc: -result else: result))
    atomicStoreN(addr ix.sver, t.ver, ATOMIC_RELEASE)
   finally: rendreIndex()
  ix.sorted

# ---------------------------------------------------------------- journal
proc wB(s: var string, b: bool) = s.add (if b: '\1' else: '\0')
proc rB(r: var Rd): bool = (result = r.s[r.i] == '\1'; inc r.i)
proc rFlags*(r: var Rd, d: Db) =
  let b = r.s[r.i].ord; inc r.i
  d.rcsi = (b and 1) != 0; d.snap = (b and 2) != 0
  if b != 0: srv.versions = true
proc wT(s: var string, t: SqlType) = s.wI ord(t.id); s.wI t.len; s.wI t.prec; s.wI t.scale
proc rT(r: var Rd): SqlType = (result.id = Tid(r.rI); result.len = r.rI.int; result.prec = r.rI.int; result.scale = r.rI.int)
proc wL*(s: var string, l: seq[string]) = s.wI l.len; (for x in l: s.wS x)
proc rL*(r: var Rd): seq[string] = (for _ in 1 .. r.rI: result.add r.rS)
proc wE(s: var string, e: Expr) = s.wS (if e == nil: "" else: e.text)
proc rE(r: var Rd): Expr = (let x = r.rS; if x != "": result = parseExprStr(x))

proc wTbl(s: var string, t: Tbl) =
  s.wI t.id; s.wS t.schema; s.wS t.name; s.wI t.lastId; s.wB t.idUsed; s.wB t.memOpt; s.wB t.schemaOnly
  s.wS t.compress; s.wL t.part; s.wL t.period; s.wL t.hist; s.wL t.ftCols
  s.wI t.cols.len
  for c in t.cols:
    s.wS c.name; s.wT c.typ; s.wB c.nullable; s.wB c.identity; s.wB c.computed; s.wB c.persisted; s.wB c.rowGuid
    s.wI c.seed; s.wI c.incr; s.wE c.def; s.wS c.defName; s.wS c.gen; s.wS c.udt
  s.wI t.ixs.len
  for x in t.ixs:
    s.wS x.name; s.wI x.id
    for b in [x.unique, x.pk, x.uq, x.clustered, x.column, x.hashIx, x.disabled]: s.wB b
    s.wI x.keys.len; (for k in x.keys: (s.wI k.c; s.wB k.desc))
    s.wI x.incl.len; (for k in x.incl: s.wI k)
    s.wE x.filter; s.wS x.compress; s.wL x.onPart
  s.wI t.fks.len
  for f in t.fks: s.wS f.name; s.wI f.cols.len; (for c in f.cols: s.wI c); s.wL f.refT; s.wL f.refCols; s.wS f.onDel; s.wS f.onUpd; s.wB f.disabled
  s.wI t.checks.len
  for c in t.checks: s.wS c.name; s.wE c.e; s.wB c.disabled
proc rTbl(r: var Rd): Tbl =
  let t = Tbl()
  t.id = r.rI.int; t.schema = r.rS; t.name = r.rS; t.lastId = r.rI; t.idUsed = r.rB; t.memOpt = r.rB; t.schemaOnly = r.rB
  t.compress = r.rS; t.part = r.rL; t.period = r.rL; t.hist = r.rL; t.ftCols = r.rL
  for _ in 1 .. r.rI:
    let c = ColInfo()
    c.name = r.rS; c.typ = r.rT; c.nullable = r.rB; c.identity = r.rB; c.computed = r.rB; c.persisted = r.rB; c.rowGuid = r.rB
    c.seed = r.rI; c.incr = r.rI; c.def = r.rE; c.defName = r.rS; c.gen = r.rS; c.udt = r.rS
    t.cols.add c
  for _ in 1 .. r.rI:
    let x = Index()
    x.name = r.rS; x.id = r.rI.int
    x.unique = r.rB; x.pk = r.rB; x.uq = r.rB; x.clustered = r.rB; x.column = r.rB; x.hashIx = r.rB; x.disabled = r.rB
    for _ in 1 .. r.rI: (let c = r.rI.int; x.keys.add (c, r.rB))
    for _ in 1 .. r.rI: x.incl.add r.rI.int
    x.filter = r.rE; x.compress = r.rS; x.onPart = r.rL
    t.ixs.add x
  for _ in 1 .. r.rI:
    let f = Fk(name: r.rS)
    for _ in 1 .. r.rI: f.cols.add r.rI.int
    f.refT = r.rL; f.refCols = r.rL; f.onDel = r.rS; f.onUpd = r.rS; f.disabled = r.rB
    t.fks.add f
  for _ in 1 .. r.rI: t.checks.add Check(name: r.rS, e: r.rE, disabled: r.rB)
  t
proc wObj*(s: var string, db: Db, o: Obj) =
  s.add 'O'; s.wS db.name; s.wI o.id; s.wI ord(o.k); s.wS o.schema; s.wS o.name; s.wS o.text; s.wS o.parent; s.wB o.disabled
  s.wI o.created; s.wI o.modified; s.wI o.cur; s.wI o.inc; s.wI o.mn; s.wI o.mx; s.wI o.start; s.wB o.cycle; s.wB o.used; s.wT o.typ
  s.wI o.bounds.len; (for b in o.bounds: s.wV b); s.wB o.right; s.wS o.pf
  s.wB(o.tbl != nil and o.k in {oTable, oView, oType})
  if o.tbl != nil and o.k in {oTable, oView, oType}: s.wTbl o.tbl
proc rObj*(r: var Rd): tuple[db: string, o: Obj] =
  result.db = r.rS
  let o = Obj(id: r.rI.int, k: ObjK(r.rI))
  o.schema = r.rS; o.name = r.rS; o.text = r.rS; o.parent = r.rS; o.disabled = r.rB
  o.created = r.rI; o.modified = r.rI; o.cur = r.rI; o.inc = r.rI; o.mn = r.rI; o.mx = r.rI; o.start = r.rI; o.cycle = r.rB; o.used = r.rB; o.typ = r.rT
  for _ in 1 .. r.rI: o.bounds.add r.rV
  o.right = r.rB; o.pf = r.rS
  if r.rB: (o.tbl = r.rTbl; o.tbl.isView = o.k != oTable)
  if o.text != "" and o.k in {oView, oProc, oFunc, oTrig}:
    let st = parseBatch(o.text)
    o.st = st[0]
  result.o = o

proc dropIx*(x: Index) =
  ## l'index sera reconstruit à la prochaine utilisation
  x.built = false; x.tree = nil; x.heads = initTable[Hash, int32](); x.next = @[]; x.sorted = @[]
proc initData*(t: Tbl) =
  t.data = @[]
  for c in t.cols: t.data.add t.colFor(c.typ)
  t.alive = Bits(); t.live = 0; inc t.ver
  for x in t.ixs: x.dropIx
proc memCheck*(t: Tbl, v: openArray[Value]) =
  if t.memOpt:
    var b = 24'i64
    for x in v: b += 16 + (if x.kind in {vStr, vBin}: x.s[].len else: 0)
    if srv.cfg.memOltpMb > 0 and srv.memOltp + b > srv.cfg.memOltpMb.int64 * 1048576:
      raise err(41805, "There is insufficient memory in the resource pool 'default' to run this operation on memory-optimized tables. See 'http://go.microsoft.com/fwlink/?LinkID=614951' for more information.")
    discard atomicAddFetch(addr srv.memOltp, b, ATOMIC_RELAXED); t.bytes += b
proc rawAdd*(t: Tbl, v: openArray[Value]): int =
  t.memCheck(v)
  for c in 0 ..< t.cols.len: t.data[c].add v[c]
  t.alive.add true
  result = t.alive.len - 1
  inc t.live; inc t.ver
  for x in t.ixs: t.ixAdd(x, result)
  for x in t.autoIx.values: t.ixAdd(x, result)
proc rawUndel*(t: Tbl, r: int) =
  if t.alive[r]: return
  t.alive[r] = true; inc t.live; inc t.ver
  for x in t.ixs: t.ixAdd(x, r)
  for x in t.autoIx.values: t.ixAdd(x, r)
proc rawAddAt*(t: Tbl, r: int, v: openArray[Value]) =
  ## relecture du journal : la ligne reprend son numéro physique d'origine
  while t.alive.len <= r:
    for c in 0 ..< t.cols.len: t.data[c].add Null
    t.alive.add false
  for c in 0 ..< t.cols.len: t.data[c].put(r, v[c])
  t.rawUndel(r)
proc rawDel*(t: Tbl, r: int) =
  if not t.alive[r]: return
  for x in t.ixs: t.ixDel(x, r)
  for x in t.autoIx.values: t.ixDel(x, r)
  t.alive[r] = false; dec t.live; inc t.ver
proc rawPut*(t: Tbl, r: int, cols: openArray[int], v: openArray[Value]) =
  proc touch(x: Index, cols: openArray[int]): bool = (for k in x.keys: (if k.c in cols: return true))
  for x in t.ixs: (if x.touch(cols): t.ixDel(x, r))
  for x in t.autoIx.values: (if x.touch(cols): t.ixDel(x, r))
  for i, c in cols: t.data[c].put(r, v[i])
  for x in t.ixs: (if x.touch(cols): t.ixAdd(x, r))
  for x in t.autoIx.values: (if x.touch(cols): t.ixAdd(x, r))
  inc t.ver

proc findDb*(n: string): Db = srv.dbs.getOrDefault(lc(n))
proc okey*(schema, name: string): string = lc(schema) & "." & lc(name)
proc newDb*(name: string): Db =
  Db(name: name, id: newId(), schemas: @["dbo", "guest", "INFORMATION_SCHEMA", "sys"], created: nowTicks(), compat: 150)

proc walPath*(gen: int64): string = srv.cfg.dir / ("journal-" & $gen & ".wal")
proc oldWal(): string = srv.cfg.dir / "journal.wal"
proc dataPath*(): string = srv.cfg.dir / "donnees.sdb"
proc frame(b: string): string =
  var h = ""
  h.wI b.len
  h.wI hash(b).int64 and 0xffffffff
  h & b
const
  WalMagic = "SQLNIM02"         ## version du format du journal
  DbMagic = "SQLNIMDB"
  DbVersion* = 1
proc vacuum*(t: Tbl) =
  ## retire les lignes mortes ; renumérote les lignes, donc reconstruit les index
  if t.live == t.alive.len: return
  let n = Tbl(cols: t.cols, live: 0, isTemp: t.isTemp, isVar: t.isVar, memOpt: t.memOpt)
  n.initData
  for r in 0 ..< t.alive.len:
    if t.alive[r]:
      for c in 0 ..< t.cols.len: n.data[c].add t.data[c].get(r)
      n.alive.add true
  t.data = n.data
  t.alive = n.alive
  for x in t.ixs: x.dropIx
  t.autoIx.clear; inc t.ver
  t.vers.clear; t.anc = @[]   # aucune transaction n'est ouverte : plus personne ne lit ces versions
proc wLoc(s: var string, l: Loc) = s.wI l.off div 8; s.wI l.len
proc rLoc(r: var Rd): Loc = (result.off = r.rI * 8; result.len = r.rI.int32)
proc saveTbl(s: var string, t: Tbl) =
  ## emplacement des segments, des lignes vivantes et des nœuds d'index
  s.wI t.alive.len; s.wI t.live
  s.wI t.alive.locs.len
  for l in t.alive.locs: s.wLoc l
  s.wI t.data.len
  for c in t.data:
    s.wI c.ch.len
    for g in c.ch: s.wLoc g.loc
  s.wI t.ixs.len
  for x in t.ixs:
    let ok = x.built and x.tree != nil
    s.wB ok
    if ok:
      s.wI x.tree.root; s.wI x.tree.height; s.wI x.tree.count; s.wI x.tree.nodes.len
      for n in x.tree.nodes: s.wI n.loc.off div PageSize
proc loadTbl(r: var Rd, t: Tbl) =
  t.initData
  t.alive.len = r.rI.int; t.live = r.rI.int
  t.alive.w = newSeq[uint64]((t.alive.len + 63) div 64)
  for p in 0 ..< r.rI.int:
    let l = r.rLoc
    t.alive.locs.add l; t.alive.dirty.add false
    if l.off > 0: (pool.main.markLoc l; t.alive.loadPage(p, pool.main.readAt(l)))
  for i in 0 ..< r.rI.int:
    let c = t.data[i]
    let n = r.rI.int
    c.len = t.alive.len
    c.ch = newSeqOfCap[Seg](n)
    for _ in 1 .. n:
      let g = Seg(k: c.k, main0: true, pinned: t.memOpt)
      let l = r.rLoc
      g.setLoc l; pool.main.markLoc l
      c.ch.add g
  for i in 0 ..< r.rI.int:
    if r.rB:
      let x = t.ixs[i]
      x.tree = Tree(main: true, root: r.rI.int32, height: r.rI.int, count: r.rI.int)
      for k in 0 ..< r.rI.int:
        let o = r.rI * PageSize
        if o == 0: (x.tree.nodes.add Node(); x.tree.free.add k.int32)
        else:
          let n = Node(main1: true)
          let l = Loc(off: o, len: PageSize)
          n.setLoc l; pool.main.markLoc l
          x.tree.nodes.add n
      x.built = true
proc catalog(): string =
  for d in srv.dbs.values:
    if d.name == "tempdb": continue
    var s = "B"
    s.wS d.name; s.wI d.id; s.wI d.created; s.wI d.compat; s.wL d.schemas; s.add chr(ord(d.rcsi) + 2 * ord(d.snap))
    result.wS s
    for o in d.objs.values:
      s = ""
      s.wObj(d, o); result.wS s
      if o.k == oTable and not o.tbl.schemaOnly:
        s = "P"
        s.saveTbl(o.tbl); result.wS s
proc eachTbl(f: proc(t: Tbl)) =
  for d in srv.dbs.values:
    if d.name != "tempdb": (for o in d.objs.values: (if o.k == oTable and not o.tbl.schemaOnly: f(o.tbl)))
proc newWal(gen: int64) =
  let f = open(walPath(gen), fmWrite)
  f.write WalMagic
  sync(f, srv.cfg.fsync); f.close
proc header(seqNo: int64, cat: Loc, gen: int64): string =
  var h = DbMagic
  h.wI DbVersion; h.wI PageSize; h.wI seqNo; h.wI cat.off; h.wI cat.len; h.wI gen
  result.wS h; result.wI hash(h).int64 and 0xffffffff
  result.setLen PageSize
proc checkpoint*() =
  ## écrit les seules pages modifiées, puis publie le nouveau catalogue
  if srv.activeTx > 0 or srv.cfg.dir == "": return
  let pf = pool.main
  eachTbl(proc(t: Tbl) =
    if t.alive.len - t.live > max(SegRows, t.live div 2): t.vacuum)
  var ps: seq[string]
  var qs: seq[Paged]
  var bs: seq[tuple[t: Tbl, p: int]]
  var sz = 0
  proc flush() =
    if ps.len == 0: return
    let ls = try: pf.putPieces(ps) except SqlErr as e: ((for q in qs: q.pinned = false); raise e)
    var i = 0
    for q in qs: (q.setLoc ls[i]; q.dirty = false; q.pinned = false; inc i)
    for (t, p) in bs: (t.alive.locs[p] = ls[i]; t.alive.dirty[p] = false; inc i)
    ps = @[]; qs = @[]; bs = @[]; sz = 0
  proc put(q: Paged) =
    if not q.dirty and q.inMain: return
    if not q.loaded: return
    q.pinned = true          # ne doit pas être évincé avant l'écriture du groupe
    ps.add q.encode; qs.add q; sz += ps[^1].len
  eachTbl(proc(t: Tbl) =
    if t.memOpt: (for c in t.data: c.pin = true)
    let n = (t.alive.len + SegRows - 1) div SegRows
    for i in 0 ..< n:                # toutes les colonnes d'un même groupe de lignes côte à côte
      for c in t.data:
        let g = c.ch[i]
        g.main0 = true
        if not g.loaded and not g.inMain: discard c.get(i shl SegBits)      # segment parti dans le fichier temporaire
        put(g)
      if sz > 1_000_000: flush()
    flush()
    for g in 0 ..< t.data.len: t.data[g].main = true
    for x in t.ixs: (if x.built and x.tree != nil: (for q in x.tree.nodes: (if q.loaded: put(q)); (if sz > 1_000_000: flush())))
    flush()
    for p in 0 ..< t.alive.dirty.len: (if t.alive.dirty[p]: (ps.add t.alive.pageOf(p); bs.add (t, p)))
    flush()
    if t.memOpt: (for c in t.data: (for g in c.ch: g.pinned = true)))
  let cat = pf.putPieces([catalog()])[0]
  sync(pf.f, srv.cfg.fsync)
  let gen = srv.walGen + 1
  try:
    newWal(gen)
    pf.writeAt((gen and 1) * PageSize, header(gen, cat, gen))
    sync(pf.f, srv.cfg.fsync)
  except IOError, SqlErr:
    removeFile walPath(gen)              # le point de contrôle précédent et son journal restent en service
    raise err(1105, "Checkpoint failed: " & getCurrentExceptionMsg(), 17)
  if srv.wal != nil: srv.wal.close
  srv.wal = open(walPath(gen), fmAppend)
  srv.walSize = WalMagic.len; srv.ckptDes = 0
  removeFile walPath(gen - 1)
  srv.walGen = gen; inc srv.ckpts
  # pages encore référencées ; toutes les autres redeviennent libres
  for x in pf.used.mitems: x = 0
  pf.mark(0, 2); pf.markLoc cat
  eachTbl(proc(t: Tbl) =
    for l in t.alive.locs: pf.markLoc l
    for c in t.data: (for g in c.ch: pf.markLoc g.loc)
    for x in t.ixs: (if x.tree != nil: (for q in x.tree.nodes: pf.markLoc q.loc)))
  pf.freed
type Bilan* = object
  avant*, apres*, libres*: int   ## pages du fichier ; pages libres avant
  mortes*, index*, morceaux*, tours*: int
proc recompacter*(entre: proc()): Bilan =
  ## range donnees.sdb et le raccourcit, sur place. Moteur pour soi seul, aucune transaction ouverte.
  ## Rien n'est écrit par-dessus une page encore citée : les pages de la fin sont recopiées dans les trous du début, puis
  ## un point de contrôle publie leur nouvelle place. Une coupure à tout moment laisse la base dans son dernier état publié.
  ## `entre` est appelé entre deux tours, base cohérente : il peut laisser passer les autres sessions.
  let pf = pool.main
  if pf == nil: return
  result.avant = pf.n
  checkpoint()
  result.libres = pf.freePages
  var bilan = addr result
  eachTbl(proc(t: Tbl) =
    var refaire: seq[Index]
    if t.live < t.alive.len:
      for x in t.ixs: (if x.built and x.tree != nil: refaire.add x)
      bilan.mortes += t.alive.len - t.live
      t.vacuum
    else:
      for x in t.ixs: (if x.built and x.tree != nil and x.tree.nodes.len > 8 and x.tree.remplissage < 0.7: (refaire.add x; x.dropIx))
    for x in refaire: (t.build(x); inc bilan.index))
  defer: pf.groupe = 0
  checkpoint()
  var mieux = high(int)
  var rates = 0
  for tour in 1 .. 60:
    let but = pf.n - pf.freePages
    let fin = pf.derniere + 1
    if fin <= but + max(2, but div 200): break
    if fin < mieux: (mieux = fin; rates = 0)
    else:
      # les écritures groupées ne trouvent plus de trou à leur taille : on les fait plus petites
      inc rates
      if pf.groupe == PageSize and rates > 2: break
      pf.groupe = (if pf.groupe == 0: 16 * PageSize elif pf.groupe > PageSize: pf.groupe div 4 else: PageSize)
    inc bilan.tours
    let s0 = bilan.morceaux
    proc loin(l: Loc): bool = l.off > 0 and (l.off + l.len + 3) div PageSize >= but
    eachTbl(proc(t: Tbl) =
      for c in t.data:
        for i, g in c.ch:
          if g.inMain and g.loc.loin: (discard c.get(i shl SegBits); g.dirty = true; inc bilan.morceaux)
      for x in t.ixs:
        if x.built and x.tree != nil:
          for i, q in x.tree.nodes: (if q.inMain and q.loc.loin: (x.tree.charger(i.int32); q.dirty = true; inc bilan.morceaux))
      for i, l in t.alive.locs: (if l.loin: (t.alive.dirty[i] = true; inc bilan.morceaux)))
    checkpoint()
    if bilan.morceaux == s0 and rates > 0: break
    entre()
  pf.raccourcir
  sync(pf.f, srv.cfg.fsync)
  result.apres = pf.n
proc autoCkpt*() =
  ## la validation est déjà acquise : un point de contrôle manqué n'est pas une erreur pour le client
  if mode == mPartage: return            # une instruction partagée n'a rien écrit dans le journal
  if srv.wal == nil or srv.activeTx > 0 or not srv.plein and srv.walSize <= max(srv.cfg.checkpointMb.int64 * 1048576, srv.ckptDes): return
  srv.plein = false
  try: checkpoint()
  except SqlErr as e:
    srv.ckptDes = srv.walSize + 16 * 1048576
    stderr.writeLine "Point de contrôle remis à plus tard : ", e.msg
proc coupeFichier(path: string, n: int64) =
  let f = open(path, fmReadWriteExisting)
  when defined(windows):
    f.setFilePos(n)
    discard setEndOfFile(winlean.get_osfhandle(cint(getFileHandle(f))))
  else: discard ftruncate(getFileHandle(f), Off(n))
  f.close
proc writeWal*(b: string, sur = true) =
  ## ajoute un enregistrement au journal ; sur : attend qu'il soit sur le disque
  if b.len == 0 or srv.wal == nil: return
  let q = frame(b)
  try:
    srv.wal.write q
    sync(srv.wal, sur and srv.cfg.fsync)
  except IOError, SqlErr:
    # disque plein : l'enregistrement incomplet est retiré, sinon la suite serait illisible
    let m = getCurrentExceptionMsg()
    try: srv.wal.close except IOError: discard
    coupeFichier(walPath(srv.walGen), srv.walSize)
    srv.wal = open(walPath(srv.walGen), fmAppend)
    srv.plein = true
    raise err(9002, "The transaction log is full or cannot be written: " & m & ".", 17, 2)
  srv.walSize += q.len
proc loadCatalog(): bool =
  ## ouvre le fichier de données au dernier point de contrôle complet
  let pf = pool.main
  var best = (seqNo: 0'i64, cat: Loc(), gen: 0'i64)
  var seen = false
  for i in 0 .. 1:
    var b = newString(PageSize)
    pf.f.setFilePos(i * PageSize)
    if pf.f.readBuffer(addr b[0], PageSize) != PageSize: continue
    try:
      var r = Rd(s: b)
      let h = r.rS
      if (hash(h).int64 and 0xffffffff) != r.rI or not h.startsWith(DbMagic): continue
      r = Rd(s: h, i: DbMagic.len)
      seen = true
      let v = r.rI
      if v != DbVersion or r.rI != PageSize: quit "Le fichier " & dataPath() & " a un format (version " & $v & ") que ce serveur ne connaît pas.", 4
      let q = (seqNo: r.rI, cat: Loc(off: r.rI, len: r.rI.int32), gen: r.rI)
      if q.seqNo > best.seqNo: best = q
    except IndexDefect, RangeDefect: discard
  if not seen: return false
  srv.walGen = best.gen
  pf.markLoc best.cat
  var r = Rd(s: pf.readAt(best.cat))
  var last: Obj
  while r.i < r.s.len:
    var q = Rd(s: r.rS, i: 1)
    case q.s[0]
    of 'B':
      let d = Db(name: q.rS, id: q.rI.int, created: q.rI, compat: q.rI.int, schemas: q.rL)
      q.rFlags d
      srv.dbs[lc(d.name)] = d; srv.nextId = max(srv.nextId, d.id)
    of 'O':
      let (dn, o) = q.rObj
      srv.nextId = max(srv.nextId, o.id)
      if o.tbl != nil: o.tbl.initData
      findDb(dn).objs[okey(o.schema, o.name)] = o
      last = o
    else: q.loadTbl(last.tbl)
  true

proc rejoue(r: var Rd, fin: int, byId: var Table[int, Tbl]) =
  ## applique les opérations r.i ..< fin
  while r.i < fin:
    let k = r.s[r.i]; inc r.i
    case k
    of 'B':
      let d = Db(name: r.rS, id: r.rI.int, created: r.rI, compat: r.rI.int, schemas: r.rL)
      r.rFlags d
      let old = findDb(d.name)
      if old != nil: d.objs = old.objs
      srv.dbs[lc(d.name)] = d; srv.nextId = max(srv.nextId, d.id)
    of 'b': srv.dbs.del lc(r.rS)
    of 'O':
      let (dn, o) = r.rObj
      let d = findDb(dn)
      srv.nextId = max(srv.nextId, o.id)
      let prev = if o.k == oTable: byId.getOrDefault(o.tbl.id) else: nil
      if o.tbl != nil: o.tbl.initData
      if prev != nil:
        if prev.cols.len == o.tbl.cols.len:
          o.tbl.data = prev.data; o.tbl.alive = prev.alive; o.tbl.live = prev.live
          for x in o.tbl.ixs:         # les B+tree inchangés sont conservés
            for y in prev.ixs: (if y.id == x.id and y.keys == x.keys and y.built and not x.disabled: (x.built = true; x.tree = y.tree))
      if o.k == oTable: byId[o.tbl.id] = o.tbl
      for kk, vv in d.objs: (if vv.id == o.id: (d.objs.del kk; break))
      d.objs[okey(o.schema, o.name)] = o
    of 'o': (let dn = r.rS; let kk = r.rS; findDb(dn).objs.del kk)
    of 'I':
      let t = byId[r.rI.int]
      let row = r.rI.int
      var v = newSeq[Value](t.cols.len)
      for x in v.mitems: x = r.rV
      t.rawAddAt(row, v)
    of 'X': (let t = byId[r.rI.int]; t.rawDel r.rI.int)
    of 'U':
      let t = byId[r.rI.int]
      let row = r.rI.int
      var cs: seq[int]
      var vs: Row
      for _ in 1 .. r.rI: cs.add r.rI.int; vs.add r.rV
      t.rawPut(row, cs, vs)
    of 'Z': (let t = byId[r.rI.int]; t.initData)
    of 'N': (let t = byId[r.rI.int]; t.lastId = r.rI; t.idUsed = true)
    else: raise newException(ValueError, "journal illisible")
proc replay(path: string): bool =
  ## relit le journal enregistrement par enregistrement ; vrai s'il n'était pas vide.
  ## Une grosse transaction y est en morceaux (P), éventuellement raccourcie par une annulation partielle (T) ;
  ## elle n'est appliquée qu'à sa validation (C). Sans validation, ses morceaux sont ignorés.
  if not fileExists(path): return
  let f = open(path, fmRead)
  defer: f.close
  let total = getFileSize(f)
  var byId: Table[int, Tbl]
  eachTbl(proc(t: Tbl) = byId[t.id] = t)
  var ok = 0'i64
  proc bad(m: string) =
    ## rien n'est modifié : l'utilisateur décide
    if srv.cfg.repair:
      copyFile(path, path & ".abime-" & $nowTicks())
      stderr.writeLine "Journal abîmé à l'octet ", ok, " (", m, ") : reprise de ce qui précède, copie de l'original conservée."
    else:
      quit "Journal illisible à partir de l'octet " & $ok & " (" & m & ").\nLe serveur ne démarre pas pour ne rien perdre. Restaurez une copie du dossier, ou relancez avec --reparer=oui pour garder ce qui précède (l'original sera copié).", 4
  proc lis(off: int64, n: int): string =
    result = newString(n)
    f.setFilePos(off)
    result.setLen(if n == 0: 0 else: f.readBuffer(addr result[0], n))
  result = total > WalMagic.len
  if total > 0 and lis(0, WalMagic.len) != WalMagic: bad("format inconnu"); return
  type Part = tuple[pos, len, off: int64]      # place dans la transaction, longueur, place dans le fichier
  var txs: Table[int64, seq[Part]]
  var at = WalMagic.len.int64
  ok = at
  try:
    while at < total:
      var h = Rd(s: lis(at, 24))
      var n = 0
      var somme = 0'i64
      try: (n = h.rI.int; somme = h.rI)
      except IndexDefect: break                # en-tête tronqué en fin de fichier
      let d = at + h.i
      if n < 0 or d + n > total: break         # fin tronquée : transaction non validée
      var r = Rd(s: lis(d, n))
      if (hash(r.s).int64 and 0xffffffff) != somme:
        if d + n < total: bad("somme de contrôle fausse")
        break
      if n > 0:
        case r.s[0]
        of 'P':
          r.i = 1
          let x = r.rI
          let pos = r.rI
          txs.mgetOrPut(x, @[]).add (pos, int64(n - r.i), d + r.i)
        of 'T':
          r.i = 1
          let x = r.rI
          let pos = r.rI
          if x in txs:
            var l = txs[x]
            while l.len > 0 and l[^1].pos >= pos: l.setLen l.len - 1
            if l.len > 0: l[^1].len = min(l[^1].len, pos - l[^1].pos)
            txs[x] = l
        of 'C':
          r.i = 1
          let x = r.rI
          for p in txs.getOrDefault(x):
            var q = Rd(s: lis(p.off, p.len.int))
            q.rejoue(q.s.len, byId)
          txs.del x
          r.rejoue(n, byId)
        else: r.rejoue(n, byId)
      at = d + n
      ok = at
  except IndexDefect, RangeDefect, KeyError, ValueError: bad(getCurrentExceptionMsg())
when defined(windows):
  proc lockDir(f: string): bool =
    ## ouverture exclusive : libérée par le système même après un arrêt brutal
    createFileW(newWideCString(f), GENERIC_READ or GENERIC_WRITE, 0, nil, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, Handle(0)) != INVALID_HANDLE_VALUE
else:
  proc flock(fd, op: cint): cint {.importc, header: "<sys/file.h>".}
  proc lockDir(f: string): bool =
    let fd = posix.open(cstring(f), O_RDWR or O_CREAT, Mode(0o600))
    fd >= 0 and flock(fd, 6) == 0   # LOCK_EX | LOCK_NB, gardé jusqu'à la fin du processus
proc startStorage*(cfg: Config) =
  var fresh, old = false
  pool.limit = cfg.bufferMb * 1048576
  espace = nil
  pool.shared = newSpace(0)
  srv = Server(cfg: cfg, started: nowTicks(), nextId: 1000, nextSess: 50, cts: 1)
  if cfg.dir != "":
    createDir(cfg.dir)
    if not lockDir(cfg.dir / "verrou"): quit "Le dossier de données " & cfg.dir & " est déjà utilisé par un autre serveur.", 3
    let known = fileExists(dataPath())
    pool.main = openPages(dataPath(), false)
    pool.main.suivi = true
    pool.tempDir = cfg.dir / "tempdb"
    createDir(pool.tempDir)
    pool.shared = newSpace(0)
    for f in walkFiles(pool.tempDir / "*.sdb"): removeFile(f)       # restes d'un arrêt brutal
    removeFile(cfg.dir / "tempdb.sdb")
    if known and not loadCatalog() and getFileSize(pool.main.f) > 2 * PageSize:
      quit "En-têtes de " & dataPath() & " illisibles : restaurez une copie du dossier de données.", 4
    if replay(walPath(srv.walGen)): fresh = true
    if not known and fileExists(oldWal()):   # dossier créé par la version précédente
      discard replay(oldWal()); fresh = true; old = true
  for n in ["master", "tempdb", "model", "msdb"]:
    if n notin srv.dbs: srv.dbs[n] = newDb(n)
  for i, n in ["master", "tempdb", "model", "msdb"]: srv.dbs[n].id = i + 1
  var k = 5
  for d in srv.dbs.values: (if lc(d.name) notin ["master", "tempdb", "model", "msdb"]: (d.id = k; inc k))
  if cfg.dir != "":
    if fresh or srv.walGen == 0: checkpoint()
    else: (srv.wal = open(walPath(srv.walGen), fmAppend); srv.walSize = getFileSize(srv.wal))
    if old: moveFile(oldWal(), oldWal() & ".importe")
