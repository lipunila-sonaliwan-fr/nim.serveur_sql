# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- transactions ----
type Flow* = enum fNone, fBreak, fContinue, fReturn, fGoto
type TCtx = ref object
  sc: Scope
  c: Ctx
  row: Row
  checks: seq[tuple[n: string, f: Fn]]
  comp: seq[tuple[i: int, f: Fn]]
  defs: seq[Fn]
  filt: Table[string, Fn]

proc logged(t: Tbl): bool = not (t.isTemp or t.isVar)
proc fermerLiens*(s: Sess)
proc rompre(s: Sess)
proc validerEngages(s: Sess)
proc porterDecision(s: Sess, gt: string, q: seq[string])
proc noterDecision(s: Sess)
proc abandonner(s: Sess, gt: string)
proc garderSuspendue*(s: Sess): bool
proc objLie(nom: string): Obj
proc insererDistant(s: Sess, st: Stmt, d: seq[string])
proc modifierDistant(s: Sess, st: Stmt, d: seq[string], cmd: int)
proc undoTo*(s: Sess, pos: int, garde = false) =
  ## garde : ROLLBACK ; les variables table conservent leur contenu
  let sp0 = souple
  souple = true                 # annuler doit réussir, même disque plein
  defer: souple = sp0
  while s.undo.len > pos:
    let u = s.undo.pop
    if garde and u.t != nil and u.t.isVar: continue
    case u.k
    of uIns: (if u.row.int < u.t.alive.len: u.t.rawDel(u.row))
    of uDel: u.t.rawUndel(u.row)
    of uUpd: u.t.rawPut(u.row, u.cols, u.old)
    of uProc: u.p()
proc walPos(s: Sess): int64 {.inline.} = s.walBase + s.wal.len
proc walPart(s: Sess) =
  ## envoie sur disque le début du journal de la transaction, avant sa validation
  if srv.wal != nil and not s.muet:
    if s.txId == 0: s.txId = atomicAddFetch(addr srv.lastTx, 1, ATOMIC_RELAXED)
    var b = newStringOfCap(s.wal.len + 24)
    b.add 'P'; b.wI s.txId; b.wI s.walBase; b.add s.wal
    writeWal(b, sur = false)
  s.walBase += s.wal.len
  s.wal.setLen 0
proc walFlot(s: Sess) {.inline.} = (if s.wal.len > srv.cfg.txKb * 1024: s.walPart)     ## entre deux opérations seulement
proc walCoupe(s: Sess, pos: int64) =
  ## annulation partielle : ce qui suit pos ne compte plus
  if pos >= s.walBase: s.wal.setLen min(s.wal.len, int(pos - s.walBase)); return
  s.wal.setLen 0; s.walBase = pos
  if s.txId == 0: return
  var b = "T"
  b.wI s.txId; b.wI pos
  try: writeWal(b, sur = false)
  except SqlErr: s.walKo = true
proc walFin(s: Sess) = (s.marque = ""; s.wal = ""; s.walBase = 0; s.txId = 0; s.walKo = false)
proc walValide(s: Sess) =
  ## écrit la validation ; si elle échoue, rien n'est validé
  if s.walKo: raise err(9002, "The transaction log could not be written during a partial rollback. Roll back the transaction.", 17, 2)
  if s.muet: (s.seqs = @[]; s.walFin; return)
  var pos = 0'i64
  let sq = s.seqs.len > 0
  if sq:
    # leur état au moment d'écrire, une session à la fois : dans le journal, une séquence ne recule jamais
    acquire(vSeq)
    for (d, o) in s.seqs: s.wal.wObj(d, o)
    s.seqs = @[]
  try:
    var h = ""
    if srv.garde and (s.txId != 0 or s.wal.len > 0):           # pour revenir plus tard à cet instant
      h.add 'H'; h.wI nowTicks()
      if s.marque != "": (h.add 'M'; h.wS s.marque)
    if s.txId == 0: pos = writeWal((if h == "": s.wal else: h & s.wal), sur = false)
    else:
      var b = "C"
      b.wI s.txId; b.add h; b.add s.wal
      pos = writeWal(b, sur = false)
  finally: (if sq: release(vSeq))
  s.walFin
  if pos > 0 and srv.cfg.fsync:
    # le disque est lent : les tables sont rendues pendant qu'il écrit. Les verrous de lignes, eux, tiennent jusqu'au bout
    if mode == mPartage:
      rendreMoteur()
      try: walSync(pos) finally: s.prendre(true)
    else: walSync(pos)
proc beginTran*(s: Sess) =
  if s.tran == 0 and s.inExpr == 0:      # un RESTORE ou un recompactage attend la fin des transactions : on ne lui en ajoute pas
    while portail != 0 and portail != s.id and s.inStmt == 0:
      s.dormir(2)
      if s.cancelReq: break
  if s.tran == 0: s.evts.add 'B'
  if s.tran == 0: (atomicInc srv.activeTx; s.tranIso = s.isolation; s.ddl = false)
  inc s.tran
proc rollbackAll*(s: Sess) =
  if s.engages.len > 0: s.rompre
  s.repartie = false
  if mode == mPartage:
    exclusif: s.rollbackAll
    return
  s.undoTo(0, true)
  if s.prepare != "":
    if s.txId != 0 and srv.wal != nil: (var b = "A"; b.wI s.txId; writeWal(b))
    s.prepare = ""
  s.undo.clear; s.walFin; s.saves.clear
  if s.tran > 0: (atomicDec srv.activeTx; s.evts.add 'R')
  s.tran = 0; s.doomed = false
  s.unlock
  autoCkpt()
proc commitAll*(s: Sess) =
  if s.engages.len > 0:
    let q = s.engages
    try: s.validerEngages
    except SqlErr as e: (s.rollbackAll; raise e)
    let gt = s.gtrid
    s.engages = @[]
    try: s.commitAll
    except SqlErr as e:                  # la validation locale a échoué : la décision n'existe pas
      if gt != "": (s.gtrid = ""; (for k in q: (if k in s.liens: s.liens[k].engage = true)); s.engages = q; s.rompre; s.abandonner(gt))
      raise e
    if gt != "": s.porterDecision(gt, q)
    return
  s.repartie = false
  if s.inExpr == 0 and s.inStmt == 0 and s.prepare == "" and not s.ddl and s.gtrid == "":
    # valider ne demande que les tables modifiées
    besoins = default(Besoins)
    for t in s.tbls: besoins.demander(t.acces, true)
    for (t, r) in s.chgs: besoins.demander(t.acces, true)
    for (t, r) in s.rowLks: besoins.demander(t.acces, true)
    if mode == mPartage: changer() else: descendre()
  elif mode == mPartage: monter()
  try: s.walValide
  except SqlErr as e: (s.rollbackAll; raise e)
  s.noterDecision
  s.prepare = ""
  s.undo.clear; s.saves.clear
  if s.tran > 0: (atomicDec srv.activeTx; s.evts.add 'C')
  s.tran = 0; s.doomed = false
  s.unlock(true)
  autoCkpt()
template atomic*(s: Sess, body: untyped) =
  ## une instruction : tout ou rien ; validation automatique hors transaction
  if s.doomed: raise err(3930, "The current transaction cannot be committed and cannot support operations that write to the log file. Roll back the transaction.")
  let (u0, w0, auto) = (s.undo.len, s.walPos, s.tran == 0)
  if auto and s.implicit: s.beginTran
  var okk = false
  let solo = s.tran == 0
  inc s.inStmt
  if solo: atomicInc srv.activeTx          # aucun point de contrôle au milieu d'une instruction
  try:
    body
    if auto and s.tran == 0: s.walValide
    okk = true
  finally:
    dec s.inStmt
    if solo: atomicDec srv.activeTx
    if not okk:
      s.suites = @[]
      if s.undo.len >= u0: (s.undoTo(u0); (if auto and s.tran == 0: s.walFin else: s.walCoupe(w0)))
      if auto and s.tran == 0: (s.undo.clear; s.unlock; autoCkpt())
    elif auto and s.tran == 0:
      s.undo.clear
      s.unlock(true)
      autoCkpt()

include comptes

# ---- lignes ----
proc rangJeu(t: Tbl): int = (for i, x in t.cols: (if x.jeu: return i)); -1
proc jeuColonnes(t: Tbl): Fn =
  ## valeur d'un COLUMN_SET : un élément par colonne SPARSE non nulle, NULL s'il n'y en a pas
  let u = t
  proc(c: Ctx): Value =
    var o = ""
    for i, x in u.cols:
      if not x.sparse: continue
      let v = c.cur[0][][i]
      if v.isNull: continue
      let ty1 = (if x.typ.id == tVariant: v.typeVariant else: x.typ)
      let n = nomXml(x.name)
      o.add "<" & n & ">" & (if v.kind == vBin and ty1.id != tGuid: base64.encode(v.s[]) elif ty1.id == tXml: v.s[] else: xesc(xmlVal(v, ty1))) & "</" & n & ">"
    if o == "": Null else: sv(o)
proc eclater(s: Sess, t: Tbl, cols: var seq[int], types: var seq[SqlType], rows: var Rows) =
  ## écrire dans un COLUMN_SET, c'est écrire toutes les colonnes SPARSE : celles que le XML ne cite pas deviennent NULL
  let j = t.rangJeu
  let k = (if j < 0: -1 else: cols.find(j))
  if k < 0: return
  var eparses: seq[int]
  for i, x in t.cols:
    if x.sparse:
      if i in cols: raise err(360, "The target column list of an INSERT, UPDATE, or MERGE statement cannot contain both a sparse column and the column set that contains the sparse column. Rewrite the statement to include either the sparse column or the column set, but not both.")
      eparses.add i
  var r2 = newRows()
  for q in 0 ..< rows.len:
    let r = rows[q]
    var l = newSeqOfCap[Value](cols.len + eparses.len)
    for i, v in r: (if i != k: l.add v)
    var lus: Table[string, string]
    if not r[k].isNull and not (types[k].id == tTable):
      for (n, x) in elementsXml(toStr(r[k], types[k])):
        let i = t.colIdx(n)
        if i < 0 or not t.cols[i].sparse: raise err(6966, "The column set value contains the element '" & n & "', which is not a sparse column of table '" & t.name & "'.")
        if lc(n) in lus: raise err(6967, "The column set value contains the column '" & n & "' more than once.")
        lus[lc(n)] = x
    for i in eparses:
      let c = t.cols[i]
      if lc(c.name) notin lus: (l.add Null; continue)
      let x = lus[lc(c.name)]
      l.add (if c.typ.id in Bins: binv(try: base64.decode(x) except ValueError: raise err(8114, "Error converting data type xml to " & c.typ.baseName & ".")) elif c.typ.id == tVariant: sv(x) else: convertTo(sv(x), ty(tNVarchar, -1), c.typ))
    r2.add l
  cols.delete k; types.delete k
  for i in eparses: (cols.add i; types.add (if t.cols[i].typ.id == tVariant: ty(tNVarchar, 4000) else: t.cols[i].typ))
  rows = r2
proc tctx(s: Sess, t: Tbl): TCtx =
  inc s.tacite                # calculs, contraintes et valeurs par défaut de la table : hors contrôle des droits
  defer: dec s.tacite
  let r = TCtx(c: newCtx(s))
  r.sc = Scope(level: 0)
  for i, x in t.cols: r.sc.cols.add RCol(name: x.name, alias: t.name, typ: x.typ, nullable: x.nullable, o: i, tbl: t)
  for k in t.checks: (if not k.disabled and not s.sansControle: r.checks.add (k.name, s.compile(k.e, r.sc).f))
  if s.optVue.t == t and t != nil:
    let sv = Scope(level: 0)
    for c in r.sc.cols: (var d = c; d.alias = s.optVue.al; sv.cols.add d)
    r.checks.add ("\1vue", s.compile(s.optVue.e, sv).f)
  for i, x in t.cols:
    if x.jeu: r.comp.add (i, t.jeuColonnes)
    elif x.computed: r.comp.add (i, s.toT(s.compile(x.def, r.sc), x.typ).f)
    r.defs.add (if x.def != nil and not x.computed: s.toT(s.compile(x.def, nil), x.typ).f else: nil)
  for x in t.ixs: (if x.filter != nil: r.filt[x.name] = s.compile(x.filter, r.sc).f)
  r
proc trunc(t: Tbl, c: ColInfo, v: Value): Value = raise err(2628, "String or binary data would be truncated in table '" & t.fullName & "', column '" & c.name & "'. Truncated value: '" & (if v.kind == vStr: sub(v.s[], 1, max(0, c.typ.len)) else: "") & "'.")
proc coerce*(t: Tbl, i: int, v: Value, frm: SqlType): Value =
  let c = t.cols[i]
  if v.isNull:
    if not c.nullable: raise err(515, "Cannot insert the value NULL into column '" & c.name & "', table '" & t.fullName & "'; column does not allow nulls. INSERT fails.", 16, 2)
    return v
  if frm.id == tXml and v.kind == vStr and v.s[].startsWith("\2"): discard convertTo(v, frm, ty(tNVarchar, -1))     # lève 493
  if c.typ.len > 0:
    if v.kind == vStr and c.typ.id in Strs and v.s[].len > c.typ.len and charLen(trimEnd(v.s[])) > c.typ.len: discard trunc(t, c, v)
    if v.kind == vBin and c.typ.id in Bins and v.s[].len > c.typ.len: discard trunc(t, c, v)
  result = (if same(frm, c.typ) and v.kind != vStr: v else: convertTo(v, frm, c.typ))
  if result.kind == vBin and c.typ.id == tBinary and result.s[].len < c.typ.len: result = binv(result.s[] & repeat('\0', c.typ.len - result.s[].len))       # un pilote peut l'envoyer plus court
  if result.kind == vStr and c.typ.id != tVariant: result.aux = c.typ.coll.deCol      # la valeur suit désormais les règles de sa colonne
proc describeKey(t: Tbl, x: Index, r: int): string =
  var p: seq[string]
  for k in x.keys: (let v = t.data[k.c].get(r); p.add (if v.isNull: "<NULL>" else: toStr(v, t.cols[k.c].typ, (if v.kind == vBin: 1 else: 0))))
  "(" & p.join(", ") & ")"
proc checkUnique(s: Sess, t: Tbl, tc: TCtx, r: int, touched: seq[int] = @[]) =
  for x0 in t.ixs:
    let x = x0
    if not x.unique or x.disabled or x.column: continue
    if touched.len > 0:
      var h = false
      for k in x.keys: (if k.c in touched: h = true)
      if not h: continue
    if x.name in tc.filt:
      tc.row = t.getRow(r); tc.c.cur[0] = addr tc.row
      if not tc.filt[x.name](tc.c).isTrue: continue
    var k: Row
    for kk in x.keys: k.add t.data[kk.c].get(r)
    if not t.prive:
      # une clé en double non encore validée, ou en cours de suppression : on attend de savoir
      s.attendre(t, r, lkX, proc(): int =
        for q in t.seek(x, k): (if q != r: (let b = t.rowBlk(q, s.id, lkS); (if b != 0: return b)))
        if t.nOld > 0 and t.autres(s.id):
          for q, g in t.chg:
            if g.who == s.id or g.ix < 0: continue
            let av = g.im[g.ix]
            var same = true
            for j, kk in x.keys: (if not eqV(av[kk.c], k[j]): (same = false; break))
            if same: return g.who
        0)
    var n = 0
    for q in t.seek(x, k):
      if q != r and x.name in tc.filt:
        tc.row = t.getRow(q); tc.c.cur[0] = addr tc.row
        if not tc.filt[x.name](tc.c).isTrue: continue
      inc n
    if n > 1:
      if x.pk or x.uq: raise err(2627, "Violation of " & (if x.pk: "PRIMARY" else: "UNIQUE") & " KEY constraint '" & x.name & "'. Cannot insert duplicate key in object '" & t.fullName & "'. The duplicate key value is " & t.describeKey(x, r) & ".", 14)
      raise err(2601, "Cannot insert duplicate key row in object '" & t.fullName & "' with unique index '" & x.name & "'. The duplicate key value is " & t.describeKey(x, r) & ".", 14)
proc findRows(t: Tbl, cols: seq[int], v: Row): seq[int] =
  var ix: Index
  for x in t.ixs: (if not x.column and x.filter == nil and x.keys.len == cols.len and (block: (var ok = true; (for i, k in x.keys: (if k.c != cols[i]: ok = false)); ok)): ix = x)
  if ix == nil:
    var k = "fk"
    for c in cols: k.add $c & ","
    prendreIndex()                 # deux sessions peuvent contrôler leurs clés contre la même table
    if k notin t.autoIx:
      let a = Index(name: "(fk)", id: -1)
      for c in cols: a.keys.add (c, false)
      t.autoIx[k] = a
    ix = t.autoIx[k]
    rendreIndex()
  for r in t.seek(ix, v): result.add r
proc fkParent(s: Sess, t: Tbl, f: Fk): tuple[p: Tbl, cols: seq[int]] =
  let p = s.findTbl(f.refT)
  if p == nil: raise err(1767, "Foreign key '" & f.name & "' references invalid table '" & f.refT.join(".") & "'.")
  result.p = p
  if f.refCols.len > 0: (for n in f.refCols: result.cols.add p.colIdx(n))
  else: (for x in p.ixs: (if x.pk: (for k in x.keys: result.cols.add k.c)))
proc checkFk(s: Sess, t: Tbl, r: int, verb: string) =
  for f in t.fks:
    if f.disabled: continue
    var v: Row
    var nul = false
    for c in f.cols: (let x = t.data[c].get(r); (if x.isNull: nul = true); v.add x)
    if nul: continue
    let (p, pc) = s.fkParent(t, f)
    if s.findStable(p, pc, v).len == 0:
      raise err(547, "The " & verb & " statement conflicted with the FOREIGN KEY constraint \"" & f.name & "\". The conflict occurred in database \"" & s.db.name & "\", table \"" & p.fullName & "\", column '" & p.cols[pc[0]].name & "'.")
proc checkRow(s: Sess, t: Tbl, tc: TCtx, verb: string) =
  ## tc.row contient la ligne complète
  tc.c.cur[0] = addr tc.row
  for (n, f) in tc.checks:
    let v = f(tc.c)
    if n == "\1vue":
      if v.isTrue: continue
      raise err(550, "The attempted insert or update failed because the target view either specifies WITH CHECK OPTION or spans a view that specifies WITH CHECK OPTION and one or more rows resulting from the operation did not qualify under the CHECK OPTION constraint.")
    if v.kind != vNull and v.i == 0: raise err(547, "The " & verb & " statement conflicted with the CHECK constraint \"" & n & "\". The conflict occurred in database \"" & s.db.name & "\", table \"" & t.fullName & "\".")
proc putIns(s: Sess, t: Tbl, v: Row): int =
  if not t.prive:
    s.lockTbl(t, lkIX)
    s.intervalles(t, v, @[])
  result = t.rawAdd(v)
  try:
    s.lockRow(t, result, lkX); s.before(t, result, true)
    s.undo.add Undo(k: uIns, t: t, row: result.int32)
  except SqlErr as e: (t.rawDel(result); raise e)
  if t.logged and not t.schemaOnly: s.wal.add 'J'; s.wal.wI t.id; s.wal.wI result; s.wal.wI v.len; (for x in v: s.wal.wV x); s.walFlot
proc putDel(s: Sess, t: Tbl, r: int) =
  if not t.prive: (s.lockTbl(t, lkIX); s.lockRow(t, r, lkX); s.before(t, r, false); t.vDel = true)
  s.undo.add Undo(k: uDel, t: t, row: r.int32)
  t.rawDel(r)
  if t.logged and not t.schemaOnly: s.wal.add 'X'; s.wal.wI t.id; s.wal.wI r; s.walFlot
proc putUpd(s: Sess, t: Tbl, r: int, cols: seq[int], v: Row) =
  if not t.prive:
    s.lockTbl(t, lkIX); s.lockRow(t, r, lkX)
    if t.rg.len > 0:
      var w = t.getRow(r)
      for i, c in cols: w[c] = v[i]
      s.intervalles(t, w, cols)
    s.before(t, r, false)
    for c in cols: (if c notin t.vCols: t.vCols.add c)
  var old: Row
  for c in cols: old.add t.data[c].get(r)
  s.undo.add Undo(k: uUpd, t: t, row: r.int32, old: old, cols: cols)
  t.rawPut(r, cols, v)
  if t.logged and not t.schemaOnly:
    s.wal.add 'U'; s.wal.wI t.id; s.wal.wI r; s.wal.wI cols.len
    for i, c in cols: s.wal.wI c; s.wal.wV v[i]
    s.walFlot
proc history(s: Sess, t: Tbl, old: Row, now: Value) =
  if t.hist.len == 0: return
  let h = s.findTbl(t.hist)
  if h == nil: return
  var r = old
  r[t.colIdx(t.period[1])] = now
  s.lockTbl(h, lkIX)
  discard s.putIns(h, r)
proc triggers(s: Sess, tkey, ev, when0: string): seq[Obj] =
  for o in s.db.objs.values:
    if o.k == oTrig and not o.disabled and o.parent == tkey and o.st.s == when0 and ev in o.st.cols: result.add o
proc mkRows(t: Tbl, rows: Rows): Tbl =
  result = Tbl(name: t.name, cols: t.cols, isVar: true)
  result.initData
  for r in rows: discard result.rawAdd(r)
proc runBody(s: Sess, l: seq[Stmt]): Flow
proc hoist(s: Sess, l: seq[Stmt])
proc fire(s: Sess, tr: seq[Obj], t: Tbl, ins, del: Rows, cols: seq[string]) =
  for o in tr:
    if s.nest >= 32: raise err(217, "Maximum stored procedure, function, trigger, or view nesting level exceeded (limit 32).")
    let f = Frame(vars: initTable[string, VarBox](), obj: o, procName: o.name, parent: s.frame, trig: true, identity: Null, ret: Null, updCols: cols, caller: s.frame)
    f.ins = mkRows(t, ins); f.del = mkRows(t, del)
    let rc = s.rowcount
    let fr = s.frame
    s.frame = f; inc s.nest; inc s.inExpr
    let auto = s.tran == 0
    let xa = s.xabort
    let nc = s.nocount
    s.xabort = true                     # comme dans SQL Server : dans un déclencheur, toute erreur arrête le lot et annule la transaction
    try:
      s.stat("trig" & o.name, "Déclencheur", o.schema & "." & o.name):
        if n != nil: n.read += ins.len + del.len
        s.rowcount = max(ins.len, del.len)
        if auto: inc s.tran; atomicInc srv.activeTx
        s.enTantQue(o):
          s.hoist(o.st.body)
          discard s.runBody(o.st.body)
        if auto:
          if s.tran == 0: raise err(3609, "The transaction ended in the trigger. The batch has been aborted.")
          dec s.tran; atomicDec srv.activeTx
        elif s.tran == 0: raise err(3609, "The transaction ended in the trigger. The batch has been aborted.")
    except SqlErr as e:
      if auto and s.tran > 0: s.tran = 0; atomicDec srv.activeTx
      elif s.tran > 0 and s.xabort: s.doomed = true
      if s.xabort: e.abat = true
      raise e
    finally: s.xabort = xa; s.nocount = nc; s.frame = fr; dec s.nest; dec s.inExpr
    s.rowcount = rc

proc apres(s: Sess, t: Tbl, key, ev: string, ins, del: Rows, cols: seq[string]) =
  ## les déclencheurs AFTER, une fois toutes les cascades faites : d'abord ceux des tables atteintes en dernier, enfin ceux de la cible
  let l = move s.suites
  for i in countdown(l.high, 0): s.fire(s.triggers(okey(l[i].t.schema, l[i].t.name), l[i].ev, "AFTER"), l[i].t, l[i].ins, l[i].del, l[i].cols)
  s.fire(s.triggers(key, ev, "AFTER"), t, ins, del, cols)
proc suite(s: Sess, c: Tbl, ev: string, ins, del: Rows, cols: seq[string]) =
  if del.len > 0: s.suites.add (c, ev, ins, del, cols)
proc attentifs(s: Sess, c: Tbl, ev: string): bool = c.logged and s.triggers(okey(c.schema, c.name), ev, "AFTER").len > 0
proc coerceNoeud(v: Value, t: SqlType): Value =
  ## lève 493 si la valeur est une ligne de .nodes(), qui n'a de sens que pour les méthodes XML
  if v.kind == vStr and v.s[].startsWith("\2"): convertTo(v, t, ty(tNVarchar, -1)) else: v
proc sendRel*(s: Sess, r: Rel, cmd = 0xC1) =
  for i, x in r.cols: (if x.typ.id == tXml and r.rows.len > 0: discard coerceNoeud(r.rows[0][i], x.typ))
  s.sink.meta(r.cols)
  let lim = if s.rcLimit > 0: min(s.rcLimit, r.rows.len) else: r.rows.len
  if not s.fmtonly: (for i in 0 ..< lim: s.sink.row(r.rows[i]))
  s.rowcount = lim
  s.sink.done(lim, cmd)

proc insertRows(s: Sess, t: Tbl, cols: seq[int], types: seq[SqlType], rows: Rows, verb = "INSERT", want = true): Rows
proc output(s: Sess, st: Stmt, t: Tbl, ins, del: Rows, src: Rel = nil, act: seq[string] = @[]) =
  if st.output.len == 0: return
  var rc: seq[RCol]
  for a in ["inserted", "deleted"]: (for i, x in t.cols: rc.add RCol(name: x.name, alias: a, typ: x.typ, nullable: true, u: (if a == "inserted": 0 else: 1), o: i, mq: s.marque(t, x)))
  if act.len > 0: rc.add RCol(name: "$action", typ: ty(tNVarchar, 10), u: 2)
  if src != nil: (for x in src.cols: (var y = x; y.u += 10; rc.add y))
  let sc = Scope(cols: rc, level: 0)
  let r = relOf(@[])
  var fs: seq[Fn]
  for it in st.output:
    if it.e.k == ekStar:
      for i, x in rc: (if ciEq(x.alias, it.e.parts[0]): (r.cols.add RCol(name: x.name, typ: x.typ, nullable: true, mq: x.mq); fs.add (proc(i: int): Fn = (proc(c: Ctx): Value = c.cur[0][][i]))(i)))
    else:
      let ce = s.compile(it.e, sc)
      r.cols.add RCol(name: (if it.alias != "": it.alias elif it.e.k == ekCol: it.e.parts[^1] else: ""), typ: ce.t, nullable: true, mq: s.masqueDe(it.e, sc)); fs.add ce.f
  let c = newCtx(s)
  for i in 0 ..< max(ins.len, del.len):
    var row: Row
    row.add (if i < ins.len and ins[i].len > 0: ins[i] else: newSeq[Value](t.cols.len))
    row.add (if i < del.len and del[i].len > 0: del[i] else: newSeq[Value](t.cols.len))
    if act.len > 0: row.add sv(act[i])
    if src != nil: row.add (if i < src.rows.len: src.rows[i] else: newSeq[Value](src.cols.len))
    c.cur[0] = addr row
    var o: Row
    for f in fs: o.add f(c)
    r.rows.add o
  discard s.masquer(r)
  if st.outInto != nil:
    let tg = if st.outInto.k == tsVar: s.findVar(st.outInto.parts[0]).tbl else: s.findTbl(st.outInto.parts)
    if tg == nil: raise err(208, "Invalid object name '" & st.outInto.parts.join(".") & "'.")
    var cs: seq[int]
    if st.outCols.len > 0: (for x in st.outCols: cs.add tg.colIdx(x))
    else: (for i, x in tg.cols: (if not x.identity and not x.computed: cs.add i))
    var ts: seq[SqlType]
    for x in r.cols: ts.add x.typ
    s.lockTbl(tg, lkIX)
    discard s.insertRows(tg, cs, ts, r.rows)
  else:
    let k = s.rowcount
    s.sendRel(r); s.rowcount = k

proc insertRows(s: Sess, t: Tbl, cols: seq[int], types: seq[SqlType], rows: Rows, verb = "INSERT", want = true): Rows =
  ## cols[i] : colonne cible de la valeur i ; renvoie les lignes complètes
  if t.rangJeu in cols:
    var (c2, t2, r2) = (cols, types, rows)
    s.eclater(t, c2, t2, r2)
    return s.insertRows(t, c2, t2, r2, verb, want)
  let tc = s.tctx(t)
  var idc = -1
  for i, x in t.cols: (if x.identity: idc = i)
  let explicitId = idc >= 0 and idc in cols
  if explicitId and s.idInsert != t and not t.isVar and verb != "BULK": raise err(544, "Cannot insert explicit value for identity column in table '" & t.name & "' when IDENTITY_INSERT is set to OFF.")
  for i in cols:
    if t.cols[i].computed: raise err(271, "The column \"" & t.cols[i].name & "\" cannot be modified because it is either a computed column or is the result of a UNION operator.")
  let now = dtv(nowUtcTicks())
  var last = Null
  var plain = newSeq[bool](cols.len)
  for j in 0 ..< cols.len: plain[j] = same(types[j], t.cols[cols[j]].typ) and types[j].id in Ints + {tFloat, tDate, tDateTime}
  let big0 = t.live
  for ri in 0 ..< rows.len:
    s.check
    let r = rows[ri]
    var v = newSeq[Value](t.cols.len)
    var has = newSeq[bool](t.cols.len)
    for j, i in cols:
      if r[j].kind == vNull and types[j].id == tTable: continue      # DEFAULT explicite
      v[i] = (if plain[j] and r[j].kind != vNull: r[j] else: coerce(t, i, r[j], types[j]))
      has[i] = true
    for i, x in t.cols:
      if has[i] or x.computed: continue
      if x.identity:
        t.lastId = (if t.idUsed: t.lastId + x.incr else: x.seed); t.idUsed = true
        v[i] = convertTo(iv(t.lastId), ty(tBig), x.typ)
      elif x.gen == "START": v[i] = convertTo(now, ty(tDateTime2, 0, 0, 7), x.typ)
      elif x.gen == "END": v[i] = dtv(mkTicks(9999, 12, 31, 23, 59, 59, 9999999))
      elif x.typ.id == tTimestamp: (v[i] = convertTo(iv(atomicAddFetch(addr srv.clock, 1, ATOMIC_RELAXED)), ty(tBig), ty(tTimestamp, 8)))
      elif tc.defs[i] != nil: v[i] = coerce(t, i, tc.defs[i](tc.c), x.typ)
      else: discard coerce(t, i, Null, x.typ)
    if idc >= 0:
      if explicitId and verb != "BULK": (let k = toInt(convertTo(v[idc], t.cols[idc].typ, ty(tDec, 0, 38, 0)).d); (if not t.idUsed or k > t.lastId: (t.lastId = k; t.idUsed = true)))
      last = iv(convertTo(v[idc], t.cols[idc].typ, ty(tBig)).i)
    tc.row = v
    tc.c.cur[0] = addr tc.row
    for (i, f) in tc.comp: tc.row[i] = f(tc.c)
    if tc.checks.len > 0: s.checkRow(t, tc, verb)
    let id = s.putIns(t, tc.row)
    if t.ixs.len > 0: s.checkUnique(t, tc, id)
    if t.fks.len > 0 and not s.sansControle: s.checkFk(t, id, verb)
    if want: result.add t.getRow(id)
  if not last.isNull:
    s.frame.identity = last
    s.derniereId = last
    if t.logged: s.wal.add 'n'; s.wal.wI t.id; s.wal.wI t.lastId
  discard big0

proc deleteRows(s: Sess, t: Tbl, ids: seq[int32], verb = "DELETE", want = true): Rows
proc updateRows(s: Sess, t: Tbl, ids: seq[int32], cols: seq[int], vals: Rows, types: seq[SqlType], want = true): tuple[ins, del: Rows]
proc ids32(k: seq[int]): seq[int32] = (for x in k: result.add x.int32)
proc children(s: Sess, t: Tbl): seq[tuple[c: Tbl, f: Fk]] =
  if not t.logged: return
  for o in s.db.objs.values:
    if o.k == oTable:
      for f in o.tbl.fks: (if not f.disabled and s.findTbl(f.refT) == t: result.add (o.tbl, f))
proc deleteRows(s: Sess, t: Tbl, ids: seq[int32], verb = "DELETE", want = true): Rows =
  let ch = s.children(t)
  let now = dtv(nowUtcTicks())
  for r32 in ids:
    let r = r32.int
    s.check
    if not t.prive: s.lockRow(t, r, lkX)
    if not t.alive[r]: continue            # disparue pendant l'attente
    if not want and ch.len == 0 and t.hist.len == 0: (s.putDel(t, r); continue)
    let old = t.getRow(r)
    if want or ch.len > 0: result.add old
    s.putDel(t, r)
    s.history(t, old, now)
  for (c, f) in ch:
    let (_, pc) = s.fkParent(c, f)
    for old in result:
      var v: Row
      for k in pc: v.add old[k]
      if t.findRows(pc, v).len > 0: continue
      let k = s.findStable(c, f.cols, v)
      if k.len == 0: continue
      case f.onDel
      of "CASCADE":
        s.lockTbl(c, lkIX)
        let (n, voulu) = (s.suites.len, s.attentifs(c, "DELETE"))
        let d = s.deleteRows(c, k.ids32, want = voulu)
        if voulu: (s.suite(c, "DELETE", nil, d, @[]); (if s.suites.len > n + 1: s.suites.insert(s.suites.pop, n)))         # avant ses propres cascades
      of "SET NULL": (s.lockTbl(c, lkIX); var rr: Rows; (for _ in k: rr.add newSeq[Value](f.cols.len)); var tt: seq[SqlType]; (for q in f.cols: tt.add c.cols[q].typ); let voulu = s.attentifs(c, "UPDATE"); let z = s.updateRows(c, k.ids32, f.cols, rr, tt, want = voulu); (if voulu: s.suite(c, "UPDATE", z.ins, z.del, f.cols.mapIt(lc(c.cols[it].name)))))
      else: raise err(547, "The " & verb & " statement conflicted with the REFERENCE constraint \"" & f.name & "\". The conflict occurred in database \"" & s.db.name & "\", table \"" & c.fullName & "\", column '" & c.cols[f.cols[0]].name & "'.")
proc updateRows(s: Sess, t: Tbl, ids: seq[int32], cols: seq[int], vals: Rows, types: seq[SqlType], want = true): tuple[ins, del: Rows] =
  if t.rangJeu in cols:
    var (c2, t2, r2) = (cols, types, vals)
    s.eclater(t, c2, t2, r2)
    return s.updateRows(t, ids, c2, r2, t2, want)
  let tc = s.tctx(t)
  let now = dtv(nowUtcTicks())
  for i in cols:
    if t.cols[i].computed: raise err(271, "The column \"" & t.cols[i].name & "\" cannot be modified because it is either a computed column or is the result of a UNION operator.")
    if t.cols[i].identity: raise err(8102, "Cannot update identity column '" & t.cols[i].name & "'.")
  var all = cols
  for (i, _) in tc.comp: all.add i
  var ts = -1
  for i, x in t.cols:
    if x.gen == "START": all.add i
    if x.typ.id == tTimestamp: ts = i
  if ts >= 0: all.add ts
  let garde = want or s.children(t).len > 0
  if not garde and tc.comp.len == 0 and tc.checks.len == 0 and t.hist.len == 0 and all.len == cols.len:
    # voie rapide : ni déclencheur, ni OUTPUT, ni contrainte à relire
    for j, r in ids:
      s.check
      var nv = newSeqOfCap[Value](cols.len)
      let nw = vals.at(j)
      for k, i in cols: nv.add coerceUpd(t, i, nw[][k], types[k])
      vals.done(j)
      s.putUpd(t, r, cols, nv)
    var uq0 = false
    for x in t.ixs: (if x.unique: uq0 = true)
    if uq0: (for r in ids: s.checkUnique(t, tc, r, all))
    if t.fks.len > 0: (for r in ids: s.checkFk(t, r, "UPDATE"))
    return
  for j, r in ids:
    s.check
    if not t.prive: s.lockRow(t, r, lkX)
    let old = t.getRow(r)
    tc.row = old
    for k, i in cols: tc.row[i] = coerceUpd(t, i, vals[j][k], types[k])
    tc.c.cur[0] = addr tc.row
    for (i, f) in tc.comp: tc.row[i] = f(tc.c)
    for i, x in t.cols: (if x.gen == "START": tc.row[i] = convertTo(now, ty(tDateTime2, 0, 0, 7), x.typ))
    if ts >= 0: (tc.row[ts] = convertTo(iv(atomicAddFetch(addr srv.clock, 1, ATOMIC_RELAXED)), ty(tBig), ty(tTimestamp, 8)))
    if tc.checks.len > 0: s.checkRow(t, tc, "UPDATE")
    var nv: Row
    for i in all: nv.add tc.row[i]
    s.putUpd(t, r, all, nv)
    s.history(t, old, now)
    if garde: (result.del.add old; result.ins.add tc.row)
  var uq = false
  for x in t.ixs: (if x.unique: uq = true)
  if uq: (for r in ids: s.checkUnique(t, tc, r, all))
  if t.fks.len > 0:
    var h = false
    for f in t.fks: (for c in f.cols: (if c in cols: h = true))
    if h: (for r in ids: s.checkFk(t, r, "UPDATE"))
  for (c, f) in s.children(t):
    let (_, pc) = s.fkParent(c, f)
    var h = false
    for k in pc: (if k in cols: h = true)
    if not h: continue
    for j, old in result.del:
      var v, nv: Row
      for k in pc: v.add old[k]; nv.add result.ins[j][k]
      if t.findRows(pc, v).len > 0: continue
      let k = s.findStable(c, f.cols, v)
      if k.len == 0: continue
      if f.onUpd == "CASCADE":
        s.lockTbl(c, lkIX)
        var rr: Rows
        var tt: seq[SqlType]
        for _ in k: rr.add nv
        for q in f.cols: tt.add c.cols[q].typ
        let (n, voulu) = (s.suites.len, s.attentifs(c, "UPDATE"))
        let z = s.updateRows(c, k.ids32, f.cols, rr, tt, want = voulu)
        if voulu: (s.suite(c, "UPDATE", z.ins, z.del, f.cols.mapIt(lc(c.cols[it].name))); (if s.suites.len > n + 1: s.suites.insert(s.suites.pop, n)))
      else: raise err(547, "The UPDATE statement conflicted with the REFERENCE constraint \"" & f.name & "\". The conflict occurred in database \"" & s.db.name & "\", table \"" & c.fullName & "\", column '" & c.cols[f.cols[0]].name & "'.")
proc coerceUpd(t: Tbl, i: int, v: Value, frm: SqlType): Value =
  if v.isNull and not t.cols[i].nullable: raise err(515, "Cannot insert the value NULL into column '" & t.cols[i].name & "', table '" & t.fullName & "'; column does not allow nulls. UPDATE fails.", 16, 2)
  coerce(t, i, v, frm)

proc withScope(s: Sess, st: Stmt): Scope =
  ## portée portant les CTE d'une instruction DML
  if st.ctes.len == 0: return nil
  result = Scope(level: -1)
  for x in st.ctes:
    let d = CteDef(c: x, scope: result)
    let ns = Scope(level: -1, parent: result, ctes: {lc(x.name): d}.toTable)
    if x.sel.setop == "UNION ALL":
      d.scope = ns
      try: s.recursive(d, newCtx(s))
      finally: d.scope = result        # rompt le cycle entre d et sa portée
    result = ns
proc sousCible(st: Stmt, alias: string): Src =
  ## la source nommée ainsi dans FROM, si c'est une sous-requête ou une CTE
  var hit: Src
  proc go(x: Src) =
    if x == nil or hit != nil: return
    if x.k == tsSub and ciEq(x.alias, alias) or x.k == tsName and x.parts.len == 1 and ciEq(x.alias, alias) and st.ctes.anyIt(ciEq(it.name, x.parts[0])): hit = x
    go(x.l); go(x.r)
  for x in st.frm: go(x)
  hit
proc defCible(st: Stmt, alias: string): Cte =
  ## la requête derrière cette cible, et les noms donnés à ses colonnes
  let h = sousCible(st, alias)
  if h != nil and h.k == tsSub: return (alias, h.cols, h.sel)
  let nom = (if h != nil: h.parts[0] else: alias)
  for x in st.ctes: (if ciEq(x.name, nom): return x)
proc targetOf(s: Sess, st: Stmt): tuple[t: Tbl, alias: string, key: string, view: Obj] =
  let nm = st.tgt.parts
  if st.tgt.k == tsVar:
    let b = s.findVar(nm[0])
    if b.tbl == nil: raise err(1087, "Must declare the table variable \"" & nm[0] & "\".", 15)
    return (b.tbl, nm[0], "", nil)
  # alias dans FROM ?
  var hit: Src
  proc go(x: Src) =
    if x == nil: return
    if x.k in {tsName, tsVar} and nm.len == 1 and ciEq(x.alias, nm[0]) and hit == nil: hit = x
    go(x.l); go(x.r)
  for x in st.frm: go(x)
  let parts = if hit != nil: hit.parts else: nm
  if hit != nil and hit.k == tsVar: return (s.findVar(parts[0]).tbl, hit.alias, "", nil)
  # CTE modifiable à une seule table
  for x in st.ctes:
    if nm.len == 1 and parts.len == 1 and ciEq(x.name, parts[0]): return (nil, nm[0], "", nil)
  if hit == nil and nm.len == 1:
    if sousCible(st, nm[0]) != nil: return (nil, nm[0], "", nil)
  let t = s.findTbl(parts)
  if t == nil:
    let o = s.findObj(parts)
    if o != nil and o.k == oView: return (nil, (if hit != nil: hit.alias else: nm[^1]), okey(o.schema, o.name), o)
    raise err(208, "Invalid object name '" & parts.join(".") & "'.")
  (t, (if hit != nil: hit.alias else: nm[^1]), okey(t.schema, t.name), nil)

proc rowsFor(s: Sess, st: Stmt, t: Tbl, alias: string, extra: HashSet[string], ridDe = ""): tuple[r: Rel, ctx: Ctx, sc: Scope] =
  let base = s.withScope(st)
  var frm = st.frm
  if frm.len == 0: frm = @[Src(k: st.tgt.k, parts: st.tgt.parts, alias: st.tgt.parts[^1], hints: st.tgt.hints)]
  var need = extra
  for x in frm: deepSrcNames(x, need)
  var preds: seq[Pred]
  var ws: seq[Expr]
  conj(st.where, ws)
  for e in ws: preds.add Pred(e: e); namesE(e, need)
  s.ridTbl = t; s.ridAlias = alias
  if st.frm.len == 0: s.ridAlias = ""
  if ridDe != "": s.ridAlias = ridDe
  let c = newCtx(s)
  var u = 0
  let r = try: s.planGroup(frm, preds, base, 0, c, need, extra, u) finally: s.ridTbl = nil
  s.dernierNd = r.nd
  (r, c, Scope(cols: r.cols, parent: base, level: 0))
proc deepSrcNames(x: Src, need: var HashSet[string]) =
  var acc: seq[string]
  deepSrc(x, proc(e: Expr) = (if e.k == ekStar: acc.add "*" else: acc.add lc(e.parts[^1])))
  for a in acc: need.incl a
proc colList(t: Tbl): seq[int] = (let jeu = t.rangJeu >= 0; for i, x in t.cols: (if x.jeu: result.add i elif not (jeu and x.sparse) and not x.computed and not x.identity and x.gen == "" and x.typ.id != tTimestamp: result.add i))

proc simpleView(s: Sess, o: Obj): Tbl =
  ## vue modifiable : une seule table, colonnes directes
  let q = o.st.sel
  if q.setop != "" or q.frm.len != 1 or q.frm[0].k != tsName or q.group.len > 0 or q.isDist or q.top != nil: return nil
  s.findTbl(q.frm[0].parts)
type ColVue = tuple[nom, base: string]       ## nom vu à travers la vue, colonne de la table ("" : colonne calculée)
proc vueColonnes(s: Sess, o: Obj, t: Tbl): seq[ColVue] =
  for c in s.viewCols(o):
    result.add (c.name, (if c.tbl == t and c.ob > 0 and c.ob <= t.cols.len: t.cols[c.ob - 1].name else: ""))
proc colonnesDe(s: Sess, o: Obj, t: Tbl): seq[ColVue] =
  ## les mêmes, pour une CTE
  inc s.dry
  let r = (try: s.execSelect(o.st.sel, nil, newCtx(s)) finally: dec s.dry)
  for i, c in r.cols: result.add ((if i < o.st.cols.len: o.st.cols[i] else: c.name), (if c.tbl == t and c.ob in 1 .. t.cols.len: t.cols[c.ob - 1].name else: ""))
proc baseDeVue(o: Obj, vc: seq[ColVue], n: string): string =
  for x in vc:
    if ciEq(x.nom, n):
      if x.base == "": raise err(4406, "Update or insert of view or function '" & o.name & "' failed because it contains a derived or constant field.")
      return x.base
  raise err(207, "Invalid column name '" & n & "'.")
proc sortieDeVue(st: Stmt, vc: seq[ColVue]): seq[SelItem] =
  ## OUTPUT à travers une vue : inserted.x et deleted.x portent les noms de la vue
  for it in st.output:
    if it.e.k == ekStar and it.e.parts.len > 0 and lc(it.e.parts[0]) in ["inserted", "deleted"]:
      for x in vc: (if x.base != "": result.add SelItem(e: Expr(k: ekCol, parts: @[it.e.parts[0], x.base], pos: it.e.pos, fin: it.e.fin, src: it.e.src), alias: x.nom))
    else:
      var y = it
      if y.alias == "" and it.e.k == ekCol: y.alias = it.e.parts[^1]
      y.e = copieE(it.e, proc(e: Expr): Expr =
        if e.k == ekCol and e.parts.len == 2 and lc(e.parts[0]) in ["inserted", "deleted"]:
          for x in vc:
            if ciEq(x.nom, e.parts[1]) and x.base != "": (result = Expr(); result[] = e[]; result.parts = @[e.parts[0], x.base]; return)
        nil)
      result.add y
proc sousFrom(st: Stmt, q: Select, alias: string, cols: seq[string] = @[]): seq[Src] =
  ## le FROM d'une modification, où la cible est remplacée par la requête qui la définit (vue ou CTE)
  var mis = false
  proc mettre(): Src = (mis = true; Src(k: tsSub, sel: q, alias: alias, cols: cols))
  proc go(x: Src): Src =
    if x == nil: return nil
    if not mis and x.k in {tsName, tsSub} and ciEq(x.alias, alias): return mettre()
    if x.l == nil and x.r == nil: return x
    result = Src(); result[] = x[]
    result.l = go(x.l); result.r = go(x.r)
  for x in st.frm: result.add go(x)
  if not mis: result.insert(mettre(), 0)
proc avecRang(q: Select): Select =
  ## la même requête, avec le numéro de la ligne dans la table modifiée
  result = Select(); result[] = q[]
  result.items.add SelItem(e: Expr(k: ekCol, parts: @[q.frm[0].alias, "$rid"]), alias: "rid0")
proc vueDirecte(st: Stmt, o: Obj, vc: seq[ColVue]): bool =
  ## la vue ne fait que filtrer des colonnes gardées sous leur nom : l'instruction peut viser la table elle-même
  if st.s != "": return true
  if st.frm.len > 0 or o.st.sel.frm[0].cols.len > 0: return
  for x in vc: (if not ciEq(x.nom, x.base): return)
  if o.st.sel.where != nil:
    var ok = true
    deepExpr(o.st.sel.where, proc(e: Expr) = (if e.k == ekCol and e.parts.len > 1: ok = false), proc(q: Select) = ok = false)
    if not ok: return
  true

type Vues = object              ## lignes déjà retenues : un bit par ligne de la table, ou un ensemble s'il y en a peu
  b: seq[uint64]
  h: HashSet[int]
proc vues(t: Tbl, n: int): Vues = (if n > t.alive.len div 256: result.b = newSeq[uint64](t.alive.len div 64 + 1))
proc deja(v: var Vues, r: int): bool =
  if v.b.len == 0: return v.h.containsOrIncl(r)
  let m = 1'u64 shl (r and 63)
  result = (v.b[r shr 6] and m) != 0
  v.b[r shr 6] = v.b[r shr 6] or m
proc lockDml(s: Sess, t: Tbl, hints: seq[string], n: int) =
  ## verrou d'intention, ou de table pour une grosse instruction quand personne d'autre n'y travaille
  if t.prive: return
  if "TABLOCKX" in hints or "TABLOCK" in hints: s.lockTbl(t, lkX)
  else: s.lockTbl(t, lkIX)
  if srv.cfg.escal > 0 and n >= srv.cfg.escal and not t.allMine(s.id): s.escalade(t, lkX)
proc exigeCible(s: Sess, st: Stmt, perm: string, t: Tbl, view: Obj, cols: openArray[string]) =
  ## INSERT, UPDATE ou DELETE sur la cible ; et SELECT sur elle si l'instruction en lit des colonnes
  if s.estSysadmin and not auditActif(): return
  if t != nil and s.cibleOk == t: (s.cibleOk = nil; return)
  var o: Obj
  var d = s.db
  if view != nil: (o = view; d = s.resolve(if st.tgt.parts.len > 0: st.tgt.parts else: @[view.name]).db)
  elif t != nil and not t.isTemp and not t.isVar: (d = s.baseDe(t); o = d.objs.getOrDefault(okey(t.schema, t.name)))
  if o == nil: return
  if s.libre(d, o): (s.auditerAcces(perm, d, o, true); return)
  s.exige(perm, d, o, cols)
  var lues: HashSet[string]
  namesE(st.where, lues)
  if perm == "UPDATE": (for x in st.sets: (namesE(x.e, lues); (if x.setOp notin ["", "="] and x.alias != "": lues.incl lc(x.alias))))
  for x in st.output: namesE(x.e, lues)
  for x in st.frm: deepSrcNames(x, lues)
  if lues.len == 0: return
  var cs: seq[string]
  for c in (if t != nil: t.cols.mapIt(lc(it.name)) else: s.viewCols(view).mapIt(lc(it.name))): (if c in lues or "*" in lues: cs.add c)
  if cs.len > 0: s.exige("SELECT", d, o, cs)
proc doInsert(s: Sess, st: Stmt) =
  if st.tgt.k == tsName and st.tgt.parts.len == 1 and s.frame.ins != nil and st.tgt.parts[0].ciEq("inserted"): raise err(286, "The logical tables INSERTED and DELETED cannot be updated.")
  let dist = s.distant(st.tgt.parts)
  if dist.len > 0: (s.insererDistant(st, dist); return)
  var t: Tbl
  var key = ""
  var view, parVue: Obj
  var vc: seq[ColVue]
  (t, _, key, view) = s.targetOf(st)
  s.exigeCible(st, "INSERT", t, view, [])
  if view != nil:
    let tr = s.triggers(key, "INSERT", "INSTEAD")
    if tr.len == 0:
      t = s.simpleView(view)
      if t == nil: raise err(4405, "View or function '" & view.name & "' is not updatable because the modification affects multiple base tables.")
      if view.st.s2 == "CHECK" and view.st.sel.where != nil: s.optVue = (t, view.st.sel.frm[0].alias, view.st.sel.where)
      key = okey(t.schema, t.name)
      vc = s.vueColonnes(view, t); parVue = view; view = nil
  defer: s.optVue.t = nil
  var st = st
  if parVue != nil and st.output.len > 0: (let z = Stmt(); z[] = st[]; z.output = sortieDeVue(st, vc); st = z)
  # colonnes visées
  var shape = t
  if view != nil:
    shape = Tbl(name: view.name, schema: view.schema)
    for i, c in s.viewCols(view): shape.cols.add ColInfo(name: c.name, typ: c.typ, nullable: true, masque: (if '|' in c.mq: c.mq.split('|', 1)[1] else: ""))
  var cols: seq[int]
  if st.cols.len > 0:
    for n in st.cols:
      let i = shape.colIdx(if parVue != nil: baseDeVue(parVue, vc, n) else: n)
      if i < 0: raise err(207, "Invalid column name '" & n & "'.")
      if i in cols: raise err(264, "The column name '" & n & "' is specified more than once in the SET clause or column list of an INSERT. A column cannot be assigned more than one value in the same clause. Modify the clause to make sure that a column is updated only once. If this statement updates or inserts columns into a view, column aliasing can conceal the duplication in your code.")
      cols.add i
  elif parVue != nil:
    let dispo = t.colList
    for x in vc: (let i = t.colIdx(baseDeVue(parVue, vc, x.nom)); (if i in dispo or s.idInsert == t and t.cols[i].identity: cols.add i))
  else:
    cols = shape.colList
    if s.idInsert == t and t != nil: (cols = @[]; for i, x in t.cols: (if not x.computed and x.gen == "" and x.typ.id != tTimestamp: cols.add i))
  var r: Rel
  if st.flag: r = Rel(rows: @[newSeq[Value]()]); cols = @[]
  elif st.exec != nil:
    let k = CapSuivi(suite: s.sink)
    let old = s.sink
    s.sink = k
    try: s.runStmts(@[st.exec]) finally: s.sink = old
    if s.inExpr == 0 and mode == mPartage:
      # maintenant la table visée, et ce que ses déclencheurs touchent
      s.aTenir = default(Besoins); s.analyses.clear; s.enModule = false
      if t != nil and view == nil and (t.prive or s.ecritureOk(st, t, 0)): (besoins = s.aTenir; changer()) else: monter()
    r = if k.rels.len > 0: Rel(cols: k.rels[0].cols) else: Rel(cols: @[])
    for x in k.rels: r.rows.add x.rows
    if k.rels.len == 0: s.rowcount = 0; s.sink.done((if s.nocount: -1 else: 0), 0xC3); return
  elif st.sel.frm.len == 1 and st.sel.frm[0].k == tsValues and st.sel.items.len == 0:
    r = relOf(@[])
    let sc = s.withScope(st)
    let c = newCtx(s)
    var types: seq[SqlType]
    for j in 0 ..< cols.len: types.add shape.cols[cols[j]].typ
    for x in st.sel.frm[0].rows:
      if x.len != cols.len: raise err((if x.len < cols.len: 109 else: 110), (if st.cols.len == 0: "Column name or number of supplied values does not match table definition." else: "There are " & (if x.len < cols.len: "more" else: "fewer") & " columns in the INSERT statement than values specified in the VALUES clause. The number of values in the VALUES clause must match the number of columns specified in the INSERT statement."), 15)
      var y: Row
      for j, e in x:
        if e.k == ekSlot:
          let ci = shape.cols[cols[j]]
          y.add (if ci.def != nil: s.toT(s.compile(ci.def, nil), ci.typ).f(c) else: Null)
        else:
          let ce = s.compile(e, sc)
          y.add coerce(shape, cols[j], ce.f(c), ce.t)
      r.rows.add y
    for tt in types: r.cols.add RCol(typ: tt)
  else:
    # la source se calcule sans tenir la table visée, sauf si elle la lit : les autres peuvent y travailler pendant ce temps
    let tout = besoins
    var allege = mode == mPartage and s.inExpr == 0 and s.inStmt == 0 and t != nil and view == nil and not t.prive and st.sel.frm.len > 0
    if allege:
      s.lockDml(t, st.tgt.hints, 0)
      s.aTenir = default(Besoins); s.analyses.clear; s.enModule = false
      allege = s.partOk(st.sel, 1) and st.ctes.allIt(s.partOk(it.sel, 1))
      if allege: (besoins = s.aTenir; changer())
    r = s.masquer(s.execSelect(st.sel, s.withScope(st), newCtx(s)))
    if allege: (besoins = tout; changer())
  if r.cols.len != cols.len and not st.flag: raise err((if st.cols.len == 0: 213 else: 120), (if st.cols.len == 0: "Column name or number of supplied values does not match table definition." else: "The select list for the INSERT statement contains " & (if r.cols.len < cols.len: "fewer" else: "more") & " items than the insert list. The number of SELECT values must match the number of INSERT columns."))
  if st.top != nil: (let k = s.evalK(st.top).i.int; (if r.rows.len > k: r.rows.setLen k))
  var ts: seq[SqlType]
  for x in r.cols: ts.add x.typ
  s.atomic:
    if t != nil and view == nil: s.lockDml(t, st.tgt.hints, r.rows.len)
    let ti = if t == nil or t.logged: s.triggers(key, "INSERT", "INSTEAD") else: @[]
    var ins: Rows
    if ti.len > 0 and s.frame.obj notin ti:
      for x in r.rows:
        var v = newSeq[Value](shape.cols.len)
        for j, i in cols: v[i] = coerce((if t == nil: shape else: t), i, x[j], ts[j])
        ins.add v
      s.fire(ti, shape, ins, nil, st.cols)
    else:
      s.stat("insert", "Insertion", t.fullName):
        if n != nil: n.tbl = t
        let want = st.output.len > 0 or t.logged and s.triggers(key, "INSERT", "AFTER").len > 0
        ins = s.insertRows(t, cols, ts, r.rows, want = want)
        if n != nil: n.read += r.rows.len; n.outp += r.rows.len; n.pages += t.pages(r.rows.len); n.detail = $t.ixs.len & " index à maintenir"
      s.output(st, t, ins, nil)
      if t.logged:
        var cn: seq[string]
        for x in t.cols: cn.add lc(x.name)
        s.apres(t, key, "INSERT", ins, nil, cn)
    s.rowcount = r.rows.len
  s.sink.done((if s.nocount: -1 else: s.rowcount), 0xC3)

proc cibleDistante(s: Sess, st: Stmt): seq[string] =
  ## la cible d'un UPDATE ou d'un DELETE, éventuellement nommée par son alias dans FROM
  if st.tgt == nil or st.tgt.k != tsName: return
  var parts = st.tgt.parts
  proc voir(x: Src) =
    if x == nil: return
    if x.k == tsName and st.tgt.parts.len == 1 and ciEq(x.alias, st.tgt.parts[0]): parts = x.parts
    voir(x.l); voir(x.r)
  for x in st.frm: voir(x)
  s.distant(parts)
proc nouveauCurseur(st: Stmt): Cursor =
  result = Cursor(sel: st.sel, pos: -1)
  var defile, avant = false
  for (k, v) in st.opts:
    if k == "OF": result.colsMaj.add v
    elif k == "GENRE":
      if v == "SCROLL": defile = true
      elif v == "FORWARD_ONLY": avant = true
      else: result.voulu = (if v == "INSENSITIVE": "STATIC" else: v)
    elif result.lecture == "": result.lecture = v
  if avant and defile: raise err(1048, "Conflicting cursor options FORWARD_ONLY and SCROLL.")
  result.avantSeul = not defile and (avant or result.voulu in ["", "FAST_FORWARD"])
  if result.voulu == "": result.voulu = (if defile: "KEYSET" else: "DEFAUT")
include dynamiques
proc ouvrirCurseur(s: Sess, c: Cursor) =
  ## lit la requête du curseur ; si elle s'y prête, garde le numéro de ligne de chaque table pour WHERE CURRENT OF
  c.tbls = @[]; c.dt = nil; c.dq = nil; c.tampon = @[]; c.bord = -1; c.saute = false; c.genre = 'S'
  let q = c.sel
  var pourquoi = (if c.voulu in ["STATIC", "FAST_FORWARD"] or c.voulu == "": c.lecture else: "")
  let propre = c.lecture
  if pourquoi == "":
    if q.setop != "" or q.isDist or q.group.len > 0 or q.groupSets.len > 0 or q.having != nil: pourquoi = "DISTINCT, GROUP BY ou UNION"
    for it in q.items: walk(it.e, proc(x: Expr): bool = (if x.isAgg and x.over == nil: pourquoi = "agrégat"); true)
  var ts: seq[tuple[t: Tbl, alias: string]]
  if pourquoi == "":
    proc voir(x: Src) =
      if x == nil: return
      if x.k in {tsName, tsVar} and x.asOf == nil and not x.asOfAll and not (x.k == tsName and x.parts.len == 1 and q.ctes.anyIt(ciEq(it.name, x.parts[0]))):
        let t = (if x.k == tsVar: s.findVar(x.parts[0]).tbl else: s.findTbl(x.parts))
        if t != nil: ts.add (t, x.alias)
      voir(x.l); voir(x.r)
    for x in q.frm: voir(x)
    if ts.len == 0: pourquoi = "aucune table modifiable"
  c.lecture = (if propre != "": propre else: pourquoi)
  if ts.len == 0: (c.rel = s.masquer(s.execSelect(q, nil, newCtx(s))); return)
  if c.voulu notin ["STATIC", "FAST_FORWARD"]: c.genre = 'K'
  for x in ts: c.tbls.add (x.t, x.alias, x.t.gen)
  if c.genre == 'K' and ts.len == 1 and q.frm.len == 1 and q.frm[0].k in {tsName, tsVar} and q.ctes.len == 0 and q.top == nil and q.offset == nil and q.fetch == nil and q.forKind == "":
    let t = ts[0].t
    let dyn = c.voulu in ["DYNAMIC", "DEFAUT", "RAPIDE"] and s.dynamisable(c, q, t)
    var fenetre = false
    c.pur = true
    proc voir(e: Expr) =
      if e == nil: return
      walk(e, proc(x: Expr): bool =
        if x.over != nil: fenetre = true
        if x.sel != nil or x.k == ekFunc: c.pur = false
        true)
    for it in q.items: voir(it.e)
    voir(q.where)
    if not fenetre:
      c.dt = t; c.dgen = t.gen; c.dcols = t.cols.len
      c.dq = Select(); c.dq[] = q[]
      c.dq.ord = @[]
      c.dq.items.add SelItem(e: Expr(k: ekCol, parts: @[ts[0].alias, "$rid"], src: q.src), alias: "$rid")
      if dyn:
        c.genre = 'D'
        c.tVer = -1; c.tPas = 0
        c.rel = s.surLignes(c, c.dq, @[])
        c.rel.cols.setLen c.rel.cols.len - 1
        c.rel.rows = newRows()
        return
      c.dq.where = nil                  # une ligne KEYSET reste dans le curseur même si elle ne répond plus au WHERE
  c.saute = c.genre == 'K' and c.voulu in ["DYNAMIC", "DEFAUT"]
  if c.voulu == "RAPIDE":               # vers l'avant, en lecture : figé quand il ne peut pas suivre la table
    c.genre = 'S'; c.tbls = @[]; c.dt = nil
    c.rel = s.masquer(s.execSelect(q, nil, newCtx(s)))
    return
  let q2 = Select()
  q2[] = q[]
  for x in ts: q2.items.add SelItem(e: Expr(k: ekCol, parts: @[x.alias, "$rid"], src: q.src), alias: "$rid")
  s.ridsCur = ts
  c.rel = (try: s.masquer(s.execSelect(q2, nil, newCtx(s))) finally: s.ridsCur = @[])
  c.rel.cols.setLen c.rel.cols.len - ts.len
  # rien de calculé : la table suffit, sans refaire la requête
  if c.dt != nil and c.rel.cols.allIt(it.tbl == c.dt and it.mq == "" and it.ob in 1 .. c.dt.cols.len): c.dt = nil
proc ligneCourante(s: Sess, st: Stmt, t: Tbl, alias: string): tuple[r: Rel, ctx: Ctx, sc: Scope] =
  ## la ligne de t sur laquelle se trouve le curseur, relue telle qu'elle est maintenant
  let c = s.cursorOf(st.s)
  if not c.open: raise err(16917, "Cursor is not open.")
  if c.lecture != "": raise err(16929, "The cursor is READ ONLY. (" & c.lecture & ")")
  if c.pos < 0 or c.pos >= c.rel.rows.len: raise err(16931, "There are no rows in the current fetch buffer.")
  var k = -1
  for i, x in c.tbls: (if x.t == t and (k < 0 or ciEq(x.alias, alias)): k = i)
  if k < 0: raise err(16933, "The cursor does not include the table being modified or the table is not updatable through the cursor.")
  let v = c.rel.rows[c.pos][c.rel.cols.len + k]
  if v.isNull or c.tbls[k].gen != t.gen: raise err(16947, "No rows were updated or deleted.")
  let r = v.i.int
  if not t.prive: s.lockRow(t, r, lkX)
  if not t.alive[r]: raise err(16947, "No rows were updated or deleted.")
  let base = s.withScope(st)
  let rel = Rel(rows: newRows())
  for i, x in t.cols: rel.cols.add RCol(name: x.name, alias: alias, typ: x.typ, nullable: x.nullable, o: i, tbl: t, mq: s.marque(t, x))
  rel.cols.add RCol(name: "$rid", alias: alias, typ: ty(tInt), o: 9999, hidden: true)
  rel.rows.add t.getRow(r) & @[iv(r)]
  (rel, newCtx(s), Scope(cols: rel.cols, parent: base, level: 0))
const RepererMin = (when defined(petits): 2 else: 20_000)
proc reperer(s: Sess, st: Stmt, t: Tbl, alias: string): bool =
  ## UPDATE et DELETE d'une grande table sans index utile : chercher les lignes en la partageant, par lots, puis ne la prendre pour soi que
  ## le temps d'écrire. La recherche ordinaire se refait alors sur ces seules lignes, et sur celles que d'autres ont changées entre-temps
  if mode != mPartage or s.inExpr > 0 or t.prive or t.live < RepererMin or st.s != "" or st.frm.len > 0 or st.ctes.len > 0 or st.where == nil or st.tgt.hints.len > 0: return
  if s.isolation notin ["READ COMMITTED", "READ UNCOMMITTED"] or s.candidats.t != nil or srv.cfg.sansLots or t.mass != nil or t.noImg != 0: return
  var bon = true
  walk(st.where, proc(x: Expr): bool =
    if x.sel != nil or x.k == ekFunc and (x.parts.len > 1 or x.s.toUpperAscii in ["NEWID", "RAND", "NEWSEQUENTIALID", "CRYPT_GEN_RANDOM"]): bon = false
    bon)
  if not bon: return
  var ps: seq[Expr]
  conj(st.where, ps)
  for p in ps:
    if p.k in {ekBin, ekInList, ekLike, ekBetween}:
      for x in p.a:
        let c = (if x.k == ekCol: t.colIdx(x.parts[^1]) else: -1)
        if c < 0: continue
        for ix in t.ixs: (if not ix.disabled and ix.keys.len > 0 and ix.keys[0].c == c: return)
        for ix in t.autoIx.values: (if ix.keys.len > 0 and ix.keys[0].c == c: return)
  let tout = besoins
  besoins = default(Besoins)
  besoins.demander(t.acces, s.toutX)
  changer()
  atomicInc t.suiveurs
  result = true
  var l: seq[int32]
  let rc = s.ridsCur
  s.ridsCur = @[(t, alias)]
  try:
    let q = Select(src: st.src, pos: -2 - st.pos, items: @[SelItem(e: Expr(k: ekCol, parts: @[alias, "$rid"], src: st.src), alias: "$rid")], frm: @[Src(k: tsName, parts: st.tgt.parts, alias: alias, hints: @["NOLOCK"])], where: st.where)
    # par tranches : entre deux, ceux qui attendent la table pour y écrire passent
    let fin = t.alive.len
    var (a, pas) = (0, 1024)
    while a < fin:
      let t0 = getMonoTime()
      s.tranche = (a, min(fin, a + pas), false); s.trancheT = t
      s.ridsCur = @[(t, alias)]
      let r = s.execSelect(q, nil, newCtx(s))
      for i in 0 ..< r.rows.len: l.add r.rows[i][0].i.int32
      if not s.tranche.vue: break           # un index temporaire a tout trouvé d'un coup
      a += pas
      let ms = (getMonoTime() - t0).inMilliseconds
      if ms < 25: pas *= 4 elif ms > 120: pas = max(512, pas div 2)
      s.ceder
  except SqlErr as e:
    atomicDec t.suiveurs
    if s.cancel or s.halted or s.victim: raise e
    result = false                        # une ligne en cours de modification par un autre n'est peut-être pas calculable : la recherche ordinaire tranchera
  finally: (s.ridsCur = rc; s.tranche = (0, 0, false))
  if not result: (besoins = tout; changer(); return)
  s.reperes = (t, t.journal.len)
  besoins = tout
  changer()
  s.candidats = (t, l, "Lignes repérées")
proc finReperer(s: Sess, t: Tbl) =
  atomicDec t.suiveurs
  s.reperes.t = nil
  if s.candidats.t == t: s.candidats.t = nil
proc lignesSous(s: Sess, st: Stmt, t: Tbl, alias: string, need: HashSet[string], q: Select, noms: seq[string]): tuple[r: Rel, ctx: Ctx, sc: Scope] =
  ## les lignes à modifier quand la cible est une vue ou une CTE : sa requête prend sa place dans FROM
  let z = Stmt(); z[] = st[]
  z.frm = sousFrom(st, q, alias, (if noms.len > 0: noms & @["rid0"] else: @[]))
  var need = need
  need.incl "rid0"
  s.rowsFor(z, t, alias, need, q.frm[0].alias)
proc majLignes(s: Sess, st: Stmt, t: Tbl, alias, key: string, cteQ: Select, noms: seq[string] = @[])
proc doUpdate(s: Sess, st: Stmt) =
  let dist = s.cibleDistante(st)
  if dist.len > 0: (s.modifierDistant(st, dist, 0xC5); return)
  if st.s != "":     # where current of
    let cu = s.cursorOf(st.s)
    for x in st.sets: (if cu.colsMaj.len > 0 and x.alias != "" and not cu.colsMaj.anyIt(ciEq(it, x.alias)): raise err(16932, "The cursor has a FOR UPDATE list and the requested column to be updated is not in this list."))
  var (t, alias, key, view) = s.targetOf(st)
  s.exigeCible(st, "UPDATE", t, view, st.sets.filterIt(it.alias != "").mapIt(lc(it.alias)))
  if t == nil and view != nil and s.triggers(key, "UPDATE", "INSTEAD").len == 0:
    let b = s.simpleView(view)
    if b == nil: raise err(4405, "View or function '" & view.name & "' is not updatable because the modification affects multiple base tables.")
    # l'instruction est gardée d'une exécution à l'autre : on travaille sur une copie
    let vc = s.vueColonnes(view, b)
    let z = Stmt(); z[] = st[]
    for x in z.sets.mitems: (if x.alias != "": x.alias = baseDeVue(view, vc, x.alias))
    z.output = sortieDeVue(st, vc)
    if view.st.s2 == "CHECK" and view.st.sel.where != nil: s.optVue = (b, view.st.sel.frm[0].alias, view.st.sel.where)
    defer: s.optVue.t = nil
    if vueDirecte(st, view, vc):
      z.tgt = Src(); z.tgt[] = st.tgt[]
      z.tgt.parts = @[alias]
      z.frm = @[Src(k: tsName, parts: view.st.sel.frm[0].parts, alias: alias, hints: st.tgt.hints)]
      if view.st.sel.where != nil: z.where = (if st.where == nil: view.st.sel.where else: Expr(k: ekAnd, a: @[st.where, view.st.sel.where], src: st.src))
      s.majLignes(z, b, alias, okey(b.schema, b.name), nil)
    else: s.majLignes(z, b, alias, okey(b.schema, b.name), avecRang(view.st.sel), view.st.cols)
    return
  # UPDATE à travers une CTE ou une sous-requête du FROM : with t as (select top (1) ... order by ...) update t set ...
  var cteQ: Select
  if t == nil and view == nil:
    let d = defCible(st, alias)
    if d.sel == nil: raise err(208, "Invalid object name '" & alias & "'.")
    cteQ = Select(); cteQ[] = d.sel[]
    for i, n in d.cols: (if i < cteQ.items.len: (var it = cteQ.items[i]; it.alias = n; cteQ.items[i] = it))
    if cteQ.setop == "" and cteQ.frm.len == 1 and cteQ.frm[0].k == tsName and cteQ.group.len == 0 and not cteQ.isDist: t = s.findTbl(cteQ.frm[0].parts)
    if t == nil: raise err(4405, "View or function '" & alias & "' is not updatable because the modification affects multiple base tables.")
    key = okey(t.schema, t.name)
    s.exigeTable("UPDATE", t, st.sets.filterIt(it.alias != "").mapIt(lc(it.alias)))
    s.exigeTable("SELECT", t)
    let base = cteQ.items
    cteQ.items.add SelItem(e: Expr(k: ekCol, parts: @[cteQ.frm[0].alias, "$rid"]), alias: "rid0")
    var sets = st.sets
    for x in sets.mitems:          # nom vu à travers la CTE -> nom dans la table
      if x.alias == "": continue
      for it in base:
        if it.e.k == ekCol and ciEq((if it.alias != "": it.alias else: it.e.parts[^1]), x.alias): (x.alias = it.e.parts[^1]; break)
        elif it.e.k != ekStar and ciEq(it.alias, x.alias): raise err(4406, "Update or insert of view or function '" & alias & "' failed because it contains a derived or constant field.")
    let st0 = st
    let st = Stmt()
    st[] = st0[]
    st.sets = sets
    s.majLignes(st, t, alias, key, cteQ)
    return
  if t == nil: raise err(50000, "UPDATE sur une vue avec déclencheur INSTEAD OF UPDATE : non pris en charge.")
  s.majLignes(st, t, alias, key, nil)
proc majLignes(s: Sess, st: Stmt, t: Tbl, alias, key: string, cteQ: Select, noms: seq[string] = @[]) =
  if st.s != "" and cteQ != nil: raise err(16930, "UPDATE … WHERE CURRENT OF vise une table ou une vue, pas une CTE.")
  var need: HashSet[string]
  for x in st.sets: namesE(x.e, need)
  if st.output.len > 0: (for x in st.output: namesE(x.e, need))
  s.atomic:
    s.lockDml(t, st.tgt.hints, 0)
    let rep = cteQ == nil and s.reperer(st, t, alias)
    defer: (if rep and s.reperes.t == t: s.finReperer(t))
    let (r, c, sc) = (if st.s != "": s.ligneCourante(st, t, alias) elif cteQ == nil: s.rowsFor(st, t, alias, need) else: s.lignesSous(st, t, alias, need, cteQ, noms))
    if rep: s.finReperer(t)
    s.lockDml(t, st.tgt.hints, r.rows.len)
    let rid = sc.findIn(@[(if cteQ == nil: "$rid" else: "rid0")])
    var cols: seq[int]
    var fs: seq[Fn]
    var ts: seq[SqlType]
    var bx: seq[tuple[b: VarBox, f: Fn]]
    for x in st.sets:
      var ce: CE
      if x.alias != "":
        let i = t.colIdx(x.alias)
        if i < 0: raise err(207, "Invalid column name '" & x.alias & "'.")
        if i in cols: raise err(264, "The column name '" & x.alias & "' is specified more than once in the SET clause or column list of an INSERT. A column cannot be assigned more than one value in the same clause.")
        if x.e.k == ekSlot: ce = (if t.cols[i].def == nil: konstCE(Null, t.cols[i].typ) else: s.compile(t.cols[i].def, nil))
        else:
          ce = s.compile(x.e, sc)
          if s.masques: ce = s.masqueCE(ce, s.masqueDe(x.e, sc))
        if x.setOp != "=" and x.setOp != "":
          let tt = t
          ce = s.arith(x.setOp[0 .. ^2], CE(t: t.cols[i].typ, nullable: true, f: (proc(i: int): Fn = (proc(c: Ctx): Value = tt.data[i].get(c.cur[0][][rid].i.int)))(i)), ce)
        cols.add i; fs.add ce.f; ts.add ce.t
        if x.setVar != "": (let b = s.findVar(x.setVar); bx.add (b, s.toT(ce, b.t).f))
      else:
        let b = s.findVar(x.setVar)
        ce = s.compile(x.e, sc)
        if x.setOp != "=": ce = s.arith(x.setOp[0 .. ^2], CE(t: b.t, nullable: true, f: proc(c: Ctx): Value = b.v), ce)
        bx.add (b, s.toT(ce, b.t).f)
    var ids: seq[int32]
    var vals: Rows
    let srcR = if st.output.len > 0 and st.frm.len > 0: Rel(cols: r.cols) else: nil
    var seen = vues(t, r.rows.len)
    var lim = r.rows.len
    if st.top != nil: (let k = s.evalK(st.top); lim = (if st.percent: int(ceil(k.i.float * lim.float / 100)) else: min(lim, convertTo(k, ty(tNull), ty(tBig)).i.int)))
    for i in 0 ..< r.rows.len:
      if ids.len >= lim: break
      s.check
      let id = r.rows[i][rid].i.int
      if seen.deja(id): continue
      c.cur[0] = r.rows.at(i)
      for (b, f) in bx: b.v = nu(f(c))
      var v = newSeqOfCap[Value](fs.len)
      for f in fs: v.add f(c)
      ids.add id.int32; vals.add v
      if srcR != nil: srcR.rows.add r.rows[i]
      r.rows.done(i)
    var res: tuple[ins, del: Rows]
    let ti = if t.logged: s.triggers(key, "UPDATE", "INSTEAD") else: @[]
    var cn: seq[string]
    for i in cols: cn.add lc(t.cols[i].name)
    if ti.len > 0 and s.frame.obj notin ti:
      for j, id in ids:
        let old = t.getRow(id)
        var nw = old
        for k, i in cols: nw[i] = coerceUpd(t, i, vals[j][k], ts[k])
        res.del.add old; res.ins.add nw
      s.fire(ti, t, res.ins, res.del, cn)
    else:
      s.stat("update", "Mise à jour", t.fullName):
        if n != nil: n.tbl = t
        let want = st.output.len > 0 or t.logged and (s.triggers(key, "UPDATE", "AFTER").len > 0 or s.children(t).len > 0)
        r.rows = nil
        if cols.len > 0: res = s.updateRows(t, ids, cols, vals, ts, want)
        if n != nil:
          n.read += ids.len; n.outp += ids.len; n.pages += t.pages(ids.len); n.detail = "colonnes : " & cn.join(", ")
          let tip = "UPDATE|" & t.fullName & "|" & cn.join(",") & "|" & $ids.len & "|" & $t.live
          if tip notin n.tips: n.tips.add tip
      s.output(st, t, res.ins, res.del, srcR)
      if t.logged: s.apres(t, key, "UPDATE", res.ins, res.del, cn)
    s.rowcount = ids.len
  s.sink.done((if s.nocount: -1 else: s.rowcount), 0xC5)

proc supLignes(s: Sess, st: Stmt, t: Tbl, alias, key: string, cteQ: Select, noms: seq[string] = @[])
proc doDelete(s: Sess, st: Stmt) =
  let dist = s.cibleDistante(st)
  if dist.len > 0: (s.modifierDistant(st, dist, 0xC4); return)
  var (t, alias, key, view) = s.targetOf(st)
  s.exigeCible(st, "DELETE", t, view, [])
  if t == nil and view != nil and s.triggers(key, "DELETE", "INSTEAD").len == 0:
    let b = s.simpleView(view)
    if b == nil: raise err(4405, "View or function '" & view.name & "' is not updatable because the modification affects multiple base tables.")
    let vc = s.vueColonnes(view, b)
    let z = Stmt(); z[] = st[]
    z.output = sortieDeVue(st, vc)
    if vueDirecte(st, view, vc):
      z.tgt = Src(); z.tgt[] = st.tgt[]
      z.tgt.parts = @[alias]
      z.frm = @[Src(k: tsName, parts: view.st.sel.frm[0].parts, alias: alias, hints: st.tgt.hints)]
      if view.st.sel.where != nil: z.where = (if st.where == nil: view.st.sel.where else: Expr(k: ekAnd, a: @[st.where, view.st.sel.where], src: st.src))
      s.supLignes(z, b, alias, okey(b.schema, b.name), nil)
    else: s.supLignes(z, b, alias, okey(b.schema, b.name), avecRang(view.st.sel), view.st.cols)
    return
  if t == nil:
    # DELETE à travers une CTE : with d as (select ..., row_number() ... from t) delete from d where rn > 1
    let d = defCible(st, alias)
    if d.sel != nil:
      let q = d.sel
      var bt: Tbl
      if q.setop == "" and q.frm.len == 1 and q.frm[0].k == tsName: bt = s.findTbl(q.frm[0].parts)
      if bt == nil: raise err(4405, "View or function '" & alias & "' is not updatable because the modification affects multiple base tables.")
      s.exigeTable("DELETE", bt)
      s.exigeTable("SELECT", bt)
      s.supLignes(st, bt, alias, okey(bt.schema, bt.name), avecRang(q), d.cols)
      return
    raise err(50000, "DELETE sur une vue avec déclencheur INSTEAD OF DELETE : non pris en charge.")
  s.supLignes(st, t, alias, key, nil)
proc supLignes(s: Sess, st: Stmt, t: Tbl, alias, key: string, cteQ: Select, noms: seq[string] = @[]) =
  if st.s != "" and cteQ != nil: raise err(16930, "DELETE … WHERE CURRENT OF vise une table ou une vue, pas une CTE.")
  var need: HashSet[string]
  if st.output.len > 0: (for x in st.output: namesE(x.e, need))
  s.atomic:
    s.lockDml(t, st.tgt.hints, 0)
    let rep = cteQ == nil and s.reperer(st, t, alias)
    defer: (if rep and s.reperes.t == t: s.finReperer(t))
    let (r, c, sc) = (if st.s != "": s.ligneCourante(st, t, alias) elif cteQ == nil: s.rowsFor(st, t, alias, need) else: s.lignesSous(st, t, alias, need, cteQ, noms))
    if rep: s.finReperer(t)
    s.lockDml(t, st.tgt.hints, r.rows.len)
    let rid = sc.findIn(@[(if cteQ == nil: "$rid" else: "rid0")])
    var ids: seq[int32]
    var seen = vues(t, r.rows.len)
    var lim = r.rows.len
    if st.top != nil: (let k = s.evalK(st.top); lim = (if st.percent: int(ceil(k.i.float * lim.float / 100)) else: min(lim, convertTo(k, ty(tNull), ty(tBig)).i.int)))
    for x in r.rows:
      if ids.len >= lim: break
      let id = x[rid].i.int
      if not seen.deja(id): ids.add id.int32
    var del: Rows
    let ti = if t.logged: s.triggers(key, "DELETE", "INSTEAD") else: @[]
    if ti.len > 0 and s.frame.obj notin ti:
      for id in ids: del.add t.getRow(id)
      s.fire(ti, t, nil, del, @[])
    else:
      s.stat("delete", "Suppression", t.fullName):
        if n != nil: n.tbl = t
        del = s.deleteRows(t, ids, want = st.output.len > 0 or t.logged and s.triggers(key, "DELETE", "AFTER").len > 0)
        if n != nil: n.read += r.rows.len; n.outp += ids.len; n.pages += t.pages(ids.len)
      s.output(st, t, nil, del)
      if t.logged: s.apres(t, key, "DELETE", nil, del, @[])
    s.rowcount = ids.len
    discard c
  s.sink.done((if s.nocount: -1 else: s.rowcount), 0xC4)

proc doMerge(s: Sess, st: Stmt) =
  var st = st
  var (t, alias, key, view) = s.targetOf(st)
  var sous: Select                       # la cible est une vue ou une CTE : la requête qui la définit
  var noms: seq[string]
  if t == nil:
    var o = view
    if o == nil:
      let d = defCible(st, st.tgt.parts[^1])
      if d.sel == nil: raise err(208, "Invalid object name '" & st.tgt.parts.join(".") & "'.")
      o = Obj(k: oView, name: d.name, st: Stmt(sel: d.sel, cols: d.cols))
    t = s.simpleView(o)
    if t == nil: raise err(4405, "View or function '" & o.name & "' is not updatable because the modification affects multiple base tables.")
    let vc = (if view != nil: s.vueColonnes(o, t) else: s.colonnesDe(o, t))
    for a in st.acts:
      let droit = (case a.act
        of 'D': "DELETE"
        of 'I': "INSERT"
        else: "UPDATE")
      if view != nil:
        if s.triggers(key, droit, "INSTEAD").len > 0: raise err(5316, "The target '" & o.name & "' of the MERGE statement has an INSTEAD OF trigger on some, but not all, of the actions specified in the MERGE statement. In a MERGE statement, a target must either have all or none of the INSTEAD OF triggers for the specified actions.")
        s.exigeCible(st, droit, nil, view, a.sets.mapIt(lc(it.alias)))
      else: s.exigeTable(droit, t)
    if view == nil: s.exigeTable("SELECT", t)
    let z = Stmt(); z[] = st[]
    z.output = sortieDeVue(st, vc)
    for a in z.acts.mitems:
      for x in a.sets.mitems: (if x.alias != "": x.alias = baseDeVue(o, vc, x.alias))
      if a.act == 'I':
        if a.cols.len > 0: (for x in a.cols.mitems: x = baseDeVue(o, vc, x))
        else: a.cols = vc.mapIt(baseDeVue(o, vc, it.nom)).filterIt(not t.cols[t.colIdx(it)].identity)
    st = z
    sous = avecRang(o.st.sel)
    noms = o.st.cols
    key = okey(t.schema, t.name)
    if view != nil and view.st.s2 == "CHECK" and view.st.sel.where != nil: s.optVue = (t, view.st.sel.frm[0].alias, view.st.sel.where)
  else:
    s.exigeTable("SELECT", t)
    for a in st.acts:
      case a.act
      of 'D': s.exigeTable("DELETE", t)
      of 'I': s.exigeTable("INSERT", t)
      else: s.exigeTable("UPDATE", t, a.sets.mapIt(lc(it.alias)))
  defer: s.optVue.t = nil
  s.atomic:
    s.lockTbl(t, lkX)          # la cible est lue en entier : verrou de table
    let base = s.withScope(st)
    let c = newCtx(s)
    let star = toHashSet(["*"])
    var none: seq[Pred]
    var u = 0
    let nomCible = (if st.tgt.alias != "": st.tgt.alias else: st.tgt.parts[^1])
    let tg = (if sous != nil: Src(k: tsSub, sel: sous, alias: nomCible, cols: (if noms.len > 0: noms & @["rid0"] else: @[]))
              else: Src(k: st.tgt.k, parts: st.tgt.parts, alias: nomCible))
    s.ridTbl = t; s.ridAlias = (if sous != nil: sous.frm[0].alias else: tg.alias)
    let rt = s.planGroup(@[tg], none, base, 0, c, star, star, u)
    s.ridTbl = nil
    let rs0 = s.planGroup(st.frm, none, base, 0, c, star, star, u)
    s.enLignes(rs0)
    let rs = Rel(cols: rs0.cols & @[RCol(name: "$src", typ: ty(tInt), hidden: true)], rows: newRows(), nd: rs0.nd)
    for i in 0 ..< rs0.rows.len: (var x = rs0.rows.take(i); x.add iv(1); rs.rows.add x)
    var byS = false
    for a in st.acts: (if a.bySource: byS = true)
    var on: seq[Expr]
    conj(st.where, on)
    let r = s.outerJoin(rs, rt, on, (if byS: jFull else: jLeft), base, 0, c, Src(r: tg))
    s.enLignes(r)          # au-delà de quelques milliers de lignes, une jointure rend des colonnes
    s.dernierNd = r.nd
    if s.node != nil and s.planVrai != '\0': s.node.kids.add StatNode(op: "Mise à jour", key: "merge", obj: "", tbl: (try: s.findTbl(tg.parts) except SqlErr: nil), execs: 1, ent: (if r.nd != nil: @[r.nd] else: @[]))
    let sc = Scope(cols: r.cols, parent: base, level: 0)
    let (rid, sr) = (sc.findIn(@[(if sous != nil: "rid0" else: "$rid")]), sc.findIn(@["$src"]))
    type A = object
      a: MergeAct
      cond: Fn
      cols: seq[int]
      fs: seq[Fn]
      ts: seq[SqlType]
    var acts: seq[A]
    for a in st.acts:
      var x = A(a: a)
      if a.cond != nil: x.cond = s.compile(a.cond, sc).f
      if a.act == 'U':
        for y in a.sets: (let ce = s.compile(y.e, sc); x.cols.add t.colIdx(y.alias); x.fs.add ce.f; x.ts.add ce.t; (if x.cols[^1] < 0: raise err(207, "Invalid column name '" & y.alias & "'.")))
      elif a.act == 'I':
        if a.cols.len > 0: (for y in a.cols: x.cols.add t.colIdx(y)) else: x.cols = t.colList
        for k, y in a.vals: (let ce = (if y.k == ekSlot: konstCE(Null, ty(tTable)) else: s.compile(y, sc)); x.fs.add ce.f; x.ts.add ce.t)
      acts.add x
    var ins, del: Rows
    var act: seq[string]
    var srcR = Rel(cols: r.cols)
    var seen: HashSet[int]
    var n1 = 0
    var iI, uI, uD, dD: Rows
    var ucol: seq[string]
    for i in 0 ..< r.rows.len:
      s.check
      c.cur[0] = r.rows.at(i)
      let hasT = not r.rows[i][rid].isNull
      let hasS = not r.rows[i][sr].isNull
      for x in acts:
        if (x.a.matched and not (hasT and hasS)) or (not x.a.matched and x.a.bySource and hasS) or (not x.a.matched and not x.a.bySource and hasT): continue
        if x.cond != nil and not x.cond(c).isTrue: continue
        var v: Row
        for f in x.fs: v.add f(c)
        if x.a.act == 'I':
          let z = s.insertRows(t, x.cols, x.ts, @[v], "MERGE")
          ins.add z[0]; del.add @[]; act.add "INSERT"; iI.add z[0]
        else:
          let id = r.rows[i][rid].i.int
          if seen.containsOrIncl(id): raise err(8672, "The MERGE statement attempted to UPDATE or DELETE the same row more than once. This happens when a target row matches more than one source row. A MERGE statement cannot UPDATE/DELETE the same row of the target table multiple times. Refine the ON clause to ensure a target row matches at most one source row, or use the GROUP BY clause to group the source rows.")
          if x.a.act == 'U':
            let z = s.updateRows(t, @[id.int32], x.cols, @[v], x.ts)
            ins.add z.ins[0]; del.add z.del[0]; act.add "UPDATE"; uI.add z.ins[0]; uD.add z.del[0]
            for k in x.cols: ucol.add lc(t.cols[k].name)
          else:
            let z = s.deleteRows(t, @[id.int32])
            ins.add @[]; del.add z[0]; act.add "DELETE"; dD.add z[0]
        srcR.rows.add r.rows[i]
        inc n1
        break
    if st.output.len > 0 and act.len == 0: act.add ""; act.setLen 1; ins = nil; del = nil
    s.rowcount = n1
    s.output(st, t, ins, del, srcR, act)
    if t.logged:
      let l = move s.suites
      for i in countdown(l.high, 0): s.fire(s.triggers(okey(l[i].t.schema, l[i].t.name), l[i].ev, "AFTER"), l[i].t, l[i].ins, l[i].del, l[i].cols)
      if iI.len > 0: s.fire(s.triggers(key, "INSERT", "AFTER"), t, iI, nil, @[])
      if uI.len > 0: s.fire(s.triggers(key, "UPDATE", "AFTER"), t, uI, uD, ucol)
      if dD.len > 0: s.fire(s.triggers(key, "DELETE", "AFTER"), t, nil, dD, @[])
    s.rowcount = n1
  s.sink.done((if s.nocount: -1 else: s.rowcount), 0x117)

# ---- DDL ----
proc addObj(s: Sess, db: Db, o: Obj) =
  let k = okey(o.schema, o.name)
  let old = db.objs.getOrDefault(k)
  let d = db
  if d.name != "tempdb": s.ddl = true
  db.objs[k] = o
  s.undo.add Undo(k: uProc, p: proc() = (if old == nil: d.objs.del k else: d.objs[k] = old))
  if d.name != "tempdb": s.wal.wObj(d, o)
proc indexLucDe(d: Db, id: int): seq[Obj]
proc delObj(s: Sess, db: Db, k: string, renomme = false) =
  let old = db.objs[k]
  let d = db
  if not renomme and d.secu.perms.anyIt(it.cls == 'O' and it.maj == old.objId):       # les droits disparaissent avec l'objet
    s.secuChange(d, proc() =
      for i in countdown(d.secu.perms.high, 0):
        if d.secu.perms[i].cls == 'O' and d.secu.perms[i].maj == old.objId: d.secu.perms.delete i)
  if not renomme and old.k in {oTable, oView} and d.name != "tempdb": (for x in d.indexLucDe(old.id): s.delObj(d, okey(x.schema, x.name)))
  if d.name != "tempdb": s.ddl = true
  db.objs.del k
  s.undo.add Undo(k: uProc, p: proc() = d.objs[k] = old)
  if d.name == "tempdb": discard
  elif srv.garde and old.k == oTable: (s.wal.add 'q'; s.wal.wS d.name; s.wal.wS k; s.wal.wI old.tbl.id)        # BACKUP LOG doit savoir à qui était cette table
  else: (s.wal.add 'o'; s.wal.wS d.name; s.wal.wS k)
proc logTable(s: Sess, db: Db, o: Obj, data = false) =
  ## définition modifiée (et contenu réécrit si nécessaire)
  o.modified = nowTicks()
  if o.tbl.isTemp or db.name == "tempdb": return
  s.wal.wObj(db, o)
  if data and not o.tbl.schemaOnly:
    s.wal.add 'Z'; s.wal.wI o.tbl.id
    for r in 0 ..< o.tbl.alive.len: (if o.tbl.alive[r]: (s.wal.add 'J'; s.wal.wI o.tbl.id; s.wal.wI r; s.wal.wI o.tbl.data.len; (for c in o.tbl.data: s.wal.wV c.get(r)); s.walFlot))
proc optV(o: seq[tuple[k, v: string]], k: string): string = (for x in o: (if x.k == k: return x.v))
proc schemaOk(s: Sess, db: Db, n: string): string =
  if n == "": return "dbo"
  for x in db.schemas: (if ciEq(x, n): return x)
  raise err(2760, "The specified schema name \"" & n & "\" either does not exist or you do not have permission to use it.")
proc sfx(s: string): string = s & "__" & toHex(alea().rand(0x7fffffff), 8)
proc addIndex(s: Sess, t: Tbl, c: Constr) =
  let x = Index(name: c.name, id: 0)
  x.pk = c.kind == "PK"; x.uq = c.kind == "UQ" and c.name != "" and not c.noncl or c.kind == "UQ"
  x.unique = c.kind in ["PK", "UQ"]
  x.column = c.column; x.hashIx = c.hash
  var hasC = false
  for y in t.ixs: (if y.clustered: hasC = true)
  x.clustered = c.clustered or (c.kind == "PK" and not c.noncl and not hasC and not t.memOpt)
  if x.clustered and hasC: raise err(1902, "Cannot create more than one clustered index on table '" & t.name & "'. Drop the existing clustered index before creating another.")
  for k in c.cols:
    let i = t.colIdx(k.n)
    if i < 0: raise err(1911, "Column name '" & k.n & "' does not exist in the target table or view.")
    if not c.column and t.cols[i].typ.id in Opaques: raise err(1978, "Column '" & k.n & "' in table '" & t.name & "' is of a type that is invalid for use as a key column in an index or statistics.")
    if not c.column: x.keys.add (i, k.desc) else: x.incl.add i
    if x.pk: t.cols[i].nullable = false
  for k in c.incl:
    let i = t.colIdx(k)
    if i < 0: raise err(1911, "Column name '" & k & "' does not exist in the target table or view.")
    x.incl.add i
  if c.column and x.incl.len == 0: (for i in 0 ..< t.cols.len: x.incl.add i)
  x.filter = c.filter
  if c.special != "":
    if c.cols.len != 1: raise err(102, "Incorrect syntax near ','.", 15)
    let i = x.incl[0]
    let (g, ct) = (c.special[1], t.cols[i].typ)
    let mauvais = (case g
      of 'V': ct.id != tVector
      of 'G': ct.id notin Geos
      else: ct.id != tJson)
    if mauvais: raise err(1978, "Column '" & t.cols[i].name & "' in table '" & t.name & "' is of a type that is invalid for use as a key column in an index or statistics.")
    if g == 'G' and not t.ixs.anyIt(it.pk and it.clustered): raise err(12008, "Table '" & t.fullName & "' does not have a clustered primary key as required by the spatial index. Make sure that the primary key column exists on the table before creating a spatial index.")
    for y in t.ixs: (if g != 'G' and y.genre == g and y.incl == x.incl: raise err(1913, "The operation failed because an index of the same kind already exists on column '" & t.cols[i].name & "': '" & y.name & "'."))
  x.compress = (if c.special != "": c.special elif c.column: "COLUMNSTORE" else: c.opts.optV("DATA_COMPRESSION"))
  x.onPart = c.onPart
  var m = (if x.clustered: 0 else: 1)
  for y in t.ixs: m = max(m, y.id)
  x.id = (if x.clustered: 1 else: m + 1)
  if x.name == "": x.name = sfx((if x.pk: "PK" else: "UQ") & "__" & t.name[0 ..< min(8, t.name.len)])
  for y in t.ixs: (if ciEq(y.name, x.name): raise err(1913, "The operation failed because an index or statistics with name '" & x.name & "' already exists on table '" & t.fullName & "'."))
  if x.unique and t.live > 0:
    let tc = s.tctx(t)
    if x.filter != nil: tc.filt[x.name] = s.compile(x.filter, tc.sc).f
    var seen: HashSet[Key]
    for r in 0 ..< t.alive.len:
      if not t.alive[r]: continue
      if x.filter != nil: (tc.row = t.getRow(r); tc.c.cur[0] = addr tc.row; (if not tc.filt[x.name](tc.c).isTrue: continue))
      var k: Row
      for kk in x.keys: (let v = t.data[kk.c].get(r); (if x.pk and v.isNull: raise err(8111, "Cannot define PRIMARY KEY constraint on nullable column in table '" & t.name & "'.")); k.add v)
      if seen.containsOrIncl(key(k)): raise err(1505, "The CREATE UNIQUE INDEX statement terminated because a duplicate key was found for the object name '" & t.fullName & "' and the index name '" & x.name & "'. The duplicate key value is " & t.describeKey(x, r) & ".")
  t.ixs.add x
  if t.onTree(x): t.build(x)
  if x.genre != '\0' and s.dry == 0: discard s.special(t, x)
  let tt = t
  s.undo.add Undo(k: uProc, p: proc() = (let i = tt.ixs.find(x); (if i >= 0: tt.ixs.delete i)))
proc calcule(e: Expr): bool =
  ## un calcul entre nombres peut déborder : SQL Server tient la colonne pour annulable, sauf sous isnull
  if e.k == ekFunc and e.s == "ISNULL" or e.k in {ekLit, ekCol}: false
  elif e.k == ekBin and e.op in ["-", "*", "/", "%"]: true
  elif e.k == ekBin and e.op == "+": not (e.a.anyIt(it.k == ekLit and it.val.kind == vStr))
  else: e.a.anyIt(calcule(it))
proc sansGuillemets(e: Expr) =
  ## une contrainte est relue à chaque démarrage : son texte ne peut pas dépendre d'un réglage de session
  if guillemetsTexte and e != nil and '"' in e.text: raise err(1934, "CREATE TABLE failed because the following SET options have incorrect settings: 'QUOTED_IDENTIFIER'. Verify that SET options are correct for use with computed columns, check constraints and defaults.")
proc mkCol(s: Sess, t: Tbl, d: ColDef, db: Db): ColInfo =
  sansGuillemets(d.def)
  if d.sparse and (d.typ.id in {tText, tNText, tImage, tTimestamp, tGeog, tGeom} or d.identity or d.rowGuid or d.nullSet and not d.nullable):
    raise err(1731, "Cannot create the sparse column '" & d.name & "' in the table '" & t.name & "' because an option or data type specified is not valid. A sparse column must be nullable and cannot have the ROWGUIDCOL, IDENTITY, or FILESTREAM properties. A sparse column cannot be of the following data types: text, ntext, image, geometry, geography, or user-defined type.")
  if d.jeu and t.cols.anyIt(it.jeu): raise err(1734, "Cannot create the sparse column set '" & d.name & "' in the table '" & t.name & "' because the table already contains one or more sparse columns or a column set.")
  if t.cols.len >= 1024:
    # au-delà de 1 024 colonnes, il faut un COLUMN_SET et des colonnes SPARSE ; 30 000 au plus
    let jeu = d.jeu or t.cols.anyIt(it.jeu)
    if t.cols.len >= 30000 or jeu and not d.sparse and t.cols.countIt(not it.sparse) >= 1024: raise err(1702, "CREATE TABLE failed because column '" & d.name & "' in table '" & t.name & "' exceeds the maximum of " & (if jeu: "30000" else: "1024") & " columns.")
  result = ColInfo(name: d.name, typ: d.typ, nullable: d.nullable, identity: d.identity, computed: d.computed, persisted: d.persisted, rowGuid: d.rowGuid, sparse: d.sparse, jeu: d.jeu, seed: d.seed, incr: d.incr, def: d.def, defName: d.defName, gen: d.gen, masque: d.masque)
  if d.typName.len > 0 and not d.nullSet and d.typName[0] != "\1xml": (let o = s.db.objs.getOrDefault("$type." & lc(d.typName[^1])); if o != nil and o.cycle: result.nullable = false)       # type créé NOT NULL
  if d.typName.len > 0: result.typ = s.userType(d.typName); result.udt = (if d.typName[0] == "\1xml": "" else: d.typName[^1])
  # sans clause COLLATE : collation de la base (celle du serveur dans tempdb)
  if result.typ.id in Strs and result.typ.collN == 0 and d.collate == "" or d.collate.toUpperAscii in ["DATABASE_DEFAULT", "CATALOG_DEFAULT"]:
    let r = result.typ.avecColl(if t.isTemp and d.collate == "": srv.cfg.collation else: db.collation)
    if r.coll != 0: result.typ = r
  if d.def != nil and not d.computed and result.defName == "": result.defName = sfx("DF__" & t.name & "__" & d.name)
  if d.computed:
    let sc = Scope(level: 0)
    for i, x in t.cols: sc.cols.add RCol(name: x.name, alias: t.name, typ: x.typ, nullable: x.nullable, o: i)
    let ce = s.compile(d.def, sc)
    result.typ = ce.t; result.nullable = ce.nullable or ce.t.id notin Strs and calcule(d.def)
proc addCons(s: Sess, t: Tbl, c: Constr, chk: bool) =
  sansGuillemets(c.e)
  case c.kind
  of "PK", "UQ", "IX": s.addIndex(t, c)
  of "CK":
    let k = Check(name: (if c.name == "": sfx("CK__" & t.name) else: c.name), e: c.e)
    if chk:
      t.checks.add k
      let tc = s.tctx(t)
      for r in 0 ..< t.alive.len: (if t.alive[r]: (tc.row = t.getRow(r); s.checkRow(t, tc, "ALTER TABLE")))
    else: t.checks.add k
  of "FK":
    let f = Fk(name: (if c.name == "": sfx("FK__" & t.name[0 ..< min(9, t.name.len)] & "__" & (if c.cols.len > 0: c.cols[0].n[0 ..< min(9, c.cols[0].n.len)] else: "")) else: c.name), refT: c.refT, refCols: c.refCols, onDel: c.onDel, onUpd: c.onUpd)
    if f.refT.len == 1: f.refT = @["dbo", f.refT[0]]
    for k in c.cols: (let i = t.colIdx(k.n); (if i < 0: raise err(1769, "Foreign key '" & f.name & "' references invalid column '" & k.n & "' in referencing table '" & t.name & "'.")); f.cols.add i)
    let p = if ciEq(f.refT[^1], t.name): t else: s.findTbl(f.refT)
    if p == nil: raise err(1767, "Foreign key '" & f.name & "' references invalid table '" & f.refT.join(".") & "'.")
    t.fks.add f
    if chk: (for r in 0 ..< t.alive.len: (if t.alive[r]: s.checkFk(t, r, "ALTER TABLE")))
  of "DF":
    let i = t.colIdx(c.forCol)
    if i < 0: raise err(1752, "Column '" & c.forCol & "' in table '" & t.name & "' is invalid for creating a default constraint.")
    t.cols[i].def = c.e; t.cols[i].defName = (if c.name == "": sfx("DF__" & t.name & "__" & c.forCol) else: c.name)
  else: discard
proc buildTable(s: Sess, st: Stmt, name, schema: string, db: Db): Tbl =
  for o in ["LEDGER", "DATA_DELETION"]:
    if st.opts.optV(o).toUpperAscii.startsWith("ON") and srv.cfg.sansEffet != "tolerer": raise err(40517, "L'option " & o & " n'est pas prise en charge : l'accepter sans effet serait trompeur. (réglage sans_effet = tolerer pour la laisser passer)")
  let t = Tbl(id: newId(), name: name, schema: schema)
  t.memOpt = st.opts.optV("MEMORY_OPTIMIZED").ciEq("ON")
  t.schemaOnly = t.memOpt and st.opts.optV("DURABILITY").toUpperAscii.contains("SCHEMA_ONLY")
  t.compress = strutils.splitWhitespace(st.opts.optV("DATA_COMPRESSION").toUpperAscii).join("")
  t.part = st.onPart
  if t.part.len == 1: t.part = @[]
  for p in 0..1:       # colonnes calculées après les autres
    for d in st.cdefs:
      if d.computed != (p == 1): continue
      for x in t.cols: (if ciEq(x.name, d.name): raise err(2705, "Column names in each table must be unique. Column name '" & d.name & "' in table '" & name & "' is specified more than once."))
      t.cols.add s.mkCol(t, d, db)
  if t.cols.len > 1024 and not t.cols.anyIt(it.jeu): raise err(1702, "CREATE TABLE failed because column '" & t.cols[1024].name & "' in table '" & t.name & "' exceeds the maximum of 1024 columns.")
  # rétablit l'ordre déclaré
  var o: seq[ColInfo]
  for d in st.cdefs: o.add t.cols[t.colIdx(d.name)]
  t.cols = o
  t.initData
  let per = st.opts.optV("PERIOD")
  if per != "": t.period = per.split(',')
  let sver = st.opts.optV("SYSTEM_VERSIONING")
  if sver.toUpperAscii.contains("HISTORY_TABLE"):
    let h = sver[sver.find('=') + 1 .. ^1].split(',')[0].multiReplace(("(", ""), (")", ""), (" ", ""), ("ON", ""))
    t.hist = h.split('.')
  elif sver.toUpperAscii.startsWith("ON"): t.hist = @[schema, "MSSQL_TemporalHistoryFor_" & $t.id]
  for d in st.cdefs: (for c in d.cons: s.addCons(t, c, false))
  for c in st.cons: s.addCons(t, c, false)
  t
proc ensureHist(s: Sess, db: Db, t: Tbl) =
  if t.hist.len == 0: return
  if t.hist.len == 1: t.hist = @[t.schema, t.hist[0]]
  if s.findTbl(t.hist) == nil:
    let h = Tbl(id: newId(), schema: t.hist[0], name: t.hist[1])
    for c in t.cols: h.cols.add ColInfo(name: c.name, typ: c.typ, nullable: c.nullable)
    h.initData
    s.addObj(db, Obj(id: h.id, k: oTable, schema: h.schema, name: h.name, tbl: h, created: nowTicks(), modified: nowTicks()))
proc createTable(s: Sess, st: Stmt) =
  let nm = st.name[^1]
  if nm.startsWith("#") and not nm.startsWith("##"):
    if lc(nm) in s.frame.temps: raise err(2714, "There is already an object named '" & nm & "' in the database.", 16, 6)
    let t = s.buildTable(st, nm, "", s.db)
    t.isTemp = true; t.initData
    s.frame.temps[lc(nm)] = t
    let fr = s.frame
    s.undo.add Undo(k: uProc, p: proc() = fr.temps.del lc(nm))
    return
  let r = if nm.startsWith("##"): (db: srv.dbs["tempdb"], schema: "dbo", name: nm) else: s.resolve(st.name)
  let sch = s.schemaOk(r.db, r.schema)
  if okey(sch, nm) in r.db.objs: raise err(2714, "There is already an object named '" & nm & "' in the database.", 16, 6)
  let t = s.buildTable(st, nm, sch, r.db)
  if r.db.name == "tempdb": (t.isTemp = true; t.maker = s.id; t.initData)
  s.addObj(r.db, Obj(id: t.id, k: oTable, schema: sch, name: nm, tbl: t, created: nowTicks(), modified: nowTicks()))
  s.ensureHist(r.db, t)
proc remap(t: Tbl, n: Tbl) =
  ## remplace colonnes et données de t par celles de n
  t.cols = n.cols; t.data = n.data
  for x in t.ixs: x.dropIx
  t.autoIx.clear; t.probes.clear; t.ndv.clear; inc t.ver
  t.inv = @[]
proc snap(s: Sess, t: Tbl) =
  ## sauvegarde complète de la structure pour annulation
  let k = Tbl()
  k[] = t[]
  k.ixs = t.ixs; k.fks = t.fks; k.checks = t.checks
  var cs: seq[ColInfo]
  for c in t.cols: (let n = ColInfo(); n[] = c[]; cs.add n)
  k.cols = cs
  let tt = t
  s.undo.add Undo(k: uProc, p: proc() = (tt[] = k[]; tt.inv = @[]; (for x in tt.ixs: x.dropIx); tt.autoIx.clear))
proc alterTable(s: Sess, st: Stmt) =
  let r = s.resolve(st.name)
  let t = s.findTbl(st.name)
  if t == nil: raise err(4902, "Cannot find the object \"" & st.name.join(".") & "\" because it does not exist or you do not have permissions.")
  let o = if t.isTemp: Obj(tbl: t) else: s.findObj(st.name)
  s.lockX(t)
  s.snap(t)
  t.inv = @[]
  case st.s
  of "ADD":
    let vac = t.live != t.alive.len   # lignes renumérotées : le contenu doit être rejournalisé
    t.vacuum
    let per = st.opts.optV("PERIOD")
    if per != "": t.period = per.split(',')
    for d in st.cdefs:
      if t.colIdx(d.name) >= 0: raise err(2705, "Column names in each table must be unique. Column name '" & d.name & "' in table '" & t.name & "' is specified more than once.")
      let c = s.mkCol(t, d, r.db)
      if t.cols.len >= 1024 and not (c.jeu or t.cols.anyIt(it.jeu)): raise err(1702, "ALTER TABLE failed because column '" & d.name & "' in table '" & t.name & "' exceeds the maximum of 1024 columns.")
      if not c.nullable and c.def == nil and t.live > 0 and not c.identity and c.gen == "" and c.typ.id != tTimestamp: raise err(4901, "ALTER TABLE only allows columns to be added that can contain nulls, or have a DEFAULT definition specified, or the column being added is an identity or timestamp column, or alternatively if none of the previous conditions are satisfied the table must be empty to allow addition of this column. Column '" & c.name & "' cannot be added to non-empty table '" & t.name & "' because it does not satisfy these conditions.")
      var nd = t.colFor(c.typ)
      let tc = s.tctx(t)
      let f = if c.computed: s.toT(s.compile(c.def, tc.sc), c.typ).f elif c.def != nil and not c.nullable: s.toT(s.compile(c.def, nil), c.typ).f else: nil
      for i in 0 ..< t.alive.len:
        var v = Null
        if c.identity: (t.lastId = (if t.idUsed: t.lastId + c.incr else: c.seed); t.idUsed = true; v = iv(t.lastId))
        elif c.gen == "START": v = dtv(nowUtcTicks())
        elif c.gen == "END": v = dtv(mkTicks(9999, 12, 31, 23, 59, 59, 9999999))
        elif f != nil: (tc.row = t.getRow(i); tc.c.cur[0] = addr tc.row; v = f(tc.c))
        nd.add v
      t.cols.add c; t.data.add nd
      for k in d.cons: s.addCons(t, k, true)
    for k in st.cons: s.addCons(t, k, true)
    inc t.ver
    s.logTable(r.db, o, st.cdefs.len > 0 or vac)
  of "DROPCOL":
    for x in st.names:
      let i = t.colIdx(x[1])
      if x[0] != "K" and i >= 0:
        for ix in t.ixs: (for k in ix.keys: (if k.c == i: raise err(5074, "The object '" & ix.name & "' is dependent on column '" & x[1] & "'.")))
        t.cols.delete i; t.data.delete i
        for ix in t.ixs: (for k in ix.keys.mitems: (if k.c > i: dec k.c)); (var nk: seq[int]; (for k in ix.incl: (if k != i: nk.add (if k > i: k - 1 else: k))); ix.incl = nk); ix.dropIx
        for f in t.fks: (for k in f.cols.mitems: (if k > i: dec k))
        t.autoIx.clear; inc t.ver
        s.logTable(r.db, o, true)
      else:
        var ok = false
        for k in 0 ..< t.ixs.len: (if ciEq(t.ixs[k].name, x[1]): (t.ixs.delete k; ok = true; break))
        for k in 0 ..< t.fks.len: (if ciEq(t.fks[k].name, x[1]): (t.fks.delete k; ok = true; break))
        for k in 0 ..< t.checks.len: (if ciEq(t.checks[k].name, x[1]): (t.checks.delete k; ok = true; break))
        for c in t.cols: (if ciEq(c.defName, x[1]): (c.def = nil; c.defName = ""; ok = true))
        if not ok and not st.flag: raise err(3728, "'" & x[1] & "' is not a constraint.")
        s.logTable(r.db, o)
  of "MASQUE":
    let i = t.colIdx(st.cols[0])
    if i < 0: raise err(4924, "ALTER TABLE ALTER COLUMN failed because column '" & st.cols[0] & "' does not exist in table '" & t.name & "'.")
    let ci = ColInfo(); ci[] = t.cols[i][]; ci.masque = st.s2
    t.cols[i] = ci; inc t.ver
    s.logTable(r.db, o)
  of "ALTERCOL":
    let d = st.cdefs[0]
    let i = t.colIdx(d.name)
    if i < 0: raise err(4924, "ALTER TABLE ALTER COLUMN failed because column '" & d.name & "' does not exist in table '" & t.name & "'.")
    t.vacuum
    var nt = if d.typName.len > 0: s.userType(d.typName) else: d.typ
    if nt.id in Strs and nt.collN == 0:
      let r = nt.avecColl(if t.isTemp and d.collate == "": srv.cfg.collation else: s.db.collation)
      if r.coll != 0: nt = r
    var nd = t.colFor(nt)
    let ot = t.cols[i].typ
    if t.cols[i].def != nil and not t.cols[i].computed and nt.id != ot.id:
      s.sink.info(5074, 1, 16, "The object '" & t.cols[i].defName & "' is dependent on column '" & d.name & "'.", st.line, s.frame.procName)
      raise err(4922, "ALTER TABLE ALTER COLUMN " & d.name & " failed because one or more objects access this column.", 16, 9)
    t.cols[i].nullable = d.nullable
    let ci = ColInfo(); ci[] = t.cols[i][]; ci.typ = nt
    let tmp = Tbl(name: t.name, schema: t.schema, cols: @[ci])
    for k in 0 ..< t.alive.len: nd.add coerce(tmp, 0, t.data[i].get(k), ot)
    t.cols[i] = ci; t.data[i] = nd
    for x in t.ixs: x.dropIx
    t.autoIx.clear; inc t.ver
    s.logTable(r.db, o, true)
  of "CHECKCON", "NOCHECKCON":
    let off = st.s[0] == 'N'
    for f in t.fks: (if st.cols[0].ciEq("ALL") or ciEq(f.name, st.cols[0]): f.disabled = off)
    for f in t.checks: (if st.cols[0].ciEq("ALL") or ciEq(f.name, st.cols[0]): f.disabled = off)
    s.logTable(r.db, o)
  of "SET":
    let v = st.opts.optV("SYSTEM_VERSIONING")
    if v.toUpperAscii.startsWith("OFF"): t.hist = @[]
    elif v != "":
      if v.toUpperAscii.contains("HISTORY_TABLE"): t.hist = v[v.find('=') + 1 .. ^1].split(',')[0].multiReplace(("(", ""), (")", ""), (" ", "")).split('.')
      else: t.hist = @[t.schema, "MSSQL_TemporalHistoryFor_" & $t.id]
      s.ensureHist(r.db, t)
    s.logTable(r.db, o)
  of "REBUILD":
    t.vacuum
    let c = st.opts.optV("DATA_COMPRESSION")
    if c != "": t.compress = c.toUpperAscii.strip
    s.logTable(r.db, o, true)
  of "SWITCH":
    let d = s.findTbl(st.names[0])
    if d == nil: raise err(4902, "Cannot find the object \"" & st.names[0].join(".") & "\".")
    if d.cols.len != t.cols.len: raise err(4943, "ALTER TABLE SWITCH statement failed because table '" & t.name & "' has " & $t.cols.len & " columns and table '" & d.name & "' has " & $d.cols.len & " columns.")
    s.lockX(d)
    var ids: seq[int32]
    let ps = strutils.splitWhitespace(st.s2)
    if ps.len >= 2 and ps[0].ciEq("PARTITION") and t.part.len > 1:
      let sch = r.db.objs.getOrDefault("$ps." & lc(t.part[0]))
      let pf = r.db.objs.getOrDefault("$pf." & lc(sch.pf))
      let pn = parseInt(ps[1])
      let ci = t.colIdx(t.part[1])
      for i in 0 ..< t.alive.len: (if t.alive[i] and partNo(pf, t.data[ci].get(i)) == pn: ids.add i.int32)
    else: (for i in 0 ..< t.alive.len: (if t.alive[i]: ids.add i.int32))
    for i in ids: (let v = t.getRow(i); s.putDel(t, i); discard s.putIns(d, v))
  else: discard

proc finishModule(s: Sess, st: Stmt, k: ObjK) =
  var r = s.resolve(st.name)
  let temp = k == oProc and st.name[^1].startsWith("#")
  if temp: r = (srv.dbs["tempdb"], "dbo", s.nomTemp(st.name[^1]))       # procédure temporaire : à la session, et dans tempdb
  let sch = s.schemaOk(r.db, r.schema)
  let old = r.db.objs.getOrDefault(okey(sch, r.name))
  if old != nil and not (st.orAlter or st.alter): raise err(2714, "There is already an object named '" & r.name & "' in the database.", 16, 3)
  if old == nil and st.alter: raise err(208, "Invalid object name '" & st.name.join(".") & "'.", 16, 6)
  if old != nil and old.k != k: raise err(2010, "Cannot perform alter on '" & st.name.join(".") & "' because it is an incompatible object type.")
  let o = Obj(id: (if old != nil: old.id else: newId()), k: k, schema: sch, name: r.name, created: (if old != nil: old.created else: nowTicks()), modified: nowTicks())
  o.text = st.src[].strip(leading = false)      # tout le lot, commentaires de tête compris : mêmes numéros de ligne que l'original
  if temp: o.start = s.id
  # conserve CREATE dans le texte enregistré
  o.st = st
  if s.guillemets: o.inc = TexteGuillemets
  if st.alter:
    let i = o.text.toUpperAscii.find("ALTER", st.pos)
    o.text = o.text[0 ..< i] & "CREATE" & o.text[i + 5 .. ^1]
  if k == oTrig:
    let tr = s.resolve(st.names[0])
    let po = s.findObj(st.names[0])
    if po == nil or po.k notin {oTable, oView}: raise err(8197, "The object '" & st.names[0].join(".") & "' does not exist or is invalid for this operation.")
    if st.s == "AFTER" and po.k == oView: raise err(208, "Invalid object name '" & st.names[0].join(".") & "'.")
    o.parent = okey(po.schema, po.name); discard tr
  if k == oView:
    let fr = s.frame
    s.frame = Frame(vars: initTable[string, VarBox](), obj: o, identity: Null, ret: Null)
    try: discard s.describe(st.sel, nil) finally: s.frame = fr
  s.addObj(r.db, o)
proc creerSynonyme(s: Sess, st: Stmt) =
  if st.cols.estDistant: discard objLie(st.cols[0])
  if st.name[^1].startsWith("#") or st.cols[^1].startsWith("#"): raise err(1086, "Un synonyme ne désigne pas une table temporaire.")
  let r = s.resolveBrut(st.name)
  let sch = s.schemaOk(r.db, r.schema)
  if okey(sch, r.name) in r.db.objs: raise err(2714, "There is already an object named '" & r.name & "' in the database.", 16, 3)
  avecSyn = true
  s.addObj(r.db, Obj(id: newId(), k: oSyn, schema: sch, name: r.name, chemin: st.cols, pf: st.cols.mapIt(if it == "": "" else: "[" & it.replace("]", "]]") & "]").join("."), created: nowTicks(), modified: nowTicks()))
proc sansSynonyme(s: Sess, st: Stmt) =
  ## un synonyme sert aux données, non aux définitions : elles agiraient à l'insu de l'auteur sur l'objet désigné
  proc est(nm: seq[string]): bool =
    if nm.len == 0 or nm[^1].startsWith("#"): return false
    let o = s.findObjBrut(nm)
    o != nil and o.k == oSyn
  case st.k
  of sCreateTable, sCreateView, sCreateProc, sCreateFunc, sCreateSeq: (if est(st.name): raise err(2714, "There is already an object named '" & st.name[^1] & "' in the database.", 16, 3))
  of sSelect: (if st.sel != nil and est(st.sel.into): raise err(2714, "There is already an object named '" & st.sel.into[^1] & "' in the database.", 16, 3))
  of sAlterTable, sCreateIndex, sTruncate, sAlterIndex, sFulltext: (if est(st.name): raise err(1088, "Cannot find the object \"" & st.name.join(".") & "\" because it does not exist or you do not have permissions. (c'est un synonyme)"))
  of sCreateTrig, sTrigState: (if st.names.len > 0 and est(st.names[0]): raise err(1088, "Cannot find the object \"" & st.names[0].join(".") & "\" because it does not exist or you do not have permissions. (c'est un synonyme)"))
  else: discard

proc viewCols(s: Sess, o: Obj): seq[RCol] =
  let fr = s.frame
  s.frame = Frame(vars: initTable[string, VarBox](), obj: o, identity: Null, ret: Null)
  try: result = s.describe(o.st.sel, nil) except SqlErr: result = @[]
  finally: s.frame = fr
  for i, n in o.st.cols: (if i < result.len: result[i].name = n)

proc createIndex(s: Sess, st: Stmt) =
  let r = s.resolve(st.name)
  let o = if st.name[^1].startsWith("#"): nil else: s.findObj(st.name)
  if o != nil and o.k == oView:
    if o.tbl == nil:
      if not (st.con.kind == "UQ" and st.con.clustered): raise err(1940, "Cannot create index on view '" & o.name & "'. It does not have a unique clustered index.")
      let t = Tbl(id: newId(), schema: o.schema, name: o.name, isView: true)
      for c in s.viewCols(o): t.cols.add ColInfo(name: c.name, typ: c.typ, nullable: true, masque: (if '|' in c.mq: c.mq.split('|', 1)[1] else: ""))
      t.initData
      s.addIndex(t, st.con); t.ixs[^1].uq = false; o.tbl = t
      s.undo.add Undo(k: uProc, p: proc() = o.tbl = nil)
      s.refreshView(o)
    else: (s.addIndex(o.tbl, st.con); o.tbl.ixs[^1].uq = false)
    s.wal.wObj(r.db, o)
    return
  let t = s.findTbl(st.name)
  if t == nil: raise err(1088, "Cannot find the object \"" & st.name.join(".") & "\" because it does not exist or you do not have permissions.")
  s.lockX(t)
  if st.con.opts.optV("DROP_EXISTING").ciEq("ON"):
    for i in 0 ..< t.ixs.len: (if ciEq(t.ixs[i].name, st.con.name): (let x = t.ixs[i]; t.ixs.delete i; s.undo.add Undo(k: uProc, p: proc() = t.ixs.add x); break))
  s.addIndex(t, st.con)
  t.ixs[^1].uq = false          # un index unique n'est pas une contrainte : erreur 2601 et non 2627
  if o != nil: s.logTable(r.db, o)

proc dropAny(s: Sess, st: Stmt) =
  for nm in st.names:
    template miss(kind: string) =
      if st.flag: continue
      raise err(3701, "Cannot drop the " & kind & " '" & nm.join(".") & "', because it does not exist or you do not have permission.", 11, 5)
    case st.s
    of "TABLE":
      if nm[^1].startsWith("#"):
        var f = s.frame
        var ok = false
        while f != nil:
          if lc(nm[^1]) in f.temps: f.temps.del lc(nm[^1]); ok = true; break
          f = f.parent
        if not ok and nm[^1].startsWith("##") and okey("dbo", nm[^1]) in srv.dbs["tempdb"].objs: srv.dbs["tempdb"].objs.del okey("dbo", nm[^1]); ok = true
        if not ok: miss("table")
        continue
      let r = s.resolveBrut(nm)
      let o = s.findObjBrut(nm)
      if o == nil or o.k != oTable: miss("table")
      if o.tbl.hist.len > 0: raise err(13552, "Drop table operation failed on table '" & s.db.name & "." & o.schema & "." & o.name & "' because it is not a supported operation on system-versioned temporal tables.")
      for (c, f) in s.children(o.tbl): (if c != o.tbl: raise err(3726, "Could not drop object '" & nm.join(".") & "' because it is referenced by a FOREIGN KEY constraint."))
      s.lockX(o.tbl)
      if o.tbl.memOpt: srv.memOltp -= o.tbl.bytes
      let k = okey(o.schema, o.name)
      var tr: seq[string]
      for kk, x in r.db.objs: (if x.k == oTrig and x.parent == k: tr.add kk)
      for x in tr: s.delObj(r.db, x)
      s.delObj(r.db, k)
    of "VIEW", "PROCEDURE", "PROC", "FUNCTION", "TRIGGER", "SEQUENCE", "SYNONYM":
      let temp = st.s in ["PROCEDURE", "PROC"] and nm[^1].startsWith("#")
      let r = (if temp: (db: srv.dbs["tempdb"], schema: "dbo", name: s.nomTemp(nm[^1])) else: s.resolveBrut(nm))
      let o = (if temp: r.db.objs.getOrDefault(okey("dbo", r.name)) else: s.findObjBrut(nm))
      let w = (case st.s
        of "VIEW": oView
        of "FUNCTION": oFunc
        of "TRIGGER": oTrig
        of "SEQUENCE": oSeq
        of "SYNONYM": oSyn
        else: oProc)
      if o == nil or o.k != w: miss(st.s.toLowerAscii)
      s.delObj(r.db, okey(o.schema, o.name))
    of "INDEX":
      let vo = s.findObjBrut(nm[1 .. ^1])
      let t = (if nm[^1].startsWith("#"): s.findTbl(nm[1 .. ^1]) elif vo != nil and vo.k == oTable: vo.tbl else: nil)
      if t == nil and (vo == nil or vo.tbl == nil): miss("index")
      let tt = if t != nil: t else: vo.tbl
      var ok = false
      for i in 0 ..< tt.ixs.len:
        if ciEq(tt.ixs[i].name, nm[0]):
          let x = tt.ixs[i]
          if x.pk: raise err(3723, "An explicit DROP INDEX is not allowed on index '" & nm.join(".") & "'. It is being used for PRIMARY KEY constraint enforcement.")
          s.lockX(tt)
          tt.ixs.delete i; ok = true
          s.undo.add Undo(k: uProc, p: proc() = tt.ixs.add x)
          break
      if not ok: miss("index")
      if vo != nil and vo.k == oView: (if tt.ixs.len == 0: vo.tbl = nil); s.wal.wObj(s.db, vo)
      elif not tt.isTemp: s.logTable(s.resolveBrut(nm[1 .. ^1]).db, vo)
    of "SCHEMA":
      let i = s.db.schemas.find(nm[0])
      let nomSch = nm[0]
      if i < 0: miss("schema")
      for o in s.db.objs.values: (if ciEq(o.schema, nm[0]): raise err(3729, "Cannot drop schema '" & nm[0] & "' because it is being referenced by object '" & o.name & "'."))
      let d = s.db
      s.secuChange(d, proc() =
        # les schémas se désignent par leur rang : ceux qui suivent reculent d'une place
        for j in countdown(d.secu.perms.high, 0):
          if d.secu.perms[j].cls == 'C':
            if d.secu.perms[j].maj == i + 1: d.secu.perms.delete j
            elif d.secu.perms[j].maj > i + 1: dec d.secu.perms[j].maj
        d.schemas.delete i
        s.undo.add Undo(k: uProc, p: proc() = d.schemas.insert(nomSch, i)))
    of "DATABASE":
      let d = findDb(nm[0])
      if d == nil: miss("database")
      atomicInc srv.verSecu
      if d.id <= 4: raise err(3708, "Cannot drop the database '" & nm[0] & "' because it is a system database.")
      if d == s.db: raise err(3702, "Cannot drop database \"" & nm[0] & "\" because it is currently in use.")
      srv.dbs.del lc(nm[0]); s.wal.add 'b'; s.wal.wS nm[0]
      majGarde()
    of "TYPE": (let k = "$type." & lc(nm[^1]); (if k notin s.db.objs: miss("type")); s.delObj(s.db, k))
    of "PARTITION FUNCTION": (let k = "$pf." & lc(nm[^1]); (if k notin s.db.objs: miss("partition function")); s.delObj(s.db, k))
    of "PARTITION SCHEME": (let k = "$ps." & lc(nm[^1]); (if k notin s.db.objs: miss("partition scheme")); s.delObj(s.db, k))
    else: raise err(50000, "DROP " & st.s & " n'est pas pris en charge.")
proc logDb(s: Sess, d: Db) =
  s.wal.add 'B'; s.wal.wS d.name; s.wal.wI d.id; s.wal.wI d.created; s.wal.wI d.compat; s.wal.wL d.schemas; s.wal.wFlags d

# ---- procédures et fonctions ----
proc newFrame*(s: Sess, o: Obj, name: string, parent: Frame): Frame = Frame(vars: initTable[string, VarBox](), obj: o, procName: name, parent: parent, identity: Null, ret: Null, caller: s.frame)
proc hoist(s: Sess, l: seq[Stmt]) =
  ## les déclarations valent pour tout le lot
  for x in l:
    if x == nil: continue
    if x.k == sDeclare:
      for p in x.params:
        if p.name in s.frame.vars: raise err(134, "The variable name '" & p.name & "' has already been declared. Variable names must be unique within a query batch or stored procedure.", 15)
        let t = if p.typName.len > 0: s.userType(p.typName) else: p.typ
        let b = VarBox(t: t, v: Null)
        if t.id == tTable:
          var d: Stmt
          for y in x.body: (if y.name[0] == p.name: d = y)
          if d != nil: b.tbl = s.buildTable(d, p.name, "", s.db)
          else:
            let o = s.db.objs["$type." & lc(p.typName[^1])]
            b.tbl = s.buildTable(o.st, p.name, "", s.db)
          b.tbl.isVar = true; b.tbl.initData
        s.frame.vars[p.name] = b
    s.hoist(x.body); s.hoist(x.els)
proc callScalar(s: Sess, o: Obj, args: seq[Value]): Value =
  if s.nest >= 32: raise err(217, "Maximum stored procedure, function, trigger, or view nesting level exceeded (limit 32).")
  let f = s.newFrame(o, o.name, nil)
  for i, p in o.st.params: f.vars[p.name] = VarBox(t: (if p.typName.len > 0: s.userType(p.typName) else: p.typ), v: args[i])
  let (fr, rc, sk) = (s.frame, s.rowcount, s.sink)
  s.frame = f; inc s.nest; inc s.inExpr
  try:
    s.stat("udf" & o.name, "Fonction scalaire", o.schema & "." & o.name):
      s.enTantQue(o):
        s.hoist(o.st.body)
        discard s.runBody(o.st.body)
    result = f.ret
  finally: s.frame = fr; dec s.nest; dec s.inExpr; s.rowcount = rc; s.sink = sk
proc tableFunc(s: Sess, o: Obj, args: seq[Value], alias: string): Rel =
  let f = s.newFrame(o, o.name, nil)
  for i, p in o.st.params: f.vars[p.name] = VarBox(t: p.typ, v: args[i])
  let (fr, rc) = (s.frame, s.rowcount)
  s.frame = f; inc s.nest; inc s.inExpr
  try:
    s.stat("tf" & o.name, "Fonction table", o.schema & "." & o.name):
      if o.st.s == "IF":
        let q = (if s.tvfQ != nil and s.dry == 0: s.tvfQ else: o.st.sel)
        s.tvfQ = nil
        result = s.execSelect(q, nil, newCtx(s))
      else:
        let d = Stmt(k: sCreateTable, cdefs: o.st.cdefs, cons: o.st.cons)
        let t = s.buildTable(d, o.st.s2, "", s.db)
        t.isVar = true; t.initData
        f.vars[o.st.s2] = VarBox(t: ty(tTable), tbl: t, v: Null)
        if s.dry == 0:
          s.enTantQue(o):
            s.hoist(o.st.body)
            discard s.runBody(o.st.body)
        result = relOf(@[])
        for c in t.cols: result.cols.add RCol(name: c.name, typ: c.typ, nullable: c.nullable)
        for i in 0 ..< t.alive.len: (if t.alive[i]: result.rows.add t.getRow(i))
      if n != nil: n.outp += result.rows.len
  finally: s.frame = fr; dec s.nest; dec s.inExpr; s.rowcount = rc
type Arg* = tuple[name: string, v: Value, t: SqlType, box: VarBox]
proc appelDistant(s: Sess, d: seq[string], args: seq[Arg]): int
proc optionsSet(s: Sess): auto =
  ## options SET : une procédure, un déclencheur, un texte dynamique les rend comme il les a trouvées
  (s.nocount, s.xabort, s.fmtonly, s.noexec, s.implicit, s.concatNullOff, s.rcLimit, s.isolation, s.lockTimeout, s.datefirst, s.lang, s.textsize, s.prio, s.statIo, s.statTime, s.idInsert)
proc rendreOptions(s: Sess, o: auto) =
  (s.nocount, s.xabort, s.fmtonly, s.noexec, s.implicit, s.concatNullOff, s.rcLimit, s.isolation, s.lockTimeout, s.datefirst, s.lang, s.textsize, s.prio, s.statIo, s.statTime, s.idInsert) = o
proc runProc(s: Sess, o: Obj, args: seq[Arg]): int =
  if s.nest >= 32: raise err(217, "Maximum stored procedure, function, trigger, or view nesting level exceeded (limit 32).")
  let f = s.newFrame(o, o.name, s.frame)
  let ps = o.st.params
  var seen = newSeq[bool](ps.len)
  for i, a in args:
    var k = -1
    if a.name != "": (for j, p in ps: (if p.name == a.name: k = j); (if k < 0: raise err(8145, a.name & " is not a parameter for procedure " & o.name & ".")))
    else: (k = i; (if k >= ps.len: raise err(8144, "Procedure or function " & o.name & " has too many arguments specified.")))
    let t = if ps[k].typName.len > 0: s.userType(ps[k].typName) else: ps[k].typ
    let b = VarBox(t: t, v: Null)
    if t.id == tTable: b.tbl = (if a.box != nil: a.box.tbl else: nil)
    elif a.t.id == tTable and a.v.isNull: b.v = (if ps[k].def == nil: Null else: s.toT(s.compile(ps[k].def, nil), t).f(newCtx(s)))   # DEFAULT
    else:
      try: b.v = nu(convertTo(a.v, a.t, t))
      except SqlErr as e: raise (if t.id == tXml: e else: err(8114, "Error converting data type " & a.t.baseName & " to " & t.baseName & "."))
    f.vars[ps[k].name] = b; seen[k] = true
  for j, p in ps:
    if not seen[j]:
      let t = if p.typName.len > 0: s.userType(p.typName) else: p.typ
      if p.def == nil and t.id != tTable: raise err(201, "Procedure or function '" & o.name & "' expects parameter '" & p.name & "', which was not supplied.", 16, 4)
      f.vars[p.name] = VarBox(t: t, v: (if p.def == nil: Null else: s.toT(s.compile((if p.def.k == ekCol: litE(sv(p.def.parts[0]), ty(tVarchar, 100)) else: p.def), nil), t).f(newCtx(s))))
  let fr = s.frame
  let tr0 = s.tran
  let opts = s.optionsSet
  s.frame = f; inc s.nest
  try:
    s.stat("proc" & o.name, "Procédure", o.schema & "." & o.name):
      s.enTantQue(o):
        s.hoist(o.st.body)
        discard s.runBody(o.st.body)
  finally:
    s.frame = fr; dec s.nest; s.rendreOptions(opts)
  for i, a in args:
    if a.box != nil and a.box.tbl == nil:
      let k = if a.name != "": a.name else: ps[i].name
      a.box.v = convertTo(f.vars[k].v, f.vars[k].t, a.box.t)
  if s.tran != tr0 and tr0 > 0 and s.tran == 0 or s.tran > tr0 and not (s.implicit and tr0 == 0):          # une transaction implicite commencée ici reste ouverte
    let e = err(266, "Transaction count after EXECUTE indicates a mismatching number of BEGIN and COMMIT statements. Previous count = " & $tr0 & ", current count = " & $s.tran & ".", 16, 2)
    s.sink.info(e.num, e.state, e.sev, e.msg, s.lineNo, o.name)
  if f.ret.isNull: 0 else: convertTo(f.ret, ty(tNull), ty(tInt)).i.int

proc execDyn(s: Sess, sql: string, f: Frame) =
  let fr = s.frame
  let opts = s.optionsSet
  s.frame = f; inc s.nest
  new f.src; f.src[] = sql
  let db = s.db
  let (idAv, basAv, nAv) = (s.ident, s.basId, s.pileId.len)
  s.basId = nAv
  try:
    s.stat("dyn", "SQL dynamique", ""):
      if n != nil: n.detail = short(sansSecret(sql))
      let l = parseBatch(sql)
      s.hoist(l)
      discard s.runBody(l)
  finally:
    s.frame = fr; dec s.nest; s.rendreOptions(opts); s.db = db
    s.basId = basAv; s.pileId.setLen nAv
    if s.ident != idAv: s.nouvelleIdentite(idAv)
proc paramDefs*(sql: string): seq[Param] =
  if sql.strip == "": return
  var p = initParser(sql)
  p.paramList
proc curseurApi(s: Sess, nm: string, args: seq[Arg]): int
proc fermerApis(s: Sess)
proc requetePreparee(s: Sess, nm: string, args: seq[Arg]): int =
  ## sp_prepare, sp_execute, sp_prepexec, sp_unprepare
  proc manque(n: int, quoi: string) = (if args.len < n: raise err(201, "Procedure or function '" & nm & "' expects parameter '" & quoi & "', which was not supplied."))
  case nm
  of "sp_prepare", "sp_prepexec":
    manque(3, "@stmt")
    inc s.nextPrep
    let h = s.nextPrep
    s.prepared[h] = ((if args[1].v.isNull: "" else: toStr(args[1].v, args[1].t)), toStr(args[2].v, args[2].t))
    if args[0].box != nil: (args[0].box.v = iv(h); args[0].box.t = ty(tInt))
    if nm == "sp_prepexec":
      var a2 = @[args[2], ("", sv(s.prepared[h].params), ty(tNVarchar, -1), VarBox(nil))]
      for x in args[3 .. ^1]: a2.add x
      a2[0].name = ""
      return s.callProc(@["sp_executesql"], a2)
  of "sp_execute":
    manque(1, "@handle")
    let h = args[0].v.i.int
    if args[0].v.isNull or h notin s.prepared: raise err(8179, "Could not find prepared statement with handle " & $h & ".")
    var a2: seq[Arg] = @[("", sv(s.prepared[h].sql), ty(tNVarchar, -1), VarBox(nil)), ("", sv(s.prepared[h].params), ty(tNVarchar, -1), VarBox(nil))]
    for x in args[1 .. ^1]: a2.add x
    return s.callProc(@["sp_executesql"], a2)
  else:
    manque(1, "@handle")
    if args[0].v.isNull or args[0].v.i.int notin s.prepared: raise err(8179, "Could not find prepared statement with handle " & (if args[0].v.isNull: "0" else: $args[0].v.i) & ".")
    s.prepared.del args[0].v.i.int
proc callProc*(s: Sess, name: seq[string], args: seq[Arg]): int =
  let nm = lc(name[^1])
  if nm in ["sp_prepare", "sp_execute", "sp_prepexec", "sp_unprepare"]: return s.requetePreparee(nm, args)
  if nm.startsWith("sp_cursor"):
    let q = s.curseurApi(nm, args)
    if q != low(int): return q
  if nm == "sp_executesql":
    if args.len == 0: raise err(201, "Procedure or function 'sp_executesql' expects parameter '@statement', which was not supplied.")
    let f = s.newFrame(s.frame.obj, "", s.frame)
    if args[0].v.isNull: return 0
    if args.len > 1:
      let ps = paramDefs(toStr(args[1].v, args[1].t))
      for i, p in ps:
        var a: Arg
        var ok = false
        for j in 2 ..< args.len: (if args[j].name == p.name or (args[j].name == "" and j - 2 == i): (a = args[j]; ok = true))
        let t = if p.typName.len > 0: s.userType(p.typName) else: p.typ
        if not ok and p.def == nil: raise err(8178, "The parameterized query '" & sub(toStr(args[1].v, args[1].t), 1, 60) & "' expects the parameter '" & p.name & "', which was not supplied.")
        let b = VarBox(t: t, v: (if ok: convertTo(a.v, a.t, t) else: s.evalK(p.def)))
        if t.id == tTable and a.box != nil: b.tbl = a.box.tbl
        f.vars[p.name] = b
      s.execDyn(toStr(args[0].v, args[0].t), f)
      for i, p in ps:
        for j in 2 ..< args.len: (if (args[j].name == p.name or (args[j].name == "" and j - 2 == i)) and args[j].box != nil and args[j].box.tbl == nil: args[j].box.v = convertTo(f.vars[p.name].v, f.vars[p.name].t, args[j].box.t))
    else: s.execDyn(toStr(args[0].v, args[0].t), f)
    return 0
  let dist = s.distant(name)
  if dist.len > 0: return s.appelDistant(dist, args)
  if nm.startsWith("#"):
    let o = srv.dbs["tempdb"].objs.getOrDefault(okey("dbo", s.nomTemp(name[^1])))
    if o != nil and o.k == oProc: return s.runProc(o, args)
  let o = s.findObj(name)
  if o != nil and o.k == oProc:
    let r = s.resolve(name)
    s.exige("EXECUTE", r.db, o)
    let db = s.db
    s.db = r.db
    try: return s.runProc(o, args) finally: s.db = db
  if o != nil and o.k == oFunc and o.st.s == "FN":
    # EXEC @r = fonction … : la valeur rendue a le type de la fonction
    let ps = o.st.params
    var e = Expr(k: ekFunc, s: o.name.toUpperAscii, parts: @[o.schema, o.name], src: new string)
    for p in ps: e.a.add Expr(k: ekCol, parts: @["default"], src: e.src)
    for i, a in args:
      var k = -1
      if a.name != "": (for j, p in ps: (if p.name == a.name: k = j); (if k < 0: raise err(8145, a.name & " is not a parameter for procedure " & o.name & ".")))
      else: (k = i; (if k >= ps.len: raise err(8144, "Procedure or function " & o.name & " has too many arguments specified.")))
      e.a[k] = Expr(k: ekLit, val: a.v, typ: a.t, src: e.src)
    let ce = s.compile(e, nil)
    let v = ce.f(newCtx(s))
    s.rendu = (v, ce.t)
    return 0
  if name.len >= 3 and name[^3] != "" and nm.startsWith("sp_") and lc(name[^2]) in ["sys", "dbo", ""]:
    # base.sys.sp_… : la procédure système travaille dans cette base
    let d = findDb(name[^3])
    if d == nil: raise err(911, "Database '" & name[^3] & "' does not exist. Make sure that the name is entered correctly.")
    if not s.accede(d): raise err(916, "The server principal \"" & s.user & "\" is not able to access the database \"" & d.name & "\" under the current security context.", 14)
    if d != s.db:
      let db = s.db
      s.db = d
      try: return s.callProc(@[name[^1]], args) finally: s.db = db
  let r = (if nm in Constats: (block:
    arreter()                           # l'état des autres sessions est lu monde arrêté
    try: s.sysProc(nm, args) finally: repartir()) else: s.sysProc(nm, args))
  if r == low(int): raise err(2812, "Could not find stored procedure '" & name.join(".") & "'.", 16, 62)
  r

proc fmtMsg(f: string, a: seq[Value]): string =
  var i = 0
  var k = 0
  while i < f.len:
    if f[i] == '%' and i + 1 < f.len:
      var j = i + 1
      while j < f.len and f[j] in Digits + {'-', '+', '#', ' ', '.', '*', 'l', 'I', 'h'}: inc j
      if j < f.len and f[j] in {'d', 'i', 'u', 's', 'x', 'X', 'o'}:
        let w = f[i+1 ..< j].filterIt0({'0'..'9'})
        var x = if k < a.len: (if a[k].isNull: "(null)" elif f[j] in {'x', 'X'} and a[k].kind == vInt: (let r = toHex(a[k].i).strip(trailing = false, chars = {'0'}); let h = (if r == "": "0" else: r); if f[j] == 'x': h.toLowerAscii else: h) else: toStr(a[k], ty(tVarchar, -1))) else: "(null)"
        if w != "": x = (if '-' in f[i+1 ..< j]: alignLeft(x, parseInt(w)) else: align(x, parseInt(w), (if w[0] == '0': '0' else: ' ')))
        result.add x; inc k; i = j + 1; continue
      if f[i+1] == '%': result.add '%'; i += 2; continue
    result.add f[i]; inc i
proc filterIt0(s: string, c: set[char]): string = (for x in s: (if x in c: result.add x))

proc cursorOf(s: Sess, n: string): Cursor =
  if n.startsWith("@"): (let b = s.findVar(n); (if b.cur == nil: raise err(16950, "The variable '" & n & "' does not currently have a cursor allocated to it.")); return b.cur)
  var f = s.frame
  while f != nil:
    if n in f.cursors: return f.cursors[n]
    f = f.parent
  raise err(16916, "A cursor with the name '" & n & "' does not exist.")

const AbortNums = [102, 105, 137, 156, 195, 207, 208, 209, 213, 241, 242, 245, 248, 8114, 4104, 8120, 206, 402, 529, 217, 1205, 3960, 3951, 3952, 3930, 3609, 2812, 107, 113, 120, 130, 147, 174, 178, 116, 3621, 911, 0]
proc isAbort(s: Sess, e: SqlErr): bool = e.abat or s.xabort and e.sev > 10 or e.num in AbortNums or e.sev >= 20 or s.halted

proc stName(st: Stmt): string =
  case st.k
  of sSelect: "SELECT"
  of sInsert: "INSERT"
  of sUpdate: "UPDATE"
  of sDelete: "DELETE"
  of sMerge: "MERGE"
  of sIf: "IF"
  of sWhile: "WHILE"
  of sExec, sExecStr: "EXEC"
  of sSetVar: "SET"
  of sTry: "TRY"
  of sBlock: "BEGIN"
  of sCreateIndex: "CREATE INDEX"
  of sCreateTable: "CREATE TABLE"
  of sDrop: "DROP"
  else: ($st.k)[1 .. ^1].toUpperAscii

proc codeCmd(st: Stmt): int =
  ## code de commande que porte la fin d'une définition (DONE), tel que le nomment les pilotes
  case st.k
  of sCreateTable: 0xC6
  of sAlterTable: 0xD8
  of sCreateIndex: 0xC8
  of sAlterIndex: 0xC8
  of sCreateView: (if st.alter: 0xCF else: 0xCF)
  of sCreateProc: 0xDE
  of sCreateFunc: 0xB2
  of sCreateTrig: 0xDD
  of sCreateSeq: 0x133
  of sCreateType: 0x111
  of sCreateDb: 0xCB
  of sAlterDb: 0xD7
  of sPartFunc: 0x129
  of sPartScheme: 0x12B
  of sDroit: 0xCD
  of sTruncate: 0xE4
  of sCreateSchema: 0xAF
  of sFulltext: 0x126
  of sDrop: (case st.s
    of "TABLE": 0xC7
    of "VIEW": 0xD0
    of "PROCEDURE", "PROC": 0xDF
    of "FUNCTION": 0xB3
    of "TRIGGER": 0xE1
    of "INDEX": 0xC9
    of "SCHEMA": 0xB0
    of "DATABASE": 0xCC
    of "TYPE": 0x110
    else: 0xC7)
  else: 0
proc runOne(s: Sess, st: Stmt): Flow
var tryDepth {.threadvar.}: int
proc annoncerSeules(s: Sess, q: Select, e: SqlErr) =
  ## comme SQL Server : quand le calcul de la première ligne échoue, ses colonnes sont déjà annoncées
  if not s.sink.direct or s.inExpr > 0 or s.dry > 0 or s.cancel or s.halted or s.victim or s.fmtonly: return
  if e.num notin [220, 232, 241, 242, 245, 517, 535, 537, 1222, 3623, 8114, 8115, 8134]: return
  for it in q.items: (if it.setVar != "": return)
  inc s.dry
  var d: Rel
  try: d = s.execSelect(q, nil, newCtx(s), top = true)
  except CatchableError: discard
  finally: dec s.dry
  if d != nil and d.cols.len > 0:
    s.sink.meta(d.cols)
    if tryDepth > 0: s.sink.done(-1, 0xC1)          # l'erreur sera traitée par CATCH : ce résultat vide compte pour un
const CoulerPas = (when defined(petits): 2 else: 4096)
type Coulee = object
  t: Tbl                      ## la table découpée en tranches
  src: Src
  directe: bool               ## nommée dans la requête elle-même, pas dans une vue
  autres: int                 ## lignes des autres tables, relues à chaque tranche
  tables: seq[tuple[parts: seq[string], t: Tbl]]
proc convient(e: Expr): bool =
  ## calculable tranche par tranche, avec le même résultat
  var ok = e.sure
  walk(e, proc(x: Expr): bool =
    if x.k == ekFunc and x.s in ["GETDATE", "CURRENT_TIMESTAMP", "GETUTCDATE", "SYSDATETIME", "SYSUTCDATETIME"]: ok = false
    ok)
  ok
proc aCouler(s: Sess, q: Select, c: var Coulee, libre: bool, p: int, brut = false): bool =
  ## toutes les tables de cette requête, et la plus grande de celles que l'on peut découper : ni répétée, ni du côté facultatif d'une jointure
  if q == nil or p > 8 or q.setop != "" or q.ctes.len > 0 or q.group.len > 0 or q.groupSets.len > 0 or q.having != nil or q.isDist or q.top != nil or q.offset != nil or q.fetch != nil: return
  if q.forKind != "" or q.items.len == 0 or q.frm.len == 0 or p > 0 and q.ord.len > 0: return
  for it in q.items: (if it.setVar != "" or it.e.k != ekStar and not convient(it.e): return)
  if q.where != nil and not convient(q.where): return
  proc voir(c: var Coulee, x: Src, libre: bool): bool =
    if x == nil: return true
    case x.k
    of tsName, tsVar:
      if x.asOf != nil or x.asOfAll: return
      if x.k == tsName and (x.parts.len == 0 or x.parts.len > 3): return
      if x.k == tsName and x.hints.len > 0 and brut: return
      var t: Tbl
      if x.k == tsVar: (try: t = s.findVar(x.parts[0]).tbl except SqlErr: discard)
      else:
        let o = (try: s.findObj(x.parts) except SqlErr: nil)
        if o != nil and o.k == oView:
          if o.st == nil or o.st.sel == nil or s.masques: return
          return s.aCouler(o.st.sel, c, libre, p + 1)
        t = (try: s.findTbl(x.parts) except SqlErr: nil)
      if t == nil or t.isView or t.memOpt or c.tables.anyIt(it.t == t): return
      if x.k == tsName: c.tables.add (x.parts, t) else: c.tables.add (@[], t)
      if libre and x.k == tsName and (c.t == nil or t.live > c.t.live):
        if c.t != nil: c.autres += c.t.live
        c.t = t; c.src = x; c.directe = p == 0
      else: c.autres += t.live
      return true
    of tsSub: return s.aCouler(x.sel, c, libre, p + 1)
    of tsJoin:
      if x.on != nil and not convient(x.on): return
      case x.jk
      of jInner, jCross: return voir(c, x.l, libre) and voir(c, x.r, libre)
      of jLeft: return voir(c, x.l, libre) and voir(c, x.r, false)
      of jRight: return voir(c, x.l, false) and voir(c, x.r, libre)
      of jFull: return false
    else: return false
  for x in q.frm: (if not voir(c, x, libre): return)
  true
proc couler(s: Sess, q: Select): bool =
  ## SELECT d'une seule table, sans regroupement ni tri à faire : les lignes partent par tranches, au lieu d'être toutes calculées
  ## d'abord. Le client reçoit celles qui précèdent une ligne verrouillée ou un calcul impossible, la mémoire reste bornée, et la table
  ## est rendue aux écrivains pendant l'envoi. Faux : à exécuter comme d'habitude
  if not s.sink.direct or s.inExpr > 0 or s.dry > 0 or s.statsOn and not s.sonde or s.planVrai != '\0' or s.fmtonly or s.rcLimit > 0 or s.candidats.t != nil or s.ridsCur.len > 0: return
  var k: Coulee
  if not s.aCouler(q, k, true, 0): return
  let (src, t) = (k.src, k.t)
  if t == nil or t.live == 0: return
  let seule = k.tables.len == 1 and k.directe
  # les autres tables sont relues à chaque tranche : il faut qu'elles pèsent peu à côté de celle-ci
  if not seule and (t.live < CoulerPas * 4 or k.autres > max(t.live div 3, 1000)): return
  let lec = s.lecture(t, src.hints, false)
  if lec.k notin {lecLibre, lecSale, lecValide, lecRepet} or lec.saute or lec.tab != {}: return
  if q.ord.len > 0:
    # ORDER BY : seulement selon l'index cluster, et si les lignes sont déjà dans cet ordre, comme dans une table remplie au fil de sa clé.
    # Sans index, SQL Server trie : il ne rend rien avant d'avoir tout lu
    if t.live > 2_000_000 or q.ord.len > 4 or not k.directe: return
    var ixo: Index
    for x in t.ixs: (if x.clustered and not x.column and not x.disabled: ixo = x)
    if ixo == nil or q.ord.len > ixo.keys.len: return
    for i, o in q.ord: (if o.e.k != ekCol or not ciEq(o.e.parts[^1], t.cols[ixo.keys[i].c].name): return)
    var cs: seq[int]
    for o in q.ord:
      if o.desc or o.e.k != ekCol or o.e.parts.len > 2: return
      if not seule and (o.e.parts.len != 2 or not ciEq(o.e.parts[0], src.alias)): return
      let k = t.colIdx(o.e.parts[^1])
      if k < 0 or t.cols[k].typ.id notin Ints + {tDate, tDateTime, tDateTime2, tSmallDT}: return
      for it in q.items: (if it.alias != "" and ciEq(it.alias, o.e.parts[^1]) and not (it.e.k == ekCol and ciEq(it.e.parts[^1], o.e.parts[^1])): return)
      cs.add k
    let cle = hash(cs)
    prendreIndex()
    let vu = t.ordrePhys
    rendreIndex()
    if vu.ver == t.ver and vu.ix == cle: (if not vu.ok: return)
    else:
      var ok = true
      var av = newSeq[Value](cs.len)
      var premier = true
      for r in 0 ..< t.alive.len:
        if not t.alive[r]: continue
        var c = (if premier: 1 else: 0)
        for i, k in cs:
          let v = t.data[k].get(r)
          if c == 0: c = (if v.isNull: (if av[i].isNull: 0 else: -1) elif av[i].isNull: 1 else: compare(v, av[i]))
          if c < 0: break
          av[i] = v
        if c < 0: (ok = false; break)
        premier = false
      prendreIndex()
      t.ordrePhys = (t.ver, cle, ok)
      rendreIndex()
      if not ok: return
  # entre deux tranches, le moteur est rendu : on écrit dans la table pendant que le client reçoit
  let cede = mode == mPartage and s.inStmt == 0 and q.ord.len == 0
  let cols = t.cols
  var total = 0
  var entete = false
  let fin = t.alive.len
  var a = 0
  var pas = CoulerPas
  let plancher = max(CoulerPas, 2 * k.autres)        # avec une jointure : pas de tranche plus légère que ce qu'il faut relire
  var pile: seq[tuple[a, b: int]]
  atomicInc t.suiveurs                    # les lignes gardent leur place
  try:
    while a < fin:
      var b = min(fin, a + pas)
      if pile.len > 0: b = pile[^1].b
      if t.chg.len > 0 and t.autres(s.id):
        # une ligne qu'un autre modifie : tout ce qui la précède part d'abord
        for r, g in t.chg: (if g.who != s.id and r > a and r < b: b = r)
      if lec.m != lkS and t.rl.len > 0:
        for r, l in t.rl: (if r > a and r < b and t.rowBlk(r, s.id, lec.m) != 0: b = r)
      s.tranche = (a, b, false); s.trancheT = t
      let t0 = getMonoTime()
      var r: Rel
      try:
        if lec.k == lecValide and a > 0 and t.chg.len > 0 and s.sink.enAttente > 0 and t.chg.hasKey(a.int32) and t.autres(s.id): s.sink.pousser(true)
        r = s.execSelect(q, nil, newCtx(s), top = true)
      except SqlErr as e:
        # calcul impossible : on resserre jusqu'à la ligne fautive, pour rendre les précédentes
        if e.num notin [220, 232, 241, 242, 245, 517, 535, 537, 3623, 8114, 8115, 8134, 8152, 8169] or b - a <= 1 or not s.tranche.vue or s.cancel or s.halted:
          s.tranche = (0, 0, false)
          if not entete: s.annoncerSeules(q, e)
          raise e
        if pile.len == 0 or pile[^1].b != b: pile.add (a, b)
        pile.add (a, (a + b) div 2)
        continue
      if pile.len > 0 and b == pile[^1].b: discard pile.pop
      if a > 0 and not s.tranche.vue: raise err(50000, "Lecture par tranches interrompue : l'accès à la table a changé en route. Relancez la requête.")
      a = (if s.tranche.vue: b else: fin)         # sinon un index a tout trouvé d'un coup
      r = s.masquer(r)
      if not entete:
        for i, x in r.cols: (if x.typ.id == tXml and r.rows.len > 0: discard coerceNoeud(r.rows[0][i], x.typ))
        s.sink.meta(r.cols)
        entete = true
      let avant = s.sink.enAttente
      for i in 0 ..< r.rows.len: s.sink.row(r.rows[i])
      total += r.rows.len
      r = nil
      s.check
      if a >= fin: break
      let taille = s.sink.enAttente - avant
      if taille > 2_000_000: pas = max(plancher, pas div 2)
      elif pile.len == 0 and taille < 700_000 and (getMonoTime() - t0).inMilliseconds < 60: pas = max(plancher, min(1_048_576, pas * 4))
      elif pas < plancher: pas = plancher
      var rendu = false
      if s.sink.enAttente > 1_000_000 or total > 0 and total <= CoulerPas and s.sink.enAttente > 0:
        if cede:
          let tout = besoins
          rendreMoteur()
          rendu = true
          try: s.sink.pousser(false)
          finally:
            besoins = tout
            s.prendre(true)
        else: s.sink.pousser(false)
      elif cede and attendent():
        rendu = true
        s.ceder
      if rendu and (t.cols != cols or k.tables.anyIt(it.parts.len > 0 and (try: s.findTbl(it.parts) except SqlErr: nil) != it.t)):
        raise err(539, "Schema changed after the target table was created. Rerun the Select query.")
  finally:
    s.tranche = (0, 0, false); s.trancheT = nil
    atomicDec t.suiveurs
  s.rowcount = total
  s.sink.done(total, 0xC1)
  true
proc finDef(s: Sess, st: Stmt) {.inline.} =
  if st.k notin {sSelect, sInsert, sUpdate, sDelete, sSetVar, sExec} and not s.nocount: (let c = st.codeCmd; if c != 0: s.sink.done(-3, c))
var ckptVoulu: int64            ## heure jusqu'à laquelle les nouvelles instructions laissent un point de contrôle se faire ; 0 : aucun
var ckptEssai: int64
proc placeAuCkpt(s: Sess) =
  ## le journal est plein : hors transaction, on attend un court instant que ceux qui valident aient fini
  if atomicLoadN(addr ckptVoulu, ATOMIC_RELAXED) == 0 or s.tran > 0 or s.inExpr > 0: return
  while (let v = atomicLoadN(addr ckptVoulu, ATOMIC_RELAXED); v != 0 and nowUtcTicks() < v): s.dormir(1)
  atomicStoreN(addr ckptVoulu, 0, ATOMIC_RELAXED)
proc apresEcriture(s: Sess) =
  ## une instruction partagée ne peut pas faire de point de contrôle : elle prend le moteur pour elle seule quand il en faut un
  if s.tran > 0 or srv.wal == nil or atomicLoadN(addr srv.walSize, ATOMIC_RELAXED) <= max(srv.cfg.checkpointMb.int64 * 1048576, srv.ckptDes) and not srv.plein: return
  let t = nowUtcTicks()
  if t - atomicLoadN(addr ckptEssai, ATOMIC_RELAXED) < TicksSec div 10: return
  atomicStoreN(addr ckptEssai, t, ATOMIC_RELAXED)
  let n = srv.ckpts
  exclusif:
    autoCkpt()
    atomicStoreN(addr ckptVoulu, (if srv.ckpts == n and srv.activeTx > 0: nowUtcTicks() + TicksSec div 5 else: 0), ATOMIC_RELAXED)
proc handleErr(s: Sess, e: SqlErr, st: Stmt) =
  if e.line == 0: e.line = st.line
  if e.procName == "" and s.frame != nil: e.procName = s.frame.procName
  s.lastErr = e.num
proc run1(s: Sess, st: Stmt): Flow =
  gardePile()
  s.lineNo = st.line
  s.ceder
  if s.enInstr == 0: s.placeAuCkpt
  # partagée : avec les lectures des autres sessions ; sinon seule. Rien ne change au milieu d'une requête.
  let avant = mode
  let avantB = besoins
  if s.inExpr == 0:
    if s.partageable(st):
      besoins = s.aTenir
      if mode == mExclusif: descendre() else: changer()
    elif mode == mPartage: monter()
  inc s.enInstr
  defer:
    dec s.enInstr
    if s.enInstr > 0:
      if avant == mExclusif and mode == mPartage: monter()
      elif mode == mPartage and s.instr != nil and s.instr.k == sWhile:
        # la condition de la boucle va être relue : ses tables aussi
        besoins = avantB
        changer()
    elif mode == mPartage:
      s.apresEcriture
      if s.apiEnCours: (besoins = Besoins(toutes: true); changer())
  if s.auVus.len > 0 and s.inExpr == 0: s.auVus.clear
  if s.prepare != "" and not (st.k == sExec and st.name.len > 0 and lc(st.name[^1]) == "sp_atlas_terminer"): raise err(3930, "Cette transaction est promise à un coordinateur : elle n'attend plus que sa décision.")
  let instr0 = s.instr
  s.instr = st
  defer: s.instr = instr0
  let nx = s.xdocs.len
  defer: (oublier(s.xdocs, nx); (if s.lusLies.len > 0: s.lusLies.clear))
  let ts0 = s.stTs
  discard s.instant
  defer: (s.endStmt; atomicStoreN(addr s.stTs, ts0, ATOMIC_RELAXED))
  # module WITH ENCRYPTION : ni pas à pas, ni arbre, qui en montreraient le texte
  let cache = s.texteCache
  let statsAv = s.statsOn
  if cache and statsAv: s.statsOn = false
  defer: (if cache and statsAv: s.statsOn = true)
  let dbg = s.dbg != nil and s.dbg.on and not cache
  if dbg: s.dbgStep(st)
  let (dn, dr, dt, df) = (s.nest, s.nread, (if dbg: getMonoTime() else: MonoTime()), s.frame)
  let dw = if dbg: s.dbg.waited else: 0
  try:
    if s.statsOn and s.node != nil and st.k notin {sBlock, sSetOpt, sDeclare}:
      let nd = s.node.child("st" & $st.pos, stName(st))
      let prev = s.node
      nd.line = st.line; inc nd.execs
      if nd.detail == "": nd.detail = short(st.src[][st.pos ..< (if st.k in {sIf, sWhile}: min(st.src[].len, st.e.fin) elif st.k == sTry: st.pos + 9 else: min(st.fin, st.src[].len))], 200).sansSecret
      let t0 = getMonoTime()
      let c0 = cpuPris()
      s.node = nd
      s.dernierNd = nil
      try:
        s.suivre(st): (result = s.runOne(st); s.finDef(st))
      finally:
        nd.ns += (getMonoTime() - t0).inNanoseconds
        nd.cpu += cpuPris() - c0
        s.node = prev
      if s.planVrai != '\0' and s.inExpr == 0:
        s.planReel(st, nd)
        s.dernierNd = nil
        let i = prev.kids.find(nd)
        if i >= 0 and st.k notin {sIf, sWhile, sTry}: prev.kids.delete i        # un plan par exécution
    else:
      s.suivre(st): (result = s.runOne(st); s.finDef(st))
    if st.k notin {sIf, sWhile, sBlock, sTry, sRaise, sExec, sExecStr}: s.lastErr = 0
    if dbg: s.dbgTrace(st, dn, dr, dt, dw)
  except SqlErr as e:
    s.handleErr(e, st)
    if dbg and s.frame == df: (s.dbgError(e, st); s.dbgTrace(st, dn, dr, dt, dw))
    if tryDepth > 0 or s.isAbort(e): raise e
    s.sink.info(e.num, e.state, e.sev, e.msg, e.line, e.procName)
    s.rowcount = 0
    if st.k in {sInsert, sUpdate, sDelete, sMerge}: s.sink.info(3621, 0, 0, "The statement has been terminated.", e.line, e.procName)
    s.sink.done(-2, 0)
  except Defect as d:
    when defined(debugErr): stderr.writeLine d.getStackTrace
    let e = err(50000, "Erreur interne du moteur : " & d.msg)
    s.handleErr(e, st)
    when defined(tracer): stderr.writeLine d.getStackTrace
    if tryDepth > 0 or true: raise e
proc runBody(s: Sess, l: seq[Stmt]): Flow =
  var i = 0
  while i < l.len:
    let f = s.run1(l[i])
    if f == fGoto:
      var k = -1
      for j, x in l: (if x.k == sLabel and x.s == s.gotoL: k = j)
      if k < 0: return f
      i = k
    elif f != fNone: return f
    inc i
proc runStmts*(s: Sess, l: seq[Stmt]) = discard s.runBody(l)

const
  ObjSecurite = ["SECURITY POLICY", "CERTIFICATE", "MASTER KEY", "SYMMETRIC KEY", "ASYMMETRIC KEY", "COLUMN MASTER KEY", "COLUMN ENCRYPTION KEY", "DATABASE ENCRYPTION KEY",
    "CREDENTIAL", "DATABASE SCOPED CREDENTIAL", "APPLICATION ROLE", "CRYPTOGRAPHIC PROVIDER", "ENDPOINT", "AUTHORIZATION"]
  ObjAbsents = ["EXTERNAL TABLE", "EXTERNAL DATA SOURCE", "EXTERNAL FILE FORMAT", "EXTERNAL LIBRARY", "EXTERNAL LANGUAGE", "QUEUE", "SERVICE", "CONTRACT", "MESSAGE TYPE", "ROUTE", "REMOTE SERVICE", "BROKER PRIORITY", "ASSEMBLY", "AGGREGATE"]
  Benignes = ["UPDATE STATISTICS", "CREATE STATISTICS", "DROP STATISTICS", "RECONFIGURE", "DBCC", "CREATE FULLTEXT CATALOG", "ALTER FULLTEXT", "DROP FULLTEXT"]
proc sansEffet(s: Sess, st: Stmt) =
  ## instruction comprise mais non réalisée : refusée si l'on pourrait se croire protégé, sinon signalée
  let u = strutils.splitWhitespace(st.s.toUpperAscii).join(" ")
  let v = u.split(' ')
  let objet = (if v.len > 1: v[1 .. ^1].join(" ") else: "")
  let secu = v[0] in ["CREATE", "ALTER", "DROP", "OPEN", "CLOSE", "ADD"] and ObjSecurite.anyIt(objet.startsWith(it))
  let absent = v[0] in ["CREATE", "ALTER"] and ObjAbsents.anyIt(objet.startsWith(it))      # la suite du script chercherait l'objet en vain
  if srv.cfg.sansEffet == "refuser" and not Benignes.anyIt(u.startsWith(it)) or (secu or absent) and srv.cfg.sansEffet != "tolerer":
    raise err(40517, "« " & short(st.s, 80) & " » n'est pas pris en charge : l'accepter sans effet serait trompeur." & (if secu or absent: " (réglage sans_effet = tolerer pour la laisser passer)" else: ""))
  s.sink.info(50000, 1, 0, "Instruction acceptée sans effet : " & short(st.s, 80), st.line, "")
proc controlerIdentite(s: Sess, st: Stmt) =
  ## DBCC CHECKIDENT (table [, NORESEED | RESEED [, valeur]])
  let i = st.s.find('(')
  let j = st.s.rfind(')')
  if i < 0 or j < i: raise err(102, "Incorrect syntax near 'CHECKIDENT'.", 15)
  let (nom, mode, neuf) = argsIdentite(st.s[i + 1 ..< j])
  let t = s.findTbl(nom)
  if t == nil: raise err(2501, "Cannot find a table or object with the name \"" & nom.join(".") & "\". Check the system catalog.")
  let k = (if t.identName == "": -1 else: t.colIdx(t.identName))
  if k < 0: raise err(7997, "'" & t.name & "' does not contain an identity column.")
  s.atomic:
    if mode == "RESEED": s.lockX(t)
    var mx = low(int64)
    for r in 0 ..< t.alive.len: (if t.alive[r]: (let v = t.data[k].get(r); mx = max(mx, toInt(convertTo(v, t.cols[k].typ, ty(tDec, 0, 38, 0)).d))))
    s.sink.info(7998, 1, 0, "Checking identity information: current identity value '" & (if t.idUsed: $t.lastId else: "NULL") & "', current column value '" & (if mx == low(int64): "NULL" else: $mx) & "'.", st.line, "")
    let (av, us) = (t.lastId, t.idUsed)
    var pose = low(int64)
    if neuf != low(int64): pose = (if t.idUsed: neuf else: neuf - t.cols[k].incr)        # rien n'a encore été inséré : la première ligne prend cette valeur
    elif mode == "RESEED" and mx != low(int64) and (not t.idUsed or t.lastId < mx): pose = mx
    if pose != low(int64):
      s.undo.add Undo(k: uProc, p: proc() = (t.lastId = av; t.idUsed = us))
      t.lastId = pose; t.idUsed = true
      if t.logged: (s.wal.add 'N'; s.wal.wI t.id; s.wal.wI t.lastId)
  s.sink.info(2528, 1, 0, "DBCC execution completed. If DBCC printed error messages, contact your system administrator.", st.line, "")
proc doMasse(s: Sess, st: Stmt) =
  ## BULK INSERT table FROM 'fichier' WITH (…)
  let o = s.optionsMasse(st.sets)
  let t = s.findTbl(st.name)
  if t == nil: raise err(4701, "Cannot find the object \"" & st.name.join(".") & "\" because it does not exist or you do not have permissions.")
  let fs = s.cheminMasse(st.e)
  let key = okey(t.schema, t.name)
  var tous: seq[int]
  for i, c in t.cols: (if not c.computed and c.gen == "" and c.typ.id != tTimestamp: tous.add i)
  let sansId = tous.filterIt(not t.cols[it].identity)
  var total, refus = 0
  var rejets: File
  if o.fichierErr != "":
    let ch = (if o.fichierErr.isAbsolute: o.fichierErr else: srv.cfg.importDir / o.fichierErr)
    if fileExists(ch) or not open(rejets, ch, fmWrite): raise err(4861, "Cannot bulk load because the file \"" & ch & "\" could not be opened. (ERRORFILE ne remplace pas un fichier)")
  defer: (if rejets != nil: rejets.close)
  proc ecrire(cols: seq[int], ts: seq[SqlType], rows: Rows) =
    if rows.len == 0: return
    s.atomic:
      s.lockDml(t, @[], rows.len)
      s.sansControle = not o.controle
      defer: s.sansControle = false
      s.stat("bulk", "Copie en masse", t.fullName):
        let tr = (if o.declen and t.logged: s.triggers(key, "INSERT", "AFTER") else: @[])
        let ins = s.insertRows(t, cols, ts, rows, "BULK", want = tr.len > 0)
        if tr.len > 0:
          var cn: seq[string]
          for x in t.cols: cn.add lc(x.name)
          s.fire(tr, t, ins, nil, cn)
        if n != nil: n.read += rows.len; n.outp += rows.len
    total += rows.len
  proc choisir(n: int, quoi: string): seq[int] =
    ## colonnes de la table que remplissent les n champs du fichier
    if n == tous.len: tous
    elif n == sansId.len: sansId
    elif n == t.cols.len: (var l: seq[int]; (for i in 0 ..< t.cols.len: l.add i); l)      # comme l'écrit bcp : les colonnes calculées et rowversion y sont, on les ignore
    else: raise err(4832, "Bulk load: " & quoi & " : " & $n & " champs, la table " & t.fullName & " en attend " & $tous.len & (if sansId.len != tous.len: " (ou " & $sansId.len & " sans la colonne IDENTITY)" else: "") & ".")
  proc charger() =
    var vu = 0
    for f in fs:
      if o.format == "PARQUET":
        pourMasse(f):
          if not fileExists(f): introuvable(f)
          let p = ouvrir(f)
          let ts = typesDe(p)
          var (qs, cs) = (newSeq[int](), newSeq[int]())
          for i, c in p.cols: (let k = t.colIdx(c.name); (if k >= 0 and k in tous: (qs.add i; cs.add k)))
          if qs.len == 0: (cs = choisir(p.cols.len, "fichier \"" & f & "\""); (for i in 0 ..< p.cols.len: qs.add i))      # aucun nom commun : par position
          if not o.garderId: (for i in countdown(cs.high, 0): (if t.cols[cs[i]].identity: (cs.delete i; qs.delete i)))
          for g in 0 ..< p.nbGroupes:
            s.check
            var r = newRows()
            p.groupeEnLignes(g, qs, ts, r)
            ecrire(cs, qs.mapIt(ts[it]), r)
            if s.tran == 0: s.ceQuiSuit
        continue
      let fm = (if o.ficFormat != "": lireFormat(o.ficFormat, o.codePage) elif o.natif != "": t.formatNatif(o.natif == "widenative", o.codePage) else: nil)
      let lf = (if fm != nil: ouvrirFmt(f, fm, o.format == "CSV", o.q) else: nil)
      let l = (if fm == nil: ouvrirTexte(f, o) else: nil)
      if l != nil: l.brutes = rejets != nil
      defer: (l.fermer; lf.fermer)
      var ch: seq[Champ]
      proc suivant(): bool = (if lf != nil: lf.suivante(ch) else: l.suivante(ch))
      template numero: int = (if lf != nil: lf.no else: l.no)
      var reste = o.prem - 1 + ord(o.entete)
      while reste > 0 and suivant(): dec reste
      var cs, ks: seq[int]
      var ts: seq[SqlType]
      var defs: seq[Fn]
      let c0 = newCtx(s)
      var r = newRows()
      let paquet = (if o.lot > 0: o.lot else: 50_000)
      while suivant():
        if o.dern > 0 and numero > o.dern: break
        s.check
        if cs.len == 0:
          if fm == nil: cs = choisir(ch.len, "ligne " & $l.no)
          elif fm.xml:                     # par position ; les noms d'un format XML n'engagent pas la table
            if fm.cols.len == t.cols.len: (for i in 0 ..< t.cols.len: cs.add i)
            else:
              for c in fm.cols:
                let k = t.colIdx(c.nom)
                if k < 0: raise err(4832, "Bulk load: le format décrit " & $fm.cols.len & " colonnes, la table " & t.fullName & " en a " & $t.cols.len & ", et « " & c.nom & " » n'en est pas une.")
                cs.add k
          else:
            for c in fm.cols:
              if c.rang > t.cols.len: raise err(4823, "Cannot bulk load. Invalid column number in the format file \"" & o.ficFormat & "\".")
              if c.rang - 1 in cs: raise err(4823, "Cannot bulk load. Invalid column number in the format file \"" & o.ficFormat & "\".")
              cs.add c.rang - 1
          for j, i in cs:
            if t.cols[i].identity and not o.garderId or i notin tous: continue
            ks.add j; ts.add t.cols[i].typ
            defs.add (if t.cols[i].def != nil and not o.garderNul: s.toT(s.compile(t.cols[i].def, nil), t.cols[i].typ).f else: nil)
        var x = newSeq[Value](ks.len)
        var motif = ""
        if ch.len != cs.len: motif = "Bulk load data conversion error (" & $ch.len & " champs au lieu de " & $cs.len & ") for row " & $numero & "."
        else:
          for q, j in ks:
            let c = t.cols[cs[j]]
            try:
              if (if lf != nil: ch[j].nul else: ch[j].s == "" and not ch[j].cite): x[q] = (if defs[q] != nil: defs[q](c0) else: Null)
              else: x[q] = valeurDe(ch[j], c.typ)
              if x[q].isNull and not c.nullable: (motif = "Cannot insert the value NULL into column '" & c.name & "', table '" & t.fullName & "'; row " & $numero & "."; break)
            except SqlErr as e:
              motif = "Bulk load data conversion error (" & (if e.num == 4863: "truncation" else: "type mismatch or invalid character for the specified codepage") & ") for row " & $numero & ", column " & $(j + 1) & " (" & c.name & ")."
              break
        if motif != "":
          inc refus
          if rejets != nil: (if lf != nil: rejets.write lf.brut else: rejets.writeLine l.brut)
          s.sink.info(4864, 1, 16, motif, st.line, "")
          if refus > o.maxErr: raise err(4865, "Cannot bulk load because the maximum number of errors (" & $o.maxErr & ") was exceeded.")
          continue
        r.add x
        if r.len >= paquet:
          let garde = cs
          ecrire(ks.mapIt(garde[it]), ts, r)
          r = newRows()
          if s.tran == 0: s.ceQuiSuit
      let garde = cs
      ecrire(ks.mapIt(garde[it]), ts, r)
      vu += 1
  if o.lot > 0: charger()                    # un lot, une transaction
  else:
    s.atomic: charger()
  s.rowcount = total
  s.sink.done((if s.nocount: -1 else: total), 0xC3)
proc evalScalar(s: Sess, e: Expr, t: SqlType): Value = s.toT(s.compile(e, nil), t).f(newCtx(s))
proc cond(s: Sess, e: Expr): bool = s.compile(e, nil).f(newCtx(s)).isTrue

proc inclure(s: Sess, texte: string): string =
  ## <xsd:include schemaLocation="…"> : un fichier du dossier des imports, ou voisin de celui qui l'inclut
  let racine = srv.cfg.importDir.absolutePath.normalizedPath
  deplierInclusions(texte, proc(nom, depuis: string): tuple[chemin, texte: string] =
    s.exigeServeur("ADMINISTER BULK OPERATIONS")
    if "://" in nom or nom.isAbsolute or '\0' in nom or '\\' in nom and not defined(windows): raise err(6967, "XML Schema : <include> lit un fichier du dossier des imports, « " & nom & " » n'en est pas un.")
    let f = ((if depuis == "": racine else: depuis.parentDir) / nom).normalizedPath
    if not f.isRelativeTo(racine): raise err(6967, "XML Schema : « " & nom & " » sort du dossier des imports.")
    try:
      var t = readFile(f)
      if t.startsWith("\xFF\xFE"): t = from16(t[2 .. ^1])
      if t.startsWith("\xEF\xBB\xBF"): t = t[3 .. ^1]
      (f, t)
    except IOError, OSError: raise err(4860, "XML Schema : le fichier inclus « " & nom & " » est introuvable dans " & (if depuis == "": srv.cfg.importDir else: depuis.parentDir) & "."))
proc doCollection(s: Sess, st: Stmt) =
  ## CREATE, ALTER … ADD, DROP XML SCHEMA COLLECTION
  let (d, k) = s.cleColl(st.name)
  let vieux = d.objs.getOrDefault(k)
  let nom = st.name[^1]
  if st.s == "DROP":
    if vieux == nil:
      if st.flag: return
      raise err(6314, "Collection specified does not exist in metadata : '" & nom & "'")
    for o in d.objs.values:
      var pris = o.tbl != nil and o.k in {oTable, oView, oType} and o.tbl.cols.anyIt(it.typ.id == tXml and it.typ.scale == vieux.id)
      if not pris and o.st != nil and o.k in {oProc, oFunc}: (for p in o.st.params: (if p.typName.len > 2 and p.typName[0] == "\1xml" and s.cleColl(p.typName[2 .. ^1]).k == k: pris = true))
      if pris: raise err(6328, "Specified collection '" & nom & "' cannot be dropped because it is used by object '" & o.schema & "." & o.name & "'.")
    s.atomic: s.delObj(d, k)
    return
  if st.s == "CREATE" and vieux != nil: raise err(2714, "There is already an object named '" & nom & "' in the database.")
  if st.s == "ALTER" and vieux == nil: raise err(6314, "Collection specified does not exist in metadata : '" & nom & "'")
  let ce = s.compile(st.e, nil)
  let v = ce.f(newCtx(s))
  if v.isNull or v.kind != vStr: raise err(6315, "Cannot create an XML schema collection from a NULL or non-string value.")
  let tx = (if vieux != nil: vieux.pf & "\n" else: "") & s.inclure(toStr(v, ce.t))
  discard compilerSchema(tx)
  let id = (if vieux != nil: vieux.id else: newId())
  let sch = k.split('.')[1]
  if d.schemaId(sch) == 0: raise err(2760, "The specified schema name \"" & sch & "\" either does not exist or you do not have permission to use it.")
  s.atomic:
    if vieux != nil:
      let av = vieux.pf
      s.undo.add Undo(k: uProc, p: proc() = poserCollection(id, av))
    poserCollection(id, tx)
    s.addObj(d, Obj(id: id, k: oXsd, schema: SchColl, name: d.schemas[d.schemaId(sch) - 1] & "." & nom, pf: tx, created: (if vieux != nil: vieux.created else: nowTicks()), modified: nowTicks()))
include lies
include reparties
include evenements
include audit
include curseurs
include lucene
proc runNu(s: Sess, st: Stmt): Flow
const Definitions = {sXsd, sLucene, sCreateTable, sAlterTable, sDrop, sCreateIndex, sAlterIndex, sFulltext, sCreateView, sCreateProc, sCreateFunc, sCreateTrig, sCreateSchema, sCreateType, sCreateSeq, sCreateSyn, sPartFunc, sPartScheme, sCreateDb, sAlterDb, sDroit}
proc runDdl(s: Sess, st: Stmt): Flow =
  ## s'il existe des déclencheurs DDL, une définition les fait partir
  if st.k in Definitions or
      st.k == sSelect and st.sel != nil and st.sel.into.len > 0:
    if nbDdl < 0:
      var n = 0
      for d in srv.dbs.values: (for o in d.objs.values: (if o.estDdl: inc n))
      nbDdl = n
    if nbDdl > 0:
      let l = (try: s.evtsDe(st) except SqlErr: @[]).filterIt(declencheursDdl(it.db, it.ev).len > 0 or it.ev == "CREATE_TRIGGER")
      if l.len > 0:
        var f = fNone
        let ses = s
        s.avecDdl(l, (if st.opts.anyIt(it.k == "ENCRYPTION"): "" else: st.src[][st.pos ..< min(max(st.pos, st.fin), st.src[].len)]), proc() = f = ses.runNu(st))
        return f
  s.runNu(st)
proc runOne(s: Sess, st: Stmt): Flow =
  ## une instruction, et ce que l'audit doit en garder
  if not auditActif() or s.auMuet or st.k notin Definitions + {sAudit, sBackup, sRestore, sIgnore, sDroit} and not (st.k == sSelect and st.sel != nil and st.sel.into.len > 0): return s.runDdl(st)
  let l = (if st.k in {sAudit, sBackup, sRestore, sIgnore, sDroit}: @[] else: (try: s.evtsDe(st) except SqlErr: @[]))
  if st.k == sAudit and st.s == "DROP" or st.k == sDroit and st.s == "EXECUTE AS": s.auditerInstr(st, l, true, "")
  else:
    try: result = s.runDdl(st)
    except SqlErr as e:
      s.auditerInstr(st, l, false, "erreur " & $e.num)
      raise e
    s.auditerInstr(st, l, true, "")
    return
  s.runDdl(st)
proc runNu(s: Sess, st: Stmt): Flow =
  result = fNone
  s.cibleOk = nil
  if avecSyn: s.sansSynonyme(st)
  if not s.estSysadmin: s.autorise(st)
  if st.k in {sCreateProc, sCreateFunc, sCreateTrig} and st.opts.len > 0: s.controleModule(st)
  case st.k
  of sSelect:
    let q = st.sel
    if s.fmtonly:                         # les colonnes seulement : rien n'est lu, aucun verrou n'est attendu
      if q.into.len == 0 and not q.items.anyIt(it.setVar != ""):
        inc s.dry
        let r = (try: s.masquer(s.execSelect(q, nil, newCtx(s), top = true)) finally: dec s.dry)
        s.sendRel(r)
      return
    if q.into.len > 0:
      let nm = q.into[^1]
      let r = s.masquer(s.execSelect(q, nil, newCtx(s)))
      s.atomic:
        let t = Tbl(id: newId(), name: nm)
        for i, c in r.cols:
          if c.name == "": raise err(1038, "An object or column name is missing or empty. For SELECT INTO statements, verify each column has a name. For other statements, look for empty alias names. Aliases defined as \"\" or [] are not allowed. Change the alias to a valid name.", 15)
          for j in 0 ..< i: (if ciEq(r.cols[j].name, c.name): raise err(2705, "Column names in each table must be unique. Column name '" & c.name & "' in table '" & nm & "' is specified more than once."))
          var tt = c.typ
          if tt.id == tNull: tt = ty(tInt)
          if tt.id in {tVarchar, tNVarchar} and tt.len == 0: tt.len = 1
          tt = tt.enCol
          let ci = ColInfo(name: c.name, typ: tt, nullable: c.nullable, identity: c.ident)
          if c.ident and c.tbl != nil: (let k = c.tbl.cols[c.tbl.colIdx(c.tbl.identName)]; ci.seed = k.seed; ci.incr = k.incr; t.lastId = c.tbl.lastId; t.idUsed = c.tbl.idUsed; ci.nullable = false)
          t.cols.add ci
        for i, c in r.cols: (if c.typ.id == tXml and r.rows.len > 0: discard coerceNoeud(r.rows[0][i], c.typ))
        t.initData
        var o: Obj
        if nm.startsWith("#") and not nm.startsWith("##"):
          if lc(nm) in s.frame.temps: raise err(2714, "There is already an object named '" & nm & "' in the database.", 16, 6)
          t.isTemp = true; t.initData; s.frame.temps[lc(nm)] = t
          let fr = s.frame
          s.undo.add Undo(k: uProc, p: proc() = fr.temps.del lc(nm))
        else:
          let rr = if nm.startsWith("##"): (db: srv.dbs["tempdb"], schema: "dbo", name: nm) else: s.resolve(q.into)
          t.schema = s.schemaOk(rr.db, rr.schema)
          if okey(t.schema, nm) in rr.db.objs: raise err(2714, "There is already an object named '" & nm & "' in the database.", 16, 6)
          if rr.db.name == "tempdb": (t.isTemp = true; t.maker = s.id; t.initData)
          o = Obj(id: t.id, k: oTable, schema: t.schema, name: nm, tbl: t, created: nowTicks(), modified: nowTicks())
          s.addObj(rr.db, o); s.lockX(t)
        s.stat("into", "Insertion (SELECT INTO)", t.fullName):
          if n != nil: n.tbl = t
          for i in 0 ..< r.rows.len:
            s.check
            let x = r.rows.take(i)
            let rid = t.rawAdd(x)
            if t.logged: s.wal.add 'J'; s.wal.wI t.id; s.wal.wI rid; s.wal.wI x.len; (for v in x: s.wal.wV v); s.walFlot
          if n != nil: n.read += r.rows.len; n.outp += r.rows.len; n.pages += t.pages(r.rows.len)
        s.rowcount = r.rows.len
      s.sink.done((if s.nocount: -1 else: s.rowcount), 0xC2)
    else:
      if s.implicit and s.tran == 0 and s.inExpr == 0 and (q.frm.len > 0 or q.setop != ""): s.beginTran        # transaction implicite : une lecture l'ouvre aussi
      if s.couler(q): return
      var r: Rel
      try: r = s.masquer(s.execSelect(q, nil, newCtx(s), top = true))
      except SqlErr as e:
        s.annoncerSeules(q, e)
        raise e
      if r.cols.len > 0: s.sendRel(r)
      else: s.sink.done((if s.nocount: -1 else: s.rowcount), 0xC1)
  of sInsert: (if not s.fmtonly: s.doInsert(st) else: s.sink.done(0, 0xC3))
  of sUpdate: (if not s.fmtonly: s.doUpdate(st) else: s.sink.done(0, 0xC5))
  of sDelete: (if not s.fmtonly: s.doDelete(st) else: s.sink.done(0, 0xC4))
  of sMerge: (if not s.fmtonly: s.doMerge(st) else: s.sink.done(0, 0x117))
  of sAudit: s.doAudit(st)
  of sXsd: s.doCollection(st)
  of sLucene: s.doLucene(st)
  of sTruncate:
    let t = s.findTbl(st.name)
    if t == nil: raise err(4701, "Cannot find the object \"" & st.name[^1] & "\" because it does not exist or you do not have permissions.")
    for (k, v) in st.opts:
      if k == "PARTITIONS":
        if t.part.len < 2: raise err(7731, "Cannot specify partitioned table without partition number in Truncate Table statement. Table '" & t.name & "' is not partitioned.")
        let db = s.resolve(st.name).db
        let pf = db.objs.getOrDefault("$pf." & lc(db.objs.getOrDefault("$ps." & lc(t.part[0])).pf))
        var ps: HashSet[int]
        for x in v.strip(chars = {'(', ')', ' '}).toLowerAscii.split(','):
          let q = strutils.splitWhitespace(x.replace("to", " "))
          try: (for n in parseInt(q[0]) .. parseInt(q[^1]): ps.incl n)
          except ValueError: raise err(102, "Incorrect syntax near 'PARTITIONS'.")
        let ci = t.colIdx(t.part[1])
        s.atomic:
          s.lockX(t)
          for i in 0 ..< t.alive.len: (if t.alive[i] and partNo(pf, t.data[ci].get(i)) in ps: s.putDel(t, i))
        s.rowcount = 0
        s.sink.done(-1, 0xC5)
        return
    for (c, f) in s.children(t): raise err(4712, "Cannot truncate table '" & t.name & "' because it is being referenced by a FOREIGN KEY constraint.")
    s.atomic:
      s.lockX(t); s.snap(t)
      let (cs, li) = (t.cols, t.lastId)
      discard cs; discard li
      if t.memOpt: srv.memOltp -= t.bytes; t.bytes = 0
      t.data = @[]
      t.initData; t.idUsed = false; t.lastId = 0; t.autoIx.clear
      if t.logged: s.wal.add 'Z'; s.wal.wI t.id
    s.rowcount = 0
  of sDeclare:
    for p in st.params:
      let b = s.frame.vars[p.name]
      if b.tbl != nil and st.body.len > 0 and b.tbl.live > 0: discard
      if p.def != nil: b.v = nu(s.evalScalar(p.def, b.t))
  of sSetVar:
    let b = s.findVar(st.s)
    let e = if st.s2 == "=": st.e else: Expr(k: ekBin, op: st.s2[0 .. ^2], a: @[Expr(k: ekVar, s: st.s), st.e], src: st.src)
    b.v = nu(s.evalScalar(e, b.t))
  of sSetOpt:
    let on = st.s2.ciEq("ON")
    for n0 in st.names:
      case n0[0]
      of "NOCOUNT": s.nocount = on
      of "XACT_ABORT": s.xabort = on
      of "FMTONLY": s.fmtonly = on
      of "NO_BROWSETABLE": s.origines = on
      of "NOEXEC", "PARSEONLY": s.noexec = on
      of "IMPLICIT_TRANSACTIONS": s.implicit = on
      of "CONCAT_NULL_YIELDS_NULL": s.concatNullOff = not on
      of "ROWCOUNT": s.rcLimit = (if st.s2.startsWith("@"): s.findVar(st.s2.toLowerAscii).v.i.int else: parseInt(st.s2))
      of "LOCK_TIMEOUT": s.lockTimeout = parseInt(st.s2)
      of "DATEFIRST": s.datefirst = (if st.s2.startsWith("@"): s.findVar(st.s2.toLowerAscii).v.i.int else: parseInt(st.s2))
      of "TEXTSIZE": s.textsize = parseInt(st.s2)
      of "LANGUAGE":
        let av = s.lang
        s.lang = st.s2.strip(chars = {'\'', '[', ']', '"', ' '})
        s.sink.env(2, s.lang, av); s.sink.info(5703, 1, 0, "Changed language setting to " & s.lang & ".", st.line, "")
        s.datefirst = (if s.fr: 1 else: 7); jourDabord = s.fr
      of "DATEFORMAT": jourDabord = st.s2.toLowerAscii.strip(chars = {'\'', ' '}) == "dmy"
      of "ISOLATION": s.isolation = st.s.strip
      of "DEADLOCK_PRIORITY": s.prio = (case st.s2.toUpperAscii
        of "LOW": -5
        of "NORMAL": 0
        of "HIGH": 5
        else: (try: clamp(parseInt(st.s2), -10, 10) except ValueError: 0))
      of "IDENTITY_INSERT":
        let t = s.findTbl(st.name)
        if t == nil: raise err(1088, "Cannot find the object \"" & st.name.join(".") & "\" because it does not exist or you do not have permissions.")
        s.idInsert = (if on: t elif s.idInsert == t: nil else: s.idInsert)
      of "STATISTICS TREE", "STATISTICS ARBRE", "STATISTICS PROFILE", "STATISTICS XML":
        s.statsOn = on
        s.planVrai = (if not on: '\0' elif n0[0] == "STATISTICS XML": 'X' elif n0[0] == "STATISTICS PROFILE": 'A' else: '\0')
        if on and s.root == nil: s.root = StatNode(op: "Lot", key: "root", execs: 1); s.node = s.root
        if on and s.node == nil: s.node = s.root
      of "SHOWPLAN_XML", "SHOWPLAN_ALL", "SHOWPLAN_TEXT":
        s.planMontre = (if not on: '\0' elif n0[0] == "SHOWPLAN_XML": 'X' elif n0[0] == "SHOWPLAN_TEXT": 'T' else: 'A')
      of "CONTEXT_INFO":
        let v = (if st.e == nil: Null else: s.evalScalar(st.e, ty(tVarbinary, 128)))
        s.ctxSess["\0context_info"] = ((if v.isNull: Null else: (let z = v.s[] & repeat('\0', max(0, 128 - v.s[].len)); binv(z))), false)
      of "QUOTED_IDENTIFIER": (s.guillemets = not on; guillemetsTexte = not on)
      of "ANSI_NULLS":
        if not on: s.sink.info(50000, 1, 0, "SET " & n0[0] & " OFF est accepté sans effet : le comportement reste celui de ON.", st.line, "")
      of "STATISTICS IO": s.statIo = on
      of "STATISTICS TIME": s.statTime = on
      else: discard
  of sIf:
    if s.nest == 0 and s.inExpr == 0 and not s.nocount:
      let v = s.cond(st.e)
      s.sink.done(-3, 0xC1)          # comme SQL Server : la condition a sa propre fin d'instruction, sans nombre de lignes
      s.rowcount = 0
      if v: return s.runBody(st.body)
      return s.runBody(st.els)
    let v = s.cond(st.e)
    s.rowcount = 0                   # IF et WHILE remettent @@ROWCOUNT à zéro
    if v: return s.runBody(st.body)
    elif st.els.len > 0: return s.runBody(st.els)
  of sWhile:
    while true:
      if s.inExpr == 0: discard s.instant        # la condition voit ce que les autres ont validé depuis le tour précédent
      if not s.cond(st.e): (s.rowcount = 0; break)
      s.rowcount = 0
      s.check
      if s.cancelReq: s.arret
      if s.poll != nil and s.poll(): s.cancel = true; raise err(0, "Annulé par le client", 11)
      let f = s.runBody(st.body)
      if f == fBreak: break
      if f in {fReturn, fGoto}: return f
      if s.dbg != nil and s.dbg.on: s.dbgStep(st, true)
  of sBreak: return fBreak
  of sContinue: return fContinue
  of sGoto: s.gotoL = st.s; return fGoto
  of sLabel: discard
  of sReturn:
    if st.e != nil: s.frame.ret = (if s.frame.obj != nil and s.frame.obj.k == oFunc: s.evalScalar(st.e, (if s.frame.obj.st.retNom.len > 0: s.userType(s.frame.obj.st.retNom) else: s.frame.obj.st.ret)) else: s.compile(st.e, nil).f(newCtx(s)))
    return fReturn
  of sBlock: return s.runBody(st.body)
  of sTry:
    var caught: SqlErr
    let (fr, nd, ne, db) = (s.frame, s.node, s.nest, s.db)
    inc tryDepth
    try: result = s.runBody(st.body)
    except SqlErr as e: caught = e
    finally: dec tryDepth
    if caught != nil:
      if caught.sev >= 20 or s.cancel or s.halted: raise caught
      s.frame = fr; s.node = nd; s.nest = ne; s.db = db
      if s.tran > 0 and (s.xabort or caught.num in [1205, 3960]): s.doomed = true
      if caught.num == 1205 and s.tran > 0: s.rollbackAll
      s.errs.add caught
      try: result = s.runBody(st.els)
      finally: discard s.errs.pop
  of sThrow:
    if st.es.len == 0:
      if s.errs.len == 0: raise err(10704, "To rethrow an error, a THROW statement must be used inside a CATCH block. Insert the THROW statement inside a CATCH block, or add error parameters to the THROW statement.", 15)
      let o = s.errs[^1]
      let e = err(o.num, o.msg, o.sev, o.state)
      e.abat = true
      e.line = o.line; e.procName = o.procName
      raise e
    let e = err(s.evalScalar(st.es[0], ty(tInt)).i.int, toStr(s.evalScalar(st.es[1], ty(tNVarchar, 2048)), ty(tNVarchar)), 16, max(0, s.evalScalar(st.es[2], ty(tInt)).i.int) and 255)
    e.abat = true
    if e.num < 50000: raise err(35100, "Error number " & $e.num & " in the THROW statement is outside the valid range. Specify an error number in the valid range of 50000 to 2147483647.")
    raise e
  of sRaise:
    var a: seq[Value]
    for x in st.es: a.add s.compile(x, nil).f(newCtx(s))
    let perso = (if a[0].kind == vInt: srv.dbs["master"].objs.getOrDefault(okey("$msg", $a[0].i)) else: nil)
    if perso != nil and a[1].kind == vInt and a[1].i < 0: a[1] = iv(perso.start)
    let msg = if a[0].kind == vStr: fmtMsg(a[0].s[], a[3 .. ^1]) elif perso != nil: fmtMsg(perso.text, a[3 .. ^1]) else: "Error " & $a[0].i & ", severity " & $a[1].i & ", state " & $a[2].i & " was raised, but no message with that error number was found in sys.messages. If error is larger than 50000, make sure the user-defined message is added using sp_addmessage."
    let sev = a[1].i.int
    let num = if a[0].kind == vStr: 50000 elif perso != nil: a[0].i.int else: 18054
    if sev <= 10: s.sink.info((if sev == 0: 0 else: num), max(0, a[2].i.int), sev, msg, st.line, s.frame.procName); s.lastErr = (if "SETERROR" in st.s: num else: 0); (if s.nest == 0 and not s.nocount: s.sink.done(-3, 0xC1))
    else:
      let e = err(num, msg, sev, max(1, a[2].i.int) and 127)
      e.line = st.line
      e.procName = s.frame.procName
      if tryDepth > 0: raise e
      s.sink.info(num, e.state, sev, msg, st.line, s.frame.procName); s.lastErr = num
      s.sink.done(-2, 0)
  of sPrint:
    let ce = s.compile(st.e, nil)
    let v = ce.f(newCtx(s))
    s.sink.info(0, 1, 0, (if v.isNull: " " else: toStr(v, ce.t)), st.line, s.frame.procName)
    if s.nest == 0 and not s.nocount: s.sink.done(-3, 0xC1)
  of sExec:
    var nm = st.name
    if st.e != nil: nm = nomDe(toStr(s.findVar(st.e.s).v, ty(tNVarchar)))
    var args: seq[Arg]
    for a in st.args:
      if a.e.k == ekSlot: args.add (a.name, Null, ty(tTable), nil)
      elif a.e.k == ekVar and not a.e.s.startsWith("@@"):
        let b = s.findVar(a.e.s)
        args.add (a.name, b.v, b.t, (if a.output or b.tbl != nil: b else: nil))
      else:
        let ce = s.compile(a.e, nil)
        args.add (a.name, ce.f(newCtx(s)), ce.t, nil)
    s.sink.info(-1, 0, 0, "", 0, "")     # frontière de procédure pour DONEINPROC
    s.rendu = (Null, ty(tNull))
    let r = s.callProc(nm, args)
    if st.s != "": (let b = s.findVar(st.s); b.v = (if s.rendu.t.id != tNull: convertTo(s.rendu.v, s.rendu.t, b.t) else: convertTo(iv(r), ty(tInt), b.t)))
    s.rendu = (Null, ty(tNull))
  of sExecStr:
    if st.name.len > 0: (s.executerA(st); return)
    let v = s.evalScalar(st.e, ty(tNVarchar, -1))
    if not v.isNull: s.execDyn(v.s[], s.newFrame(s.frame.obj, "", s.frame))
  of sBegin: s.beginTran; (if st.s2 == "MARK" and s.tran == 1: s.marque = (if st.s.startsWith("@"): toStr(s.findVar(st.s.toLowerAscii).v, ty(tNVarchar)) else: st.s)); (if st.flag: s.repartie = true); (if st.s != "" and s.tran == 1: s.saves[lc(st.s)] = (-1, 0'i64))
  of sCommit:
    if s.tran == 0: raise err(3902, "The COMMIT TRANSACTION request has no corresponding BEGIN TRANSACTION.")
    if s.doomed: raise err(3930, "The current transaction cannot be committed and cannot support operations that write to the log file. Roll back the transaction.")
    if s.tran == 1: s.commitAll else: dec s.tran
  of sRollback:
    if s.tran == 0: raise err(3903, "The ROLLBACK TRANSACTION request has no corresponding BEGIN TRANSACTION.")
    let k = lc(if st.s.startsWith("@"): toStr(s.findVar(st.s.toLowerAscii).v, ty(tNVarchar)) else: st.s)
    if k != "" and k in s.saves and s.saves[k].u >= 0:
      if s.engages.len > 0: raise err(627, "Cannot use SAVE TRANSACTION within a distributed transaction.")
      let p = s.saves[k]
      s.undoTo(p.u, true); s.walCoupe(p.w)
    elif k != "" and k notin s.saves: raise err(6401, "Cannot roll back " & st.s & ". No transaction or savepoint of that name was found.")
    else: s.rollbackAll
  of sSave:
    if s.tran == 0: raise err(628, "Cannot issue SAVE TRANSACTION when there is no active transaction.")
    if s.engages.len > 0 or s.repartie: raise err(627, "Cannot use SAVE TRANSACTION within a distributed transaction.")
    s.saves[lc(if st.s.startsWith("@"): toStr(s.findVar(st.s.toLowerAscii).v, ty(tNVarchar)) else: st.s)] = (s.undo.len, s.walPos)
  of sWait:
    let v = s.evalScalar(st.e, ty(tNVarchar, 100))
    var o = 0
    let t = parseDT(v.s[], o) mod TicksDay
    var ms = t div 10000
    if st.s == "TIME": (ms = (t - nowTicks() mod TicksDay) div 10000; (if ms < 0: ms += 86_400_000))
    let t0 = getMonoTime()
    while (getMonoTime() - t0).inMilliseconds < ms:
      if s.poll != nil and s.poll(): s.cancel = true; raise err(0, "Annulé par le client", 11)
      if s.cancelReq: s.arret
      s.dormir(min(10, max(1, int(ms - (getMonoTime() - t0).inMilliseconds))))
  of sUse:
    let d = findDb(st.s)
    if d == nil: raise err(911, "Database '" & st.s & "' does not exist. Make sure that the name is entered correctly.")
    d.exigeOuverte
    let old = s.db.name
    s.db = d
    s.sink.env(1, d.name, old)
    s.sink.info(5701, 2, 0, "Changed database context to '" & d.name & "'.", st.line, "")
  of sCreateTable:
    s.atomic:
      s.createTable(st)
  of sAlterTable:
    s.atomic:
      s.alterTable(st)
  of sDrop:
    s.atomic:
      if st.s == "TRIGGER" and st.s2 != "": s.supprimerDdl(st) else: s.dropAny(st)
  of sCreateIndex:
    s.atomic:
      s.createIndex(st)
  of sAlterIndex:
    let t = s.findTbl(st.name)
    if t == nil: raise err(1088, "Cannot find the object \"" & st.name.join(".") & "\" because it does not exist or you do not have permissions.")
    s.atomic:
      for x in t.ixs:
        if st.s.ciEq("ALL") or ciEq(x.name, st.s):
          if st.s2 == "DISABLE": x.disabled = true
          elif st.s2 in ["REBUILD", "REORGANIZE"]:
            x.disabled = false; x.dropIx; t.build(x)
            if x.genre != '\0' and s.dry == 0: discard s.special(t, x)
            let c = st.opts.optV("DATA_COMPRESSION")
            if c != "": x.compress = c.toUpperAscii.strip
      if not t.isTemp: s.logTable(s.resolve(st.name).db, s.findObj(st.name))
  of sCreateView:
    s.atomic:
      s.finishModule(st, oView)
  of sCreateProc:
    s.atomic:
      s.finishModule(st, oProc)
  of sCreateFunc:
    s.atomic:
      s.finishModule(st, oFunc)
  of sCreateTrig:
    s.atomic:
      if st.s2 != "": s.creerDdl(st) else: s.finishModule(st, oTrig)
  of sCreateSchema:
    for x in s.db.schemas: (if ciEq(x, st.name[0]): raise err(2714, "There is already an object named '" & st.name[0] & "' in the database.", 16, 6))
    s.atomic:
      let d = s.db
      var qui: Princ
      if st.s2 != "":
        qui = d.secu.princ(st.s2)
        if qui == nil: introuvablePrinc("user", st.s2)
      d.schemas.add st.name[0]
      let n = st.name[0]
      s.undo.add Undo(k: uProc, p: proc() = (let i = d.schemas.find(n); (if i >= 0: d.schemas.delete i)))
      if qui != nil and qui.id != 1: s.secuChange(d, proc() = d.secu.perms.add Permis(who: qui.id, by: 1, maj: d.schemas.len, cls: 'C', st: 'W', perm: "OWNER"))
      else: s.logDb(d)
  of sCreateDb:
    if st.flag: raise err(40517, "CREATE DATABASE … AS SNAPSHOT OF n'est pas pris en charge. Utilisez BACKUP puis RESTORE sous un autre nom, ou l'isolation SNAPSHOT.")
    if findDb(st.name[0]) != nil: raise err(1801, "Database '" & st.name[0] & "' already exists. Choose a different database name.", 16, 3)
    if s.tran > 0: raise err(226, "CREATE DATABASE statement not allowed within multi-statement transaction.", 16, 6)
    s.atomic:
      let d = newDb(st.name[0])
      if "model" in srv.dbs: d.modele = srv.dbs["model"].modele
      if st.s2 != "":
        discard ty(tVarchar, 1).avecColl(st.s2)
        d.collPropre = st.s2
      if not s.estSysadmin: d.secu.princ(1).login = s.ident.login
      d.id = 5
      for x in srv.dbs.values: d.id = max(d.id, x.id + 1)
      srv.dbs[lc(st.name[0])] = d; atomicInc srv.verSecu; s.logDb(d)
  of sAlterDb:
    let d = if st.name[0] == "" or st.name[0].ciEq("CURRENT"): s.db else: findDb(st.name[0])
    if d == nil: raise err(911, "Database '" & st.name[0] & "' does not exist. Make sure that the name is entered correctly.")
    d.exigeOuverte
    let u = strutils.splitWhitespace(st.s.toUpperAscii)
    let k = u.find("COMPATIBILITY_LEVEL")
    s.atomic:
      if k >= 0 and k + 2 < u.len: d.compat = parseInt(u[k+2])
      if "COLLATE" in u and u.find("COLLATE") + 1 < u.len:       # ne vaut que pour les colonnes créées ensuite
        let nc = strutils.splitWhitespace(st.s)[u.find("COLLATE") + 1]
        discard ty(tVarchar, 1).avecColl(nc)
        d.collPropre = nc
      if "ENCRYPTION" in u and "ON" in u: raise err(40517, "ALTER DATABASE … SET ENCRYPTION ON n'est pas pris en charge : les fichiers ne sont pas chiffrés. Chiffrez le disque.")
      if "QUERY_STORE" in u.join(" "):
        if "CLEAR" in u: viderHisto(d.name, true)
        elif "OFF" in u: s.sink.info(50000, 1, 0, "L'historique se règle pour tout le serveur : historique_requetes = 0 dans serveur.ini.", st.line, "")
      elif not ["COMPATIBILITY_LEVEL", "COLLATE", "READ_COMMITTED_SNAPSHOT", "ALLOW_SNAPSHOT_ISOLATION", "RECOVERY"].anyIt(it in u): s.sink.info(50000, 1, 0, "Option de base acceptée sans effet : " & short(st.s, 80), st.line, "")
      if "RECOVERY" in u and u.find("RECOVERY") + 1 < u.len:
        let m = ["SIMPLE", "FULL", "BULK_LOGGED"].find(u[u.find("RECOVERY") + 1].strip(chars = {',', ';'}))
        if m < 0: raise err(102, "Incorrect syntax near '" & u[u.find("RECOVERY") + 1] & "'.", 15)
        s.changerModele(d, m)
      if "READ_COMMITTED_SNAPSHOT" in u: d.rcsi = u[u.find("READ_COMMITTED_SNAPSHOT") + 1] == "ON"
      if "ALLOW_SNAPSHOT_ISOLATION" in u: d.snap = u[u.find("ALLOW_SNAPSHOT_ISOLATION") + 1] == "ON"
      srv.versions = false
      for x in srv.dbs.values: (if x.rcsi or x.snap: srv.versions = true)
      s.logDb(d)
  of sCreateType:
    let k = "$type." & lc(st.name[^1])
    if k in s.db.objs: raise err(219, "The type '" & st.name.join(".") & "' already exists, or you do not have permission to create it.")
    s.atomic:
      let o = Obj(id: newId(), k: oType, schema: "$type", name: st.name[^1], typ: st.ret, cycle: st.flag, created: nowTicks(), modified: nowTicks(), st: st)
      if st.retTable: o.tbl = s.buildTable(st, st.name[^1], "", s.db)
      o.text = st.src[][st.pos ..< min(st.fin, st.src[].len)]
      s.addObj(s.db, o)
  of sCreateSeq:
    let r = s.resolve(st.name)
    let sch = s.schemaOk(r.db, r.schema)
    let old = s.findObj(st.name)
    s.atomic:
      if st.alter:
        if old == nil: raise err(208, "Invalid object name '" & st.name.join(".") & "'.")
        for (k, v) in st.opts: (if k == "START": (old.used = false; (if v != "": old.start = parseBiggestInt(v))) elif k == "INC": old.inc = parseBiggestInt(v))
        s.wal.wObj(r.db, old)
      else:
        if old != nil: raise err(2714, "There is already an object named '" & r.name & "' in the database.", 16, 6)
        let o = Obj(id: newId(), k: oSeq, schema: sch, name: r.name, typ: st.ret, inc: 1, mn: low(int64), mx: high(int64), created: nowTicks(), modified: nowTicks())
        if st.ret.id == tInt: o.mn = -2147483648; o.mx = 2147483647
        for (k, v) in st.opts:
          case k
          of "START": o.start = parseBiggestInt(v)
          of "INC": o.inc = parseBiggestInt(v)
          of "MINVALUE": o.mn = parseBiggestInt(v)
          of "MAXVALUE": o.mx = parseBiggestInt(v)
          else: o.cycle = true
        if st.opts.optV("START") == "": o.start = (if o.inc > 0: o.mn else: o.mx)
        s.addObj(r.db, o)
  of sDeclCursor:
    s.frame.cursors[st.s] = nouveauCurseur(st)
  of sSetCursorVar: s.findVar(st.s).cur = nouveauCurseur(st)
  of sOpen:
    let c = s.cursorOf(st.s)
    if c.open: raise err(16915, "The cursor is already open.")
    s.ouvrirCurseur(c); c.pos = -1; c.open = true; s.cursorRows = (if c.genre == 'D': -1 else: c.rel.rows.len)
    if s.node != nil: (let tip = "CURSOR|" & st.s & "|" & $c.rel.rows.len; (if tip notin s.node.tips: s.node.tips.add tip))
  of sFetch:
    let c = s.cursorOf(st.s)
    if not c.open: raise err(16917, "Cursor is not open.")
    if c.avantSeul and st.s2 != "NEXT": raise err(16911, "fetch: The fetch type " & lc(st.s2) & " cannot be used with forward only cursors.")
    var etat = 1
    var ligne: Row
    let n = c.rel.cols.len
    if c.genre == 'D':
      if st.s2 == "ABSOLUTE": raise err(16925, "The fetch type FETCH ABSOLUTE cannot be used with dynamic cursors.")
      let k = (if st.e != nil: s.compile(st.e, nil).f(newCtx(s)).i.int else: 0)
      s.atomic:
        let l = (case st.s2
          of "NEXT": s.lireDyn(c, true, 1)
          of "PRIOR": s.lireDyn(c, false, 1)
          of "FIRST": (c.bord = -1; s.lireDyn(c, true, 1))
          of "LAST": (c.bord = 1; s.lireDyn(c, false, 1))
          else: s.allerDyn(c, k, 1))
        c.rel.rows = l
        c.pos = (if l.len > 0: 0 elif c.bord < 0: -1 else: 0)
        if l.len > 0: ligne = l[0][0 ..< n]
    else:
      case st.s2
      of "NEXT": inc c.pos
      of "PRIOR": dec c.pos
      of "FIRST": c.pos = 0
      of "LAST": c.pos = c.rel.rows.len - 1
      of "ABSOLUTE": (let k = s.compile(st.e, nil).f(newCtx(s)).i.int; c.pos = (if k < 0: c.rel.rows.len + k else: k - 1))
      else: c.pos += s.compile(st.e, nil).f(newCtx(s)).i.int
      c.pos = max(-1, min(c.pos, c.rel.rows.len))
      while c.pos >= 0 and c.pos < c.rel.rows.len:
        if c.genre == 'K':
          s.atomic: (ligne, etat) = s.ligneVive(c, c.pos, lkS)
        else: ligne = c.rel.rows[c.pos][0 ..< n]
        if etat == 1 or not c.saute or st.s2 notin ["NEXT", "PRIOR"]: break
        etat = 1
        (if st.s2 == "NEXT": inc c.pos else: dec c.pos)
    # un curseur KEYSET ajoute l'état de la ligne à ce qu'il envoie
    let avecEtat = c.genre == 'K' and not c.saute
    let cols = (if st.cols.len > 0: @[] elif avecEtat: c.rel.cols & @[RCol(name: "ROWSTAT", typ: ty(tInt), hidden: true)] else: c.rel.cols)
    if c.pos >= 0 and c.pos < c.rel.rows.len:
      s.fetchStatus = (if etat == 2: -2 else: 0)
      if st.cols.len > 0:
        if st.cols.len != n: raise err(16924, "Cursorfetch: The number of variables declared in the INTO list must match that of selected columns.")
        if etat != 2: (for i, n0 in st.cols: (let b = s.findVar(n0); b.v = nu(convertTo(ligne[i], c.rel.cols[i].typ, b.t))))
      else: s.sendRel(Rel(cols: cols, rows: @[(if avecEtat: ligne & @[iv(etat)] else: ligne)]))
      s.rowcount = 1
    else:
      s.fetchStatus = -1; s.rowcount = 0
      if st.cols.len == 0: s.sendRel(Rel(cols: cols))
  of sClose: (let c = s.cursorOf(st.s); (if not c.open: raise err(16917, "Cursor is not open.")); c.open = false; c.rel = nil)
  of sDealloc:
    if st.s.startsWith("@"): s.findVar(st.s).cur = nil
    else:
      discard s.cursorOf(st.s)
      var f = s.frame
      while f != nil: (if st.s in f.cursors: (f.cursors.del st.s; break)); f = f.parent
  of sPartFunc:
    let k = "$pf." & lc(st.name[^1])
    s.atomic:
      if st.alter:
        let o = s.db.objs.getOrDefault(k)
        if o == nil: raise err(7707, "Invalid partition function '" & st.name[^1] & "'.")
        let v = s.evalScalar(st.es[0], o.typ)
        let n = Obj(); n[] = o[]
        if st.s == "SPLIT": n.bounds.add v; n.bounds.sort(compare)
        else: (var b: seq[Value]; (for x in n.bounds: (if compare(x, v) != 0: b.add x)); n.bounds = b)
        s.addObj(s.db, n)
      else:
        if k in s.db.objs: raise err(7705, "Partition function '" & st.name[^1] & "' already exists.")
        let o = Obj(id: newId(), k: oPF, schema: "$pf", name: st.name[^1], typ: st.ret, right: st.flag, created: nowTicks(), modified: nowTicks())
        for x in st.es: o.bounds.add s.evalScalar(x, st.ret)
        o.bounds.sort(compare)
        s.addObj(s.db, o)
  of sPartScheme:
    if "$pf." & lc(st.names[0][^1]) notin s.db.objs: raise err(7707, "Invalid partition function '" & st.names[0][^1] & "'.")
    s.atomic:
      s.addObj(s.db, Obj(id: newId(), k: oPS, schema: "$ps", name: st.name[^1], pf: st.names[0][^1], created: nowTicks(), modified: nowTicks()))
  of sTrigState:
    s.atomic:
      if st.s2 != "": s.etatDdl(st)
      elif st.name[0] == "ALL":
        let po = s.findObj(st.names[0])
        for o in s.db.objs.values: (if o.k == oTrig and o.parent == okey(po.schema, po.name): (o.disabled = not st.flag; s.wal.wObj(s.db, o)))
      else:
        let o = (if st.name.len == 1 and st.names.len > 0: (let po = s.findObj(st.names[0]); if po == nil: nil else: s.findObj(@[po.schema, st.name[0]])) else: s.findObj(st.name))
        if o == nil or o.k != oTrig: raise err(4902, "Cannot find the object \"" & st.name.join(".") & "\" because it does not exist or you do not have permissions.")
        o.disabled = not st.flag; s.wal.wObj(s.db, o)
  of sFulltext:
    let t = s.findTbl(st.name)
    if t == nil: raise err(1088, "Cannot find the object \"" & st.name.join(".") & "\" because it does not exist or you do not have permissions.")
    s.atomic:
      if st.cols.len > 0:
        t.ftCols = @[]
        for c in st.cols: (let i = t.colIdx(c); (if i < 0: raise err(1911, "Column name '" & c & "' does not exist in the target table or view.")); t.ftCols.add lc(t.cols[i].name))
        for (k, v) in st.opts:
          if not languesDe(v).ok: raise err(7696, "Invalid locale ID was specified. Please verify that the locale ID is correct and corresponding language resource has been installed.")
          t.ftCols.add "\3" & lc(k) & "\2" & v
        let m = strutils.splitWhitespace(st.s)
        for i in 0 ..< m.len - 2: (if ciEq(m[i], "KEY") and ciEq(m[i + 1], "INDEX"): (t.ftCols.add "\1" & m[i + 2].strip(chars = {'[', ']', '"', ';'}); break))
      s.logTable(s.resolve(st.name).db, s.findObj(st.name))
    if t.live > 200 and not t.isTemp and not t.isView and t.ftCols.len > 0: discard s.inverse(t, t.colonnesFt)
  of sCheckpoint: checkpoint()
  of sBackup: s.doBackup(st)
  of sBulk: s.doMasse(st)
  of sDroit: s.doDroit(st)
  of sCreateSyn:
    s.atomic:
      s.creerSynonyme(st)
  of sRestore: (nbDdl = -1; s.doRestore(st); nbDdl = -1)
  of sIgnore:
    if st.s2 == "KILL":
      let id = (try: parseInt(strutils.splitWhitespace(st.s)[^1].strip(chars = {';'})) except CatchableError: raise err(102, "Incorrect syntax near 'KILL'.", 15))
      if id == s.id: raise err(6104, "Cannot use KILL to kill your own process.")
      var x: Sess
      arreter()                         # les autres sessions sont à l'arrêt : leur état peut être lu
      for y in sessions: (if y.id == id and y.tuer != nil: x = y)
      let repos = x != nil and x.status == "sleeping"
      repartir()
      if x != nil:
        if repos:                       # inactive : sa transaction est annulée tout de suite, sans attendre son client
          exclusif:
            if x.status == "sleeping":
              espace = x.space
              try: (if x.tran > 0 and x.prepare == "": x.rollbackAll) finally: espace = s.space
              if x.prepare == "": x.unlock
        x.cancelReq = true              # active : elle s'arrête au prochain contrôle, puis se ferme
        if x.tuer != nil: x.tuer()
        return
      raise err(6106, "Process ID " & $id & " is not an active process ID.")
    if st.s2 == "DBCC":
      let u = strutils.splitWhitespace(st.s.toUpperAscii.replace("(", " ("))[1 .. ^1].join(" ")
      if u.startsWith("CHECKDB") or u.startsWith("CHECKTABLE") or u.startsWith("CHECKALLOC"):
        var bad, nt, nr = 0
        for o0 in s.db.objs.values:
          let o = o0
          if o.k != oTable: continue
          let t = o.tbl
          if u.startsWith("CHECKTABLE") and lc(t.name) notin lc(st.s): continue
          inc nt; nr += t.live
          proc ko(m: string) = (inc bad; s.sink.info(8928, 1, 16, "Object ID " & $o.id & " (" & t.fullName & "): " & m, st.line, ""))
          try:
            for r in 0 ..< t.alive.len: (if (r and (SegRows - 1)) == 0: (for c in t.data: discard c.get(r)))
          except SqlErr as e: ko(e.msg)
          for x in t.ixs:
            if x.tree == nil: continue
            try:
              let m = x.tree.check
              if m != "": ko("index '" & x.name & "': " & m)
              elif x.tree.count != t.live: ko("index '" & x.name & "': " & $x.tree.count & " entries for " & $t.live & " rows")
              else: (for r in 0 ..< t.alive.len: (if t.alive[r] and not t.inTree(x, r): (ko("index '" & x.name & "': row " & $r & " is missing"); break)))
            except SqlErr as e: ko("index '" & x.name & "': " & e.msg)
          for x in t.ixs:
            if x.spe == nil or x.spe.tout: continue
            try:
              let z = s.special(t, x)
              let cd = t.data[z.col]
              let geog = t.cols[z.col].typ.id == tGeog
              let m = z.controler(t.alive.len, (proc(r: int): Value = (s.check; (if t.alive[r]: cd.get(r) else: Null))), (proc(v: Value): tuple[b: Boite, vide: bool] = (let (g, b) = boiteDe(v, geog); (b, g.vide))))
              if m != "": ko("index '" & x.name & "': " & m)
            except SqlErr as e: ko("index '" & x.name & "': " & e.msg)
          for x in t.inv:
            if x.tout: continue
            try:
              let y = neufInv(x.cols, x.ai)
              y.vider
              for r in 0 ..< t.alive.len: (if t.alive[r]: (s.check; y.ajouter(r.int32, x.cols.mapIt(texteIndexe(t.data[it].get(r), t.cols[it].typ)))))
              let m = s.inverse(t, x.cols).pareil(y)
              if m != "": ko("inverted index (" & x.cols.mapIt(t.cols[it].name).join(", ") & "): " & m)
            except SqlErr as e: ko("inverted index: " & e.msg)
        s.sink.info(8989, 1, 0, "CHECKDB found 0 allocation errors and " & $bad & " consistency errors in database '" & s.db.name & "' (" & $nt & " tables, " & $nr & " rows).", st.line, "")
        s.sink.done(-1, 0); return
      if u.startsWith("SHRINKDATABASE") or u.startsWith("SHRINKFILE"):
        # un seul fichier pour toutes les bases : les deux font la même chose
        s.compacter(st, court = "TRUNCATEONLY" in u); return
      if u.startsWith("CHECKIDENT"): (s.controlerIdentite(st); return)
      if u.startsWith("FREEPROCCACHE"):
        viderHisto("", false)
        s.sink.info(2528, 1, 0, "DBCC execution completed. If DBCC printed error messages, contact your system administrator.", st.line, ""); return
      if u.startsWith("DROPCLEANBUFFERS"):
        checkpoint(); dropClean()
        s.sink.info(2528, 1, 0, "DBCC execution completed. If DBCC printed error messages, contact your system administrator.", st.line, ""); return
    s.sansEffet(st)

# ---- lots ----
proc newSess*(sink: Sink): Sess =
  inc srv.nextSess
  result = Sess(id: srv.nextSess, db: srv.dbs["master"], sink: sink, lockTimeout: -1, isolation: "READ COMMITTED", datefirst: 7, textsize: 2147483647, lang: "us_english", login: nowTicks(), status: "running")
  result.frame = result.newFrame(nil, "", nil)
  result.space = newSpace(result.id, srv.cfg.tempMb * 1048576)
proc dropGlobals(s: Sess) =
  ## les tables ##globales disparaissent avec la session qui les a créées
  let d = srv.dbs["tempdb"]
  var ks: seq[string]
  for k, o in d.objs: (if o.k == oTable and o.tbl.glob and o.tbl.maker == s.id or o.k == oProc and o.name.startsWith("#") and o.start == s.id: ks.add k)
  if ks.len > 0:
    exclusif: (for k in ks: d.objs.del k)
proc closeSess*(s: Sess) =
  if s.tran > 0 and not s.garderSuspendue: s.rollbackAll
  if s.prepare == "": s.unlock
  if verrousApp.len > 0:
    exclusif: s.rendreApp(true)
  s.dropGlobals
  s.fermerLiens
  s.fermerApis
  s.frame = nil
  s.space.close
proc resetSess*(s: Sess) =
  s.pileId.setLen 0; s.basId = 0; s.ctxSess.clear
  if verrousApp.len > 0:
    exclusif: s.rendreApp(true)
  if s.ident != Ident(login: s.user): s.nouvelleIdentite(Ident(login: s.user))
  if s.prepare != "": raise err(3930, "Cette transaction est promise à un coordinateur : elle n'attend plus que sa décision.")
  if s.tran > 0: s.rollbackAll
  s.unlock
  s.dropGlobals
  s.fermerLiens
  s.fermerApis
  s.prio = 0
  s.frame = s.newFrame(nil, "", nil)
  s.nocount = false; s.xabort = false; s.fmtonly = false; s.origines = false; s.noexec = false; s.implicit = false; s.concatNullOff = false; s.rcLimit = 0
  s.guillemets = false; guillemetsTexte = false
  if s.langue0 != "": (s.lang = s.langue0; s.datefirst = (if s.fr: 1 else: 7); jourDabord = s.fr)          # celle de la connexion
  s.isolation = "READ COMMITTED"; s.lockTimeout = -1; s.statsOn = false; s.planMontre = '\0'; s.planVrai = '\0'; s.statIo = false; s.statTime = false; s.idInsert = nil
proc guarded*(s: Sess, body: proc()): bool =
  ## exécute un lot ; renvoie false si une erreur l'a interrompu
  tryDepth = 0
  espace = s.space
  s.errs = @[]; s.cancel = false; s.halted = false; s.cancelReq = false; s.status = "running"
  s.ioLog.clear
  if s.statsOn: s.root = StatNode(op: "Lot", key: "root", execs: 1); s.node = s.root
  else: s.root = nil; s.node = nil
  let t0 = getMonoTime()
  let c0 = cpuPris()
  let nest = s.nest
  let fr = s.frame
  try:
    try: body()
    except ValueError as x: raise err(8114, "Valeur illisible : " & x.msg)          # la session survit
    result = true
  except SqlErr as e:
    s.frame = fr; s.nest = nest; s.inExpr = 0; s.inStmt = 0; s.victim = false; s.dry = 0; s.viewDepth = 0; s.ridTbl = nil
    if e.line == 0: e.line = max(1, s.lineNo)
    s.lastErr = e.num
    if not s.cancel: s.sink.info(e.num, e.state, e.sev, e.msg, e.line, e.procName)
    if s.tran > 0 and (s.xabort or s.doomed or e.num in [245, 241, 242, 1205, 3960, 248]): s.rollbackAll
  if s.statIo:
    for k, v in s.ioLog: s.sink.info(3615, 1, 0, "Table '" & k & "'. Scan count " & $v.scans & ", logical reads " & $v.reads & ", physical reads " & $v.phys & ", page server reads 0, read-ahead reads 0, page server read-ahead reads 0, lob logical reads 0, lob physical reads 0, lob page server reads 0, lob read-ahead reads 0, lob page server read-ahead reads 0.", 1, "")
  if s.statTime:
    let ms = (getMonoTime() - t0).inMilliseconds
    s.sink.info(3613, 1, 0, "\n SQL Server Execution Times:\n   CPU time = " & $((cpuPris() - c0) div 1_000_000) & " ms,  elapsed time = " & $ms & " ms.", 1, "")
  s.cpuUs += (cpuPris() - c0) div 1000; s.dureeUs += (getMonoTime() - t0).inMicroseconds
  if s.root != nil:
    s.root.ns = (getMonoTime() - t0).inNanoseconds
    if s.statsOn and s.root.kids.len > 0 and not s.cancel:
      s.lastTree = s.root
      if s.planVrai == '\0': s.sendTree
    elif not s.statsOn and s.root.kids.len > 1:   # option coupée à la fin du lot mesuré
      s.lastTree = s.root; s.prevTree = s.root
  s.root = nil; s.node = nil
  s.status = "sleeping"
proc runBatch*(s: Sess, sql: string): bool {.discardable.} =
  s.lastSql = sansSecret(sql)
  # les variables sont locales au lot ; les tables temporaires et curseurs restent
  s.frame.vars = initTable[string, VarBox]()
  s.frame.st = nil
  let t0 = getMonoTime()
  let n0 = s.nread
  defer: (if s.nread - n0 > 500_000: restituer())
  result = s.guarded(proc() =
    if auditActif(): s.auditerLot("BST", sql, true)
    let l = parseBatch(sql)
    if s.noexec and not (l.len > 0 and l[0].k == sSetOpt): return
    if s.planMontre != '\0' and not (l.len > 0 and l[0].k == sSetOpt):
      s.hoist(l)
      besoins = Besoins(toutes: true)          # les estimations lisent un échantillon des tables
      changer()
      s.montrerPlan(l)
      return
    s.hoist(l)
    s.runStmts(l))
  if auditActif(): result = s.auditerFin("BCM", sql, result, (getMonoTime() - t0).inMicroseconds)

proc bulkInsert*(s: Sess, t: Tbl, cols: seq[int], types: seq[SqlType], rows: seq[Row], declen = false, garderNul = true, controle = true) =
  ## controle : sans CHECK_CONSTRAINTS, un import ne vérifie ni CHECK ni clé étrangère, comme SQL Server ; les index uniques, toujours
  s.sansControle = not controle
  defer: s.sansControle = false
  var rows = rows
  if not garderNul:
    # sans KEEP_NULLS, une valeur nulle prend la valeur par défaut de sa colonne
    let c0 = newCtx(s)
    for j, i in cols:
      if t.cols[i].def == nil or t.cols[i].computed: continue
      let f = s.toT(s.compile(t.cols[i].def, nil), t.cols[i].typ).f
      for r in rows.mitems: (if r[j].isNull: r[j] = convertTo(f(c0), t.cols[i].typ, types[j]))
  let tr = (if declen and t.logged: s.triggers(okey(t.schema, t.name), "INSERT", "AFTER") else: @[])
  s.atomic:
    s.lockDml(t, @[], rows.len)
    s.stat("bulk", "Copie en masse", t.fullName):
      let ins = s.insertRows(t, cols, types, rows, "BULK", want = tr.len > 0)
      if tr.len > 0: s.fire(tr, t, ins, nil, t.cols.mapIt(lc(it.name)))
      if n != nil: n.read += rows.len; n.outp += rows.len
  s.rowcount = rows.len

# ---- reprise d'une connexion coupée : l'état que le pilote garde et rend en se reconnectant
proc etatSession*(s: Sess): string =
  ## réglages de la session, en un texte que seul le serveur comprend
  let o = [$ord(s.nocount), $ord(s.xabort), $ord(s.fmtonly), $ord(s.noexec), $ord(s.implicit), $ord(s.concatNullOff), $s.rcLimit, s.isolation, $s.lockTimeout, $s.datefirst, $s.textsize, $s.prio,
    $ord(s.statIo), $ord(s.statTime), $ord(jourDabord), $ord(s.guillemets), s.lang]
  "1\x1F" & o.join("\x1F")
proc rendreEtat*(s: Sess, t: string) =
  ## l'inverse ; un texte abîmé ne change rien
  let o = t.split('\x1F')
  if o.len != 18 or o[0] != "1": return
  proc b(i: int): bool = o[i] == "1"
  var n: array[18, int]
  for i in [7, 9, 10, 11, 12]: (n[i] = (try: parseInt(o[i]) except ValueError: return))
  if o[8] notin ["READ UNCOMMITTED", "READ COMMITTED", "REPEATABLE READ", "SERIALIZABLE", "SNAPSHOT"]: return
  s.nocount = b(1); s.xabort = b(2); s.fmtonly = b(3); s.noexec = b(4); s.implicit = b(5); s.concatNullOff = b(6)
  s.rcLimit = max(0, n[7]); s.isolation = o[8]; s.lockTimeout = n[9]; s.datefirst = clamp(n[10], 1, 7); s.textsize = n[11]; s.prio = clamp(n[12], -10, 10)
  s.statIo = b(13); s.statTime = b(14); jourDabord = b(15); s.guillemets = b(16); guillemetsTexte = s.guillemets; s.lang = o[17]
proc reprenable*(s: Sess): bool =
  ## rien que la coupure ferait perdre : ni transaction, ni objet temporaire, ni curseur, ni verrou d'application, ni identité empruntée
  if s.tran > 0 or s.engages.len > 0 or s.prepare != "" or s.idInsert != nil or s.apis.len > 0 or s.ctxSess.len > 0 or s.pileId.len > 0: return false
  if s.frame != nil and (s.frame.temps.len > 0 or s.frame.cursors.len > 0): return false
  for l in verrousApp.values: (for x in l: (if x.who == s.id: return false))
  for o in srv.dbs["tempdb"].objs.values:
    if o.k == oTable and o.tbl.glob and o.tbl.maker == s.id or o.k == oProc and o.start == s.id and o.name.startsWith("#"): return false
  true
