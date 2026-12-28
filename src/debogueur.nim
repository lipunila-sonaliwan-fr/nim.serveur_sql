# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- débogueur T-SQL ----
# Une session « de contrôle » pilote une autre session par des procédures sp_debug_*. Pendant une pause, la
# session déboguée garde ses verrous mais rend le moteur aux autres sessions.
proc dbgModule(f: Frame): string =
  if f == nil: "" elif f.obj != nil and f.procName != "": f.obj.schema & "." & f.obj.name elif f.src != nil: "(SQL dynamique)" else: "(lot)"
proc dbgFrames(s: Sess): seq[Frame] = (var f = s.frame; (while f != nil: (result.add f; f = f.caller)))
proc dbgSource(s: Sess, f: Frame): string =
  if f.obj != nil and f.obj.chiffre: "-- texte chiffré (WITH ENCRYPTION)"
  elif f.obj != nil and f.procName != "": f.obj.text elif f.src != nil: f.src[] else: s.lastSql
proc dbgText(st: Stmt): string =
  let a = st.pos
  let b = (case st.k
    of sIf, sWhile: st.e.fin
    of sTry: st.pos + 9
    else: st.fin)
  st.src[][a ..< max(a, min(b, st.src[].len))]
proc dbgServe(s: Sess, d: Dbg) =
  ## exécute dans la session en pause la demande déposée par la session de contrôle
  let q = d.req
  d.req = nil
  let (fr, nd, son, rc, le, er, sk, nc, dc) = (s.frame, s.node, s.statsOn, s.rowcount, s.lastErr, s.errs, s.sink, s.nocount, tryDepth)
  let ln = s.lineNo
  let k = CapSink()
  d.on = false; s.statsOn = false; s.sink = k; s.nocount = false; tryDepth = 1
  try:
    let fs = s.dbgFrames
    if q.level > 0 and q.level < fs.len: s.frame = fs[q.level]
    var l: seq[Stmt]
    try: l = parseBatch(q.sql)
    except SqlErr: l = parseBatch("select " & q.sql)
    s.hoist(l)
    s.runStmts(l)
    q.rows = s.rowcount
  except SqlErr as e: q.err = e.msg
  except CatchableError, Defect: q.err = getCurrentExceptionMsg()
  s.frame = fr; s.node = nd; s.statsOn = son; s.rowcount = rc; s.lastErr = le; s.errs = er; s.sink = sk; s.nocount = nc; tryDepth = dc; s.lineNo = ln
  d.on = true
  q.rels = k.rels; q.done = true
proc dbgPause(s: Sess, d: Dbg, why: string) =
  d.why = why; d.paused = true; d.depth = s.nest
  let was = s.status
  s.status = "debug"
  s.sink.flushOut
  let t0 = getMonoTime()
  defer: d.waited += (getMonoTime() - t0).inNanoseconds
  while d.paused:
    if d.req != nil: s.dbgServe(d); continue
    if s.poll != nil and s.poll(): (d.paused = false; s.status = was; s.cancel = true; raise err(0, "Annulé par le client", 11))
    if not sessions.anyIt(it.id == d.ctl): (d.on = false; d.paused = false; break)      # contrôleur parti : on reprend
    s.dormir(2)
  s.status = was
  if d.stop:
    d.stop = false; d.mode = dRun; s.arret
proc dbgStep(s: Sess, st: Stmt, again = false) =
  let d = s.dbg
  if not d.on or s.dry > 0 or st.k in {sBlock, sLabel, sTry} or st.k == sDeclare and not st.params.anyIt(it.def != nil): return
  s.frame.st = st
  var why = ""
  case d.mode
  of dInto: why = "pas"
  of dOver: (if s.nest <= d.depth: why = "pas")
  of dOut: (if s.nest < d.depth: why = "retour")
  of dRun: discard
  if d.halt: (d.halt = false; why = "pause demandée")
  if d.bps.len > 0:
    let m = lc(s.frame.dbgModule)
    for b in d.bps.mitems:
      if b.line == st.line and (b.module == m or b.module == "" and m == "(lot)"):
        if b.cond != "":
          let q = DbgReq(sql: "select iif(" & b.cond & ", 1, 0)")
          d.req = q; s.dbgServe(d)
          if q.err != "": why = "condition du point d'arrêt invalide : " & q.err
          if q.err != "" or q.rels.len == 0 or q.rels[0].rows.len == 0 or q.rels[0].rows[0][0].i != 1: continue
        inc b.hits
        why = "point d'arrêt"
  if why != "":
    d.err = ""
    s.dbgPause(d, why)
proc dbgError(s: Sess, e: SqlErr, st: Stmt) =
  let d = s.dbg
  if not d.on or not d.onErr or d.lastErr == e or s.cancel or s.halted: return
  d.lastErr = e
  s.frame.st = st
  d.err = "Msg " & $e.num & ", niveau " & $e.sev & " : " & e.msg
  s.dbgPause(d, "erreur")
proc dbgTrace(s: Sess, st: Stmt, depth: int, read0: int, t0: MonoTime, w0: int64) =
  ## flux : une ligne par instruction terminée
  let d = s.dbg
  if not d.on or st.k in {sBlock, sLabel, sTry, sIf, sWhile} or st.k == sDeclare: return
  inc d.seqNo
  d.trace.add DbgLine(no: d.seqNo, depth: depth, module: s.frame.dbgModule, line: st.line, text: short(dbgText(st), 160), read: s.nread - read0,
    rows: (if st.k in {sSelect, sInsert, sUpdate, sDelete, sMerge, sExec, sExecStr, sFetch}: s.rowcount else: -1), ns: max(0, (getMonoTime() - t0).inNanoseconds - (d.waited - w0)), err: s.lastErr)
  if d.trace.len > 5000: d.trace = d.trace[1000 .. ^1]

proc dbgTarget(id: int): Sess =
  for x in sessions: (if x.id == id: return x)
  raise err(50000, "Session " & $id & " introuvable.")
proc dbgVal(b: VarBox): Value =
  if b.tbl != nil: sv("table, " & $b.tbl.live & " ligne(s)")
  elif b.cur != nil: sv("curseur, " & (if b.cur.open: "position " & $(b.cur.pos + 1) & " / " & $b.cur.rel.rows.len else: "fermé"))
  elif b.v.isNull: Null
  else: sv(sub(toStr(b.v, b.t, (if b.v.kind == vBin: 1 else: 0)), 1, 4000))
proc debugProc(s: Sess, nm: string, a: proc(i: int, n: string): string): int =
  let t = dbgTarget((try: parseInt(a(0, "@spid")) except ValueError: 0))
  if nm != "sp_debug_attacher" and t.dbg == nil: raise err(50000, "La session " & $t.id & " n'est pas déboguée : EXEC sp_debug_attacher " & $t.id & ".")
  let d = t.dbg
  case nm
  of "sp_debug_attacher":
    if t == s: raise err(50000, "Une session ne peut pas se déboguer elle-même.")
    if d == nil: t.dbg = Dbg()
    t.dbg.on = true; t.dbg.ctl = s.id; t.dbg.mode = (if a(1, "@mode") == "continuer": dRun else: dInto); t.dbg.onErr = true; t.dbg.halt = false
  of "sp_debug_commande":
    let c = a(1, "@commande")
    case c
    of "entrer": d.mode = dInto; d.paused = false
    of "pas": d.mode = dOver; d.paused = false
    of "sortir": d.mode = dOut; d.paused = false
    of "continuer": d.mode = dRun; d.paused = false
    of "arreter": (if d.paused: (d.stop = true; d.paused = false) else: t.cancelReq = true)
    of "pause": d.halt = true
    of "erreurs": d.onErr = a(2, "@valeur") != "non"
    of "detacher": d.on = false; d.paused = false; d.bps = @[]
    else: raise err(50000, "Commande de débogage inconnue : " & c & " (entrer, pas, sortir, continuer, arreter, pause, erreurs, detacher).")
  of "sp_debug_point":
    let (m, l) = (lc(a(1, "@module")), (try: parseInt(a(2, "@ligne")) except ValueError: 0))
    var i = 0
    while i < d.bps.len: (if d.bps[i].module == m and (l == 0 or d.bps[i].line == l): d.bps.delete i else: inc i)
    if l > 0 and a(4, "@actif") != "0": d.bps.add DbgBp(module: m, line: l, cond: a(3, "@condition"))
  of "sp_debug_source":
    let fs = t.dbgFrames
    let lv = (try: parseInt(a(1, "@niveau")) except ValueError: 0)
    let r = mkRel("Module x;Source x")
    if lv < fs.len: r.rows.add @[sv(fs[lv].dbgModule), sv(t.dbgSource(fs[lv]))]
    s.sendRel(r)
  of "sp_debug_evaluer":
    if not d.paused: raise err(50000, "La session " & $t.id & " n'est pas en pause.")
    let q = DbgReq(sql: a(1, "@sql"), level: (try: parseInt(a(2, "@niveau")) except ValueError: 0))
    d.req = q
    while not q.done:
      if not d.paused or not sessions.anyIt(it == t): raise err(50000, "La session déboguée a repris son exécution.")
      if s.poll != nil and s.poll(): (s.cancel = true; raise err(0, "Annulé par le client", 11))
      s.dormir(1)
    if q.err != "": raise err(50000, q.err)
    for r in q.rels: s.sendRel(r)
  of "sp_debug_etat":
    # @attendre : attend au plus ce nombre de millisecondes qu'une pause ou la fin survienne
    let w = (try: parseInt(a(1, "@attendre")) except ValueError: 0)
    let since = (try: parseInt(a(2, "@depuis")) except ValueError: 0)
    let t0 = getMonoTime()
    while not d.paused and t.status != "sleeping" and (getMonoTime() - t0).inMilliseconds < w:
      if s.poll != nil and s.poll(): break
      s.dormir(2)
    let r = mkRel("Etat;Motif x;Module x;Ligne i;Position i;Fin i;Profondeur i;Texte x;Erreur x;Transactions i;LignesTouchees B;DernierNumero B;DerniereErreur i;EtatCurseur i")
    let f = t.frame
    let st = f.st
    let live = d.paused and st != nil
    # positions en caractères UTF-8 dans la source du module
    r.rows.add @[sv(if d.paused: "pause" elif t.status == "sleeping": "repos" else: "execution"), sv(d.why), sv(f.dbgModule), iv(if live: st.line else: 0), iv(if live: st.pos else: 0), iv(if live: st.pos + dbgText(st).len else: 0),
      iv(t.nest), sv(if live: dbgText(st) else: ""), sv(d.err), iv(t.tran), iv(t.rowcount), iv(d.seqNo), iv(t.lastErr), iv(t.fetchStatus)]
    s.sendRel(r)
    let p = mkRel("Niveau i;Module x;Ligne i;Texte x")
    let v = mkRel("Niveau i;Nom;Type;Valeur x?")
    let tt = mkRel("Niveau i;Nom;Lignes B;Colonnes x")
    if d.paused:
      for i, g in t.dbgFrames:
        p.rows.add @[iv(i), sv(g.dbgModule), iv(if g.st != nil: g.st.line else: 0), sv(if g.st != nil: short(dbgText(g.st), 120) else: "")]
        var ks: seq[string]
        for k, b in g.vars: ks.add k
        ks.sort
        for k in ks: (let b = g.vars[k]; v.rows.add @[iv(i), sv(k), sv(if b.tbl != nil: "table" elif b.cur != nil: "cursor" else: b.t.typeName), dbgVal(b)])
        proc tab(n: string, x: Tbl) =
          var cs: seq[string]
          for c in x.cols: cs.add c.name & " " & c.typ.typeName
          tt.rows.add @[iv(i), sv(n), iv(x.live), sv(cs.join(", "))]
        for k, x in g.temps: tab(x.name, x)
        if g.trig and g.ins != nil: (tab("inserted", g.ins); tab("deleted", g.del))
        for k, c in g.cursors: v.rows.add @[iv(i), sv(k), sv("cursor"), dbgVal(VarBox(cur: c))]
    s.sendRel(p); s.sendRel(v)
    let x = mkRel("Numero B;Niveau i;Module x;Ligne i;Texte x;LignesLues B;LignesTouchees B?;Erreur i")
    x.cols.add RCol(name: "DureeMs", typ: ty(tDec, 0, 18, 3))
    for l in d.trace: (if l.no > max(since, d.seqNo - 400): x.rows.add @[iv(l.no), iv(l.depth), sv(l.module), iv(l.line), sv(l.text), iv(l.read), (if l.rows >= 0: iv(l.rows) else: Null), iv(l.err), dv(decOf(l.ns div 1000, 3))])
    s.sendRel(x); s.sendRel(tt)
    let b = mkRel("Module x;Ligne i;Condition x;Passages B")
    for q in d.bps: b.rows.add @[sv(q.module), iv(q.line), sv(q.cond), iv(q.hits)]
    s.sendRel(b)
  else: return low(int)
  0
