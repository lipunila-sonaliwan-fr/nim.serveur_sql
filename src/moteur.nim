# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Moteur d'exécution T-SQL : sessions, expressions, requêtes, instructions.
import licence, sources
import std/[bitops, cpuinfo, sequtils, tables, sets, strutils, math, hashes, algorithm, unicode, random, sysrand, json, monotimes, times, os, locks, base64]
from std/bitops import countSetBits
from std/math import nextPowerOfTwo
import arret, fuseaux, fils, valeurs, fonctions, analyse, base, hachage, chiffre, xquery, schemas, textes, geo, inverse, lignes, parquet, clienttds, tls, tdstypes, bak, binxml
from std/net import getFd
export lignes

include annulation
type
  StatNode* = ref object
    key*, op*, obj*, detail*, access*: string
    line*: int
    par*: int                 ## fils employés, au plus ; 0 : un seul
    execs*, read*, kept*, outp*, conv*, pages*, phys*: int
    ns*, cpu*: int64
    calls*: CountTable[string]
    kids*: seq[StatNode]
    tips*: seq[string]
    # pour les plans au format de SQL Server
    ent*: seq[StatNode]       ## opérateurs qui alimentent celui-ci
    cols*: seq[string]        ## colonnes rendues
    est*: float               ## lignes attendues ; 0 : inconnu
    large*, haute*: int       ## octets d'une ligne ; lignes gardées par TOP
    tbl*: Tbl
    ix*, haut*: string        ## index employé ; TOP appliqué au résultat
    ixGroupe*, lots*: bool    ## index groupé ; calcul par lots
  RCol* = object
    name*, alias*: string
    typ*: SqlType
    nullable*: bool
    u*, o*: int               ## unité FROM, rang d'origine
    ob*: int                  ## colonne rendue telle quelle : son rang dans tbl, plus un
    hidden*, lit*: bool       ## lit : texte sans collation propre (littéral, variable)
    tbl*: Tbl
    mq*: string               ## masque : « base|fonction » ; vide : aucun
    ident*: bool
  ClesJ* = ref object           ## ensemble d'entiers : tableau de bits s'ils sont serrés, sinon table
    mn*, mx*: int64
    bits*: seq[uint64]
    h*: HashSet[int64]
    tamis*: seq[uint64]         ## avec h : un bit par valeur possible, à peu près
  EnsJ* = ref object           ## valeurs rendues par la sous-requête d'un IN, exécutée une fois
    t*: SqlType
    vide*, nul*: bool
    rel*: Rel
    h*: HashSet[Key]
    j*: ClesJ                   ## les mêmes, si ce sont des entiers
  Precalc* = ref object        ## valeurs d'une sous-requête scalaire corrélée, pour toutes les clés extérieures
    sel*: Select
    t*: SqlType
    dehors*: seq[Expr]
    ix*: RIx
    cles*: seq[Row]
    vals*: seq[Value]
    defaut*: Value              ## clé sans ligne
  Rel* = ref object
    cols*: seq[RCol]
    rows*: Rows
    cv*: RootRef                ## les mêmes lignes rangées en colonnes (Cols), à la place de rows : ne sort pas de planGroup sans enLignes
    nd*: StatNode               ## opérateur qui a produit ces lignes, si elles sont mesurées
    est*: float                 ## lignes attendues, quand la requête n'est qu'estimée
    plus*: proc(z: RootRef): Rows       ## lignes pas encore cherchées : elles vont au puits z (un Puits), sinon elles sont rendues
  Scope* = ref object
    cols*: seq[RCol]
    parent*: Scope
    level*: int
    sures*: HashSet[string]       ## parmi les suivantes, celles qui ne sont jamais nulles
    slots*: Table[string, tuple[i: int, t: SqlType]]   ## expressions déjà calculées (agrégats, fenêtres, clés)
    grouped*: bool
    partiel*: bool                ## GROUPING SETS, ROLLUP, CUBE : une clé manque à certains groupes, elle peut donc être nulle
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
    cn*: int8                 ## collation : 0 cède (littéral, variable), 1 vient d'une colonne, 2 imposée par COLLATE
    niv*, col*: int           ## colonne nue : niveau et rang + 1 ; 0 sinon
    bx*: VarBox               ## variable nue
  VarBox* = ref object
    v*: Value
    t*: SqlType
    tbl*: Tbl
    cur*: Cursor
  LigneLue* = tuple[l: Row, k: string, r: int]      ## une ligne, sa clé dans l'index suivi, son numéro
  Cursor* = ref object
    sel*: Select
    rel*: Rel
    pos*: int
    open*: bool
    tbls*: seq[tuple[t: Tbl, alias: string, gen: int]]     ## tables modifiables par WHERE CURRENT OF ; leurs numéros de ligne finissent chaque ligne de rel
    lecture*: string          ## pourquoi ce curseur est en lecture seule ; vide : il ne l'est pas
    colsMaj*: seq[string]     ## FOR UPDATE OF
    voulu*: string            ## STATIC, KEYSET, DYNAMIC, FAST_FORWARD ; vide : au choix du serveur
    genre*: char              ## 'S' figé, 'K' les lignes de l'ouverture avec leurs valeurs actuelles, 'D' la table telle qu'elle est
    avantSeul*: bool          ## ne sait que FETCH NEXT
    saute*: bool              ## KEYSET par défaut d'index : une ligne supprimée est passée, comme le ferait DYNAMIC
    dt*: Tbl                  ## seule table de la requête
    dq*: Select               ## requête à refaire sur quelques lignes
    dix*: Index               ## index suivi ; nil : l'ordre des lignes
    dinv*, pur*: bool         ## parcouru à l'envers ; rien d'autre que cette table n'entre dans le résultat
    dgen*, dcols*, bord*: int      ## bord : -1 avant la première ligne, 1 après la dernière
    kDeb*, kFin*: string      ## position : clés de la première et de la dernière ligne lues
    rDeb*, rFin*: int
    tampon*: seq[LigneLue]    ## lues d'avance, la prochaine à la fin
    tVer*: int64
    tSuite*, tPas*: int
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
    evenement*: string        ## déclencheur DDL : ce que rend EVENTDATA()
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
    tablesDe*: seq[tuple[t: Tbl, nom: string]]      ## curseur de l'API : d'où viennent les colonnes, à dire au client
  ApiCur* = ref object           ## curseur ouvert par sp_cursoropen
    c*: Cursor
    nom*, alias*: string
    scroll*, cc*, deb*, nb*: int      ## deb : première ligne du tampon, -1 avant la première ; nb : lignes du tampon
    vif*: bool                 ## relit les lignes à chaque lecture
    buf*: seq[Row]
  Ident* = object             ## au nom de qui la session agit : un compte, ou (EXECUTE AS USER) un utilisateur d'une base
    login*, user*: string
    db*: Db
  Lien* = ref object            ## connexion d'une session à un serveur lié
    nom*, compte*: string
    c*: Client
    quand*: int64               ## version de sa définition
    compatible*, rpc*, sansDtc*, lecture*: bool
    engage*: bool               ## sa transaction est ouverte, avec la nôtre
    connu*, deux*, meme*: bool  ## capacités demandées ; sait valider en deux temps ; est ce serveur même
    unTemps*: bool              ## option 'one phase commit'
    metas*: Table[string, tuple[quand: MonoTime, cols: seq[RCol]]]
  Sess* = ref object
    muet*: bool                    ## session interne d'une restauration : rien dans le journal
    marque*: string                ## BEGIN TRANSACTION … WITH MARK : son nom, gardé dans le journal
    liens*: Table[string, Lien]
    lusLies*: Table[string, Rel]   ## résultats d'OPENQUERY pendant l'instruction
    id*: int
    db*: Db
    auVus*: HashSet[string]     ## accès déjà audités pendant l'instruction
    engages*: seq[string]       ## serveurs liés entrés dans la transaction
    repartie*: bool             ## BEGIN DISTRIBUTED TRANSACTION
    gtrid*: string              ## identifiant de la transaction répartie, entre la promesse des engagés et la validation locale
    prepare*: string            ## ... de celle que cette session a promise à un coordinateur
    instr*: Stmt                ## instruction en cours d'exécution
    auMuet*: bool               ## écriture d'un audit en cours : rien d'autre ne s'audite
    adresse*: string            ## celle du client
    user*, host*, app*: string  ## user : compte de la connexion, qu'EXECUTE AS ne change pas
    ident*: Ident
    pileId*: seq[Ident]         ## identités à retrouver par REVERT ; celles sous basId appartiennent à l'appelant
    basId*, verDroits*, tacite*: int
    ctxs*: Table[int, tuple[ok: bool, uid: int, roles: HashSet[int]]]
    attenteUs*: int64           ## temps passé à attendre des verrous depuis l'ouverture
    evts*: string                         ## transactions ouvertes (B), validées (C), annulées (R) depuis la dernière réponse : le pilote doit l'apprendre
    guillemets*: bool                     ## SET QUOTED_IDENTIFIER OFF
    langue0*: string                      ## langue demandée à la connexion
    origines*: bool                       ## SET NO_BROWSETABLE ON : dire au client de quelle table vient chaque colonne (SqlDataAdapter)
    graine*: tuple[a, b: int64]           ## état de RAND pour la session
    ctxSess*: Table[string, tuple[v: Value, fige: bool]]      ## sp_set_session_context
    masques*: bool              ## la session a déjà rencontré une colonne masquée
    toutPuissant*: bool         ## sysadmin
    cibleOk*: Tbl               ## table déjà autorisée à travers une vue
    frame*: Frame
    tran*: int
    doomed*: bool
    undo*: UndoLog
    wal*: string                ## fin du journal de la transaction, pas encore écrite
    walBase*, txId*: int64      ## octets déjà écrits ; numéro dans le journal, 0 tant que tout est en mémoire
    walKo*: bool                ## le journal n'a pas pu être corrigé : validation impossible
    imgs*: seq[tuple[t: Tbl, r: Rows]]      ## images d'avant des lignes verrouillées une à une, table par table
    appPris*: bool              ## a demandé un verrou d'application
    aTenir*: Besoins            ## tables de la prochaine instruction partagée
    analyses*: HashSet[string]  ## tables, déclencheurs et procédures déjà suivis pour la remplir
    enModule*, toutX*: bool     ## suit le corps d'un déclencheur ; toute lecture demande la table pour soi
    seqs*: seq[tuple[d: Db, o: Obj]]      ## séquences avancées, à écrire avec la validation
    suites*: seq[tuple[t: Tbl, ev: string, ins, del: Rows, cols: seq[string]]]      ## lignes touchées par cascade : leurs déclencheurs partiront à la fin
    sonde*: bool                                   ## statsOn ne sert qu'à l'historique des plans : l'arbre peut compter plusieurs passages
    tranche*: tuple[a, b: int, vue: bool]           ## le prochain parcours complet se limite à ces lignes ; vue : il en a tenu compte
    trancheT*: Tbl              ## la table découpée
    reperes*: tuple[t: Tbl, p: int]       ## lignes repérées d'avance : celles que d'autres ont changées depuis sont dans t.journal, à partir de p
    apiEnCours*: bool           ## appel d'une procédure de curseur : ce qu'elle lit n'est pas connu d'avance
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
    interne*: bool              ## session de l'agent : ses requêtes ne vont pas dans l'historique
    estime*: bool               ## plan sans exécution : les accès sont choisis, rien n'est lu
    planMontre*, planVrai*: char        ## SHOWPLAN_XML 'X', _TEXT 'T', _ALL 'A' ; STATISTICS XML 'X', PROFILE 'A' ; '\0' : non
    dernierNd*: StatNode        ## opérateur qui a rendu les dernières lignes
    cpuUs*, dureeUs*: int64     ## depuis la connexion
    prevu*: float               ## lignes attendues de la prochaine jointure
    differe*: bool              ## la requête agrège : la dernière lecture peut attendre de savoir où verser ses lignes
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
    optVue*: tuple[t: Tbl, al: string, e: Expr]      ## vue WITH CHECK OPTION à travers laquelle on écrit : sa table, son alias, sa condition
    ioLog*: OrderedTable[string, tuple[scans, reads, phys: int]]
    login*: int64
    lastSql*: string
    status*: string
    reset*: bool
    rendu*: tuple[v: Value, t: SqlType]    ## valeur rendue par EXEC fonction
    devine: TableRef[string, SqlType]       ## types déduits des paramètres non déclarés (sp_describe_undeclared_parameters)
    prepared*: Table[int, tuple[params, sql: string]]
    nextPrep*, nextApi*: int
    apis*: Table[int, ApiCur]
    prepCur*: Table[int, tuple[scroll, cc: int]]
    lineNo*: int
    tick*: int
    dry*: int
    ridTbl*: Tbl
    tvfQ*: Select               ## fonction en ligne : requête déjà filtrée, pour le prochain appel
    ridAlias*: string
    filtres*: seq[ClesJ]       ## clés déjà réunies d'une jointure, qui filtrent la lecture de la source suivante
    attente*, tours*: int      ## numéro de l'attente d'un verrou en cours, et nombre de fois où le blocage a été constaté
    cycle*: seq[tuple[id, attente, tours: int]]      ## cycle d'attentes aperçu, à confirmer
    ensembles*: seq[EnsJ]
    precalc*: seq[Precalc]
    nomsOn*: seq[tuple[src: Src, hors, sur: HashSet[string]]]      ## jointures externes de la requête : noms cités ailleurs que dans leur ON, et dans leur ON
    sansVoisines*: bool         ## la recherche des plus proches est déjà en cours
    sansSpeciaux*: bool         ## les index de vecteurs, de formes et de JSON sont ignorés (essais)
    sansControle*: bool         ## import en masse : CHECK et clés étrangères ne sont pas contrôlées
    stricte*: bool              ## … et seulement celles-là, même si d'autres changent
    candidats*: tuple[t: Tbl, l: seq[int32], acces: string]        ## prochain parcours de t : lignes à visiter, trouvées par un index inversé
    ridsCur*: seq[tuple[t: Tbl, alias: string]]       ## ouverture d'un curseur : tables dont il faut garder le numéro de ligne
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
    chiffre*: string          ## protocole et algorithme TLS de la connexion ; vide : en clair
    xdocs*: seq[int]          ## documents retenus par .nodes() pendant l'instruction
    ddl*: bool                ## la transaction en cours a créé ou supprimé des objets

var sessions*: seq[Sess]
var verrousApp*: Table[string, seq[tuple[who: int, m: LkMode, tran: bool]]]        ## sp_getapplock ; moteur exclusif requis
const CompatApp: array[LkMode, set[LkMode]] = [{lkIS, lkIX, lkS, lkU}, {lkIS, lkIX}, {lkIS, lkS, lkU}, {lkIS, lkS}, {}, {}]
proc rendreApp(s: Sess, tout: bool) =
  ## fin de transaction, ou de session (tout) : rend les verrous d'application
  var vides: seq[string]
  for k, l in verrousApp.mpairs:
    for i in countdown(l.high, 0): (if l[i].who == s.id and (tout or l[i].tran): l.delete i)
    if l.len == 0: vides.add k
  for k in vides: verrousApp.del k
var portail*: int             ## session qui attend qu'aucune transaction ne soit ouverte ; 0 : aucune

method meta*(k: Sink, cols: seq[RCol]) {.base.} = discard
method row*(k: Sink, r: Row) {.base.} = discard
method done*(k: Sink, count: int, cmd: int) {.base.} = discard
method info*(k: Sink, num, state, sev: int, msg: string, line: int, prc: string) {.base.} = discard
method flushOut*(k: Sink) {.base.} = discard
method direct*(k: Sink): bool {.base.} = false          ## ce puits envoie-t-il les lignes au client à mesure ?
method enAttente*(k: Sink): int {.base.} = 0            ## octets prêts et pas encore envoyés
method pousser*(k: Sink, tout: bool) {.base.} = discard             ## les envoie ; ne demande pas à tenir le moteur
method env*(k: Sink, what: int, a, b: string) {.base.} = discard

proc execSelect*(s: Sess, q: Select, parent: Scope, c: Ctx, top = false, enCols = false): Rel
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
type CapSuivi* = ref object of CapSink       ## garde les résultats, mais laisse passer les messages et les erreurs
  suite*: Sink
method info*(k: CapSuivi, num, state, sev: int, msg: string, line: int, prc: string) = k.suite.info(num, state, sev, msg, line, prc)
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
proc ouvrirMasse(s: Sess, src: Src): Rel
proc treeRel*(s: Sess, root: StatNode): Rel
proc adviceRel*(s: Sess, root: StatNode): Rel
proc texteDe(s: Sess, h: Value): Rel
proc mkRel(spec: string): Rel
proc sN(x: string): Value
proc sendTree*(s: Sess)
proc dbgStep(s: Sess, st: Stmt, again = false)
proc dbgError(s: Sess, e: SqlErr, st: Stmt)
proc dbgTrace(s: Sess, st: Stmt, depth: int, read0: int, t0: MonoTime, w0: int64)
proc debugProc(s: Sess, nm: string, a: proc(i: int, n: string): string): int
proc sysProc(s: Sess, nm: string, args: seq[tuple[name: string, v: Value, t: SqlType, box: VarBox]]): int
proc describe(s: Sess, q: Select, sc: Scope): seq[RCol]
proc deviner(s: Sess, e: Expr, sc: Scope)
proc decrire(s: Sess, tsql, declares: string, fonction: bool): Rel
proc userType(s: Sess, p: seq[string]): SqlType
proc partNo*(o: Obj, v: Value): int
proc sysTypeId*(t: Tid): int
proc fmtMsg(f: string, a: seq[Value]): string
proc callProc*(s: Sess, name: seq[string], args: seq[tuple[name: string, v: Value, t: SqlType, box: VarBox]]): int

proc schemaDefaut(s: Sess, d: Db): string
proc nomBase(s: Sess, st: Stmt): string
proc evalK*(s: Sess, e: Expr): Value
proc geoMethode(s: Sess, e: Expr, sc: Scope, a: CE): CE
proc geoStatique(s: Sess, e: Expr, sc: Scope): CE
proc geoAgrege(l: seq[ref string], quoi: string, geog: bool): Value
proc fonctionVecteur(s: Sess, n: string, a: seq[CE]): CE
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
proc estDistant(nm: seq[string]): bool = nm.len == 4 and nm[0] != "" and not ciEq(nm[0], srv.cfg.serverName)
proc exigeOuverte*(d: Db) =
  ## une base en cours de restauration n'est ouverte à personne
  if d.restaure != "": raise err(927, "Database '" & d.name & "' cannot be opened. It is " & (if d.restaure == "!": "marked SUSPECT by an interrupted restore." else: "in the middle of a restore."), 14, 2)
proc resolveBrut*(s: Sess, nm: seq[string]): tuple[db: Db, schema, name: string] =
  if nm.estDistant:
    if okey("$srv", nm[0]) notin srv.dbs["master"].objs: raise err(7202, "Could not find server '" & nm[0] & "' in sys.servers. Verify that the correct server name was specified. If necessary, execute the stored procedure sp_addlinkedserver to add the server to sys.servers.")
    raise err(117, "L'objet distant « " & nm.join(".") & " » ne convient pas ici : seulement dans SELECT, INSERT, UPDATE, DELETE et EXEC.")
  result.db = s.db
  result.schema = ""
  result.name = nm[^1]
  if nm.len >= 2: result.schema = nm[^2]
  if nm.len >= 3 and nm[^3] != "":
    result.db = findDb(nm[^3])
    if result.db == nil: raise err(911, "Database '" & nm[^3] & "' does not exist. Make sure that the name is entered correctly.")
    result.db.exigeOuverte
proc chercher(s: Sess, r: tuple[db: Db, schema, name: string]): Obj =
  if r.schema != "": return r.db.objs.getOrDefault(okey(r.schema, r.name))
  if s.frame != nil and s.frame.obj != nil:
    let o = r.db.objs.getOrDefault(okey(s.frame.obj.schema, r.name))
    if o != nil: return o
  let sd = s.schemaDefaut(r.db)
  if sd != "dbo":
    let o = r.db.objs.getOrDefault(okey(sd, r.name))
    if o != nil: return o
  r.db.objs.getOrDefault(okey("dbo", r.name))
proc nomTemp*(s: Sess, nm: string): string = (if nm.startsWith("##"): nm else: nm & "___" & toHex(s.id, 8))      ## procédure #temporaire : un nom par session
proc findObjBrut*(s: Sess, nm: seq[string]): Obj = (if nm.estDistant: nil else: s.chercher(s.resolveBrut(nm)))     ## le synonyme lui-même, non ce qu'il désigne
proc resolve*(s: Sess, nm: seq[string]): tuple[db: Db, schema, name: string] =
  ## base, schéma et nom ; un synonyme est remplacé par l'objet qu'il désigne
  result = s.resolveBrut(nm)
  if not avecSyn or nm[^1].startsWith("#"): return
  let o = s.chercher(result)
  if o == nil or o.k != oSyn: return
  let c = o.chemin
  if c.estDistant: raise err(117, "Le synonyme « " & o.name & " » désigne un objet distant : il ne convient pas ici, seulement dans SELECT, INSERT, UPDATE, DELETE et EXEC.")
  result.name = c[^1]
  result.schema = (if c.len >= 2 and c[^2] != "": c[^2] else: o.schema)
  if c.len >= 3 and c[^3] != "":
    result.db = findDb(c[^3])
    if result.db == nil: raise err(5313, "Synonym '" & o.schema & "." & o.name & "' refers to an invalid object.")
    result.db.exigeOuverte
  if lc(result.schema) in ["sys", "information_schema"]: return
  let v = s.chercher(result)
  if v == nil: raise err(5313, "Synonym '" & o.schema & "." & o.name & "' refers to an invalid object.")
  if v.k == oSyn: raise err(470, "The synonym \"" & o.schema & "." & o.name & "\" referenced synonym \"" & v.schema & "." & v.name & "\". Synonym chaining is not allowed.")
proc distant*(s: Sess, nm: seq[string]): seq[string] =
  ## les quatre éléments d'un nom distant, écrit tel quel ou par un synonyme ; vide si l'objet est d'ici
  if nm.len == 0 or nm[^1].startsWith("#") or nm[^1].startsWith("@"): return
  if nm.estDistant: return nm
  if avecSyn and nm.len < 4:
    let o = (try: s.findObjBrut(nm) except SqlErr: nil)
    if o != nil and o.k == oSyn and o.chemin.estDistant: return o.chemin
proc findObj*(s: Sess, nm: seq[string]): Obj = (if (nm.len == 4 or avecSyn) and s.distant(nm).len > 0: nil else: s.chercher(s.resolve(nm)))
proc findTbl*(s: Sess, nm: seq[string]): Tbl =
  if nm[^1].startsWith("#"): return s.findTemp(nm[^1])
  let o = s.findObj(nm)
  if o != nil and o.k == oTable: o.tbl else: nil
proc findVar*(s: Sess, n: string): VarBox =
  if s.frame != nil and n in s.frame.vars: return s.frame.vars[n]
  raise err(137, "Must declare the scalar variable \"" & n & "\".", 15, 2)

const SchColl = "$xsd"
proc inverse(s: Sess, t: Tbl, cols: seq[int]): InvIx
proc texteIndexe(v: Value, t: SqlType): string
proc possiblesFt(x: InvIx, f: FtF, champs: seq[int]): Possibles
proc possiblesTermes(x: InvIx, l: seq[FtF], champs: seq[int]): seq[int32]
proc colonnesFt(t: Tbl): seq[int]
proc languesFt(t: Tbl, cols: seq[int], dite: string): seq[Langue]
proc chercherLuc(s: Sess, nom: seq[string], q: string, note: bool): Rel
var InstanceId*: string        ## tiré à chaque démarrage : deux liens au même serveur se reconnaissent
block:
  var b: array[16, byte]
  discard urandom(b)
  for x in b: InstanceId.add toHex(x.int, 2)
proc auditerAcces(s: Sess, perm: string, d: Db, o: Obj, ok: bool)
proc auditActif*(): bool {.inline.}
proc relAudit(): Rel
proc objType(o: Obj): (string, string)
proc lireFichiersAudit(s: Sess, motif: string): Rel
proc rename(r: Rel, alias: string, cols: seq[string], u: int, shared = false): Rel
include droits
include blocages
include verrous
include expressions
include objets
const Constats = ["sp_atlas_verrous", "sp_atlas_transactions", "sp_atlas_temporaires", "sp_lock"]       ## état du serveur : répondent sans attendre
include paralleles
include speciaux
proc planDeTexte(s: Sess, texte: string, base: string): Value
include requetes
include partage
include sauvegarde
include masse
include historique
proc planReel(s: Sess, st: Stmt, nd: StatNode)
proc ordreAgent(s: Sess, quoi, job: string, etape: int): int
proc prochainsAgent(s: Sess, id, nombre, depuis: string)
proc montrerPlan(s: Sess, l: seq[Stmt])
include instructions
include plans
include agent
include importbak
include catalogue
include systeme
include pilotes
include conseils
include debogueur
