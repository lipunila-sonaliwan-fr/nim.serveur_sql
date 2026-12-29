# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- verrous de lignes, d'intervalles et de tables ; versions de lignes ----
# Une table n'est modifiée que par une session à la fois, sans aucun lecteur ; des tables différentes le sont ensemble (coeurs.nim). Un verrou sert donc entre deux instructions, ou pendant une
# attente. Principe d'une lecture : on cherche d'abord les conflits, on attend s'il y en a (en rendant le
# moteur), puis on lit tout d'un trait. Un lecteur n'attend une ligne modifiée par autrui que si son image
# d'avant ou son image actuelle satisfait ses prédicats.
const
  Conflits: array[LkMode, set[LkMode]] = [
    {lkX, lkSch},                                # IS
    {lkS, lkU, lkX, lkSch},                      # IX
    {lkIX, lkX, lkSch},                          # S
    {lkIX, lkU, lkX, lkSch},                     # U
    {lkIS, lkIX, lkS, lkU, lkX, lkSch},          # X
    {lkIS, lkIX, lkS, lkU, lkX, lkSch}]          # Sch-M
  Couvre: array[LkMode, set[LkMode]] = [
    {lkIS}, {lkIS, lkIX}, {lkIS, lkS}, {lkIS, lkS, lkU}, {lkIS, lkIX, lkS, lkU, lkX}, {lkIS, lkIX, lkS, lkU, lkX, lkSch}]
type
  LecK = enum lecLibre, lecSale, lecValide, lecVersion, lecRepet, lecSerie
  Lecture = object
    k: LecK
    m: LkMode                    ## verrou de ligne demandé : S, U ou X
    tenu, saute, presse: bool    ## gardé jusqu'à la fin de la transaction ; READPAST ; NOWAIT
    tab: set[LkMode]             ## verrou de table imposé par TABLOCK, TABLOCKX
    ts: int64                    ## lecture versionnée : état à cet instant

proc prive*(t: Tbl): bool {.inline.} = t.isVar or t.isTemp and not t.glob     ## table visible d'une seule session
proc dbOf(t: Tbl): Db =
  if t.db == nil and mode == mPartage: (for d in srv.dbs.values: (for o in d.objs.values: (if o.tbl == t: return d)))
  elif t.db == nil:
    for d in srv.dbs.values: (for o in d.objs.values: (if o.tbl == t: (t.db = d; return d)))
  t.db
proc versioned(t: Tbl): bool =
  if not srv.versions: return false
  let d = t.dbOf
  d != nil and (d.rcsi or d.snap)
proc mine(t: Tbl, id: int): set[LkMode] = (for l in t.tl: (if l.who == id: return l.m))
proc autres(t: Tbl, id: int): bool =
  ## une autre session a des modifications en cours : elle tient alors au moins IX jusqu'à la fin de sa transaction
  for l in t.tl: (if l.who != id and l.m * {lkIX, lkX, lkSch} != {}: return true)
proc tblBlk(t: Tbl, who: int, m: LkMode): int =
  for l in t.tl: (if l.who != who and l.m * Conflits[m] != {}: return l.who)
proc rowBlk(t: Tbl, r: int, who: int, m: LkMode): int =
  if t.rl.len == 0: return 0
  t.rl.withValue(r.int32, l):
    if l.x != 0 and l.x != who and (l.xm or m in {lkU, lkX}): return l.x
    if m == lkX: (for q in l.s: (if q != who: return q))

var attentes = 0                ## numéro de la dernière attente ; vTx
proc deadlock(s: Sess) =
  ## cycle d'attentes : la session de moindre priorité, puis la moins engagée, est sacrifiée
  var cyc = @[s]
  var w = srv.waits.getOrDefault(s.id, 0)
  for _ in 0 .. 60:
    if w == 0: return
    if w == s.id: break
    var q: Sess
    for x in sessions: (if x.id == w: q = x)
    if q == nil or q in cyc: return
    cyc.add q
    w = srv.waits.getOrDefault(w, 0)
  if w != s.id: (s.cycle = @[]; return)
  # chacun ne corrige sa note qu'à son réveil : un cycle fait de notes périmées n'est pas un interblocage. Il est réel si tous ses membres,
  # restés dans la même attente, ont constaté de nouveau qu'ils sont bloqués : aucun n'a pu rendre ou prendre un verrou entre-temps
  let vu = cyc.mapIt((id: it.id, attente: it.attente, tours: it.tours))
  if s.cycle.len != vu.len or (0 ..< vu.len).anyIt(vu[it].id != s.cycle[it].id or vu[it].attente != s.cycle[it].attente): (s.cycle = vu; return)
  if (0 ..< vu.len).anyIt(vu[it].tours <= s.cycle[it].tours): return
  s.cycle = @[]
  var v = cyc[0]
  for x in cyc: (if x.victim: return)
  for x in cyc: (if (x.prio, x.undo.len) < (v.prio, v.undo.len): v = x)
  v.victim = true
  inc srv.deadlocks
proc attendre(s: Sess, t: Tbl, row: int, m: LkMode, blk: proc(): int, presse = false): bool {.discardable.} =
  ## attend que blk renvoie 0 (aucune session bloquante) ; vrai s'il a fallu attendre
  var b = blk()
  if b == 0: return false
  result = true
  let t0 = getMonoTime()
  let lim = if presse: 0 else: s.lockTimeout
  let was = s.status
  s.status = "suspended"; s.waitOn = (t, row, m); s.waitT0 = t0
  atomicInc srv.activeTx               # pas de point de contrôle pendant une instruction suspendue
  atomicInc srv.lockWaits
  try:
    while b != 0:
      withLock vTx:                    # la liste des attentes est commune
        if srv.waits.getOrDefault(s.id, 0) == 0: (inc attentes; s.attente = attentes; s.tours = 0; s.cycle = @[])
        srv.waits[s.id] = b
        inc s.tours
        if not s.victim: s.deadlock
      if s.victim:
        s.victim = false; s.doomed = s.tran > 0
        raise err(1205, "Transaction (Process ID " & $s.id & ") was deadlocked on lock resources with another process and has been chosen as the deadlock victim. Rerun the transaction.", 13, 51)
      if lim >= 0 and (getMonoTime() - t0).inMilliseconds >= lim: raise err(1222, "Lock request time out period exceeded.", 16, 51)
      if s.poll != nil and s.poll(): (s.cancel = true; raise err(0, "Annulé par le client", 11))
      if s.cancelReq: s.arret
      s.dormir(2)
      b = blk()
  finally:
    withLock vTx: srv.waits.del s.id
    s.waitOn = (nil, -1, m)
    s.status = was
    atomicDec srv.activeTx
    discard atomicAddFetch(addr srv.lockMs, (getMonoTime() - t0).inMilliseconds, ATOMIC_RELAXED)
    s.attenteUs += (getMonoTime() - t0).inMicroseconds

proc note(s: Sess, t: Tbl) = (if t notin s.tbls: s.tbls.add t)
proc tblGrant(s: Sess, t: Tbl, m: LkMode) =
  s.note t
  for l in t.tl.mitems: (if l.who == s.id: (l.m.incl m; return))
  t.tl.add TblLk(who: s.id, m: {m})
var sauvegardes = 0             ## sauvegardes qui attendent leurs verrous
proc lockTbl*(s: Sess, t: Tbl, m: LkMode, presse = false) =
  if t.prive: return
  if mode == mPartage and not t.acces.tient(true):
    # l'analyse de l'instruction n'avait pas prévu cette table : le moteur entier, par prudence
    when defined(verif):
      let i = s.instr
      stderr.writeLine "NON PREVUE ", t.fullName, " ", m, " ", (if i != nil: i.src[][i.pos ..< min(i.fin, i.src[].len)] else: "")
      quit 9
    monter()
  for h in t.mine(s.id): (if m in Couvre[h]: return)
  if atomicLoadN(addr sauvegardes, ATOMIC_RELAXED) > 0 and s.tbls.len == 0:
    # une sauvegarde attend son tour : qui ne tient encore rien la laisse passer, donc personne ne peut la croiser
    let d = t.dbOf
    if d != nil: s.attendre(t, -1, m, proc(): int = (if d.sauve == s.id: 0 else: d.sauve), presse)
  s.attendre(t, -1, m, proc(): int = t.tblBlk(s.id, m), presse)
  s.tblGrant(t, m)
proc lockX*(s: Sess, t: Tbl) = s.lockTbl(t, lkSch)          ## modification de structure : personne d'autre, même en lecture sale
proc allMine(t: Tbl, id: int): bool = t.tl.len > 0 and t.mine(id) * {lkX, lkSch} != {}

proc escalade(s: Sess, t: Tbl, m: LkMode) =
  ## trop de verrous de lignes : un verrou de table les remplace, si personne d'autre n'est sur la table
  if t.tblBlk(s.id, m) != 0: return
  for l in t.rl.values:
    if l.x != 0 and l.x != s.id: return
    if m == lkX: (for q in l.s: (if q != s.id: return))
  s.tblGrant(t, m)
  atomicInc srv.escalades
  if m == lkX:
    t.rl.clear; t.nlk.clear
    if t.versioned:                    # les images passent dans un ensemble évinçable
      if t.mass == nil: t.mass = images()
      t.mass.who = s.id
      for r, g in t.chg: (if g.who == s.id: t.mass.put(r, g.ix >= 0, (if g.ix >= 0: g.im.lire(g.ix) else: @[])))
      t.chg.clear; t.nOld = 0
    else:                              # les images d'avant ne servent plus : la table entière est bloquée
      t.chg.clear; t.nOld = 0; t.noImg = s.id
  else:
    var ks: seq[int32]
    for r, l in t.rl.mpairs:
      let i = l.s.find(s.id.int32)
      if i >= 0: l.s.delete i
      if l.x == 0 and l.s.len == 0: ks.add r
    for r in ks: t.rl.del r
    t.nlk.del s.id
proc rowGrant(s: Sess, t: Tbl, r: int, m: LkMode) =
  let id = s.id.int32
  var fresh = false
  let l = addr t.rl.mgetOrPut(r.int32, RowLk())
  if m == lkS:
    if l.x == id or id in l.s: return
    l.s.add id; fresh = true
  else:
    fresh = l.x != id
    l.x = id
    if m == lkX: l.xm = true
  if fresh:
    s.note t
    s.rowLks.add (t, r.int32)
    let n = t.nlk.getOrDefault(s.id) + 1
    t.nlk[s.id] = n
    let e = srv.cfg.escal
    if e > 0 and n >= e and (n - e) mod 1250 == 0: s.escalade(t, (if m == lkS: lkS else: lkX))
proc lockRow(s: Sess, t: Tbl, r: int, m: LkMode, presse = false): bool {.discardable.} =
  ## verrou de ligne ; vrai s'il a fallu attendre
  if t.prive or t.allMine(s.id): return
  result = s.attendre(t, r, m, proc(): int = t.rowBlk(r, s.id, m), presse)
  s.rowGrant(t, r, m)
proc before(s: Sess, t: Tbl, r: int, isNew: bool) =
  ## garde l'image de la ligne avant sa première modification par cette transaction
  if t.prive: return
  if t.allMine(s.id) and not t.versioned: (t.noImg = s.id; return)
  if t.allMine(s.id):
    if t.mass == nil: (t.mass = images(); t.mass.who = s.id)
    if t.mass.quoi(r) == 0 and r.int32 notin t.chg: t.mass.put(r, not isNew, (if isNew: @[] else: t.getRow(r)))
    return
  if r.int32 in t.chg: return
  var g = Chg(who: s.id.int32, ix: -1)
  if not isNew:
    # les lecteurs de cette table liront ces images : elles ne se mêlent pas à celles d'une autre
    var k = -1
    for i, x in s.imgs: (if x.t == t: k = i)
    dans(pool.shared):
      if k < 0: (k = s.imgs.len; s.imgs.add (t, newRows()))
      s.imgs[k].r.add t.getRow(r)
    g.im = s.imgs[k].r; g.ix = int32(g.im.len - 1)
    inc t.nOld
  t.chg[r.int32] = g
  s.chgs.add (t, r.int32)
  s.note t

proc oldestSnap(s: Sess): int64 =
  result = high(int64)
  for x in sessions:
    if x == s: continue
    for v in [atomicLoadN(addr x.snapTs, ATOMIC_RELAXED), atomicLoadN(addr x.stTs, ATOMIC_RELAXED)]: (if v > 0: result = min(result, v))
proc calme(t: Tbl) = (if t.chg.len == 0 and t.vers.len == 0 and t.mass == nil and t.anc.len == 0: (t.vDel = false; t.vCols = @[]))
proc purge(s: Sess) =
  ## versions que plus aucune lecture ne peut demander
  if srv.verTbls.len == 0: return
  let mn = s.oldestSnap
  if mode == mPartage:
    # seulement dans les tables que cette session tient ; les autres attendent leur tour
    for i in countdown(srv.verTbls.high, 0):
      let t = srv.verTbls[i]
      if not t.acces.tient(true): continue
      if mn == high(int64):
        for l in t.vers.values: srv.nVers -= l.len
        t.vers.clear
        for m in t.anc: m.jeter
        t.anc = @[]; t.calme
        srv.verTbls.delete i
      else: (while t.anc.len > 0 and t.anc[0].ts <= mn: (t.anc[0].jeter; t.anc.delete 0))
    return
  if mn == high(int64):
    for t in srv.verTbls:
      t.vers.clear
      for m in t.anc: m.jeter
      t.anc = @[]; t.calme
    srv.verTbls = @[]; srv.nVers = 0
    return
  for t in srv.verTbls: (while t.anc.len > 0 and t.anc[0].ts <= mn: (t.anc[0].jeter; t.anc.delete 0))
  if srv.nVers < srv.nextPurge: return
  var n = 0
  for t in srv.verTbls:
    var ks: seq[int32]
    for r, l in t.vers.mpairs:
      var i = 0
      while i < l.len and l[i].ts <= mn: inc i
      if i > 0: l = l[i .. ^1]
      if l.len == 0: ks.add r else: n += l.len
    for r in ks: t.vers.del r
  srv.nVers = n; srv.nextPurge = 2 * n + 1000
proc tientTout(s: Sess): bool =
  ## toutes les tables où cette session a des verrous sont-elles à elle en ce moment ?
  for t in s.tbls: (if not t.acces.tient(true): return false)
  for (t, r) in s.chgs: (if not t.acces.tient(true): return false)
  for (t, r) in s.rowLks: (if not t.acces.tient(true): return false)
  true
proc unlock(s: Sess, commit = false) =
  if s.appPris and s.tran == 0:
    if mode == mPartage:
      exclusif: s.rendreApp(false)
    else: s.rendreApp(false)
  if mode == mPartage:
    if s.tbls.len + s.chgs.len + s.rowLks.len == 0: (atomicStoreN(addr s.snapTs, 0, ATOMIC_RELAXED); return)       # une lecture n'a rien à rendre
    if not s.tientTout:
      exclusif: s.unlock(commit)
      return
  acquire(vTx)
  defer: release(vTx)
  if commit and srv.versions and (s.chgs.len > 0 or s.tbls.len > 0): inc srv.cts
  let utile = commit and srv.versions and s.oldestSnap != high(int64)      # quelqu'un peut-il encore demander l'état d'avant ?
  for (t, r) in s.chgs:
    var g: Chg
    if not t.chg.pop(r, g): continue
    if g.who != s.id: (t.chg[r] = g; continue)
    if g.ix >= 0: dec t.nOld
    if utile and t.versioned:
      t.vers.mgetOrPut(r, @[]).add Vers(ts: srv.cts, ix: g.ix, im: g.im)
      inc srv.nVers
      if t notin srv.verTbls: srv.verTbls.add t
  s.chgs = @[]
  s.imgs = @[]
  for (t, r) in s.rowLks:
    var vide = false
    t.rl.withValue(r, l):
      if l.x == s.id.int32: (l.x = 0; l.xm = false)
      let i = l.s.find(s.id.int32)
      if i >= 0: l.s.delete i
      vide = l.x == 0 and l.s.len == 0
    if vide: t.rl.del r
  s.rowLks = @[]
  for t in s.tbls:
    for i in countdown(t.tl.len - 1, 0): (if t.tl[i].who == s.id: t.tl.delete i)
    for i in countdown(t.rg.len - 1, 0): (if t.rg[i].who == s.id: t.rg.delete i)
    t.nlk.del s.id
    if t.noImg == s.id: t.noImg = 0
    if t.mass != nil and t.mass.who == s.id:
      if utile: (t.mass.ts = srv.cts; t.anc.add t.mass; (if t notin srv.verTbls: srv.verTbls.add t))
      else: t.mass.jeter
      t.mass = nil
    t.calme
  s.tbls = @[]
  atomicStoreN(addr s.snapTs, 0, ATOMIC_RELAXED)
  s.purge
proc endStmt(s: Sess) =
  ## fin d'instruction : les verrous U posés pour chercher des lignes, sans suite, sont rendus
  if s.tmpU.len > 0 and s.inExpr == 0:
    proc rendreU() =
      for (t, r) in s.tmpU:
        var vide = false
        t.rl.withValue(r, l):
          if l.x == s.id.int32 and not l.xm:
            l.x = 0
            t.nlk[s.id] = t.nlk.getOrDefault(s.id) - 1
            vide = l.s.len == 0
        if vide: t.rl.del r
    if s.tmpU.allIt(it.t.acces.tient(true)): rendreU()
    else:
      exclusif: rendreU()
    s.tmpU = @[]
  if s.tran == 0 and s.inExpr == 0 and s.inStmt == 0:
    if s.seqs.len > 0:                  # SELECT NEXT VALUE FOR, ou transaction annulée : la séquence, elle, a avancé
      var b: string
      acquire(vSeq)
      try:
        for (d, o) in s.seqs: b.wObj(d, o)
        s.seqs = @[]
        writeWal(b, sur = false)
      finally: release(vSeq)
    if s.tbls.len > 0: s.unlock

# ---------------------------------------------------------------- mode de lecture
proc snapshotTs(s: Sess): int64 =
  if s.tran == 0: return s.stTs
  if s.snapTs == 0:
    withLock vTx: atomicStoreN(addr s.snapTs, srv.cts, ATOMIC_RELAXED)
  s.snapTs
proc instant(s: Sess): int64 =
  ## numéro de la dernière validation, pour l'instruction qui commence
  if s.inExpr > 0 and s.stTs > 0: return s.stTs          # une fonction voit la même chose que la requête qui l'appelle
  withLock vTx:
    result = srv.cts
    atomicStoreN(addr s.stTs, result, ATOMIC_RELAXED)
proc lecture(s: Sess, t: Tbl, hints: seq[string], cible: bool): Lecture =
  if t.prive or t.isView: return Lecture(k: lecLibre)
  let d = t.dbOf
  result = Lecture(k: lecValide, m: lkS)
  case s.isolation
  of "READ UNCOMMITTED": result.k = lecSale
  of "REPEATABLE READ": result.k = lecRepet
  of "SERIALIZABLE": result.k = lecSerie
  of "SNAPSHOT":
    if d == nil or not d.snap:
      if not t.memOpt: raise err(3952, "Snapshot isolation transaction failed accessing database '" & (if d == nil: "" else: d.name) & "' because snapshot isolation is not allowed in this database. Use ALTER DATABASE to allow snapshot isolation.")
    else:
      if s.tran > 0 and s.tranIso != "SNAPSHOT": raise err(3951, "Transaction failed in database '" & d.name & "' because the statement was run under snapshot isolation but the transaction did not start in snapshot isolation. You cannot change the isolation level of the transaction to snapshot after the transaction has started unless the transaction was originally started under snapshot isolation level.")
      result.k = lecVersion; result.ts = s.snapshotTs
  else: discard
  for h in hints:
    case h
    of "NOLOCK", "READUNCOMMITTED": result.k = lecSale
    of "READCOMMITTED": result.k = lecValide
    of "REPEATABLEREAD": result.k = lecRepet
    of "SERIALIZABLE", "HOLDLOCK": result.k = lecSerie
    else: discard
  if result.k == lecValide and d != nil and d.rcsi and not cible and "READCOMMITTEDLOCK" notin hints: (result.k = lecVersion; result.ts = s.stTs)
  for h in hints:
    case h
    of "UPDLOCK": (result.m = lkU; result.tenu = true)
    of "XLOCK": (result.m = lkX; result.tenu = true)
    of "TABLOCK": result.tab.incl(if cible: lkX else: lkS)
    of "TABLOCKX": result.tab.incl lkX
    of "READPAST": result.saute = true
    of "NOWAIT": result.presse = true
    else: discard
  if cible:
    if result.m == lkS: result.m = lkU
    if result.k == lecSale: result.k = lecValide
  if result.m != lkS and not cible and result.k in {lecSale, lecVersion} and s.isolation != "SNAPSHOT": result.k = lecValide
  let dans = s.tran > 0 or s.inStmt > 0           # hors transaction, un verrou partagé ne survit pas à l'instruction
  if not dans:
    result.tenu = false
    if result.k in {lecRepet, lecSerie}: result.k = lecValide
  if result.k in {lecRepet, lecSerie}: result.tenu = true
proc enMouvement(t: Tbl): bool = t.chg.len > 0 or t.vers.len > 0 or t.noImg != 0 or t.mass != nil or t.anc.len > 0
proc speciale(s: Sess, t: Tbl, r: int, ts: int64): bool =
  ## la ligne actuelle peut différer de ce que voit une lecture à l'instant ts
  if t.vers.len > 0 and r.int32 in t.vers: return true
  if t.chg.len > 0:
    t.chg.withValue(r.int32, g):
      if g.who != s.id: return true
  if t.mass != nil and t.mass.who != s.id and t.mass.quoi(r) != 0: return true
  for m in t.anc: (if m.ts > ts and m.quoi(r) != 0: return true)
proc visible(s: Sess, t: Tbl, r: int, ts: int64, img: var Row): bool =
  ## image d'une ligne à l'instant ts ; faux si elle n'existait pas. Les modifications de la session sont visibles.
  result = t.alive[r]
  var src: Rows                       # nil : la ligne actuelle
  var ix = 0
  template prend(rows: Rows, i: int) = (src = rows; ix = i; result = i >= 0; actuelle = false)
  var actuelle = true
  block:
    if t.mass != nil:
      let q = t.mass.quoi(r)
      if q != 0:
        if t.mass.who == s.id: (if result: img = t.getRow(r)); return
        prend(t.mass.im, (if q > 0: q - 1 else: -1))
    t.chg.withValue(r.int32, g):
      if g.who == s.id: (if result: img = t.getRow(r)); return
      prend(g.im, g.ix)
    var tv = high(int64)               # la plus ancienne validation postérieure à ts l'emporte
    t.vers.withValue(r.int32, l):
      for v in l[]:
       if v.ts > ts:
        prend(v.im, v.ix)
        tv = v.ts
        break
    for m in t.anc:
      if m.ts > ts and m.ts < tv:
        let q = m.quoi(r)
        if q != 0:
          prend(m.im, (if q > 0: q - 1 else: -1))
          break
  if result: img = (if actuelle: t.getRow(r) else: src.lire(ix))
proc derniere(t: Tbl, r: int): int64 =
  ## dernière validation connue de la ligne
  t.vers.withValue(r.int32, l): result = l[^1].ts
  for m in t.anc: (if m.ts > result and m.quoi(r) != 0: result = m.ts)

# ---------------------------------------------------------------- contrôles d'intégrité
proc cleEgale(t: Tbl, r: Row, cols: seq[int], v: Row): bool =
  for i, c in cols: (if not eqV(r[c], v[i]): return false)
  true
proc findRows(t: Tbl, cols: seq[int], v: Row): seq[int]
proc findStable(s: Sess, t: Tbl, cols: seq[int], v: Row, sauf = -1): seq[int] =
  ## lignes de clé v, après avoir attendu toute modification non validée qui en décide
  var res: seq[int]
  proc blk(): int =
    res = t.findRows(cols, v)
    if t.prive: return 0
    for r in res: (if r != sauf: (let b = t.rowBlk(r, s.id, lkS); (if b != 0: return b)))
    if t.nOld > 0 and t.autres(s.id): (for r, g in t.chg: (if g.who != s.id and g.ix >= 0 and t.cleEgale(g.im.lire(g.ix), cols, v): return g.who))
    0
  s.attendre(t, -1, lkS, blk)
  res
proc intervalles(s: Sess, t: Tbl, v: Row, cols: seq[int]) =
  ## SERIALIZABLE : nul ne peut faire entrer une ligne dans un intervalle lu par une autre transaction
  if t.rg.len == 0: return
  s.attendre(t, -1, lkX, proc(): int =
    for g in t.rg:
      if g.who == s.id: continue
      var k: Row
      var ch = cols.len == 0
      for q in g.ix.keys: (k.add v[q.c]; (if q.c in cols: ch = true))
      if not ch: continue
      var ok = true
      let x = t.treeKey(g.ix, k, 0, ok)
      if x >= g.lo and (g.hi == "" or x <= g.hi or x.startsWith(g.hi)): return g.who
    0)
