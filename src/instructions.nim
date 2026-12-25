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
  if srv.wal != nil:
    if s.txId == 0: (inc srv.lastTx; s.txId = srv.lastTx)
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
proc walFin(s: Sess) = (s.wal = ""; s.walBase = 0; s.txId = 0; s.walKo = false)
proc walValide(s: Sess) =
  ## écrit la validation ; si elle échoue, rien n'est validé
  if s.walKo: raise err(9002, "The transaction log could not be written during a partial rollback. Roll back the transaction.", 17, 2)
  if s.txId == 0: writeWal(s.wal)
  else:
    var b = "C"
    b.wI s.txId; b.add s.wal
    writeWal(b)
  s.walFin
proc beginTran*(s: Sess) =
  if s.tran == 0 and s.inExpr == 0:      # un RESTORE ou un recompactage attend la fin des transactions : on ne lui en ajoute pas
    while portail != 0 and portail != s.id and s.inStmt == 0:
      s.dormir(2)
      if s.cancelReq: break
  if s.tran == 0: (atomicInc srv.activeTx; s.tranIso = s.isolation; s.ddl = false)
  inc s.tran
proc rollbackAll*(s: Sess) =
  if mode == mPartage:
    exclusif: s.rollbackAll
    return
  s.undoTo(0, true)
  s.undo.clear; s.walFin; s.saves.clear
  if s.tran > 0: atomicDec srv.activeTx
  s.tran = 0; s.doomed = false
  s.unlock
  autoCkpt()
proc commitAll*(s: Sess) =
  if mode == mPartage:
    exclusif: s.commitAll
    return
  try: s.walValide
  except SqlErr as e: (s.rollbackAll; raise e)
  s.undo.clear; s.saves.clear
  if s.tran > 0: atomicDec srv.activeTx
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
      if s.undo.len >= u0: (s.undoTo(u0); (if auto and s.tran == 0: s.walFin else: s.walCoupe(w0)))
      if auto and s.tran == 0: (s.undo.clear; s.unlock; autoCkpt())
    elif auto and s.tran == 0:
      s.undo.clear
      s.unlock(true)
      autoCkpt()

# ---- lignes ----
proc tctx(s: Sess, t: Tbl): TCtx =
  let r = TCtx(c: newCtx(s))
  r.sc = Scope(level: 0)
  for i, x in t.cols: r.sc.cols.add RCol(name: x.name, alias: t.name, typ: x.typ, nullable: x.nullable, o: i, tbl: t)
  for k in t.checks: (if not k.disabled: r.checks.add (k.name, s.compile(k.e, r.sc).f))
  for i, x in t.cols:
    if x.computed: r.comp.add (i, s.toT(s.compile(x.def, r.sc), x.typ).f)
    r.defs.add (if x.def != nil and not x.computed: s.toT(s.compile(x.def, nil), x.typ).f else: nil)
  for x in t.ixs: (if x.filter != nil: r.filt[x.name] = s.compile(x.filter, r.sc).f)
  r
proc trunc(t: Tbl, c: ColInfo, v: Value): Value = raise err(2628, "String or binary data would be truncated in table '" & t.fullName & "', column '" & c.name & "'. Truncated value: '" & (if v.kind == vStr: sub(v.s[], 1, max(0, c.typ.len)) else: "") & "'.")
proc coerce(t: Tbl, i: int, v: Value, frm: SqlType): Value =
  let c = t.cols[i]
  if v.isNull:
    if not c.nullable: raise err(515, "Cannot insert the value NULL into column '" & c.name & "', table '" & t.fullName & "'; column does not allow nulls. INSERT fails.", 16, 2)
    return v
  if c.typ.len > 0:
    if v.kind == vStr and c.typ.id in Strs and v.s[].len > c.typ.len and charLen(trimEnd(v.s[])) > c.typ.len: discard trunc(t, c, v)
    if v.kind == vBin and c.typ.id in Bins and v.s[].len > c.typ.len: discard trunc(t, c, v)
  if same(frm, c.typ) and v.kind != vStr: v else: convertTo(v, frm, c.typ)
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
    if k notin t.autoIx:
      let a = Index(name: "(fk)", id: -1)
      for c in cols: a.keys.add (c, false)
      t.autoIx[k] = a
    ix = t.autoIx[k]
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
  if t.logged and not t.schemaOnly: s.wal.add 'I'; s.wal.wI t.id; s.wal.wI result; (for x in v: s.wal.wV x); s.walFlot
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
    try:
      s.stat("trig" & o.name, "Déclencheur", o.schema & "." & o.name):
        if n != nil: n.read += ins.len + del.len
        s.rowcount = max(ins.len, del.len)
        if auto: inc s.tran; inc srv.activeTx
        s.hoist(o.st.body)
        discard s.runBody(o.st.body)
        if auto:
          if s.tran == 0: raise err(3609, "The transaction ended in the trigger. The batch has been aborted.")
          dec s.tran; dec srv.activeTx
        elif s.tran == 0: raise err(3609, "The transaction ended in the trigger. The batch has been aborted.")
    except SqlErr as e:
      if auto and s.tran > 0: s.tran = 0; dec srv.activeTx
      raise e
    finally: s.frame = fr; dec s.nest; dec s.inExpr
    s.rowcount = rc

proc sendRel*(s: Sess, r: Rel, cmd = 0xC1) =
  s.sink.meta(r.cols)
  let lim = if s.rcLimit > 0: min(s.rcLimit, r.rows.len) else: r.rows.len
  if not s.fmtonly: (for i in 0 ..< lim: s.sink.row(r.rows[i]))
  s.rowcount = lim
  s.sink.done(lim, cmd)

proc insertRows(s: Sess, t: Tbl, cols: seq[int], types: seq[SqlType], rows: Rows, verb = "INSERT", want = true): Rows
proc output(s: Sess, st: Stmt, t: Tbl, ins, del: Rows, src: Rel = nil, act: seq[string] = @[]) =
  if st.output.len == 0: return
  var rc: seq[RCol]
  for a in ["inserted", "deleted"]: (for i, x in t.cols: rc.add RCol(name: x.name, alias: a, typ: x.typ, nullable: true, u: (if a == "inserted": 0 else: 1), o: i))
  if act.len > 0: rc.add RCol(name: "$action", typ: ty(tNVarchar, 10), u: 2)
  if src != nil: (for x in src.cols: (var y = x; y.u += 10; rc.add y))
  let sc = Scope(cols: rc, level: 0)
  let r = relOf(@[])
  var fs: seq[Fn]
  for it in st.output:
    if it.e.k == ekStar:
      for i, x in rc: (if ciEq(x.alias, it.e.parts[0]): (r.cols.add RCol(name: x.name, typ: x.typ, nullable: true); fs.add (proc(i: int): Fn = (proc(c: Ctx): Value = c.cur[0][][i]))(i)))
    else:
      let ce = s.compile(it.e, sc)
      r.cols.add RCol(name: (if it.alias != "": it.alias elif it.e.k == ekCol: it.e.parts[^1] else: ""), typ: ce.t, nullable: true); fs.add ce.f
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
    if t.fks.len > 0: s.checkFk(t, id, verb)
    if want: result.add t.getRow(id)
  if not last.isNull:
    s.frame.identity = last
    s.derniereId = last
    if t.logged: s.wal.add 'N'; s.wal.wI t.id; s.wal.wI t.lastId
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
      of "CASCADE": s.lockTbl(c, lkIX); discard s.deleteRows(c, k.ids32, want = false)
      of "SET NULL": (s.lockTbl(c, lkIX); var rr: Rows; (for _ in k: rr.add newSeq[Value](f.cols.len)); var tt: seq[SqlType]; (for q in f.cols: tt.add c.cols[q].typ); discard s.updateRows(c, k.ids32, f.cols, rr, tt))
      else: raise err(547, "The " & verb & " statement conflicted with the REFERENCE constraint \"" & f.name & "\". The conflict occurred in database \"" & s.db.name & "\", table \"" & c.fullName & "\", column '" & c.cols[f.cols[0]].name & "'.")
proc updateRows(s: Sess, t: Tbl, ids: seq[int32], cols: seq[int], vals: Rows, types: seq[SqlType], want = true): tuple[ins, del: Rows] =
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
        discard s.updateRows(c, k.ids32, f.cols, rr, tt)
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
    if x.sel.setop == "UNION ALL": d.scope = ns; s.recursive(d, newCtx(s))
    result = ns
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
    if nm.len == 1 and ciEq(x.name, nm[0]): return (nil, nm[0], "", nil)
  if hit == nil and nm.len == 1:
    for x in st.frm: (if x.k == tsSub and ciEq(x.alias, nm[0]): return (nil, nm[0], "", nil))
  let t = s.findTbl(parts)
  if t == nil:
    let o = s.findObj(parts)
    if o != nil and o.k == oView: return (nil, (if hit != nil: hit.alias else: nm[^1]), okey(o.schema, o.name), o)
    raise err(208, "Invalid object name '" & parts.join(".") & "'.")
  (t, (if hit != nil: hit.alias else: nm[^1]), okey(t.schema, t.name), nil)

proc rowsFor(s: Sess, st: Stmt, t: Tbl, alias: string, extra: HashSet[string]): tuple[r: Rel, ctx: Ctx, sc: Scope] =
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
  let c = newCtx(s)
  var u = 0
  let r = try: s.planGroup(frm, preds, base, 0, c, need, extra, u) finally: s.ridTbl = nil
  (r, c, Scope(cols: r.cols, parent: base, level: 0))
proc deepSrcNames(x: Src, need: var HashSet[string]) =
  var acc: seq[string]
  deepSrc(x, proc(e: Expr) = (if e.k == ekStar: acc.add "*" else: acc.add lc(e.parts[^1])))
  for a in acc: need.incl a
proc colList(t: Tbl): seq[int] = (for i, x in t.cols: (if not x.computed and not x.identity and x.gen == "" and x.typ.id != tTimestamp: result.add i))

proc simpleView(s: Sess, o: Obj): Tbl =
  ## vue modifiable : une seule table, colonnes directes
  let q = o.st.sel
  if q.setop != "" or q.frm.len != 1 or q.frm[0].k != tsName or q.group.len > 0 or q.isDist or q.top != nil: return nil
  s.findTbl(q.frm[0].parts)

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
proc doInsert(s: Sess, st: Stmt) =
  if st.tgt.k == tsName and st.tgt.parts.len == 1 and s.frame.ins != nil and st.tgt.parts[0].ciEq("inserted"): raise err(286, "The logical tables INSERTED and DELETED cannot be updated.")
  var t: Tbl
  var key = ""
  var view: Obj
  (t, _, key, view) = s.targetOf(st)
  if view != nil:
    let tr = s.triggers(key, "INSERT", "INSTEAD")
    if tr.len == 0:
      t = s.simpleView(view)
      if t == nil: raise err(4405, "View or function '" & view.name & "' is not updatable because the modification affects multiple base tables.")
      key = okey(t.schema, t.name); view = nil
  # colonnes visées
  var shape = t
  if view != nil:
    shape = Tbl(name: view.name, schema: view.schema)
    for i, c in s.viewCols(view): shape.cols.add ColInfo(name: c.name, typ: c.typ, nullable: true)
  var cols: seq[int]
  if st.cols.len > 0:
    for n in st.cols:
      let i = shape.colIdx(n)
      if i < 0: raise err(207, "Invalid column name '" & n & "'.")
      if i in cols: raise err(264, "The column name '" & n & "' is specified more than once in the SET clause or column list of an INSERT. A column cannot be assigned more than one value in the same clause. Modify the clause to make sure that a column is updated only once. If this statement updates or inserts columns into a view, column aliasing can conceal the duplication in your code.")
      cols.add i
  else:
    cols = shape.colList
    if s.idInsert == t and t != nil: (cols = @[]; for i, x in t.cols: (if not x.computed and x.gen == "" and x.typ.id != tTimestamp: cols.add i))
  var r: Rel
  if st.flag: r = Rel(rows: @[newSeq[Value]()]); cols = @[]
  elif st.exec != nil:
    let k = CapSink()
    let old = s.sink
    s.sink = k
    try: s.runStmts(@[st.exec]) finally: s.sink = old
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
    r = s.execSelect(st.sel, s.withScope(st), newCtx(s))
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
        let want = st.output.len > 0 or t.logged and s.triggers(key, "INSERT", "AFTER").len > 0
        ins = s.insertRows(t, cols, ts, r.rows, want = want)
        if n != nil: n.read += r.rows.len; n.outp += r.rows.len; n.pages += t.pages(r.rows.len); n.detail = $t.ixs.len & " index à maintenir"
      s.output(st, t, ins, nil)
      if t.logged:
        var cn: seq[string]
        for x in t.cols: cn.add lc(x.name)
        s.fire(s.triggers(key, "INSERT", "AFTER"), t, ins, nil, cn)
    s.rowcount = r.rows.len
  s.sink.done((if s.nocount: -1 else: s.rowcount), 0xC3)

proc majLignes(s: Sess, st: Stmt, t: Tbl, alias, key: string, cteQ: Select)
proc doUpdate(s: Sess, st: Stmt) =
  if st.s != "":     # where current of
    let cu = s.cursorOf(st.s)
    discard cu
    raise err(50000, "UPDATE ... WHERE CURRENT OF n'est pas pris en charge ; utilisez la clé primaire.")
  var (t, alias, key, view) = s.targetOf(st)
  if t == nil and view != nil and s.triggers(key, "UPDATE", "INSTEAD").len == 0:
    let b = s.simpleView(view)
    if b == nil: raise err(4405, "View or function '" & view.name & "' is not updatable because the modification affects multiple base tables.")
    st.tgt.parts = @[b.schema, b.name]
    if view.st.sel.where != nil: st.where = (if st.where == nil: view.st.sel.where else: Expr(k: ekAnd, a: @[st.where, view.st.sel.where], src: st.src))
    s.doUpdate(st); return
  # UPDATE à travers une CTE ou une sous-requête du FROM : with t as (select top (1) ... order by ...) update t set ...
  var cteQ: Select
  if t == nil and view == nil:
    if st.frm.len == 0 or st.frm.len == 1 and st.frm[0].k == tsName and ciEq(st.frm[0].parts[^1], alias):
      for x in st.ctes: (if ciEq(x.name, alias): (cteQ = Select(); cteQ[] = x.sel[]; (for i, n in x.cols: (if i < cteQ.items.len: cteQ.items[i].alias = n))))
    elif st.frm.len == 1 and st.frm[0].k == tsSub: (cteQ = Select(); cteQ[] = st.frm[0].sel[])
    if cteQ == nil: raise err(50000, "UPDATE à travers une CTE jointe à d'autres tables : non pris en charge ; modifiez la table de base.")
    if cteQ.setop == "" and cteQ.frm.len == 1 and cteQ.frm[0].k == tsName and cteQ.group.len == 0 and not cteQ.isDist: t = s.findTbl(cteQ.frm[0].parts)
    if t == nil: raise err(4405, "View or function '" & alias & "' is not updatable because the modification affects multiple base tables.")
    key = okey(t.schema, t.name)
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
proc majLignes(s: Sess, st: Stmt, t: Tbl, alias, key: string, cteQ: Select) =
  var need: HashSet[string]
  for x in st.sets: namesE(x.e, need)
  if st.output.len > 0: (for x in st.output: namesE(x.e, need))
  s.atomic:
    s.lockDml(t, st.tgt.hints, 0)
    let (r, c, sc) = (if cteQ == nil: s.rowsFor(st, t, alias, need) else: (block:
      s.ridTbl = t; s.ridAlias = cteQ.frm[0].alias
      let base = s.withScope(st)
      let f = Select(items: @[SelItem(e: Expr(k: ekStar))], frm: @[Src(k: tsSub, sel: cteQ, alias: alias)], where: st.where, src: st.src)
      let x = try: s.execSelect(f, base, newCtx(s)) finally: s.ridTbl = nil
      for z in x.cols.mitems: z.alias = alias
      (x, newCtx(s), Scope(cols: x.cols, parent: base, level: 0))))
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
        else: ce = s.compile(x.e, sc)
        if x.setOp != "=" and x.setOp != "":
          let tt = t
          ce = s.arith(x.setOp[0..0], CE(t: t.cols[i].typ, nullable: true, f: (proc(i: int): Fn = (proc(c: Ctx): Value = tt.data[i].get(c.cur[0][][rid].i.int)))(i)), ce)
        cols.add i; fs.add ce.f; ts.add ce.t
        if x.setVar != "": (let b = s.findVar(x.setVar); bx.add (b, s.toT(ce, b.t).f))
      else:
        let b = s.findVar(x.setVar)
        ce = s.compile(x.e, sc)
        if x.setOp != "=": ce = s.arith(x.setOp[0..0], CE(t: b.t, nullable: true, f: proc(c: Ctx): Value = b.v), ce)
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
      for (b, f) in bx: b.v = f(c)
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
        let want = st.output.len > 0 or t.logged and (s.triggers(key, "UPDATE", "AFTER").len > 0 or s.children(t).len > 0)
        r.rows = nil
        if cols.len > 0: res = s.updateRows(t, ids, cols, vals, ts, want)
        if n != nil:
          n.read += ids.len; n.outp += ids.len; n.pages += t.pages(ids.len); n.detail = "colonnes : " & cn.join(", ")
          let tip = "UPDATE|" & t.fullName & "|" & cn.join(",") & "|" & $ids.len & "|" & $t.live
          if tip notin n.tips: n.tips.add tip
      s.output(st, t, res.ins, res.del, srcR)
      if t.logged: s.fire(s.triggers(key, "UPDATE", "AFTER"), t, res.ins, res.del, cn)
    s.rowcount = ids.len
  s.sink.done((if s.nocount: -1 else: s.rowcount), 0xC5)

proc doDelete(s: Sess, st: Stmt) =
  if st.s != "": raise err(50000, "DELETE ... WHERE CURRENT OF n'est pas pris en charge ; utilisez la clé primaire.")
  var (t, alias, key, view) = s.targetOf(st)
  if t == nil and view != nil and s.triggers(key, "DELETE", "INSTEAD").len == 0:
    let b = s.simpleView(view)
    if b == nil: raise err(4405, "View or function '" & view.name & "' is not updatable because the modification affects multiple base tables.")
    st.tgt.parts = @[b.schema, b.name]
    if view.st.sel.where != nil: st.where = (if st.where == nil: view.st.sel.where else: Expr(k: ekAnd, a: @[st.where, view.st.sel.where], src: st.src))
    s.doDelete(st); return
  if t == nil:
    # DELETE à travers une CTE : with d as (select ..., row_number() ... from t) delete from d where rn > 1
    for x in st.ctes & (if st.frm.len == 1 and st.frm[0].k == tsSub: (block: (var z: Cte; z.name = st.frm[0].alias; z.sel = st.frm[0].sel; @[z])) else: @[]):
      if ciEq(x.name, alias):
        let q = x.sel
        var bt: Tbl
        if q.setop == "" and q.frm.len == 1 and q.frm[0].k == tsName: bt = s.findTbl(q.frm[0].parts)
        if bt == nil: raise err(4405, "View or function '" & x.name & "' is not updatable because the modification affects multiple base tables.")
        let q2 = Select(); q2[] = q[]
        q2.items.add SelItem(e: Expr(k: ekCol, parts: @[q.frm[0].alias, "$rid"]), alias: "rid0")
        s.atomic:
          s.lockDml(bt, q.frm[0].hints, 0)
          s.ridTbl = bt; s.ridAlias = q.frm[0].alias
          let f = Select(items: @[SelItem(e: Expr(k: ekCol, parts: @["rid0"]))], frm: @[Src(k: tsSub, sel: q2, alias: alias)], where: st.where, src: st.src)
          let r = try: s.execSelect(f, nil, newCtx(s)) finally: s.ridTbl = nil
          var ids: seq[int32]
          for y in r.rows: ids.add y[0].i.int32
          let del = s.deleteRows(bt, ids)
          s.output(st, bt, nil, del)
          s.fire(s.triggers(okey(bt.schema, bt.name), "DELETE", "AFTER"), bt, nil, del, @[])
          s.rowcount = ids.len
        s.sink.done((if s.nocount: -1 else: s.rowcount), 0xC4)
        return
    raise err(50000, "DELETE sur une vue avec déclencheur INSTEAD OF DELETE : non pris en charge.")
  var need: HashSet[string]
  if st.output.len > 0: (for x in st.output: namesE(x.e, need))
  s.atomic:
    s.lockDml(t, st.tgt.hints, 0)
    let (r, c, sc) = s.rowsFor(st, t, alias, need)
    s.lockDml(t, st.tgt.hints, r.rows.len)
    let rid = sc.findIn(@["$rid"])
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
        del = s.deleteRows(t, ids, want = st.output.len > 0 or t.logged and s.triggers(key, "DELETE", "AFTER").len > 0)
        if n != nil: n.read += r.rows.len; n.outp += ids.len; n.pages += t.pages(ids.len)
      s.output(st, t, nil, del)
      if t.logged: s.fire(s.triggers(key, "DELETE", "AFTER"), t, nil, del, @[])
    s.rowcount = ids.len
    discard c
  s.sink.done((if s.nocount: -1 else: s.rowcount), 0xC4)

proc doMerge(s: Sess, st: Stmt) =
  let (t, _, key, _) = s.targetOf(st)
  if t == nil: raise err(50000, "MERGE : la cible doit être une table.")
  s.atomic:
    s.lockTbl(t, lkX)          # la cible est lue en entier : verrou de table
    let base = s.withScope(st)
    let c = newCtx(s)
    let star = toHashSet(["*"])
    var none: seq[Pred]
    var u = 0
    let tg = Src(k: st.tgt.k, parts: st.tgt.parts, alias: (if st.tgt.alias != "": st.tgt.alias else: st.tgt.parts[^1]))
    s.ridTbl = t; s.ridAlias = tg.alias
    let rt = s.planGroup(@[tg], none, base, 0, c, star, star, u)
    s.ridTbl = nil
    let rs0 = s.planGroup(st.frm, none, base, 0, c, star, star, u)
    let rs = Rel(cols: rs0.cols & @[RCol(name: "$src", typ: ty(tInt), hidden: true)], rows: newRows())
    for i in 0 ..< rs0.rows.len: (var x = rs0.rows.take(i); x.add iv(1); rs.rows.add x)
    var byS = false
    for a in st.acts: (if a.bySource: byS = true)
    var on: seq[Expr]
    conj(st.where, on)
    let r = s.outerJoin(rs, rt, on, (if byS: jFull else: jLeft), base, 0, c, Src(r: tg))
    let sc = Scope(cols: r.cols, parent: base, level: 0)
    let (rid, sr) = (sc.findIn(@["$rid"]), sc.findIn(@["$src"]))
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
proc delObj(s: Sess, db: Db, k: string) =
  let old = db.objs[k]
  let d = db
  if d.name != "tempdb": s.ddl = true
  db.objs.del k
  s.undo.add Undo(k: uProc, p: proc() = d.objs[k] = old)
  if d.name != "tempdb": s.wal.add 'o'; s.wal.wS d.name; s.wal.wS k
proc logTable(s: Sess, db: Db, o: Obj, data = false) =
  ## définition modifiée (et contenu réécrit si nécessaire)
  o.modified = nowTicks()
  if o.tbl.isTemp or db.name == "tempdb": return
  s.wal.wObj(db, o)
  if data and not o.tbl.schemaOnly:
    s.wal.add 'Z'; s.wal.wI o.tbl.id
    for r in 0 ..< o.tbl.alive.len: (if o.tbl.alive[r]: (s.wal.add 'I'; s.wal.wI o.tbl.id; s.wal.wI r; (for c in o.tbl.data: s.wal.wV c.get(r)); s.walFlot))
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
    if not c.column: x.keys.add (i, k.desc) else: x.incl.add i
    if x.pk: t.cols[i].nullable = false
  for k in c.incl:
    let i = t.colIdx(k)
    if i < 0: raise err(1911, "Column name '" & k & "' does not exist in the target table or view.")
    x.incl.add i
  if c.column and x.incl.len == 0: (for i in 0 ..< t.cols.len: x.incl.add i)
  x.filter = c.filter
  x.compress = (if c.column: "COLUMNSTORE" else: c.opts.optV("DATA_COMPRESSION"))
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
  let tt = t
  s.undo.add Undo(k: uProc, p: proc() = (let i = tt.ixs.find(x); (if i >= 0: tt.ixs.delete i)))
proc mkCol(s: Sess, t: Tbl, d: ColDef, db: Db): ColInfo =
  result = ColInfo(name: d.name, typ: d.typ, nullable: d.nullable, identity: d.identity, computed: d.computed, persisted: d.persisted, rowGuid: d.rowGuid, seed: d.seed, incr: d.incr, def: d.def, defName: d.defName, gen: d.gen)
  if d.typName.len > 0: result.typ = s.userType(d.typName); result.udt = d.typName[^1]
  if d.def != nil and not d.computed and result.defName == "": result.defName = sfx("DF__" & t.name & "__" & d.name)
  if d.computed:
    let sc = Scope(level: 0)
    for i, x in t.cols: sc.cols.add RCol(name: x.name, alias: t.name, typ: x.typ, nullable: x.nullable, o: i)
    let ce = s.compile(d.def, sc)
    result.typ = ce.t; result.nullable = ce.nullable
proc addCons(s: Sess, t: Tbl, c: Constr, chk: bool) =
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
    let f = Fk(name: (if c.name == "": sfx("FK__" & t.name) else: c.name), refT: c.refT, refCols: c.refCols, onDel: c.onDel, onUpd: c.onUpd)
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
  t.autoIx.clear; t.probes.clear; inc t.ver
proc snap(s: Sess, t: Tbl) =
  ## sauvegarde complète de la structure pour annulation
  let k = Tbl()
  k[] = t[]
  k.ixs = t.ixs; k.fks = t.fks; k.checks = t.checks
  var cs: seq[ColInfo]
  for c in t.cols: (let n = ColInfo(); n[] = c[]; cs.add n)
  k.cols = cs
  let tt = t
  s.undo.add Undo(k: uProc, p: proc() = (tt[] = k[];  (for x in tt.ixs: x.dropIx); tt.autoIx.clear))
proc alterTable(s: Sess, st: Stmt) =
  let r = s.resolve(st.name)
  let t = s.findTbl(st.name)
  if t == nil: raise err(4902, "Cannot find the object \"" & st.name.join(".") & "\" because it does not exist or you do not have permissions.")
  let o = if t.isTemp: Obj(tbl: t) else: s.findObj(st.name)
  s.lockX(t)
  s.snap(t)
  case st.s
  of "ADD":
    let vac = t.live != t.alive.len   # lignes renumérotées : le contenu doit être rejournalisé
    t.vacuum
    let per = st.opts.optV("PERIOD")
    if per != "": t.period = per.split(',')
    for d in st.cdefs:
      if t.colIdx(d.name) >= 0: raise err(2705, "Column names in each table must be unique. Column name '" & d.name & "' in table '" & t.name & "' is specified more than once.")
      let c = s.mkCol(t, d, r.db)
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
  of "ALTERCOL":
    let d = st.cdefs[0]
    let i = t.colIdx(d.name)
    if i < 0: raise err(4924, "ALTER TABLE ALTER COLUMN failed because column '" & d.name & "' does not exist in table '" & t.name & "'.")
    t.vacuum
    let nt = if d.typName.len > 0: s.userType(d.typName) else: d.typ
    var nd = t.colFor(nt)
    let ot = t.cols[i].typ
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
  let r = s.resolve(st.name)
  let sch = s.schemaOk(r.db, r.schema)
  let old = r.db.objs.getOrDefault(okey(sch, r.name))
  if old != nil and not (st.orAlter or st.alter): raise err(2714, "There is already an object named '" & r.name & "' in the database.", 16, 3)
  if old == nil and st.alter: raise err(208, "Invalid object name '" & st.name.join(".") & "'.", 16, 6)
  if old != nil and old.k != k: raise err(2010, "Cannot perform alter on '" & st.name.join(".") & "' because it is an incompatible object type.")
  let o = Obj(id: (if old != nil: old.id else: newId()), k: k, schema: sch, name: r.name, created: (if old != nil: old.created else: nowTicks()), modified: nowTicks())
  o.text = st.src[].strip(leading = false)      # tout le lot, commentaires de tête compris : mêmes numéros de ligne que l'original
  # conserve CREATE dans le texte enregistré
  o.st = st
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
      for c in s.viewCols(o): t.cols.add ColInfo(name: c.name, typ: c.typ, nullable: true)
      t.initData
      s.addIndex(t, st.con); o.tbl = t
      s.undo.add Undo(k: uProc, p: proc() = o.tbl = nil)
      s.refreshView(o)
    else: s.addIndex(o.tbl, st.con)
    s.wal.wObj(r.db, o)
    return
  let t = s.findTbl(st.name)
  if t == nil: raise err(1088, "Cannot find the object \"" & st.name.join(".") & "\" because it does not exist or you do not have permissions.")
  s.lockX(t)
  if st.con.opts.optV("DROP_EXISTING").ciEq("ON"):
    for i in 0 ..< t.ixs.len: (if ciEq(t.ixs[i].name, st.con.name): (let x = t.ixs[i]; t.ixs.delete i; s.undo.add Undo(k: uProc, p: proc() = t.ixs.add x); break))
  s.addIndex(t, st.con)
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
      let r = s.resolve(nm)
      let o = s.findObj(nm)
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
    of "VIEW", "PROCEDURE", "PROC", "FUNCTION", "TRIGGER", "SEQUENCE":
      let r = s.resolve(nm)
      let o = s.findObj(nm)
      let w = (case st.s
        of "VIEW": oView
        of "FUNCTION": oFunc
        of "TRIGGER": oTrig
        of "SEQUENCE": oSeq
        else: oProc)
      if o == nil or o.k != w: miss(st.s.toLowerAscii)
      s.delObj(r.db, okey(o.schema, o.name))
    of "INDEX":
      let t = s.findTbl(nm[1 .. ^1])
      let vo = s.findObj(nm[1 .. ^1])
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
      elif not tt.isTemp: s.logTable(s.resolve(nm[1 .. ^1]).db, vo)
    of "SCHEMA":
      let i = s.db.schemas.find(nm[0])
      if i < 0: miss("schema")
      for o in s.db.objs.values: (if ciEq(o.schema, nm[0]): raise err(3729, "Cannot drop schema '" & nm[0] & "' because it is being referenced by object '" & o.name & "'."))
      s.db.schemas.delete i; s.logDb(s.db)
    of "DATABASE":
      let d = findDb(nm[0])
      if d == nil: miss("database")
      if d.id <= 4: raise err(3708, "Cannot drop the database '" & nm[0] & "' because it is a system database.")
      if d == s.db: raise err(3702, "Cannot drop database \"" & nm[0] & "\" because it is currently in use.")
      srv.dbs.del lc(nm[0]); s.wal.add 'b'; s.wal.wS nm[0]
    of "TYPE": (let k = "$type." & lc(nm[^1]); (if k notin s.db.objs: miss("type")); s.delObj(s.db, k))
    of "PARTITION FUNCTION": (let k = "$pf." & lc(nm[^1]); (if k notin s.db.objs: miss("partition function")); s.delObj(s.db, k))
    of "PARTITION SCHEME": (let k = "$ps." & lc(nm[^1]); (if k notin s.db.objs: miss("partition scheme")); s.delObj(s.db, k))
    else: raise err(50000, "DROP " & st.s & " n'est pas pris en charge.")
proc logDb(s: Sess, d: Db) =
  s.wal.add 'B'; s.wal.wS d.name; s.wal.wI d.id; s.wal.wI d.created; s.wal.wI d.compat; s.wal.wL d.schemas; s.wal.add chr(ord(d.rcsi) + 2 * ord(d.snap))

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
        if s.dry == 0: s.hoist(o.st.body); discard s.runBody(o.st.body)
        result = relOf(@[])
        for c in t.cols: result.cols.add RCol(name: c.name, typ: c.typ, nullable: c.nullable)
        for i in 0 ..< t.alive.len: (if t.alive[i]: result.rows.add t.getRow(i))
      if n != nil: n.outp += result.rows.len
  finally: s.frame = fr; dec s.nest; dec s.inExpr; s.rowcount = rc
type Arg* = tuple[name: string, v: Value, t: SqlType, box: VarBox]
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
      try: b.v = convertTo(a.v, a.t, t)
      except SqlErr as e: raise err(8114, "Error converting data type " & a.t.baseName & " to " & t.baseName & ".")
    f.vars[ps[k].name] = b; seen[k] = true
  for j, p in ps:
    if not seen[j]:
      let t = if p.typName.len > 0: s.userType(p.typName) else: p.typ
      if p.def == nil and t.id != tTable: raise err(201, "Procedure or function '" & o.name & "' expects parameter '" & p.name & "', which was not supplied.", 16, 4)
      f.vars[p.name] = VarBox(t: t, v: (if p.def == nil: Null else: s.toT(s.compile((if p.def.k == ekCol: litE(sv(p.def.parts[0]), ty(tVarchar, 100)) else: p.def), nil), t).f(newCtx(s))))
  let fr = s.frame
  let (nc, xa, tr0) = (s.nocount, s.xabort, s.tran)
  let iso = s.isolation
  s.frame = f; inc s.nest
  try:
    s.stat("proc" & o.name, "Procédure", o.schema & "." & o.name):
      s.hoist(o.st.body)
      discard s.runBody(o.st.body)
  finally:
    s.frame = fr; dec s.nest; s.nocount = nc; s.xabort = xa; s.isolation = iso
  for i, a in args:
    if a.box != nil and a.box.tbl == nil:
      let k = if a.name != "": a.name else: ps[i].name
      a.box.v = convertTo(f.vars[k].v, f.vars[k].t, a.box.t)
  if s.tran != tr0 and tr0 > 0 and s.tran == 0 or s.tran > tr0:
    let e = err(266, "Transaction count after EXECUTE indicates a mismatching number of BEGIN and COMMIT statements. Previous count = " & $tr0 & ", current count = " & $s.tran & ".", 16, 2)
    s.sink.info(e.num, e.state, e.sev, e.msg, s.lineNo, o.name)
  if f.ret.isNull: 0 else: convertTo(f.ret, ty(tNull), ty(tInt)).i.int

proc execDyn(s: Sess, sql: string, f: Frame) =
  let fr = s.frame
  let nc = s.nocount
  s.frame = f; inc s.nest
  new f.src; f.src[] = sql
  let db = s.db
  try:
    s.stat("dyn", "SQL dynamique", ""):
      if n != nil: n.detail = short(sql)
      let l = parseBatch(sql)
      s.hoist(l)
      discard s.runBody(l)
  finally: s.frame = fr; dec s.nest; s.nocount = nc; s.db = db
proc paramDefs*(sql: string): seq[Param] =
  if sql.strip == "": return
  var p = initParser(sql)
  p.paramList
proc callProc*(s: Sess, name: seq[string], args: seq[Arg]): int =
  let nm = lc(name[^1])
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
  let o = s.findObj(name)
  if o != nil and o.k == oProc:
    let r = s.resolve(name)
    let db = s.db
    s.db = r.db
    try: return s.runProc(o, args) finally: s.db = db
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
        var x = if k < a.len: (if a[k].isNull: "(null)" elif f[j] in {'x', 'X'} and a[k].kind == vInt: toHex(a[k].i).strip(trailing = false, chars = {'0'}) else: toStr(a[k], ty(tVarchar, -1))) else: "(null)"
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
proc isAbort(s: Sess, e: SqlErr): bool = s.xabort and e.sev > 10 or e.num in AbortNums or e.sev >= 20 or e.state == 255 or s.halted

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

proc runOne(s: Sess, st: Stmt): Flow
var tryDepth {.threadvar.}: int
proc handleErr(s: Sess, e: SqlErr, st: Stmt) =
  if e.line == 0: e.line = st.line
  if e.procName == "" and s.frame != nil: e.procName = s.frame.procName
  s.lastErr = e.num
proc run1(s: Sess, st: Stmt): Flow =
  s.lineNo = st.line
  s.ceder
  # partagée : avec les lectures des autres sessions ; sinon seule. Rien ne change au milieu d'une requête.
  let avant = mode
  if s.inExpr == 0:
    if s.partageable(st): (if mode == mExclusif: descendre())
    elif mode == mPartage: monter()
  inc s.enInstr
  defer:
    dec s.enInstr
    if s.enInstr > 0 and avant == mExclusif and mode == mPartage: monter()
  let ts0 = s.stTs
  s.stTs = srv.cts
  defer: (s.endStmt; s.stTs = ts0)
  let dbg = s.dbg != nil and s.dbg.on
  if dbg: s.dbgStep(st)
  let (dn, dr, dt, df) = (s.nest, s.nread, (if dbg: getMonoTime() else: MonoTime()), s.frame)
  let dw = if dbg: s.dbg.waited else: 0
  try:
    if s.statsOn and s.node != nil and st.k notin {sBlock, sSetOpt, sDeclare}:
      let nd = s.node.child("st" & $st.pos, stName(st))
      let prev = s.node
      nd.line = st.line; inc nd.execs
      if nd.detail == "": nd.detail = short(st.src[][st.pos ..< (if st.k in {sIf, sWhile}: min(st.src[].len, st.e.fin) elif st.k == sTry: st.pos + 9 else: min(st.fin, st.src[].len))], 200)
      let t0 = getMonoTime()
      s.node = nd
      try: result = s.runOne(st)
      finally:
        nd.ns += (getMonoTime() - t0).inNanoseconds
        s.node = prev
    else: result = s.runOne(st)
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

proc evalScalar(s: Sess, e: Expr, t: SqlType): Value = s.toT(s.compile(e, nil), t).f(newCtx(s))
proc cond(s: Sess, e: Expr): bool = s.compile(e, nil).f(newCtx(s)).isTrue

proc runOne(s: Sess, st: Stmt): Flow =
  result = fNone
  case st.k
  of sSelect:
    let q = st.sel
    if q.into.len > 0:
      let nm = q.into[^1]
      let r = s.execSelect(q, nil, newCtx(s))
      s.atomic:
        let t = Tbl(id: newId(), name: nm)
        for i, c in r.cols:
          if c.name == "": raise err(1038, "An object or column name is missing or empty. For SELECT INTO statements, verify each column has a name. For other statements, look for empty alias names. Aliases defined as \"\" or [] are not allowed. Change the alias to a valid name.", 15)
          for j in 0 ..< i: (if ciEq(r.cols[j].name, c.name): raise err(2705, "Column names in each table must be unique. Column name '" & c.name & "' in table '" & nm & "' is specified more than once."))
          var tt = c.typ
          if tt.id == tNull: tt = ty(tInt)
          if tt.id in {tVarchar, tNVarchar} and tt.len == 0: tt.len = 1
          let ci = ColInfo(name: c.name, typ: tt, nullable: c.nullable, identity: c.ident)
          if c.ident and c.tbl != nil: (let k = c.tbl.cols[c.tbl.colIdx(c.tbl.identName)]; ci.seed = k.seed; ci.incr = k.incr; t.lastId = c.tbl.lastId; t.idUsed = c.tbl.idUsed; ci.nullable = false)
          t.cols.add ci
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
          for i in 0 ..< r.rows.len:
            s.check
            let x = r.rows.take(i)
            let rid = t.rawAdd(x)
            if t.logged: s.wal.add 'I'; s.wal.wI t.id; s.wal.wI rid; (for v in x: s.wal.wV v); s.walFlot
          if n != nil: n.read += r.rows.len; n.outp += r.rows.len; n.pages += t.pages(r.rows.len)
        s.rowcount = r.rows.len
      s.sink.done((if s.nocount: -1 else: s.rowcount), 0xC1)
    else:
      let r = s.execSelect(q, nil, newCtx(s), top = true)
      if r.cols.len > 0: s.sendRel(r)
      else: s.sink.done((if s.nocount: -1 else: s.rowcount), 0xC1)
  of sInsert: s.doInsert(st)
  of sUpdate: s.doUpdate(st)
  of sDelete: s.doDelete(st)
  of sMerge: s.doMerge(st)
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
      if p.def != nil: b.v = s.evalScalar(p.def, b.t)
  of sSetVar:
    let b = s.findVar(st.s)
    if st.s2 == ".": raise err(50000, "SET @xml.modify() n'est pas pris en charge.")
    let e = if st.s2 == "=": st.e else: Expr(k: ekBin, op: st.s2[0..0], a: @[Expr(k: ekVar, s: st.s), st.e], src: st.src)
    b.v = s.evalScalar(e, b.t)
  of sSetOpt:
    let on = st.s2.ciEq("ON")
    for n0 in st.names:
      case n0[0]
      of "NOCOUNT": s.nocount = on
      of "XACT_ABORT": s.xabort = on
      of "FMTONLY": s.fmtonly = on
      of "NOEXEC", "PARSEONLY": s.noexec = on
      of "IMPLICIT_TRANSACTIONS": s.implicit = on
      of "CONCAT_NULL_YIELDS_NULL": s.concatNullOff = not on
      of "ROWCOUNT": s.rcLimit = (if st.s2.startsWith("@"): s.findVar(st.s2.toLowerAscii).v.i.int else: parseInt(st.s2))
      of "LOCK_TIMEOUT": s.lockTimeout = parseInt(st.s2)
      of "DATEFIRST": s.datefirst = (if st.s2.startsWith("@"): s.findVar(st.s2.toLowerAscii).v.i.int else: parseInt(st.s2))
      of "TEXTSIZE": s.textsize = parseInt(st.s2)
      of "LANGUAGE": s.lang = st.s2; s.datefirst = (if s.fr: 1 else: 7); jourDabord = s.fr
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
        if on and s.root == nil: s.root = StatNode(op: "Lot", key: "root", execs: 1); s.node = s.root
        if on and s.node == nil: s.node = s.root
      of "STATISTICS IO": s.statIo = on
      of "STATISTICS TIME": s.statTime = on
      else: discard
  of sIf:
    if s.cond(st.e): return s.runBody(st.body)
    elif st.els.len > 0: return s.runBody(st.els)
  of sWhile:
    while s.cond(st.e):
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
    if st.e != nil: s.frame.ret = (if s.frame.obj != nil and s.frame.obj.k == oFunc: s.evalScalar(st.e, s.frame.obj.st.ret) else: s.compile(st.e, nil).f(newCtx(s)))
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
      let e = err(o.num, o.msg, o.sev, 255)
      e.line = o.line; e.procName = o.procName
      raise e
    let e = err(s.evalScalar(st.es[0], ty(tInt)).i.int, toStr(s.evalScalar(st.es[1], ty(tNVarchar, 2048)), ty(tNVarchar)), 16, 255)
    if e.num < 50000: raise err(35100, "Error number " & $e.num & " in the THROW statement is outside the valid range. Specify an error number in the valid range of 50000 to 2147483647.")
    raise e
  of sRaise:
    var a: seq[Value]
    for x in st.es: a.add s.compile(x, nil).f(newCtx(s))
    let msg = if a[0].kind == vStr: fmtMsg(a[0].s[], a[3 .. ^1]) else: "Error " & $a[0].i & ", severity " & $a[1].i & ", state " & $a[2].i & " was raised, but no message with that error number was found in sys.messages."
    let sev = a[1].i.int
    let num = if a[0].kind == vStr: 50000 else: 18054
    if sev <= 10: s.sink.info((if sev == 0: 0 else: num), max(0, a[2].i.int), sev, msg, st.line, s.frame.procName); s.lastErr = (if "SETERROR" in st.s: num else: 0)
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
  of sExec:
    var nm = st.name
    if st.e != nil: (var p = initParser(toStr(s.findVar(st.e.s).v, ty(tNVarchar))); nm = p.qname)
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
    let r = s.callProc(nm, args)
    if st.s != "": (let b = s.findVar(st.s); b.v = convertTo(iv(r), ty(tInt), b.t))
  of sExecStr:
    let v = s.evalScalar(st.e, ty(tNVarchar, -1))
    if not v.isNull: s.execDyn(v.s[], s.newFrame(s.frame.obj, "", s.frame))
  of sBegin: s.beginTran; (if st.s != "" and s.tran == 1: s.saves[lc(st.s)] = (-1, 0'i64))
  of sCommit:
    if s.tran == 0: raise err(3902, "The COMMIT TRANSACTION request has no corresponding BEGIN TRANSACTION.")
    if s.doomed: raise err(3930, "The current transaction cannot be committed and cannot support operations that write to the log file. Roll back the transaction.")
    if s.tran == 1: s.commitAll else: dec s.tran
  of sRollback:
    if s.tran == 0: raise err(3903, "The ROLLBACK TRANSACTION request has no corresponding BEGIN TRANSACTION.")
    let k = lc(if st.s.startsWith("@"): toStr(s.findVar(st.s.toLowerAscii).v, ty(tNVarchar)) else: st.s)
    if k != "" and k in s.saves and s.saves[k].u >= 0:
      let p = s.saves[k]
      s.undoTo(p.u, true); s.walCoupe(p.w)
    elif k != "" and k notin s.saves: raise err(6401, "Cannot roll back " & st.s & ". No transaction or savepoint of that name was found.")
    else: s.rollbackAll
  of sSave:
    if s.tran == 0: raise err(628, "Cannot issue SAVE TRANSACTION when there is no active transaction.")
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
      s.dropAny(st)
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
      s.finishModule(st, oTrig)
  of sCreateSchema:
    for x in s.db.schemas: (if ciEq(x, st.name[0]): raise err(2714, "There is already an object named '" & st.name[0] & "' in the database.", 16, 6))
    s.atomic:
      s.db.schemas.add st.name[0]; s.logDb(s.db)
  of sCreateDb:
    if findDb(st.name[0]) != nil: raise err(1801, "Database '" & st.name[0] & "' already exists. Choose a different database name.", 16, 3)
    if s.tran > 0: raise err(226, "CREATE DATABASE statement not allowed within multi-statement transaction.", 16, 6)
    s.atomic:
      let d = newDb(st.name[0])
      d.id = 5
      for x in srv.dbs.values: d.id = max(d.id, x.id + 1)
      srv.dbs[lc(st.name[0])] = d; s.logDb(d)
  of sAlterDb:
    let d = if st.name[0] == "" or st.name[0].ciEq("CURRENT"): s.db else: findDb(st.name[0])
    if d == nil: raise err(911, "Database '" & st.name[0] & "' does not exist. Make sure that the name is entered correctly.")
    let u = strutils.splitWhitespace(st.s.toUpperAscii)
    let k = u.find("COMPATIBILITY_LEVEL")
    s.atomic:
      if k >= 0 and k + 2 < u.len: d.compat = parseInt(u[k+2])
      if "READ_COMMITTED_SNAPSHOT" in u: d.rcsi = u[u.find("READ_COMMITTED_SNAPSHOT") + 1] == "ON"
      if "ALLOW_SNAPSHOT_ISOLATION" in u: d.snap = u[u.find("ALLOW_SNAPSHOT_ISOLATION") + 1] == "ON"
      srv.versions = false
      for x in srv.dbs.values: (if x.rcsi or x.snap: srv.versions = true)
      s.logDb(d)
  of sCreateType:
    let k = "$type." & lc(st.name[^1])
    if k in s.db.objs: raise err(219, "The type '" & st.name.join(".") & "' already exists, or you do not have permission to create it.")
    s.atomic:
      let o = Obj(id: newId(), k: oType, schema: "$type", name: st.name[^1], typ: st.ret, created: nowTicks(), modified: nowTicks(), st: st)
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
    s.frame.cursors[st.s] = Cursor(sel: st.sel, pos: -1)
  of sSetCursorVar: s.findVar(st.s).cur = Cursor(sel: st.sel, pos: -1)
  of sOpen:
    let c = s.cursorOf(st.s)
    if c.open: raise err(16915, "The cursor is already open.")
    c.rel = s.execSelect(c.sel, nil, newCtx(s)); c.pos = -1; c.open = true; s.cursorRows = c.rel.rows.len
    if s.node != nil: (let tip = "CURSOR|" & st.s & "|" & $c.rel.rows.len; (if tip notin s.node.tips: s.node.tips.add tip))
  of sFetch:
    let c = s.cursorOf(st.s)
    if not c.open: raise err(16917, "Cursor is not open.")
    case st.s2
    of "NEXT": inc c.pos
    of "PRIOR": dec c.pos
    of "FIRST": c.pos = 0
    of "LAST": c.pos = c.rel.rows.len - 1
    of "ABSOLUTE": (let k = s.compile(st.e, nil).f(newCtx(s)).i.int; c.pos = (if k < 0: c.rel.rows.len + k else: k - 1))
    else: c.pos += s.compile(st.e, nil).f(newCtx(s)).i.int
    c.pos = max(-1, min(c.pos, c.rel.rows.len))
    if c.pos >= 0 and c.pos < c.rel.rows.len:
      s.fetchStatus = 0
      if st.cols.len > 0:
        if st.cols.len != c.rel.cols.len: raise err(16924, "Cursorfetch: The number of variables declared in the INTO list must match that of selected columns.")
        for i, n0 in st.cols: (let b = s.findVar(n0); b.v = convertTo(c.rel.rows[c.pos][i], c.rel.cols[i].typ, b.t))
      else: s.sendRel(Rel(cols: c.rel.cols, rows: @[c.rel.rows[c.pos]]))
      s.rowcount = 1
    else:
      s.fetchStatus = -1; s.rowcount = 0
      if st.cols.len == 0: s.sendRel(Rel(cols: c.rel.cols))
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
      if st.name[0] == "ALL":
        let po = s.findObj(st.names[0])
        for o in s.db.objs.values: (if o.k == oTrig and o.parent == okey(po.schema, po.name): (o.disabled = not st.flag; s.wal.wObj(s.db, o)))
      else:
        let o = s.findObj(st.name)
        if o == nil or o.k != oTrig: raise err(4902, "Cannot find the object \"" & st.name.join(".") & "\" because it does not exist or you do not have permissions.")
        o.disabled = not st.flag; s.wal.wObj(s.db, o)
  of sFulltext:
    let t = s.findTbl(st.name)
    if t == nil: raise err(1088, "Cannot find the object \"" & st.name.join(".") & "\" because it does not exist or you do not have permissions.")
    s.atomic:
      if st.cols.len > 0:
        t.ftCols = @[]
        for c in st.cols: (let i = t.colIdx(c); (if i < 0: raise err(1911, "Column name '" & c & "' does not exist in the target table or view.")); t.ftCols.add lc(t.cols[i].name))
      s.logTable(s.resolve(st.name).db, s.findObj(st.name))
  of sCheckpoint: checkpoint()
  of sBackup: s.doBackup(st)
  of sRestore: s.doRestore(st)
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
              try: (if x.tran > 0: x.rollbackAll) finally: espace = s.space
              x.unlock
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
        s.sink.info(8989, 1, 0, "CHECKDB found 0 allocation errors and " & $bad & " consistency errors in database '" & s.db.name & "' (" & $nt & " tables, " & $nr & " rows).", st.line, "")
        s.sink.done(-1, 0); return
      if u.startsWith("SHRINKDATABASE") or u.startsWith("SHRINKFILE"):
        # un seul fichier pour toutes les bases : les deux font la même chose
        s.compacter(st, court = "TRUNCATEONLY" in u); return
      if u.startsWith("DROPCLEANBUFFERS"):
        checkpoint(); dropClean()
        s.sink.info(2528, 1, 0, "DBCC execution completed. If DBCC printed error messages, contact your system administrator.", st.line, ""); return
    s.sink.info(50000, 1, 0, "Instruction acceptée sans effet : " & short(st.s, 80), st.line, "")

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
  for k, o in d.objs: (if o.k == oTable and o.tbl.glob and o.tbl.maker == s.id: ks.add k)
  if ks.len > 0:
    exclusif: (for k in ks: d.objs.del k)
proc closeSess*(s: Sess) =
  if s.tran > 0: s.rollbackAll
  s.unlock
  s.dropGlobals
  s.frame = nil
  s.space.close
proc resetSess*(s: Sess) =
  if s.tran > 0: s.rollbackAll
  s.unlock
  s.dropGlobals
  s.prio = 0
  s.frame = s.newFrame(nil, "", nil)
  s.nocount = false; s.xabort = false; s.fmtonly = false; s.noexec = false; s.implicit = false; s.concatNullOff = false; s.rcLimit = 0
  s.isolation = "READ COMMITTED"; s.lockTimeout = -1; s.statsOn = false; s.statIo = false; s.statTime = false; s.idInsert = nil
proc guarded*(s: Sess, body: proc()): bool =
  ## exécute un lot ; renvoie false si une erreur l'a interrompu
  tryDepth = 0
  espace = s.space
  s.errs = @[]; s.cancel = false; s.halted = false; s.cancelReq = false; s.status = "running"
  s.ioLog.clear
  if s.statsOn: s.root = StatNode(op: "Lot", key: "root", execs: 1); s.node = s.root
  else: s.root = nil; s.node = nil
  let t0 = getMonoTime()
  let nest = s.nest
  let fr = s.frame
  try:
    body()
    result = true
  except SqlErr as e:
    s.frame = fr; s.nest = nest; s.inExpr = 0; s.inStmt = 0; s.victim = false; s.dry = 0; s.viewDepth = 0; s.ridTbl = nil
    if e.line == 0: e.line = max(1, s.lineNo)
    s.lastErr = e.num
    if not s.cancel: s.sink.info(e.num, (if e.state == 255: 1 else: e.state), e.sev, e.msg, e.line, e.procName)
    if s.tran > 0 and (s.xabort or s.doomed or e.num in [245, 241, 242, 1205, 3960, 248]): s.rollbackAll
  if s.statIo:
    for k, v in s.ioLog: s.sink.info(3615, 1, 0, "Table '" & k & "'. Scan count " & $v.scans & ", logical reads " & $v.reads & ", physical reads " & $v.phys & ", page server reads 0, read-ahead reads 0, page server read-ahead reads 0, lob logical reads 0, lob physical reads 0, lob page server reads 0, lob read-ahead reads 0, lob page server read-ahead reads 0.", 1, "")
  if s.statTime:
    let ms = (getMonoTime() - t0).inMilliseconds
    s.sink.info(3613, 1, 0, "\n SQL Server Execution Times:\n   CPU time = " & $ms & " ms,  elapsed time = " & $ms & " ms.", 1, "")
  if s.root != nil:
    s.root.ns = (getMonoTime() - t0).inNanoseconds
    if s.statsOn and s.root.kids.len > 0 and not s.cancel:
      s.lastTree = s.root
      s.sendTree
    elif not s.statsOn and s.root.kids.len > 1:   # option coupée à la fin du lot mesuré
      s.lastTree = s.root; s.prevTree = s.root
  s.root = nil; s.node = nil
  s.status = "sleeping"
proc runBatch*(s: Sess, sql: string): bool {.discardable.} =
  s.lastSql = sql
  # les variables sont locales au lot ; les tables temporaires et curseurs restent
  s.frame.vars = initTable[string, VarBox]()
  s.frame.st = nil
  s.guarded(proc() =
    let l = parseBatch(sql)
    if s.noexec and not (l.len > 0 and l[0].k == sSetOpt): return
    s.hoist(l)
    s.runStmts(l))

proc bulkInsert*(s: Sess, t: Tbl, cols: seq[int], types: seq[SqlType], rows: seq[Row]) =
  s.atomic:
    s.lockDml(t, @[], rows.len)
    s.stat("bulk", "Copie en masse", t.fullName):
      discard s.insertRows(t, cols, types, rows, "BULK")
      if n != nil: n.read += rows.len; n.outp += rows.len
  s.rowcount = rows.len
