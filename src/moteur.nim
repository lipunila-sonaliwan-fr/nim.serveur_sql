# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Moteur d'exécution T-SQL : sessions, expressions, requêtes, instructions.
import licence, sources
import std/[cpuinfo, sequtils, tables, sets, strutils, math, hashes, algorithm, unicode, random, sysrand, json, monotimes, times, os, locks]
import valeurs, analyse, base, hachage, textes, lignes, parquet
export lignes

include annulation
type
  StatNode* = ref object
    key*, op*, obj*, detail*, access*: string
    line*: int
    par*: int                 ## fils employés, au plus ; 0 : un seul
    execs*, read*, kept*, outp*, conv*, pages*, phys*: int
    ns*: int64
    calls*: CountTable[string]
    kids*: seq[StatNode]
    tips*: seq[string]
  RCol* = object
    name*, alias*: string
    typ*: SqlType
    nullable*: bool
    u*, o*: int               ## unité FROM, rang d'origine
    hidden*: bool
    tbl*: Tbl
    ident*: bool
  Rel* = ref object
    cols*: seq[RCol]
    rows*: Rows
  Scope* = ref object
    cols*: seq[RCol]
    parent*: Scope
    level*: int
    slots*: Table[string, tuple[i: int, t: SqlType]]   ## expressions déjà calculées (agrégats, fenêtres, clés)
    grouped*: bool
    base*: Scope
    ctes*: Table[string, CteDef]
    ups*: Scope               ## portée de résolution des CTE
  CteDef* = ref object
    c*: Cte
    scope*: Scope
    rel*: Rel
    recur*: bool
  Ctx* = ref object
    cur*: array[24, ptr Row]
    s*: Sess
  Fn* = proc(c: Ctx): Value {.closure.}
  CE* = object
    f*: Fn
    t*: SqlType
    nullable*, konst*: bool
    niv*, col*: int           ## colonne nue : niveau et rang + 1 ; 0 sinon
    bx*: VarBox               ## variable nue
  VarBox* = ref object
    v*: Value
    t*: SqlType
    tbl*: Tbl
    cur*: Cursor
  Cursor* = ref object
    sel*: Select
    rel*: Rel
    pos*: int
    open*: bool
    status*: int
  Frame* = ref object
    vars*: Table[string, VarBox]
    obj*: Obj
    procName*: string
    parent*: Frame
    ins*, del*: Tbl
    temps*: Table[string, Tbl]
    identity*, ret*: Value
    updCols*: seq[string]
    trig*: bool
    cursors*: Table[string, Cursor]
    caller*: Frame            ## appelant réel (pile du débogueur)
    st*: Stmt                 ## instruction en cours
    src*: ref string          ## texte du SQL dynamique
  DbgMode* = enum dRun, dInto, dOver, dOut
  DbgBp* = object
    module*, cond*: string
    line*, hits*: int
  DbgLine* = object
    no*, depth*, line*, read*, rows*, err*: int
    ns*: int64
    module*, text*: string
  DbgReq* = ref object
    sql*, err*: string
    level*, rows*: int
    rels*: seq[Rel]
    done*: bool
  Dbg* = ref object
    on*, paused*, stop*, halt*, onErr*: bool
    mode*: DbgMode
    depth*, ctl*, seqNo*: int
    waited*: int64            ## temps passé en pause, déduit des durées
    why*, err*: string
    bps*: seq[DbgBp]
    trace*: seq[DbgLine]
    req*: DbgReq
    lastErr*: SqlErr
  Sink* = ref object of RootObj
  Sess* = ref object
    id*: int
    db*: Db
    user*, host*, app*: string
    frame*: Frame
    tran*: int
    doomed*: bool
    undo*: UndoLog
    wal*: string                ## fin du journal de la transaction, pas encore écrite
    walBase*, txId*: int64      ## octets déjà écrits ; numéro dans le journal, 0 tant que tout est en mémoire
    walKo*: bool                ## le journal n'a pas pu être corrigé : validation impossible
    imgs*: Rows                 ## images d'avant des lignes verrouillées une à une
    saves*: Table[string, tuple[u: int, w: int64]]
    tbls*: seq[Tbl]             ## tables où cette session détient quelque chose
    rowLks*, chgs*, tmpU*: seq[tuple[t: Tbl, r: int32]]
    snapTs*, stTs*: int64       ## instant lu par la transaction SNAPSHOT ; par l'instruction
    tranIso*: string            ## niveau d'isolation au BEGIN TRAN
    victim*: bool
    prio*, inStmt*: int
    waitOn*: tuple[t: Tbl, r: int, m: LkMode]
    waitT0*: MonoTime
    tuer*: proc() {.gcsafe.}    ## coupe la connexion (KILL)
    rowcount*: int
    lastErr*: int
    errs*: seq[SqlErr]
    statsOn*, statIo*, statTime*: bool
    limite*: int                ## lignes utiles au prochain parcours, s'il est seul dans sa requête ; 0 = toutes
    ordre*: seq[OrdItem]        ## ... dans cet ordre, qu'un index doit fournir
    sansNul*: bool              ## ... en ignorant les NULL de la première colonne (MIN, MAX)
    root*, node*, lastTree*, prevTree*: StatNode
    sink*: Sink
    cancel*: bool
    poll*: proc(): bool {.closure.}
    nest*, fetchStatus*, cursorRows*: int
    lockTimeout*: int
    isolation*: string
    nocount*, xabort*, fmtonly*, noexec*, implicit*, concatNullOff*: bool
    datefirst*, textsize*, rcLimit*: int
    lang*: string
    derniereId*: Value          ## @@IDENTITY : dernière identité de la session, toutes portées confondues
    idInsert*: Tbl
    ioLog*: OrderedTable[string, tuple[scans, reads, phys: int]]
    login*: int64
    lastSql*: string
    status*: string
    reset*: bool
    prepared*: Table[int, tuple[params, sql: string]]
    nextPrep*: int
    lineNo*: int
    tick*: int
    dry*: int
    ridTbl*: Tbl
    tvfQ*: Select               ## fonction en ligne : requête déjà filtrée, pour le prochain appel
    ridAlias*: string
    viewDepth*: int
    gotoL*: string
    space*: TempSpace         ## tables temporaires et débordements de cette session
    dbg*: Dbg
    nread*: int               ## lignes lues dans les tables depuis l'ouverture
    cancelReq*, halted*: bool
    inExpr*: int              ## > 0 : code appelé depuis une instruction en cours (fonction, déclencheur)
    lastYield*: MonoTime
    passe*: bool              ## lot de diagnostic (KILL, vues sys.dm_exec_…) : passe devant les écrivains en attente
    dop*: int                 ## OPTION (MAXDOP n) de la requête en cours ; 0 : réglage du serveur
    enInstr*: int             ## instructions imbriquées en cours
    ddl*: bool                ## la transaction en cours a créé ou supprimé des objets

var sessions*: seq[Sess]
var portail*: int             ## session qui attend qu'aucune transaction ne soit ouverte ; 0 : aucune

method meta*(k: Sink, cols: seq[RCol]) {.base.} = discard
method row*(k: Sink, r: Row) {.base.} = discard
method done*(k: Sink, count: int, cmd: int) {.base.} = discard
method info*(k: Sink, num, state, sev: int, msg: string, line: int, prc: string) {.base.} = discard
method flushOut*(k: Sink) {.base.} = discard
method env*(k: Sink, what: int, a, b: string) {.base.} = discard

proc execSelect*(s: Sess, q: Select, parent: Scope, c: Ctx, top = false): Rel
proc runStmts*(s: Sess, l: seq[Stmt])
proc callScalar(s: Sess, o: Obj, args: seq[Value]): Value
proc tableFunc(s: Sess, o: Obj, args: seq[Value], alias: string): Rel
proc catalogView*(s: Sess, schema, name: string): Rel
proc compile*(s: Sess, e: Expr, sc: Scope): CE
proc names(q: Select, st: var HashSet[string])
proc filter(s: Sess, r: Rel, preds: seq[Expr], parent: Scope, level: int, c0: Ctx, label: string): Rel
proc outerJoin(s: Sess, l, r: Rel, on: seq[Expr], jk: JoinK, parent: Scope, level: int, c: Ctx, src: Src): Rel
proc compareRows(a, b: Row): bool
const s_checkNames = false
type CapSink* = ref object of Sink
  rels*: seq[Rel]
method meta*(k: CapSink, cols: seq[RCol]) = k.rels.add Rel(cols: cols)
method row*(k: CapSink, r: Row) = k.rels[^1].rows.add r
proc recursive(s: Sess, d: CteDef, c: Ctx)
proc viewCols(s: Sess, o: Obj): seq[RCol]
proc cpuCount(): int = countProcessors()
proc cursorOf(s: Sess, n: string): Cursor
proc coerceUpd(t: Tbl, i: int, v: Value, frm: SqlType): Value
proc deepSrcNames(x: Src, need: var HashSet[string])
proc filterIt0(s: string, c: set[char]): string
proc logDb(s: Sess, d: Db)
proc sendTree*(s: Sess)
proc dbgStep(s: Sess, st: Stmt, again = false)
proc dbgError(s: Sess, e: SqlErr, st: Stmt)
proc dbgTrace(s: Sess, st: Stmt, depth: int, read0: int, t0: MonoTime, w0: int64)
proc debugProc(s: Sess, nm: string, a: proc(i: int, n: string): string): int
proc sysProc(s: Sess, nm: string, args: seq[tuple[name: string, v: Value, t: SqlType, box: VarBox]]): int
proc describe(s: Sess, q: Select, sc: Scope): seq[RCol]
proc userType(s: Sess, p: seq[string]): SqlType
proc partNo*(o: Obj, v: Value): int
proc sysTypeId*(t: Tid): int
proc fmtMsg(f: string, a: seq[Value]): string
proc callProc*(s: Sess, name: seq[string], args: seq[tuple[name: string, v: Value, t: SqlType, box: VarBox]]): int

proc prendre*(s: Sess, partage = false, passe = false) =
  ## reprend le moteur pour cette session ; ses objets temporaires vont dans son espace
  prendreMoteur(partage, passe)
  espace = s.space
proc dormir(s: Sess, ms: int) =
  ## rend le moteur, attend, puis le reprend dans le même mode
  let m = mode
  rendreMoteur()
  if ms > 0: sleep(ms)
  s.prendre(m == mPartage)
proc newCtx*(s: Sess): Ctx = Ctx(s: s)
proc arret(s: Sess) =
  ## arrêt demandé par une autre session : le client reçoit une erreur ordinaire, que TRY n'attrape pas
  s.cancelReq = false; s.halted = true
  raise err(50000, "Exécution arrêtée par une autre session (débogueur ou KILL).")
proc check(s: Sess) {.inline.} =
  souffler()
  inc s.tick
  if (s.tick and 4095) == 0 and s.cancelReq: s.arret
  if (s.tick and 4095) == 0 and s.poll != nil and s.poll():
    s.cancel = true
    raise err(0, "Annulé par le client", 11)

proc ceder(s: Sess) {.inline.} =
  ## entre deux instructions : laisse passer les sessions en attente, au plus toutes les 5 ms
  if attendent() and s.inExpr == 0 and not s.passe:
    let t = getMonoTime()
    if (t - s.lastYield).inMilliseconds >= 5:
      s.dormir(0)
      s.lastYield = getMonoTime()
# ---------------------------------------------------------------- statistiques
proc child*(p: StatNode, key, op: string): StatNode =
  for k in p.kids: (if k.key == key: return k)
  result = StatNode(key: key, op: op)
  p.kids.add result
template stat*(s: Sess, key, opn, objn: string, body: untyped) =
  ## `n` désigne le nœud (nil si les statistiques sont désactivées)
  if s.statsOn and s.node != nil:
    let n {.inject.} = s.node.child(key & "|" & objn, opn)
    let prev = s.node
    n.obj = objn; inc n.execs
    let t0 = getMonoTime()
    s.node = n
    try: body
    finally:
      n.ns += (getMonoTime() - t0).inNanoseconds
      s.node = prev
  else:
    let n {.inject.}: StatNode = nil
    body
proc physReads*(): int {.inline.} = lus       ## pages lues sur disque par ce fil ; les différences donnent celles d'un opérateur
proc workMem*(): int = (if srv.cfg.workKb > 0: srv.cfg.workKb * 1024 elif pool.limit <= 0: 0 else: max(pool.limit div 4, 1 shl 20))   ## mémoire de travail d'un tri ou d'une jointure ; 0 : sans limite
proc io(s: Sess, t: Tbl, reads: int, phys = 0) =
  if s.statIo:
    let k = t.name
    var x = s.ioLog.getOrDefault(k)
    inc x.scans; x.reads += reads; x.phys += phys
    s.ioLog[k] = x

# ---------------------------------------------------------------- noms
proc findTemp*(s: Sess, n: string): Tbl =
  var f = s.frame
  let k = lc(n)
  while f != nil:
    if k in f.temps: return f.temps[k]
    f = f.parent
  if n.startsWith("##"):
    let o = srv.dbs["tempdb"].objs.getOrDefault(okey("dbo", n))
    if o != nil: return o.tbl
iterator tempsOf*(s: Sess): Tbl =
  var f = s.frame
  while f != nil:
    for t in f.temps.values: yield t
    f = f.parent
proc resolve*(s: Sess, nm: seq[string]): tuple[db: Db, schema, name: string] =
  result.db = s.db
  result.schema = ""
  result.name = nm[^1]
  if nm.len >= 2: result.schema = nm[^2]
  if nm.len >= 3 and nm[^3] != "":
    result.db = findDb(nm[^3])
    if result.db == nil: raise err(911, "Database '" & nm[^3] & "' does not exist. Make sure that the name is entered correctly.")
proc findObj*(s: Sess, nm: seq[string]): Obj =
  let r = s.resolve(nm)
  if r.schema != "": return r.db.objs.getOrDefault(okey(r.schema, r.name))
  if s.frame != nil and s.frame.obj != nil:
    let o = r.db.objs.getOrDefault(okey(s.frame.obj.schema, r.name))
    if o != nil: return o
  r.db.objs.getOrDefault(okey("dbo", r.name))
proc findTbl*(s: Sess, nm: seq[string]): Tbl =
  if nm[^1].startsWith("#"): return s.findTemp(nm[^1])
  let o = s.findObj(nm)
  if o != nil and o.k == oTable: o.tbl else: nil
proc findVar*(s: Sess, n: string): VarBox =
  if s.frame != nil and n in s.frame.vars: return s.frame.vars[n]
  raise err(137, "Must declare the scalar variable \"" & n & "\".", 15, 2)

include verrous
include expressions
const Constats = ["sp_atlas_verrous", "sp_atlas_transactions", "sp_atlas_temporaires", "sp_lock"]       ## état du serveur : répondent sans attendre
include paralleles
include requetes
include partage
include sauvegarde
include instructions
include systeme
include conseils
include debogueur
