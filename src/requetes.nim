# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- requêtes : FROM, jointures, filtres, agrégats, fenêtres, tri ----
type
  Unit = ref object
    rel: Rel
    tbl: Tbl
    cols: seq[RCol]
    map: seq[int]
    rid: bool
    hints: seq[string]
    src: Src
    done: bool
    asOf: int64
    est: float
    lim: int                  ## arrêt du parcours après ce nombre de lignes retenues
    ordre: seq[OrdItem]       ## ... si un index les rend dans cet ordre
    sansNul: bool
  Pred = ref object
    e: Expr
    us: set[uint8]
    outer, used, optional: bool

proc lvl(p: Scope): int = (if p == nil: -1 else: p.level)
proc conj*(e: Expr, acc: var seq[Expr]) =
  if e == nil: return
  if e.k == ekAnd: conj(e.a[0], acc); conj(e.a[1], acc) else: acc.add e
proc short(x: string, n = 160): string =
  result = strutils.splitWhitespace(x).join(" ")
  if result.len > n: (var k = n; (while k > 0 and (result[k].ord and 0xC0) == 0x80: dec k); result = result[0 ..< k] & "…")

proc names(q: Select, st: var HashSet[string]) =
  var acc: seq[string]
  deepCols(q, proc(e: Expr) = (if e.k == ekStar: acc.add "*" else: acc.add lc(e.parts[^1])))
  for a in acc: st.incl a
proc namesE(e: Expr, st: var HashSet[string]) =
  var acc: seq[string]
  deepExpr(e, proc(e: Expr) = (if e.k == ekStar: acc.add "*" else: acc.add lc(e.parts[^1])))
  for a in acc: st.incl a

proc relOf(cols: seq[RCol]): Rel = Rel(cols: cols)
proc findCte(sc: Scope, n: string): CteDef =
  var x = sc
  while x != nil:
    if n in x.ctes: return x.ctes[n]
    x = x.parent

proc userType(s: Sess, p: seq[string]): SqlType =
  let o = s.db.objs.getOrDefault("$type." & lc(p[^1]))
  if o == nil: raise err(243, "Type " & p.join(".") & " is not a defined system type.")
  if o.tbl != nil: ty(tTable) else: o.typ
proc partNo*(o: Obj, v: Value): int =
  result = 1
  for b in o.bounds:
    if v.isNull: return 1
    let c = compare(v, b)
    if (o.right and c >= 0) or (not o.right and c > 0): inc result

proc rename(r: Rel, alias: string, cols: seq[string], u: int, shared = false): Rel =
  ## shared : r reste utilisé ailleurs (mémorisé)
  result = Rel(cols: r.cols)
  if shared: result.rows = r.rows.share else: result.rows = move r.rows
  if cols.len > 0 and cols.len != r.cols.len: raise err(8158, "'" & alias & "' has " & (if cols.len < r.cols.len: "more" else: "fewer") & " columns than were specified in the column list.")
  for i in 0 ..< result.cols.len:
    result.cols[i].alias = alias; result.cols[i].u = u; result.cols[i].o = i; result.cols[i].tbl = nil; result.cols[i].hidden = false
    if cols.len > 0: result.cols[i].name = cols[i]
    if result.cols[i].name == "" and alias != "" and s_checkNames: raise err(8155, "No column name was specified for column " & $(i + 1) & " of '" & alias & "'.")

proc openJson(s: Sess, src: Src, a: seq[Value]): Rel =
  let nv = ty(tNVarchar, -1)
  if src.jcols.len == 0:
    result = relOf(@[RCol(name: "key", typ: ty(tNVarchar, 4000)), RCol(name: "value", typ: nv, nullable: true), RCol(name: "type", typ: ty(tTiny))])
  else:
    result = relOf(@[])
    for c in src.jcols: result.cols.add RCol(name: c.name, typ: c.typ, nullable: true)
  if a.len == 0 or a[0].isNull or s.dry > 0: return
  var j = jparse(a[0].s[])
  if a.len > 1: j = jget(j, a[1].s[])
  if j == nil: return
  proc tcode(j: JsonNode): int = (case j.kind
    of JNull: 0
    of JString: 1
    of JInt, JFloat: 2
    of JBool: 3
    of JArray: 4
    of JObject: 5)
  if src.jcols.len == 0:
    if j.kind == JObject: (for k, v in j: result.rows.add @[sv(k), (if v.kind == JNull: Null else: sv(jscalar(v))), iv(v.tcode)])
    elif j.kind == JArray: (for k, v in j.elems: result.rows.add @[sv($k), (if v.kind == JNull: Null else: sv(jscalar(v))), iv(v.tcode)])
    return
  for it in (if j.kind == JArray: j.elems else: @[j]):
    var r: Row
    for c in src.jcols:
      let v = jget(it, (if c.path == "": "$.\"" & c.name & "\"" else: c.path))
      if v == nil or v.kind == JNull: r.add Null
      elif c.asJson: r.add (if v.kind in {JObject, JArray}: sv(jraw(v)) else: Null)
      elif v.kind in {JObject, JArray}: r.add Null
      elif v.kind == JBool: r.add convertTo((if c.typ.id in Strs: sv($v) else: bv(v.getBool)), (if c.typ.id in Strs: nv else: ty(tBit)), c.typ)
      elif v.kind == JFloat and c.typ.id in Decs: r.add convertTo(sv($v), nv, c.typ)
      else: r.add convertTo(sv(jscalar(v)), nv, c.typ)
    result.rows.add r

proc evalArgs(s: Sess, src: Src, sc: Scope, c: Ctx): seq[Value] =
  for i, a in src.args: result.add (if a.k == ekSlot: Null else: s.compile(a, sc).f(c))

proc sourceFunc(s: Sess, src: Src, sc: Scope): proc(c: Ctx): Rel =
  ## source dépendant de la ligne de gauche (APPLY), ou autonome
  let ses = s
  case src.k
  of tsMethod:
    let e = src.meth
    let f = s.compile(e.a[0], sc).f
    let path = s.compile(e.a[1], sc).f(newCtx(s)).s[]
    let col = if src.cols.len > 0: src.cols[0] else: "c"
    let al = if src.cols.len > 0: src.alias else: src.alias
    return proc(c: Ctx): Rel =
      result = relOf(@[RCol(name: col, alias: al, typ: ty(tXml), nullable: true)])
      if ses.dry > 0: return
      let x = f(c)
      if x.isNull: return
      for r in xsel(@[xparse(x.s[])], path): result.rows.add @[sv(if r.attr: xesc(r.s) else: "\x02" & xmlOut(r.n))]
  of tsFunc:
    let nm = lc(src.parts[^1])
    var fs: seq[CE]
    for a in src.args: fs.add (if a.k == ekSlot: konstCE(Null, ty(tNull)) else: s.compile(a, sc))
    if src.parts.len == 1 and nm in ["openjson", "string_split", "generate_series"]:
      if nm == "openjson":
        for k in 0 ..< fs.len: fs[k] = s.toT(fs[k], ty(tNVarchar, -1))
        return proc(c: Ctx): Rel =
          var v: seq[Value]
          if ses.dry == 0: (for f in fs: v.add f.f(c))
          rename(ses.openJson(src, v), src.alias, src.cols, 0)
      if nm == "string_split":
        for k in 0 ..< 2: fs[k] = s.toT(fs[k], ty(tNVarchar, -1))
        return proc(c: Ctx): Rel =
          result = relOf(@[RCol(name: "value", alias: src.alias, typ: ty(tNVarchar, 4000), nullable: true)])
          if ses.dry > 0: return
          let x = fs[0].f(c)
          if x.isNull: return
          for p in x.s[].split(fs[1].f(c).s[]): result.rows.add @[sv(p)]
    let isFt = nm in ["containstable", "freetexttable"]
    if isFt: raise err(50000, nm & " n'est pas pris en charge ; utilisez CONTAINS ou FREETEXT.")
    if lc(src.parts[0]) == "sys" or nm.startsWith("fn_") and s.findObj(src.parts) == nil:
      return proc(c: Ctx): Rel =
        let r = ses.catalogView("sys", nm)
        if r == nil: raise err(208, "Invalid object name '" & src.parts.join(".") & "'.")
        rename(r, src.alias, src.cols, 0)
    let o = s.findObj(src.parts)
    if o == nil or o.k != oFunc or o.st.s == "FN": raise err(208, "Invalid object name '" & src.parts.join(".") & "'.")
    let ps = o.st.params
    if fs.len != ps.len: raise err(313, "An insufficient number of arguments were supplied for the procedure or function " & src.parts.join(".") & ".")
    var cv: seq[Fn]
    for k in 0 ..< fs.len:
      cv.add (if src.args[k].k == ekSlot: konstCE((if ps[k].def == nil: Null else: s.evalK(ps[k].def)), ps[k].typ).f else: s.toT(fs[k], ps[k].typ).f)
    return proc(c: Ctx): Rel =
      var v: seq[Value]
      for f in cv: v.add (if ses.dry > 0: Null else: f(c))
      rename(ses.tableFunc(o, v, src.alias), src.alias, src.cols, 0)
  of tsSub:
    let p = s.subPlan(src.sel, sc, false)
    return proc(c: Ctx): Rel =
      if ses.dry > 0: return rename(ses.execSelect(src.sel, sc, c), src.alias, src.cols, 0)
      rename(p(c).rel, src.alias, src.cols, 0, true)
  of tsValues:
    var fs: seq[seq[CE]]
    for r in src.rows:
      var x: seq[CE]
      for e in r: x.add s.compile(e, sc)
      if fs.len > 0 and x.len != fs[0].len: raise err(10709, "The number of columns for each row in a table value constructor must be the same.")
      fs.add x
    var ts: seq[SqlType]
    for k in 0 ..< fs[0].len:
      var t = ty(tNull)
      for r in fs: t = common(t, r[k].t)
      ts.add t
    var g: seq[seq[Fn]]
    for r in fs: (var x: seq[Fn]; (for k, y in r: x.add s.toT(y, ts[k]).f); g.add x)
    return proc(c: Ctx): Rel =
      result = relOf(@[])
      for k, t in ts: result.cols.add RCol(name: "c" & $k, typ: t, nullable: true)
      if ses.dry == 0:
        for r in g: (var x = newSeqOfCap[Value](r.len); (for f in r: x.add f(c)); result.rows.add x)
      if src.cols.len > 0 or src.alias != "": result = rename(result, src.alias, src.cols, 0)
  else: raise err(50000, "Source non prise en charge dans APPLY.")

proc constante(e: Expr): bool =
  ## expression sans colonne, sans sous-requête et sans effet : évaluable une fois, avant la requête
  const sures = ["dateadd", "getdate", "sysdatetime", "getutcdate", "sysutcdatetime", "reverse", "concat", "left", "right", "isnull", "coalesce",
    "eomonth", "datefromparts", "upper", "lower", "ltrim", "rtrim", "trim", "substring", "replace", "abs", "convert", "year", "month", "day"]
  case e.k
  of ekLit: not e.val.isNull
  of ekVar: not e.s.startsWith("@@")
  of ekUn, ekBin, ekCast: e.a.allIt(it.constante)
  of ekFunc: e.over == nil and e.parts.len == 1 and lc(e.parts[0]) in sures and e.a.allIt(it.k == ekSlot or it.constante)
  else: false
type Filtre = tuple[e: Expr, col, pos: int]       ## condition e dont l'argument pos est la colonne de sortie col
proc cherchables(s: Sess, preds: seq[Pred], alias: string): seq[tuple[e: Expr, nom: string, pos: int]] =
  ## conditions « colonne op constante » qui visent la source alias ; la constante est calculée ici
  if s.dry > 0: return
  for p in preds:
    let e = p.e
    if e == nil or p.outer: continue
    var pos = -1
    if e.k == ekBin and e.op in ["=", "<", ">", "<=", ">="]:
      for i in 0 .. 1: (if pos < 0 and e.a[i].k == ekCol and e.a[1-i].constante: pos = i)
    elif e.k in {ekBetween, ekLike} and not e.neg and e.a[0].k == ekCol:
      pos = 0
      for i in 1 ..< e.a.len: (if not e.a[i].constante: pos = -1)
    if pos < 0: continue
    let c = e.a[pos]
    if c.parts.len > 2 or c.parts.len == 2 and not ciEq(c.parts[0], alias): continue
    let n = Expr()
    n[] = e[]
    n.a = e.a
    var bon = true
    try:
      for i in 0 ..< n.a.len:
        if i != pos and n.a[i].k != ekLit:
          let ce = s.compile(n.a[i], nil)
          let v = ce.f(newCtx(s))
          if v.isNull: bon = false
          n.a[i] = Expr(k: ekLit, val: v, typ: ce.t, src: e.src, pos: e.a[i].pos, fin: e.a[i].fin)
    except SqlErr: bon = false        # l'erreur éventuelle sera produite par le filtre lui-même
    if bon: result.add (n, c.parts[^1], pos)
proc avecFiltres(q: Select, fs: seq[Filtre], noms: seq[string]): Select =
  ## la même requête, filtrée plus tôt ; nil si aucun filtre ne peut y entrer sans changer le résultat
  if q.top != nil or q.offset != nil or q.into.len > 0 or q.forKind != "" or q.groupSets.len > 0 or q.ctes.len > 0: return nil
  if q.setop != "":
    if q.setop != "UNION ALL" or q.ord.len > 0: return nil
    let (l, r) = (avecFiltres(q.l, fs, noms), avecFiltres(q.r, fs, noms))
    if l == nil and r == nil: return nil
    result = Select(); result[] = q[]
    if l != nil: result.l = l
    if r != nil: result.r = r
    return
  if q.frm.len == 0: return nil
  var ags: seq[Expr]
  var fen, etoile = false
  for it in q.items:
    if it.e.k == ekStar: etoile = true
    walk(it.e, proc(x: Expr): bool = (if x.isAgg: ags.add x; if x.over != nil: fen = true); true)
  if fen: return nil
  let agrege = ags.len > 0 or q.group.len > 0 or q.having != nil
  if agrege and q.group.len == 0: return nil
  var w = q.where
  for f in fs:
    var c: Expr
    if etoile:
      for it in q.items: (if it.e.k == ekCol and ciEq((if it.alias != "": it.alias else: it.e.parts[^1]), noms[f.col]): c = it.e)
      if c == nil and q.items.allIt(it.e.k == ekStar or not ciEq(it.alias, noms[f.col])) and q.frm.len == 1 and q.frm[0].k in {tsName, tsSub}: c = Expr(k: ekCol, parts: @[noms[f.col]], src: q.src, pos: f.e.a[f.pos].pos, fin: f.e.a[f.pos].fin)
    elif f.col < q.items.len: c = q.items[f.col].e
    if c == nil or c.k != ekCol: continue
    if agrege and not q.group.anyIt(it.k == ekCol and ciEq(it.parts[^1], c.parts[^1]) and (it.parts.len == 1 or c.parts.len == 1 or ciEq(it.parts[^2], c.parts[^2]))): continue
    let n = Expr()
    n[] = f.e[]
    n.a = f.e.a
    n.a[f.pos] = c
    w = if w == nil: n else: Expr(k: ekAnd, a: @[w, n], src: n.src, pos: n.pos, fin: n.fin)
  if w == q.where: return nil
  result = Select(); result[] = q[]
  result.where = w
proc plusTot(s: Sess, q: Select, preds: seq[Pred], alias: string, noms: seq[string], sc: Scope): Select =
  ## fait entrer dans une vue, une sous-requête ou une CTE les conditions posées sur ses colonnes
  result = q
  let ch = s.cherchables(preds, alias)
  if ch.len == 0: return
  var ns = noms
  if ns.len == 0:
    if q.setop == "" and q.items.allIt(it.e.k != ekStar): (for it in q.items: ns.add (if it.alias != "": it.alias elif it.e.k == ekCol: it.e.parts[^1] else: ""))
    else:
      let (rt, ra) = (s.ridTbl, s.ridAlias)
      try: (for x in s.describe(q, sc): ns.add x.name)
      except SqlErr: return
      finally: s.ridTbl = rt; s.ridAlias = ra
  var fs: seq[Filtre]
  for x in ch:
    var k = -1
    for i, n in ns: (if ciEq(n, x.nom): k = (if k == -1: i else: -2))
    if k >= 0: fs.add (x.e, k, x.pos)
  if fs.len == 0: return
  let r = avecFiltres(q, fs, ns)
  if r != nil: result = r
proc viewRel(s: Sess, o: Obj, need: HashSet[string], preds: seq[Pred] = @[], alias = ""): Rel =
  if s.viewDepth > 32: raise err(217, "Maximum stored procedure, function, trigger, or view nesting level exceeded (limit 32).")
  inc s.viewDepth
  let q = (if preds.len == 0: o.st.sel else: s.plusTot(o.st.sel, preds, alias, o.st.cols, nil))
  let fr = s.frame
  s.frame = Frame(vars: initTable[string, VarBox](), obj: o, parent: nil, identity: Null, ret: Null)
  try:
    result = s.execSelect(q, nil, newCtx(s))
  finally: dec s.viewDepth; s.frame = fr
proc stampOf(s: Sess, q: Select): string =
  proc go(s: Sess, t: Src): string =
    if t == nil: return
    if t.k == tsName:
      let o = s.findObj(t.parts)
      if o != nil and o.tbl != nil and o.k == oTable: result.add $o.tbl.id & ":" & $o.tbl.ver & ";"
      elif o != nil and o.k == oView: result.add s.stampOf(o.st.sel)
    result.add s.go(t.l) & s.go(t.r)
    if t.sel != nil: result.add s.stampOf(t.sel)
  if q == nil: return
  for t in q.frm: result.add s.go(t)
  result.add s.stampOf(q.l) & s.stampOf(q.r)
proc enCours(s: Sess, q: Select): bool =
  ## une table de base est en cours de modification : la vue indexée est alors calculée, pas relue
  proc go(s: Sess, t: Src): bool =
    if t == nil: return
    if t.k == tsName:
      let o = s.findObj(t.parts)
      if o != nil and o.tbl != nil and o.k == oTable: return o.tbl.enMouvement
      if o != nil and o.k == oView: return s.enCours(o.st.sel)
    s.go(t.l) or s.go(t.r) or (t.sel != nil and s.enCours(t.sel))
  if q == nil: return
  for t in q.frm: (if s.go(t): return true)
  s.enCours(q.l) or s.enCours(q.r)
proc refreshView*(s: Sess, o: Obj) =
  if s.stampOf(o.st.sel) == o.stamp: return
  if mode == mPartage:
    exclusif: s.refreshView(o)
    return
  let st = s.stampOf(o.st.sel)
  let r = s.viewRel(o, initHashSet[string]())
  o.tbl.initData
  for x in r.rows: discard o.tbl.rawAdd(x)
  for x in o.tbl.ixs:
    if x.unique:
      var seen: HashSet[Key]
      for i in 0 ..< o.tbl.alive.len:
        var k: Row
        for kk in x.keys: k.add o.tbl.data[kk.c].get(i)
        if seen.containsOrIncl(key(k)): o.stamp = ""; raise err(2601, "Cannot insert duplicate key row in object '" & o.schema & "." & o.name & "' with unique index '" & x.name & "'.")
  o.stamp = st

proc baseUnit(s: Sess, t: Tbl, src: Src, u: int, need: HashSet[string]): Unit =
  result = Unit(tbl: t, src: src, hints: src.hints, asOf: -1)
  let all = "*" in need
  for i, c in t.cols:
    if all or lc(c.name) in need or i == 0 and t.cols.len == 1:
      result.cols.add RCol(name: c.name, alias: src.alias, typ: c.typ, nullable: c.nullable, u: u, o: i, tbl: t, ident: c.identity)
      result.map.add i
  if s.ridTbl == t and (s.ridAlias == "" or ciEq(s.ridAlias, src.alias)):
    result.rid = true; s.ridTbl = nil
    result.cols.add RCol(name: "$rid", alias: src.alias, typ: ty(tInt), u: u, o: 9999, hidden: true)

proc attendreTout(s: Sess, t: Tbl) =
  ## attend la fin de toute modification en cours sur la table
  s.attendre(t, -1, lkS, proc(): int =
    result = t.tblBlk(s.id, lkIS)
    if result == 0: (for g in t.chg.values: (if g.who != s.id: return g.who)))
proc planGroup(s: Sess, srcs: seq[Src], preds: var seq[Pred], parent: Scope, level: int, c: Ctx, need, after: HashSet[string], u: var int): Rel

proc mkUnit(s: Sess, src: Src, u: var int, parent: Scope, level: int, c: Ctx, need, after: HashSet[string], preds: var seq[Pred]): Unit =
  let my = u
  inc u
  proc rel(r: Rel): Unit = Unit(rel: r, cols: r.cols, src: src, asOf: -1)
  case src.k
  of tsVar:
    let b = s.findVar(src.parts[0])
    if b.tbl == nil: raise err(1087, "Must declare the table variable \"" & src.parts[0] & "\".", 15)
    return s.baseUnit(b.tbl, src, my, need)
  of tsName:
    let nm = src.parts
    if nm.len == 1:
      let d = parent.findCte(lc(nm[0]))
      if d != nil:
        if d.rel == nil or s.dry > 0:
          let q = (if d.recur: d.c.sel else: s.plusTot(d.c.sel, preds, src.alias, d.c.cols, d.scope))
          let r = s.execSelect(q, d.scope, (if c == nil: newCtx(s) else: c))
          if q != d.c.sel: return rel(rename(rename(r, d.c.name, d.c.cols, my), src.alias, src.cols, my))   # résultat partiel : non gardé
          if s.dry > 0: return rel(rename(rename(r, d.c.name, d.c.cols, my), src.alias, src.cols, my))
          d.rel = rename(r, d.c.name, d.c.cols, my)
        return rel(rename(d.rel, src.alias, src.cols, my, true))
      if s.frame != nil:
        var f = s.frame
        if f.ins != nil and nm[0].ciEq("inserted"): return s.baseUnit(f.ins, src, my, need)
        if f.del != nil and nm[0].ciEq("deleted"): return s.baseUnit(f.del, src, my, need)
    let t = s.findTbl(nm)
    if t != nil:
      if src.asOf != nil or src.asOfAll:
        let at = if src.asOfAll: -1'i64 else: convertTo(s.evalK(src.asOf), ty(tDateTime2, 0, 0, 7), ty(tDateTime2, 0, 0, 7)).i
        if t.period.len == 0: raise err(13544, "Temporal FOR SYSTEM_TIME clause can only be used with system-versioned tables. '" & t.name & "' is not a system-versioned table.")
        let (p0, p1) = (t.colIdx(t.period[0]), t.colIdx(t.period[1]))
        let r = relOf(@[])
        for i, cc in t.cols: r.cols.add RCol(name: cc.name, typ: cc.typ, nullable: cc.nullable)
        let h = if t.hist.len > 0: s.findTbl(t.hist) else: nil
        if s.dry == 0 and s.isolation != "READ UNCOMMITTED": (for x in [t, h]: (if x != nil: s.attendreTout(x)))
        for x in [t, h]:
          if x != nil and s.dry == 0:
            for i in 0 ..< x.alive.len:
              if x.alive[i] and (at < 0 or (x.data[p0].get(i).i <= at and x.data[p1].get(i).i > at)): r.rows.add x.getRow(i)
        return rel(rename(r, src.alias, src.cols, my))
      return s.baseUnit(t, src, my, need)
    let o = s.findObj(nm)
    if o != nil and o.k == oView:
      if o.tbl != nil and not s.enCours(o.st.sel):
        if s.dry == 0: s.refreshView(o)
        return s.baseUnit(o.tbl, src, my, need)
      var r: Rel
      s.stat("view" & lc(o.name), "Vue", o.schema & "." & o.name):
        r = s.viewRel(o, need, preds, src.alias)
        if n != nil: n.outp += r.rows.len
      if o.st.cols.len > 0: r = rename(r, o.name, o.st.cols, my)
      return rel(rename(r, src.alias, src.cols, my))
    let r = s.resolve(nm)
    let sv0 = s.db
    s.db = r.db
    let v = s.catalogView((if r.schema == "": "sys" else: lc(r.schema)), lc(r.name))
    s.db = sv0
    if v != nil and (r.schema != "" or lc(r.name).startsWith("sys")): return rel(rename(v, src.alias, src.cols, my))
    raise err(208, "Invalid object name '" & nm.join(".") & "'.")
  of tsSub:
    let r = s.execSelect(s.plusTot(src.sel, preds, src.alias, src.cols, parent), parent, (if c == nil: newCtx(s) else: c))
    return rel(rename(r, src.alias, src.cols, my))
  of tsValues, tsFunc, tsMethod:
    if src.k == tsFunc:
      var r: Rel
      s.stat("tvf" & lc(src.parts[^1]), "Fonction table", src.parts.join(".")):
        let o = (if src.parts.len > 1 or lc(src.parts[0]) notin ["openjson", "string_split", "generate_series"]: s.findObj(src.parts) else: nil)
        if o != nil and o.k == oFunc and o.st.s == "IF" and s.dry == 0: s.tvfQ = s.plusTot(o.st.sel, preds, src.alias, o.st.cols, nil)
        r = (try: s.sourceFunc(src, parent)(c) finally: s.tvfQ = nil)
        if n != nil: n.outp += r.rows.len
      return rel(rename(r, src.alias, @[], my))
    return rel(rename(s.sourceFunc(src, parent)(c), src.alias, @[], my))
  of tsPivot, tsUnpivot:
    var none: seq[Pred]
    let l = s.planGroup(@[src.l], none, parent, level, c, toHashSet(["*"]), toHashSet(["*"]), u)
    let fc = Scope(cols: l.cols, parent: parent, level: level).resolveCol(@[src.forCol]).idx
    let ctx = if c == nil: newCtx(s) else: c
    if src.k == tsPivot:
      let sc = Scope(cols: l.cols, parent: parent, level: level)
      let ag = s.compile(src.agg.a[0], sc)
      var used = initHashSet[string]()
      namesE(src.agg, used)
      var ks: seq[int]
      let r = relOf(@[])
      for i, cc in l.cols: (if i != fc and lc(cc.name) notin used: (ks.add i; r.cols.add cc))
      let fn = src.agg.s
      let rt = if fn in ["COUNT", "COUNT_BIG"]: ty(tInt) elif fn == "SUM" and ag.t.id in {tTiny, tSmall}: ty(tInt) else: ag.t
      for x in src.inCols: r.cols.add RCol(name: x, typ: rt, nullable: true)
      var g = initTable[Key, int]()
      var cnt: seq[seq[int]]
      for i in 0 ..< l.rows.len:
        ctx.cur[level] = l.rows.at(i)
        var k: Row
        for q in ks: k.add l.rows[i][q]
        let kk = key(k)
        if kk notin g:
          g[kk] = r.rows.len
          var nr = k
          for _ in src.inCols: nr.add Null
          r.rows.add nr; cnt.add newSeq[int](src.inCols.len)
        let gi = g[kk]
        let fv0 = toStr(l.rows[i][fc], l.cols[fc].typ)
        for j, x in src.inCols:
          if eqStr(x, fv0):
            let v = ag.f(ctx)
            if v.isNull: continue
            inc cnt[gi][j]
            let p = ks.len + j
            let old = r.rows[gi][p]
            r.rows.edit(gi)[p] = case fn
              of "COUNT", "COUNT_BIG": iv(cnt[gi][j])
              of "MIN": (if old.isNull or compare(v, old) < 0: v else: old)
              of "MAX": (if old.isNull or compare(v, old) > 0: v else: old)
              else: (if old.isNull: v elif v.kind == vInt: iv(v.i + old.i) elif v.kind == vFloat: fv(v.f + old.f) else: dv(addDec(v.d, old.d)))
      if fn == "AVG":
        for gi in 0 ..< r.rows.len:
          for j in 0 ..< src.inCols.len:
            let p = ks.len + j
            let v = r.rows[gi][p]
            if not v.isNull: r.rows.edit(gi)[p] = (if v.kind == vInt: iv(v.i div cnt[gi][j]) elif v.kind == vFloat: fv(v.f / cnt[gi][j].float) else: dv(divDec(v.d, decOf(cnt[gi][j]), v.d.scale)))
      elif fn in ["COUNT", "COUNT_BIG"]: (for gi in 0 ..< r.rows.len: (for j in 0 ..< src.inCols.len: (if r.rows[gi][ks.len+j].isNull: r.rows.edit(gi)[ks.len+j] = iv(0))))
      return rel(rename(r, src.alias, src.cols, my))
    else:
      let r = relOf(@[])
      var ks, ins: seq[int]
      let sc = Scope(cols: l.cols, parent: parent, level: level)
      for x in src.inCols: ins.add sc.resolveCol(@[x]).idx
      for i, cc in l.cols: (if i notin ins: (ks.add i; r.cols.add cc))
      r.cols.add RCol(name: src.valCol, typ: l.cols[ins[0]].typ)
      r.cols.add RCol(name: src.forCol, typ: ty(tNVarchar, 128))
      for x in l.rows:
        for i in ins:
          if x[i].isNull: continue
          var nr: Row
          for k in ks: nr.add x[k]
          nr.add x[i]; nr.add sv(l.cols[i].name)
          r.rows.add nr
      return rel(rename(r, src.alias, src.cols, my))
  of tsJoin:
    # jointure externe : chaque côté est un groupe ; les filtres du WHERE descendent du côté conservé
    var on: seq[Expr]
    conj(src.on, on)
    var pOn: seq[Pred]
    for e in on: pOn.add Pred(e: e, optional: true)
    var none: seq[Pred]
    var l, r: Rel
    var lp: seq[Pred]
    if src.jk == jLeft:
      for p in preds: (if not p.used: (let q = Pred(e: p.e, optional: true); lp.add q))
    l = (if src.jk == jLeft: s.planGroup(@[src.l], lp, parent, level, c, need, need, u) else: s.planGroup(@[src.l], none, parent, level, c, need, need, u))
    if src.jk == jLeft:
      var k = 0
      for p in preds:
        if not p.used:
          if lp[k].used: p.used = true
          inc k
    none = @[]
    r = (if src.jk == jLeft: s.planGroup(@[src.r], pOn, parent, level, c, need, need, u) else: s.planGroup(@[src.r], none, parent, level, c, need, need, u))
    var rest: seq[Expr]
    for p in pOn: (if not p.used: rest.add p.e)
    return rel(s.outerJoin(l, r, rest, src.jk, parent, level, c, src))
  of tsApply:
    var lp: seq[Pred]
    for p in preds: (if not p.used: lp.add Pred(e: p.e, optional: true))
    let l = s.planGroup(@[src.l], lp, parent, level, c, need, need, u)
    var k = 0
    for p in preds:
      if not p.used:
        if lp[k].used: p.used = true
        inc k
    let sc = Scope(cols: l.cols, parent: parent, level: level)
    let ctx = if c == nil: newCtx(s) else: c
    let ru = u
    inc u
    var res = relOf(l.cols)
    s.stat("apply" & $ru, "Apply", src.r.alias):
      let f = s.sourceFunc(src.r, sc)
      var rc: seq[RCol]
      if l.rows.len == 0 or true:
        inc s.dry
        let st = s.statsOn
        s.statsOn = false
        try: rc = f(ctx).cols
        finally: dec s.dry; s.statsOn = st
      for x in rc.mitems: x.u = ru; x.nullable = x.nullable or src.outer
      res.cols.add rc
      if s.dry == 0:
        for i in 0 ..< l.rows.len:
          s.check
          ctx.cur[level] = l.rows.at(i)
          let q = f(ctx)
          for y in q.rows: res.rows.add l.rows[i] & y
          if q.rows.len == 0 and src.outer: res.rows.add l.rows[i] & newSeq[Value](rc.len)
      if n != nil: n.read += l.rows.len; n.outp += res.rows.len; n.detail = (if src.outer: "OUTER APPLY" else: "CROSS APPLY")
    return rel(res)

proc unitOf(units: seq[Unit], parts: seq[string], soft = false): int =
  ## -1 : colonne inconnue du groupe
  result = -1
  let q = if parts.len > 1: parts[^2] else: ""
  for i, x in units:
    for cc in x.cols:
      if ciEq(cc.name, parts[^1]) and (q == "" or ciEq(cc.alias, q)) and not cc.hidden:
        if result >= 0 and result != i:
          if soft: return -1   # nom d'une sous-requête : sa propre portée tranchera
          raise err(209, "Ambiguous column name '" & parts[^1] & "'.")
        result = i
proc unitsOf(units: seq[Unit], e: Expr, unk: var bool): set[uint8] =
  var r: set[uint8]
  var uk = false
  let us = units
  walk(e, proc(x: Expr): bool = (if x.k == ekCol: discard us.unitOf(x.parts)); true)
  deepExpr(e, proc(x: Expr) =
    if x.k == ekCol:
      let i = us.unitOf(x.parts, true)
      if i >= 0: r.incl uint8(i) else: uk = true)
  unk = uk
  r

proc eqSides(s: Sess, e: Expr, nullSafe: var bool): tuple[a, b: Expr] =
  nullSafe = false
  if e.k == ekBin and e.op == "=": return (e.a[0], e.a[1])
  if e.k == ekBin and e.op == "<=>": nullSafe = true; return (e.a[0], e.a[1])
  if e.k == ekOr:
    for (p, q) in [(e.a[0], e.a[1]), (e.a[1], e.a[0])]:
      if p.k == ekBin and p.op == "=" and q.k == ekAnd and q.a[0].k == ekIsNull and q.a[1].k == ekIsNull and not q.a[0].neg and not q.a[1].neg:
        let (x, y) = (lc(p.a[0].text), lc(p.a[1].text))
        let (g, h) = (lc(q.a[0].a[0].text), lc(q.a[1].a[0].text))
        if (x == g and y == h) or (x == h and y == g): nullSafe = true; return (p.a[0], p.a[1])

proc retours(t: Tbl, ix: Index, map: seq[int], read: int): int =
  ## pages lues dans la table quand l'index secondaire ne couvre pas la requête : une par ligne, sans dépasser la table
  if ix == nil or ix.clustered or ix.id < 0 or read == 0: return 0
  var cc: seq[int]
  for x in t.ixs: (if x.clustered: (for k in x.keys: cc.add k.c))
  for i in map:
    if i notin ix.incl and i notin cc and not ix.keys.anyIt(it.c == i): return min(read, t.pages(t.live))
proc scan(s: Sess, un: Unit, preds: seq[Expr], parent: Scope, level: int, c0: Ctx): Rel =
  let t = un.tbl
  let c = if c0 == nil: newCtx(s) else: c0
  result = relOf(un.cols)
  let sc = Scope(cols: un.cols, parent: parent, level: level)
  if s.dry > 0:
    for p in preds: discard s.compile(p, sc)
    return
  let lec = s.lecture(t, un.hints, un.rid)
  let res = result
  s.stat("scan" & un.src.alias, "Parcours", t.fullName & (if un.src.alias != "" and not ciEq(un.src.alias, t.name): " AS " & un.src.alias else: "")):
    # égalités colonne = expression indépendante de la table
    var eqc: seq[tuple[c: int, f: CE, e: Expr]]
    var lo, hi: tuple[c: int, f: Fn, strict: bool] = (-1, nil, false)
    var pfx: tuple[c: int, f: Fn] = (-1, nil)       # LIKE 'début%'
    var fs: seq[Fn]
    proc own(e: Expr): int =
      if e.k == ekCol:
        let r = sc.resolveCol(e.parts, strict = false)
        if r.lvl == level and r.idx >= 0 and r.idx < un.map.len: return un.map[r.idx]
      -1
    proc free(e: Expr): bool =
      var ok = true
      deepExpr(e, proc(x: Expr) = (if x.k == ekCol: (let r = sc.resolveCol(x.parts, strict = false); (if r.lvl == level: ok = false))))
      ok
    for p in preds:
      fs.add s.compile(p, sc).f
      if p.k == ekBin and p.op in ["=", "<", ">", "<=", ">="]:
        for (x, y, fl) in [(p.a[0], p.a[1], false), (p.a[1], p.a[0], true)]:
          let k = own(x)
          if k >= 0 and free(y):
            var ce = s.compile(y, sc)
            if cls(ce.t.id) != cls(t.cols[k].typ.id) and ce.t.id != tNull:
              if rk(ce.t.id) < rk(t.cols[k].typ.id): break      # c'est la colonne qui serait convertie : pas d'index
              ce = s.castCE(ce, t.cols[k].typ)
            if p.op == "=": eqc.add (k, ce, p)
            else:
              let g = (p.op[0] == '>') != fl
              if g: lo = (k, ce.f, p.op.len == 1) else: hi = (k, ce.f, p.op.len == 1)
            break
      elif p.k == ekBetween and not p.neg:
        let k = own(p.a[0])
        if k >= 0 and free(p.a[1]) and free(p.a[2]):
          lo = (k, s.toT(s.compile(p.a[1], sc), t.cols[k].typ).f, false); hi = (k, s.toT(s.compile(p.a[2], sc), t.cols[k].typ).f, false)
      elif p.k == ekLike and not p.neg and p.a.len == 2:
        let k = own(p.a[0])
        if k >= 0 and t.cols[k].typ.id in Strs and free(p.a[1]) and not (p.a[1].k == ekLit and (p.a[1].val.kind != vStr or p.a[1].val.s[].len == 0 or p.a[1].val.s[][0] in {'%', '_', '['})):
          pfx = (k, s.toT(s.compile(p.a[1], sc), ty(tNVarchar, -1)).f)
    # index : le plus de colonnes de tête en égalité, puis un intervalle sur la suivante
    var ix: Index
    var kv: Row
    var pre, best = 0
    var rng = false
    let ph0 = physReads()
    for x in t.ixs:
      if x.column or x.disabled or x.filter != nil or x.keys.len == 0: continue
      var m = 0
      while m < x.keys.len and (block: (var h = false; (for e in eqc: (if e.c == x.keys[m].c: h = true)); h)): inc m
      let full = m == x.keys.len
      let tree = t.onTree(x)
      let rg = not full and tree and (lo.c == x.keys[m].c or hi.c == x.keys[m].c or pfx.c == x.keys[m].c)
      if not full and (not tree or m == 0 and (not rg or t.live <= 200)): continue
      let score = m * 4 + (if rg: 2 else: 0) + (if full: 1 else: 0) + (if full and x.unique: 100 else: 0)
      if score > best: (best = score; ix = x; pre = m; rng = rg)
    # TOP … ORDER BY, MIN, MAX : un index déjà trié rend les premières lignes sans tout lire
    var lim = un.lim
    var triee, rev = false
    if lim > 0 and un.ordre.len > 0:
      var oc: seq[tuple[c: int, desc: bool]]
      for o in un.ordre: oc.add (own(o.e), o.desc)
      proc accord(x: Index, m: int): bool =
        ## les clés de x, après m égalités, suivent-elles l'ordre demandé ? rev : en sens inverse
        if not t.onTree(x): return false
        var j = m
        var sens = -1
        for o in oc:
          if o.c < 0: return false
          if eqc.anyIt(it.c == o.c): continue
          if j >= x.keys.len: return x.unique or x.pk
          if x.keys[j].c != o.c: return false
          let r = ord(x.keys[j].desc != o.desc)
          if sens < 0: sens = r
          elif sens != r: return false
          inc j
        rev = sens == 1
        true
      if ix != nil: triee = ix.accord(pre)
      else:
        for pass in 0 .. 1:
          for x in t.ixs:
            if ix != nil or x.column or x.disabled or x.filter != nil or x.keys.len == 0 or x.clustered != (pass == 0): continue
            var tout = true
            if pass == 1 and preds.len > 0:
              for i in un.map: (if i notin x.incl and not x.keys.anyIt(it.c == i): tout = false)
            if tout and x.accord(0): (ix = x; pre = 0; triee = true)
      if not triee: lim = 0
    var auto = false
    if ix == nil and eqc.len > 0 and t.live > 32:
      var k = ""
      for e in eqc: k.add $e.c & ","
      prendreIndex()
      try:
        let p = t.probes.getOrDefault(k) + 1
        t.probes[k] = p
        if k in t.autoIx or p > 2:
          if k notin t.autoIx:
            let a = Index(name: "(index temporaire)", id: -1)
            for e in eqc: a.keys.add (e.c, false)
            t.autoIx[k] = a
          ix = t.autoIx[k]; auto = true; pre = ix.keys.len
      finally: rendreIndex()
    var row = newSeq[Value](un.cols.len)
    var read, kept = 0
    let nm = un.map.len
    # colonnes lues par les prédicats, puis les autres, seulement pour les lignes retenues
    var tot, tard: seq[int]
    block:
      var vus = newSeq[bool](nm)
      for p in preds:
        deepExpr(p, proc(x: Expr) =
          if x.k == ekStar: (for i in 0 ..< nm: vus[i] = true)
          else:
            let r = sc.resolveCol(x.parts, strict = false)
            if r.lvl == level and r.idx >= 0 and r.idx < nm: vus[r.idx] = true)
      for i in 0 ..< nm: (if vus[i]: tot.add i else: tard.add i)
    let purs = sures(preds)
    var acc = ""
    var rgLo, rgHi: string
    var hasRg = false
    let garde = lec.k != lecLibre and (lec.m != lkS or lec.tenu)       # verrous de lignes à poser
    var pris: seq[int32]
    proc passe(im: Row, r: int): bool =
      ## l'image d'une ligne satisfait-elle les prédicats ? (row est remplie)
      for i in 0 ..< nm: row[i] = im[un.map[i]]
      if un.rid: row[nm] = iv(r)
      c.cur[level] = addr row
      for f in fs: (if not f(c).isTrue: return false)
      true
    template visit(r: int) =
      inc read
      s.check
      if speciaux and s.speciale(t, r, lec.ts):
        if not parVisite: discard            # lue plus bas, avec toutes les lignes modifiées
        elif s.visible(t, r, lec.ts, imv) and passe(imv, r): (inc kept; res.rows.add row; (if garde: pris.add r.int32))
      elif not (lec.saute and t.rowBlk(r, s.id, lec.m) != 0):
        for i in tot: row[i] = t.data[un.map[i]].get(r)
        if un.rid: row[nm] = iv(r)
        var ok = true
        for f in fs: (if not f(c).isTrue: (ok = false; break))
        if ok:
          for i in tard: row[i] = t.data[un.map[i]].get(r)
          inc kept; res.rows.add row
        if ok and suivi or lec.k == lecSerie: pris.add r.int32
    var essais = 0
    while true:
      let (ep0, ver0) = (epoque, t.ver)
      res.rows = nil; read = 0; kept = 0; kv.setLen 0; pris.setLen 0; hasRg = false
      if lec.k == lecSale: s.attendre(t, -1, lkIS, proc(): int = (for l in t.tl: (if l.who != s.id and lkSch in l.m: return l.who)))
      elif lec.k != lecLibre:
        for m in lec.tab: s.lockTbl(t, m, lec.presse)
        if lec.k == lecVersion: s.attendre(t, -1, lkIS, proc(): int = (if t.noImg != 0 and t.noImg != s.id: t.noImg else: (for l in t.tl: (if l.who != s.id and lkSch in l.m: return l.who); 0)), lec.presse)
        else:
          if garde or lec.k in {lecRepet, lecSerie}: s.lockTbl(t, (if lec.m == lkS: lkIS else: lkIX), lec.presse)
          else: s.attendre(t, -1, lkIS, proc(): int = t.tblBlk(s.id, lkIS), lec.presse)
          if t.chg.len > 0 and not lec.saute and t.autres(s.id):
            s.attendre(t, -1, lec.m, proc(): int =
              for r, g in t.chg:
                if g.who == s.id: continue
                if g.ix >= 0 and passe(g.im.lire(g.ix), r) or t.alive[r] and passe(t.getRow(r), r): return g.who
              0, lec.presse)
      let speciaux = lec.k == lecVersion and (t.vers.len > 0 or t.anc.len > 0 or (t.chg.len > 0 or t.mass != nil) and t.autres(s.id))
      # le chemin d'accès trouve-t-il encore les lignes modifiées ? Oui si aucune n'a disparu ni changé de clé.
      let parVisite = speciaux and not t.vDel and (ix == nil and (block:
        var q = true
        for z in [lo.c, hi.c]: (if z >= 0 and z in t.vCols: q = false)
        q) or ix != nil and ix.filter == nil and (block:
        var q = true
        for z in ix.keys: (if z.c in t.vCols: q = false)
        q))
      var imv: Row
      let suivi = garde or t.rl.len > 0 and lec.k == lecValide
      c.cur[level] = addr row
      let libre = purs and lim == 0 and not speciaux and not suivi and lec.k != lecSerie and not lec.saute
      proc aPlusieurs(total: int, rangs: ptr seq[int32]): bool =
        ## parcours réparti sur plusieurs cœurs ; faux : à faire ici, ligne par ligne
        if not libre: return false
        if total < 512: return false
        let dop = s.degre(total)
        let pas = if rangs == nil: SegRows else: 1024
        var sorties = newSeq[Rows](nbMorceaux(dop, total, pas))
        let ps = addr sorties
        var lues = 0
        let pl = addr lues
        let travail = proc(w: Ouvrier, m, a, b: int) =
          var row = newSeq[Value](un.cols.len)
          let cc = w.c
          cc.cur[level] = addr row
          var o: Rows
          var lu = 0
          var seg = -1
          var tenus: seq[int]             # colonnes dont le segment est épinglé : leurs valeurs sont lues sans copie
          proc quitter() =
            for x in tenus: t.data[x].liberer(seg)
            tenus.setLen 0
          try:
            for i in a ..< b:
              let r = (if rangs == nil: i else: rangs[][i].int)
              if rangs == nil and not t.alive[r]: continue
              inc lu
              w.verifier
              if (r shr SegBits) != seg:
                quitter()
                seg = r shr SegBits
                for i in tot: (t.data[un.map[i]].epingler(seg); tenus.add un.map[i])
              for i in tot: t.data[un.map[i]].emprunter(r, row[i])
              if un.rid: row[nm] = iv(r)
              var ok = true
              for f in fs: (if not f(cc).isTrue: (ok = false; break))
              if ok:
                if tard.len > 0 and tenus.len == tot.len:       # les autres colonnes ne sont chargées que si une ligne est retenue
                  for i in tard: (t.data[un.map[i]].epingler(seg); tenus.add un.map[i])
                for i in tard: t.data[un.map[i]].emprunter(r, row[i])
                o.add row
          finally:
            rendreEmprunts(row)
            quitter()
          ps[][m] = o
          atomicInc pl[], lu
        let k = s.repartirLignes(c, dop, total, travail, pas)
        if k == 0: return false
        res.rows = s.reunir(sorties, k)
        read = lues; kept = res.rows.len
        if n != nil: n.par = max(n.par, k)
        true
      acc = ""
      if ix != nil:
        var nul = false
        for j in 0 ..< pre: (for e in eqc: (if e.c == ix.keys[j].c: (let v = e.f.f(c); (if v.isNull: nul = true); kv.add v; break)))
        atomicInc ix.seeks
        acc = (if auto: "Index temporaire (seek)" elif ix.clustered: "Clustered Index Seek" else: "Index Seek") & (if rng: " (plage)" else: "")
        if triee and pre == 0 and not rng: acc = (if ix.clustered: "Clustered Index Scan" else: "Index Scan")
        if t.onTree(ix):
          var a, b = Null
          var parDebut = false
          var debut = ""
          if rng and pfx.c == ix.keys[pre].c:
            let v = pfx.f(c)
            if v.isNull: nul = true
            else:
              parDebut = true
              for ch in v.s[]: (if ch in {'%', '_', '['}: break else: debut.add ch)
          elif rng:
            let q = ix.keys[pre].c
            if lo.c == q: (a = lo.f(c); (if a.isNull: nul = true))
            if hi.c == q: (b = hi.f(c); (if b.isNull: nul = true))
          if not nul:
            var rs: seq[int32]
            var (okk, x, y) = (if parDebut: t.bornesPrefixe(ix, kv, debut) else: t.bornes(ix, kv, a, b))
            if okk and triee:
              if un.sansNul and not rng and pre < ix.keys.len: (if ix.keys[pre].desc: y.add '\xFE' else: x.add '\1')
              rgLo = x; rgHi = y; hasRg = true
              var cap = lim * 2 + 64
              var vus = 0
              while true:                 # les lignes sont prises par paquets, dans l'ordre de l'index
                rs.setLen 0
                if rev: rs = ix.tree.scanRev(x, y, cap)
                else: (for r in ix.tree.scan(x, y): (rs.add r; (if rs.len >= cap: break)))
                for i in vus ..< rs.len:
                  visit(rs[i].int)
                  if kept >= lim: break
                if kept >= lim or rs.len < cap: break
                vus = rs.len
                cap = cap * 8
              rs.setLen 0
            elif okk:
              for r in ix.tree.scan(x, y): rs.add r
              rgLo = x; rgHi = y; hasRg = true
            if rs.len > 64: rs.sort       # ordre physique : chaque segment n'est chargé qu'une fois
            if rs.len == 0 or not aPlusieurs(rs.len, addr rs):
             for r in rs:
              visit(r.int)
              if lim > 0 and kept >= lim: break
        elif not nul:
          for r in t.seek(ix, kv):
            visit(r)
            if lim > 0 and kept >= lim: break
      else:
        var rx: Index
        if (lo.c >= 0 or hi.c >= 0) and t.live > 200:
          for x in t.ixs: (if not x.column and not x.disabled and x.filter == nil and x.keys.len > 0 and not t.onTree(x) and not x.keys[0].desc and (x.keys[0].c == lo.c or x.keys[0].c == hi.c): rx = x)
        if rx != nil:
          atomicInc rx.seeks
          acc = (if rx.clustered: "Clustered Index Seek (plage)" else: "Index Seek (plage)")
          let k = rx.keys[0].c
          let rows = t.sortedRows(rx)
          let d = t.data[k]
          var a = 0
          if lo.c == k:
            let v = lo.f(c)
            if v.isNull: a = rows.len
            else:
              var b = rows.len
              while a < b:
                let m = (a + b) div 2
                if compare(d.get(rows[m]), v) < 0: a = m + 1 else: b = m
          let hv = if hi.c == k: hi.f(c) else: Null
          if hi.c == k and hv.isNull: a = rows.len
          while a < rows.len:
            let r = rows[a].int
            if hi.c == k and compare(d.get(r), hv) > 0: break
            visit(r)
            if lim > 0 and kept >= lim: break
            inc a
        else:
          var cs = false
          var cl = false
          for x in t.ixs: (if x.column: (cs = true; atomicInc x.scans)); (if x.clustered: (cl = true; atomicInc x.scans))
          acc = (if cs: "Columnstore Index Scan" elif cl: "Clustered Index Scan" else: "Table Scan")
          if not aPlusieurs(t.alive.len, nil):
           for r in 0 ..< t.alive.len:
            if not t.alive[r]: continue
            visit(r)
            if lim > 0 and kept >= lim: break
      if speciaux and not parVisite:
        # lignes modifiées récemment ou en cours : leur image à l'instant lu remplace la ligne actuelle
        var rs: seq[int32]
        for r in t.vers.keys: rs.add r
        for r, g in t.chg: (if g.who != s.id: rs.add r)
        if t.mass != nil and t.mass.who != s.id: (for r in t.mass.lignes: rs.add r)
        for m in t.anc: (if m.ts > lec.ts: (for r in m.lignes: rs.add r))
        rs.sort
        rs = rs.deduplicate(isSorted = true)
        for r in rs:
          var im: Row
          if s.visible(t, r, lec.ts, im):
            inc read
            if passe(im, r): (inc kept; res.rows.add row; (if garde: pris.add r))
      var encore = false
      if pris.len > 0 and lec.k != lecLibre and not t.allMine(s.id):
        for r0 in pris:
          let r = r0.int
          if s.attendre(t, r, lec.m, proc(): int = t.rowBlk(r, s.id, lec.m), lec.presse): (encore = true; break)
      if lec.k == lecVersion and garde and not encore:
        for r in pris:
          if t.derniere(r) > lec.ts: raise err(3960, "Snapshot isolation transaction aborted due to update conflict. You cannot use snapshot isolation to access table '" & t.fullName & "' directly or indirectly in database '" & t.dbOf.name & "' to update, delete, or insert the row that has been modified or deleted by another transaction. Retry the transaction or change the isolation level for the update/delete statement.", 16, 2)
      if encore: continue
      if epoque != ep0 and t.ver != ver0 and essais < 20: (inc essais; continue)      # la table a changé pendant une attente
      if garde and pris.len > 0 and not t.allMine(s.id):
        if srv.cfg.escal > 0 and pris.len >= srv.cfg.escal: s.escalade(t, (if lec.m == lkS: lkS else: lkX))
        if not t.allMine(s.id) and not (lec.m == lkS and lkS in t.mine(s.id)):
          for r in pris:
            s.rowGrant(t, r, lec.m)
            if un.rid and lec.m == lkU and not lec.tenu: s.tmpU.add (t, r)
      if lec.k == lecSerie:
        if hasRg: (s.note t; t.rg.add RangeLk(who: s.id, ix: ix, lo: rgLo, hi: rgHi))
        else: s.lockTbl(t, lkS)
      break
    let ph = physReads() - ph0
    s.nread += read
    s.io(t, (if ix != nil: max(2, t.pages(read)) + t.retours(ix, un.map, read) else: t.pages(read)), ph)
    if n != nil:
      n.phys += ph; n.read += read; n.kept += read - kept; n.outp += kept; n.pages += (if ix != nil: max(2, t.pages(read)) + t.retours(ix, un.map, read) else: t.pages(read))
      n.access = acc; n.op = acc
      var pt: seq[string]
      for p in preds: pt.add short(p.text)
      n.detail = pt.join(" AND ")
      if ix != nil and not auto: n.detail = "[" & ix.name & "] " & n.detail
      if lec.k == lecVersion: n.detail.add " (lecture versionnée)"
      if (ix == nil or auto) and preds.len > 0 and read * n.execs > 500 and kept * 5 < read or auto:
        var a, b: seq[string]
        for e in eqc: (if t.cols[e.c].name notin a: a.add t.cols[e.c].name)
        if lo.c >= 0: b.add t.cols[lo.c].name
        if hi.c >= 0 and t.cols[hi.c].name notin b: b.add t.cols[hi.c].name
        if a.len + b.len > 0:
          var inc0: seq[string]
          for i in un.map: (if t.cols[i].name notin a and t.cols[i].name notin b: inc0.add t.cols[i].name)
          let tip = "INDEX|" & t.fullName & "|" & a.join(",") & "|" & b.join(",") & "|" & inc0.join(",")
          if tip notin n.tips: n.tips.add tip
        elif not auto:   # « IS NULL » et « IN (constantes) » sur une colonne nue se recherchent par index
          for p in preds:
            if p.k in {ekIsNull, ekInList} and not p.neg and p.a[0].k == ekCol: b.add p.a[0].parts[^1]
          if b.len > 0:
            let tip = "INDEX|" & t.fullName & "||" & b.join(",") & "|"
            if tip notin n.tips: n.tips.add tip
      if read * n.execs > 500:
        for p in preds:
          var wrapped = false
          walk(p, proc(e: Expr): bool =
            if e.k in {ekFunc, ekCast} or e.k == ekBin and e.op in ["+", "-", "*", "/", "%"]:
              for a in e.a: (if a.hasCol: wrapped = true)
            elif e.k == ekLike and e.a.len > 1 and e.a[1].k == ekLit and e.a[1].val.kind == vStr and e.a[1].val.s[].startsWith("%"): wrapped = true
            true)
          if wrapped:
            let tip = "SARG|" & t.fullName & "|" & short(p.text, 200)
            if tip notin n.tips: n.tips.add tip

proc keep(cols: seq[RCol], after: HashSet[string]): seq[int] =
  for i, x in cols: (if "*" in after or x.hidden or lc(x.name) in after: result.add i)

proc hashJoin(s: Sess, l, r: Rel, eq: seq[tuple[a, b: Expr, ns: bool]], rest: seq[Expr], jk: JoinK, parent: Scope, level: int, c0: Ctx, after: HashSet[string], label: string): Rel =
  ## l et r matérialisés ; eq : expression côté l, côté r
  let c = if c0 == nil: newCtx(s) else: c0
  let all = l.cols & r.cols
  let (sl, sr, sa) = (Scope(cols: l.cols, parent: parent, level: level), Scope(cols: r.cols, parent: parent, level: level), Scope(cols: all, parent: parent, level: level))
  let ks = keep(all, after)
  result = relOf(@[])
  for k in ks: result.cols.add all[k]
  if jk in {jLeft, jFull}: (for i, k in ks: (if k >= l.cols.len: result.cols[i].nullable = true))
  if jk in {jRight, jFull}: (for i, k in ks: (if k < l.cols.len: result.cols[i].nullable = true))
  let res = result
  s.stat("join" & label, (if eq.len > 0: "Hash Match" else: "Nested Loops"), label):
    var fl, fr: seq[Oper]
    var ns: seq[bool]
    for e in eq:
      var (x, y) = s.unify(s.compile(e.a, sl), s.compile(e.b, sr), e.a, e.b)
      fl.add oper(x); fr.add oper(y); ns.add e.ns
    var fx: seq[Fn]
    for e in rest: fx.add s.compile(e, sa).f
    var tmp = newSeq[Value](all.len)
    var tested = 0
    var parts = 0
    let nl = l.cols.len
    proc emettre(c: Ctx, tmp: var Row, sortie: var Rows, x, y: ptr Row): bool =
      if fx.len > 0:
        for q in 0 ..< nl: tmp[q] = x[][q]
        for q in nl ..< tmp.len: tmp[q] = y[][q - nl]
        c.cur[level] = addr tmp
        for f in fx: (if not f(c).isTrue: return false)
      var o = newSeqOfCap[Value](ks.len)
      for k in ks: o.add (if k < nl: x[][k] else: y[][k - nl])
      sortie.add o
      true
    proc emit(x, y: ptr Row): bool = (inc tested; emettre(c, tmp, res.rows, x, y))
    proc seule(sortie: var Rows, x, y: ptr Row) =
      var o = newSeqOfCap[Value](ks.len)
      for k in ks: o.add (if k < nl: (if x != nil: x[][k] else: Null) else: (if y != nil: y[][k - nl] else: Null))
      sortie.add o
    proc nullRow(x, y: ptr Row) = seule(res.rows, x, y)
    let pures = eq.allIt(it.a.sure and it.b.sure) and sures(rest)
    proc cleOk(k: Cles): bool =
      ## faux si une clé est nulle (aucune égalité possible)
      for q in 0 ..< k.p.len: (if k.p[q].kind == vNull and not ns[q]: return false)
      true
    proc hashed(lr, rr: Rows, depth: int) =
      let work = workMem()
      let need = (if jk == jInner: min(lr.bytes + lr.len * 60, rr.bytes + rr.len * 60) else: rr.bytes + rr.len * 60)
      if work > 0 and need > work and depth < 4 and min(lr.len, rr.len) > 0:
        # les deux côtés sont répartis selon le hachage de la clé ; chaque paire se joint ensuite seule
        let np = clamp(need * 3 div (2 * work) + 1, 2, 64)
        proc split(x: Rows, fs: seq[Oper]): seq[Rows] =
          result = newSeq[Rows](np)
          var k = cles(fs)
          for i in 0 ..< x.len:
            s.check
            c.cur[level] = x.at(i)
            let h = k.lire(c)
            let p = (if cleOk(k): int((cast[uint64](h) * 0x9E3779B97F4A7C15'u64 shr (8 + depth * 11)) mod np.uint64) else: 0)
            result[p].add x.take(i)
        let whole = rr.len
        var (lp, rp) = (split(lr, fl), split(rr, fr))
        inc parts, np
        for p in 0 ..< np:
          # une seule valeur de clé domine : inutile de répartir encore
          hashed(lp[p], rp[p], (if rp[p].len > whole * 3 div 4: 9 else: depth + 1))
          lp[p] = nil; rp[p] = nil
        return
      var rm = newSeq[bool](if jk in {jRight, jFull}: rr.len else: 0)
      let swap = jk == jInner and lr.len < rr.len
      # table de hachage sur le petit côté
      let (b, p) = if swap: (lr, rr) else: (rr, lr)
      let (fb, fp) = if swap: (fl, fr) else: (fr, fl)
      var heads = initTable[Hash, int32](max(16, b.len))
      var next = newSeq[int32](b.len)
      var kb = newSeq[Row](b.len)
      var kc = cles(fb)
      for i in 0 ..< b.len:
        s.check
        c.cur[level] = b.at(i)
        let h = kc.lire(c)
        next[i] = -1
        if not cleOk(kc): continue
        kb[i] = kc.copie
        next[i] = heads.getOrDefault(h, -1); heads[h] = i.int32
      var fait = 0
      let dop = (if pures: s.degre(p.len) else: 1)
      if dop > 1:
        var sorties = newSeq[Rows](nbMorceaux(dop, p.len))
        let (ps, ph, pn, pk, pm) = (addr sorties, addr heads, addr next, addr kb, addr rm)
        var vus = 0
        let pv = addr vus
        var copies = newSeq[seq[Row]](dop)      # petit côté : une copie par fil, sinon tous compteraient les mêmes références
        let pco = addr copies
        let petite = b.len <= 4096
        fait = s.repartirLignes(c, dop, p.len, proc(w: Ouvrier, m, a, z: int) =
          let (vp, vb) = (p.share, b.share)
          var k = cles(fp)
          let mien = addr pco[][w.k]
          if petite and mien[].len == 0: (for i in 0 ..< b.len: mien[].add vb.at(i)[].clone)
          var tmp = newSeq[Value](all.len)
          var o: Rows
          var essais = 0
          for i in a ..< z:
            w.verifier
            let x = vp.at(i)
            w.c.cur[level] = x
            var trouve = false
            let h = k.lire(w.c)
            if cleOk(k):
              var j = ph[].getOrDefault(h, -1)
              while j >= 0:
                if k.egales(pk[][j]):
                  inc essais
                  let y = (if petite: addr mien[][j] else: vb.at(j.int))
                  if (if swap: emettre(w.c, tmp, o, y, x) else: emettre(w.c, tmp, o, x, y)):
                    trouve = true
                    if pm[].len > 0: pm[][j] = true
                j = pn[][j]
            if not trouve and jk in {jLeft, jFull}: seule(o, x, nil)
          ps[][m] = o
          atomicInc pv[], essais)
        if fait > 0:
          var o = s.reunir(sorties, fait)
          res.rows.joindre(o)
          tested += vus
          if n != nil: n.par = max(n.par, fait)
        elif rm.len > 0: (for x in rm.mitems: x = false)
      var k = cles(fp)
      for i in (if fait > 0: p.len else: 0) ..< p.len:
        s.check
        let x = p.at(i)
        c.cur[level] = x
        var m = false
        let h = k.lire(c)
        if cleOk(k):
          var j = heads.getOrDefault(h, -1)
          while j >= 0:
            if k.egales(kb[j]) and (if swap: emit(b.at(j.int), x) else: emit(x, b.at(j.int))):
              m = true
              if rm.len > 0: rm[j] = true
            j = next[j]
        if not m and jk in {jLeft, jFull}: nullRow(x, nil)
      for j in 0 ..< rm.len: (if not rm[j]: nullRow(nil, rr.at(j)))
    if s.dry == 0:
      if eq.len > 0: hashed(l.rows, r.rows, 0)
      else:
        # sans égalité : le côté gauche passe par blocs en mémoire, le droit est relu pour chaque bloc
        let work = workMem()
        var rm = newSeq[bool](if jk in {jRight, jFull}: r.rows.len else: 0)
        var i = 0
        while i < l.rows.len:
          var bl: seq[Row]
          var sz = 0
          if work > 0 and r.rows.bytes > work:
            while i < l.rows.len and (bl.len == 0 or sz < work div 2): (bl.add l.rows[i]; sz += bl[^1].rowCost; inc i)
          else: (bl.add l.rows[i]; inc i)
          var lm = newSeq[bool](bl.len)
          for j in 0 ..< r.rows.len:
            let y = r.rows.at(j)
            for q in 0 ..< bl.len:
              s.check
              if emit(addr bl[q], y):
                lm[q] = true
                if rm.len > 0: rm[j] = true
          if jk in {jLeft, jFull}: (for q in 0 ..< bl.len: (if not lm[q]: nullRow(addr bl[q], nil)))
        for j in 0 ..< rm.len: (if not rm[j]: nullRow(nil, r.rows.at(j)))
    if n != nil:
      n.read += l.rows.len + r.rows.len; n.outp += res.rows.len; n.kept += tested - res.rows.len
      var pt: seq[string]
      for e in eq: pt.add short(e.a.text, 60) & " = " & short(e.b.text, 60)
      for e in rest: pt.add short(e.text)
      n.detail = (case jk
        of jInner: "Inner"
        of jLeft: "Left Outer"
        of jRight: "Right Outer"
        of jFull: "Full Outer"
        of jCross: "Cross") & " : " & (if pt.len == 0: "(produit cartésien)" else: pt.join(" AND ")) & (if parts > 0: " ; " & $parts & " partitions sur disque" else: "")
      if eq.len == 0 and rest.len > 0 and tested > 1_000_000: (let tip = "LOOP|" & label & "|" & $tested & "|" & pt.join(" AND "); (if tip notin n.tips: n.tips.add tip))
      if jk == jInner and res.rows.len > 200_000 and res.rows.len > 5 * max(l.rows.len, r.rows.len): (let tip = "FANOUT|" & label & "|" & $max(l.rows.len, r.rows.len) & "|" & $res.rows.len; (if tip notin n.tips: n.tips.add tip))

proc sideOf(cols: seq[RCol], e: Expr): int =
  ## 0 aucune colonne, 1 toutes connues, 2 mélange/inconnues
  var kn, uk = false
  let sc = Scope(cols: cols, level: 0)
  deepExpr(e, proc(x: Expr) = (if x.k == ekCol: (if sc.findIn(x.parts) == -1: uk = true else: kn = true)))
  if uk: 2 elif kn: 1 else: 0
proc outerJoin(s: Sess, l, r: Rel, on: seq[Expr], jk: JoinK, parent: Scope, level: int, c: Ctx, src: Src): Rel =
  var eq: seq[tuple[a, b: Expr, ns: bool]]
  var rest: seq[Expr]
  for e in on:
    var ns = false
    let (a, b) = s.eqSides(e, ns)
    if a != nil and sideOf(l.cols, a) == 1 and sideOf(r.cols, b) == 1: eq.add (a, b, ns)
    elif a != nil and sideOf(r.cols, a) == 1 and sideOf(l.cols, b) == 1: eq.add (b, a, ns)
    else: rest.add e
  s.hashJoin(l, r, eq, rest, jk, parent, level, c, toHashSet(["*"]), (if src.r.alias != "": src.r.alias else: "(groupe)"))

proc indexJoin(s: Sess, l: Rel, un: Unit, ix: Index, eq: seq[tuple[a, b: Expr, ns: bool]], own, rest: seq[Expr], parent: Scope, level: int, c0: Ctx, after: HashSet[string]): Rel =
  ## boucle imbriquée avec recherche dans l'index de la table de droite
  let c = if c0 == nil: newCtx(s) else: c0
  let t = un.tbl
  let all = l.cols & un.cols
  let sl = Scope(cols: l.cols, parent: parent, level: level)
  let sa = Scope(cols: all, parent: parent, level: level)
  let su = Scope(cols: un.cols, parent: parent, level: level)
  let ks = keep(all, after)
  result = relOf(@[])
  for k in ks: result.cols.add all[k]
  let res = result
  let lec = s.lecture(t, un.hints, un.rid)
  s.stat("ijoin" & un.src.alias, "Nested Loops", t.fullName):
    var fk: seq[Fn]
    var fx: seq[Fn]
    let ph0 = physReads()
    for k in ix.keys:
      let had = fk.len
      for e in eq:
        if e.b.k == ekCol and not e.ns and un.map[su.resolveCol(e.b.parts).idx] == k.c:
          fk.add s.toT(s.compile(e.a, sl), t.cols[k.c].typ).f; break
      if fk.len == had: break            # B+tree : les colonnes de tête suffisent
    for e in eq: fx.add s.cmpCE("=", s.compile(e.a, sa), s.compile(e.b, sa)).f
    for e in own & rest: fx.add s.compile(e, sa).f
    var tmp = newSeq[Value](all.len)
    var read = 0
    atomicInc ix.seeks
    let garde = lec.k != lecLibre and (lec.m != lkS or lec.tenu)
    var pris: seq[int32]
    var essais = 0
    while true:
      let (ep0, ver0) = (epoque, t.ver)
      res.rows = nil; read = 0; pris.setLen 0
      if lec.k in {lecSale, lecVersion} and not garde: s.attendre(t, -1, lkIS, proc(): int = (for x in t.tl: (if x.who != s.id and lkSch in x.m: return x.who)))
      elif lec.k != lecLibre:
        for m in lec.tab: s.lockTbl(t, m, lec.presse)
        if garde or lec.k == lecRepet: s.lockTbl(t, (if lec.m == lkS: lkIS else: lkIX), lec.presse)
        else: s.attendre(t, -1, lkIS, proc(): int = t.tblBlk(s.id, lkIS), lec.presse)
        if t.chg.len > 0 and not lec.saute and t.autres(s.id):
          # seules comptent les lignes en cours de modification dont la clé est cherchée
          var cles: HashSet[Key]
          for i in 0 ..< l.rows.len: (c.cur[level] = l.rows.at(i); var k: Row; (for f in fk: k.add f(c)); cles.incl key(k))
          proc vise(im: Row): bool = (var k: Row; (for j in 0 ..< fk.len: k.add im[ix.keys[j].c]); key(k) in cles)
          s.attendre(t, -1, lec.m, proc(): int =
            for r, g in t.chg: (if g.who != s.id and (g.ix >= 0 and vise(g.im.lire(g.ix)) or t.alive[r] and vise(t.getRow(r))): return g.who)
            0, lec.presse)
      let suivi = garde or t.rl.len > 0 and lec.k == lecValide
      var fait = 0
      let dop = (if not suivi and not lec.saute and eq.allIt(it.a.sure and it.b.sure) and sures(own) and sures(rest): s.degre(l.rows.len) else: 1)
      if dop > 1:
        t.build(ix)
        var sorties = newSeq[Rows](nbMorceaux(dop, l.rows.len))
        var lues = 0
        let (ps, pl) = (addr sorties, addr lues)
        fait = s.repartirLignes(c, dop, l.rows.len, proc(w: Ouvrier, m, a, b: int) =
          let v = l.rows.share
          let cc = w.c
          var tmp = newSeq[Value](all.len)
          var k = newSeq[Value](fk.len)
          var o: Rows
          var lu = 0
          for i in a ..< b:
            w.verifier
            let x = v.at(i)
            cc.cur[level] = x
            var nul = false
            for j in 0 ..< fk.len: (k[j] = fk[j](cc); (if k[j].isNull: nul = true))
            if nul: continue
            for q in 0 ..< l.cols.len: tmp[q] = x[][q]
            for rr in t.seek(ix, k):
              inc lu
              for q in 0 ..< un.map.len: tmp[l.cols.len + q] = t.data[un.map[q]].get(rr)
              if un.rid: tmp[^1] = iv(rr)
              cc.cur[level] = addr tmp
              var ok = true
              for f in fx: (if not f(cc).isTrue: (ok = false; break))
              if ok:
                var z = newSeqOfCap[Value](ks.len)
                for q in ks: z.add tmp[q]
                o.add move z
              cc.cur[level] = x
          ps[][m] = o
          atomicInc pl[], lu)
        if fait > 0:
          res.rows = s.reunir(sorties, fait)
          read = lues
          if n != nil: n.par = max(n.par, fait)
      for i in (if fait > 0: l.rows.len else: 0) ..< l.rows.len:
        s.check
        let x = l.rows.at(i)
        c.cur[level] = x
        var k: Row
        var nul = false
        for f in fk: (let v = f(c); (if v.isNull: nul = true); k.add v)
        if nul: continue
        for q in 0 ..< l.cols.len: tmp[q] = x[][q]
        for rr in t.seek(ix, k):
          inc read
          if lec.saute and t.rowBlk(rr, s.id, lec.m) != 0: continue
          for q in 0 ..< un.map.len: tmp[l.cols.len + q] = t.data[un.map[q]].get(rr)
          if un.rid: tmp[^1] = iv(rr)
          c.cur[level] = addr tmp
          var ok = true
          for f in fx: (if not f(c).isTrue: (ok = false; break))
          if ok:
            var o = newSeqOfCap[Value](ks.len)
            for q in ks: o.add tmp[q]
            res.rows.add o
            if suivi: pris.add rr.int32
          c.cur[level] = x
      var encore = false
      if pris.len > 0 and not t.allMine(s.id):
        for r0 in pris:
          let r = r0.int
          if s.attendre(t, r, lec.m, proc(): int = t.rowBlk(r, s.id, lec.m), lec.presse): (encore = true; break)
      if encore: continue
      if epoque != ep0 and t.ver != ver0 and essais < 20: (inc essais; continue)
      if garde and pris.len > 0 and not t.allMine(s.id):
        if srv.cfg.escal > 0 and pris.len >= srv.cfg.escal: s.escalade(t, (if lec.m == lkS: lkS else: lkX))
        if not t.allMine(s.id) and not (lec.m == lkS and lkS in t.mine(s.id)):
          for r in pris:
            s.rowGrant(t, r, lec.m)
            if un.rid and lec.m == lkU and not lec.tenu: s.tmpU.add (t, r)
      break
    let ph = physReads() - ph0
    s.nread += read
    s.io(t, l.rows.len * 2 + t.pages(read), ph)
    if n != nil: n.phys += ph; n.read += read; n.outp += res.rows.len; n.kept += read - res.rows.len; n.access = "Index Seek"; n.pages += l.rows.len * 2 + t.pages(read) + t.retours(ix, un.map, read); n.detail = "Inner, recherche [" & ix.name & "] × " & $l.rows.len

proc planGroup(s: Sess, srcs: seq[Src], preds: var seq[Pred], parent: Scope, level: int, c: Ctx, need, after: HashSet[string], u: var int): Rel =
  var units: seq[Unit]
  let (lim, ordre, sansNul) = (s.limite, s.ordre, s.sansNul)
  s.limite = 0; s.ordre = @[]; s.sansNul = false
  proc flat(x: Src, u: var int, preds: var seq[Pred]) =
    if x.k == tsJoin and x.jk in {jInner, jCross}:
      flat(x.l, u, preds); 
      var es: seq[Expr]
      conj(x.on, es)
      for e in es: preds.add Pred(e: e)
      flat(x.r, u, preds)
    else: units.add s.mkUnit(x, u, parent, level, c, need, after, preds)
  let n0 = preds.len
  # les prédicats ON doivent être connus avant les jointures externes imbriquées : ordre naturel conservé
  for x in srcs: flat(x, u, preds)
  var act: seq[Pred]
  for p in preds:
    if p.used: continue
    var unk = false
    p.us = units.unitsOf(p.e, unk)
    if unk:
      # inconnue ici : référence externe si une portée parente la connaît
      var ok = true
      deepExpr(p.e, proc(x: Expr) =
        if x.k == ekCol and units.unitOf(x.parts, true) < 0:
          let r = (if parent == nil: (lvl: -1, idx: -1, c: RCol()) else: parent.resolveCol(x.parts, strict = false))
          if r.lvl < 0: ok = false)
      if not ok and p.optional: continue
      if not ok:
        # l'erreur de liaison est produite par la compilation, sauf si le nom vient d'une sous-requête
        var hasSub = false
        walk(p.e, proc(x: Expr): bool = (if x.sel != nil: hasSub = true); true)
        if not hasSub:
          var a: seq[RCol]
          for x in units: a.add x.cols
          discard s.compile(p.e, Scope(cols: a, parent: parent, level: level))
    if p.optional and p.us == {}: continue
    act.add p
  # filtres propres à une source
  var own = newSeq[seq[Expr]](units.len)
  for p in act:
    if p.us.card == 1:
      for k in p.us: own[k].add p.e
      p.used = true
  if lim > 0 and units.len == 1 and units[0].tbl != nil and act.allIt(it.used) and preds.allIt(it.used): (units[0].lim = lim; units[0].ordre = ordre; units[0].sansNul = sansNul)
  template ready(i: int) =
    let un = units[i]
    if un.rel == nil: un.rel = s.scan(un, own[i], parent, level, c); own[i] = @[]
    elif own[i].len > 0:
      un.rel = s.filter(un.rel, own[i], parent, level, c, un.src.alias); own[i] = @[]
  for i, un in units:
    if un.rel != nil or own[i].len > 0 or units.len == 1: ready(i)
    un.est = (if un.rel != nil: un.rel.rows.len.float else: un.tbl.live.float)
  let allP = preds
  proc remNames(): HashSet[string] =
    result = after
    for p in act: (if not p.used: namesE(p.e, result))
    for p in allP: (if p.optional and not p.used: namesE(p.e, result))
  # départ : la plus petite source reliée
  var cur: set[uint8]
  var best = -1
  for i in 0 ..< units.len: (if best < 0 or units[i].est < units[best].est: best = i)
  if units.len == 0: return Rel(rows: @[newSeq[Value]()])
  ready(best)
  result = units[best].rel
  cur.incl uint8(best)
  while cur.card < units.len:
    var bi = -1
    var bEq = false
    for i in 0 ..< units.len:
      if uint8(i) in cur: continue
      var link = false
      for p in act:
        if not p.used and uint8(i) in p.us and p.us <= cur + {uint8(i)}:
          var ns = false
          if s.eqSides(p.e, ns).a != nil: link = true
      if bi < 0 or (link and not bEq) or (link == bEq and units[i].est < units[bi].est): bi = i; bEq = link
    let un = units[bi]
    cur.incl uint8(bi)
    var eq: seq[tuple[a, b: Expr, ns: bool]]
    var rest: seq[Expr]
    for p in act:
      if p.used or not (p.us <= cur): continue
      p.used = true
      var ns = false
      let (a, b) = s.eqSides(p.e, ns)
      if a != nil:
        var k1, k2 = false
        let (ua, ub) = (units.unitsOf(a, k1), units.unitsOf(b, k2))
        if ub == {uint8(bi)} and uint8(bi) notin ua and ua != {}: eq.add (a, b, ns); continue
        if ua == {uint8(bi)} and uint8(bi) notin ub and ub != {}: eq.add (b, a, ns); continue
      rest.add p.e
    let af = remNames()
    var ix: Index
    if un.rel == nil and s.dry == 0 and un.tbl.live > 4 * result.rows.len and eq.len > 0 and s.lecture(un.tbl, un.hints, un.rid).k != lecSerie and not (s.lecture(un.tbl, un.hints, un.rid).k == lecVersion and (un.tbl.vers.len > 0 or un.tbl.anc.len > 0 or (un.tbl.chg.len > 0 or un.tbl.mass != nil) and un.tbl.autres(s.id))):
      for x in un.tbl.ixs:
        if x.column or x.disabled or x.filter != nil or x.keys.len == 0: continue
        var m = 0
        for k in x.keys:
          var h = false
          for e in eq: (if e.b.k == ekCol and not e.ns and ciEq(e.b.parts[^1], un.tbl.cols[k.c].name): h = true)
          if not h: break
          inc m
        if m == x.keys.len: (ix = x; break)
        if m > 0 and ix == nil and un.tbl.onTree(x) and un.tbl.density(x, m) * result.rows.len.float * 4 < un.tbl.live.float: ix = x
    if ix != nil: result = s.indexJoin(result, un, ix, eq, own[bi], rest, parent, level, c, af)
    else:
      ready(bi)
      result = s.hashJoin(result, un.rel, eq, rest, jInner, parent, level, c, af, (if un.src.alias != "": un.src.alias else: "(groupe)"))
  var last: seq[Expr]
  for p in act: (if not p.used: (p.used = true; last.add p.e))
  if last.len > 0: result = s.filter(result, last, parent, level, c, "")
  discard n0

proc filter(s: Sess, r: Rel, preds: seq[Expr], parent: Scope, level: int, c0: Ctx, label: string): Rel =
  let c = if c0 == nil: newCtx(s) else: c0
  let sc = Scope(cols: r.cols, parent: parent, level: level)
  result = relOf(r.cols)
  let res = result
  s.stat("filter" & label & $(if preds.len > 0: preds[0].pos else: 0), "Filter", label):
    var fs: seq[Fn]
    for p in preds: fs.add s.compile(p, sc).f
    let dop = (if sures(preds): s.degre(r.rows.len) else: 1)
    var fait = 0
    if dop > 1:
      var sorties = newSeq[Rows](nbMorceaux(dop, r.rows.len))
      let ps = addr sorties
      fait = s.repartirLignes(c, dop, r.rows.len, proc(w: Ouvrier, m, a, b: int) =
        let v = r.rows.share
        var o: Rows
        for i in a ..< b:
          w.verifier
          let x = v.at(i)
          w.c.cur[level] = x
          var ok = true
          for f in fs: (if not f(w.c).isTrue: (ok = false; break))
          if ok: o.add x[]
        ps[][m] = o)
      if fait > 0: (res.rows = s.reunir(sorties, fait); (if n != nil: n.par = max(n.par, fait)))
    if s.dry == 0 and fait == 0:
      for i in 0 ..< r.rows.len:
        s.check
        c.cur[level] = r.rows.at(i)
        var ok = true
        for f in fs: (if not f(c).isTrue: (ok = false; break))
        if ok: res.rows.add r.rows[i]
    if n != nil:
      n.read += r.rows.len; n.outp += res.rows.len; n.kept += r.rows.len - res.rows.len
      var pt: seq[string]
      for p in preds: pt.add short(p.text)
      n.detail = pt.join(" AND ")

# ---- agrégats ----
type
  Acc = object
    n: int
    i: int64
    f, f2: float
    d: Dec
    v: Value
    ou: int                     ## MIN, MAX sur plusieurs cœurs : rang de la ligne retenue
    set: HashSet[VKey]
    strs: seq[tuple[k: Row, s: ref string]]
    ov: Rows                    ## valeurs DISTINCT qui n'ont pas tenu en mémoire
  AggDef = ref object
    e: Expr
    k: string
    f: Fn
    o: Oper
    t, rt: SqlType
    ord: seq[Fn]
    sep: string
proc aggType(fn: string, t: SqlType): SqlType =
  case fn
  of "COUNT", "GROUPING", "GROUPING_ID", "CHECKSUM_AGG": ty(tInt)
  of "COUNT_BIG", "APPROX_COUNT_DISTINCT": ty(tBig)
  of "SUM", "AVG":
    if t.id in {tTiny, tSmall, tInt, tBit, tNull}: ty(tInt)
    elif t.id == tBig: t
    elif t.id == tDec: ty(tDec, 0, 38, (if fn == "SUM": t.scale else: max(t.scale, 6)))
    elif t.id in {tMoney, tSmallMoney}: ty(tMoney)
    elif t.id in {tReal, tFloat}: ty(tFloat)
    else: raise err(8117, "Operand data type " & t.baseName & " is invalid for " & fn.toLowerAscii & " operator.")
  of "MIN", "MAX": t
  of "STRING_AGG": (if t.id in NStrs: ty(tNVarchar, (if t.len < 0: -1 else: 4000)) else: ty(tVarchar, (if t.len < 0: -1 else: 8000)))
  else: ty(tFloat)
var accMem {.threadvar.}: int            ## mémoire des ensembles DISTINCT de l'agrégat en cours
var accLim {.threadvar.}: int            ## sa limite ; 0 = aucune
proc accAdd(a: var Acc, d: AggDef, v: Value, c: Ctx, uniq = false) =
  if v.isNull: return
  if d.e.dist and not uniq and d.e.s notin ["MIN", "MAX"]:
    if a.set.len == 0: a.set = initHashSet[VKey](4)
    if accLim > 0 and accMem > accLim:
      if VKey(v: v) notin a.set: a.ov.add @[v]
      return
    if a.set.containsOrIncl(VKey(v: v)): return
    accMem += 48 + (if v.kind in {vStr, vBin}: v.s[].len + 24 else: 0)
  inc a.n
  case d.e.s
  of "SUM", "AVG", "STDEV", "STDEVP", "VAR", "VARP":
    if d.e.s[0] in {'S', 'A'} and d.e.s[1] in {'U', 'V'}:
      case v.kind
      of vInt:
        let r = a.i +% v.i
        if ((a.i xor r) and (v.i xor r)) < 0: ovf(ty(tBig))
        a.i = r
      of vFloat: a.f += v.f
      of vDec: a.d = (if a.d == nil: v.d else: addDec(a.d, v.d))
      else: discard
    else:
      let x = convertTo(v, d.t, ty(tFloat)).f
      let dl = x - a.f
      a.f += dl / a.n.float; a.f2 += dl * (x - a.f)
  of "MIN": (if a.v.isNull or compare(v, a.v) < 0: a.v = v)
  of "MAX": (if a.v.isNull or compare(v, a.v) > 0: a.v = v)
  of "STRING_AGG":
    var k: Row
    for f in d.ord: k.add f(c)
    a.strs.add (k, v.s)
  of "CHECKSUM_AGG": a.i = a.i xor v.i
  else: discard
proc accFlush(a: var Acc, d: AggDef, c: Ctx) =
  ## valeurs distinctes débordées : dédoublonnées partition par partition
  if a.ov.len == 0: return
  a.set = initHashSet[VKey](4)
  let np = max(1, a.ov.bytes * 2 div max(1, accLim) + 1)
  var ps = newSeq[Rows](np)
  for i in 0 ..< a.ov.len:
    var r = a.ov.take(i)
    ps[int((cast[uint64](hashV(r[0])) * 0x9E3779B97F4A7C15'u64 shr 9) mod np.uint64)].add r
  a.ov = nil
  for p in ps.mitems:
    var seen = initHashSet[VKey](64)
    for i in 0 ..< p.len: (let v = p[i][0]; (if not seen.containsOrIncl(VKey(v: v)): a.accAdd(d, v, c, true)))
    p = nil
proc accEnd(a: var Acc, d: AggDef): Value =
  case d.e.s
  of "COUNT", "COUNT_BIG", "APPROX_COUNT_DISTINCT": return iv(a.n)
  of "SUM":
    if a.n == 0: return Null
    if d.rt.id == tFloat: return fv(a.f)
    if d.rt.id in Decs: return dv(a.d.rescale(d.rt.scale))
    if d.rt.id == tInt and (a.i > 2147483647 or a.i < -2147483648): ovf(ty(tInt))
    return iv(a.i)
  of "AVG":
    if a.n == 0: return Null
    if d.rt.id == tFloat: return fv(a.f / a.n.float)
    if d.rt.id in Decs: return dv(divDec(a.d, decOf(a.n), d.rt.scale))
    return iv(a.i div a.n)
  of "MIN", "MAX": return a.v
  of "STDEV", "VAR": (if a.n < 2: return Null); (let r = a.f2 / float(a.n - 1); return fv(if d.e.s == "VAR": r else: sqrt(r)))
  of "STDEVP", "VARP": (if a.n < 1: return Null); (let r = a.f2 / float(a.n); return fv(if d.e.s == "VARP": r else: sqrt(r)))
  of "STRING_AGG":
    if a.strs.len == 0: return Null
    if d.ord.len > 0:
      let o = d.e.ord
      a.strs.sort(proc(x, y: tuple[k: Row, s: ref string]): int =
        for i in 0 ..< o.len:
          result = compare(x.k[i], y.k[i])
          if result != 0: return (if o[i].desc: -result else: result))
    var r = ""
    for i, x in a.strs: (if i > 0: r.add d.sep); r.add x.s[]
    if d.rt.len > 0 and r.len > d.rt.len and charLen(r) * (if d.rt.id == tNVarchar: 2 else: 1) > 8000: raise err(9829, "STRING_AGG aggregation result exceeded the limit of 8000 bytes. Use LOB types to avoid result truncation.")
    return sv(r)
  of "CHECKSUM_AGG": return iv(a.i)
  else: return Null

proc findAggs(e: Expr, acc: var seq[Expr]) =
  var r: seq[Expr]
  walk(e, proc(x: Expr): bool = (if x.isAgg: (r.add x; false) else: true))
  acc.add r
proc findWins(e: Expr, acc: var seq[Expr]) =
  var r: seq[Expr]
  walk(e, proc(x: Expr): bool = (if x.k == ekFunc and x.over != nil: r.add x); true)
  acc.add r

proc mkAgg(s: Sess, e: Expr, sc: Scope): AggDef =
  result = AggDef(e: e)
  let star = e.a.len == 0 or e.a[0].k == ekStar
  var ce0: CE
  if star: result.f = (proc(c: Ctx): Value = iv(1)); result.t = ty(tInt)
  else:
    var ce = s.compile(e.a[0], sc)
    if e.s == "STRING_AGG":
      if ce.t.id notin Strs: ce = s.castCE(ce, ty(tNVarchar, 4000))
      result.sep = s.compile(e.a[1], sc).f(newCtx(s)).s[]
      for o in e.ord: result.ord.add s.compile(o.e, sc).f
    if ce.t.id == tBit and e.s in ["SUM", "AVG"]: raise err(8117, "Operand data type bit is invalid for " & e.s.toLowerAscii & " operator.")
    result.f = ce.f; result.t = ce.t; ce0 = ce
  result.rt = aggType(e.s, result.t)
  if not star: result.o = oper(ce0) else: result.o = Oper(f: result.f)

proc lecteur(keys: seq[CE], on: seq[bool]): Cles =
  ## une clé absente de l'ensemble de regroupement en cours vaut NULL
  var o: seq[Oper]
  for j, k in keys: o.add (if on[j]: oper(k) else: Oper(k: 2, v: Null))
  cles(o)
type Groupes = ref object
  idx: RIx
  ks: seq[Row]
  accs: seq[seq[Acc]]
  prem: seq[int]              ## rang de la première ligne du groupe
  mem: int
proc agregerEnsemble(s: Sess, src: Rows, c: Ctx, level: int, keys: seq[CE], defs: seq[AggDef], on: seq[bool], one: bool, work: int, res: Rel,
    finir: proc(k: var Row, a: var seq[Acc])): int =
  ## chaque fil agrège ses morceaux ; les groupes sont ensuite réunis, dans l'ordre de leur première ligne
  let dop = s.degre(src.len)
  if dop < 2: return 0
  var gs = newSeq[Groupes](dop)
  var sens: seq[int]
  var ops: seq[Oper]
  for d in defs:
    ops.add d.o
    sens.add (if d.f == nil: 0 elif d.e.s == "MAX": 1 elif d.e.s == "MIN": -1 elif d.e.s notin ["COUNT", "COUNT_BIG"]: 4 elif d.o.k == 0 and (d.e.a.len == 0 or d.e.a[0].k == ekStar): 2 else: 3)
  let pg = addr gs
  result = s.repartirLignes(c, dop, src.len, proc(w: Ouvrier, m, a, b: int) =
    if pg[][w.k] == nil: pg[][w.k] = Groupes(idx: initRIx())
    let g = pg[][w.k]
    if one and g.ks.len == 0: (g.ks.add newSeq[Value](keys.len); g.accs.add newSeq[Acc](defs.len); g.prem.add a)
    let v = src.share
    let n0 = g.ks.len
    var kc = lecteur(keys, on)
    var vt: Value
    for i in a ..< b:
      w.verifier
      w.c.cur[level] = v.at(i)
      var gi = 0
      if not one:
        gi = g.idx.lookup(kc.lire(w.c), q, kc.egales(g.ks[q]))
        if gi < 0:
          var k = kc.copie
          gi = g.ks.len
          g.mem += k.rowCost + defs.len * sizeof(Acc) + 64
          g.ks.add move k; g.accs.add newSeq[Acc](defs.len); g.prem.add i
          if work > 0 and g.mem > work div dop: abandonner()       # trop de groupes : le traitement par partitions s'en charge
      let ac = addr g.accs[gi]
      for j in 0 ..< sens.len:
        let x = addr ac[][j]
        case sens[j]
        of 0: discard                         # GROUPING
        of 1, -1:                             # MAX, MIN : la première des valeurs égales l'emporte
          let y = ops[j].lire(w.c, vt)
          if y.kind != vNull:
            if x.n == 0 or compare(y[], x.v) * sens[j] > 0: (x.v = y[]; x.ou = i)
            inc x.n
        of 2: inc x.n                         # COUNT(*)
        of 3: (if ops[j].lire(w.c, vt).kind != vNull: inc x.n)
        else: (let d {.cursor.} = defs[j]; x[].accAdd(d, ops[j].lire(w.c, vt)[], w.c))
    if m < dop and g.ks.len - n0 > (b - a) div 2 and b - a > 256: abandonner()     # presque autant de groupes que de lignes : rien à gagner
    )
  if result == 0: return
  var g: Groupes
  try:
    for x in gs:
      if x == nil: continue
      if g == nil: (g = x; continue)
      for i in 0 ..< x.ks.len:
        var gi = 0
        if not one:
          gi = g.idx.lookup(hashRow(x.ks[i]), q, eqRow(g.ks[q], x.ks[i]))
          if gi < 0:
            g.ks.add move x.ks[i]; g.accs.add move x.accs[i]; g.prem.add x.prem[i]
            continue
        if x.prem[i] < g.prem[gi]: (g.prem[gi] = x.prem[i]; g.ks[gi] = move x.ks[i])
        for j, d in defs:
          let (p, y) = (addr g.accs[gi][j], addr x.accs[i][j])
          if y.n == 0: continue
          case d.e.s
          of "MIN", "MAX":
            let z = (if p.v.isNull: (if d.e.s == "MIN": -1 else: 1) else: compare(y.v, p.v))
            if (if d.e.s == "MIN": z < 0 else: z > 0) or z == 0 and y.ou < p.ou: (p.v = y.v; p.ou = y.ou)
          of "CHECKSUM_AGG": p.i = p.i xor y.i
          of "SUM", "AVG":
            let r = p.i +% y.i
            if ((p.i xor r) and (y.i xor r)) < 0: return 0
            p.i = r
            if y.d != nil: p.d = (if p.d == nil: y.d else: addDec(p.d, y.d))
          else: discard
          p.n += y.n
  except SqlErr: return 0
  if g == nil: return 0
  var ordre = newSeq[int32](g.ks.len)
  for i in 0 ..< ordre.len: ordre[i] = i.int32
  ordre.sort(proc(a, b: int32): int = cmp(g.prem[a], g.prem[b]))
  for i in ordre: finir(g.ks[i], g.accs[i])

proc groupBy(s: Sess, q: Select, r: Rel, aggs: seq[Expr], sc: Scope, c: Ctx, level: int): tuple[r: Rel, sc: Scope] =
  let g = Scope(parent: sc.parent, level: level, grouped: true, base: sc, slots: initTable[string, tuple[i: int, t: SqlType]]())
  var keys: seq[CE]
  var kcan: seq[string]
  for e in q.group:
    if e.k == ekLit: raise err(164, "Each GROUP BY expression must contain at least one column that is not an outer reference.")
    let cn = s.canon(e, sc)
    keys.add s.compile(e, sc); kcan.add cn
    g.slots[cn] = (keys.len - 1, keys[^1].t)
  var defs: seq[AggDef]
  for e in aggs:
    let cn = s.canon(e, sc)
    if cn in g.slots: continue
    let d = if e.s in ["GROUPING", "GROUPING_ID"]: AggDef(e: e, rt: ty(tInt)) else: s.mkAgg(e, sc)
    d.k = cn
    g.slots[cn] = (keys.len + defs.len, d.rt)
    defs.add d
  let res = Rel()
  let work = workMem()
  var spilt = 0
  # sur plusieurs cœurs : seulement les agrégats dont les morceaux se réunissent sans changer le moindre chiffre
  let fusible = q.group.sures and defs.allIt(not it.e.dist and (it.e.a.len == 1 and it.e.a[0].k == ekStar or it.e.a.sures) and
    (it.e.s in ["COUNT", "COUNT_BIG", "MIN", "MAX", "CHECKSUM_AGG", "GROUPING", "GROUPING_ID"] or it.e.s in ["SUM", "AVG"] and it.t.id in Ints + Decs))
  s.stat("agg" & $q.pos, (if keys.len == 0: "Stream Aggregate" else: "Hash Match (Aggregate)"), ""):
    var sets = q.groupSets
    if sets.len == 0: sets = @[q.group]
    for st in sets:
      var on = newSeq[bool](keys.len)
      for e in st: (let k = kcan.find(s.canon(e, sc)); (if k >= 0: on[k] = true))
      let one = st.len == 0
      let last = st == sets[^1]
      proc finir(k: var Row, a: var seq[Acc]) =
        ## valeurs finales d'un groupe
        var o = move k
        for j, d in defs:
          if d.e.s == "GROUPING": o.add iv(int(not on[kcan.find(s.canon(d.e.a[0], sc))]))
          elif d.e.s == "GROUPING_ID":
            var m = 0
            for x in d.e.a: m = m * 2 + int(not on[kcan.find(s.canon(x, sc))])
            o.add iv(m)
          else: (a[j].accFlush(d, c); o.add a[j].accEnd(d))
        a = @[]
        res.rows.add move o
      proc run(src: Rows, depth: int) =
        ## les groupes nouveaux qui ne tiennent plus en mémoire partent dans des partitions, traitées ensuite
        const NP = 16
        var idx = initRIx()
        var ks: seq[Row]
        var accs: seq[seq[Acc]]
        var mem = 0
        var parts: seq[Rows]
        var kc = lecteur(keys, on)
        var vt: Value
        let (m0, l0) = (accMem, accLim)
        accMem = 0; accLim = (if one: work else: work div 2)
        if one and depth == 0: ks.add newSeq[Value](keys.len); accs.add newSeq[Acc](defs.len)
        for i in 0 ..< src.len:
          s.check
          c.cur[level] = src.at(i)
          var gi = 0
          if not one:
            let h = kc.lire(c)
            if work > 0 and mem + accMem > work and depth < 5:
              gi = idx.find(h, q, kc.egales(ks[q]))
              if gi < 0:
                if parts.len == 0: (parts = newSeq[Rows](NP); spilt += NP)
                parts[int((cast[uint64](h) * 0x9E3779B97F4A7C15'u64 shr (7 + depth * 9)) mod NP)].add src.at(i)[]
                if last or depth > 0: src.done(i)
                continue
            else:
              gi = idx.lookup(h, q, kc.egales(ks[q]))
              if gi < 0:
                var k = kc.copie
                gi = ks.len; mem += k.rowCost + defs.len * sizeof(Acc) + 64; ks.add move k; accs.add newSeq[Acc](defs.len)
          let ac = addr accs[gi]
          for j in 0 ..< defs.len:
            let d {.cursor.} = defs[j]
            if d.f != nil: ac[][j].accAdd(d, d.o.lire(c, vt)[], c)
          if last or depth > 0: src.done(i)
        for gi in 0 ..< ks.len: finir(ks[gi], accs[gi])
        accMem = m0; accLim = l0
        ks = @[]; accs = @[]; idx = initRIx()
        for p in parts.mitems: (let x = p; p = nil; (if x.len > 0: run(x, depth + 1)))
      if s.dry == 0:
        let k = (if fusible: s.agregerEnsemble(r.rows, c, level, keys, defs, on, one, work, res, finir) else: 0)
        if k == 0: run(r.rows, 0)
        elif n != nil: n.par = max(n.par, k)
        if k > 1 and last: s.liberer(r.rows, k)
    if n != nil:
      n.read += r.rows.len; n.outp += res.rows.len
      var gt, at: seq[string]
      for e in q.group: gt.add short(e.text, 50)
      for d in defs: at.add short(d.e.text, 60)
      n.detail = (if gt.len > 0: "GROUP BY " & gt.join(", ") & " ; " else: "") & at.join(", ") & (if spilt > 0: " ; " & $spilt & " partitions sur disque" else: "")
      for d in defs: (if d.e.dist and d.e.s.startsWith("COUNT") and r.rows.len > 100_000: (let tip = "DISTINCT|" & short(d.e.text, 60) & "|" & $r.rows.len & "|" & $res.rows.len; (if tip notin n.tips: n.tips.add tip)))
  (res, g)

# ---- fenêtres ----
proc windows(s: Sess, wins: seq[Expr], r: Rel, sc: Scope, c: Ctx, level: int) =
  let cnt = r.rows.len
  let base = (if cnt > 0: r.rows[0].len else: (if sc.grouped: sc.slots.len else: r.cols.len))
  var k = 0
  var now = "?"                 ## ordre actuel des lignes
  var keys: Rows                ## clés de partition puis de tri, dans le même ordre
  for e in wins:
    let cn = s.canon(e, sc)
    if cn in sc.slots: continue
    let ov = e.over
    s.stat("win" & $e.pos, "Window Aggregate", ""):
      var gk = ""
      for p in ov.part: gk.add s.canon(p, sc) & ","
      gk.add "|"
      for o in ov.ord: gk.add s.canon(o.e, sc) & $o.desc
      let np = ov.part.len
      let nk = np + ov.ord.len
      if gk != now:
        var fs: seq[Fn]
        var desc: seq[bool]
        for p in ov.part: (fs.add s.compile(p, sc).f; desc.add false)
        for o in ov.ord: (fs.add s.compile(o.e, sc).f; desc.add o.desc)
        keys = newRows()
        var fait = 0
        let dop = (if sures(ov.part) and ov.ord.allIt(it.e.sure): s.degre(cnt) else: 1)
        if dop > 1:
          var sorties = newSeq[Rows](nbMorceaux(dop, cnt))
          let ps = addr sorties
          fait = s.repartirLignes(c, dop, cnt, proc(w: Ouvrier, m, a, b: int) =
            let v = r.rows.share
            var o: Rows
            for i in a ..< b:
              w.verifier
              w.c.cur[level] = v.at(i)
              var x = newSeqOfCap[Value](nk)
              for f in fs: x.add f(w.c)
              o.add move x
            ps[][m] = o)
          if fait > 0: (keys = s.reunir(sorties, fait); (if n != nil: n.par = max(n.par, fait)))
        for i in (if fait > 0: cnt else: 0) ..< cnt:
          s.check
          c.cur[level] = r.rows.at(i)
          var x = newSeqOfCap[Value](nk)
          for f in fs: x.add f(c)
          keys.add x
        if nk > 0: sortRows(r.rows, keys, desc, workMem(), tri = s.trieur)
        now = gk
      proc eqK(i, j, a, b: int): bool =
        let (x, y) = (keys.at(i), keys.at(j))
        for q in a ..< b: (if not eqV(x[][q], y[][q]): return false)
        true
      proc eqO(i, j: int): bool = eqK(i, j, np, nk)
      var vals = newSeq[Value](cnt)
      var rt = ty(tBig)
      var af: CE
      var af2, af3: Fn
      var d: AggDef
      let fn = e.s
      if fn in ["ROW_NUMBER", "RANK", "DENSE_RANK", "NTILE", "LAG", "LEAD", "PERCENT_RANK", "CUME_DIST"] and ov.ord.len == 0: raise err(4112, "The function '" & fn & "' must have an OVER clause with ORDER BY.")
      case fn
      of "ROW_NUMBER", "RANK", "DENSE_RANK": discard
      of "NTILE": af = s.compile(e.a[0], sc)
      of "PERCENT_RANK", "CUME_DIST": rt = ty(tFloat)
      of "LAG", "LEAD", "FIRST_VALUE", "LAST_VALUE":
        af = s.compile(e.a[0], sc); rt = af.t
        if e.a.len > 1: af2 = s.compile(e.a[1], sc).f
        if e.a.len > 2: af3 = s.toT(s.compile(e.a[2], sc), rt).f
      of "PERCENTILE_CONT", "PERCENTILE_DISC": rt = ty(tFloat); af = s.compile(e.a[0], sc); af2 = s.toT(s.compile(e.ord[0].e, sc), ty(tFloat)).f
      else:
        if fn notin AggNames: raise err(195, "'" & fn & "' is not a recognized function name.", 15)
        d = s.mkAgg(e, sc); rt = d.rt
      var a = 0
      while a < cnt:
        s.check
        var b = a + 1
        while b < cnt and eqK(a, b, 0, np): inc b
        let m = b - a
        case fn
        of "ROW_NUMBER": (for i in a ..< b: vals[i] = iv(i - a + 1))
        of "RANK", "DENSE_RANK", "PERCENT_RANK", "CUME_DIST":
          var i = a
          var dr = 0
          while i < b:
            var j = i + 1
            while j < b and eqO(i, j): inc j
            inc dr
            for q in i ..< j:
              vals[q] = (case fn
                of "RANK": iv(i - a + 1)
                of "DENSE_RANK": iv(dr)
                of "PERCENT_RANK": fv(if m == 1: 0.0 else: (i - a).float / (m - 1).float)
                else: fv((j - a).float / m.float))
            i = j
        of "NTILE":
          let nt = af.f(c).i.int
          let (sz, ex) = (m div nt, m mod nt)
          for i in 0 ..< m: vals[a + i] = iv(if i < ex * (sz + 1): i div (sz + 1) + 1 else: ex + (i - ex * (sz + 1)) div max(sz, 1) + 1)
        of "LAG", "LEAD":
          for i in a ..< b:
            c.cur[level] = r.rows.at(i)
            let off = if af2 == nil: 1 else: af2(c).i.int
            let j = if fn == "LAG": i - off else: i + off
            let df = if af3 == nil: Null else: af3(c)
            if j >= a and j < b: (c.cur[level] = r.rows.at(j); vals[i] = af.f(c)) else: vals[i] = df
        of "PERCENTILE_CONT", "PERCENTILE_DISC":
          var xs: seq[float]
          for i in a ..< b: (c.cur[level] = r.rows.at(i); let v = af2(c); (if not v.isNull: xs.add v.f))
          xs.sort; (if e.ord[0].desc: xs.reverse)
          let p = convertTo(af.f(c), af.t, ty(tFloat)).f
          var res = Null
          if xs.len > 0:
            if fn == "PERCENTILE_DISC": res = fv(xs[max(0, int(ceil(p * xs.len.float)) - 1)])
            else: (let x = p * (xs.len - 1).float; let lo = int(floor(x)); let hi = min(lo + 1, xs.high); res = fv(xs[lo] + (xs[hi] - xs[lo]) * (x - lo.float)))
          for i in a ..< b: vals[i] = res
        else:
          # cadre : défaut = début de partition -> dernier pair ; sans ORDER BY = toute la partition
          proc bnd(b0: tuple[k: char, n: Expr], i: int, start: bool): int =
            case b0.k
            of 'U': a
            of 'V': b - 1
            of 'P': i - s.compile(b0.n, sc).f(c).i.int
            of 'F': i + s.compile(b0.n, sc).f(c).i.int
            else:
              if ov.rows: i
              elif start: (var j = i; (while j > a and eqO(j - 1, i): dec j); j)
              else: (var j = i; (while j + 1 < b and eqO(j + 1, i): inc j); j)
          let fa = if ov.hasFrame: ov.a else: ('U', Expr(nil))
          let fb = if ov.hasFrame: ov.b elif ov.ord.len > 0: ('C', Expr(nil)) else: ('V', Expr(nil))
          let bal = fn in ["FIRST_VALUE", "LAST_VALUE"]
          if fa[0] == 'U' and not bal and fb[0] in {'C', 'V'}:
            var acc: Acc
            var i = a
            while i < b:
              let e1 = bnd(fb, i, false)
              for q in i .. e1: (c.cur[level] = r.rows.at(q); acc.accAdd(d, d.f(c), c))
              let v = acc.accEnd(d)
              for q in i .. e1: vals[q] = v
              i = e1 + 1
          else:
            for i in a ..< b:
              let (p, q) = (max(a, bnd(fa, i, true)), min(b - 1, bnd(fb, i, false)))
              if bal:
                if p <= q: (c.cur[level] = r.rows.at(if fn == "FIRST_VALUE": p else: q); vals[i] = af.f(c))
              else:
                var acc: Acc
                for j in p .. q: (c.cur[level] = r.rows.at(j); acc.accAdd(d, d.f(c), c))
                vals[i] = acc.accEnd(d)
        a = b
      var o = newRows()
      for i in 0 ..< cnt: (var x = r.rows.take(i); x.add vals[i]; o.add x)
      r.rows = o
      sc.slots[cn] = (base + k, rt)
      inc k
      if n != nil: n.read += cnt; n.outp += cnt; n.detail = short(e.text)

# ---- FOR XML / FOR JSON ----
proc xmlVal(v: Value, t: SqlType): string =
  if v.kind == vFloat: formatFloat(v.f, ffScientific, 15) elif v.kind == vDT: dtStyle(v.i, t.id, t.scale, (if t.id == tDate: 23 else: 126), 0) else: toStr(v, t)
proc forXml(q: Select, r: Rel): string =
  let elems = q.forMode == "PATH" or "ELEMENTS" in q.forOpts
  let rn = if q.forMode == "PATH" and q.forElem == "" and '\'' in q.src[][q.pos ..< q.fin].split("PATH")[^1].split("path")[^1]: "" elif q.forElem != "": q.forElem elif q.forMode == "AUTO" and r.cols.len > 0 and r.cols[0].alias != "": r.cols[0].alias else: "row"
  for x in r.rows:
    var at, bd = ""
    var open: seq[string]
    for i, cc in r.cols:
      if x[i].isNull: continue
      let v = if cc.typ.id == tXml: x[i].s[] else: xesc(xmlVal(x[i], cc.typ))
      if cc.name.startsWith("@"): at.add " " & cc.name[1..^1] & "=\"" & v.replace("\"", "&quot;") & "\""
      elif cc.name == "" or cc.name in ["*", "text()", "data()"]:
        if cc.name == "data()" and bd != "": bd.add " "
        bd.add v
      elif elems:
        let p = cc.name.split('/')
        var k = 0
        while k < open.len and k < p.len - 1 and open[k] == p[k]: inc k
        while open.len > k: bd.add "</" & open.pop & ">"
        while open.len < p.len - 1: open.add p[open.len]; bd.add "<" & open[^1] & ">"
        if p[^1] == "text()": bd.add v
        elif p[^1].startsWith("@"):
          let z = bd.rfind('>'); bd.insert(" " & p[^1][1..^1] & "=\"" & v & "\"", z)
        else: bd.add "<" & p[^1] & ">" & v & "</" & p[^1] & ">"
      else: at.add " " & cc.name & "=\"" & v.replace("\"", "&quot;") & "\""
    while open.len > 0: bd.add "</" & open.pop & ">"
    if rn == "": result.add bd
    elif bd == "": result.add "<" & rn & at & "/>"
    else: result.add "<" & rn & at & ">" & bd & "</" & rn & ">"
  if "ROOT" in q.forOpts: result = "<" & q.forRoot & ">" & result & "</" & q.forRoot & ">"
proc forJson(q: Select, r: Rel, isJ: seq[bool]): string =
  proc val(v: Value, t: SqlType, j: bool): string =
    if v.isNull: "null"
    elif j: v.s[]
    elif t.id == tBit: (if v.i != 0: "true" else: "false")
    elif t.id in {tFloat, tReal}: formatFloat(v.f, ffScientific, 15)
    elif t.id in Nums: toStr(v, t, 2)
    elif v.kind == vDT: "\"" & xmlVal(v, t) & "\""
    else: "\"" & jstr(toStr(v, t)) & "\""
  var parts: seq[string]
  for x in r.rows:
    var o = "{"
    var open: seq[string]
    for i, cc in r.cols:
      if x[i].isNull and "INCLUDE_NULL_VALUES" notin q.forOpts: continue
      if cc.name == "": raise err(13605, "Column expressions and data sources without names or aliases cannot be formatted as JSON text using FOR JSON clause. Add alias to the unnamed column or table.")
      let p = cc.name.split('.')
      var k = 0
      while k < open.len and k < p.len - 1 and open[k] == p[k]: inc k
      while open.len > k: o.add "}"; discard open.pop
      if o[^1] != '{': o.add ","
      while open.len < p.len - 1: open.add p[open.len]; o.add "\"" & jstr(open[^1]) & "\":{"
      o.add "\"" & jstr(p[^1]) & "\":" & val(x[i], cc.typ, isJ[i])
    for _ in open: o.add "}"
    parts.add o & "}"
  result = parts.join(",")
  if "WITHOUT_ARRAY_WRAPPER" notin q.forOpts: result = "[" & result & "]"
  if "ROOT" in q.forOpts: result = "{\"" & q.forRoot & "\":" & result & "}"

proc describe(s: Sess, q: Select, sc: Scope): seq[RCol] =
  inc s.dry
  let st = s.statsOn
  s.statsOn = false
  try: s.execSelect(q, sc, newCtx(s)).cols
  finally: dec s.dry; s.statsOn = st

proc sortBy(s: Sess, rows, keys: var Rows, ord: seq[OrdItem], lim = high(int)): int {.discardable.} =
  ## les lignes et leurs clés sont réordonnées ; renvoie le nombre de suites passées par le disque
  var d: seq[bool]
  for o in ord: d.add o.desc
  sortRows(rows, keys, d, workMem(), lim, s.trieur)
proc topOf(s: Sess, q: Select, parent: Scope): int =
  ## nombre de lignes utiles après le tri, s'il est connu d'avance
  result = high(int)
  if q.ties or q.percent or s.dry > 0: return
  if q.top != nil: (let v = s.compile(q.top, parent).f(newCtx(s)); (if not v.isNull: result = max(0, convertTo(v, ty(tNull), ty(tBig)).i.int)))
  elif q.offset != nil and q.fetch != nil: result = max(0, s.compile(q.offset, nil).f(newCtx(s)).i.int + s.compile(q.fetch, nil).f(newCtx(s)).i.int)
proc distinctRows(s: Sess, rows, keys: var Rows, depth = 0): int {.discardable.} =
  ## dédoublonne ; au-delà de la mémoire de travail, les lignes jamais vues sont réparties sur disque puis reprises
  let work = workMem()
  let (r, k) = (rows, keys)
  let wk = k.len > 0
  var o, p = newRows()
  var seen = initRIx()
  let fits = work == 0 or r.bytes <= work
  var loc: seq[Row]
  var mem = 0
  var pr, pk: seq[Rows]
  for i in 0 ..< r.len:
    s.check
    let x = r.at(i)
    let h = hashRow(x[])
    var add = false
    if fits: add = seen.lookup(h, q, eqRow(o.at(q)[], x[])) < 0
    elif mem < work or depth >= 5:
      add = seen.lookup(h, q, eqRow(loc[q], x[])) < 0
      if add: (loc.add x[]; mem += x[].rowCost + 24)
    elif seen.find(h, q, eqRow(loc[q], x[])) < 0:
      if pr.len == 0: (pr = newSeq[Rows](16); pk = newSeq[Rows](16); result += 16)
      let j = int((cast[uint64](h) * 0x9E3779B97F4A7C15'u64 shr (7 + depth * 9)) mod 16)
      pr[j].add x[]
      if wk: pk[j].add k.at(i)[]
    if add:
      o.add x[]
      if wk: p.add k.at(i)[]
    r.done(i)
    if wk: k.done(i)
  loc = @[]; seen = initRIx()
  for j in 0 ..< pr.len:
    if pr[j].len == 0: continue
    var (a, b) = (move pr[j], move pk[j])
    result += s.distinctRows(a, b, depth + 1)
    o.add a
    if wk: p.add b
  rows = o; keys = (if wk: p else: nil)
proc setOp(s: Sess, op: string, a, b: Rows, res: var Rows, depth = 0): int {.discardable.} =
  ## UNION, EXCEPT, INTERSECT ; a et b sont consommés
  let work = workMem()
  if work > 0 and a.bytes + b.bytes > work and depth < 4:
    let np = clamp((a.bytes + b.bytes) * 3 div (2 * work) + 1, 2, 64)
    proc split(x: Rows): seq[Rows] =
      result = newSeq[Rows](np)
      for i in 0 ..< x.len: (s.check; let j = int((cast[uint64](hashRow(x[i])) * 0x9E3779B97F4A7C15'u64 shr (7 + depth * 11)) mod np.uint64); result[j].add x.take(i))
    var (pa, pb) = (split(a), split(b))
    result = np
    for j in 0 ..< np: (result += s.setOp(op, pa[j], pb[j], res, depth + 1); pa[j] = nil; pb[j] = nil)
    return
  let r0 = res.len
  let rr = res
  var sb = initRIx(b.len)
  var seen = initRIx()
  var kb: seq[int32]
  if op != "UNION":
    for i in 0 ..< b.len:
      if sb.lookup(hashRow(b[i]), k, eqRow(b.at(kb[k])[], b.at(i)[])) < 0: kb.add i.int32
  for i in 0 ..< a.len:
    s.check
    let x = a.at(i)
    let h = hashRow(x[])
    if op != "UNION":
      let there = sb.find(h, k, eqRow(b.at(kb[k])[], x[])) >= 0
      if (op == "EXCEPT") == there: continue
    if seen.lookup(h, k, eqRow(rr.at(r0 + k)[], x[])) < 0: res.add x[]
    a.done(i)
  if op == "UNION":
    for i in 0 ..< b.len:
      if seen.lookup(hashRow(b[i]), k, eqRow(rr.at(r0 + k)[], b.at(i)[])) < 0: res.add b.at(i)[]
      b.done(i)

proc cutRows(s: Sess, q: Select, r: Rel, keys: Rows, sc: Scope) =
  if s.dry > 0: return
  if q.offset != nil:
    let o = s.compile(q.offset, nil).f(newCtx(s)).i.int
    r.rows = r.rows.slice(o)
    if q.fetch != nil: (let f = s.compile(q.fetch, nil).f(newCtx(s)).i.int; (if r.rows.len > f: r.rows.setLen f))
  if q.top != nil:
    let v = s.compile(q.top, sc).f(newCtx(s))
    if v.isNull: raise err(1014, "TOP clause contains an invalid value.")
    var k = (if q.percent: int(ceil(convertTo(v, ty(tNull), ty(tFloat)).f * r.rows.len.float / 100)) else: convertTo(v, ty(tNull), ty(tBig)).i.int)
    if k < 0: raise err(127, "A TOP N or FETCH rowcount value may not be negative.", 15)
    if q.ties and keys.len > 0: (while k > 0 and k < r.rows.len and compareRows(keys[k-1], keys[k]): inc k)
    if r.rows.len > k: r.rows.setLen k
proc compareRows(a, b: Row): bool =
  for i in 0 ..< a.len: (if not eqV(a[i], b[i]): return false)
  true

proc recursive(s: Sess, d: CteDef, c: Ctx) =
  ## CTE récursive : ancre UNION ALL membre récursif
  let q = d.c.sel
  var l = q
  var recs: seq[Select]
  proc refs(q: Select): bool =
    var r = false
    proc go(t: Src) =
      if t == nil: return
      if t.k == tsName and t.parts.len == 1 and ciEq(t.parts[0], d.c.name): r = true
      go(t.l); go(t.r)
      if t.sel != nil and refs(t.sel): r = true
    if q == nil: return false
    for t in q.frm: go(t)
    r or refs(q.l) or refs(q.r)
  while l.setop == "UNION ALL" and refs(l.r): recs.insert(l.r, 0); l = l.l
  if recs.len == 0: return
  let anchor = l
  d.recur = true
  let base = s.execSelect(anchor, d.scope, c)
  let shape = rename(base, d.c.name, d.c.cols, 0)
  var all = Rel(cols: shape.cols, rows: shape.rows.share)
  var cur = shape
  var lim = 100
  let k = d.c.sel.src[].toUpperAscii.find("MAXRECURSION")
  if k >= 0: (var j = k + 12; var x = 0; (while j < d.c.sel.src[].len and d.c.sel.src[][j] notin Digits: inc j); (while j < d.c.sel.src[].len and d.c.sel.src[][j] in Digits: (x = x * 10 + ord(d.c.sel.src[][j]) - 48; inc j)); lim = x)
  var it = 0
  while cur.rows.len > 0 and s.dry == 0:
    inc it
    if lim > 0 and it > lim: raise err(530, "The statement terminated. The maximum recursion " & $lim & " has been exhausted before statement completion.")
    var nx = Rel(cols: shape.cols)
    for q in recs:
      d.rel = Rel(cols: cur.cols, rows: cur.rows.share)
      let r = s.execSelect(q, d.scope, c)
      for x in r.rows:
        var y = x
        for i in 0 ..< y.len: (if not same(r.cols[i].typ, shape.cols[i].typ): y[i] = convertTo(y[i], r.cols[i].typ, shape.cols[i].typ))
        nx.rows.add y
    all.rows.add nx.rows
    cur = nx
  d.rel = all

proc maxdop(o: string): int =
  ## OPTION (MAXDOP n) ; 0 : non précisé
  let m = strutils.splitWhitespace(o)
  let i = m.find("MAXDOP")
  if i >= 0 and i + 1 < m.len: (try: result = max(0, parseInt(m[i + 1])) except ValueError: discard)
proc execSelect*(s: Sess, q: Select, parent: Scope, c: Ctx, top = false): Rel =
  let dop0 = s.dop
  defer: s.dop = dop0
  if q.options != "" and s.dop == 0: s.dop = maxdop(q.options)
  var parent = parent
  if q.ctes.len > 0:
    let base = Scope(level: lvl(parent), parent: parent)
    parent = base
    for x in q.ctes:
      # chaque CTE voit les précédentes et elle-même
      let d = CteDef(c: x, scope: parent)
      let ns = Scope(level: lvl(parent), parent: parent, ctes: {lc(x.name): d}.toTable)
      let self = Scope(level: lvl(parent), parent: parent, ctes: {lc(x.name): d}.toTable)
      if x.sel.setop == "UNION ALL":
        d.scope = self
        s.stat("cte" & lc(x.name), "CTE", x.name): s.recursive(d, c)
      parent = ns
  if q.setop != "":
    let (a, b) = (s.execSelect(q.l, parent, c), s.execSelect(q.r, parent, c))
    if a.cols.len != b.cols.len: raise err(205, "All queries combined using a UNION, INTERSECT or EXCEPT operator must have an equal number of expressions in their target lists.")
    result = relOf(a.cols)
    var rows = newRows()
    var ca, cb: seq[bool]
    for i in 0 ..< a.cols.len:
      let t = common(a.cols[i].typ, b.cols[i].typ)
      result.cols[i].typ = t; result.cols[i].nullable = a.cols[i].nullable or b.cols[i].nullable
      ca.add not same(t, a.cols[i].typ) and a.cols[i].typ.id != tNull; cb.add not same(t, b.cols[i].typ) and b.cols[i].typ.id != tNull
    proc conv(r: Rel, cv: seq[bool], res: Rel) =
      if true in cv:
        var o = newRows()
        for j in 0 ..< r.rows.len:
          var x = r.rows.take(j)
          for i in 0 ..< cv.len: (if cv[i]: x[i] = convertTo(x[i], r.cols[i].typ, res.cols[i].typ))
          o.add x
        r.rows = o
    conv(a, ca, result); conv(b, cb, result)
    let res = result
    s.stat("setop" & q.setop & $q.r.pos, (case q.setop
      of "UNION ALL": "Concatenation"
      of "UNION": "Hash Match (Union)"
      of "EXCEPT": "Hash Match (Left Anti Semi Join)"
      else: "Hash Match (Left Semi Join)"), ""):
      let (na, nb) = (a.rows.len, b.rows.len)
      var np = 0
      if q.setop == "UNION ALL":
        rows = a.rows.share
        if rows == nil: rows = newRows()
        for i in 0 ..< nb: rows.add b.rows.take(i)
      else: np = s.setOp(q.setop, a.rows, b.rows, rows)
      if n != nil: n.read += na + nb; n.outp += rows.len; n.detail = q.setop & (if np > 0: " ; " & $np & " partitions sur disque" else: "")
    res.rows = rows
    if q.ord.len > 0:
      let level = lvl(parent) + 1
      let sc = Scope(cols: result.cols, parent: parent, level: level)
      var fs: seq[Fn]
      for o in q.ord:
        if o.e.k == ekLit and o.e.val.kind == vInt: (let i = o.e.val.i.int - 1; fs.add (proc(i: int): Fn = (proc(c: Ctx): Value = c.cur[level][][i]))(i))
        else: fs.add s.compile((if o.e.k == ekCol: Expr(k: ekCol, parts: @[o.e.parts[^1]]) else: o.e), sc).f
      var ks: Rows
      for i in 0 ..< res.rows.len: (c.cur[level] = res.rows.at(i); var k: Row; (for f in fs: k.add f(c)); ks.add k)
      s.stat("sort", "Sort", ""): s.sortBy(res.rows, ks, q.ord, s.topOf(q, parent))
    s.cutRows(q, result, nil, parent)
    return
  let level = lvl(parent) + 1
  if level >= 23: raise err(191, "Some part of your SQL statement is nested too deeply. Rewrite the query or break it up into smaller queries.")
  let c = if c == nil: newCtx(s) else: c
  # colonnes nécessaires
  var need, after: HashSet[string]
  names(q, need)
  block:
    let q2 = Select(items: q.items, group: q.group, groupSets: q.groupSets, having: q.having, ord: q.ord, top: q.top)
    names(q2, after)
    # count(*) n'exige aucune colonne
    proc onlyCountStar(): bool =
      for i in q.items: (if i.e.k == ekStar: return false)
      true
    if "*" in after and onlyCountStar(): after.excl "*"; need.excl "*"
    if "*" in need:
      var st = false
      for i in q.items: (if i.e.k == ekStar: st = true)
      if not st: discard
  var preds: seq[Pred]
  var ws: seq[Expr]
  conj(q.where, ws)
  for e in ws: preds.add Pred(e: e)
  var u = 0
  var rel: Rel
  if q.frm.len > 0:
    # une table seule, EXISTS, TOP, MIN ou MAX : le parcours s'arrête dès qu'il a assez de lignes
    if s.dry == 0 and q.group.len == 0 and q.groupSets.len == 0 and q.having == nil and not q.isDist and q.frm.len == 1:
      var ags: seq[Expr]
      var fen, nue = false
      for it in q.items:
        findAggs(it.e, ags)
        walk(it.e, proc(x: Expr): bool =
          if x.isAgg: return false
          if x.over != nil: fen = true
          if x.k in {ekCol, ekStar} or x.sel != nil: nue = true
          true)
      if fen: discard
      elif ags.len == 0 and (q.existe or q.top != nil or q.offset != nil):
        let m = (if q.top != nil or q.offset != nil: s.topOf(q, parent) else: 1)
        var os: seq[OrdItem]
        var simple = true
        if not q.existe or q.top != nil:
          for o in q.ord:
            var e = o.e
            if e.k == ekLit and e.val.kind == vInt:
              if e.val.i < 1 or e.val.i > q.items.len or q.items.anyIt(it.e.k == ekStar): (simple = false; break)
              e = q.items[e.val.i.int - 1].e
            elif e.k == ekCol and e.parts.len == 1:
              for it in q.items: (if it.alias != "" and ciEq(it.alias, e.parts[0]): (e = it.e; break))
            if e.k != ekCol: (simple = false; break)
            os.add OrdItem(e: e, desc: o.desc)
        if simple and m < int32.high.int: (s.limite = max(1, m); s.ordre = os)
      elif ags.len == 1 and not nue and q.top == nil and q.offset == nil and ags[0].s in ["MIN", "MAX"] and ags[0].a.len == 1 and ags[0].a[0].k == ekCol:
        s.limite = 1; s.ordre = @[OrdItem(e: ags[0].a[0], desc: ags[0].s == "MAX")]; s.sansNul = true
    rel = s.planGroup(q.frm, preds, parent, level, c, need, after, u)
  else:
    rel = Rel(rows: @[newSeq[Value]()])
    if ws.len > 0: rel = s.filter(rel, ws, parent, level, c, "")
  if s.dry > 0 and q.frm.len > 0: rel.rows = nil
  var sc = Scope(cols: rel.cols, parent: parent, level: level)
  # étoiles
  var items: seq[SelItem]
  for it in q.items:
    if it.e.k != ekStar: items.add it; continue
    let qual = if it.e.parts.len > 0: it.e.parts[^1] else: ""
    var cs: seq[int]
    for i, x in rel.cols: (if not x.hidden and (qual == "" or ciEq(x.alias, qual)): cs.add i)
    if cs.len == 0 and q.frm.len == 0: raise err(263, "Must specify table to select from.")
    if cs.len == 0: raise err(107, "The column prefix '" & qual & "' does not match with a table name or alias name used in the query.", 15)
    cs.sort(proc(a, b: int): int = (result = cmp(rel.cols[a].u, rel.cols[b].u); (if result == 0: result = cmp(rel.cols[a].o, rel.cols[b].o))))
    for i in cs: items.add SelItem(e: Expr(k: ekSlot, slot: i, typ: rel.cols[i].typ), alias: rel.cols[i].name)
  # alias de colonnes dans ORDER BY
  var ords = q.ord
  var ordOut = newSeq[int](ords.len)
  for i in 0 ..< ords.len:
    ordOut[i] = -1
    let e = ords[i].e
    if e.k == ekLit and e.val.kind == vInt:
      if e.val.i < 1 or e.val.i > items.len: raise err(108, "The ORDER BY position number " & $e.val.i & " is out of range of the number of items in the select list.")
      ordOut[i] = e.val.i.int - 1
    elif e.k == ekCol and e.parts.len == 1:
      for j, it in items:
        if it.alias != "" and ciEq(it.alias, e.parts[0]): ordOut[i] = j; break
  var aggs: seq[Expr]
  for it in items: (if it.e.k != ekSlot: findAggs(it.e, aggs))
  findAggs(q.having, aggs)
  for i, o in ords: (if ordOut[i] < 0: findAggs(o.e, aggs))
  if aggs.len > 0 or q.group.len > 0 or q.having != nil or q.groupSets.len > 0:
    if q.groupSets.len > 0:
      for x in items: discard
    (rel, sc) = s.groupBy(q, rel, aggs, sc, c, level)
    if q.having != nil:
      let f = s.compile(q.having, sc).f
      var o: Rows
      s.stat("having" & $q.pos, "Filter", "HAVING"):
        for i in 0 ..< rel.rows.len: (c.cur[level] = rel.rows.at(i); (if f(c).isTrue: o.add rel.rows[i]))
        if n != nil: n.read += rel.rows.len; n.outp += o.len; n.kept += rel.rows.len - o.len; n.detail = short(q.having.text)
      rel = Rel(rows: o)
  var wins: seq[Expr]
  for it in items: (if it.e.k != ekSlot: findWins(it.e, wins))
  for i, o in ords: (if ordOut[i] < 0: findWins(o.e, wins))
  if wins.len > 0:
    let r2 = Rel(cols: rel.cols, rows: rel.rows)
    s.windows(wins, r2, sc, c, level)
    rel = r2
  # projection
  var outs: seq[CE]
  var isJ: seq[bool]
  result = relOf(@[])
  for i, it in items:
    var ce: CE
    var rc = RCol(name: it.alias, u: 0, o: i)
    if it.e.k == ekSlot:
      let sl = it.e.slot
      ce = CE(t: rel.cols[sl].typ, nullable: rel.cols[sl].nullable, f: (proc(sl: int): Fn = (proc(c: Ctx): Value = c.cur[level][][sl]))(sl))
      rc.ident = rel.cols[sl].ident; rc.tbl = rel.cols[sl].tbl
    else:
      ce = s.compile(it.e, sc)
      if it.e.k == ekCol:
        if rc.name == "": rc.name = it.e.parts[^1]
        let r = sc.resolveCol(it.e.parts)
        rc.ident = r.c.ident and r.lvl == level; rc.alias = r.c.alias
    isJ.add it.e.k == ekFunc and it.e.s in ["JSON_QUERY"] or it.e.k == ekSub and it.e.sel.forKind == "JSON" and "WITHOUT_ARRAY_WRAPPER" notin it.e.sel.forOpts
    rc.typ = ce.t; rc.nullable = ce.nullable
    outs.add ce; result.cols.add rc
  # affectations de variables
  if items.len > 0 and items[0].setVar != "":
    var ks: Rows
    if ords.len > 0:
      var fo: seq[Fn]
      for i, o in ords: fo.add (if ordOut[i] >= 0: outs[ordOut[i]].f else: s.compile(o.e, sc).f)
      for i in 0 ..< rel.rows.len: (c.cur[level] = rel.rows.at(i); var k: Row; (for f in fo: k.add f(c)); ks.add k)
      var rr = rel.rows
      s.sortBy(rr, ks, ords, s.topOf(q, parent))
      rel = Rel(cols: rel.cols, rows: rr)
    if q.top != nil or q.offset != nil: s.cutRows(q, rel, nil, parent)
    var fs: seq[Fn]
    var bx: seq[VarBox]
    for i, it in items:
      if it.setVar == "": raise err(141, "A SELECT statement that assigns a value to a variable must not be combined with data-retrieval operations.", 15)
      let b = s.findVar(it.setVar)
      let ce = if it.setOp == "=": outs[i] else: s.arith(it.setOp[0..0], CE(t: b.t, nullable: true, f: (proc(b: VarBox): Fn = (proc(c: Ctx): Value = b.v))(b)), outs[i])
      fs.add s.toT(ce, b.t).f; bx.add b
    if s.dry == 0:
      for i in 0 ..< rel.rows.len:
        c.cur[level] = rel.rows.at(i)
        for j in 0 ..< fs.len: bx[j].v = fs[j](c)
      s.rowcount = rel.rows.len
      if s.node != nil: s.node.outp += rel.rows.len
    result.cols = @[]
    return
  # clés de tri
  var fo: seq[tuple[o: int, f: Fn]]
  for i, o in ords:
    if ordOut[i] < 0:
      let cn = s.canon(o.e, sc)
      for j, it in items: (if it.e.k != ekSlot and s.canon(it.e, sc) == cn: ordOut[i] = j)
    if ordOut[i] < 0:
      if q.isDist: raise err(145, "ORDER BY items must appear in the select list if SELECT DISTINCT is specified.", 15)
      fo.add (-1, s.compile(o.e, sc).f)
    else: fo.add (ordOut[i], nil)
  var limit = rel.rows.len
  if q.top != nil and not q.percent and ords.len == 0 and not q.isDist and s.dry == 0:
    let v = s.compile(q.top, parent).f(newCtx(s))
    if not v.isNull: limit = min(limit, max(0, convertTo(v, ty(tNull), ty(tBig)).i.int))
  var ks: Rows
  let res = result
  s.stat("project" & $q.pos, "Compute Scalar", ""):
    let nd = s.node
    var simple = true
    for it in items: (if it.e.k notin {ekCol, ekSlot, ekLit}: simple = false)
    var fait = 0
    let dop = (if items.allIt(it.e.sure) and ords.allIt(it.e.sure): s.degre(limit) else: 1)
    if dop > 1:
      let nb = nbMorceaux(dop, limit)
      var sorties, cles = newSeq[Rows](nb)
      let (ps, pc) = (addr sorties, addr cles)
      fait = s.repartirLignes(c, dop, limit, proc(w: Ouvrier, m, a, b: int) =
        let v = rel.rows.share
        var r, k: Rows
        for i in a ..< b:
          w.verifier
          w.c.cur[level] = v.at(i)
          var o = newSeqOfCap[Value](outs.len)
          for x in outs: o.add x.f(w.c)
          if fo.len > 0:
            var kk = newSeqOfCap[Value](fo.len)
            for x in fo: kk.add (if x.o >= 0: o[x.o] else: x.f(w.c))
            k.add move kk
          r.add move o
        ps[][m] = r; pc[][m] = k)
      if fait > 0:
        s.liberer(rel.rows, fait)
        res.rows = s.reunir(sorties, fait)
        if fo.len > 0: ks = s.reunir(cles, fait)
        if n != nil: n.par = max(n.par, fait)
    if s.dry == 0 and fait == 0:
      res.rows = newRows()
      for i in 0 ..< limit:
        s.check
        c.cur[level] = rel.rows.at(i)
        var o = newSeqOfCap[Value](outs.len)
        for x in outs: o.add x.f(c)
        if fo.len > 0:
          var k = newSeqOfCap[Value](fo.len)
          for x in fo: k.add (if x.o >= 0: o[x.o] else: x.f(c))
          ks.add k
        res.rows.add move o
        rel.rows.done(i)
    if n != nil:
      n.read += limit; n.outp += limit
      if simple: n.op = "Projection"
      else:
        var pt: seq[string]
        for it in items: (if it.e.k notin {ekCol, ekSlot, ekLit}: pt.add short(it.e.text, 60))
        n.detail = short(pt.join(", "), 300)
    discard nd
  rel = nil
  if q.isDist:
    s.stat("distinct" & $q.pos, "Hash Match (Distinct)", ""):
      let n0 = res.rows.len
      let np = s.distinctRows(res.rows, ks)
      if n != nil: n.read += n0; n.outp += res.rows.len; n.kept += n0 - res.rows.len; (if np > 0: n.detail = $np & " partitions sur disque")
  if ords.len > 0:
    s.stat("sort" & $q.pos, "Sort", ""):
      let runs = s.sortBy(res.rows, ks, ords, s.topOf(q, parent))
      if n != nil:
        n.read += res.rows.len; n.outp += res.rows.len
        var pt: seq[string]
        for o in ords: pt.add short(o.e.text, 50) & (if o.desc: " DESC" else: "")
        n.detail = pt.join(", ") & (if runs > 0: " ; tri externe, " & $runs & " suites sur disque" else: "")
  s.cutRows(q, res, ks, parent)
  if q.forKind != "":
    if s.dry > 0: return relOf(@[RCol(name: (if q.forKind == "XML": "XML_F52E2B61-18A1-11d1-B105-00805F49916B" else: "JSON_F52E2B61-18A1-11d1-B105-00805F49916B"), typ: (if "TYPE" in q.forOpts: ty(tXml) else: ty(tNVarchar, -1)), nullable: true)])
    let empty = res.rows.len == 0
    let txt = if q.forKind == "XML": forXml(q, res) else: forJson(q, res, isJ)
    result = relOf(@[RCol(name: (if q.forKind == "XML": "XML_F52E2B61-18A1-11d1-B105-00805F49916B" else: "JSON_F52E2B61-18A1-11d1-B105-00805F49916B"), typ: (if "TYPE" in q.forOpts: ty(tXml) else: ty(tNVarchar, -1)), nullable: true)])
    if not empty: result.rows.add @[sv(txt)]
    elif not top: result.rows.add @[Null]
