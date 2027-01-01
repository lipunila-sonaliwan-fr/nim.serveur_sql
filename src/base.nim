# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Stockage en colonnes, index, catalogue, journal (WAL), transactions et verrous de table.
import std/[tables, strutils, hashes, algorithm, os, sets, times, sequtils, locks]
import valeurs, analyse, pages, lignes, coeurs, hachage, schemas, inverse, indexspe
export pages, coeurs, indexspe
when defined(posix): import std/posix
when defined(windows): import std/winlean

type
  ColInfo* = ref object
    name*: string
    typ*: SqlType
    nullable*, identity*, computed*, persisted*, rowGuid*, sparse*, jeu*: bool
    seed*, incr*: int64
    def*: Expr
    defName*, gen*: string
    udt*: string
    masque*: string             ## MASKED WITH (FUNCTION = '…')
  Index* = ref object
    spe*: IxSpe                 ## bâti au premier besoin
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
    inv*: seq[InvIx]            ## index inversés, bâtis au premier besoin et tenus à jour ensuite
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
    acc: Acces                  ## qui la lit, qui la modifie en ce moment
    ordrePhys*: tuple[ver, ix: int, ok: bool]          ## les lignes se suivent-elles dans l'ordre de cet index ? vrai pour cette version
    suiveurs*: int              ## sessions qui ont repéré des lignes sans tenir la table
    journal*: seq[int32]        ## tant qu'il y en a : les lignes modifiées depuis
    perdu*: bool                ## il y en avait trop
    autoIx*: Table[string, Index]
    probes*: Table[string, int]
    ndv*: Table[string, tuple[live: int, n: float]]     ## valeurs distinctes estimées, par colonnes
    bytes*: int64
    gen*: int                   ## change quand les lignes sont renumérotées
  ObjK* = enum oTable, oView, oProc, oFunc, oTrig, oSeq, oPF, oPS, oType, oSyn, oLie, oAud, oXsd, oLuc, oMsg
  Obj* = ref object
    chemin*: seq[string]        ## synonyme : nom de l'objet visé, découpé ; pf en garde le texte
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
    acc: Acces
    typ*: SqlType
    bounds*: seq[Value]
    right*: bool
    pf*: string
  Princ* = ref object           ## compte, utilisateur ou rôle
    id*: int
    name*: string
    typ*: char                  ## 'L' compte, 'Z' rôle du serveur, 'S' utilisateur, 'R' rôle de la base
    login*, schema*: string     ## utilisateur : son compte, son schéma par défaut
    pw*, base*: string          ## compte : mot de passe haché, base par défaut
    fixe*, off*: bool
    created*, modified*: int64
    membres*: seq[int]          ## rôle : identifiants de ses membres
  Permis* = object
    who*, by*, maj*: int        ## bénéficiaire, auteur ; objet, schéma ou principal visé
    cls*: char                  ## 'S' serveur, 'D' base, 'C' schéma, 'O' objet, 'P' utilisateur ou compte
    st*: char                   ## 'G' accordé, 'W' accordé avec droit de transmettre, 'D' refusé
    col*, perm*: string
  Secu* = ref object            ## comptes du serveur, ou utilisateurs d'une base
    princs*: seq[Princ]
    perms*: seq[Permis]
    nid*: int
    neuf*: bool                 ## rien n'a encore été changé : rien à enregistrer
  Db* = ref object
    sauve*: int                  ## session dont la sauvegarde attend que les transactions en cours se terminent ; 0 : aucune
    name*: string
    id*: int
    schemas*: seq[string]
    objs*: OrderedTable[string, Obj]
    created*: int64
    compat*: int
    collPropre*: string           ## vide : celle du serveur
    secu*: Secu
    rcsi*, snap*: bool            ## READ_COMMITTED_SNAPSHOT, ALLOW_SNAPSHOT_ISOLATION
    modele*: int                  ## récupération : 0 simple, 1 complète, 2 journalisée en bloc
    chaine*: string               ## suite de sauvegardes du journal en cours : identifiant ; vide tant qu'il n'y a pas de sauvegarde complète
    lsnLog*: int64                ## le journal est à garder à partir d'ici
    lsnBase*: int64               ## dernière sauvegarde complète, point de départ des différentielles
    guidBase*: string
    restaure*: string             ## base en cours de restauration, fermée aux sessions : où elle en est
    enSauve*: bool                ## une sauvegarde du journal est en train de se faire
  UndoK* = enum uIns, uDel, uUpd, uProc
  Undo* = object
    k*: UndoK
    t*: Tbl
    row*: int32
    old*: Row
    cols*: seq[int]
    p*: proc() {.closure.}
  Config* = ref object
    memPhys*: int64           ## mémoire vive de la machine, en octets
    dir*, host*, user*, password*, version*, texteVersion*, collation*, serverName*: string
    port*: int
    memOltpMb*, bufferMb*, maxRowsMemo*, checkpointMb*: int   ## bufferMb : 0 = sans limite
    fsync*, repair*: bool
    txKb*: int                ## journal d'une transaction gardé en mémoire avant d'aller sur disque
    escal*: int               ## verrous de lignes par table et par session avant escalade ; 0 = jamais
    workKb*: int              ## mémoire d'un tri ou d'une jointure ; 0 = le quart du cache
    tempMb*: int              ## espace temporaire par session ; 0 = sans limite
    tempDirs*: seq[string]
    echecsMax*, echecsAdresse*: int   ## échecs de connexion avant blocage, par compte et par adresse ; 0 = jamais
    echecsFenetre*, verrouMin*: int   ## durée d'une série d'échecs, et du blocage, en minutes
    logon*: bool              ## déclencheurs LOGON actifs
    tls*: string              ## non, possible, obligatoire
    histoMax*, histoJours*: int       ## historique des requêtes : nombre gardé (0 = aucun), ancienneté en jours
    sansEffet*: string        ## instructions sans effet : refuser_securite, refuser, tolerer
    importDir*: string        ## dossier d'où partent les chemins relatifs de BULK INSERT et OPENROWSET(BULK)
    sauveDir*: string         ## dossier des sauvegardes, pour un chemin relatif
    sansLots*: bool           ## calcul ligne par ligne, sans semi-jointures : pour comparer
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
    collServeur*: int16         ## règles de la collation du serveur, 0 pour CI_AS
    secu*: Secu                 ## comptes et rôles du serveur
    verSecu*: int               ## change à chaque modification des comptes ou des droits
    versions*: bool             ## au moins une base garde des versions de lignes
    cts*, lockMs*: int64        ## compteur de validations ; attente cumulée
    verTbls*: seq[Tbl]
    nVers*, nextPurge*, lockWaits*, deadlocks*, escalades*: int
    clock*: int64
    garde*: bool                ## au moins une base garde son journal : les transactions y sont datées
    decisions*: HashSet[string]            ## transactions réparties dont la validation a été relue dans le journal
    suspens*: Table[string, tuple[compte, data: string]]      ## ... promises avant l'arrêt, sans décision connue

var
  srv*: Server
  tableTenue*: proc(t: Tbl): bool {.nimcall, gcsafe.}         ## un curseur ouvert désigne ses lignes par leur numéro
  compileHook*: proc(t: Tbl, e: Expr): proc(r: Row): Value

proc lc*(s: string): string {.inline.} = toLowerAscii(s)
var
  vAcc, vWal, vSync: Lock
  vSeq*: Lock                   ## écrire l'état des séquences dans l'ordre où elles avancent
  vTx*: Lock                    ## compteur de validations, versions de lignes à purger, attentes entre sessions
  walSur: int64                 ## le journal est sur le disque jusqu'à cet octet
for v in [addr vAcc, addr vWal, addr vSync, addr vTx, addr vSeq]: initLock(v[])
proc acces*(t: Tbl): Acces =
  acquire(vAcc)
  if t.acc == nil: t.acc = Acces()
  result = t.acc
  release(vAcc)
proc acces*(o: Obj): Acces =
  ## une séquence se demande comme une table
  acquire(vAcc)
  if o.acc == nil: o.acc = Acces()
  result = o.acc
  release(vAcc)
proc newId*(): int = atomicInc(srv.nextId)
proc aSuivre*(t: Tbl, r: int) {.inline.} =
  if atomicLoadN(addr t.suiveurs, ATOMIC_RELAXED) > 0:
    if t.journal.len < 1_000_000: t.journal.add r.int32 else: t.perdu = true
  elif t.journal.len > 0 or t.perdu: (t.journal = @[]; t.perdu = false)

# ---------------------------------------------------------------- colonnes
proc colKind(t: SqlType): ColK =
  case t.id
  of tBit, tTiny, tSmall, tInt, tBig, tDate, tTime, tSmallDT, tDateTime, tDateTime2: kInt
  of tReal, tFloat: kFlt
  of tDec, tMoney, tSmallMoney, tVariant, tDTO, tNull, tTable, tCursor: kVal
  else: kDict
proc newCol*(t: SqlType, main = false, pin = false): ColData =
  ColData(k: colKind(t), bin: t.id in Bins + {tGuid, tVector, tGeog, tGeom}, dt: t.id in Dates, bit: t.id == tBit, main: main, pin: pin, coll: (if t.id in Strs: t.coll.deCol else: 0))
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
proc rowKey*(t: Tbl, ix: Index, row: int): string =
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
  result.a.prefKey(x, ix.keys[pre.len].desc, t.cols[ix.keys[pre.len].c].typ.coll)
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
proc newSecu*(serveur: bool): Secu =
  ## principaux d'origine, avec les identifiants de SQL Server
  result = Secu(nid: (if serveur: 257 else: 5), neuf: true)
  let r = result
  let t = 0'i64
  proc p(id: int, n: string, k: char, sch = "") = r.princs.add Princ(id: id, name: n, typ: k, schema: sch, fixe: true, created: t, modified: t)
  if serveur:
    p(1, "sa", 'L')
    for i, n in ["public", "sysadmin", "securityadmin", "serveradmin", "setupadmin", "processadmin", "diskadmin", "dbcreator", "bulkadmin"]: p(i + 2, n, 'Z')
  else:
    p(0, "public", 'R'); p(1, "dbo", 'S', "dbo"); p(2, "guest", 'S', "guest"); p(3, "INFORMATION_SCHEMA", 'S'); p(4, "sys", 'S')
    for (i, n) in [(0, "db_owner"), (1, "db_accessadmin"), (2, "db_securityadmin"), (3, "db_ddladmin"), (5, "db_backupoperator"), (6, "db_datareader"),
                   (7, "db_datawriter"), (8, "db_denydatareader"), (9, "db_denydatawriter")]: p(16384 + i, n, 'R')
proc wSecu(s: var string, x: Secu) =
  s.wI x.nid; s.wI x.princs.len
  for p in x.princs:
    s.wI p.id; s.wS p.name; s.add p.typ; s.wS p.login; s.wS p.schema; s.wS p.pw; s.wS p.base; s.wB p.fixe; s.wB p.off; s.wI p.created; s.wI p.modified
    s.wI p.membres.len; (for m in p.membres: s.wI m)
  s.wI x.perms.len
  for p in x.perms: (s.wI p.who; s.wI p.by; s.wI p.maj; s.add p.cls; s.add p.st; s.wS p.col; s.wS p.perm)
proc rSecu(r: var Rd): Secu =
  proc c(r: var Rd): char = (result = r.s[r.i]; inc r.i)
  result = Secu(nid: r.rI.int)
  for _ in 1 .. r.rI:
    let p = Princ(id: r.rI.int, name: r.rS, typ: r.c, login: r.rS, schema: r.rS, pw: r.rS, base: r.rS)
    p.fixe = r.rB; p.off = r.rB; p.created = r.rI; p.modified = r.rI
    for _ in 1 .. r.rI: p.membres.add r.rI.int
    result.princs.add p
  for _ in 1 .. r.rI: result.perms.add Permis(who: r.rI.int, by: r.rI.int, maj: r.rI.int, cls: r.c, st: r.c, col: r.rS, perm: r.rS)
proc wFlags*(s: var string, d: Db) =
  let comptes = lc(d.name) == "master" and not srv.secu.neuf       # les comptes du serveur voyagent avec master
  let suite = d.modele != 0 or d.chaine != "" or d.guidBase != "" or d.restaure != ""
  s.add chr(ord(d.rcsi) + 2 * ord(d.snap) + (if d.collPropre != "": 4 else: 0) + (if d.secu.neuf: 0 else: 8) + (if comptes: 16 else: 0) + (if suite: 32 else: 0))
  if d.collPropre != "": s.wS d.collPropre
  if not d.secu.neuf: s.wSecu d.secu
  if comptes: s.wSecu srv.secu
  if suite: (s.wI d.modele; s.wS d.chaine; s.wI d.lsnLog; s.wI d.lsnBase; s.wS d.guidBase; s.wS d.restaure)
proc rFlags*(r: var Rd, d: Db) =
  let b = r.s[r.i].ord; inc r.i
  d.rcsi = (b and 1) != 0; d.snap = (b and 2) != 0
  if (b and 4) != 0: d.collPropre = r.rS
  d.secu = (if (b and 8) != 0: r.rSecu else: newSecu(false))
  if (b and 16) != 0:
    let x = r.rSecu
    if lc(d.name) == "master": (srv.secu = x; atomicInc srv.verSecu)
  if (b and 32) != 0: (d.modele = r.rI.int; d.chaine = r.rS; d.lsnLog = r.rI; d.lsnBase = r.rI; d.guidBase = r.rS; d.restaure = r.rS)
  if (b and 3) != 0: srv.versions = true
proc wT(s: var string, t: SqlType) =
  # collation : drapeau 64 sur le type, puis son nom ; un fichier d'avant la version 1.6 n'en a pas
  s.wI(ord(t.id) or (if t.collN > 0: 64 else: 0)); s.wI t.len; s.wI t.prec; s.wI t.scale
  if t.collN > 0: s.wS nomColl(t.collN)
proc rT(r: var Rd): SqlType =
  let i = r.rI
  result.id = Tid(i and 63); result.len = r.rI.int; result.prec = r.rI.int; result.scale = r.rI.int
  if (i and 64) != 0: result = result.avecColl(r.rS)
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
    s.wI c.seed; s.wI c.incr; s.wE c.def; s.wS c.defName; s.wS c.gen; s.wS (if c.masque == "": c.udt else: c.udt & "\1" & c.masque) & (if c.sparse: "\2" elif c.jeu: "\3" else: "")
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
    if c.udt.endsWith("\2"): (c.sparse = true; c.udt.setLen c.udt.len - 1)
    elif c.udt.endsWith("\3"): (c.jeu = true; c.udt.setLen c.udt.len - 1)
    let z = c.udt.find('\1')
    if z >= 0: (c.masque = c.udt[z + 1 .. ^1]; c.udt.setLen z)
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
var avecSyn*: bool              ## au moins un synonyme existe : les noms demandent une recherche de plus
proc chiffre*(o: Obj): bool =
  ## module créé WITH ENCRYPTION : son texte n'est montré à personne
  if o == nil or o.st == nil: return false
  for (k, v) in o.st.opts: (if k == "ENCRYPTION": return true)
const Voile = "\1VOILE\1"
proc voiler*(x: string, id: int): string =
  ## rend un texte illisible dans les fichiers et les sauvegardes. Comme dans SQL Server, c'est un voile et non un chiffrement :
  ## la clé se retrouve dans le programme
  result = newString(x.len)
  var bloc = ""
  for i in 0 ..< x.len:
    if i mod 64 == 0: bloc = sha512("serveur-sql-nim/" & $id & "/" & $(i div 64))
    result[i] = chr(x[i].ord xor bloc[i mod 64].ord)
const TexteGuillemets* = 34       ## Obj.inc d'un module créé sous SET QUOTED_IDENTIFIER OFF
proc wObj*(s: var string, db: Db, o: Obj) =
  s.add 'O'; s.wS db.name; s.wI o.id; s.wI ord(o.k); s.wS o.schema; s.wS o.name; s.wS (if o.chiffre: Voile & voiler(o.text, o.id) else: o.text); s.wS o.parent; s.wB o.disabled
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
  if o.text.startsWith(Voile): o.text = voiler(o.text[Voile.len .. ^1], o.id)
  if o.k == oSyn:
    var p = initParser(o.pf)
    o.chemin = p.qname
    avecSyn = true
  if r.rB: (o.tbl = r.rTbl; o.tbl.isView = o.k != oTable)
  if o.text != "" and o.k in {oView, oProc, oFunc, oTrig}:
    let g = guillemetsTexte
    guillemetsTexte = o.inc == TexteGuillemets          # réglage en vigueur à la création de l'objet
    let st = (try: parseBatch(o.text) finally: guillemetsTexte = g)
    o.st = st[0]
  result.o = o

proc dropIx*(x: Index) =
  ## l'index sera reconstruit à la prochaine utilisation
  x.spe = nil
  x.built = false; x.tree = nil; x.heads = initTable[Hash, int32](); x.next = @[]; x.sorted = @[]
proc initData*(t: Tbl) =
  t.data = @[]
  for x in t.inv: x.tout = true
  for c in t.cols: t.data.add t.colFor(c.typ)
  t.alive = Bits(); t.live = 0; inc t.ver; inc t.gen
  for x in t.ixs: x.dropIx
proc memCheck*(t: Tbl, v: openArray[Value]) =
  if t.memOpt:
    var b = 24'i64
    for x in v: b += 16 + (if x.kind in {vStr, vBin}: x.s[].len else: 0)
    if srv.cfg.memOltpMb > 0 and srv.memOltp + b > srv.cfg.memOltpMb.int64 * 1048576:
      raise err(41805, "There is insufficient memory in the resource pool 'default' to run this operation on memory-optimized tables. See 'http://go.microsoft.com/fwlink/?LinkID=614951' for more information.")
    discard atomicAddFetch(addr srv.memOltp, b, ATOMIC_RELAXED); t.bytes += b
proc genre*(x: Index): char =
  ## 'V' vecteurs, 'G' formes, 'J' JSON, '\0' : index ordinaire. Les réglages suivent, séparés par \2
  if x.compress.len > 1 and x.compress[0] == '\1': x.compress[1] else: '\0'
proc reglages*(x: Index): seq[string] = (if x.genre == '\0': @[] else: x.compress[2 .. ^1].split('\2'))
proc neufSpe*(t: Tbl, x: Index): IxSpe =
  ## vide, tout à bâtir
  let ty = t.cols[x.incl[0]].typ
  result = (case x.genre
    of 'J': IxSpe(SpeJ(chemins: x.reglages.filterIt(it != "").mapIt(cheminNet(it))))
    of 'G': IxSpe(SpeG(srid: -2))
    else: IxSpe(SpeV(d: ty.len, d16: ty.scale == 1, mesure: x.reglages.mesureDe)))
  result.col = x.incl[0]; result.tout = true
  result.fugace = not t.durable; result.commun = t.common
proc noter(x: IxSpe, r: int) =
  x.sales.incl r.int32
  if x.sales.len > 50_000 and x.sales.len > x.nb: (x.tout = true; x.neuf)
proc marquerSpe(t: Tbl, r: int) {.inline.} =
  for x in t.ixs: (if x.spe != nil and not x.spe.tout: x.spe.noter r)
proc rawAdd*(t: Tbl, v: openArray[Value]): int =
  t.memCheck(v)
  for c in 0 ..< t.cols.len: t.data[c].add v[c]
  t.alive.add true
  result = t.alive.len - 1
  inc t.live; inc t.ver
  t.aSuivre result
  for x in t.inv: x.marquer result
  t.marquerSpe result
  for x in t.ixs: t.ixAdd(x, result)
  for x in t.autoIx.values: t.ixAdd(x, result)
proc rawUndel*(t: Tbl, r: int) =
  if t.alive[r]: return
  t.alive[r] = true; inc t.live; inc t.ver
  t.aSuivre r
  for x in t.inv: x.marquer r
  t.marquerSpe r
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
  for x in t.inv: x.marquer r
  t.marquerSpe r
  for x in t.ixs: t.ixDel(x, r)
  for x in t.autoIx.values: t.ixDel(x, r)
  t.alive[r] = false; dec t.live; inc t.ver
  t.aSuivre r
proc rawPut*(t: Tbl, r: int, cols: openArray[int], v: openArray[Value]) =
  proc touch(x: Index, cols: openArray[int]): bool = (for k in x.keys: (if k.c in cols: return true))
  for x in t.ixs: (if x.touch(cols): t.ixDel(x, r))
  for x in t.autoIx.values: (if x.touch(cols): t.ixDel(x, r))
  for i, c in cols: t.data[c].put(r, v[i])
  for x in t.inv: x.marquer r
  for x in t.ixs: (if x.spe != nil and not x.spe.tout and x.spe.col in cols: x.spe.noter r)
  for x in t.ixs: (if x.touch(cols): t.ixAdd(x, r))
  for x in t.autoIx.values: (if x.touch(cols): t.ixAdd(x, r))
  inc t.ver
  t.aSuivre r

proc collation*(d: Db): string = (if d == nil or d.collPropre == "": srv.cfg.collation else: d.collPropre)
proc collation*(t: SqlType, d: Db): string = (if t.collN > 0: nomColl(t.collN) else: d.collation)
proc findDb*(n: string): Db = srv.dbs.getOrDefault(lc(n))
proc okey*(schema, name: string): string = lc(schema) & "." & lc(name)
proc newDb*(name: string): Db =
  Db(name: name, id: newId(), schemas: @["dbo", "guest", "INFORMATION_SCHEMA", "sys"], created: nowTicks(), compat: 150, secu: newSecu(false))

proc walPath*(gen: int64): string = srv.cfg.dir / ("journal-" & $gen & ".wal")
proc oldWal(): string = srv.cfg.dir / "journal.wal"
proc dataPath*(): string = srv.cfg.dir / "donnees.sdb"
proc frame(b: string): string =
  var h = ""
  h.wI b.len
  h.wI hash(b).int64 and 0xffffffff
  h & b
const
  WalMagic* = "SQLNIM02"         ## version du format du journal
  DbMagic = "SQLNIMDB"
  DbVersion* = 4                ## 2 : index inversés ; 3 : index de vecteurs, de formes, de JSON ; 4 : suites de sauvegardes. Un fichier qui n'en a pas garde sa version
type VueLuc* = ref object          ## contenu d'une vue, tel qu'il a été indexé par Lucene
  t*: Tbl
  etat*, sig*: string
var
  vuesLuc*: Table[int, VueLuc]     ## par identifiant de vue ; moteur exclusif requis pour y écrire
  vuesDisque*: Table[int, seq[InvIx]]      ## index de vues relus du disque, pas encore rattachés à leur contenu
  indexASauver*: bool              ## un index vient d'être bâti : un point de contrôle est souhaité
proc empreinte*(r: openArray[Value]): Hash = (for x in r: result = result !& hash(if x.isNull: "\1" else: toStr(x, ty(tNVarchar, -1))); result = !$result)
proc empreinte*(t: Tbl, i: int): Hash = (var r = newSeq[Value](t.cols.len); (for c in 0 ..< r.len: r[c] = t.data[c].get(i)); empreinte(r))
proc vacuum*(t: Tbl) =
  ## retire les lignes mortes ; renumérote les lignes, donc reconstruit les index
  if t.live == t.alive.len: return
  let n = Tbl(cols: t.cols, live: 0, isTemp: t.isTemp, isVar: t.isVar, memOpt: t.memOpt)
  n.initData
  for r in 0 ..< t.alive.len:
    if t.alive[r]:
      for c in 0 ..< t.cols.len: n.data[c].add t.data[c].get(r)
      n.alive.add true
  if t.inv.len > 0:
    var nov = newSeq[int32](t.alive.len)
    var k = 0'i32
    for r in 0 ..< nov.len: (if t.alive[r]: (nov[r] = k; inc k) else: nov[r] = -1)
    for x in t.inv: x.renumeroter(proc(r: int): int = (if r < nov.len: nov[r].int else: -1))
  if t.ixs.anyIt(it.spe != nil):
    var nov = newSeq[int32](t.alive.len)
    var k = 0'i32
    for r in 0 ..< nov.len: (if t.alive[r]: (nov[r] = k; inc k) else: nov[r] = -1)
    for x in t.ixs:
      if x.spe == nil or x.spe.tout: continue
      x.spe.ouvrir
      if not x.spe.tout: x.spe.fondre nov
  t.data = n.data
  t.alive = n.alive
  for x in t.ixs: (let y = x.spe; x.dropIx; (if y != nil and not y.tout: x.spe = y))
  t.autoIx.clear; inc t.ver; inc t.gen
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
proc saveInv(s: var string, x: InvIx, vue: bool) =
  s.wI x.cols.len
  for i, c in x.cols: (s.wI c; s.wB x.ai[i])
  s.wS x.sig; s.wI x.socle.docs
  s.wLoc x.socle.fiche.loc
  for l in [x.socle.voc, x.socle.listes]: (s.wI l.len; (for m in l: s.wLoc m.loc))
  if vue: s.wI 0
  else:
    let d = x.depuis + x.sales
    s.wI d.len
    for r in d: s.wI r
proc loadInv(r: var Rd): InvIx =
  var cs: seq[int]
  var ai: seq[bool]
  for _ in 1 .. r.rI: (cs.add r.rI.int; ai.add r.rB)
  result = neufInv(cs, ai)
  result.tout = false
  result.sig = r.rS
  let k = Socle(docs: r.rI.int)
  proc morceau(r: var Rd): Morceau =
    result = Morceau()
    let l = r.rLoc
    result.setLoc l; pool.main.markLoc l
  k.fiche = r.morceau
  for _ in 1 .. r.rI: k.voc.add r.morceau
  for _ in 1 .. r.rI: k.listes.add r.morceau
  result.socle = k
  for _ in 1 .. r.rI: result.depuis.incl r.rI.int32
iterator morceaux(x: InvIx): Morceau =
  if x.socle != nil and not x.tout:
    yield x.socle.fiche
    for m in x.socle.voc: yield m
    for m in x.socle.listes: yield m
proc eachSpe(f: proc(x: IxSpe)) =
  ## tous les index de vecteurs, de formes et de JSON qui ont un socle
  for d in srv.dbs.values:
    if d.name == "tempdb": continue
    for o in d.objs.values:
      if o.k == oTable and o.tbl.durable: (for x in o.tbl.ixs: (if x.spe != nil and not x.spe.tout and x.spe.fiche != nil: f(x.spe)))
proc saveSpe(s: var string, i: int, x: IxSpe) =
  s.wI i; s.wI x.nb
  s.wLoc x.fiche.loc
  for l in [x.clefs, x.listes]: (s.wI l.len; (for m in l: s.wLoc m.loc))
  let d = x.depuis + x.sales
  s.wI d.len
  for r in d: s.wI r
proc loadSpe(r: var Rd, t: Tbl) =
  let ix = t.ixs[r.rI.int]
  let x = t.neufSpe(ix)
  x.nb = r.rI.int
  proc brique(r: var Rd): Brique =
    result = Brique()
    let l = r.rLoc
    result.setLoc l; pool.main.markLoc l
  x.fiche = r.brique
  for _ in 1 .. r.rI: x.clefs.add r.brique
  for _ in 1 .. r.rI: x.listes.add r.brique
  for _ in 1 .. r.rI: x.depuis.incl r.rI.int32
  x.tout = false
  ix.spe = x
proc eachInv(f: proc(x: InvIx)) =
  ## tous les index inversés qui ont un socle
  for d in srv.dbs.values:
    if d.name == "tempdb": continue
    for o in d.objs.values:
      if o.k == oTable and not o.tbl.schemaOnly: (for x in o.tbl.inv: (if x.socle != nil and not x.tout: f(x)))
      elif o.k == oView:
        if o.id in vuesLuc: (for x in vuesLuc[o.id].t.inv: (if x.socle != nil and not x.tout: f(x)))
        else: (for x in vuesDisque.getOrDefault(o.id): (if x.socle != nil and not x.tout: f(x)))
proc trierInv() =
  ## avant un point de contrôle : oublie les index qui ne servent plus, fond ceux qui ont trop bougé
  for d in srv.dbs.values:
    if d.name == "tempdb": continue
    var luc: Table[int, seq[seq[string]]]
    for o in d.objs.values: (if o.k == oLuc: (let c = o.pf.split('\1'); luc.mgetOrPut(parseInt(c[0]), @[]).add c[1 .. ^1]))
    for o in d.objs.values:
      let vue = o.k == oView
      let t = (if o.k == oTable: o.tbl elif vue and o.id in vuesLuc: vuesLuc[o.id].t else: nil)
      if t != nil and not vue and t.durable: (for x in t.ixs: (if x.spe != nil and x.spe.aFondre: (x.spe.fondre; x.spe.nb = t.live)))
      if t == nil or t.schemaOnly:
        if vue and o.id notin luc: vuesDisque.del o.id
        continue
      var vus: seq[seq[int]]
      for l in luc.getOrDefault(o.id):
        var cs: seq[int]
        for n in l: (for i, c in t.cols: (if ciEq(c.name, n): (cs.add i; break)))
        vus.add cs
      if not vue: (var cs: seq[int]; (for i, c in t.cols: (if lc(c.name) in t.ftCols: cs.add i)); vus.add cs)
      for i in countdown(t.inv.high, 0): (if t.inv[i].cols notin vus: t.inv.delete i)
      if vue and t.alive.len > 2 * t.live + 1000: t.vacuum
      for x in t.inv:
        if not x.aFondre: continue
        if vue: (x.sig = vuesLuc[o.id].sig; x.fondre(proc(r: int): Hash = empreinte(t, r)))
        else: x.fondre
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
var avecSuite: bool
var avecInv, avecSpe: bool    ## le catalogue cite des index inversés : version 2 du fichier ; des index de vecteurs, de formes ou de JSON : version 3
proc catalog(): string =
  avecInv = false; avecSpe = false; avecSuite = false
  for d in srv.dbs.values:
    if d.name == "tempdb": continue
    if d.modele != 0 or d.chaine != "" or d.guidBase != "" or d.restaure != "": avecSuite = true
    var s = "B"
    s.wS d.name; s.wI d.id; s.wI d.created; s.wI d.compat; s.wL d.schemas; s.wFlags d
    result.wS s
    for o in d.objs.values:
      s = ""
      s.wObj(d, o); result.wS s
      if o.k == oTable and not o.tbl.schemaOnly:
        s = "P"
        s.saveTbl(o.tbl); result.wS s
        for i, x in o.tbl.ixs:
          if x.spe == nil or x.spe.tout or x.spe.fiche == nil: continue
          s = "X"
          s.saveSpe(i, x.spe); result.wS s
          avecSpe = true
      var iv: seq[InvIx]
      if o.k == oTable and not o.tbl.schemaOnly: iv = o.tbl.inv
      elif o.k == oView: iv = (if o.id in vuesLuc: vuesLuc[o.id].t.inv else: vuesDisque.getOrDefault(o.id))
      for x in iv:
        if x.socle == nil or x.tout: continue
        s = "V"
        s.saveInv(x, o.k == oView); result.wS s
        avecInv = true
proc eachTbl*(f: proc(t: Tbl)) =
  for d in srv.dbs.values:
    if d.name != "tempdb": (for o in d.objs.values: (if o.k == oTable and not o.tbl.schemaOnly: f(o.tbl)))
proc patient[T](f: proc(): T): T =
  ## sous Windows, un antivirus ou l'indexeur garde parfois un fichier un instant : on réessaie avant d'échouer
  when defined(windows):
    for i in 1 .. 40:
      try: return f()
      except IOError, OSError: sleep(25)
  f()
proc ouvrirPatient(p: string, m: FileMode): File = patient(proc(): File = open(p, m))
proc remplacer*(de, vers: string) = discard patient(proc(): bool = (moveFile(de, vers); true))
proc newWal(gen: int64) =
  let f = ouvrirPatient(walPath(gen), fmWrite)
  f.write WalMagic
  sync(f, srv.cfg.fsync); f.close
proc header(seqNo: int64, cat: Loc, gen: int64): string =
  var h = DbMagic
  h.wI (if avecSuite: 4 elif avecSpe: 3 elif avecInv: 2 else: 1); h.wI PageSize; h.wI seqNo; h.wI cat.off; h.wI cat.len; h.wI gen
  result.wS h; result.wI hash(h).int64 and 0xffffffff
  result.setLen PageSize
proc lsn*(gen, pos: int64): int64 = gen shl 36 or pos        ## place dans la suite des journaux
proc genDe*(l: int64): int64 = l shr 36
proc majGarde*() =
  srv.garde = false
  for d in srv.dbs.values: (if d.chaine != "": srv.garde = true)
proc purgerJournaux*() =
  ## efface les journaux dont plus aucune base n'attend la sauvegarde
  if srv.cfg.dir == "": return
  majGarde()
  var de = srv.walGen
  for d in srv.dbs.values: (if d.chaine != "": de = min(de, d.lsnLog.genDe))
  for f in walkFiles(srv.cfg.dir / "journal-*.wal"):
    try: (if parseBiggestInt(f.extractFilename[8 .. ^5]) < de: removeFile f)
    except ValueError, OSError: discard
proc writeWal*(b: string, sur = true): int64 {.discardable.}
proc checkpoint*() =
  ## écrit les seules pages modifiées, puis publie le nouveau catalogue
  if srv.activeTx > 0 or srv.cfg.dir == "": return
  let pf = pool.main
  eachTbl(proc(t: Tbl) =
    if t.alive.len - t.live > max(SegRows, t.live div 2) and srv.suspens.len == 0 and not (tableTenue != nil and tableTenue(t)) and (t.db == nil or t.db.restaure == ""):
      if srv.garde and srv.wal != nil: (var b = "Y"; b.wI t.id; writeWal(b, sur = false))         # la suite du journal compte les lignes autrement
      t.vacuum)
  trierInv()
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
  eachInv(proc(x: InvIx) = (for m in x.morceaux: (put(m); (if sz > 1_000_000: flush()))))
  eachSpe(proc(x: IxSpe) = (for m in x.briques: (put(m); (if sz > 1_000_000: flush()))))
  flush()
  let cat = pf.putPieces([catalog()])[0]
  sync(pf.f, srv.cfg.fsync)
  let gen = srv.walGen + 1
  try:
    newWal(gen)
    pf.writeAt((gen and 1) * PageSize, header(gen, cat, gen))
    sync(pf.f, srv.cfg.fsync)
  except IOError, OSError, SqlErr:
    let m = getCurrentExceptionMsg()
    try: removeFile walPath(gen) except OSError: discard              # le point de contrôle précédent et son journal restent en service
    raise err(1105, "Checkpoint failed: " & m, 17)
  if srv.wal != nil: srv.wal.close
  srv.wal = ouvrirPatient(walPath(gen), fmAppend)
  srv.walSize = WalMagic.len; srv.ckptDes = 0; walSur = 0
  srv.walGen = gen; inc srv.ckpts
  purgerJournaux()
  # pages encore référencées ; toutes les autres redeviennent libres
  for x in pf.used.mitems: x = 0
  pf.mark(0, 2); pf.markLoc cat
  eachTbl(proc(t: Tbl) =
    for l in t.alive.locs: pf.markLoc l
    for c in t.data: (for g in c.ch: pf.markLoc g.loc)
    for x in t.ixs: (if x.tree != nil: (for q in x.tree.nodes: pf.markLoc q.loc)))
  eachInv(proc(x: InvIx) = (for m in x.morceaux: pf.markLoc m.loc))
  eachSpe(proc(x: IxSpe) = (for m in x.briques: pf.markLoc m.loc))
  pf.freed
  indexASauver = false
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
    if t.db != nil and t.db.restaure != "": discard
    elif t.live < t.alive.len:
      for x in t.ixs: (if x.built and x.tree != nil: refaire.add x)
      bilan.mortes += t.alive.len - t.live
      if srv.garde and srv.wal != nil: (var b = "Y"; b.wI t.id; writeWal(b, sur = false))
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
    eachInv(proc(x: InvIx) = (for m in x.morceaux: (if m.inMain and m.loc.loin: (m.lire; m.dirty = true; inc bilan.morceaux))))
    eachSpe(proc(x: IxSpe) = (for m in x.briques: (if m.inMain and m.loc.loin: (m.lire; m.dirty = true; inc bilan.morceaux))))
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
proc walSync*(pos: int64) =
  ## attend que le journal soit sur le disque jusqu'à l'octet pos. Ceux qui attendent ensemble partagent la même écriture
  if not srv.cfg.fsync or pos == 0: return
  acquire(vSync)
  defer: release(vSync)
  if walSur >= pos: return
  acquire(vWal)
  let (f, n) = (srv.wal, srv.walSize)
  release(vWal)
  try: syncSeul(f)
  except SqlErr:
    # ce qui est promis au client et ce qui est sur le disque ne s'accordent plus : mieux vaut s'arrêter et relire le journal
    stderr.writeLine "Le journal n'a pas pu être écrit sur le disque : arrêt. ", getCurrentExceptionMsg()
    quit 5
  walSur = n
proc writeWal*(b: string, sur = true): int64 =
  ## ajoute un enregistrement au journal ; sur : attend qu'il soit sur le disque. Rend sa fin, à donner à walSync
  if b.len == 0 or srv.wal == nil: return
  let q = frame(b)
  acquire(vWal)
  var tenu = true
  defer: (if tenu: release(vWal))
  try:
    srv.wal.write q
    sync(srv.wal, false)
  except IOError, SqlErr:
    # disque plein : l'enregistrement incomplet est retiré, sinon la suite serait illisible
    let m = getCurrentExceptionMsg()
    try: srv.wal.close except IOError: discard
    coupeFichier(walPath(srv.walGen), srv.walSize)
    srv.wal = open(walPath(srv.walGen), fmAppend)
    srv.plein = true
    raise err(9002, "The transaction log is full or cannot be written: " & m & ".", 17, 2)
  result = srv.walSize + q.len
  atomicStoreN(addr srv.walSize, result, ATOMIC_RELAXED)
  release(vWal); tenu = false
  if sur: walSync(result)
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
      if v notin 1 .. DbVersion or r.rI != PageSize: quit "Le fichier " & dataPath() & " a un format (version " & $v & ") que ce serveur ne connaît pas.", 4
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
      if o.k == oXsd: poserCollection(o.id, o.pf)
      if o.tbl != nil: (o.tbl.initData; o.tbl.db = findDb(dn))
      findDb(dn).objs[okey(o.schema, o.name)] = o
      last = o
    of 'X': q.loadSpe(last.tbl)
    of 'V':
      let x = q.loadInv
      if last.k == oView: vuesDisque.mgetOrPut(last.id, @[]).add x else: last.tbl.inv.add x
    else: q.loadTbl(last.tbl)
  true

type Cible* = ref object
  ## une restauration rejoue le journal d'une base dans une autre, dont les objets ont d'autres numéros
  d*: Db
  ids*: Table[int, int]           ## numéro d'origine -> numéro ici ; ceux des tables sont négatifs, car un objet et sa table peuvent porter le même
  perms*: proc(d: Db)             ## les droits viennent d'être relus : les convertir
proc numero*(c: Cible, i: int): int =
  if i notin c.ids: c.ids[i] = newId()
  c.ids[i]
proc adopter*(c: Cible, o: Obj) =
  ## l'objet relu prend ses numéros d'ici, et désigne les autres par les leurs
  o.id = c.numero(o.id)
  if o.tbl != nil:
    o.tbl.id = c.numero(-o.tbl.id); o.tbl.db = c.d
    for x in o.tbl.cols: (if x.typ.id == tXml and x.typ.scale > 0: x.typ.scale = c.numero(x.typ.scale))
  if o.k == oLuc: (let i = o.pf.find('\1'); o.pf = $c.numero(parseInt(o.pf[0 ..< i])) & o.pf[i .. ^1])
proc rejoue*(r: var Rd, fin: int, byId: var Table[int, Tbl], cible: Cible = nil) =
  ## applique les opérations r.i ..< fin
  while r.i < fin:
    let k = r.s[r.i]; inc r.i
    case k
    of 'B':
      let d = Db(name: r.rS, id: r.rI.int, created: r.rI, compat: r.rI.int, schemas: r.rL)
      if cible != nil:
        let c = cible.d
        let q = Db()
        q.name = d.name
        r.rFlags q
        c.compat = d.compat; c.schemas = d.schemas; c.collPropre = q.collPropre; c.secu = q.secu; c.rcsi = q.rcsi; c.snap = q.snap; c.modele = q.modele
        cible.perms(c)
        continue
      r.rFlags d
      let old = findDb(d.name)
      if old != nil:
        d.objs = old.objs
        for o in d.objs.values: (if o.tbl != nil: o.tbl.db = d)     # sinon ses tables garderaient les anciens réglages
      srv.dbs[lc(d.name)] = d; srv.nextId = max(srv.nextId, d.id)
    of 'b': srv.dbs.del lc(r.rS)
    of 'G': srv.decisions.incl r.rS
    of 'O':
      let (dn, o) = r.rObj
      let d = (if cible != nil: cible.d else: findDb(dn))
      let tid = (if o.tbl != nil: o.tbl.id else: 0)
      if cible != nil: cible.adopter(o)
      srv.nextId = max(srv.nextId, o.id)
      if o.k == oXsd: poserCollection(o.id, o.pf)
      let prev = if o.k == oTable: byId.getOrDefault(tid) else: nil
      if o.tbl != nil: o.tbl.initData
      if prev != nil:
        if prev.cols.len == o.tbl.cols.len:
          o.tbl.data = prev.data; o.tbl.alive = prev.alive; o.tbl.live = prev.live
          var pareil = true
          for i, c in o.tbl.cols: (if c.name != prev.cols[i].name or c.typ != prev.cols[i].typ: pareil = false)
          if pareil: o.tbl.inv = prev.inv
          for x in o.tbl.ixs:         # les B+tree inchangés sont conservés
            for y in prev.ixs: (if y.id == x.id and y.keys == x.keys and y.built and not x.disabled: (x.built = true; x.tree = y.tree))
      if o.k == oTable: byId[tid] = o.tbl
      for kk, vv in d.objs: (if vv.id == o.id: (d.objs.del kk; break))
      d.objs[okey(o.schema, o.name)] = o
    of 'q': (let dn = r.rS; let kk = r.rS; discard r.rI; (if cible != nil: cible.d else: findDb(dn)).objs.del kk)
    of 'o': (let dn = r.rS; let kk = r.rS; (if cible != nil: cible.d else: findDb(dn)).objs.del kk)
    of 'H': discard r.rI
    of 'M': discard r.rS
    of 'Y': (let i = r.rI.int; (if i in byId: byId[i].vacuum))
    of 'I', 'J':
      let t = byId[r.rI.int]
      let row = r.rI.int
      if k == 'J' and r.rI != t.cols.len: raise newException(ValueError, "nombre de colonnes inattendu")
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
    of 'n':
      # numéros donnés par des insertions : les transactions ne se valident pas dans l'ordre où elles les ont pris, le compteur ne recule donc pas
      let t = byId[r.rI.int]
      let v = r.rI
      var recule = false
      for c in t.cols: (if c.identity: recule = (if c.incr < 0: v > t.lastId else: v < t.lastId))
      if not t.idUsed or not recule: (t.lastId = v; t.idUsed = true)
    else: raise newException(ValueError, "journal illisible")
proc appliquer*(b: string) =
  ## enregistrements d'une transaction qui attendait sa décision
  var byId: Table[int, Tbl]
  eachTbl(proc(t: Tbl) = byId[t.id] = t)
  var r = Rd(s: b)
  r.rejoue(b.len, byId)
var finLue: int64              ## fin du dernier enregistrement entier du journal relu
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
  var promises: Table[int64, tuple[gt, compte: string]]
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
          txs.del x; promises.del x
          r.rejoue(n, byId)
        of 'V': (r.i = 1; let x = r.rI; promises[x] = (r.rS, r.rS))         # transaction répartie : promise, sa décision suivra
        of 'A': (r.i = 1; let x = r.rI; txs.del x; promises.del x)
        else: r.rejoue(n, byId)
      at = d + n
      ok = at
  except IndexDefect, RangeDefect, KeyError, ValueError: bad(getCurrentExceptionMsg())
  finLue = ok
  for x, p in promises:                        # à l'abri avant que ce journal ne disparaisse
    var b = "suspens1"
    var data = ""
    for q in txs.getOrDefault(x): data.add lis(q.off, q.len.int)
    b.wS p.gt; b.wS p.compte; b.wS data
    let g = open(srv.cfg.dir / ("suspens-" & p.gt & ".tx"), fmWrite)
    try: (g.write b; sync(g, srv.cfg.fsync)) finally: g.close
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
  fixerLimite(cfg.bufferMb * 1048576)
  espace = nil
  pool.shared = newSpace(0)
  pageServeur = decrireColl(cfg.collation).page
  srv = Server(cfg: cfg, started: nowTicks(), nextId: 1000, nextSess: 50, cts: 1, collServeur: collDe(cfg.collation).c.deCol, secu: newSecu(true), verSecu: 1)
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
  majGarde()
  if cfg.dir != "":
    for f in walkFiles(cfg.dir / "suspens-*.tx"):
      try: (var r = Rd(s: readFile(f), i: 8); let gt = r.rS; srv.suspens[gt] = (r.rS, r.rS))
      except IndexDefect, RangeDefect: stderr.writeLine f, " est incomplet : ignoré."
    if fresh and srv.garde and finLue > 0 and fileExists(walPath(srv.walGen)):
      # ce point de contrôle peut ranger des lignes : BACKUP LOG doit le lire à la suite du journal, sans sa fin tronquée
      if getFileSize(walPath(srv.walGen)) > finLue: coupeFichier(walPath(srv.walGen), finLue)
      srv.wal = open(walPath(srv.walGen), fmAppend); srv.walSize = finLue
    if fresh or srv.walGen == 0: checkpoint()
    else: (srv.wal = open(walPath(srv.walGen), fmAppend); srv.walSize = getFileSize(srv.wal))
    if old: moveFile(oldWal(), oldWal() & ".importe")
