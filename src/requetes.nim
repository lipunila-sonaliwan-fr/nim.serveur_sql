# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- requêtes : FROM, jointures, filtres, agrégats, fenêtres, tri ----
type
  Unit = ref object
    rel: Rel
    tbl: Tbl
    cols: seq[RCol]
    map: seq[int]
    rid, ridLu: bool             ## numéro de ligne rendu : cible d'une modification, ou simple lecture d'un curseur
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
    tard: bool                ## à contrôler après toutes les jointures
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
  deepCols(q, proc(e: Expr) = (if e.k == ekStar: acc.add "*" else: (acc.add lc(e.parts[^1]); (if e.parts.len > 1 and e.parts[^1].proprieteGeo: acc.add lc(e.parts[^2])))))
  for a in acc: st.incl a
proc namesE(e: Expr, st: var HashSet[string]) =
  var acc: seq[string]
  deepExpr(e, proc(e: Expr) = (if e.k == ekStar: acc.add "*" else: (acc.add lc(e.parts[^1]); (if e.parts.len > 1 and e.parts[^1].proprieteGeo: acc.add lc(e.parts[^2])))))
  for a in acc: st.incl a

proc relOf(cols: seq[RCol]): Rel = Rel(cols: cols)
proc baseDe(t: Tbl): string = (let d = t.dbOf; if d == nil: "tempdb" else: d.name)
proc sortiesDe(cols: seq[RCol]): seq[string] =
  for i, c in cols:
    if c.hidden: continue
    if c.tbl != nil: result.add [c.tbl.baseDe, c.tbl.schema, c.tbl.name, c.alias, c.name].join("\2")
    elif c.name.startsWith("\3") or c.name.startsWith("\4") or c.name == "": result.add "Expr" & $(1001 + i)
    else: result.add c.name
proc relier(n: StatNode, r: Rel, ent: varargs[Rel]) =
  ## l'opérateur n produit r à partir de ent
  if n == nil: return
  n.ent = @[]
  for y in ent: (if y != nil and y.nd != nil and y.nd != n: n.ent.add y.nd)
  if r != nil:
    if r.cols.len > 0: n.cols = r.cols.sortiesDe
    n.large = 9
    for c in r.cols: n.large += (if c.typ.id in Strs + {tVarbinary, tBinary}: (if c.typ.len < 0: 4000 else: max(1, c.typ.maxLen div 2)) else: max(1, c.typ.maxLen))
    if r.est > 0: n.est = r.est
    r.nd = n

proc findCte(sc: Scope, n: string): CteDef =
  var x = sc
  while x != nil:
    if n in x.ctes: return x.ctes[n]
    x = x.parent

proc cleColl(s: Sess, p: seq[string]): tuple[d: Db, k: string] =
  ## collection de schémas [base.][schéma.]nom
  let r = s.resolveBrut(p)
  (r.db, SchColl & "." & lc(if r.schema == "": s.schemaDefaut(r.db) else: r.schema) & "." & lc(r.name))
proc userType(s: Sess, p: seq[string]): SqlType =
  if p[0] == "\1xml":                    # xml([DOCUMENT] collection) : scale porte la collection, prec le mot DOCUMENT
    if p.len == 4 and ciEq(p[2], "sys") and ciEq(p[3], "sys"): return ty(tXml)
    var (d, k) = s.cleColl(p[2 .. ^1])
    if k notin d.objs and p.len == 3: k = SchColl & ".dbo." & lc(p[2])
    if k notin d.objs: raise err(6314, "Collection specified does not exist in metadata : '" & p[2 .. ^1].join(".") & "'")
    result = ty(tXml)
    result.scale = d.objs[k].id; result.prec = ord(p[1] == "D")
    return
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
  result.cv = r.cv; result.nd = r.nd; result.est = r.est
  if cols.len > 0 and cols.len != r.cols.len: raise err(8158, "'" & alias & "' has " & (if cols.len < r.cols.len: "more" else: "fewer") & " columns than were specified in the column list.")
  for i in 0 ..< result.cols.len:
    result.cols[i].alias = alias; result.cols[i].u = u; result.cols[i].o = i; result.cols[i].tbl = nil; result.cols[i].hidden = result.cols[i].name == "$distance"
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
      elif c.asJson or c.typ.id == tJson and v.kind in {JObject, JArray}: r.add (if v.kind in {JObject, JArray}: sv(jraw(v)) else: Null)
      elif v.kind in {JObject, JArray}: r.add Null
      elif v.kind == JBool: r.add convertTo((if c.typ.id in Strs: sv($v) else: bv(v.getBool)), (if c.typ.id in Strs: nv else: ty(tBit)), c.typ)
      elif v.kind == JFloat and c.typ.id in Decs: r.add convertTo(sv($v), nv, c.typ)
      else: r.add convertTo(sv(jscalar(v)), nv, c.typ)
    result.rows.add r

proc evalArgs(s: Sess, src: Src, sc: Scope, c: Ctx): seq[Value] =
  for i, a in src.args: result.add (if a.k == ekSlot: Null else: s.compile(a, sc).f(c))

const FonctionsTable = ["openjson", "string_split", "generate_series", "regexp_split_to_table", "regexp_matches", "openquery", "lucene"]
proc openQuery(s: Sess, nom, sql: string): Rel
proc sourceFunc(s: Sess, src: Src, sc: Scope): proc(c: Ctx): Rel =
  ## source dépendant de la ligne de gauche (APPLY), ou autonome
  let ses = s
  case src.k
  of tsMethod:
    let e = src.meth
    let ce0 = s.compile(e.a[0], sc)
    let f = ce0.f
    let coll = (if ce0.t.id == tXml: ce0.t.scale else: 0)
    if e.s != "nodes": raise err(50000, "Dans FROM, seule la méthode XML .nodes() rend des lignes.")
    let q = s.requeteXml(e)
    let ext = s.externes(q, sc)
    let col = if src.cols.len > 0: src.cols[0] else: "c"
    let al = if src.cols.len > 0: src.alias else: src.alias
    return proc(c: Ctx): Rel =
      result = relOf(@[RCol(name: col, alias: al, typ: ty(tXml), nullable: true)])
      if ses.dry > 0: return
      let x = f(c)
      if x.isNull: return
      for r in noeudsDe(q, x.s[], ext(c), ses.xdocs, coll): result.rows.add @[sv(r)]
  of tsFunc:
    let nm = lc(src.parts[^1])
    var fs: seq[CE]
    if src.parts.len == 1 and nm in ["containstable", "freetexttable"]:
      let t = s.findTbl(src.args[0].parts)
      if t == nil: raise err(208, "Invalid object name '" & src.args[0].parts.join(".") & "'.")
      if t.ftCols.len == 0: raise err(7601, "Cannot use a CONTAINS or FREETEXT predicate on table or indexed view '" & t.name & "' because it is not full-text indexed.")
      var cs: seq[int]
      for x in src.args[1].a:
        if x.k == ekStar: (for i, c in t.cols: (if lc(c.name) in t.ftCols: cs.add i))
        else:
          let i = (if x.k == ekCol: t.colIdx(x.parts[^1]) else: -1)
          if i < 0: raise err(207, "Invalid column name '" & (if x.k == ekCol: x.parts[^1] else: "?") & "'.")
          if lc(t.cols[i].name) notin t.ftCols: raise err(7601, "Cannot use a CONTAINS or FREETEXT predicate on column '" & t.cols[i].name & "' because it is not full-text indexed.")
          cs.add i
      # clé du texte intégral : l'index nommé par KEY INDEX, sinon la clé primaire ou un index unique d'une colonne
      var cle = -1
      for c in t.ftCols: (if c.startsWith("\1"): (for x in t.ixs: (if x.unique and x.keys.len == 1 and ciEq(x.name, c[1 .. ^1]): cle = x.keys[0].c)))
      if cle < 0: (for x in t.ixs: (if x.unique and x.keys.len == 1 and (cle < 0 or x.pk): cle = x.keys[0].c))
      if cle < 0: raise err(7653, "The table '" & t.name & "' has no unique single-column index to serve as a full-text key.")
      var lues = [lc(t.cols[cle].name)].toHashSet
      for i in cs: lues.incl lc(t.cols[i].name)
      s.exigeLecture(src.args[0].parts, t, lues)
      let libre = nm == "freetexttable"
      let q = s.toT(s.compile(src.args[2], sc), ty(tNVarchar, 4000)).f
      let top = (if src.args.len > 3: s.toT(s.compile(src.args[3], sc), ty(tBig)).f else: nil)
      let lire = Select(items: @[SelItem(e: Expr(k: ekCol, parts: @[t.cols[cle].name], src: src.args[2].src))] & cs.mapIt(SelItem(e: Expr(k: ekCol, parts: @[t.cols[it].name], src: src.args[2].src))),
        frm: @[Src(k: tsName, parts: src.args[0].parts, alias: src.args[0].parts[^1])], src: src.args[2].src)
      return proc(c: Ctx): Rel =
        result = relOf(@[RCol(name: "KEY", typ: t.cols[cle].typ), RCol(name: "RANK", typ: ty(tInt))])
        if ses.dry > 0: return rename(result, src.alias, src.cols, 0)
        let v = q(c)
        if v.isNull or v.s[].strip == "": raise err(7645, "Null or empty full-text predicate.", 15)
        let f = ftLire(v.s[], libre, languesFt(t, cs, src.args[0].op))
        let fe = ftFeuilles(f)
        # l'index inversé donne les lignes qui contiennent au moins un des termes ; les autres ne comptent que dans la longueur moyenne
        let indexe = not t.isTemp and not t.enMouvement and t.live > 200 and fe.allIt(not it.vide)
        var total = (n: 0, mots: 0'i64)
        if indexe:
          let ft = t.colonnesFt
          let x = ses.inverse(t, ft)
          total = (x.nb, x.total)
          ses.candidats = (t, x.possiblesTermes(fe, cs.mapIt(ft.find(it))), "Index inversé")
        let base = (try: ses.execSelect(lire, nil, newCtx(ses)) finally: ses.candidats.t = nil)
        var tr: seq[tuple[cle: Value, d: FtDoc, pos: seq[seq[int]]]]
        var mots = 0
        for i in 0 ..< base.rows.len:
          ses.check
          let x = base.rows.at(i)
          var tx: seq[string]
          for j in 1 .. cs.len: (if not x[][j].isNull: tx.add x[][j].s[])
          let d = ftDoc(tx)
          for y in d: mots += y.len
          var pos: seq[seq[int]]
          let ok = ftVrai(f, d, pos)
          for t in fe: (if t.rangDe < pos.len and pos[t.rangDe].len > 0: inc t.docs)
          if ok: tr.add (x[][0], d, pos)
        for x in tr: result.rows.add @[x.cle, iv(if indexe: ftRang(f, x.pos, x.d, total.n, total.mots.float / max(1, total.n).float, libre) else: ftRang(f, x.pos, x.d, base.rows.len, mots / max(1, base.rows.len), libre))]
        if top != nil:
          let n = top(c)
          if n.isNull or n.i < 0: raise err(7670, "The top_n_by_rank argument must be greater than zero.")
          var o: seq[Row]
          for i in 0 ..< result.rows.len: o.add result.rows[i]
          o.sort(proc(a, b: Row): int = cmp(b[1].i, a[1].i))
          result.rows = newRows()
          for i in 0 ..< min(o.len.int64, n.i).int: result.rows.add o[i]
        return rename(result, src.alias, src.cols, 0)
    if nm == "fn_get_audit_file" and (src.parts.len == 1 or ciEq(src.parts[^2], "sys")):
      let f = s.toT(s.compile(src.args[0], sc), ty(tNVarchar, 4000)).f
      return proc(c: Ctx): Rel =
        let v = (if ses.dry > 0: Null else: f(c))
        rename((if v.isNull: relAudit() else: ses.lireFichiersAudit(v.s[])), src.alias, src.cols, 0)
    if nm != "openrowset": (for a in src.args: fs.add (if a.k == ekSlot: konstCE(Null, ty(tNull)) else: s.compile(a, sc)))
    if src.parts.len == 1 and nm == "openrowset":
      s.exigeServeur("ADMINISTER BULK OPERATIONS")
      return proc(c: Ctx): Rel = rename(ses.ouvrirMasse(src), src.alias, src.cols, 0)
    if src.parts.len == 1 and nm in FonctionsTable:
      if nm == "lucene":
        if fs.len notin 2 .. 3: raise err(313, "lucene(index, expression [, 1]) : deux ou trois arguments.")
        var p = initParser(src.args[0].val.s[])
        let nom = p.qname
        let q = s.toT(fs[1], ty(tNVarchar, -1)).f
        var note = false
        if fs.len == 3:
          if not fs[2].konst: raise err(8748, "lucene : le troisième argument est une constante, 1 pour ajouter la colonne score.")
          note = not fs[2].f(newCtx(s)).isNull and toInt(convertTo(fs[2].f(newCtx(s)), fs[2].t, ty(tDec, 0, 38, 0)).d) == 1
        return proc(c: Ctx): Rel =
          let v = (if ses.dry > 0: sv("") else: q(c))
          if v.isNull: raise err(7645, "Null or empty full-text predicate.", 15)
          rename(ses.chercherLuc(nom, v.s[], note), src.alias, src.cols, 0)
      if nm == "openquery":
        let (q, t) = (src.args[0].val.s[], src.args[1].val.s[])
        return proc(c: Ctx): Rel = rename(ses.openQuery(q, t), src.alias, src.cols, 0)
      if nm == "openjson":
        for k in 0 ..< fs.len: fs[k] = s.toT(fs[k], ty(tNVarchar, -1))
        return proc(c: Ctx): Rel =
          var v: seq[Value]
          if ses.dry == 0: (for f in fs: v.add f.f(c))
          rename(ses.openJson(src, v), src.alias, src.cols, 0)
      if nm == "string_split":
        if fs.len notin 2 .. 3: raise err(8144, "Procedure or function string_split has too " & (if fs.len < 2: "few" else: "many") & " arguments specified.")
        # l'argument enable_ordinal ajoute une colonne : il doit donc être connu d'avance
        var rang = false
        if fs.len == 3:
          if not fs[2].konst: raise err(8748, "The enable_ordinal argument for string_split only supports constant values (not variables or columns).")
          let v = fs[2].f(newCtx(s))
          if v.kind notin {vInt, vNull} or not v.isNull and v.i notin 0'i64 .. 1'i64: raise err(4199, "Argument value " & toStr(v, fs[2].t) & " is invalid for argument 3 of string_split function.")
          rang = not v.isNull and v.i == 1
        let tv = (if fs[0].t.id in Strs: ty((if fs[0].t.id in NStrs or fs[1].t.id in NStrs: tNVarchar else: tVarchar), fs[0].t.len) else: ty(tNVarchar, 4000))
        for k in 0 ..< 2: fs[k] = s.toT(fs[k], ty(tNVarchar, -1))
        return proc(c: Ctx): Rel =
          result = relOf(@[RCol(name: "value", typ: tv)])
          if rang: result.cols.add RCol(name: "ordinal", typ: ty(tBig))
          if ses.dry > 0: return rename(result, src.alias, src.cols, 0)
          let (x, d) = (fs[0].f(c), fs[1].f(c))
          if d.isNull or charLen(d.s[]) != 1: raise err(214, "Procedure expects parameter 'separator' of type 'nchar(1)/nvarchar(1)'.")
          if not x.isNull:
            var k = 0
            for p in x.s[].split(d.s[]): (inc k; result.rows.add (if rang: @[sv(p), iv(k)] else: @[sv(p)]))
          return rename(result, src.alias, src.cols, 0)
      if nm == "generate_series":
        if fs.len notin 2 .. 3: raise err(313, "An insufficient number of arguments were supplied for the procedure or function generate_series.")
        var t = common(fs[0].t, fs[1].t)
        if fs.len > 2: t = common(t, fs[2].t)
        if t.id notin {tTiny, tSmall, tInt, tBig, tDec}: raise err(5373, "All the input parameters should be of the same type. Supported types are tinyint, smallint, int, bigint, decimal and numeric.")
        let nul = fs.anyIt(it.nullable)
        for f in fs.mitems: f = s.toT(f, t)
        return proc(c: Ctx): Rel =
          result = relOf(@[RCol(name: "value", typ: t, nullable: nul)])
          if ses.dry > 0: return rename(result, src.alias, src.cols, 0)
          let (a, b) = (fs[0].f(c), fs[1].f(c))
          let zero = convertTo(iv(0), ty(tInt), t)
          if not a.isNull and not b.isNull:
            var p = (if fs.len > 2: fs[2].f(c) else: convertTo(iv(if compare(a, b) <= 0: 1 else: -1), ty(tInt), (if t.id == tTiny: ty(tInt) else: t)))
            if not p.isNull:
              let sens = compare(p, zero)
              if sens == 0: raise err(4199, "Argument value 0 is invalid for argument 3 of generate_series function.")
              var v = a
              var k = 0
              while compare(v, b) * sens <= 0:
                result.rows.add @[v]
                inc k
                if (k and 4095) == 0: ses.check
                if v.kind == vDec: v = dv(addDec(v.d, p.d))
                else:
                  if sens > 0 and v.i > high(int64) - p.i or sens < 0 and v.i < low(int64) - p.i: break
                  v = iv(v.i + p.i)
          return rename(result, src.alias, src.cols, 0)
      if nm in ["regexp_split_to_table", "regexp_matches"]:
        if fs.len notin 2 .. 3: raise err(313, "An insufficient number of arguments were supplied for the procedure or function " & nm & ".")
        let tv = (if fs[0].t.id in Strs: fs[0].t else: ty(tNVarchar, -1))
        for f in fs.mitems: f = s.toT(f, ty(tNVarchar, -1))
        let decoupe = nm == "regexp_split_to_table"
        return proc(c: Ctx): Rel =
          result = (if decoupe: relOf(@[RCol(name: "value", typ: tv, nullable: true), RCol(name: "ordinal", typ: ty(tBig))])
            else: relOf(@[RCol(name: "match_id", typ: ty(tBig)), RCol(name: "start_position", typ: ty(tInt)), RCol(name: "end_position", typ: ty(tInt)), RCol(name: "match_value", typ: tv, nullable: true), RCol(name: "substring_matches", typ: ty(tNVarchar, -1), nullable: true)]))
          if ses.dry > 0: return rename(result, src.alias, src.cols, 0)
          var v: seq[Value]
          for f in fs: v.add f.f(c)
          if v.allIt(not it.isNull):
            let m = motif(v[1].s[], (if v.len > 2: v[2].s[] else: ""))
            let t = v[0].s[].toRunes
            var k, fin = 0
            for r in m.correspondances(t):
              if decoupe:
                if r[1] == r[0] and (r[0] == 0 or r[0] == t.len): continue
                inc k
                result.rows.add @[sv($t[fin ..< r[0]]), iv(k)]
                fin = r[1]
              else:
                inc k
                var g: seq[string]
                for q in 1 .. m.groupes: g.add (if r[2 * q] < 0: "null" else: "{\"value\":\"" & jstr($t[r[2 * q] ..< r[2 * q + 1]]) & "\",\"start\":" & $(r[2 * q] + 1) & ",\"length\":" & $(r[2 * q + 1] - r[2 * q]) & "}")
                result.rows.add @[iv(k), iv(r[0] + 1), iv(r[1]), sv($t[r[0] ..< r[1]]), sv("[" & g.join(",") & "]")]
            if decoupe: result.rows.add @[sv($t[fin .. ^1]), iv(k + 1)]
          return rename(result, src.alias, src.cols, 0)
    if lc(src.parts[0]) == "sys" and nm in ["dm_exec_query_plan", "dm_exec_text_query_plan"]:
      if fs.len < 1: raise err(313, "An insufficient number of arguments were supplied for the procedure or function sys." & nm & ".")
      let enXml = nm == "dm_exec_query_plan"
      return proc(c: Ctx): Rel =
        result = mkRel("dbid s?;objectid i?;number s?;encrypted b;query_plan x?")
        if enXml: result.cols[^1].typ = ty(tXml)
        if ses.dry == 0:
          let t = ses.texteDe(fs[0].f(c))
          for y in t.rows: result.rows.add @[y[0], y[1], y[2], y[3], (if y[4].isNull: Null else: ses.planDeTexte(y[4].s[], (if y[0].isNull: "" else: (var b = ""; (for d in srv.dbs.values: (if d.id == y[0].i.int: b = d.name)); b))))]
        result = rename(result, src.alias, src.cols, 0)
    if lc(src.parts[0]) == "sys" and nm == "dm_exec_sql_text":
      if fs.len != 1: raise err(313, "An insufficient number of arguments were supplied for the procedure or function sys.dm_exec_sql_text.")
      return proc(c: Ctx): Rel = rename(ses.texteDe(if ses.dry > 0: Null else: fs[0].f(c)), src.alias, src.cols, 0)
    if lc(src.parts[0]) == "sys" and nm in ["dm_exec_describe_first_result_set", "dm_exec_describe_first_result_set_for_object"]:
      let parObjet = nm.endsWith("object")
      if fs.len < (if parObjet: 2 else: 1): raise err(313, "An insufficient number of arguments were supplied for the procedure or function sys." & nm & ".")
      return proc(c: Ctx): Rel =
        var (q, ps) = ("", "")
        if ses.dry == 0:
          let v = fs[0].f(c)
          if parObjet:
            if not v.isNull: (for o in ses.db.objs.values: (if o.id == v.i and o.k == oProc: (q = "exec [" & o.schema & "].[" & o.name & "]")))
          else:
            if not v.isNull: q = toStr(v, fs[0].t)
            if fs.len > 1: (let w = fs[1].f(c); if not w.isNull: ps = toStr(w, fs[1].t))
        rename(ses.decrire(q, ps, true), src.alias, src.cols, 0)
    if lc(src.parts[0]) == "sys" or nm.startsWith("fn_") and s.findObj(src.parts) == nil:
      return proc(c: Ctx): Rel =
        let r = ses.catalogView("sys", nm)
        if r == nil: raise err(208, "Invalid object name '" & src.parts.join(".") & "'.")
        rename(r, src.alias, src.cols, 0)
    let o = s.findObj(src.parts)
    if o == nil or o.k != oFunc or o.st.s == "FN": raise err(208, "Invalid object name '" & src.parts.join(".") & "'.")
    let ps = o.st.params
    s.exige("SELECT", s.resolve(src.parts).db, o)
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
    var lits: seq[bool]
    for k in 0 ..< fs[0].len:
      var t = ty(tNull)
      for r in fs: t = common(t, r[k].t)
      ts.add t
      lits.add fs.allIt(it[k].cn == 0)
    var g: seq[seq[Fn]]
    for r in fs: (var x: seq[Fn]; (for k, y in r: x.add s.toT(y, ts[k]).f); g.add x)
    return proc(c: Ctx): Rel =
      result = relOf(@[])
      for k, t in ts: result.cols.add RCol(name: "c" & $k, typ: t, nullable: g.anyIt(false) or fs.anyIt(it[k].nullable), lit: lits[k])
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
  let (fr, son) = (s.frame, s.statsOn)
  if o.chiffre: s.statsOn = false      # WITH ENCRYPTION : l'arbre montrerait le texte de la vue
  s.frame = Frame(vars: initTable[string, VarBox](), obj: o, parent: nil, identity: Null, ret: Null)
  try:
    result = s.execSelect(q, nil, newCtx(s))
  finally: dec s.viewDepth; s.frame = fr; s.statsOn = son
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
      result.cols.add RCol(name: c.name, alias: src.alias, typ: c.typ, nullable: c.nullable, u: u, o: i, tbl: t, ident: c.identity, mq: s.marque(t, c))
      result.map.add i
  if s.ridTbl == t and (s.ridAlias == "" or ciEq(s.ridAlias, src.alias)):
    result.rid = true; s.ridTbl = nil
    result.cols.add RCol(name: "$rid", alias: src.alias, typ: ty(tInt), u: u, o: 9999, hidden: true)
  for i, x in s.ridsCur:
    if x.t == t and ciEq(x.alias, src.alias):
      result.rid = true; result.ridLu = true
      result.cols.add RCol(name: "$rid", alias: src.alias, typ: ty(tInt), u: u, o: 9999, hidden: true)
      s.ridsCur.delete i
      break

proc lireDistant(s: Sess, d: seq[string], need: HashSet[string], preds: seq[Pred], alias: string): Rel
proc attendreTout(s: Sess, t: Tbl) =
  ## attend la fin de toute modification en cours sur la table
  s.attendre(t, -1, lkS, proc(): int =
    result = t.tblBlk(s.id, lkIS)
    if result == 0: (for g in t.chg.values: (if g.who != s.id: return g.who)))
proc planGroup(s: Sess, srcs: seq[Src], preds: var seq[Pred], parent: Scope, level: int, c: Ctx, need, after: HashSet[string], u: var int, enCols = false): Rel

proc mkUnit(s: Sess, src: Src, u: var int, parent: Scope, level: int, c: Ctx, need, after: HashSet[string], preds: var seq[Pred]): Unit =
  let my = u
  inc u
  if my > 255: raise err(106, "Too many table names in the query. The maximum allowable is 256.", 15)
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
        if d.rel == nil or s.dry > 0 and not d.recur:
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
    if nm.len == 4 or avecSyn:
      let d = s.distant(nm)
      if d.len > 0: return rel(rename(s.lireDistant(d, need, preds, src.alias), src.alias, src.cols, my))
    let t = s.findTbl(nm)
    if t != nil:
      if not (s.ridTbl == t and (s.ridAlias == "" or ciEq(s.ridAlias, src.alias))): s.exigeLecture(nm, t, need)      # la cible d'une modification est contrôlée à part
      if src.asOf != nil or src.asOfAll:
        let at = if src.asOfAll: -1'i64 else: convertTo(s.evalK(src.asOf), ty(tDateTime2, 0, 0, 7), ty(tDateTime2, 0, 0, 7)).i
        if t.period.len == 0: raise err(13544, "Temporal FOR SYSTEM_TIME clause can only be used with system-versioned tables. '" & t.name & "' is not a system-versioned table.")
        let (p0, p1) = (t.colIdx(t.period[0]), t.colIdx(t.period[1]))
        let r = relOf(@[])
        for i, cc in t.cols: r.cols.add RCol(name: cc.name, typ: cc.typ, nullable: cc.nullable, mq: s.marque(t, cc))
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
      s.exigeLecture(nm, nil, need)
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
    let v = (try: s.catalogView((if r.schema != "": lc(r.schema) elif r.db.name == "msdb": "dbo" else: "sys"), lc(r.name)) finally: s.db = sv0)
    if v != nil and (r.schema != "" or r.db.name == "msdb" or lc(r.name).startsWith("sys") or lc(r.name) == "spt_values" and r.db.name == "master"): return rel(rename(v, src.alias, src.cols, my))
    raise err(208, "Invalid object name '" & nm.join(".") & "'.")
  of tsSub:
    let r = s.execSelect(s.plusTot(src.sel, preds, src.alias, src.cols, parent), parent, (if c == nil: newCtx(s) else: c), enCols = true)
    return rel(rename(r, src.alias, src.cols, my))
  of tsValues, tsFunc, tsMethod:
    if src.k == tsFunc:
      var r: Rel
      s.stat("tvf" & lc(src.parts[^1]), "Fonction table", src.parts.join(".")):
        let o = (if src.parts.len > 1 or (lc(src.parts[0]) notin FonctionsTable and lc(src.parts[0]) != "openrowset"): s.findObj(src.parts) else: nil)
        if o != nil and o.k == oFunc and o.st.s == "IF" and s.dry == 0: s.tvfQ = s.plusTot(o.st.sel, preds, src.alias, o.st.cols, nil)
        r = (try: s.sourceFunc(src, parent)(c) finally: s.tvfQ = nil)
        if n != nil: n.outp += r.rows.len
        if r.nd == nil: relier(n, r)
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
      r.cols.add RCol(name: src.valCol, typ: l.cols[ins[0]].typ, nullable: true)
      r.cols.add RCol(name: src.forCol, typ: ty(tNVarchar, 128), nullable: true)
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
    # une colonne que seul le ON cite ne sert plus une fois sa condition jugée par le parcours
    var (utL, utR) = (need, need)
    for x in s.nomsOn:
      if x.src == src: (utL = x.hors + x.sur; utR = (if src.jk == jLeft: x.hors else: utL))
    l = (if src.jk == jLeft: s.planGroup(@[src.l], lp, parent, level, c, need, utL, u, true) else: s.planGroup(@[src.l], none, parent, level, c, need, utL, u, true))
    if src.jk == jLeft:
      var k = 0
      for p in preds:
        if not p.used:
          if lp[k].used: p.used = true
          inc k
    none = @[]
    r = (if src.jk == jLeft: s.planGroup(@[src.r], pOn, parent, level, c, need, utR, u, true) else: s.planGroup(@[src.r], none, parent, level, c, need, utR, u, true))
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
    # une colonne de gauche qui ne sert plus (souvent le document d'où viennent les nœuds) n'est pas recopiée à chaque ligne
    var garde = after
    for p in preds: namesE(p.e, garde)
    var ks: seq[int]
    for i, x in l.cols: (if "*" in garde or x.hidden or lc(x.name) in garde: ks.add i)
    let tout = ks.len == l.cols.len
    proc gauche(i: int): Row = (if tout: l.rows[i] else: (var r = newSeqOfCap[Value](ks.len + 2); (let p = l.rows.at(i); (for k in ks: r.add p[][k])); r))
    var res = relOf(ks.mapIt(l.cols[it]))
    s.stat("apply" & $ru, "Apply", src.r.alias):
      let f = s.sourceFunc(src.r, sc)
      var rc: seq[RCol]
      var dedans: StatNode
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
          if q.nd != nil: dedans = q.nd
          if q.rows.len > 0:
            let g = gauche(i)
            for y in q.rows: res.rows.add g & y
          elif src.outer: res.rows.add gauche(i) & newSeq[Value](rc.len)
      if s.estime: res.est = max(1.0, l.est)
      relier(n, res, l)
      if n != nil and dedans != nil: n.ent.add dedans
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
include lots
proc keep(cols: seq[RCol], after: HashSet[string]): seq[int] =
  for i, x in cols: (if "*" in after or x.hidden or lc(x.name) in after: result.add i)
include jointures
proc valeursDistinctes(t: Tbl, cs: seq[int]): float
proc partGardee(s: Sess, un: Unit, own: seq[Expr], parent: Scope, level: int): float
proc scan(s: Sess, un: Unit, preds: seq[Expr], parent: Scope, level: int, c0: Ctx, puits: Puits = nil, enCols = false, utiles = initHashSet[string]()): Rel =
  ## utiles : rangées en colonnes, les lignes ne gardent que ces noms ; vide : tous
  let t = un.tbl
  let c = if c0 == nil: newCtx(s) else: c0
  result = relOf(un.cols)
  let sc = Scope(cols: un.cols, parent: parent, level: level)
  if s.dry > 0 and not s.estime:
    for p in preds: discard s.compile(p, sc)
    return
  let lec = s.lecture(t, un.hints, un.rid and not un.ridLu)
  let res = result
  s.stat("scan" & un.src.alias, "Parcours", t.fullName & (if un.src.alias != "" and not ciEq(un.src.alias, t.name): " AS " & un.src.alias else: "")):
    when defined(verif):
      if mode == mPartage and s.dry == 0 and not t.prive and not t.acces.tient(false):
        let i = s.instr
        stderr.writeLine "LUE SANS LA TENIR ", t.fullName, " ", (if i != nil: i.src[][i.pos ..< min(i.fin, i.src[].len)] else: "")
        quit 9
    # égalités colonne = expression indépendante de la table
    var eqc: seq[tuple[c: int, f: CE, e: Expr]]
    var lo, hi: tuple[c: int, f: Fn, strict: bool] = (-1, nil, false)
    var pfx: tuple[c: int, f: Fn] = (-1, nil)       # LIKE 'début%'
    var plein: tuple[f: Fn, cols: seq[int], libre: bool, lg: seq[Langue]]            # CONTAINS, FREETEXT
    var trouvees: seq[int32]                        # lignes données par un index inversé
    var parInv = s.candidats.t == t and s.candidats.t != nil
    var accInv = ""
    let stricte = parInv and s.stricte
    if parInv: (trouvees = s.candidats.l; accInv = s.candidats.acces; s.candidats.t = nil; s.stricte = false)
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
            if not memeColl(t.cols[k].typ, ce.t): break         # l'index est rangé selon la collation de la colonne
            if p.op == "=": eqc.add (k, ce, p)
            else:
              let g = (p.op[0] == '>') != fl
              if g: lo = (k, ce.f, p.op.len == 1) else: hi = (k, ce.f, p.op.len == 1)
            break
      elif p.k == ekBetween and not p.neg:
        let k = own(p.a[0])
        if k >= 0 and free(p.a[1]) and free(p.a[2]) and memeColl(t.cols[k].typ, s.compile(p.a[1], sc).t) and memeColl(t.cols[k].typ, s.compile(p.a[2], sc).t):
          lo = (k, s.toT(s.compile(p.a[1], sc), t.cols[k].typ).f, false); hi = (k, s.toT(s.compile(p.a[2], sc), t.cols[k].typ).f, false)
      elif p.k == ekLike and not p.neg and p.a.len == 2:
        let k = own(p.a[0])
        if k >= 0 and t.cols[k].typ.id in Strs and free(p.a[1]) and memeColl(t.cols[k].typ, s.compile(p.a[1], sc).t) and not (p.a[1].k == ekLit and (p.a[1].val.kind != vStr or p.a[1].val.s[].len == 0 or p.a[1].val.s[][0] in {'%', '_', '['})):
          pfx = (k, s.toT(s.compile(p.a[1], sc), ty(tNVarchar, -1)).f)
      elif not parInv and p.k == ekFunc and p.s in ["CONTAINS", "FREETEXT"] and t.live > 200 and not t.isTemp and not t.isView and t.ftCols.len > 0 and free(p.a[^1]):
        var cs: seq[int]
        for q in p.a[0 ..< ^1]:
          if q.k == ekStar or q.k == ekCol and q.parts[^1] == "*": cs.add t.colonnesFt
          else: cs.add own(q)
        if -1 notin cs: plein = (s.toT(s.compile(p.a[^1], sc), ty(tNVarchar, 4000)).f, cs, p.s == "FREETEXT", languesFt(t, (if p.a[0].k == ekStar: @[] else: cs), p.op))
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
    if plein.f != nil and best < 100 and s.dry == 0:                # sauf une clé unique, rien ne vaut l'index inversé
      let v = plein.f(c)
      if not v.isNull and v.s[].strip != "":
        let ft = t.colonnesFt
        let q = ftLire(v.s[], plein.libre, plein.lg)
        let r = s.inverse(t, ft).possiblesFt(q, plein.cols.mapIt(ft.find(it)))
        if not r.tous: (trouvees = r.l; parInv = true; accInv = "Index inversé")
    # index de JSON ou de formes : celui qui laisse le moins de lignes à examiner
    var relire: proc()
    var verInv = t.ver
    if not parInv and best < 100 and s.dry == 0 and not s.sansSpeciaux and t.ixs.anyIt(it.genre in {'J', 'G'}):
      var pi: seq[Piste]
      for p in preds: pi.add s.pistes(t, sc, p, own, free)
      proc chercher() =
        var trouve = false
        for x in pi:
          let l = (try: x.lignes(c) except Interrompu: continue)
          if not trouve or l.len < trouvees.len:
            trouvees = (if trouve: communes(trouvees, l) else: l)
            accInv = (if x.ix.genre == 'J': "JSON Index Seek [" else: "Spatial Index Seek [") & x.ix.name & "]"
          else: trouvees = communes(trouvees, l)
          trouve = true
        parInv = trouve
        verInv = t.ver
      if pi.len > 0:
        chercher()
        relire = chercher
    if parInv and s.reperes.t == t:
      # lignes repérées sans tenir la table : y joindre celles que d'autres ont changées depuis, ou qu'ils changent en ce moment
      let base = trouvees
      let p0 = s.reperes.p
      proc completer() =
        if t.perdu or t.mass != nil or t.noImg notin [0, s.id]: (parInv = false; return)
        trouvees = base
        for i in p0 ..< t.journal.len: trouvees.add t.journal[i]
        for r in t.chg.keys: trouvees.add r
        if trouvees.len > base.len: (trouvees.sort; trouvees = trouvees.deduplicate(isSorted = true))
        verInv = t.ver
      completer()
      relire = completer
    let tranchee = s.tranche.b > 0 and s.trancheT == t        # le parcours de cette table est découpé
    if tranchee and s.tranche.a > 0: (parInv = false; relire = nil; ix = nil)         # la suite d'un parcours commencé sans index
    if parInv: ix = nil
    # TOP … ORDER BY, MIN, MAX : un index déjà trié rend les premières lignes sans tout lire
    var lim = (if parInv: 0 else: un.lim)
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
    if s.estime:
      # plan sans exécution : l'accès est choisi, le nombre de lignes estimé sur un échantillon
      var part = 1.0
      var ici: seq[Expr]
      for p in preds:
        var dehors = false
        deepExpr(p, proc(x: Expr) = (if x.k == ekCol: (let r = sc.resolveCol(x.parts, strict = false); (if r.lvl != level: dehors = true))))
        if not dehors and p.sure: (ici.add p; continue)
        # la ligne extérieure n'est pas connue : autant de lignes que pour une valeur moyenne
        var k = -1
        for e in eqc: (if e.e == p: k = e.c)
        part = part * (if k >= 0: 1 / valeursDistinctes(t, @[k]) else: 0.3)
      if best >= 100: part = 1 / max(1, t.live).float
      elif ici.len > 0: part = part * (try: s.partGardee(un, ici, parent, level) except SqlErr: 0.1)
      res.est = max(1.0, t.live.float * part)
      if n != nil:
        n.tbl = t; n.ix = (if ix != nil: ix.name else: ""); n.ixGroupe = ix != nil and ix.clustered
        n.op = (if ix != nil: (if ix.clustered: "Clustered Index Seek" else: "Index Seek") else: "Table Scan")
        if ix == nil: (for x in t.ixs: (if x.clustered or x.column and x.genre == '\0': (n.ix = x.name; n.ixGroupe = x.clustered; n.op = (if x.column: "Columnstore Index Scan" else: "Clustered Index Scan"))))
        n.access = n.op
        n.detail = preds.mapIt(short(it.text)).join(" AND ")
        n.lots = ix == nil and sures(preds) and t.live >= 512 and not srv.cfg.sansLots
        n.large = 9
        relier(n, res)
      return
    if ix == nil and not parInv and eqc.len > 0 and t.live > 32 and s.dry == 0 and not (tranchee and s.tranche.a > 0):
      var k = ""
      for e in eqc: k.add $e.c & ","
      # un parcours par lots va plus vite qu'un index qui rendrait une grande part de la table
      prendreIndex()
      let dejaVus = t.probes.getOrDefault(k)
      rendreIndex()
      let peuSelectif = not srv.cfg.sansLots and t.live > 20_000 and dejaVus > 1 and valeursDistinctes(t, eqc.mapIt(it.c)) < 50
      prendreIndex()
      try:
        let p = t.probes.getOrDefault(k) + 1
        t.probes[k] = p
        if (k in t.autoIx or p > 2) and not peuSelectif:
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
    var parLot = false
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
      let (ep0, ver0) = (epoqueVue(), t.ver)
      res.rows = nil; res.cv = nil; read = 0; kept = 0; kv.setLen 0; pris.setLen 0; hasRg = false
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
                if g.who == s.id or stricte and r notin trouvees or tranchee and ix == nil and not parInv and (r < s.tranche.a or r >= s.tranche.b): continue
                if g.ix >= 0 and passe(g.im.lire(g.ix), r) or t.alive[r] and passe(t.getRow(r), r): return g.who
              0, lec.presse)
      if relire != nil and verInv != t.ver: relire()              # la table a changé pendant l'attente
      let speciaux = lec.k == lecVersion and (t.vers.len > 0 or t.anc.len > 0 or (t.chg.len > 0 or t.mass != nil) and t.autres(s.id))
      # le chemin d'accès trouve-t-il encore les lignes modifiées ? Oui si aucune n'a disparu ni changé de clé.
      let parVisite = speciaux and not parInv and not t.vDel and (ix == nil and (block:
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
        ## parcours par lots, réparti sur plusieurs cœurs ; faux : à faire ici, ligne par ligne
        if not libre or total < 512 or srv.cfg.sansLots: return false
        parLot = true
        let z = puits
        let prog = (if z != nil: z.p else: newProg(sc, level, c))
        var filtres: seq[int]
        for p in preds: filtres.add s.predicat(prog, p)
        var enCols = enCols and z == nil and not un.rid and total >= VecsMin and total < int32.high.int
        var regs: seq[int]
        var gardees = toSeq(0 ..< un.cols.len)
        if enCols and utiles.len > 0:
          let g = keep(un.cols, utiles)
          if g.len > 0: gardees = g
        if enCols: (for i in gardees: regs.add prog.colonne(i))
        var recoltes = newSeq[Recolte](if enCols: nbMorceaux(max(1, s.degre(total)), total, (if rangs == nil: SegRows else: 1024)) else: 0)
        let pre = addr recoltes
        var octets = 0
        let poc = addr octets
        defer: atomicDec(pool.used, octets)       # les morceaux comptent dans le cache tant qu'ils ne sont pas réunis
        let dop = (if z != nil and z.serie: 1 else: max(1, s.degre(total)))
        let pas = if rangs == nil: SegRows else: 1024
        let deb = (if rangs == nil and tranchee: s.tranche.a else: 0)
        var sorties = newSeq[Rows](if z == nil: nbMorceaux(dop, total, pas) else: 0)
        var vms = newSeq[VM](dop)
        let (ps, pv) = (addr sorties, addr vms)
        var lues = 0
        let pl = addr lues
        proc travail(w: Ouvrier, m, a0, b0: int) =
          let (a, b) = (a0 + deb, b0 + deb)
          if pv[][w.k] == nil: pv[][w.k] = newVM(prog, w.c, un)
          let vm {.cursor.} = pv[][w.k]
          var o: Rows
          var rc: Recolte
          var lu = 0
          try:
            var i = a
            while i < b:
              w.souffle
              let sg = (if rangs == nil: i else: rangs[][i].int) shr SegBits
              vm.entrerSeg(sg)
              var nb = 0
              if rangs == nil:
                let e = min(b, min((sg + 1) shl SegBits, i + LotN))
                for r in i ..< e: (vm.sel[nb] = int32(r - vm.base); nb += int(t.alive[r]))
                vm.plein = nb == e - i
                i = e
              else:
                while i < b and nb < LotN and rangs[][i].int shr SegBits == sg: (vm.sel[nb] = int32(rangs[][i].int - vm.base); inc nb; inc i)
                vm.plein = false
              vm.n = nb
              inc vm.ver
              lu += nb
              for f in filtres:
                if vm.n == 0: break
                vm.retenir(f)
              if z != nil: z.absorber(vm, w.k, nil)
              elif enCols: rc.recolter(vm, regs)
              else:
                for j in 0 ..< vm.n:
                  let r = vm.base + vm.sel[j]
                  var x = newSeqOfCap[Value](un.cols.len)
                  for y in un.map: x.add t.data[y].get(r)
                  if un.rid: x.add iv(r)
                  o.add move x
          finally: vm.quitter
          if z != nil: z.finMorceau(w, m)
          elif enCols:
            pre[][m] = rc
            if rc != nil:
              let o = rc.n * 12 * (regs.len + 1)
              atomicInc(pool.used, o)
              if not placeVecs(atomicInc(poc[], o)): abandonner()
          else: ps[][m] = o
          atomicInc pl[], lu
        if z != nil:
          z.suite = z.filable and z.passes == 1
          if not z.executer(dop, proc(): int = (pl[] = 0; s.repartirLignes(c, dop, total, travail, pas))): return false
          read = lues; kept = z.lignes
          if n != nil and z.par > 1: n.par = max(n.par, z.par)
          return true
        var k = s.repartirLignes(c, dop, total, travail, pas)
        if k == 0 and enCols:
          enCols = false; recoltes = @[]; lues = 0
          atomicDec(pool.used, octets); octets = 0
          k = s.repartirLignes(c, dop, total, travail, pas)
        if k == 0: return false
        if enCols:
          res.cols = gardees.mapIt(un.cols[it])
          let zc = s.assembler(recoltes, res.cols, k)
          res.cv = zc
          read = lues; kept = zc.n
          if n != nil and k > 1: n.par = max(n.par, k)
          return true
        res.rows = s.reunir(sorties, k)
        read = lues; kept = res.rows.len
        if n != nil and k > 1: n.par = max(n.par, k)
        true
      acc = ""
      if parInv:
        acc = accInv
        for r in trouvees: (if r.int < t.alive.len and t.alive[r]: visit(r.int))
      elif ix != nil:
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
             c.cur[level] = addr row       # les lots s'en sont peut-être servis avant de renoncer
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
          let (t0, t1) = (if tranchee: (s.tranche.a, min(s.tranche.b, t.alive.len)) else: (0, t.alive.len))
          if tranchee: s.tranche.vue = true
          if not aPlusieurs(t1 - t0, nil):
           c.cur[level] = addr row
           for r in t0 ..< t1:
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
        if stricte: rs = rs.filterIt(it in trouvees)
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
      if epoqueVue() != ep0 and t.ver != ver0 and essais < 20: (inc essais; continue)      # la table a changé pendant une attente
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
      n.tbl = t; n.ix = (if ix != nil: ix.name else: ""); n.ixGroupe = ix != nil and ix.clustered
      if ix == nil: (for x in t.ixs: (if x.clustered or x.column and x.genre == '\0': (n.ix = x.name; n.ixGroupe = x.clustered)))
      n.lots = parLot
      relier(n, res)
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


proc hashJoin(s: Sess, l, r: Rel, eq: seq[tuple[a, b: Expr, ns: bool]], rest: seq[Expr], jk: JoinK, parent: Scope, level: int, c0: Ctx, after: HashSet[string], label: string, puits: Puits = nil): Rel =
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
      if x.t.coll != y.t.coll:
        s.conflit(x, y, "=")
        let k = collChoix(x.t.coll, y.t.coll)
        x = x.marquer(k); y = y.marquer(k)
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
    var parLots = false
    if s.dry == 0 and pures and eq.len in 1 .. 8 and not srv.cfg.sansLots and l.cols.len + r.cols.len > 0 and max(l.nb, r.nb) >= VecsMin:
      let o = s.joindreVecs(c, l, r, eq, rest, jk, sl, sr, sa, ks, level, puits)
      if o.ok:
        parLots = true
        tested = o.testees
        res.cv = o.z
        if n != nil and o.par > 1: n.par = max(n.par, o.par)
    if not parLots: (s.enLignes(l); s.enLignes(r))
    proc cleOk(k: Cles): bool =
      ## faux si une clé est nulle (aucune égalité possible)
      for q in 0 ..< k.p.len: (if k.p[q].kind == vNull and not ns[q]: return false)
      true
    proc hashed(lr, rr: Rows, depth: int) =
      let work = workMem()
      let need = min(lr.bytes + lr.len * 60, rr.bytes + rr.len * 60)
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
      let swap = lr.len < rr.len
      # une jointure externe garde les lignes seules du côté conservé : celles de la table de hachage se retrouvent à la fin
      let gardeP = jk == jFull or jk == (if swap: jRight else: jLeft)
      let gardeB = jk == jFull or jk == (if swap: jLeft else: jRight)
      var rm = newSeq[bool](if gardeB: (if swap: lr.len else: rr.len) else: 0)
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
      let puits = (if pures and depth == 0 and p.len >= 512: puits else: nil)
      let dop = (if puits != nil and puits.serie: 1 elif pures: s.degre(p.len) else: 1)
      if dop > 1 or puits != nil:
        var sorties = newSeq[Rows](nbMorceaux(dop, p.len))
        let (ps, ph, pn, pk, pm) = (addr sorties, addr heads, addr next, addr kb, addr rm)
        var vus = 0
        let pv = addr vus
        var copies = newSeq[seq[Row]](dop)      # petit côté : une copie par fil, sinon tous compteraient les mêmes références
        let pco = addr copies
        let petite = b.len <= 4096
        proc travail(w: Ouvrier, m, a, z: int) =
          let (vp, vb) = (p.share, b.share)
          let tp = (if puits != nil: puits.tampon(w) else: nil)
          var rg = m.int64 shl 32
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
                  if (essais and (LotN - 1)) == 0: w.souffle       # beaucoup de correspondances par ligne : rester interruptible
                  let y = (if petite: addr mien[][j] else: vb.at(j.int))
                  if tp != nil:
                    let (g, d) = (if swap: (y, x) else: (x, y))
                    var ok = true
                    if fx.len > 0:
                      for q in 0 ..< nl: tmp[q] = g[][q]
                      for q in nl ..< tmp.len: tmp[q] = d[][q - nl]
                      w.c.cur[level] = addr tmp
                      for f in fx: (if not f(w.c).isTrue: (ok = false; break))
                      w.c.cur[level] = x
                    if ok:
                      template col(j: int): ptr Value = (if ks[j] < nl: addr g[][ks[j]] else: addr d[][ks[j] - nl])
                      tp.verser(rg, col)
                      inc rg
                  elif (if swap: emettre(w.c, tmp, o, y, x) else: emettre(w.c, tmp, o, x, y)):
                    trouve = true
                    if pm[].len > 0: pm[][j] = true
                j = pn[][j]
            if not trouve and gardeP: (if swap: seule(o, nil, x) else: seule(o, x, nil))
          if tp != nil: tp.vider else: ps[][m] = o
          atomicInc pv[], essais
        if puits != nil:
          if puits.executer(dop, proc(): int = (pv[] = 0; s.repartirLignes(c, dop, p.len, travail))):
            tested += vus
            if n != nil and puits.par > 1: n.par = max(n.par, puits.par)
            return
        fait = s.repartirLignes(c, dop, p.len, travail)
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
        if not m and gardeP: (if swap: nullRow(nil, x) else: nullRow(x, nil))
      for j in 0 ..< rm.len: (if not rm[j]: (if swap: nullRow(lr.at(j), nil) else: nullRow(nil, rr.at(j))))
    if s.dry == 0 and not parLots:
      if eq.len > 0:
        enReserve(min(l.rows.len, r.rows.len) * (120 + 16 * eq.len)): hashed(l.rows, r.rows, 0)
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
    if s.estime: (res.est = (if s.prevu > 0: s.prevu elif eq.len > 0: min(max(1.0, l.est), max(1.0, r.est)) else: max(1.0, l.est) * max(1.0, r.est)); s.prevu = 0; (if jk in {jLeft, jFull}: res.est = max(res.est, l.est)); (if jk in {jRight, jFull}: res.est = max(res.est, r.est)))
    if n != nil:
      relier(n, res, l, r)
      n.lots = parLots or s.estime and eq.len > 0 and max(l.est, r.est) >= VecsMin.float
      let nres = (if puits != nil and puits.fait: puits.lignes else: res.nb)
      n.read += l.nb + r.nb; n.outp += nres; n.kept += tested - nres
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
      if jk == jInner and nres > 200_000 and nres > 5 * max(l.nb, r.nb): (let tip = "FANOUT|" & label & "|" & $max(l.nb, r.nb) & "|" & $nres; (if tip notin n.tips: n.tips.add tip))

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

proc cleUtile(s: Sess, e: Expr, t: SqlType, sc: Scope): bool =
  ## l'index d'une colonne de type t sert-il à chercher e ? non si c'est la colonne que la comparaison convertirait
  let c = s.compile(e, sc).t
  memeColl(t, c) and (cls(c.id) == cls(t.id) or c.id == tNull or rk(c.id) >= rk(t.id))
proc indexJoin(s: Sess, l: Rel, un: Unit, ix: Index, eq: seq[tuple[a, b: Expr, ns: bool]], own, rest: seq[Expr], parent: Scope, level: int, c0: Ctx, after: HashSet[string], puits: Puits = nil): Rel =
  ## boucle imbriquée avec recherche dans l'index de la table de droite
  let c = if c0 == nil: newCtx(s) else: c0
  s.enLignes(l)
  let t = un.tbl
  let all = l.cols & un.cols
  let sl = Scope(cols: l.cols, parent: parent, level: level)
  let sa = Scope(cols: all, parent: parent, level: level)
  let su = Scope(cols: un.cols, parent: parent, level: level)
  let ks = keep(all, after)
  result = relOf(@[])
  for k in ks: result.cols.add all[k]
  let res = result
  let lec = s.lecture(t, un.hints, un.rid and not un.ridLu)
  s.stat("ijoin" & un.src.alias, "Nested Loops", t.fullName):
    var fk: seq[Fn]
    var fx: seq[Fn]
    let ph0 = physReads()
    for k in ix.keys:
      let had = fk.len
      for e in eq:
        if e.b.k == ekCol and not e.ns and s.cleUtile(e.a, t.cols[k.c].typ, sl) and un.map[su.resolveCol(e.b.parts).idx] == k.c:
          # une clé que le type de la colonne ne peut pas contenir n'y est pas : ce n'est pas une erreur
          let ce = s.compile(e.a, sl)
          let f = s.toT(ce, t.cols[k.c].typ).f
          if same(ce.t, t.cols[k.c].typ): fk.add f
          else: fk.add (proc(g: Fn): Fn = (proc(c: Ctx): Value = (try: g(c) except SqlErr: Null)))(f)
          break
      if fk.len == had: break            # B+tree : les colonnes de tête suffisent
    if s.estime:
      res.est = (if s.prevu > 0: s.prevu else: l.est)
      s.prevu = 0
      if n != nil: (n.tbl = t; n.ix = ix.name; n.ixGroupe = ix.clustered; n.detail = "Inner : " & eq.mapIt(short(it.a.text, 60) & " = " & short(it.b.text, 60)).join(" AND "); relier(n, res, l))
      return
    for e in eq: fx.add s.cmpCE("=", s.compile(e.a, sa), s.compile(e.b, sa)).f
    for e in own & rest: fx.add s.compile(e, sa).f
    var tmp = newSeq[Value](all.len)
    var read = 0
    atomicInc ix.seeks
    let garde = lec.k != lecLibre and (lec.m != lkS or lec.tenu)
    var pris: seq[int32]
    var essais = 0
    while true:
      let (ep0, ver0) = (epoqueVue(), t.ver)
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
      let pures = not suivi and not lec.saute and eq.allIt(it.a.sure and it.b.sure) and sures(own) and sures(rest)
      let puits = (if pures and l.rows.len >= 512: puits else: nil)
      let dop = (if puits != nil and puits.serie: 1 elif pures: s.degre(l.rows.len) else: 1)
      if dop > 1 or puits != nil:
        t.build(ix)
        var sorties = newSeq[Rows](nbMorceaux(dop, l.rows.len))
        var lues = 0
        let (ps, pl) = (addr sorties, addr lues)
        proc travail(w: Ouvrier, m, a, b: int) =
          let v = l.rows.share
          let tp = (if puits != nil: puits.tampon(w) else: nil)
          var rg = m.int64 shl 32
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
              if ok and tp != nil:
                template col(j: int): ptr Value = addr tmp[ks[j]]
                tp.verser(rg, col)
                inc rg
              elif ok:
                var z = newSeqOfCap[Value](ks.len)
                for q in ks: z.add tmp[q]
                o.add move z
              cc.cur[level] = x
          if tp != nil: tp.vider else: ps[][m] = o
          atomicInc pl[], lu
        if puits != nil and puits.executer(dop, proc(): int = (pl[] = 0; s.repartirLignes(c, dop, l.rows.len, travail))):
          fait = max(1, puits.par)
          read = lues
          if n != nil and fait > 1: n.par = max(n.par, fait)
        else: fait = s.repartirLignes(c, dop, l.rows.len, travail)
        if fait > 0 and (puits == nil or not puits.fait):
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
      if epoqueVue() != ep0 and t.ver != ver0 and essais < 20: (inc essais; continue)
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
    if n != nil: (n.tbl = t; n.ix = ix.name; n.ixGroupe = ix.clustered; relier(n, res, l))
    if n != nil: (let nres = (if puits != nil and puits.fait: puits.lignes else: res.rows.len); n.phys += ph; n.read += read; n.outp += nres; n.kept += read - nres); n.access = "Index Seek"; n.pages += l.rows.len * 2 + t.pages(read) + t.retours(ix, un.map, read); n.detail = "Inner, recherche [" & ix.name & "] × " & $l.rows.len

const SousGrande = (when defined(petits): 0 else: 1000)           ## au-delà, une sous-requête liée par des égalités devient une jointure
const GrandeTable = (when defined(petits): 2 else: 100_000)       ## au-delà, l'ordre des jointures est estimé et la lecture filtrée par les clés. -d:petits : toujours, pour les essais
proc deduits(ou: Expr, units: seq[Unit]): seq[Expr] =
  ## « (a et b) ou (a et c) » implique a : une jointure cachée dans un OU redevient une jointure. De même, si chaque branche
  ## porte une condition sur une même source, leur réunion la filtre dès sa lecture. Le OU d'origine reste contrôlé.
  var branches: seq[seq[Expr]]
  proc go(e: Expr) =
    if e.k == ekOr: (go(e.a[0]); go(e.a[1]))
    else: (var l: seq[Expr]; conj(e, l); branches.add l)
  go(ou)
  if branches.len < 2 or branches.len > 64: return
  proc simple(e: Expr): bool =
    var ok = true
    walk(e, proc(x: Expr): bool = (if x.sel != nil or x.k in {ekFunc, ekVar} : ok = false); true)
    ok
  for b in branches: (for e in b: (if not e.simple: return))
  var communs: seq[string]
  for e in branches[0]:
    let t = lc(e.text)
    if t != "" and t notin communs and branches[1 .. ^1].allIt(it.anyIt(lc(it.text) == t)): (communs.add t; result.add e)
  for k in 0 ..< units.len:
    var tout: Expr
    for b in branches:
      var ici: Expr
      for e in b:
        var unk = false
        if lc(e.text) notin communs and units.unitsOf(e, unk) == {uint8(k)} and not unk: ici = (if ici == nil: e else: Expr(k: ekAnd, a: @[ici, e], src: e.src, pos: e.pos))
      if ici == nil: (tout = nil; break)
      tout = (if tout == nil: ici else: Expr(k: ekOr, a: @[tout, ici], src: ici.src, pos: ici.pos))
    if tout != nil: result.add tout
proc valeursDistinctes0(t: Tbl, cs: seq[int]): float =
  ## nombre de valeurs différentes de ces colonnes : par un index qui commence par elles, sinon sur un échantillon
  if t.live < 2: return t.live.float
  for x in t.ixs:
    if x.disabled or x.filter != nil or x.column or x.keys.len < cs.len: continue
    var dedans = true
    for j in 0 ..< cs.len: (if x.keys[j].c notin cs: dedans = false)
    if not dedans: continue
    if x.unique and x.keys.len == cs.len: return t.live.float
    if t.onTree(x): return t.live.float / max(1.0, t.density(x, cs.len))
  const Pris = 3000
  let n = t.alive.len
  let pas = max(1, n div Pris)
  var vus: CountTable[Hash]
  var lus = 0
  var r = 0
  while r < n:
    # un décalage qui varie évite de suivre un motif régulier des données
    let q = min(n - 1, r + (lus * 7919) mod pas)
    if t.alive[q]:
      var h: Hash
      for c in cs: h = h !& hash(hashV(t.data[c].get(q)))
      vus.inc !$h
      inc lus
    r += pas
  if lus == 0: return 1
  if pas == 1: return vus.len.float
  var seuls = 0
  for v in vus.values: (if v == 1: inc seuls)
  clamp(sqrt(t.live.float / lus.float) * seuls.float + float(vus.len - seuls), 1.0, t.live.float)
proc partGardee(s: Sess, un: Unit, own: seq[Expr], parent: Scope, level: int): float =
  ## part des lignes que gardent ces conditions, sur un échantillon. Sert à ranger les jointures, jamais au résultat
  let sc = Scope(cols: un.cols, parent: parent, level: level)
  let c = newCtx(s)
  var fs: seq[Fn]
  for e in own: fs.add s.compile(e, sc).f
  let n = un.tbl.alive.len
  let pas = max(1, n div 1500)
  var lus, bons = 0
  var r = 0
  var row = newSeq[Value](un.cols.len)
  while r < n:
    let q = min(n - 1, r + (lus * 7919) mod pas)
    if un.tbl.alive[q]:
      inc lus
      for i, k in un.map: row[i] = un.tbl.data[k].get(q)
      c.cur[level] = addr row
      var ok = true
      for f in fs: (if not f(c).isTrue: (ok = false; break))
      if ok: inc bons
    r += pas
  if lus == 0: 0.0 else: max(0.5, bons.float) / lus.float
proc reunirCles(s: Sess, r: Rel, e: Expr, parent: Scope, level: int): ClesJ =
  ## les valeurs entières de e dans r
  ## (nil : dans sa première colonne)
  let f = (if e == nil: nil else: s.compile(e, Scope(cols: r.cols, parent: parent, level: level)).f)
  let c = newCtx(s)
  result = ClesJ(mn: high(int64), mx: low(int64))
  var l = newSeqOfCap[int64](r.nb)
  if r.cv != nil:
    let z = Cols(r.cv)
    let k = (if e == nil: 0 elif e.k == ekCol: Scope(cols: r.cols, parent: parent, level: level).resolveCol(e.parts).idx else: -1)
    if k >= 0 and z.v[k].cl == vcInt:
      for i, v in z.v[k].i: (if z.v[k].nul.len == 0 or z.v[k].nul[i] == 0: (l.add v; result.mn = min(result.mn, v); result.mx = max(result.mx, v)))
    else: s.enLignes(r)
  for i in 0 ..< r.rows.len:
    s.check
    c.cur[level] = r.rows.at(i)
    let v = (if f == nil: r.rows.at(i)[][0] else: f(c))
    if v.kind == vInt: (l.add v.i; result.mn = min(result.mn, v.i); result.mx = max(result.mx, v.i))
  if l.len == 0: return
  let d = cast[uint64](result.mx) - cast[uint64](result.mn)
  if d < 512'u64 * l.len.uint64 + 65536 and d < 1'u64 shl 31:
    result.bits = newSeq[uint64](d shr 6 + 1)
    for v in l: (let k = v - result.mn; result.bits[k shr 6] = result.bits[k shr 6] or (1'u64 shl (k and 63)))
  else:
    # clés dispersées : un petit tamis de bits écarte la plupart des valeurs sans consulter la table
    let n = nextPowerOfTwo(max(1024, 16 * l.len))
    result.tamis = newSeq[uint64](n div 64)
    for v in l:
      result.h.incl v
      let q = (cast[uint64](v) * 0x9E3779B97F4A7C15'u64) shr 20 and uint64(n - 1)
      result.tamis[q shr 6] = result.tamis[q shr 6] or (1'u64 shl (q and 63))
proc nombre(k: ClesJ): int = (if k.bits.len > 0: (for b in k.bits: result += countSetBits(b)) else: result = k.h.len)
proc contient(k: ClesJ, v: int64): bool =
  if v < k.mn or v > k.mx: return false
  if k.bits.len > 0: (let d = v - k.mn; (k.bits[d shr 6] shr (d and 63) and 1) != 0) else: v in k.h
proc partDe(t: Tbl, c: int, k: ClesJ): float =
  ## part des lignes que garderait ce filtre, sur quelques morceaux de la table
  let n = t.alive.len
  if n == 0: return 1
  var (vus, oui) = (0, 0)
  for i in 0 ..< 8:
    let g = (n - 1) * i div 7 shr SegBits
    let pas = max(1, SegRows div 128)
    var r = (g shl SegBits) + i
    while r < min(n, (g + 1) shl SegBits):
      if t.alive[r]:
        let v = t.data[c].get(r)
        inc vus
        if v.kind == vInt and k.contient(v.i): inc oui
      r += pas
  if vus == 0: 1.0 else: oui.float / vus.float
proc valeursDistinctes(t: Tbl, cs: seq[int]): float =
  ## gardé tant que la table n'a pas changé de taille : une sous-requête corrélée pose la même question à chaque ligne
  let k = cs.join(",")
  prendreIndex()
  try:
    let g = t.ndv.getOrDefault(k)
    if g.n > 0 and abs(g.live - t.live) * 5 <= t.live: return g.n
  finally: rendreIndex()
  result = max(1.0, valeursDistinctes0(t, cs))
  prendreIndex()
  try: t.ndv[k] = (t.live, result)
  finally: rendreIndex()
proc findAggs(e: Expr, acc: var seq[Expr])
proc pur(e: Expr): bool
# ---- sous-requêtes ramenées à des ensembles et à des jointures ----
proc colonnesInternes(s: Sess, q: Select, sc: Scope): seq[RCol] =
  ## colonnes des sources de la sous-requête q ; vide si elle est trop particulière pour être analysée
  if q == nil or q.setop != "" or q.frm.len == 0: return
  try: result = s.describe(Select(ctes: q.ctes, frm: q.frm, items: @[SelItem(e: Expr(k: ekStar))], src: q.src, pos: q.pos), sc)
  except SqlErr: discard
proc interne(cols: seq[RCol], p: seq[string]): bool =
  let q = (if p.len > 1: p[^2] else: "")
  for x in cols: (if ciEq(x.name, p[^1]) and (q == "" or ciEq(x.alias, q)): return true)
proc autonome(s: Sess, q: Select, cols: seq[RCol]): bool =
  ## q ne dépend d'aucune ligne extérieure. Un nom qui n'est connu que d'une sous-requête imbriquée passe pour interne :
  ## s'il ne l'est pas, l'exécution échouera et l'appelant y renoncera
  if cols.len == 0: return false
  var oui = true
  var cols = cols
  deepCols(q, (proc(e: Expr) = discard), proc(x: Select) = (if x != q: cols.add s.colonnesInternes(x, nil)))
  deepCols(q, proc(e: Expr) = (if e.k == ekCol and not cols.interne(e.parts): oui = false))
  oui
proc enEnsemble(s: Sess, e: Expr, parent: Scope, level: int, c: Ctx): Expr =
  ## x IN (sous-requête sans lien avec la ligne) : elle est exécutée une fois, tout de suite, et le filtre peut descendre dans la lecture
  let sc = Scope(parent: parent, level: level)
  let cols = s.colonnesInternes(e.sel, sc)
  if e.a[0].hasSel or not s.autonome(e.sel, cols): return nil
  let k = EnsJ()
  s.stat("sub" & $e.sel.pos, "Sous-requête", ""):
    let r = (try: s.execSelect(e.sel, sc, c) except SqlErr: return nil)
    if n != nil: n.outp += r.rows.len; n.detail = "non corrélée, réduite à un ensemble"; (if r.nd != nil: n.ent = @[r.nd])
    if r.cols.len != 1: return nil
    k.t = r.cols[0].typ
    k.vide = r.rows.len == 0
    k.rel = r
    if k.t.id in Ints and not k.vide: k.j = s.reunirCles(r, nil, parent, level)
  s.ensembles.add k
  result = Expr(k: ekFunc, s: "\1parmi", parts: @["\1parmi"], a: @[e.a[0]], neg: e.neg, slot: s.ensembles.len - 1, src: e.src, pos: e.pos, fin: e.fin)
type Semi = ref object
  ## EXISTS lié aux lignes extérieures par des égalités
  non: bool
  cles: seq[tuple[dehors, dedans: Expr]]
  reste: seq[Expr]
  q: Select
  cols: seq[RCol]             ## colonnes internes dont le reste a besoin
type Liens = object
  ## une sous-requête, ses conditions triées : égalités avec les lignes extérieures, conditions propres, autres conditions liées
  ok: bool
  cles: seq[tuple[dehors, dedans: Expr]]
  loc: Expr
  reste: seq[Expr]
  cols: seq[RCol]
proc lier(s: Sess, q: Select, units: seq[Unit], parent: Scope, level: int): Liens =
  if q.setop != "" or q.ctes.len > 0 or q.group.len > 0 or q.groupSets.len > 0 or q.having != nil or q.top != nil or q.offset != nil or q.fetch != nil or q.frm.len == 0 or q.where == nil: return
  for it in q.items: (if it.e.hasSel: return)
  var tout: seq[RCol]
  for x in units: tout.add x.cols
  let cols = s.colonnesInternes(q, Scope(cols: tout, parent: parent, level: level))
  if cols.len == 0 or not s.autonome(Select(frm: q.frm), cols): return
  result.cols = cols
  var es: seq[Expr]
  conj(q.where, es)
  for x in es:
    if x.hasSel: return
    proc ou(y: Expr): int =
      ## 0 : aucune colonne ; 1 : dedans ; 2 : dehors ; 3 : les deux
      var r = 0
      deepExpr(y, proc(z: Expr) = (if z.k == ekCol: r = r or (if cols.interne(z.parts): 1 else: 2)))
      r
    let o = ou(x)
    if o <= 1: (result.loc = (if result.loc == nil: x else: Expr(k: ekAnd, a: @[result.loc, x], src: q.src, pos: q.pos, fin: q.pos)); continue)
    if x.k == ekBin and x.op == "=":
      let (g, d) = (ou(x.a[0]), ou(x.a[1]))
      if g == 1 and d == 2: (result.cles.add (x.a[1], x.a[0]); continue)
      if g == 2 and d == 1: (result.cles.add (x.a[0], x.a[1]); continue)
    if not x.sure: return
    result.reste.add x
  result.ok = result.cles.len > 0 and result.cles.allIt(it.dehors.sure and it.dedans.sure)
proc enSemi(s: Sess, e0: Expr, units: seq[Unit], parent: Scope, level: int): Semi =
  var e = e0
  var non = false
  while e.k == ekNot: (e = e.a[0]; non = not non)
  if e.k != ekExists: return
  let q = e.sel
  if e.neg: non = not non
  var ags: seq[Expr]
  for it in q.items: findAggs(it.e, ags)
  if ags.len > 0: return
  let l = s.lier(q, units, parent, level)
  if not l.ok: return
  result = Semi(non: non, cles: l.cles, reste: l.reste)
  var utiles: seq[int]
  for x in l.reste:
    deepExpr(x, proc(z: Expr) =
      if z.k == ekCol and l.cols.interne(z.parts):
        for i, y in l.cols: (if ciEq(y.name, z.parts[^1]) and (z.parts.len == 1 or ciEq(y.alias, z.parts[^2])) and i notin utiles: utiles.add i))
  result.q = Select(frm: q.frm, where: l.loc, src: q.src, pos: q.pos)
  for i, k in result.cles: result.q.items.add SelItem(e: k.dedans, alias: "$k" & $i)
  for i in utiles:
    let x = l.cols[i]
    result.cols.add x
    result.q.items.add SelItem(e: Expr(k: ekCol, parts: (if x.alias != "": @[x.alias, x.name] else: @[x.name]), src: q.src, pos: q.pos, fin: q.pos), alias: "$r" & $i)
proc filtreCles(s: Sess, q: Select, cles: seq[tuple[dehors, dedans: Expr]], r: Rel, dehors: seq[CE], parent: Scope, level: int) =
  ## les clés cherchées filtrent la lecture de l'autre côté
  for i, k in cles:
    if k.dedans.k == ekCol and dehors[i].t.id in Ints:
      s.filtres.add s.reunirCles(r, k.dehors, parent, level)
      let t = new string
      t[] = k.dedans.parts[^1] & " parmi les clés de la jointure"
      let f = Expr(k: ekFunc, s: "\1dans", parts: @["\1dans"], a: @[k.dedans], slot: s.filtres.len - 1, src: t, pos: 0, fin: t[].len)
      q.where = (if q.where == nil: f else: Expr(k: ekAnd, a: @[f, q.where], src: q.src, pos: q.pos, fin: q.pos))
      break
proc clesAccordees(dehors: seq[CE], d: Rel): bool =
  for i, x in dehors:
    let (a, b) = (x.t, d.cols[i].typ)
    if cls(a.id) != cls(b.id) or cls(a.id) > 5 or a.id in Strs and a.coll != b.coll or (a.id in Ints) != (b.id in Ints): return false
  true
proc vautLaPeine(s: Sess, q: Select, lignes: int): bool =
  ## une recherche par ligne coûte autant que de parcourir un millier de lignes : au-delà, mieux vaut tout lire une fois
  var mx, nb = 0
  proc voir(x: Src) =
    if x == nil: return
    voir(x.l); voir(x.r)
    if x.k == tsName:
      inc nb
      let t = (try: s.findTbl(x.parts) except SqlErr: nil)
      if t != nil: mx = max(mx, t.live)
  for x in q.frm: voir(x)
  lignes * 1000 * max(1, nb * nb) > mx
type Scalaire = ref object
  ## (select agrégat from … where clé = clé extérieure) : calculé d'un coup pour toutes les clés
  sel: Select
  cles: seq[tuple[dehors, dedans: Expr]]
  q, vide: Select
proc enScalaires(s: Sess, e: Expr, units: seq[Unit], parent: Scope, level: int): seq[Scalaire] =
  var l: seq[Select]
  var autre = false
  walk(e, proc(x: Expr): bool = (if x.k == ekSub: l.add x.sel elif x.sel != nil: autre = true); true)
  if autre: return
  for q in l:
    if q.items.len != 1 or q.isDist or q.ord.len > 0 or q.forKind != "": continue
    var ags: seq[Expr]
    findAggs(q.items[0].e, ags)
    if ags.len == 0 or not q.items[0].e.pur or ags.anyIt(not sures(it.a) and it.a[0].k != ekStar or it.ord.len > 0): continue
    let k = s.lier(q, units, parent, level)
    if not k.ok or k.reste.len > 0: continue
    var nue = false
    walk(q.items[0].e, proc(x: Expr): bool = (if x.isAgg: return false); (if x.k == ekCol: nue = true); true)
    deepExpr(q.items[0].e, proc(x: Expr) = (if x.k == ekCol and not k.cols.interne(x.parts): nue = true))
    if nue: continue
    let z = Scalaire(sel: q, cles: k.cles)
    z.q = Select(frm: q.frm, where: k.loc, src: q.src, pos: q.pos)
    for i, x in k.cles: (z.q.items.add SelItem(e: x.dedans, alias: "$k" & $i); z.q.group.add x.dedans)
    z.q.items.add SelItem(e: q.items[0].e, alias: "$v")
    # sur aucune ligne : COUNT vaut 0, les autres NULL
    let faux = Expr(k: ekBin, op: "=", a: @[Expr(k: ekLit, val: iv(1), typ: ty(tInt)), Expr(k: ekLit, val: iv(0), typ: ty(tInt))], src: q.src, pos: q.pos, fin: q.pos)
    z.vide = Select(frm: q.frm, where: faux, items: q.items, src: q.src, pos: q.pos)
    result.add z
proc calculer(s: Sess, z: Scalaire, r: Rel, parent: Scope, level: int, c: Ctx) =
  ## prépare les valeurs ; compile les trouvera dans s.precalc
  let sc = Scope(cols: r.cols, parent: parent, level: level)
  var dehors: seq[CE]
  for k in z.cles: dehors.add s.compile(k.dehors, sc)
  let nf = s.filtres.len
  defer: s.filtres.setLen nf
  s.stat("sub" & $z.sel.pos, "Sous-requête", ""):
    let q = Select(items: z.q.items, frm: z.q.frm, where: z.q.where, group: z.q.group, src: z.q.src, pos: z.q.pos)
    s.filtreCles(q, z.cles, r, dehors, parent, level)
    let d = s.execSelect(q, Scope(level: level, parent: parent), c)
    if n != nil: n.outp += d.rows.len; n.detail = "corrélée, calculée une fois pour toutes les valeurs"; (if d.nd != nil: n.ent = @[d.nd])
    if not clesAccordees(dehors, d): return
    let p = Precalc(sel: z.sel, t: d.cols[^1].typ, defaut: s.execSelect(z.vide, Scope(level: level, parent: parent), c).rows.at(0)[][0])
    for k in z.cles: p.dehors.add k.dehors
    p.ix = initRIx()
    let nc = z.cles.len
    for i in 0 ..< d.rows.len:
      s.check
      var x = d.rows.take(i)
      let v = x[nc]
      x.setLen nc
      if x.anyIt(it.isNull): continue
      discard p.ix.lookup(hashRow(x), q, eqRow(p.cles[q], x))
      p.cles.add x; p.vals.add v
    s.precalc.add p
proc semiJointure(s: Sess, r: Rel, m: Semi, e: Expr, parent: Scope, level: int, c: Ctx): Rel =
  ## garde les lignes de r qui ont (ou n'ont pas) au moins une correspondance ; nil : à faire ligne par ligne
  let sc = Scope(cols: r.cols, parent: parent, level: level)
  var dehors: seq[CE]
  for k in m.cles: dehors.add s.compile(k.dehors, sc)
  let res = relOf(r.cols)
  var fait = false
  s.stat("semi" & $e.pos, (if m.non: "Hash Match (Anti Semi Join)" else: "Hash Match (Semi Join)"), ""):
    let nf = s.filtres.len
    defer: s.filtres.setLen nf
    let q = Select(items: m.q.items, frm: m.q.frm, where: m.q.where, src: m.q.src, pos: m.q.pos)
    s.filtreCles(q, m.cles, r, dehors, parent, level)
    let sd = Scope(level: level, parent: parent)
    let d = s.execSelect(q, sd, c, enCols = true)
    let ok = clesAccordees(dehors, d)
    var cols: seq[RCol]
    for i in 0 ..< m.cles.len: cols.add RCol(name: "$k" & $i, hidden: true, typ: d.cols[i].typ, nullable: true)
    for i, x in m.cols: cols.add x
    if ok and max(r.nb, d.nb) >= VecsMin and sures(m.reste) and m.cles.allIt(it.dehors.sure):
      var eq: seq[tuple[a, b: Expr, ns: bool]]
      for i, k in m.cles: eq.add (k.dehors, Expr(k: ekCol, parts: @["$k" & $i], src: q.src, pos: q.pos, fin: q.pos), false)
      # dans le reste, un nom désigne d'abord une colonne de la sous-requête : chacun reçoit un nom sans équivoque
      let (sint, tout) = (Scope(cols: cols, parent: parent, level: level), r.cols & cols)
      var ts = tout
      for i in 0 ..< ts.len: (ts[i].name = "\2" & $i; ts[i].alias = ""; ts[i].hidden = false)
      proc nommer(e: Expr): Expr =
        result = e
        if e.k == ekCol:
          var i = sint.findIn(e.parts)
          if i >= 0: i += r.cols.len else: i = Scope(cols: r.cols, level: level).findIn(e.parts)
          if i >= 0: (result = new Expr; result[] = e[]; result.parts = @["\2" & $i])
        elif e.a.len > 0:
          result = new Expr; result[] = e[]
          for x in result.a.mitems: x = nommer(x)
      var ks: seq[int]
      for i in 0 ..< r.cols.len: ks.add i
      let o = (try: s.joindreVecs(c, r, d, eq, m.reste.map(nommer), jInner, sc, sint, Scope(cols: ts, parent: parent, level: level), ks, level, nil, (if m.non: 2 else: 1)) except SqlErr: RenduV((false, nil, 0, 0)))
      if o.ok:
        fait = true
        res.cv = o.z
        if n != nil: n.par = max(n.par, o.par)
    if not fait: (s.enLignes(r); s.enLignes(d))
    if ok and not fait:
     enReserve(d.rows.len * (120 + 16 * m.cles.len)):
      fait = true
      var ix = initRIx()
      var cles: seq[Row]
      var tete: seq[int32]
      var suite = newSeq[int32](d.rows.len)
      for i in 0 ..< d.rows.len:
        s.check
        let x = d.rows.at(i)
        suite[i] = -1
        var k = newSeqOfCap[Value](m.cles.len)
        var nul = false
        for j in 0 ..< m.cles.len: (k.add x[][j]; (if k[j].isNull: nul = true))
        if nul: continue
        let g = ix.lookup(hashRow(k), q, eqRow(cles[q], k))
        if g < 0: (cles.add k; tete.add i.int32)
        elif m.reste.len > 0: (suite[i] = tete[g]; tete[g] = i.int32)
      let si = Scope(cols: cols, parent: sc, level: level + 1)
      var fs: seq[Fn]
      for x in m.reste: fs.add s.compile(x, si).f
      var k = newSeq[Value](m.cles.len)
      for i in 0 ..< r.rows.len:
        s.check
        c.cur[level] = r.rows.at(i)
        var nul, trouve = false
        for j in 0 ..< k.len: (k[j] = dehors[j].f(c); (if k[j].isNull: nul = true))
        if not nul:
          let g = ix.find(hashRow(k), q, eqRow(cles[q], k))
          if g >= 0:
            if fs.len == 0: trouve = true
            else:
              var j = tete[g]
              while j >= 0 and not trouve:
                c.cur[level + 1] = d.rows.at(j)
                trouve = true
                for f in fs: (if not f(c).isTrue: (trouve = false; break))
                j = suite[j]
        if trouve != m.non: res.rows.add r.rows.at(i)[]
    if fait:
      if n != nil:
        relier(n, res, r, d); n.lots = res.cv != nil
        n.read += r.nb + d.nb; n.outp += res.nb; n.kept += r.nb - res.nb
        var pt: seq[string]
        for k in m.cles: pt.add short(k.dehors.text, 60) & " = " & short(k.dedans.text, 60)
        for x in m.reste: pt.add short(x.text)
        n.detail = pt.join(" AND ")
  if fait: res else: nil

proc planGroup(s: Sess, srcs: seq[Src], preds: var seq[Pred], parent: Scope, level: int, c: Ctx, need, after: HashSet[string], u: var int, enCols = false): Rel =
  ## enCols : l'appelant accepte des lignes rangées en colonnes
  defer: (if not enCols and result != nil and result.cv != nil: s.enLignes(result))
  var units: seq[Unit]
  let (lim, ordre, sansNul) = (s.limite, s.ordre, s.sansNul)
  s.limite = 0; s.ordre = @[]; s.sansNul = false
  let dif = s.differe and s.dry == 0
  s.differe = false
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
  if s.dry == 0: (for p in preds: p.e.proprietes(proc(q: seq[string]): bool = units.unitOf(q, true) >= 0))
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
  for i in 0 ..< act.len:
    if act[i].e.k == ekOr and act[i].us.card > 1 and not act[i].optional:
      for e in deduits(act[i].e, units):
        var unk = false
        act.add Pred(e: e, us: units.unitsOf(e, unk))
  # condition sans colonne (where 1 = 0, @p is null) : elle se juge avant de lire quoi que ce soit
  if s.dry == 0:
    for p in act:
      if p.used or p.optional or p.us != {} or not p.e.constante: continue
      try:
        let v = s.compile(p.e, Scope(parent: parent, level: level)).f(c)
        p.used = true
        if not v.isTrue: (for un in units: un.rel = relOf(un.cols))
      except SqlErr: discard
  var semis: seq[tuple[m: Semi, z: seq[Scalaire], p: Pred]]
  if s.dry == 0 and not srv.cfg.sansLots and units.anyIt(it.tbl != nil and it.rel == nil and it.tbl.live > SousGrande or it.rel != nil and it.rel.nb > SousGrande):
    for p in act:
      if p.used or p.optional: continue
      if p.e.k == ekInSub:
        let e = s.enEnsemble(p.e, parent, level, c)
        if e != nil:
          var unk = false
          p.e = e
          p.us = units.unitsOf(e, unk)
      elif lim == 0:
        let m = s.enSemi(p.e, units, parent, level)
        if m != nil: (semis.add (m, @[], p); p.used = true)
        elif p.e.hasSel and not s.masques:
          let z = s.enScalaires(p.e, units, parent, level)
          if z.len > 0: (semis.add (nil, z, p); p.used = true)
  # filtres propres à une source
  var own = newSeq[seq[Expr]](units.len)
  proc correlee(e: Expr): bool =
    ## contient une sous-requête qui dépend de la ligne : la rejouer coûte cher, mieux vaut écarter d'abord des lignes par les jointures
    var oui = false
    walk(e, proc(x: Expr): bool =
      if x.sel != nil: deepCols(x.sel, proc(y: Expr) = (if y.k == ekCol and units.unitOf(y.parts, true) >= 0: oui = true))
      true)
    oui
  for p in act:
    if p.us.card == 1 and not p.used:
      for k in p.us:
        if units.len > 1 and units[k].tbl != nil and units[k].rel == nil and units[k].tbl.live > GrandeTable and act.anyIt(it.us.card > 1 and k in it.us) and p.e.correlee: p.tard = true
        else: (own[k].add p.e; p.used = true)
  if lim > 0 and semis.len == 0 and units.len == 1 and units[0].tbl != nil and act.allIt(it.used) and preds.allIt(it.used): (units[0].lim = lim; units[0].ordre = ordre; units[0].sansNul = sansNul)
  let allP = preds
  var enCours: seq[Expr]                # conditions de la jointure que l'on prépare
  proc remNames(): HashSet[string] =
    ## noms encore utiles : à l'appelant, et aux conditions qui restent à juger
    result = after
    for p in act: (if not p.used: namesE(p.e, result))
    for x in semis: namesE(x.p.e, result)
    for p in allP: (if p.optional and not p.used: namesE(p.e, result))
  template ready(i: int) =
    let un = units[i]
    if un.rel == nil:
      var ut = remNames()
      for e in enCours: namesE(e, ut)
      un.rel = s.scan(un, own[i], parent, level, c, nil, (enCols or units.len > 1) and not s.masques, ut); own[i] = @[]
    elif own[i].len > 0:
      un.rel = s.filter(un.rel, own[i], parent, level, c, un.src.alias); own[i] = @[]
  if dif and semis.len == 0 and units.len == 1 and units[0].tbl != nil and units[0].rel == nil and units[0].lim == 0 and s.candidats.t == nil and act.allIt(it.used):
    let (un, filtres) = (units[0], own[0])
    let rd = Rel(cols: un.cols)
    rd.plus = proc(z: RootRef): Rows = (let y = s.scan(un, filtres, parent, level, c, Puits(z)); rd.nd = y.nd; y.rows)
    return rd
  for i, un in units:
    var part = 1.0
    if un.rel == nil and own[i].len > 0 and units.len > 1 and s.dry == 0 and parent == nil and un.tbl.live > GrandeTable and un.asOf < 0 and un.hints.len == 0 and s.candidats.t == nil and sures(own[i]):
      # grande table : la lire tout de suite garderait en mémoire des lignes que la jointure écartera
      part = s.partGardee(un, own[i], parent, level)
      # s'il en reste peu, autant les lire : leurs clés filtreront les tables plus grandes
      if part * un.tbl.live.float <= 3 * GrandeTable.float: (part = 1; ready(i))
    elif un.rel != nil or own[i].len > 0 or units.len == 1: ready(i)
    un.est = (if un.rel != nil: max(un.rel.nb.float, un.rel.est) else: un.tbl.live.float * part)
  # départ : la plus petite source reliée
  var cur: set[uint8]
  var best = -1
  for i in 0 ..< units.len: (if best < 0 or units[i].est < units[best].est: best = i)
  if units.len == 0: return Rel(rows: @[newSeq[Value]()])
  ready(best)
  result = units[best].rel
  cur.incl uint8(best)
  let nf0 = s.filtres.len
  defer: s.filtres.setLen nf0
  var ndv: Table[string, float]
  var res0: Rel
  proc rendu(i: int): float =
    ## lignes attendues après avoir joint la source i : une petite source peut multiplier les lignes, une grande les réduire
    let un = units[i]
    result = max(1.0, units[i].est) * max(1.0, max(res0.nb.float, res0.est))
    var cs: seq[int]
    var cols: seq[string]
    for p in act:
      if p.used or uint8(i) notin p.us or not (p.us <= cur + {uint8(i)}): continue
      var ns = false
      let (a, b) = s.eqSides(p.e, ns)
      if a == nil: continue
      var k1 = false
      let m = (if units.unitsOf(a, k1) == {uint8(i)}: a else: b)
      if m.k != ekCol: continue
      if un.tbl != nil: (let c = un.tbl.colIdx(m.parts[^1]); (if c >= 0 and c notin cs: cs.add c))
      cols.add lc(m.parts[^1])
    if cs.len == 0: return max(1.0, units[i].est) * (if cols.len == 0: max(1.0, res0.nb.float) else: 1.0) + res0.nb.float
    cs.sort
    let cle = $i & ":" & cs.join(",")
    if cle notin ndv: ndv[cle] = valeursDistinctes(un.tbl, cs)
    result = result / max(1.0, ndv[cle])
  while cur.card < units.len:
    res0 = result
    var relies: seq[int]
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
      if link: relies.add i
    if (s.dry == 0 or s.estime) and relies.len > 1 and relies.anyIt(units[it].est * max(1.0, max(result.nb.float, result.est)) > GrandeTable.float):
      var mieux = Inf
      for i in relies:
        let v = rendu(i)
        if v < mieux * 0.999: (mieux = v; bi = i)
    let un = units[bi]
    let prevu = (if s.estime and un.tbl != nil: max(1.0, rendu(bi)) else: 0.0)
    cur.incl uint8(bi)
    var eq: seq[tuple[a, b: Expr, ns: bool]]
    var rest: seq[Expr]
    for p in act:
      if p.used or p.tard or not (p.us <= cur): continue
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
    enCours = rest
    for e in eq: enCours.add [e.a, e.b]
    # par lots, lire toute la table en ne gardant que les clés cherchées coûte moins qu'une recherche par ligne, sauf s'il y en a peu
    let avecLots = not srv.cfg.sansLots and un.rel == nil and un.tbl.live >= max(VecsMin, 10_000) and not un.rid and lim == 0 and s.lecture(un.tbl, un.hints, false).k in {lecLibre, lecSale, lecValide} and (un.tbl.chg.len == 0 and un.tbl.mass == nil or s.lecture(un.tbl, un.hints, false).k == lecLibre)
    var ix: Index
    let lignesG = max(result.nb, result.est.int)
    s.prevu = prevu
    if un.rel == nil and (s.dry == 0 or s.estime) and un.tbl.live > (if avecLots: (if eq.allIt(it.b.k == ekCol and un.tbl.colIdx(it.b.parts[^1]) >= 0 and un.tbl.cols[un.tbl.colIdx(it.b.parts[^1])].typ.id in Ints): 400 else: 32) else: 4) * lignesG and eq.len > 0 and s.lecture(un.tbl, un.hints, un.rid and not un.ridLu).k != lecSerie and not (s.lecture(un.tbl, un.hints, un.rid and not un.ridLu).k == lecVersion and (un.tbl.vers.len > 0 or un.tbl.anc.len > 0 or (un.tbl.chg.len > 0 or un.tbl.mass != nil) and un.tbl.autres(s.id))):
      for x in un.tbl.ixs:
        if x.column or x.disabled or x.filter != nil or x.keys.len == 0: continue
        var m = 0
        for k in x.keys:
          var h = false
          for e in eq: (if e.b.k == ekCol and not e.ns and ciEq(e.b.parts[^1], un.tbl.cols[k.c].name) and s.cleUtile(e.a, un.tbl.cols[k.c].typ, Scope(cols: result.cols, parent: parent, level: level)): h = true)
          if not h: break
          inc m
        if m == x.keys.len: (ix = x; break)
        if m > 0 and ix == nil and un.tbl.onTree(x) and un.tbl.density(x, m) * lignesG.float * 4 < un.tbl.live.float: ix = x
    let dernier = dif and semis.len == 0 and cur.card == units.len and act.allIt(it.used)       # les lignes jointes iront tout droit dans l'agrégat
    proc colonnesJointes(l: Rel): seq[RCol] =
      let tout = l.cols & un.cols
      for k in keep(tout, af): result.add tout[k]
    if ix != nil and dernier:
      let (g, filtres) = (result, own[bi])
      let rd = Rel(cols: g.colonnesJointes)
      rd.plus = proc(z: RootRef): Rows = (let y = s.indexJoin(g, un, ix, eq, filtres, rest, parent, level, c, af, Puits(z)); rd.nd = y.nd; y.rows)
      result = rd
    elif ix != nil: result = s.indexJoin(result, un, ix, eq, own[bi], rest, parent, level, c, af)
    else:
      if un.rel == nil and s.dry == 0 and un.tbl.live > GrandeTable div 2 and result.nb < un.tbl.live and s.candidats.t == nil:
        # les clés déjà jointes, puis celles des petites sources déjà lues qui attendent leur tour
        var par: seq[tuple[r: Rel, a, b: Expr]]
        for e in eq: (if not e.ns: par.add (result, e.a, e.b))
        for p in act:
          if p.used or uint8(bi) notin p.us or p.us.card != 2: continue
          var ns, k1 = false
          let (a, b) = s.eqSides(p.e, ns)
          if a == nil or ns: continue
          for j in p.us:
            if j.int == bi or units[j].rel == nil or units[j].rel.nb >= un.tbl.live: continue
            let (ua, ub) = (units.unitsOf(a, k1), units.unitsOf(b, k1))
            if ua == {j} and ub == {uint8(bi)}: par.add (units[j].rel, a, b)
            elif ub == {j} and ua == {uint8(bi)}: par.add (units[j].rel, b, a)
        var tris: seq[tuple[part: float, i: int, e: Expr]]
        for e in par:
          if e.b.k != ekCol: continue
          let k = un.tbl.colIdx(e.b.parts[^1])
          if k < 0 or un.tbl.cols[k].typ.id notin Ints or s.compile(e.a, Scope(cols: e.r.cols, parent: parent, level: level)).t.id notin Ints: continue
          let cles = s.reunirCles(e.r, e.a, parent, level)
          let part = un.tbl.partDe(k, cles)
          if part > 0.75: continue
          s.filtres.add cles
          let t = new string
          t[] = e.b.parts[^1] & " parmi les clés de la jointure"
          tris.add (part, tris.len, Expr(k: ekFunc, s: "\1dans", parts: @["\1dans"], a: @[e.b], slot: s.filtres.len - 1, src: t, pos: 0, fin: t[].len))
        # le filtre qui écarte le plus passe d'abord : les colonnes des autres ne sont lues que pour ce qui reste
        tris.sort(proc(a, b: auto): int = (result = cmp(a.part, b.part); (if result == 0: result = cmp(a.i, b.i))))
        for x in tris: own[bi].add x.e
      ready(bi)
      s.filtres.setLen nf0
      let nom = (if un.src.alias != "": un.src.alias else: "(groupe)")
      if dernier:
        let g = result
        let rd = Rel(cols: g.colonnesJointes)
        rd.plus = proc(z: RootRef): Rows = (let y = s.enLignes(s.hashJoin(g, un.rel, eq, rest, jInner, parent, level, c, af, nom, Puits(z))); rd.nd = y.nd; y.rows)
        result = rd
      else: result = s.hashJoin(result, un.rel, eq, rest, jInner, parent, level, c, af, nom)
  var last: seq[Expr]
  for p in act: (if not p.used: (p.used = true; last.add p.e))
  if last.len > 0: result = s.filter(result, last, parent, level, c, "")
  for x in semis:
    # peu de lignes : une recherche par ligne coûte moins que de préparer tout l'autre côté
    if x.m == nil:
      let np = s.precalc.len
      try:
        for z in x.z: (if s.vautLaPeine(z.q, result.nb): s.calculer(z, result, parent, level, c))
        result = s.filter(result, @[x.p.e], parent, level, c, "")
      finally: s.precalc.setLen np
      continue
    let y = (if result.nb > SousGrande div 10 and s.vautLaPeine(x.m.q, result.nb): s.semiJointure(result, x.m, x.p.e, parent, level, c) else: nil)
    result = (if y != nil: y else: s.filter(result, @[x.p.e], parent, level, c, ""))
  discard n0

proc filter(s: Sess, r: Rel, preds: seq[Expr], parent: Scope, level: int, c0: Ctx, label: string): Rel =
  let c = if c0 == nil: newCtx(s) else: c0
  let sc = Scope(cols: r.cols, parent: parent, level: level)
  result = relOf(r.cols)
  let res = result
  s.stat("filter" & label & $(if preds.len > 0: preds[0].pos else: 0), "Filter", label):
    var fs: seq[Fn]
    for p in preds: fs.add s.compile(p, sc).f
    var fait = 0
    if r.cv != nil and s.dry == 0 and sures(preds):
      let o = s.filtrerVecs(r, preds, sc, level, c)
      if o.ok:
        res.cv = o.z
        fait = max(1, o.par)
        if n != nil: n.par = max(n.par, fait)
    if res.cv == nil: s.enLignes(r)
    let dop = (if res.cv != nil: 1 elif sures(preds): s.degre(r.rows.len) else: 1)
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
    if s.estime: res.est = max(1.0, r.est * 0.3)
    if n != nil:
      relier(n, res, r); n.lots = res.cv != nil
      n.read += r.nb; n.outp += res.nb; n.kept += r.nb - res.nb
      var pt: seq[string]
      for p in preds: pt.add short(p.text)
      n.detail = pt.join(" AND ")

# ---- agrégats ----
type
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
  of "COUNT", "GROUPING_ID", "CHECKSUM_AGG": ty(tInt)
  of "GROUPING": ty(tTiny)
  of "COUNT_BIG", "APPROX_COUNT_DISTINCT": ty(tBig)
  of "SUM", "AVG":
    if t.id in {tTiny, tSmall, tInt, tBit, tNull}: ty(tInt)
    elif t.id == tBig: t
    elif t.id == tDec: ty(tDec, t.len, 38, (if fn == "SUM": t.scale else: max(t.scale, 6)))
    elif t.id in {tMoney, tSmallMoney}: ty(tMoney)
    elif t.id in {tReal, tFloat}: ty(tFloat)
    else: raise err(8117, "Operand data type " & t.baseName & " is invalid for " & fn.toLowerAscii & " operator.")
  of "MIN", "MAX": (comparable(t); t)
  of "UNIONAGGREGATE", "COLLECTIONAGGREGATE", "CONVEXHULLAGGREGATE", "ENVELOPEAGGREGATE":
    if t.id notin Geos + {tNull}: raise err(8117, "Operand data type " & t.baseName & " is invalid for " & fn & " operator.")
    t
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
  of "UNIONAGGREGATE", "COLLECTIONAGGREGATE", "CONVEXHULLAGGREGATE", "ENVELOPEAGGREGATE": a.strs.add (Row(@[]), v.s)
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
  of "UNIONAGGREGATE", "COLLECTIONAGGREGATE", "CONVEXHULLAGGREGATE", "ENVELOPEAGGREGATE": return geoAgrege(a.strs.mapIt(it.s), d.e.s, d.t.id == tGeog)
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
proc pur(e: Expr): bool =
  ## calcul pur sur des clés et des agrégats déjà connus
  if e == nil or e.isAgg: return true
  if e.a.len == 0: return e.sure
  let n = Expr(k: e.k, op: e.op, s: e.s, parts: e.parts, typ: e.typ, sel: e.sel, over: e.over)
  if not n.sure: return false
  for x in e.a: (if not x.pur: return false)
  true
proc decoulent(s: Sess, q: Select, sc: Scope, on: seq[bool], attendu: var int): seq[bool] =
  ## parmi les clés du GROUP BY, celles que les autres déterminent : le nom d'un client, quand son numéro est là. Une clé primaire fixe toutes
  ## les colonnes de sa table ; une égalité du WHERE transmet cette connaissance d'une table à l'autre
  result = newSeq[bool](q.group.len)
  type Col = tuple[u, c: int]
  var us: seq[tuple[t: Tbl, al: string]]
  var eg: seq[Expr]
  var autres, ext = false
  proc voir(x: Src) =
    if x == nil: return
    case x.k
    of tsJoin:
      if x.jk notin {jInner, jCross}: ext = true
      voir x.l; voir x.r
      conj(x.on, eg)
    of tsName:
      let t = (if x.asOf != nil or x.asOfAll or x.parts.len == 1 and (sc.parent.findCte(lc(x.parts[0])) != nil or q.ctes.anyIt(ciEq(it.name, x.parts[0])) or s.frame != nil and (s.frame.ins != nil or s.frame.del != nil)): nil
        else: (try: s.findTbl(x.parts) except SqlErr: nil))
      if t == nil or t.isView: autres = true
      else: us.add (t, (if x.alias != "": x.alias else: t.name))
    else: autres = true
  for x in q.frm: voir x
  for x in us: attendu = max(attendu, x.t.live)
  if on.countIt(it) < 2: return
  if ext: eg = @[]
  conj(q.where, eg)
  proc col(e: Expr): Col =
    result = (-1, -1)
    if e.k != ekCol or e.parts.len == 0 or e.parts.len > 2 or autres and e.parts.len < 2: return
    for i, x in us:
      if e.parts.len == 2 and not ciEq(e.parts[0], x.al): continue
      let k = x.t.colIdx(e.parts[^1])
      if k < 0: continue
      if result.u >= 0: return (-1, -1)
      result = (i, k)
  var ks: seq[Col]
  for j, e in q.group: ks.add (if on[j]: col(e) else: (-1, -1))
  var liens: seq[tuple[a, b: Col]]
  for e in eg:
    if e.k != ekBin or e.op != "=": continue
    let (a, b) = (col(e.a[0]), col(e.a[1]))
    # deux textes « égaux » peuvent s'écrire autrement : seuls les nombres entiers et les dates transmettent leur valeur exacte
    if a.u >= 0 and b.u >= 0 and us[a.u].t.cols[a.c].typ.id == us[b.u].t.cols[b.c].typ.id and us[a.u].t.cols[a.c].typ.id in Ints + {tDate}: liens.add (a, b)
  proc sait(depart: seq[Col], but: Col): bool =
    var su: HashSet[Col]
    var tables: set[uint8]
    for x in depart: (if x.u >= 0: su.incl x)
    var bouge = true
    while bouge:
      if but in su or but.u.uint8 in tables: return true
      bouge = false
      for (a, b) in liens:
        let (ka, kb) = (a in su or a.u.uint8 in tables, b in su or b.u.uint8 in tables)
        if ka != kb: (su.incl (if ka: b else: a); bouge = true)
      for i, x in us:
        if i.uint8 in tables: continue
        for ix in x.t.ixs:
          if not ix.pk or ix.disabled or ix.keys.len == 0: continue
          if ix.keys.allIt((u: i, c: it.c) in su): (tables.incl i.uint8; bouge = true)
  if us.len == 0 or us.len > 200: return
  # on écarte d'abord les textes, puis les dernières clés
  for tour in 0 .. 1:
    for j in countdown(ks.high, 0):
      if ks[j].u < 0 or result[j]: continue
      let nombre = us[ks[j].u].t.cols[ks[j].c].typ.id in Ints
      if nombre != (tour == 1): continue
      var reste: seq[Col]
      for y in 0 ..< ks.len: (if y != j and on[y] and not result[y]: reste.add ks[y])
      if sait(reste, ks[j]): result[j] = true

proc creerPuits(s: Sess, q: Select, sc: Scope, c: Ctx, level: int, defs: seq[AggDef], on: seq[bool]): Puits =
  ## le plan par lots de cet agrégat
  let p = newProg(sc, level, c)
  result = Puits(p: p, passes: 1)
  for j, e in q.group:
    if not on[j]: continue
    var r = s.lotir(p, e)
    if p.ops[r].k != voCol and p.ops[r].cl == vcDT: r = s.parLigne(p, e, vcBoite, s.compile(e, sc))       # date ou heure : la valeur le retient
    result.cles.add r
    if p.ops[r].cl == vcBoite: inc result.nb
  result.un = result.cles.len == 0
  result.attendu = 1_000_000
  let dec = s.decoulent(q, sc, on, result.attendu)
  var j0 = 0
  for j in 0 ..< on.len:
    if not on[j]: continue
    if not dec[j]: (result.dures.add j0; result.masque = result.masque or (1'i64 shl j0))
    inc j0
  var pos = GCle + result.cles.len + 1
  for d in defs:
    var a = VAgg(pos: pos)
    if d.f == nil: discard
    elif d.e.a.len == 0 or d.e.a[0].k == ekStar: a.pos = GNb
    else:
      var r = s.lotir(p, d.e.a[0])
      let cl = p.ops[r].cl
      case d.e.s
      of "COUNT", "COUNT_BIG":
        if d.e.dist:
          if p.ops[r].k != voCol and cl == vcDT: r = s.parLigne(p, d.e.a[0], vcBoite, s.compile(d.e.a[0], sc))
          a.k = 'd'; a.bo = result.nbd
          inc result.nbd
        else: a.k = 'n'
        pos += 1
      of "SUM", "AVG":
        if cl notin {vcInt, vcDec, vcFlt}: return nil
        if cl == vcFlt: (a.k = 'f'; pos += 2; result.serie = true) else: (a.k = 's'; pos += 3)
      else:
        if p.ops[r].k != voCol and cl == vcDT: r = s.parLigne(p, d.e.a[0], vcBoite, s.compile(d.e.a[0], sc))
        a.k = (if d.e.s == "MIN": 'm' else: 'M')
        if p.ops[r].cl == vcBoite: (a.k = (if d.e.s == "MIN": 'b' else: 'B'); a.bo = result.nbo; inc result.nbo)
        pos += 2
      a.r = r
    result.aggs.add a
  result.w = pos

proc sansGroupe(s: Sess, e: Expr, g: Scope): Expr =
  ## l'expression, où clés et agrégats déjà calculés deviennent de simples colonnes : celles de porteeGroupes
  if e == nil or e.k in {ekLit, ekVar, ekSlot}: return e
  let x = g.slots.getOrDefault(s.canon(e, g), (-1, ty(tNull)))
  if x.i >= 0: return Expr(k: ekCol, parts: @["\3" & $x.i], src: e.src, pos: e.pos, fin: e.fin)
  if e.a.len == 0: return e
  result = new Expr
  result[] = e[]
  for y in result.a.mitems: y = s.sansGroupe(y, g)
proc colonnesGroupes(g: Scope): seq[RCol] =
  result = newSeq[RCol](g.slots.len)
  for x in g.slots.values: (if x.i < result.len: result[x.i] = RCol(name: "\3" & $x.i, typ: x.t, nullable: true))
proc remplir(w: Ouvrier, z: Puits, g: VGroupes, o: Cols, ordre: seq[int32], bo: seq[int], cols: seq[RCol], defs: seq[AggDef], nk, a, b: int) =
  ## colonnes des groupes ordre[a ..< b]
  w.verifier
  for j in 0 ..< nk:
    let v {.cursor.} = o.v[j]
    if v.cl == vcBoite: (for i in a ..< b: v.vals.l[i] = g.cles[ordre[i].int * z.nb + bo[j]])
    else:
      for i in a ..< b:
        let q = ordre[i].int * z.w + GCle
        v.i[i] = g.m[q + j]
        v.nul[i] = uint8((g.m[q + nk] shr j) and 1)
        if v.nul[i] != 0: v.i[i] = 0
  for k, d in defs:
    w.verifier
    let v {.cursor.} = o.v[nk + k]
    let x = z.aggs[k]
    let t = cols[nk + k].typ
    if d.e.s.startsWith("COUNT") and v.cl == vcInt and x.k in {'\0', 'n', 'd'}:
      for i in a ..< b: v.i[i] = g.m[ordre[i].int * z.w + x.pos]
    elif d.e.s == "SUM" and x.k == 's' and v.cl in {vcInt, vcDec} and v.cl == z.p.ops[x.r].cl and (v.cl == vcInt or z.p.ops[x.r].ech == t.scale):
      for i in a ..< b:
        let q = ordre[i].int * z.w + x.pos
        v.i[i] = g.m[q + 1]
        if g.m[q] == 0: (v.nul[i] = 1; v.i[i] = 0)
        elif g.m[q + 2] != ashr(g.m[q + 1], 63) or t.id == tInt and (v.i[i] > 2147483647 or v.i[i] < -2147483648): abandonner()
    else:
      for i in a ..< b:
        var y = z.cumul(g, ordre[i], k, d.rt)
        let u = y.accEnd(d)
        if v.cl == vcBoite: v.vals.l[i] = u
        elif u.kind == vNull: (v.nul[i] = 1; v.i[i] = 0)
        elif not u.enLot(v.cl, t.scale, v.i[i]): abandonner()
proc groupesEnVecs(s: Sess, z: Puits, ordre: seq[int32], cols: seq[RCol], defs: seq[AggDef], nk, dop: int, c: Ctx): Cols =
  ## les groupes, rangés en colonnes ; nil si une valeur ne s'y prête pas
  let n = ordre.len
  if cols.len != nk + defs.len or z.cles.len != nk or not placeVecs(n * 9 * cols.len): return nil
  let o = Cols(n: n)
  for x in cols:
    if x.name == "": return nil
    let v = Vec(cl: classeDe(x.typ))
    if v.cl == vcBoite: v.vals = Vals(l: newSeq[Value](n)) else: (v.i = grande[int64](n); v.nul = newSeq[uint8](n))
    o.v.add v
  var bo = newSeq[int](nk)
  var b = 0
  for j, q in z.cles:
    if (z.p.ops[q].cl == vcBoite) != (o.v[j].cl == vcBoite): return nil
    if o.v[j].cl == vcDec and z.p.ops[q].ech != cols[j].typ.scale: return nil
    if o.v[j].cl == vcBoite: (bo[j] = b; inc b)
  if s.repartirLignes(c, max(1, dop), n, proc(w: Ouvrier, m, a, b: int) = w.remplir(z, z.g[0], o, ordre, bo, cols, defs, nk, a, b)) == 0: return nil
  o.compterOctets
  o

proc groupBy(s: Sess, q: Select, r: Rel, aggs: seq[Expr], sc: Scope, c: Ctx, level: int, enCols = false): tuple[r: Rel, sc: Scope, avant: int] =
  ## avant : nombre de groupes, si HAVING a déjà été appliqué ; -1 sinon
  let g = Scope(parent: sc.parent, level: level, grouped: true, partiel: q.groupSets.len > 0, base: sc, slots: initTable[string, tuple[i: int, t: SqlType]]())
  var keys: seq[CE]
  var kcan: seq[string]
  for e in q.group:
    if e.k == ekLit: raise err(164, "Each GROUP BY expression must contain at least one column that is not an outer reference.")
    let cn = s.canon(e, sc)
    keys.add s.compile(e, sc); kcan.add cn
    if keys[^1].t.id in Opaques: raise err(249, "The type \"" & keys[^1].t.baseName & "\" is not comparable. It cannot be used in the GROUP BY clause.")
    g.slots[cn] = (keys.len - 1, keys[^1].t)
  var defs: seq[AggDef]
  for e in aggs:
    let cn = s.canon(e, sc)
    if cn in g.slots: continue
    let d = if e.s in ["GROUPING", "GROUPING_ID"]: AggDef(e: e, rt: ty(if e.s == "GROUPING": tTiny else: tInt)) else: s.mkAgg(e, sc)
    d.k = cn
    g.slots[cn] = (keys.len + defs.len, d.rt)
    defs.add d
  let res = Rel()
  let work = workMem()
  var spilt = 0
  # par lots : les agrégats dont les morceaux se réunissent sans changer le moindre chiffre, et les sommes de réels sur un seul fil
  let fusible = s.dry == 0 and not srv.cfg.sansLots and keys.len <= 16 and q.group.sures and defs.allIt((not it.e.dist or it.e.s in ["COUNT", "COUNT_BIG", "MIN", "MAX"] and it.e.a.len == 1 and it.e.a[0].k != ekStar) and (it.e.a.len == 1 and it.e.a[0].k == ekStar or it.e.a.sures) and
    (it.e.s in ["COUNT", "COUNT_BIG", "MIN", "MAX", "GROUPING", "GROUPING_ID"] or it.e.s in ["SUM", "AVG"] and it.t.id in Ints + Decs + {tFloat, tReal}))
  let tri = (if q.having != nil and fusible and q.having.pur: s.compile(q.having, g).f else: nil)
  var avant = (if tri != nil: 0 else: -1)
  var lues = 0
  var sets = q.groupSets
  if sets.len == 0: sets = @[q.group]
  proc surs(st: seq[Expr]): seq[bool] =
    result = newSeq[bool](keys.len)
    for e in st: (let k = kcan.find(s.canon(e, sc)); (if k >= 0: result[k] = true))
  # les fermetures d'un puits tiennent toutes les variables d'ici, lui compris : sans les couper, rien ne serait jamais rendu
  var ouverts: seq[Puits]
  defer:
    for z in ouverts: (z.clore = nil; z.refaire = nil; z.trier = nil; z.g = @[])
  proc puits(st: seq[Expr]): Puits =
    ## l'agrégat par lots de cet ensemble de clés, avec ce qui en écrit le résultat
    let on = surs(st)
    result = s.creerPuits(q, sc, c, level, defs, on)
    if result == nil: return
    ouverts.add result
    let adresse = cast[pointer](result)              # sans compter : le puits possède ces deux fermetures
    result.lim = work div max(1, s.degre(high(int) div 2))
    result.large = (if srv.cfg.workKb > 0: 0 else: pool.limit div 2 div max(1, s.degre(high(int) div 2)))      # recommencer en plusieurs passes coûte bien plus que des pages évincées
    var fixes: seq[Value]
    for d in defs:
      if d.e.s == "GROUPING": fixes.add iv(int(not on[kcan.find(s.canon(d.e.a[0], sc))]))
      elif d.e.s == "GROUPING_ID":
        var m = 0
        for x in d.e.a: m = m * 2 + int(not on[kcan.find(s.canon(x, sc))])
        fixes.add iv(m)
      else: fixes.add Null
    result.filable = tri != nil and sets.len == 1 and result.dures.len == 1 and not result.serie and result.nb + result.nbo + result.nbd == 0 and result.p.ops[result.cles[result.dures[0]]].k == voCol and result.p.ops[result.cles[result.dures[0]]].cl in {vcInt, vcDT, vcDec}
    if result.filable:
      # HAVING, préparé pour juger mille groupes à la fois
      let cols = g.colonnesGroupes
      if cols.len != keys.len + defs.len or cols.anyIt(it.name == "" or classeDe(it.typ) == vcBoite) or (0 ..< keys.len).anyIt(classeDe(cols[it].typ) == vcDec and result.p.ops[result.cles[it]].ech != cols[it].typ.scale): result.filable = false
      else:
        let ph = newProg(Scope(cols: cols, parent: sc.parent, level: level), level, c)
        let fh = s.predicat(ph, s.sansGroupe(q.having, g))
        var etats = newSeq[tuple[vm: VM, o: Cols, l: seq[int32]]](coeursMax + 1)
        let bo = newSeq[int](keys.len)
        result.trier = proc(w: Ouvrier, g: VGroupes, a, b: int, bons: var seq[int32]) =
          let z {.cursor.} = cast[Puits](adresse)
          let e = addr etats[w.k]
          if e.vm == nil:
            e.o = Cols(n: LotN)
            for x in cols: e.o.v.add Vec(cl: classeDe(x.typ), i: newSeq[int64](LotN), nul: newSeq[uint8](LotN))
            e.vm = newVM(ph, Ctx(s: w.c.s, cur: w.c.cur), nil)
            e.vm.cv[0] = e.o
            for k in 0 ..< cols.len: e.vm.vq.add (0, k)
            e.l = newSeq[int32](LotN)
          var i = a
          while i < b:
            let n = min(LotN, b - i)
            for j in 0 ..< n: e.l[j] = int32(i + j)
            for v in e.o.v: zeroMem(addr v.nul[0], n)
            w.remplir(z, g, e.o, e.l, bo, cols, defs, keys.len, 0, n)
            e.vm.placer(0, n)
            e.vm.calculer(fh)
            let r = e.vm.r[fh].b
            for j in 0 ..< n: (if r[j] == 1: bons.add int32(i + j))
            i += n
    let n0 = res.rows.len
    let a0 = avant
    result.refaire = proc() = (res.cv = nil; res.rows.setLen n0; (if n0 == 0: res.rows = nil); avant = a0)
    result.clore = proc(k: int) =
      let z {.cursor.} = cast[Puits](adresse)
      let n = z.g[0].n
      # HAVING d'abord, tant que les groupes sont en désordre : il en reste souvent trop peu pour que les ranger coûte
      if tri != nil and n >= VecsMin and sets.len == 1 and defs.allIt(it.f != nil or it.e.s.startsWith("COUNT")):
        let dop = s.degre(n)
        let x = Rel(cols: g.colonnesGroupes)
        let cv = s.groupesEnVecs(z, toSeq(0'i32 ..< n.int32), x.cols, defs, keys.len, dop, c)
        if cv != nil:
          let v = Vec(cl: vcInt, i: grande[int64](n))
          for i in 0 ..< n: v.i[i] = z.g[0].m[i * z.w + GPrem]
          cv.v.add v
          let nk = x.cols.len
          x.cols.add RCol(name: "\3rang", typ: ty(tBig))
          x.cv = cv
          let o = s.filtrerVecs(x, @[s.sansGroupe(q.having, g)], Scope(cols: x.cols, parent: sc.parent, level: level), level, c)
          if o.ok:
            var l = newSeq[tuple[r: int64, i: int32]](o.z.n)
            for i in 0 ..< l.len: l[i] = (o.z.v[nk].i[i], i.int32)
            l.sort
            var rs = l.mapIt(it.i)
            x.cols.setLen nk
            avant += n + z.ecartes
            if z.passes > 1:
              let y = Rel(cols: x.cols)
              y.cv = s.cueillir(c, [o.z, Cols(nil)], [addr rs, nil], (0 ..< nk).mapIt((c: 0, k: it)), rs.len, s.degre(rs.len))
              s.enLignes(y)
              res.rows.joindre(y.rows)
              z.g = @[]
              return
            res.cols = x.cols
            res.cv = s.cueillir(c, [o.z, Cols(nil)], [addr rs, nil], (0 ..< nk).mapIt((c: 0, k: it)), rs.len, s.degre(rs.len))
            z.g = @[]
            if not enCols: (s.enLignes(res); res.cols = @[])
            return
      let ordre = z.parRang
      proc ligne(i: int): Row =
        let k = z.clesDe(i)
        result = newSeqOfCap[Value](keys.len + defs.len)
        var j = 0
        for x in on: (if x: (result.add k[j]; inc j) else: result.add Null)
        for a, d in defs:
          if fixes[a].kind != vNull: result.add fixes[a]
          else: (var v = z.cumul(z.g[0], i, a, d.rt); result.add v.accEnd(d))
      if tri != nil: avant += ordre.len + z.ecartes
      let dop = s.degre(ordre.len)
      if (enCols or tri != nil) and z.passes == 1 and ordre.len >= VecsMin and sets.len == 1 and defs.allIt(it.f != nil or it.e.s.startsWith("COUNT")):
        # beaucoup de groupes : HAVING et la suite se calculent aussi par lots
        let x = Rel(cols: g.colonnesGroupes)
        x.cv = s.groupesEnVecs(z, ordre, x.cols, defs, keys.len, dop, c)
        if x.cv != nil:
          let o = (if tri == nil: (true, Cols(x.cv), 1) else: s.filtrerVecs(x, @[s.sansGroupe(q.having, g)], Scope(cols: x.cols, parent: sc.parent, level: level), level, c))
          if o[0]:
            res.cols = x.cols; res.cv = o[1]
            z.g = @[]
            if not enCols: (s.enLignes(res); res.cols = @[])
            return
      var sorties = newSeq[Rows](nbMorceaux(max(1, dop), ordre.len))
      let ps = addr sorties
      if dop > 1 and s.repartirLignes(c, dop, ordre.len, proc(w: Ouvrier, m, a, b: int) =
          var o: Rows
          for i in a ..< b:
            w.verifier
            var x = ligne(ordre[i])
            if tri != nil: (w.c.cur[level] = addr x; (if not tri(w.c).isTrue: continue))
            o.add move x
          ps[][m] = o) > 0:
        var o = s.reunir(sorties, dop)
        res.rows.joindre(o)
      else:
        for i in ordre:
          s.check
          var x = ligne(i)
          if tri != nil: (c.cur[level] = addr x; (if not tri(c).isTrue: continue))
          res.rows.add move x
      z.g = @[]
  var z0: Puits
  if r.plus != nil:
    if fusible and sets.len == 1: z0 = puits(sets[0])
    let f = r.plus
    r.plus = nil
    r.rows = f(z0)
    if z0 != nil and z0.fait: lues = z0.lignes
  if r.cv != nil and not fusible: s.enLignes(r)
  s.stat("agg" & $q.pos, (if keys.len == 0: "Stream Aggregate" else: "Hash Match (Aggregate)"), ""):
    for st in sets:
      if z0 != nil and z0.fait: break
      let on = surs(st)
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
        if tri != nil:
          inc avant
          c.cur[level] = addr o
          if not tri(c).isTrue: return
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
        var fait = false
        if r.cv != nil:
          let z = puits(st)
          let zc = Cols(r.cv)
          if z != nil and zc.n > 0:
            let dop = (if z.serie: 1 else: max(1, s.degre(zc.n)))
            var vms = newSeq[VM](dop)
            let pv = addr vms
            z.attendu = zc.n
            fait = z.executer(dop, proc(): int = s.repartirLignes(c, dop, zc.n, proc(w: Ouvrier, m, a, b: int) =
              if pv[][w.k] == nil: pv[][w.k] = vecVM(z.p, w.c, zc)
              let vm {.cursor.} = pv[][w.k]
              var rangs {.noinit.}: array[LotN, int64]
              var i = a
              while i < b:
                w.souffle
                vm.placer(i, min(LotN, b - i))
                for j in 0 ..< vm.n: rangs[j] = i + j
                i += vm.n
                z.absorber(vm, w.k, cast[ptr UncheckedArray[int64]](addr rangs[0]))))
            if fait: (lues = zc.n; (if n != nil and z.par > 1: n.par = max(n.par, z.par)))
          if not fait: s.enLignes(r)
        if not fait and fusible and r.rows.len >= 512 and (z0 == nil or not z0.vain):
          let z = puits(st)
          if z != nil:
            let dop = (if z.serie: 1 else: max(1, s.degre(r.rows.len)))
            var vms = newSeq[VM](dop)
            let pv = addr vms
            fait = z.executer(dop, proc(): int = s.repartirLignes(c, dop, r.rows.len, proc(w: Ouvrier, m, a, b: int) =
              if pv[][w.k] == nil: pv[][w.k] = newVM(z.p, w.c, nil)
              let v = r.rows.share
              var rangs: array[LotN, int64]
              var i = a
              while i < b:
                w.souffle
                let e = min(b, i + LotN)
                pv[][w.k].lotDeLignes(v, i, e)
                for j in i ..< e: rangs[j - i] = j
                z.absorber(pv[][w.k], w.k, cast[ptr UncheckedArray[int64]](addr rangs[0]))
                i = e))
            if fait and z.par > 1:
              if n != nil: n.par = max(n.par, z.par)
              if last: (lues = r.rows.len; s.liberer(r.rows, z.par))
        if not fait: run(r.rows, 0)
    if n != nil:
      if z0 != nil and z0.par > 1: n.par = max(n.par, z0.par)
      relier(n, res, r)
      n.cols = res.cols.sortiesDe
      if n.cols.len == 0: (for e in q.group: n.cols.add short(e.text, 50))
      if q.group.len + defs.len > 0 and res.cols.len > 0: n.cols = q.group.mapIt(short(it.text, 50)) & n.cols[min(n.cols.len, q.group.len) .. ^1]
      elif res.cols.len == 0: (for i in 0 ..< defs.len: n.cols.add "Expr" & $(1001 + q.group.len + i))
      n.lots = lues > 0
      n.read += max(lues, r.nb); n.outp += (if avant >= 0: avant else: res.nb)
      var gt, at: seq[string]
      for e in q.group: gt.add short(e.text, 50)
      for d in defs: at.add short(d.e.text, 60)
      n.detail = (if gt.len > 0: "GROUP BY " & gt.join(", ") & " ; " else: "") & at.join(", ") & (if spilt > 0: " ; " & $spilt & " partitions sur disque" else: "")
      for d in defs: (if d.e.dist and d.e.s.startsWith("COUNT") and r.rows.len > 100_000: (let tip = "DISTINCT|" & short(d.e.text, 60) & "|" & $r.rows.len & "|" & $res.rows.len; (if tip notin n.tips: n.tips.add tip)))
  (res, g, avant)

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
    var nulDisc = 1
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
      of "PERCENTILE_CONT": rt = ty(tFloat); af = s.compile(e.a[0], sc); af2 = s.toT(s.compile(e.ord[0].e, sc), ty(tFloat)).f
      of "PERCENTILE_DISC": (let y = s.compile(e.ord[0].e, sc); nulDisc = ord(y.nullable); rt = y.t; af = s.compile(e.a[0], sc); af2 = y.f)          # rend une des valeurs, avec son type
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
        of "PERCENTILE_DISC":
          var xs: seq[Value]
          for i in a ..< b: (c.cur[level] = r.rows.at(i); let v = af2(c); (if not v.isNull: xs.add v))
          xs.sort(compare); (if e.ord[0].desc: xs.reverse)
          let res = (if xs.len > 0: xs[max(0, int(ceil(convertTo(af.f(c), af.t, ty(tFloat)).f * xs.len.float)) - 1)] else: Null)
          for i in a ..< b: vals[i] = res
        of "PERCENTILE_CONT":
          var xs: seq[float]
          for i in a ..< b: (c.cur[level] = r.rows.at(i); let v = af2(c); (if not v.isNull: xs.add v.f))
          xs.sort; (if e.ord[0].desc: xs.reverse)
          let p = convertTo(af.f(c), af.t, ty(tFloat)).f
          var res = Null
          if xs.len > 0:
            (let x = p * (xs.len - 1).float; let lo = int(floor(x)); let hi = min(lo + 1, xs.high); res = fv(xs[lo] + (xs[hi] - xs[lo]) * (x - lo.float)))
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
      if fn == "PERCENTILE_DISC" and nulDisc == 0: sc.sures.incl cn
      inc k
      relier(n, r, r)
      if n != nil: (n.read += cnt; n.outp += cnt; n.detail = short(e.text); n.est = r.est; n.cols.add "Expr" & $(1001 + base + k))

# ---- FOR XML / FOR JSON ----
proc xmlVal(v: Value, t: SqlType): string =
  if v.kind == vFloat: toStr(v, ty(tFloat), 2) elif v.kind == vDT: dtStyle(v.i, t.id, t.scale, (if t.id == tDate: 23 else: 126), 0) else: toStr(v, t)
proc forXml(q: Select, r: Rel): string =
  let elems = q.forMode == "PATH" or "ELEMENTS" in q.forOpts
  let rn = if q.forMode == "PATH" and q.forElem == "" and '\'' in q.src[][q.pos ..< q.fin].split("PATH")[^1].split("path")[^1]: "" elif q.forElem != "": q.forElem elif q.forMode == "AUTO" and r.cols.len > 0 and r.cols[0].alias != "": r.cols[0].alias else: "row"
  # WITH XMLNAMESPACES : déclarations sur la racine ou, à défaut, sur chaque élément de premier niveau
  var decl = ""
  for i in countdown(q.xns.len - 2, 0, 2): decl.add " xmlns" & (if q.xns[i] == "": "" else: ":" & q.xns[i]) & "=\"" & xesc(q.xns[i + 1]).replace("\"", "&quot;") & "\""
  let aRoot = "ROOT" in q.forOpts
  let nil1 = "XSINIL" in q.forOpts            # les colonnes nulles sont écrites, marquées xsi:nil
  if nil1: decl.add " xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\""
  let (dl, dc) = ((if aRoot: "" else: decl), (if aRoot or rn != "": "" else: decl))
  for x in r.rows:
    var at, bd = ""
    var open: seq[string]
    for i, cc in r.cols:
      if x[i].isNull and not (nil1 and elems and cc.name != "" and cc.name[0] != '@' and cc.name notin ["*", "text()", "data()"] and not cc.name.split('/')[^1].startsWith("@")): continue
      let v = if x[i].isNull: "" elif cc.typ.id == tXml: x[i].s[] else: xesc(xmlVal(x[i], cc.typ))
      if cc.name.startsWith("@"): at.add " " & cc.name[1..^1] & "=\"" & v.replace("\"", "&quot;") & "\""
      elif cc.name == "" or cc.name in ["*", "text()", "data()"]:
        if cc.name == "data()" and bd != "": bd.add " "
        bd.add v
      elif elems:
        let p = cc.name.split('/')
        var k = 0
        while k < open.len and k < p.len - 1 and open[k] == p[k]: inc k
        while open.len > k: bd.add "</" & open.pop & ">"
        while open.len < p.len - 1: open.add p[open.len]; bd.add "<" & open[^1] & (if open.len == 1: dc else: "") & ">"
        if p[^1] == "text()": bd.add v
        elif p[^1].startsWith("@"):
          let z = bd.rfind('>'); bd.insert(" " & p[^1][1..^1] & "=\"" & v & "\"", z)
        elif x[i].isNull: bd.add "<" & p[^1] & (if open.len == 0: dc else: "") & " xsi:nil=\"true\"/>"
        else: bd.add "<" & p[^1] & (if open.len == 0: dc else: "") & ">" & v & "</" & p[^1] & ">"
      else: at.add " " & cc.name & "=\"" & v.replace("\"", "&quot;") & "\""
    while open.len > 0: bd.add "</" & open.pop & ">"
    if rn == "": result.add bd
    elif bd == "": result.add "<" & rn & dl & at & "/>"
    else: result.add "<" & rn & dl & at & ">" & bd & "</" & rn & ">"
  if "ROOT" in q.forOpts: result = "<" & q.forRoot & decl & ">" & result & "</" & q.forRoot & ">"
proc forJson(q: Select, r: Rel, isJ: seq[bool]): string =
  proc val(v: Value, t: SqlType, j: bool): string =
    if v.isNull: "null"
    elif t.id == tVector: texteVecteur(v.s[], t.scale == 1, true)
    elif j or t.id == tJson: v.s[]
    elif t.id == tBit: (if v.i != 0: "true" else: "false")
    elif t.id in {tFloat, tReal}: toStr(v, ty(tFloat), 2)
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
  if s.dry > 0: return
  if q.offset != nil:
    if s.compile(q.offset, nil).f(newCtx(s)).i < 0: raise err(10742, "The offset specified in a OFFSET clause may not be negative.")
    if q.fetch != nil and s.compile(q.fetch, nil).f(newCtx(s)).i < 1: raise err(10744, "The number of rows provided for a FETCH clause must be greater then zero.")
  if q.top != nil and (let v = s.compile(q.top, parent).f(newCtx(s)); not v.isNull and v.kind == vInt and v.i < 0): raise err(127, "A TOP N or FETCH rowcount value may not be negative.", 15)
  if q.ties or q.percent: return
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
  discard s.topOf(q, sc)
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
  for x in shape.cols.mitems: x.nullable = true          # ce que rend le membre récursif n'est pas connu d'avance
  var all = Rel(cols: shape.cols, rows: shape.rows.share)
  var cur = shape
  var lim = 100
  let k = d.c.sel.src[].toUpperAscii.find("MAXRECURSION")
  if k >= 0: (var j = k + 12; var x = 0; (while j < d.c.sel.src[].len and d.c.sel.src[][j] notin Digits: inc j); (while j < d.c.sel.src[].len and d.c.sel.src[][j] in Digits: (x = x * 10 + ord(d.c.sel.src[][j]) - 48; inc j)); lim = x)
  var it = 0
  var membres: seq[StatNode]
  if s.estime:
    for q in recs:
      d.rel = Rel(cols: shape.cols, est: max(1.0, base.est))
      let r = s.execSelect(q, d.scope, c)
      if r.nd != nil: membres.add r.nd
  while cur.rows.len > 0 and s.dry == 0:
    inc it
    if lim > 0 and it > lim: raise err(530, "The statement terminated. The maximum recursion " & $lim & " has been exhausted before statement completion.")
    var nx = Rel(cols: shape.cols)
    for q in recs:
      d.rel = Rel(cols: cur.cols, rows: cur.rows.share)
      let r = s.execSelect(q, d.scope, c)
      if r.nd != nil and r.nd notin membres: membres.add r.nd
      for x in r.rows:
        var y = x
        for i in 0 ..< y.len: (if not same(r.cols[i].typ, shape.cols[i].typ): y[i] = convertTo(y[i], r.cols[i].typ, shape.cols[i].typ))
        nx.rows.add y
    all.rows.add nx.rows
    cur = nx
  if base.nd != nil and membres.len > 0:
    all.nd = StatNode(op: "Concatenation", execs: 1, outp: all.rows.len, ent: @[base.nd] & membres, cols: shape.cols.sortiesDe, large: base.nd.large)
  all.est = (if s.estime: max(1.0, base.est) * 10 else: 0.0)
  d.rel = all

proc maxdop(o: string): int =
  ## OPTION (MAXDOP n) ; 0 : non précisé
  let m = strutils.splitWhitespace(o)
  let i = m.find("MAXDOP")
  if i >= 0 and i + 1 < m.len: (try: result = max(0, parseInt(m[i + 1])) except ValueError: discard)
proc colonneDe(s: Sess, it: SelItem, i: int, rel: Rel, sc: Scope, level: int): tuple[rc: RCol, ce: CE, j: bool] =
  ## colonne rendue par un élément de la liste du SELECT
  var ce: CE
  var rc = RCol(name: it.alias, u: 0, o: i)
  if it.e.k == ekSlot:
    let sl = it.e.slot
    ce = CE(t: rel.cols[sl].typ, nullable: rel.cols[sl].nullable, f: (proc(sl: int): Fn = (proc(c: Ctx): Value = c.cur[level][][sl]))(sl), cn: (if rel.cols[sl].lit: 0 else: 1))
    rc.ident = rel.cols[sl].ident; rc.tbl = rel.cols[sl].tbl; rc.ob = rel.cols[sl].o + 1; rc.alias = rel.cols[sl].alias
  else:
    ce = s.compile(it.e, sc)
    if it.e.k == ekCol:
      if rc.name == "" and not it.e.parts[^1].startsWith("\4"): rc.name = it.e.parts[^1]
      let r = sc.resolveCol(it.e.parts)
      rc.ident = r.c.ident and r.lvl == level; rc.alias = r.c.alias
      if r.lvl == level and r.c.tbl != nil: (rc.tbl = r.c.tbl; rc.ob = r.c.o + 1)
  rc.lit = ce.cn == 0
  if s.masques: rc.mq = (if it.e.k == ekSlot: rel.cols[it.e.slot].mq else: s.masqueDe(it.e, sc))
  rc.typ = ce.t; rc.nullable = ce.nullable
  (rc, ce, it.e.k == ekFunc and it.e.s in ["JSON_QUERY"] or it.e.k == ekSub and it.e.sel.forKind == "JSON" and "WITHOUT_ARRAY_WRAPPER" notin it.e.sel.forOpts)
proc copieE(e: Expr, f: proc(e: Expr): Expr): Expr =
  ## copie de e, où f peut remplacer chaque nœud
  if e == nil: return nil
  let r = f(e)
  if r != nil: return r
  result = new Expr
  result[] = e[]
  for y in result.a.mitems: y = y.copieE(f)
proc etDe(l: seq[Expr]): Expr =
  for e in l: result = (if result == nil: e else: Expr(k: ekAnd, a: @[result, e], src: e.src, pos: e.pos, fin: e.fin))
proc regrouperAvant(s: Sess, q: Select, parent: Scope): Select =
  ## « clients joints à leurs commandes, une ligne par client » : regrouper les commandes d'abord, puis joindre, traite bien moins de lignes.
  ## Possible si une clé primaire du GROUP BY détermine tout ce qui n'est pas agrégé, et si la jointure ne tient qu'à elle. Rendu : nil, ou
  ## la requête récrite, sans GROUP BY : chaque ligne du premier côté trouve au plus un groupe de l'autre
  if s.dry > 0 or srv.cfg.sansLots or s.masques or q.setop != "" or q.group.len == 0 or q.group.len > 16 or q.groupSets.len > 0 or q.frm.len == 0 or q.into.len > 0 or q.approx or s.candidats.t != nil: return
  if q.items.len == 0 or q.items[0].setVar != "": return
  type Col = tuple[u, c: int]
  var us: seq[tuple[t: Tbl, al: string, x: Src]]
  var eg: seq[Expr]
  var non = false
  let gauche = q.frm.len == 1 and q.frm[0].k == tsJoin and q.frm[0].jk == jLeft
  proc voir(x: Src, racine = false) =
    if x == nil or non: return
    case x.k
    of tsJoin:
      if x.jk notin {jInner, jCross} and not (racine and gauche and x.l.k == tsName and x.r.k == tsName): (non = true; return)
      voir x.l; voir x.r
      conj(x.on, eg)
    of tsName:
      let t = (if x.asOf != nil or x.asOfAll or x.parts.len == 4 or x.parts.len == 1 and (parent.findCte(lc(x.parts[0])) != nil or s.frame != nil and (s.frame.ins != nil or s.frame.del != nil)): nil
        else: (try: s.findTbl(x.parts) except SqlErr: nil))
      if t == nil or t.isView: non = true else: us.add (t, (if x.alias != "": x.alias else: t.name), x)
    else: non = true
  for x in q.frm: x.voir(true)
  if non or us.len < 2 or us.len > 60 or gauche and q.where != nil: return
  for i in 0 ..< us.len: (for j in 0 ..< i: (if ciEq(us[i].al, us[j].al): return))
  conj(q.where, eg)
  proc col(e: Expr): Col =
    result = (-1, -1)
    if e.k != ekCol or e.parts.len == 0 or e.parts.len > 2: return
    for i, x in us:
      if e.parts.len == 2 and not ciEq(e.parts[0], x.al): continue
      let k = x.t.colIdx(e.parts[^1])
      if k < 0: continue
      if result.u >= 0: return (-1, -1)
      result = (i, k)
  proc tables(e: Expr): set[uint8] =
    ## sources nommées par e ; une sous-requête, une fenêtre, un nom inconnu : on renonce
    var r: set[uint8]
    walk(e, proc(x: Expr): bool =
      if x.sel != nil or x.over != nil or x.k == ekStar: non = true
      elif x.k == ekCol: (let c = x.col; (if c.u < 0: non = true else: r.incl c.u.uint8))
      true)
    r
  proc typ(c: Col): auto = us[c.u].t.cols[c.c].typ.id
  var ks: seq[Col]
  for e in q.group:
    let c = e.col
    if c.u < 0: return
    ks.add c
  var liens: seq[tuple[a, b: Col, i: int]]
  for i, e in eg:
    if e.k == ekBin and e.op == "=":
      let (a, b) = (e.a[0].col, e.a[1].col)
      if a.u >= 0 and b.u >= 0 and a.u != b.u and a.typ in Ints and b.typ in Ints: liens.add (a, b, i)
  for ia, xa in us:
    if gauche and ia > 0: break
    # la clé primaire d'une table, faite d'une seule colonne entière, figure au GROUP BY
    var k = -1
    for ix in xa.t.ixs: (if ix.pk and not ix.disabled and ix.keys.len == 1: k = ix.keys[0].c)
    if k < 0 or xa.t.cols[k].typ.id notin Ints: continue
    let cle: Col = (ia, k)
    if cle notin ks: continue
    # les tables que cette ligne détermine : reliées par leur clé primaire
    var d = {ia.uint8}
    var bouge = not gauche
    while bouge:
      bouge = false
      for i, x in us:
        if i.uint8 in d: continue
        for ix in x.t.ixs:
          if not ix.pk or ix.disabled or ix.keys.len == 0: continue
          var tous = true
          for y in ix.keys:
            let c: Col = (i, y.c)
            if not liens.anyIt(it.a == c and it.b.u.uint8 in d or it.b == c and it.a.u.uint8 in d): tous = false
          if tous: (d.incl i.uint8; bouge = true)
    if d.card == us.len or not ks.allIt(it.u.uint8 in d): continue
    # conditions : égalités entre tables déterminées, conditions propres à l'autre côté, et une seule égalité entre les deux, sur la clé
    var (dehors, dedans) = (newSeq[Expr](), newSeq[Expr]())
    var pont: Expr
    var bon = true
    for i, e in eg:
      let t = e.tables
      if non: return
      if t == {} or not e.sure: bon = false
      elif t <= d: (if liens.anyIt(it.i == i): dehors.add e else: bon = false)      # un filtre écarterait des groupes : mieux vaut joindre d'abord
      elif t * d == {}: dedans.add e
      else:
        var x: Expr
        for l in liens: (if l.i == i: x = (if l.a == cle: e.a[1] elif l.b == cle: e.a[0] else: nil))
        if x == nil or pont != nil: bon = false else: pont = x
    if not bon or pont == nil: continue
    # l'autre côté doit rester d'un seul tenant
    var f: seq[int]
    for i in 0 ..< us.len: (if i.uint8 notin d: f.add i)
    var lie = {f[0].uint8}
    for _ in f: (for l in liens: (if l.a.u.uint8 notin d and l.b.u.uint8 notin d and (l.a.u.uint8 in lie or l.b.u.uint8 in lie): (lie.incl l.a.u.uint8; lie.incl l.b.u.uint8)))
    if lie.card != f.len: continue
    let cp = pont.col
    if us[cp.u].t.live < VecsMin: continue
    if f.len == 1 and us[cp.u].t.live > 4 * xa.t.live and valeursDistinctes(us[cp.u].t, @[cp.c]) > 4 * xa.t.live.float: continue
    # les agrégats passent de l'autre côté
    let ici = Src(k: tsSub, alias: "\4x", sel: Select(src: q.src, pos: -1 - q.pos, fin: q.fin, group: @[pont], items: @[SelItem(e: pont, alias: "\4k")]))
    var ags: seq[tuple[e: Expr, n: string]]
    proc remplacer(x: Expr): Expr =
      if x.sel != nil or x.over != nil or x.k == ekStar: (bon = false; return x)
      if x.isAgg:
        let compte = x.s in ["COUNT", "COUNT_BIG"]
        if not compte and x.s notin ["SUM", "AVG", "MIN", "MAX"] or x.a.len != 1: (bon = false; return x)
        let etoile = x.a[0].k == ekStar
        if not etoile:
          let t = x.a[0].tables
          if non or t == {} or t * d != {} or not x.a[0].sure: (bon = false; return x)
          if gauche:
            # une ligne sans correspondance compte pour NULL : l'expression doit alors être nulle elle aussi
            walk(x.a[0], proc(y: Expr): bool = ((if not (y.k in {ekCol, ekLit} or y.k == ekBin and y.op in ["+", "-", "*", "/"]): bon = false); true))
        var n = ""
        for a in ags: (if a.e.s == x.s and a.e.dist == x.dist and a.e.text == x.text: n = a.n)
        if n == "":
          n = "\4" & $ags.len
          ags.add (x, n)
          ici.sel.items.add SelItem(e: x, alias: n)
        result = Expr(k: ekCol, parts: @["\4x", n], src: x.src, pos: x.pos, fin: x.fin)
        if compte and gauche: result = Expr(k: ekFunc, s: "ISNULL", parts: @["ISNULL"], a: @[result, Expr(k: ekLit, val: iv(int64(etoile)), typ: ty(tInt), src: x.src, pos: x.pos, fin: x.fin)], src: x.src, pos: x.pos, fin: x.fin)
        return
      if x.k == ekCol:
        let c = x.col
        if c.u < 0 or c notin ks: bon = false          # l'erreur habituelle, ou un alias, se juge sur la requête d'origine
        return x
    let n = new Select
    n[] = q[]
    n.ctes = @[]; n.group = @[]; n.having = nil
    for it in n.items.mitems: it.e = it.e.copieE(remplacer)
    for o in n.ord.mitems:
      if o.e.k == ekLit or o.e.k == ekCol and o.e.parts.len == 1 and q.items.anyIt(it.alias != "" and ciEq(it.alias, o.e.parts[0])): continue
      o.e = o.e.copieE(remplacer)
    let h = q.having.copieE(remplacer)
    if not bon or non: (non = false; continue)
    let tx = new string                       # texte montré par les plans
    let g0 = xa.al & "." & xa.t.cols[k].name
    tx[] = g0 & " = " & us[cp.u].al & "." & us[cp.u].t.cols[cp.c].name
    let lien = Expr(k: ekBin, op: "=", a: @[Expr(k: ekCol, parts: @[xa.al, xa.t.cols[k].name], src: tx, pos: 0, fin: g0.len), Expr(k: ekCol, parts: @["\4x", "\4k"], src: tx, pos: g0.len + 3, fin: tx[].len)], src: tx, pos: 0, fin: tx[].len)
    for i in f: ici.sel.frm.add us[i].x
    ici.sel.where = dedans.etDe
    if h != nil: dehors.add h
    if gauche:
      let j = new Src
      j[] = q.frm[0][]
      j.r = ici; j.on = lien
      n.frm = @[j]; n.where = h
    else:
      n.frm = @[]
      for i, x in us: (if i.uint8 in d: n.frm.add x.x)
      n.frm.add ici
      dehors.add lien
      n.where = dehors.etDe
    return n
proc entierConst(q: Select, i: int, t: SqlType): SqlType =
  ## dans une UNION avec des décimaux, une constante entière vaut numeric(nombre de chiffres, 0)
  if t.id == tInt and q.setop == "" and q.frm.len == 0 and i < q.items.len and q.items.allIt(it.e.k != ekStar) and q.items[i].e.k == ekLit and q.items[i].e.val.kind == vInt:
    ty(tDec, 1, max(1, ($abs(q.items[i].e.val.i)).len), 0)
  else: t
proc execSelect*(s: Sess, q: Select, parent: Scope, c: Ctx, top = false, enCols = false): Rel =
  ## enCols : l'appelant accepte des lignes rangées en colonnes
  gardePile()
  let (dop0, ne0) = (s.dop, s.ensembles.len)
  defer: (s.dop = dop0; s.ensembles.setLen ne0)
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
        try:
          s.stat("cte" & lc(x.name), "CTE", x.name): s.recursive(d, c)
        finally: d.scope = parent       # self et d se tiennent l'un l'autre : sans cela, ni eux ni le résultat ne seraient jamais libérés
      parent = ns
  if q.setop != "":
    let (a, b) = (s.execSelect(q.l, parent, c), s.execSelect(q.r, parent, c))
    if a.cols.len != b.cols.len: raise err(205, "All queries combined using a UNION, INTERSECT or EXCEPT operator must have an equal number of expressions in their target lists.")
    result = relOf(a.cols)
    var rows = newRows()
    var ca, cb: seq[bool]
    for i in 0 ..< a.cols.len:
      var t = common(a.cols[i].typ, b.cols[i].typ)
      if t.id == tDec: t = common(entierConst(q.l, i, a.cols[i].typ), entierConst(q.r, i, b.cols[i].typ))
      if t.id in Opaques and q.setop != "UNION ALL": raise err(5335, "The data type " & t.baseName & " cannot be used as an operand to the UNION, INTERSECT or EXCEPT operators because it is not comparable.")
      result.cols[i].typ = t; result.cols[i].nullable = (if q.setop == "EXCEPT": a.cols[i].nullable elif q.setop == "INTERSECT": a.cols[i].nullable and b.cols[i].nullable else: a.cols[i].nullable or b.cols[i].nullable); result.cols[i].lit = a.cols[i].lit and b.cols[i].lit; (if a.cols[i].mq == "": result.cols[i].mq = b.cols[i].mq)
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
      if s.estime: res.est = a.est + b.est
      relier(n, res, a, b)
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
      s.stat("sort", "Sort", ""):
        s.sortBy(res.rows, ks, q.ord, s.topOf(q, parent))
        relier(n, res, res)
        if n != nil: (n.read += res.rows.len; n.outp += res.rows.len; n.detail = q.ord.mapIt(short(it.e.text, 50) & (if it.desc: " DESC" else: "")).join(", "))
    s.cutRows(q, result, nil, parent)
    s.dernierNd = result.nd
    return
  let level = lvl(parent) + 1
  if level >= 23: raise err(191, "Some part of your SQL statement is nested too deeply. Rewrite the query or break it up into smaller queries.")
  let c = if c == nil: newCtx(s) else: c
  if q.group.len > 0:
    let q2 = s.regrouperAvant(q, parent)
    if q2 != nil:
      try: return s.execSelect(q2, parent, c, top, enCols)
      except SqlErr as e:
        # un calcul impossible, peut-être pour un groupe que la jointure aurait écarté : la requête telle qu'elle est écrite en décidera
        if e.num notin [220, 232, 241, 242, 245, 517, 535, 537, 3623, 8114, 8115, 8134]: raise e
  if q.approx and s.dry == 0 and q.top != nil and not q.percent and s.candidats.t == nil and not s.sansSpeciaux:
    # recherche approchée : seuls les groupes de vecteurs les plus proches sont lus. S'il en manque, la recherche exacte prend la suite
    let k = max(0, convertTo(s.compile(q.top, parent).f(c), ty(tNull), ty(tBig)).i.int)
    let o = s.parVecteurs(q, parent, k, c)
    if o.t != nil:
      let q2 = new Select
      q2[] = q[]
      q2.approx = false
      s.candidats = o
      try:
        result = s.execSelect(q2, parent, c, top)
        if result.rows.len >= min(k, o.t.live): return
      finally: s.candidats.t = nil
      return s.execSelect(q2, parent, c, top, enCols)
  if q.ord.len == 1 and s.dry == 0 and (q.top != nil and not q.percent or q.fetch != nil) and s.candidats.t == nil and not s.sansSpeciaux and not s.sansVoisines:
    # les plus proches d'une forme : un index spatial donne un ensemble qui les contient toutes
    let o = s.parVoisines(q, parent, s.topOf(q, parent), c)
    if o.t != nil:
      let v = o.t.ver
      s.candidats = o; s.sansVoisines = true
      try: result = s.execSelect(q, parent, c, top, enCols)
      finally: s.candidats.t = nil; s.sansVoisines = false
      if o.t.ver == v: return
      result = nil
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
    if "*" in after and onlyCountStar():
      after.excl "*"; need.excl "*"
      # mais contains(*, …) lit, lui, toutes les colonnes de texte
      var w: HashSet[string]
      namesE(q.where, w)
      proc cond(t: Src) = (if t != nil: (namesE(t.on, w); cond(t.l); cond(t.r)))
      for t in q.frm: cond(t)
      if "*" in w: need.incl "*"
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
    s.differe = s.limite == 0 and s.dry == 0 and q.groupSets.len <= 1 and (q.group.len > 0 or q.groupSets.len > 0 or q.having != nil or (block:
      var ags: seq[Expr]
      for it in q.items: findAggs(it.e, ags)
      ags.len > 0))
    let nOn = s.nomsOn
    s.nomsOn = @[]
    block:
      var ext: seq[Src]
      proc sansOn(x: Src): Src =
        if x == nil or x.k != tsJoin: return x
        result = new Src
        result[] = x[]
        result.l = x.l.sansOn; result.r = x.r.sansOn
        if x.jk notin {jInner, jCross} and x.on != nil: (ext.add x; result.on = nil)
      let q2 = new Select
      q2[] = q[]
      q2.frm = q.frm.mapIt(it.sansOn)
      if ext.len > 0:
        var h: HashSet[string]
        names(q2, h)
        if "*" notin need: h.excl "*"
        for x in ext:
          var (a, b) = (h, initHashSet[string]())
          for y in ext: (if y == x: namesE(y.on, b) else: namesE(y.on, a))
          s.nomsOn.add (x, a, b)
    try: rel = s.planGroup(q.frm, preds, parent, level, c, need, after, u, true)
    finally: s.nomsOn = nOn
  else:
    rel = Rel(rows: @[newSeq[Value]()])
    if ws.len > 0: rel = s.filter(rel, ws, parent, level, c, "")
  if s.dry > 0 and q.frm.len > 0: (rel.rows = nil; rel.cv = nil)
  var sc = Scope(cols: rel.cols, parent: parent, level: level)
  block:
    let sp = sc
    proc connue(p: seq[string]): bool = (try: sp.resolveCol(p, strict = false).lvl >= 0 except SqlErr: true)
    for it in q.items: it.e.proprietes(connue)
    for e in q.group: e.proprietes(connue)
    for o in q.ord: o.e.proprietes(connue)
    q.having.proprietes(connue)
  # étoiles
  var items: seq[SelItem]
  for it in q.items:
    if it.e.k != ekStar: items.add it; continue
    let qual = if it.e.parts.len > 0: it.e.parts[^1] else: ""
    var cs: seq[int]
    for i, x in rel.cols:
      if x.hidden or not (qual == "" or ciEq(x.alias, qual)): continue
      # table à COLUMN_SET : * rend le jeu de colonnes et tait les colonnes SPARSE
      if x.tbl != nil and x.o < x.tbl.cols.len and x.tbl.cols[x.o].sparse and x.tbl.cols[x.o].name == x.name and x.tbl.cols.anyIt(it.jeu) and rel.cols.countIt(it.tbl == x.tbl and it.alias == x.alias) >= x.tbl.cols.len: continue
      cs.add i
    if cs.len == 0 and q.frm.len == 0: raise err(263, "Must specify table to select from.")
    if cs.len == 0: raise err(107, "The column prefix '" & qual & "' does not match with a table name or alias name used in the query.", 15)
    cs.sort(proc(a, b: int): int = (result = cmp(rel.cols[a].u, rel.cols[b].u); (if result == 0: result = cmp(rel.cols[a].o, rel.cols[b].o))))
    for i in cs: items.add SelItem(e: Expr(k: ekSlot, slot: i, typ: rel.cols[i].typ), alias: rel.cols[i].name)
  if items.len > 4096 and level == 0 and s.inExpr == 0: raise err(1056, "The number of elements in the select list exceeds the maximum allowed number of 4096 elements.", 15)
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
  let simples = not (aggs.len > 0 or q.group.len > 0 or q.having != nil or q.groupSets.len > 0)
  if rel.cv != nil and simples and s.dry == 0 and ords.len == 0 and not q.isDist and q.top == nil and q.offset == nil and q.forKind == "" and not s.masques and items.len > 0 and items[0].setVar == "" and items.allIt(it.e.sure and it.e.over == nil):
    # rien que des calculs ligne à ligne : ils se font par lots, et le résultat peut rester en colonnes
    result = relOf(@[])
    s.stat("project" & $q.pos, "Compute Scalar", ""):
      for i, it in items: (let (rc, ce, _) = s.colonneDe(it, i, rel, sc, level); result.cols.add rc; discard ce)
      let (z, par) = s.projeterVecs(rel, items, result.cols, sc, level, c)
      if z != nil:
        result.cv = z
        relier(n, result, rel)
        if n != nil:
          n.lots = true
          n.par = max(n.par, par); n.read += z.n; n.outp += z.n
          if items.allIt(it.e.k in {ekCol, ekSlot, ekLit}): n.op = "Projection"
          else: n.detail = short(items.filterIt(it.e.k notin {ekCol, ekSlot, ekLit}).mapIt(short(it.e.text, 60)).join(", "), 300)
    if result.cv != nil:
      s.dernierNd = result.nd
      if not enCols: s.enLignes(result)
      return
  # TOP ou FETCH après un tri : de tant de lignes rangées en colonnes, seules celles qui seront rendues redeviennent des lignes
  let borne = (if s.dry > 0 or ords.len == 0 or q.isDist or q.ties or q.percent or q.top == nil and q.fetch == nil or s.masques: high(int) else: s.topOf(q, parent))
  var fen: seq[Expr]
  if borne < 100_000:
    for it in items: (if it.e.k != ekSlot: findWins(it.e, fen))
    for o in ords: findWins(o.e, fen)
  let court = borne < 100_000 and fen.len == 0
  proc abreger(groupes: bool) =
    if rel.cv == nil or rel.nb < 4 * borne: return
    var l: seq[tuple[e: Expr, t: SqlType, desc: bool]]
    let sr = (if groupes: Scope(cols: rel.cols, parent: parent, level: level) else: sc)
    for i, o in ords:
      let e = (if ordOut[i] >= 0: items[ordOut[i]].e else: o.e)
      if e.k == ekSlot: return
      let ce = s.compile(e, sc)
      comparable(ce.t)
      let x = (if groupes: s.sansGroupe(e, sc) else: e)
      if not x.sure: return
      l.add (x, ce.t, o.desc)
    discard s.meilleures(rel, l, sr, level, c, borne)
  if simples:
    if court: abreger(false)
    s.enLignes(rel)
  if aggs.len > 0 or q.group.len > 0 or q.having != nil or q.groupSets.len > 0:
    if q.groupSets.len > 0:
      for x in items: discard
    let (gr, gs, avant) = s.groupBy(q, rel, aggs, sc, c, level, (court or ords.len == 0 and not q.isDist and q.top == nil and q.offset == nil) and q.forKind == "" and not s.masques and items.len > 0 and items[0].setVar == "" and items.allIt(it.e.over == nil))
    (rel, sc) = (gr, gs)
    if avant >= 0:
      s.stat("having" & $q.pos, "Filter", "HAVING"):
        if n != nil: n.read += avant; n.outp += rel.nb; n.kept += avant - rel.nb; n.detail = short(q.having.text)
        relier(n, rel, rel)
    elif q.having != nil:
      let f = s.compile(q.having, sc).f
      var o: Rows
      s.stat("having" & $q.pos, "Filter", "HAVING"):
        for i in 0 ..< rel.rows.len: (c.cur[level] = rel.rows.at(i); (if f(c).isTrue: o.add rel.rows[i]))
        if n != nil: n.read += rel.rows.len; n.outp += o.len; n.kept += rel.rows.len - o.len; n.detail = short(q.having.text)
        relier(n, rel, rel)
      rel = Rel(rows: o, nd: rel.nd, est: rel.est)
  if rel.cv != nil and court:
    abreger(true)
    s.enLignes(rel)
    rel.cols = @[]
  if rel.cv != nil:
    # groupes rangés en colonnes : le SELECT ne calcule plus que sur eux
    result = relOf(@[])
    var its = items
    for i, it in items: (let x = s.colonneDe(it, i, rel, sc, level); result.cols.add x.rc; its[i].e = s.sansGroupe(it.e, sc))
    if its.allIt(it.e.sure):
      s.stat("project" & $q.pos, "Compute Scalar", ""):
        let (z, par) = s.projeterVecs(rel, its, result.cols, Scope(cols: rel.cols, parent: parent, level: level), level, c)
        if z != nil:
          result.cv = z
          relier(n, result, rel)
          if n != nil:
            n.lots = true
            n.par = max(n.par, par); n.read += z.n; n.outp += z.n
            if items.allIt(it.e.k in {ekCol, ekSlot, ekLit}): n.op = "Projection"
            else: n.detail = short(items.filterIt(it.e.k notin {ekCol, ekSlot, ekLit}).mapIt(short(it.e.text, 60)).join(", "), 300)
      if result.cv != nil:
        s.dernierNd = result.nd
        if not enCols: s.enLignes(result)
        return
    s.enLignes(rel)
    rel.cols = @[]
  var wins: seq[Expr]
  for it in items: (if it.e.k != ekSlot: findWins(it.e, wins))
  for i, o in ords: (if ordOut[i] < 0: findWins(o.e, wins))
  if wins.len > 0:
    let r2 = Rel(cols: rel.cols, rows: rel.rows, nd: rel.nd, est: rel.est)
    s.windows(wins, r2, sc, c, level)
    rel = r2
  # projection
  var outs: seq[CE]
  var isJ: seq[bool]
  result = relOf(@[])
  for i, it in items:
    let (rc, ce, j) = s.colonneDe(it, i, rel, sc, level)
    isJ.add j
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
      let ce = if it.setOp == "=": outs[i] else: s.arith(it.setOp[0 .. ^2], CE(t: b.t, nullable: true, f: (proc(b: VarBox): Fn = (proc(c: Ctx): Value = b.v))(b)), outs[i])
      fs.add s.toT((if s.masques: s.masqueCE(ce, s.masqueDe(it.e, sc)) else: ce), b.t).f; bx.add b
    if s.dry == 0:
      for i in 0 ..< rel.rows.len:
        c.cur[level] = rel.rows.at(i)
        for j in 0 ..< fs.len: bx[j].v = nu(fs[j](c))
      s.rowcount = rel.rows.len
      if s.node != nil: s.node.outp += rel.rows.len
    result.cols = @[]
    return
  if q.isDist: (for x in outs: (if x.t.id in Opaques: raise err(421, "The " & x.t.baseName & " data type cannot be selected as DISTINCT because it is not comparable.")))
  # clés de tri
  var fo: seq[tuple[o: int, f: Fn]]
  for i, o in ords:
    if ordOut[i] < 0:
      let cn = s.canon(o.e, sc)
      for j, it in items: (if it.e.k != ekSlot and s.canon(it.e, sc) == cn: ordOut[i] = j)
    if ordOut[i] < 0:
      if q.isDist: raise err(145, "ORDER BY items must appear in the select list if SELECT DISTINCT is specified.", 15)
      let k = s.compile(o.e, sc)
      comparable(k.t)
      fo.add (-1, k.f)
    else: (comparable(outs[ordOut[i]].t); fo.add (ordOut[i], nil))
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
    if s.estime: res.est = (if aggs.len > 0 and q.group.len == 0: 1.0 elif rel != nil: rel.est else: 1.0)
    relier(n, res, rel)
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
      if s.estime: res.est = max(1.0, res.est * 0.5)
      relier(n, res, res)
      if n != nil: n.read += n0; n.outp += res.rows.len; n.kept += n0 - res.rows.len; (if np > 0: n.detail = $np & " partitions sur disque")
  if ords.len > 0:
    s.stat("sort" & $q.pos, "Sort", ""):
      let runs = s.sortBy(res.rows, ks, ords, s.topOf(q, parent))
      relier(n, res, res)
      if n != nil:
        n.read += res.rows.len; n.outp += res.rows.len
        var pt: seq[string]
        for o in ords: pt.add short(o.e.text, 50) & (if o.desc: " DESC" else: "")
        n.detail = pt.join(", ") & (if runs > 0: " ; tri externe, " & $runs & " suites sur disque" else: "")
  s.cutRows(q, res, ks, parent)
  if res.nd != nil and (q.top != nil or q.offset != nil):
    res.nd.haut = (if q.top != nil: short(q.top.text, 40) & (if q.percent: " %" else: "") elif q.fetch != nil: short(q.fetch.text, 40) else: "OFFSET " & short(q.offset.text, 40))
    res.nd.haute = res.rows.len
    if s.estime and q.top != nil and q.top.k == ekLit and q.top.val.kind == vInt and not q.percent: res.est = min(res.est, q.top.val.i.float)
  s.dernierNd = res.nd
  if q.forKind != "":
    if s.dry > 0: return relOf(@[RCol(name: (if q.forKind == "XML": "XML_F52E2B61-18A1-11d1-B105-00805F49916B" else: "JSON_F52E2B61-18A1-11d1-B105-00805F49916B"), typ: (if "TYPE" in q.forOpts: ty(tXml) else: ty(tNVarchar, -1)), nullable: true)])
    let empty = res.rows.len == 0
    let res = s.masquer(res)
    let txt = if q.forKind == "XML": forXml(q, res) else: forJson(q, res, isJ)
    result = relOf(@[RCol(name: (if q.forKind == "XML": "XML_F52E2B61-18A1-11d1-B105-00805F49916B" else: "JSON_F52E2B61-18A1-11d1-B105-00805F49916B"), typ: (if "TYPE" in q.forOpts: ty(tXml) else: ty(tNVarchar, -1)), nullable: true)])
    if not empty: result.rows.add @[sv(txt)]
    elif not top: result.rows.add @[Null]
