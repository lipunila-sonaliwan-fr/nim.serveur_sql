# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- quelles instructions peuvent s'exécuter en même temps que celles des autres sessions ? ----
# Une instruction est « partageable » si elle ne modifie que la session elle-même : variables, tables #temporaires et
# @variables, curseurs, messages. Au moindre doute, elle prend le moteur pour elle seule, comme avant.
const
  IndicExclusifs = ["UPDLOCK", "XLOCK", "TABLOCK", "TABLOCKX", "REPEATABLEREAD", "SERIALIZABLE", "HOLDLOCK"]
  ProfMax = 12
proc priveNom(n: seq[string]): bool = n.len > 0 and (n[^1].startsWith("@") or n[^1].startsWith("#") and not n[^1].startsWith("##"))
proc partOk(s: Sess, q: Select, p: int): bool
proc partOk(s: Sess, l: seq[Stmt], p: int): bool
proc partOk(s: Sess, o: Obj, p: int): bool =
  ## fonction appelée depuis une requête
  if o == nil: return true            # l'erreur viendra de la compilation
  if o.k != oFunc or p > ProfMax: return false
  if o.st.sel != nil and not s.partOk(o.st.sel, p + 1): return false
  s.partOk(o.st.body, p + 1)
proc partOk(s: Sess, e: Expr, p: int): bool =
  var ok = true
  walk(e, proc(x: Expr): bool =
    if not ok: return false
    if x.k == ekFunc:
      if x.s.ciEq("NEXT_VALUE"): ok = false
      elif x.parts.len > 1 and x.parts[0].toUpperAscii != "$PARTITION" and not s.partOk(s.findObj(x.parts), p + 1): ok = false
    if ok and x.sel != nil and not s.partOk(x.sel, p + 1): ok = false
    ok)
  ok
proc partOk(s: Sess, t: Src, p: int): bool =
  if t == nil: return true
  for h in t.hints: (if h in IndicExclusifs: return false)
  case t.k
  of tsName:
    let o = s.findObj(t.parts)
    if o != nil and o.k == oView and not s.partOk(o.st.sel, p + 1): return false
  of tsFunc:
    if t.parts.len > 1 and lc(t.parts[0]) != "sys" and not s.partOk(s.findObj(t.parts), p + 1): return false
  else: discard
  for a in t.args: (if not s.partOk(a, p): return false)
  for r in t.rows: (for x in r: (if not s.partOk(x, p): return false))
  s.partOk(t.l, p) and s.partOk(t.r, p) and s.partOk(t.on, p) and s.partOk(t.meth, p) and s.partOk(t.agg, p) and s.partOk(t.asOf, p) and s.partOk(t.sel, p + 1)
proc partOk(s: Sess, q: Select, p: int): bool =
  if q == nil: return true
  if p > ProfMax: return false
  if q.into.len > 0 and not q.into.priveNom: return false
  if not (s.partOk(q.l, p) and s.partOk(q.r, p)): return false
  for c in q.ctes: (if not s.partOk(c.sel, p + 1): return false)
  for i in q.items: (if not s.partOk(i.e, p): return false)
  for t in q.frm: (if not s.partOk(t, p): return false)
  for e in [q.where, q.having, q.top, q.offset, q.fetch]: (if not s.partOk(e, p): return false)
  for e in q.group: (if not s.partOk(e, p): return false)
  for o in q.ord: (if not s.partOk(o.e, p): return false)
  true
proc partOk(s: Sess, st: Stmt, p: int): bool =
  if st == nil: return true
  if p > ProfMax: return false
  proc cible(): bool =
    # INSERT, UPDATE, DELETE, MERGE : la cible est une table privée, éventuellement nommée par son alias dans FROM
    if st.tgt == nil or st.exec != nil: return false
    if st.outInto != nil and not st.outInto.parts.priveNom: return false
    if not st.tgt.parts.priveNom:
      var ok = false
      proc voir(t: Src) =
        if t == nil: return
        voir(t.l); voir(t.r)
        if t.k in {tsName, tsVar} and st.tgt.parts.len == 1 and ciEq(t.alias, st.tgt.parts[0]) and t.parts.priveNom: ok = true
      for t in st.frm: voir(t)
      if not ok or s.findObj(st.tgt.parts) != nil: return false
    for t in st.frm: (if not s.partOk(t, p): return false)
    for x in st.sets & st.output: (if not s.partOk(x.e, p): return false)
    for c in st.ctes: (if not s.partOk(c.sel, p + 1): return false)
    for a in st.acts:
      if not s.partOk(a.cond, p): return false
      for x in a.sets: (if not s.partOk(x.e, p): return false)
      for x in a.vals: (if not s.partOk(x, p): return false)
    s.partOk(st.tgt, p) and s.partOk(st.where, p) and s.partOk(st.top, p) and s.partOk(st.sel, p + 1) and s.partOk(st.e, p)
  case st.k
  of sSelect: s.partOk(st.sel, p)
  of sInsert, sUpdate, sDelete, sMerge: cible()
  of sDeclare:
    for x in st.params: (if not s.partOk(x.def, p): return false)
    true
  of sBreak, sContinue, sGoto, sLabel, sBlock, sTry, sSetOpt, sUse, sBegin, sWait, sDeclCursor, sSetCursorVar, sClose, sDealloc: true
  of sSetVar, sPrint, sReturn, sIf, sWhile, sThrow, sRaise, sExecStr, sFetch:
    for x in st.es: (if not s.partOk(x, p): return false)
    s.partOk(st.e, p) and s.partOk(st.e2, p)
  of sOpen:
    var c: Cursor
    try: c = s.cursorOf(st.s) except SqlErr: return true
    s.partOk(c.sel, p)
  of sExec:
    # les instructions de la procédure décideront chacune pour elle
    for a in st.args: (if not s.partOk(a.e, p): return false)
    if st.e != nil: return true
    if lc(st.name[^1]) in ["sp_executesql", "sp_who", "sp_who2"] or lc(st.name[^1]) in Constats: return true
    let o = s.findObj(st.name)
    o != nil and o.k == oProc
  of sCreateTable, sTruncate, sCreateIndex: st.name.priveNom
  of sDrop:
    if st.s != "TABLE": return false
    for n in st.names: (if not n.priveNom: return false)
    true
  of sIgnore: st.s2 == "KILL"
  else: false
proc partOk(s: Sess, l: seq[Stmt], p: int): bool =
  ## corps de fonction : tout doit convenir, car on ne change pas de mode au milieu d'une requête
  for x in l: (if not s.partOk(x, p) or not s.partOk(x.body, p + 1) or not s.partOk(x.els, p + 1): return false)
  true
proc partageable(s: Sess, st: Stmt): bool =
  if s.dbg != nil and s.dbg.on: return false
  if (s.tran > 0 or s.inStmt > 0) and s.isolation in ["REPEATABLE READ", "SERIALIZABLE"]: return false     # pose des verrous
  if s.implicit and st.k in {sSelect, sInsert, sUpdate, sDelete, sMerge, sOpen}: return false
  s.partOk(st, 0)
