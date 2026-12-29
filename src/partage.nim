# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- quelles instructions peuvent s'exécuter en même temps que celles des autres sessions ? ----
# Une instruction est « partageable » si l'on sait d'avance quelles tables elle lit et laquelle elle modifie : elle les tient alors,
# et seules les instructions qui touchent aux mêmes attendent. Ce qui n'est qu'à la session (variables, tables #temporaires et
# @variables, curseurs, messages) ne demande rien. Les cascades et les déclencheurs sont suivis jusqu'au bout. Changement de
# structure, SQL dynamique dans un déclencheur : au moindre doute, elle prend le moteur pour elle seule.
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
      if x.s.ciEq("NEXT_VALUE"):
        let o = s.findObj(x.parts)
        if o != nil and o.k == oSeq: s.aTenir.demander(o.acces, true)
      elif x.parts.len > 1 and x.parts[0].toUpperAscii != "$PARTITION" and not s.partOk(s.findObj(x.parts), p + 1): ok = false
    if ok and x.sel != nil and not s.partOk(x.sel, p + 1): ok = false
    ok)
  ok
proc partOk(s: Sess, t: Src, p: int): bool =
  if t == nil: return true
  let verrou = t.hints.anyIt(it in IndicExclusifs)
  if verrou and t.k != tsName: return false
  case t.k
  of tsName:
    let o = (if t.parts.len == 4 and s.distant(t.parts).len > 0: nil else: s.findObj(t.parts))
    if o != nil and o.k == oView and (verrou or not s.partOk(o.st.sel, p + 1)): return false
    if o != nil and o.tbl != nil and not o.tbl.prive:
      s.aTenir.demander(o.tbl.acces, verrou or s.toutX)
      if (t.asOf != nil or t.asOfAll) and o.tbl.hist.len > 0:
        let h = s.findObj(o.tbl.hist)
        if h == nil or h.tbl == nil: return false
        s.aTenir.demander(h.tbl.acces, s.toutX)
  of tsFunc:
    if t.parts.len > 1 and lc(t.parts[0]) != "sys" and not s.partOk(s.findObj(t.parts), p + 1): return false
    if t.parts.len == 1 and lc(t.parts[0]) notin ["openjson", "string_split", "generate_series", "regexp_split_to_table", "regexp_matches"] and s.findObj(t.parts) == nil: s.aTenir.toutes = true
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
type Ecrit = enum eIns, eMaj, eSup
proc demander(s: Sess, t: Tbl, x = false) =
  ## en REPEATABLE READ et SERIALIZABLE, lire pose des verrous : il faut alors la table à soi, le temps de l'instruction
  if t != nil and not t.prive: s.aTenir.demander(t.acces, x or s.toutX)
proc modifOk(s: Sess, t: Tbl, ev: set[Ecrit], p: int): bool =
  ## tout ce que touche une modification de t : clés étrangères, cascades, historique, déclencheurs et ce qu'ils font à leur tour
  if p > ProfMax or t.isTemp or t.isView or t.schemaOnly: return false
  let cle = $t.id & $ev
  if s.analyses.containsOrIncl(cle): return true          # déjà vu : ses tables sont notées
  let d = t.dbOf
  if d == nil or d != s.db: return false
  s.demander(t, true)
  if t.hist.len > 0:
    let h = s.findTbl(t.hist)
    if h == nil: return false
    s.demander(h, true)
  let k = okey(t.schema, t.name)
  for o in d.objs.values:
    case o.k
    of oTrig:
      if o.parent != k or o.disabled: continue
      if not (eIns in ev and "INSERT" in o.st.cols or eMaj in ev and "UPDATE" in o.st.cols or eSup in ev and "DELETE" in o.st.cols): continue
      if s.analyses.containsOrIncl("trig" & $o.id): continue
      let m = s.enModule
      s.enModule = true
      let ok = s.partOk(o.st.body, p + 1)
      s.enModule = m
      if not ok: return false
    of oTable:
      for f in o.tbl.fks:
        if f.disabled or s.findTbl(f.refT) != t: continue
        for (e, action) in [(eSup, f.onDel), (eMaj, f.onUpd)]:
          if e notin ev: continue
          case action
          of "", "NO ACTION": s.demander(o.tbl)
          of "CASCADE": (if not s.modifOk(o.tbl, {e}, p + 1): return false)
          else: (if not s.modifOk(o.tbl, {eMaj}, p + 1): return false)
    else: discard
  for f in t.fks:
    if f.disabled: continue
    let q = s.findTbl(f.refT)
    if q == nil: return false
    s.demander(q)
  let m = s.enModule
  s.enModule = false
  defer: s.enModule = m
  for c in t.checks: (if not s.partOk(c.e, p + 1): return false)
  for c in t.cols: (if c.def != nil and not s.partOk(c.def, p + 1): return false)
  for x in t.ixs: (if x.filter != nil and not s.partOk(x.filter, p + 1): return false)
  true
proc ecritureOk(s: Sess, st: Stmt, t: Tbl, p: int): bool =
  if s.implicit or s.repartie or s.engages.len > 0 or s.frame.trig or st.s != "": return false
  s.modifOk(t, (case st.k
    of sInsert: {eIns}
    of sUpdate: {eMaj}
    of sDelete: {eSup}
    else: {eIns, eMaj, eSup}), p)
proc partOk(s: Sess, st: Stmt, p: int): bool =
  if st == nil: return true
  if p > ProfMax: return false
  proc cible(): bool =
    let interdit = p > 0 and not s.enModule          # une fonction ne modifie rien ; un déclencheur, si
    # INSERT, UPDATE, DELETE, MERGE : la cible est une table privée, éventuellement nommée par son alias dans FROM
    if st.tgt == nil or st.exec != nil and s.enModule: return false
    if st.outInto != nil and not st.outInto.parts.priveNom: return false
    if not st.tgt.parts.priveNom:
      var ok = false
      proc voir(t: Src) =
        if t == nil: return
        voir(t.l); voir(t.r)
        if t.k in {tsName, tsVar} and st.tgt.parts.len == 1 and ciEq(t.alias, st.tgt.parts[0]) and t.parts.priveNom: ok = true
      for t in st.frm: voir(t)
      let o = s.findObj(st.tgt.parts)
      if o != nil:
        # une table permanente, nommée directement
        if interdit or o.k != oTable or ok or s.distant(st.tgt.parts).len > 0 or st.ctes.anyIt(ciEq(it.name, st.tgt.parts[^1])) or not s.ecritureOk(st, o.tbl, p): return false
      elif not ok:
        # son alias dans FROM ?
        var hit: Src
        proc chercher(x: Src) =
          if x == nil: return
          if x.k == tsName and st.tgt.parts.len == 1 and ciEq(x.alias, st.tgt.parts[0]) and hit == nil: hit = x
          chercher(x.l); chercher(x.r)
        for x in st.frm: chercher(x)
        if interdit or hit == nil or hit.parts.len == 4: return false
        let u = s.findObj(hit.parts)
        if u == nil or u.k != oTable or st.ctes.anyIt(ciEq(it.name, hit.parts[^1])) or not s.ecritureOk(st, u.tbl, p): return false
    for t in st.frm: (if not s.partOk(t, p): return false)
    for x in st.sets & st.output: (if not s.partOk(x.e, p): return false)
    for c in st.ctes: (if not s.partOk(c.sel, p + 1): return false)
    for a in st.acts:
      if not s.partOk(a.cond, p): return false
      for x in a.sets: (if not s.partOk(x.e, p): return false)
      for x in a.vals: (if not s.partOk(x, p): return false)
    s.partOk(st.tgt, p) and s.partOk(st.where, p) and s.partOk(st.top, p) and s.partOk(st.sel, p + 1) and s.partOk(st.e, p)
  if s.enModule:
    # corps d'un déclencheur : on ne change pas de mode en route, tout doit être connu d'avance
    case st.k
    of sCommit, sBegin, sSave, sUse, sExecStr: return false
    of sRollback: return st.s == ""
    of sSetOpt: return st.names.allIt(it[0] in ["NOCOUNT", "XACT_ABORT", "ROWCOUNT", "CONCAT_NULL_YIELDS_NULL", "ANSI_NULLS", "QUOTED_IDENTIFIER", "ANSI_WARNINGS", "ANSI_PADDING", "ARITHABORT", "DATEFIRST", "DATEFORMAT", "LANGUAGE"])
    of sDeclCursor, sSetCursorVar: return s.partOk(st.sel, p + 1)
    of sOpen: return true
    of sFetch:
      for x in st.es: (if not s.partOk(x, p): return false)
      return s.partOk(st.e, p) and s.partOk(st.e2, p)
    of sExec:
      for a in st.args: (if not s.partOk(a.e, p): return false)
      if st.e != nil or st.name.len == 0: return false
      let o = s.findObj(st.name)
      if o == nil or o.k != oProc: return false
      return s.analyses.containsOrIncl("proc" & $o.id) or s.partOk(o.st.body, p + 1)
    else: discard
  case st.k
  of sSelect: s.partOk(st.sel, p)
  of sInsert, sUpdate, sDelete, sMerge: cible()
  of sDeclare:
    for x in st.params: (if not s.partOk(x.def, p): return false)
    true
  of sCommit: s.engages.len == 0 and s.inStmt == 0 and s.inExpr == 0
  of sBreak, sContinue, sGoto, sLabel, sBlock, sTry, sSetOpt, sUse, sBegin, sWait, sDeclCursor, sSetCursorVar, sClose, sDealloc: true
  of sFetch:
    var c: Cursor
    try: c = s.cursorOf(st.s) except SqlErr: return true
    for x in st.es: (if not s.partOk(x, p): return false)
    s.partOk(c.sel, p) and s.partOk(st.e, p) and s.partOk(st.e2, p)
  of sSetVar, sPrint, sReturn, sIf, sWhile, sThrow, sRaise, sExecStr:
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
    if lc(st.name[^1]) in ["sp_executesql", "sp_who", "sp_who2"]: return true
    if lc(st.name[^1]) in Constats: (s.aTenir.toutes = true; return true)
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
  ## et les tables à tenir, dans s.aTenir
  s.aTenir = default(Besoins)
  s.analyses.clear; s.enModule = false
  if s.dbg != nil and s.dbg.on: return false
  s.toutX = s.isolation in ["REPEATABLE READ", "SERIALIZABLE"] and (s.tran > 0 or s.inStmt > 0 or st.k in {sInsert, sUpdate, sDelete, sMerge})
  if s.implicit and st.k in {sSelect, sInsert, sUpdate, sDelete, sMerge, sOpen}: return false
  if st.k == sInsert and st.exec != nil:
    # la procédure d'abord, dont chaque instruction décide pour elle ; la table ne sera prise que pour recevoir les lignes
    if not s.partOk(st, 0): return false
    s.aTenir = default(Besoins)
    return s.partOk(st.exec, 0)
  s.partOk(st, 0) and not (s.toutX and s.aTenir.toutes)
