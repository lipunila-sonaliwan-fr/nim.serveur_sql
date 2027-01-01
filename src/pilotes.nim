# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- ce que demandent les pilotes ODBC, JDBC et .NET : description des tables, des procédures, des types, des paramètres ----
type TOdbc = object
  id, prec, lg, ech, base, sql, sub: int        ## -999 : null
  octets: int
const Rien = -999
proc odbcDe(t: SqlType, v3, cent: bool): TOdbc =
  ## type ODBC, précision, longueur… d'un type ; cent : procédures « _100 », qui connaissent les types de 2008
  proc r(id, prec, lg, ech, base: int, sub = Rien, octets = Rien): TOdbc = TOdbc(id: id, prec: prec, lg: lg, ech: ech, base: base, sql: (if sub != Rien: 9 else: id), sub: sub, octets: octets)
  let n = t.len
  case t.id
  of tBit: r(-7, 1, 1, Rien, Rien)
  of tTiny: r(-6, 3, 1, 0, 10)
  of tSmall: r(5, 5, 2, 0, 10)
  of tInt, tNull: r(4, 10, 4, 0, 10)
  of tBig: r(-5, 19, 8, 0, 10)
  of tReal: r(7, 24, 4, Rien, 2)
  of tFloat: r(6, 53, 8, Rien, 2)
  of tDec: r((if t.len == 1: 2 else: 3), t.prec, t.prec + 2, t.scale, 10)
  of tMoney: r(3, 19, 21, 4, 10)
  of tSmallMoney: r(3, 10, 12, 4, 10)
  of tChar: r(1, n, n, Rien, Rien, Rien, n)
  of tVarchar: (if n < 0: r(12, 0, 0, Rien, Rien, Rien, 0) else: r(12, n, n, Rien, Rien, Rien, n))
  of tNChar: r(-8, n, 2 * n, Rien, Rien, Rien, 2 * n)
  of tNVarchar: (if n < 0: r(-9, 0, 0, Rien, Rien, Rien, 0) else: r(-9, n, 2 * n, Rien, Rien, Rien, 2 * n))
  of tText: r(-1, 2147483647, 2147483647, Rien, Rien, Rien, 2147483647)
  of tNText: r(-10, 1073741823, 2147483646, Rien, Rien, Rien, 2147483646)
  of tImage: r(-4, 2147483647, 2147483647, Rien, Rien, Rien, 2147483647)
  of tBinary: r(-2, n, n, Rien, Rien, Rien, n)
  of tTimestamp: r(-2, 8, 8, Rien, Rien, Rien, 8)
  of tVarbinary: (if n < 0: r(-3, 0, 0, Rien, Rien, Rien, 0) else: r(-3, n, n, Rien, Rien, Rien, n))
  of tGuid: r(-11, 36, 16, Rien, Rien)
  of tDateTime: r((if v3: 93 else: 11), 23, 16, 3, Rien, 3)
  of tSmallDT: r((if v3: 93 else: 11), 16, 16, 0, Rien, 3)
  of tDate: (if cent: r((if v3: 91 else: 9), 10, 6, Rien, Rien, 1) else: r(-9, 10, 20, Rien, Rien, Rien))
  of tTime: (let p = 8 + (if t.scale > 0: t.scale + 1 else: 0); if cent: r(-154, p, 12, t.scale, Rien, 0) else: r(-9, p, 2 * p, Rien, Rien, Rien))
  of tDateTime2: (let p = 19 + (if t.scale > 0: t.scale + 1 else: 0); if cent: r((if v3: 93 else: 11), p, 16, t.scale, Rien, 3) else: r(-9, p, 2 * p, Rien, Rien, Rien))
  of tDTO: (let p = 26 + (if t.scale > 0: t.scale + 1 else: 0); if cent: r(-155, p, 20, t.scale, Rien, 0) else: r(-9, p, 2 * p, Rien, Rien, Rien))
  of tVariant: r(-150, 8000, 8000, Rien, Rien)
  of tXml: r(-152, 0, 0, Rien, Rien, Rien, 0)
  of tGeog, tGeom: r(-151, 0, 0, Rien, Rien, Rien, 0)
  of tJson: r(-9, 0, 0, Rien, Rien, Rien, 0)
  of tVector: r(12, 0, 0, Rien, Rien, Rien, 0)
  of tTable, tCursor: r(-153, 0, 0, Rien, Rien)
proc nR(x: int): Value = (if x == Rien: Null else: iv(x))
proc ssType(t: SqlType, nul: bool): int =
  ## SS_DATA_TYPE : l'ancien numéro de type
  case t.id
  of tBit: (if nul: 50 else: 50)
  of tNVarchar, tNChar: 39
  of tVarchar: 39
  of tChar: (if nul: 39 else: 47)
  of tVarbinary: 37
  of tBinary: (if nul: 37 else: 45)
  of tTimestamp: 45
  of tGuid: 37
  of tDec: (if t.len == 1: (if nul: 108 else: 63) elif nul: 106 else: 55)
  of tDate, tTime, tDateTime2, tDTO: 0
  of tVariant: 39
  else: (let (i, _) = tdsDe(t, nul); i)
proc nomOdbc(t: SqlType, ident: bool): string = t.baseName & (if ident: " identity" else: "")
proc sousMotif(x, motif: string, motifs: bool): bool =
  ## filtre des procédures de catalogue : motif LIKE, ou nom exact
  if motif == "": true
  elif motifs: likeMatch(x, motif, Rune(0), false)
  else: ciEq(x, motif)

proc deviner(s: Sess, e: Expr, sc: Scope) =
  ## sp_describe_undeclared_parameters : un paramètre inconnu prend le type de ce à quoi on le compare
  proc inconnu(x: Expr): bool = x.k == ekVar and not x.s.startsWith("@@") and x.s notin s.frame.vars and s.devine.getOrDefault(x.s).id == tNull
  proc retenir(x: Expr, t: SqlType, exact = false) =
    if t.id == tNull: return
    var t = t
    if exact: (s.devine[x.s] = t; return)          # comparé à une colonne : son type même ; ailleurs, le plus long de sa famille
    case t.id
    of tVarchar, tChar: t = ty(tVarchar, (if t.len < 0: -1 else: 8000))
    of tNVarchar, tNChar: t = ty(tNVarchar, (if t.len < 0: -1 else: 4000))
    of tVarbinary, tBinary: t = ty(tVarbinary, (if t.len < 0: -1 else: 8000))
    else: discard
    s.devine[x.s] = t
  proc typeDe(x: Expr): SqlType = (try: s.compile0(x, sc).t except SqlErr: ty(tNull))
  case e.k
  of ekBin:
    let cmp = e.op in ["=", "<>", "!=", "<", ">", "<=", ">=", "!<", "!>"]
    if e.a[0].inconnu and not e.a[1].inconnu: e.a[0].retenir(typeDe(e.a[1]), cmp and e.a[1].k == ekCol)
    elif e.a[1].inconnu and not e.a[0].inconnu: e.a[1].retenir(typeDe(e.a[0]), cmp and e.a[0].k == ekCol)
  of ekBetween, ekInList, ekLike:
    var t = ty(tNull)
    for x in e.a: (if t.id == tNull and not x.inconnu: t = typeDe(x))
    if e.k == ekLike and t.id notin Strs: t = ty(tNVarchar, 4000)
    for x in e.a: (if x.inconnu: x.retenir(t, e.k != ekLike and e.a[0].k == ekCol))
  of ekInSub:
    if e.a[0].inconnu: (try: e.a[0].retenir(s.describe(e.sel, sc)[0].typ) except SqlErr: discard)
  of ekFunc:
    let f = e.s.toUpperAscii
    if f in ["ISNULL", "COALESCE", "NULLIF"]:
      var t = ty(tNull)
      for x in e.a: (if t.id == tNull and not x.inconnu: t = typeDe(x))
      for x in e.a: (if x.inconnu: x.retenir(t))
    elif f in ["UPPER", "LOWER", "LTRIM", "RTRIM", "TRIM", "LEN", "REVERSE", "REPLACE", "SUBSTRING", "LEFT", "RIGHT", "CHARINDEX", "STUFF"]:
      for i, x in e.a: (if x.inconnu: x.retenir(if i == 0 or f in ["REPLACE", "CHARINDEX"]: ty(tVarchar, 8000) else: ty(tInt)))
    elif f in ["ABS", "CEILING", "FLOOR", "ROUND", "SQRT", "POWER", "EXP", "LOG", "SIN", "COS", "TAN"]:
      for i, x in e.a: (if x.inconnu: x.retenir(if i == 0: ty(tFloat) else: ty(tInt)))
    elif f in ["DATEADD", "DATEDIFF", "YEAR", "MONTH", "DAY", "DATEPART", "DATENAME"]:
      for i, x in e.a: (if x.inconnu: x.retenir(if f == "DATEADD" and i == 0: ty(tInt) else: ty(tDateTime2, 0, 0, 7)))
  of ekCast:
    if e.a[0].inconnu: e.a[0].retenir(e.typ)
  of ekCase:
    var t = ty(tNull)
    for i in countup(1, e.a.high, 2): (if t.id == tNull and not e.a[i].inconnu: t = typeDe(e.a[i]))
    if e.a.len mod 2 == 1 and t.id == tNull and not e.a[^1].inconnu: t = typeDe(e.a[^1])
    for i in countup(1, e.a.high, 2): (if e.a[i].inconnu: e.a[i].retenir(t))
    if e.a.len mod 2 == 1 and e.a[^1].inconnu: e.a[^1].retenir(t)
  else: discard

proc parametresDe(s: Sess, tsql, declares: string): seq[tuple[n: string, t: SqlType, sortie: bool, formel: string]] =
  var noms: seq[string]
  let l = parseBatch(tsql)
  var locales = initHashSet[string]()
  for p in paramDefs(declares): locales.incl p.name
  let toks = tokenize(tsql)
  for i, t in toks:
    if t.k == tkVar and not t.s.startsWith("@@"):
      let n = lc(t.s)
      if i > 0 and toks[i - 1].k == tkId and toks[i - 1].u == "DECLARE" or i + 1 < toks.len and toks[i + 1].k == tkOp and toks[i + 1].s == "=" and (i == 0 or toks[i - 1].k == tkId and toks[i - 1].u in ["EXEC", "EXECUTE"] or toks[max(0, i - 1)].k in {tkId, tkQid} and l.len > 0 and l[0].k == sExec): (if toks[max(0, i - 1)].u == "DECLARE": locales.incl n; continue)
      if n notin locales and n notin noms: noms.add n
  let anc = s.devine
  let fr = s.frame
  var formels = initTable[string, (string, bool)]()
  var exacts = initTable[string, SqlType]()
  var nomsTypes = initTable[string, seq[string]]()
  s.devine = newTable[string, SqlType]()
  s.frame = s.newFrame(nil, "", s.frame)
  for p in paramDefs(declares): s.frame.vars[p.name] = VarBox(t: (if p.typName.len > 0: s.userType(p.typName) else: p.typ), v: Null)
  inc s.dry
  try:
    proc visite(l: seq[Stmt]) =
      for st in l:
        if st == nil: continue
        case st.k
        of sSelect:
          discard s.describe(st.sel, nil)
          # les sous-requêtes que la description n'a pas eu besoin de regarder
          deepExpr(st.sel.where, proc(x: Expr) = discard, proc(q: Select) = (try: discard s.describe(q, nil) except SqlErr: discard))
        of sInsert:
          let t = s.findTbl(st.tgt.parts)
          if t == nil: raise err(208, "Invalid object name '" & st.tgt.parts.join(".") & "'.")
          var cs: seq[int]
          if st.cols.len > 0:
            for c in st.cols:
              let k = t.colIdx(c)
              if k < 0: raise err(207, "Invalid column name '" & c & "'.")
              cs.add k
          else: (for i, c in t.cols: (if not c.identity and not c.computed and c.gen == "" and c.typ.id != tTimestamp: cs.add i))
          proc apparier(l: seq[Expr]) =
            for i, x in l:
              if i < cs.len and x.k == ekVar and x.s in noms: (if x.s notin exacts: exacts[x.s] = t.cols[cs[i]].typ)
              elif x.k notin {ekSlot, ekVar}: discard s.compile(x, nil)
          if st.sel != nil and st.sel.items.len == 0 and st.sel.frm.len == 1 and st.sel.frm[0].k == tsValues:
            for r in st.sel.frm[0].rows: r.apparier
          elif st.sel != nil:
            for i, it in st.sel.items: (if it.e.k == ekVar and i < cs.len and it.e.s in noms: exacts[it.e.s] = t.cols[cs[i]].typ)
            discard s.describe(st.sel, nil)
        of sUpdate, sDelete:
          let t = s.findTbl(st.tgt.parts)
          # la table visée n'est pas toujours nommée dans FROM
          var nommee = false
          let cible = st.tgt.parts[^1]
          proc voir(x: Src) = (if x != nil: ((if ciEq(x.alias, cible): nommee = true); voir(x.l); voir(x.r)))
          for x in st.frm: voir(x)
          let q = Select(items: @[SelItem(e: Expr(k: ekLit, val: iv(1), typ: ty(tInt)))], where: st.where, frm: (if nommee: st.frm else: @[st.tgt] & st.frm), src: st.src)
          for x in st.sets:
            let e = x.e
            if e.k == ekVar and e.s in noms and t != nil:
              let k = t.colIdx(x.alias.split('.')[^1])
              if k >= 0: exacts[e.s] = t.cols[k].typ
            else: q.items.add SelItem(e: e)
          discard s.describe(q, nil)
        of sMerge:
          let t = (try: s.findTbl(st.tgt.parts) except SqlErr: nil)
          let q = Select(items: @[SelItem(e: Expr(k: ekLit, val: iv(1), typ: ty(tInt)))], where: st.where, frm: @[st.tgt] & st.frm, src: st.src)
          for a in st.acts:
            if a.cond != nil: q.items.add SelItem(e: Expr(k: ekCase, a: @[a.cond, Expr(k: ekLit, val: iv(1), typ: ty(tInt))]))
            var cs: seq[int]
            if a.act == 'I' and t != nil: (if a.cols.len > 0: (for c in a.cols: cs.add t.colIdx(c)) else: cs = t.colList)
            for i, e in a.vals:
              if e.k == ekVar and e.s in noms and i < cs.len and cs[i] >= 0: exacts[e.s] = t.cols[cs[i]].typ
              elif e.k != ekSlot: q.items.add SelItem(e: e)
            for x in a.sets:
              let k = (if t == nil: -1 else: t.colIdx(x.alias.split('.')[^1]))
              if x.e.k == ekVar and x.e.s in noms and k >= 0: exacts[x.e.s] = t.cols[k].typ
              else: q.items.add SelItem(e: x.e)
          discard s.describe(q, nil)
        of sExec:
          let o = s.findObj(st.name)
          if o == nil or o.k != oProc: raise err(2812, "Could not find stored procedure '" & st.name.join(".") & "'.", 16, 62)
          for i, a in st.args:
            if a.e.k == ekVar and a.e.s in noms:
              for j, p in o.st.params:
                if (if a.name != "": p.name == a.name else: j == i):
                  exacts[a.e.s] = (if p.typName.len > 0: s.userType(p.typName) else: p.typ)
                  formels[a.e.s] = (p.name, p.output)
        of sIf, sWhile, sBlock, sTry: ((if st.e != nil: discard s.compile(st.e, nil)); visite(st.body); visite(st.els))
        of sSetVar: (if st.e != nil: discard s.compile(st.e, nil))
        of sDeclare:
          s.hoist(@[st])
          for p in st.params:
            if p.def != nil and p.def.k == ekVar and p.def.s in noms: exacts[p.def.s] = s.frame.vars[p.name].t; (if p.typName.len > 0: nomsTypes[p.def.s] = p.typName)
        else: discard
    visite(l)
    for n in noms:
      let t = (if n in exacts: exacts[n] else: s.devine.getOrDefault(n))
      if t.id == tNull:
        # rien ne dit son type
        if l.len > 0 and l[0].k == sSelect: raise err(11508, "The undeclared parameter '" & n & "' is used more than once in the batch being analyzed.")
        result.add (n, ty(tNVarchar, 4000), false, "")
      else: (let f = formels.getOrDefault(n); result.add (n, t, f[1], (if n in nomsTypes and t.id == tTable: "\1" & nomsTypes[n][^1] else: f[0])))
  finally: dec s.dry; s.devine = anc; s.frame = fr

proc cataloguePilotes(s: Sess, nm: string, a: proc(i: int, n: string): string, donne: proc(i: int, n: string): bool): int =
  ## procédures sp_columns, sp_sproc_columns… ; low(int) : pas l'une d'elles
  const Lies = {"sp_tables_ex": "sp_tables", "sp_columns_ex": "sp_columns", "sp_primarykeys": "sp_pkeys", "sp_foreignkeys": "sp_fkeys", "sp_indexes": "sp_statistics",
    "sp_table_privileges_ex": "sp_table_privileges", "sp_column_privileges_ex": "sp_column_privileges"}
  for (ex, simple) in Lies:
    if nm == ex:
      # mêmes procédures, précédées du nom d'un serveur : seul celui-ci répond
      if not ciEq(a(0, "@table_server"), srv.cfg.serverName): raise err(7202, "Could not find server '" & a(0, "@table_server") & "' in sys.servers. Verify that the correct server name was specified. If necessary, execute the stored procedure sp_addlinkedserver to add the server to sys.servers.", 11, 2)
      proc autre(n: string): string = n.replace("_owner", "_schema").replace("_qualifier", "_catalog")
      return s.cataloguePilotes(simple, proc(i: int, n: string): string = a(i + 1, autre(n)), proc(i: int, n: string): bool = donne(i + 1, autre(n)))
  let db = s.db
  let cent = nm.endsWith("_100") or nm.endsWith("_170") or nm.endsWith("_90")
  proc base(q: string, dite = false) = (if (q != "" or dite) and not ciEq(q, db.name): raise err(15250, "The database name component of the object qualifier must be the name of the current database."))
  var objs: seq[Obj]
  proc tables(nom, prop: string, motifs: bool): seq[Obj] =
    for o in db.objs.values:
      if o.k in {oTable, oView} and sousMotif(o.name, nom, motifs) and sousMotif(o.schema, prop, motifs) and s.voit(db, o): result.add o
    if nom.startsWith("#"): (let t = s.findTemp(nom.replace("[_]", "_")); if t != nil: result.add Obj(k: oTable, name: t.name, schema: "dbo", tbl: t))
    result.sort(proc(x, y: Obj): int = (result = cmpIgnoreCase(x.schema, y.schema); if result == 0: result = cmpIgnoreCase(x.name, y.name)))
  proc cols(o: Obj): seq[ColInfo] =
    if o.tbl != nil: result = o.tbl.cols
    else: (for c in s.viewCols(o): result.add ColInfo(name: c.name, typ: c.typ, nullable: c.nullable, identity: c.ident))
  let v3 = nm != "sp_datatype_info" or true
  proc suiteType(t: SqlType, nul: bool, rang: int, def: Value, sparse, jeu, calc, ident: bool): Row =
    ## colonnes communes, de DATA_TYPE à la fin
    let q = odbcDe(t, v3, nm != "sp_columns" or a(4, "@odbcver") == "3")
    @[iv(q.id), sv(nomOdbc(t, ident)), nR(q.prec), nR(q.lg), nR(q.ech), nR(q.base), iv(ord(nul)), Null, def, iv(q.sql), nR(q.sub), nR(q.octets), iv(rang), sv(if nul: "YES" else: "NO")]
  case nm
  of "sp_columns", "sp_columns_100", "sp_columns_90", "sp_columns_170":
    base(a(2, "@table_qualifier"))
    let motifs = a(5, "@fusepattern") != "0"
    let r = mkRel("TABLE_QUALIFIER;TABLE_OWNER;TABLE_NAME;COLUMN_NAME;DATA_TYPE s;TYPE_NAME;PRECISION i?;LENGTH i?;SCALE s?;RADIX s?;NULLABLE s;REMARKS n?;COLUMN_DEF x?;SQL_DATA_TYPE s;SQL_DATETIME_SUB s?;CHAR_OCTET_LENGTH i?;ORDINAL_POSITION i;IS_NULLABLE;SS_IS_SPARSE s?;SS_IS_COLUMN_SET s?;SS_IS_COMPUTED s?;SS_IS_IDENTITY s?;SS_UDT_CATALOG_NAME n?;SS_UDT_SCHEMA_NAME n?;SS_UDT_ASSEMBLY_TYPE_NAME x?;SS_XML_SCHEMACOLLECTION_CATALOG_NAME n?;SS_XML_SCHEMACOLLECTION_SCHEMA_NAME n?;SS_XML_SCHEMACOLLECTION_NAME n?;SS_DATA_TYPE t")
    for o in tables(a(0, "@table_name"), a(1, "@table_owner"), motifs):
      for i, c in cols(o):
        if not sousMotif(c.name, a(3, "@column_name"), motifs): continue
        let udt = c.typ.id in Geos
        r.rows.add @[sv(db.name), sv(o.schema), sv(o.name), sv(c.name)] & suiteType(c.typ, c.nullable, i + 1, (if c.def == nil or c.computed: Null else: sv(c.def.texteEntre)), false, false, c.computed, c.identity) &
          @[iv(ord(c.sparse)), iv(ord(c.jeu)), iv(ord(c.computed)), iv(ord(c.identity)), (if udt: sv(db.name) else: Null), (if udt: sv("sys") else: Null), (if udt: sv("Microsoft.SqlServer.Types.Sql" & (if c.typ.id == tGeog: "Geography" else: "Geometry") & ", Microsoft.SqlServer.Types, Version=11.0.0.0, Culture=neutral, PublicKeyToken=89845dcd8080cc91") else: Null), Null, Null, Null, iv(ssType(c.typ, c.nullable))]
    if nm == "sp_columns":                          # la forme d'origine n'a pas les colonnes ajoutées en 2008
      let (n1, n2) = (18, r.cols.len - 1)
      r.cols = r.cols[0 ..< n1] & r.cols[n2]
      var l = newRows()
      for x in r.rows: l.add x[0 ..< n1] & x[n2]
      r.rows = l
    s.sendRel(r); return 0
  of "sp_sproc_columns", "sp_sproc_columns_100", "sp_sproc_columns_90":
    base(a(2, "@procedure_qualifier"))
    let motifs = a(5, "@fusepattern") != "0"
    let r = mkRel("PROCEDURE_QUALIFIER;PROCEDURE_OWNER;PROCEDURE_NAME;COLUMN_NAME;COLUMN_TYPE s;DATA_TYPE s;TYPE_NAME;PRECISION i?;LENGTH i?;SCALE s?;RADIX s?;NULLABLE s;REMARKS n?;COLUMN_DEF x?;SQL_DATA_TYPE s;SQL_DATETIME_SUB s?;CHAR_OCTET_LENGTH i?;ORDINAL_POSITION i;IS_NULLABLE;SS_TYPE_CATALOG_NAME n?;SS_TYPE_SCHEMA_NAME n?;SS_UDT_CATALOG_NAME n?;SS_UDT_SCHEMA_NAME n?;SS_UDT_ASSEMBLY_TYPE_NAME x?;SS_XML_SCHEMACOLLECTION_CATALOG_NAME n?;SS_XML_SCHEMACOLLECTION_SCHEMA_NAME n?;SS_XML_SCHEMACOLLECTION_NAME n?;SS_DATA_TYPE t")
    let nom = a(0, "@procedure_name")
    let temp = nom.startsWith("#")
    for o0 in (if temp: srv.dbs["tempdb"] else: db).objs.values:
      let o = o0
      if o.k notin {oProc, oFunc} or not (if temp: ciEq(o.name, s.nomTemp(nom.replace("[_]", "_"))) else: sousMotif(o.name, nom.split(';')[0], motifs) and sousMotif(o.schema, a(1, "@procedure_owner"), motifs)): continue
      proc ajoute(n: string, genre: int, t: SqlType, tn: seq[string], rang: int, nul: bool) =
        if not sousMotif(n, a(3, "@column_name"), motifs): return
        var x = suiteType(t, nul, rang, Null, false, false, false, false)
        if t.id == tTable and tn.len > 0: (x[1] = sv(tn[^1]); x[2] = iv(0); x[3] = iv(2147483647))
        r.rows.add @[sv(db.name), sv(o.schema), sv(o.name & (if o.k == oProc: ";1" else: ";0")), sv(n), iv(genre)] & x &
          @[(if tn.len > 0: sv(db.name) else: Null), (if tn.len > 0: sv(if tn.len > 1: tn[^2] else: "dbo") else: Null), Null, Null, Null, Null, Null, Null, iv(ssType(t, true))]
      if o.k == oProc: ajoute("@RETURN_VALUE", 5, ty(tInt), @[], 0, false)
      elif o.st.s == "FN": ajoute("@RETURN_VALUE", 5, o.st.ret, @[], 0, true)
      else: ajoute("@TABLE_RETURN_VALUE", 3, ty(tTable), @["table"], 0, false)
      for i, p in o.st.params: ajoute(p.name, (if p.output: 2 else: 1), (if p.typName.len > 0: s.userType(p.typName) else: p.typ), p.typName, i + 1, true)
    s.sendRel(r); return 0
  of "sp_catalogs":
    let r = mkRel("TABLE_CAT;DESCRIPTION n?")
    if a(0, "@server_name") != "" and not ciEq(a(0, "@server_name"), srv.cfg.serverName): discard objLie(a(0, "@server_name"))
    for d in srv.dbs.values: r.rows.add @[sv(d.name), Null]
    s.sendRel(r); return 0
  of "sp_stored_procedures":
    base(a(2, "@sp_qualifier"))
    let motifs = a(3, "@fusepattern") != "0"
    let r = mkRel("PROCEDURE_QUALIFIER;PROCEDURE_OWNER;PROCEDURE_NAME;NUM_INPUT_PARAMS i;NUM_OUTPUT_PARAMS i;NUM_RESULT_SETS i;REMARKS n?;PROCEDURE_TYPE s")
    for o in db.objs.values: (if o.k in {oProc, oFunc} and sousMotif(o.name, a(0, "@sp_name"), motifs) and sousMotif(o.schema, a(1, "@sp_owner"), motifs) and s.voit(db, o): objs.add o)
    objs.sort(proc(x, y: Obj): int = cmpIgnoreCase(x.schema & "." & x.name, y.schema & "." & y.name))
    for o in objs: r.rows.add @[sv(db.name), sv(o.schema), sv(o.name & (if o.k == oProc: ";1" else: ";0")), iv(-1), iv(-1), iv(-1), Null, iv(2)]
    s.sendRel(r); return 0
  of "sp_tables":
    let motifs = a(4, "@fusepattern") != "0"
    let (nom, prop, qual, genres) = (a(0, "@table_name"), a(1, "@table_owner"), a(2, "@table_qualifier"), a(3, "@table_type").toUpperAscii)
    let r = mkRel("TABLE_QUALIFIER n?;TABLE_OWNER n?;TABLE_NAME n?;TABLE_TYPE n?;REMARKS n?")
    if qual == "%" and nom == "" and prop == "": (for d in srv.dbs.values: r.rows.add @[sv(d.name), Null, Null, Null, Null])
    elif prop == "%" and nom == "" and qual == "": (for x in db.schemas: r.rows.add @[Null, sv(x), Null, Null, Null])
    elif genres == "%" and nom == "" and qual == "": (for x in ["SYSTEM TABLE", "TABLE", "VIEW"]: r.rows.add @[Null, Null, Null, sv(x), Null])
    else:
      if qual != "%": base(qual)
      for k in [oTable, oView]:
        let g = (if k == oTable: "TABLE" else: "VIEW")
        if genres != "" and "'" & g & "'" notin genres and genres != g and genres != "%": continue
        for o in tables(nom, prop, motifs): (if o.k == k: r.rows.add @[sv(db.name), sv(o.schema), sv(o.name), sv(g), Null])
    s.sendRel(r); return 0
  of "sp_pkeys":
    base(a(2, "@table_qualifier"))
    let r = mkRel("TABLE_QUALIFIER;TABLE_OWNER;TABLE_NAME;COLUMN_NAME;KEY_SEQ s;PK_NAME n?")
    for o in tables(a(0, "@table_name"), a(1, "@table_owner"), false):
      if o.tbl != nil: (for x in o.tbl.ixs: (if x.pk: (for i, k in x.keys: r.rows.add @[sv(db.name), sv(o.schema), sv(o.name), sv(o.tbl.cols[k.c].name), iv(i + 1), sv(x.name)])))
    s.sendRel(r); return 0
  of "sp_fkeys":
    let r = mkRel("PKTABLE_QUALIFIER;PKTABLE_OWNER;PKTABLE_NAME;PKCOLUMN_NAME;FKTABLE_QUALIFIER;FKTABLE_OWNER;FKTABLE_NAME;FKCOLUMN_NAME;KEY_SEQ s;UPDATE_RULE s;DELETE_RULE s;FK_NAME n?;PK_NAME n?;DEFERRABILITY s")
    if donne(2, "@pktable_qualifier"): base(a(2, "@pktable_qualifier"), true)
    if donne(5, "@fktable_qualifier"): base(a(5, "@fktable_qualifier"), true)
    let (pn, pp, fn, fp) = (a(0, "@pktable_name"), a(1, "@pktable_owner"), a(3, "@fktable_name"), a(4, "@fktable_owner"))
    if pn == "" and fn == "": raise err(15252, "The primary or foreign key table name must be given.")
    proc regle(x: string): int = (case x
      of "CASCADE": 0
      of "SET NULL": 2
      of "SET DEFAULT": 3
      else: 1)
    for o in tables(fn, fp, false):
      if o.tbl == nil: continue
      for f in o.tbl.fks:
        let po = s.findObj(f.refT)
        if po == nil or not sousMotif(po.name, pn, false) or not sousMotif(po.schema, pp, false): continue
        let (_, pc) = s.fkParent(o.tbl, f)
        var cle = ""
        for x in po.tbl.ixs: (if (x.pk or x.uq) and x.keys.mapIt(it.c).sorted == pc.sorted: (cle = x.name; if x.pk: break))
        for i, c in f.cols: r.rows.add @[sv(db.name), sv(po.schema), sv(po.name), sv(po.tbl.cols[pc[i]].name), sv(db.name), sv(o.schema), sv(o.name), sv(o.tbl.cols[c].name), iv(i + 1), iv(regle(f.onUpd)), iv(regle(f.onDel)), sv(f.name), sN(cle), iv(7)]
    s.sendRel(r); return 0
  of "sp_tablecollations", "sp_tablecollations_90", "sp_tablecollations_100":
    # lue par SqlBulkCopy avant une copie en masse
    let p = nomDe(a(0, "@object")).filterIt(it != "")
    let t = (if p.len == 0: nil else: s.findTbl(p))
    if t == nil: raise err(15009, "The object '" & a(0, "@object") & "' does not exist in database '" & db.name & "' or is invalid for this operation.")
    let r = mkRel("colid i;name;tds_collation v?;collation n?")
    for i, c in t.cols: r.rows.add (if c.typ.id in Strs: @[iv(i + 1), sv(c.name), binv("\x0C\x04\xD0\x00\x00"), sv(c.typ.collation(db))] else: @[iv(i + 1), sv(c.name), Null, Null])
    s.sendRel(r); return 0
  of "sp_columns_managed", "sp_indexes_managed", "sp_indexcolumns_managed":
    # SqlConnection.GetSchema de .NET : catalogue, propriétaire, table, puis colonne ou index ; vide ou NULL = tous
    proc si(col: string, i: int, n: string): string = (let v = a(i, n); if v == "": "1 = 1" else: col & " = N'" & v.replace("'", "''") & "'")
    let commun = " where " & si("db_name()", 0, "@Catalog") & " and " & si("s.name", 1, "@Owner") & " and " & si("o.name", 2, "@Table")
    let q = (case nm
      of "sp_columns_managed":
        "select TABLE_CATALOG, TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME, ORDINAL_POSITION, COLUMN_DEFAULT, c.IS_NULLABLE, DATA_TYPE, CHARACTER_MAXIMUM_LENGTH, CHARACTER_OCTET_LENGTH, NUMERIC_PRECISION, NUMERIC_PRECISION_RADIX, NUMERIC_SCALE, DATETIME_PRECISION, CHARACTER_SET_CATALOG, CHARACTER_SET_SCHEMA, CHARACTER_SET_NAME, COLLATION_CATALOG, cast(0 as bit) IS_FILESTREAM, isnull(k.is_sparse, 0) IS_SPARSE, isnull(k.is_column_set, 0) IS_COLUMN_SET" &
          " from information_schema.columns c left join sys.columns k on k.object_id = object_id(quotename(c.TABLE_SCHEMA) + '.' + quotename(c.TABLE_NAME)) and k.name = c.COLUMN_NAME where " & si("TABLE_CATALOG", 0, "@Catalog") & " and " & si("TABLE_SCHEMA", 1, "@Owner") & " and " & si("TABLE_NAME", 2, "@Table") & " and " & si("COLUMN_NAME", 3, "@Column") &
          (if a(4, "@SchemaType") == "2": " and k.is_column_set = 1" else: "") & " order by TABLE_CATALOG, TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME"
      of "sp_indexes_managed":
        "select db_name() constraint_catalog, s.name constraint_schema, x.name constraint_name, db_name() table_catalog, s.name table_schema, o.name table_name, x.name index_name, x.type_desc from sys.indexes x join sys.objects o on o.object_id = x.object_id and o.type = 'U' join sys.schemas s on s.schema_id = o.schema_id" &
          commun & " and " & si("x.name", 3, "@Name") & " and x.index_id > 0 order by table_name, index_name"
      else:
        "select db_name() constraint_catalog, s.name constraint_schema, x.name constraint_name, db_name() table_catalog, s.name table_schema, o.name table_name, c.name column_name, cast(k.key_ordinal as int) ordinal_position, c.system_type_id KeyType, x.name index_name from sys.indexes x join sys.objects o on o.object_id = x.object_id and o.type = 'U' join sys.schemas s on s.schema_id = o.schema_id join sys.index_columns k on k.object_id = x.object_id and k.index_id = x.index_id join sys.columns c on c.object_id = k.object_id and c.column_id = k.column_id" &
          commun & " and " & si("x.name", 3, "@ConstraintName") & " and " & si("c.name", 4, "@Column") & " and k.is_included_column = 0 order by table_name, index_name, ordinal_position")
    s.execDyn(q, s.newFrame(nil, "", s.frame)); return 0
  of "sp_special_columns", "sp_special_columns_100", "sp_special_columns_90":
    base(a(2, "@table_qualifier"))
    let r = mkRel("SCOPE s?;COLUMN_NAME;DATA_TYPE s;TYPE_NAME;PRECISION i?;LENGTH i?;SCALE s?;PSEUDO_COLUMN s")
    let genre = a(3, "@col_type").toUpperAscii
    for o in tables(a(0, "@table_name"), a(1, "@table_owner"), false):
      if o.tbl == nil: continue
      var l: seq[int]
      if genre == "V": (for i, c in o.tbl.cols: (if c.typ.id == tTimestamp: l.add i))
      else:
        for passe in 0 .. 1:
          for x in o.tbl.ixs:
            if l.len == 0 and (if passe == 0: x.pk else: x.unique and x.filter == nil and x.genre == '\0') and (a(5, "@nullable").toUpperAscii != "O" or x.keys.allIt(not o.tbl.cols[it.c].nullable)): l = x.keys.mapIt(it.c)
      for i in l:
        let c = o.tbl.cols[i]
        let q = odbcDe(c.typ, v3, true)
        r.rows.add @[(if genre == "V": Null else: iv(if a(4, "@scope").toUpperAscii == "C": 0 else: 1)), sv(c.name), iv(q.id), sv(nomOdbc(c.typ, c.identity)), nR(q.prec), nR(q.lg), nR(q.ech), iv(1)]
    s.sendRel(r); return 0
  of "sp_statistics", "sp_statistics_100":
    base(a(2, "@table_qualifier"))
    let r = mkRel("TABLE_QUALIFIER;TABLE_OWNER;TABLE_NAME;NON_UNIQUE s?;INDEX_QUALIFIER n?;INDEX_NAME n?;TYPE s;SEQ_IN_INDEX s?;COLUMN_NAME n?;COLLATION c?;CARDINALITY i?;PAGES i?;FILTER_CONDITION x?")
    for o in tables(a(0, "@table_name"), a(1, "@table_owner"), a(6, "@fusepattern") == "1"):
      if o.tbl == nil: continue
      let t = o.tbl
      r.rows.add @[sv(db.name), sv(o.schema), sv(o.name), Null, Null, Null, iv(0), Null, Null, Null, iv(t.live), iv(t.pages(t.live)), Null]
      for g in [true, false]:
        for u in [true, false]:
          for x in t.ixs.sortedByIt(lc(it.name)):
            if x.clustered != g or x.unique != u or x.genre != '\0' or not sousMotif(x.name, a(3, "@index_name"), true): continue
            if a(4, "@is_unique").toUpperAscii == "Y" and not x.unique: continue
            for i, k in x.keys: r.rows.add @[sv(db.name), sv(o.schema), sv(o.name), iv(ord(not x.unique)), sv(o.name), sv(x.name), iv(if x.clustered: 1 else: 3), iv(i + 1), sv(t.cols[k.c].name), sv(if k.desc: "D" else: "A"), iv(t.live), iv(t.pages(t.live)), (if x.filter == nil: Null else: sv(x.filter.texteEntre))]
    s.sendRel(r); return 0
  of "sp_table_privileges", "sp_column_privileges":
    base(a(2, "@table_qualifier"))
    let parCol = nm == "sp_column_privileges"
    let r = mkRel("TABLE_QUALIFIER;TABLE_OWNER;TABLE_NAME;" & (if parCol: "COLUMN_NAME;" else: "") & "GRANTOR n?;GRANTEE;PRIVILEGE;IS_GRANTABLE")
    for o0 in tables(a(0, "@table_name"), a(1, "@table_owner"), not parCol):
      let o = o0
      proc ligne(col, donneur, qui, quoi: string, encore: bool) =
        r.rows.add (@[sv(db.name), sv(o.schema), sv(o.name)] & (if parCol: @[sv(col)] else: @[]) & @[sN(donneur), sv(qui), sv(quoi), sv(if encore: "YES" else: "NO")])
      for c in (if parCol: cols(o).mapIt(it.name) else: @[""]):
        if parCol and not sousMotif(c, a(3, "@column_name"), true): continue
        for p in (if parCol: @["INSERT", "REFERENCES", "SELECT", "UPDATE"] else: @["DELETE", "INSERT", "REFERENCES", "SELECT", "UPDATE"]): ligne(c, "dbo", "dbo", p, true)
    s.sendRel(r); return 0
  of "sp_datatype_info", "sp_datatype_info_100", "sp_datatype_info_90":
    let r = mkRel("TYPE_NAME;DATA_TYPE s;PRECISION i?;LITERAL_PREFIX n?;LITERAL_SUFFIX n?;CREATE_PARAMS n?;NULLABLE s;CASE_SENSITIVE s;SEARCHABLE s;UNSIGNED_ATTRIBUTE s?;MONEY s;AUTO_INCREMENT s?;LOCAL_TYPE_NAME;MINIMUM_SCALE s?;MAXIMUM_SCALE s?;SQL_DATA_TYPE s;SQL_DATETIME_SUB s?;NUM_PREC_RADIX i?;INTERVAL_PRECISION s?;USERTYPE s")
    let voulu = a(0, "@data_type")
    var l: seq[Row]
    proc ajoute(t: SqlType, nom, params: string, ident = false) =
      let q = odbcDe(t, v3, cent)
      if voulu notin ["", "0"] and voulu != $q.id: return
      let num = t.id in Nums
      let (g, d) = (if t.id in {tVarchar, tChar, tText, tGuid} + Dates: ("'", "'") elif t.id in {tNVarchar, tNChar, tNText, tXml}: ("N'", "'") elif t.id in {tBinary, tVarbinary, tImage, tTimestamp}: ("0x", "") elif t.id in {tMoney, tSmallMoney}: ("$", "") else: ("", ""))
      let prec = (if t.id in {tVarchar, tChar, tVarbinary, tBinary}: 8000 elif t.id in {tNVarchar, tNChar}: 4000 elif t.id == tDec: 38 else: q.prec)
      l.add @[sv(nom), iv(q.id), nR(prec), sN(g), sN(d), sN(params), iv(ord(not ident and t.id != tTimestamp)), iv(0), iv(if t.id in {tText, tNText}: 1 elif t.id in {tImage, tXml}: 0 elif t.id in Strs: 3 else: 2), (if num: iv(ord(t.id in {tTiny, tBit})) else: Null), iv(ord(t.id in {tMoney, tSmallMoney})), (if num: iv(ord(ident)) else: Null), sv(nom), (if t.id == tDec: iv(0) else: nR(q.ech)), (if t.id == tDec: iv(if ident: 0 else: 38) else: nR(q.ech)), iv(q.sql), nR(q.sub), nR(q.base), Null, iv(0)]
    for t in [tVariant, tGuid, tNText, tNVarchar, tNChar, tBit, tTiny, tBig, tImage, tVarbinary, tBinary, tTimestamp, tText, tChar, tDec, tMoney, tSmallMoney, tInt, tSmall, tFloat, tReal, tDateTime, tSmallDT, tVarchar, tXml, tDate, tTime, tDateTime2, tDTO]:
      let q = (if t in {tTime, tDateTime2, tDTO}: ty(t, 0, 0, 7) else: ty(t, 1))
      let p = (if t in {tNVarchar, tVarchar, tVarbinary}: "max length" elif t in {tNChar, tChar, tBinary}: "length" elif t == tDec: "precision,scale" elif t in {tTime, tDateTime2, tDTO}: "scale" else: "")
      if t == tVariant or t != tTable: ajoute(q, q.baseName, p)
      if t == tDec: ajoute(q, "numeric", p)
      if t == tNVarchar: (if voulu in ["", "0", "-9"]: ajoute(ty(tNVarchar, 128), "sysname", ""))
      if t in {tTiny, tBig, tInt, tSmall, tDec}: ajoute(q, q.baseName & (if t == tDec: "() identity" else: " identity"), (if t == tDec: "precision" else: ""), true)
    l.sort(proc(x, y: Row): int = cmp(x[1].i, y[1].i))
    for x in l: r.rows.add x
    s.sendRel(r); return 0
  of "sp_describe_undeclared_parameters":
    let r = mkRel("parameter_ordinal i;name;suggested_system_type_id i;suggested_system_type_name n?;suggested_max_length s;suggested_precision t;suggested_scale t;suggested_user_type_id i?;suggested_user_type_database n?;suggested_user_type_schema n?;suggested_user_type_name n?;suggested_assembly_qualified_type_name x?;suggested_xml_collection_id i?;suggested_xml_collection_database n?;suggested_xml_collection_schema n?;suggested_xml_collection_name n?;suggested_is_xml_document b;suggested_is_case_sensitive b;suggested_is_fixed_length_clr_type b;suggested_is_input b;suggested_is_output b;formal_parameter_name n?;suggested_tds_type_id i;suggested_tds_length i")
    for i, p in s.parametresDe(a(0, "@tsql"), a(1, "@params")):
      let t = p.t
      let (ti, tl) = tdsDe(t, true)
      let udt = t.id in Geos
      if t.id == tTable:
        let nt = p.formel.strip(chars = {'\1'})
        let o = db.objs.getOrDefault("$type." & lc(nt))
        r.rows.add @[iv(i + 1), sv(p.n), iv(243), Null, iv(-1), iv(0), iv(0), (if o != nil: iv(o.id) else: Null), sv(db.name), sv("dbo"), sv(if o != nil: o.name else: nt), Null, Null, Null, Null, Null, bv(false), bv(false), bv(false), bv(true), bv(false), Null, iv(243), iv(65535)]
        continue
      r.rows.add @[iv(i + 1), sv(p.n), iv(sysTypeSys(t)), (if udt: Null else: sv(t.typeName)), iv(t.maxLen), iv(precSys(t)), iv(echSys(t)), (if udt: iv(sysTypeId(t)) else: Null), (if udt: sv(db.name) else: Null), (if udt: sv("sys") else: Null), (if udt: sv(t.baseName) else: Null), Null, Null, Null, Null, Null, bv(false), bv(false), bv(false), bv(true), bv(p.sortie), sN(p.formel), iv(ti), iv(tl)]
    s.sendRel(r); return 0
  of "sp_describe_parameter_encryption":
    # aucune colonne chiffrée côté client : deux résultats, le premier vide
    s.sendRel(mkRel("column_encryption_key_ordinal i;database_id i;column_encryption_key_id i;column_encryption_key_version i;column_encryption_key_metadata_version B;column_encryption_key_encrypted_value v?;column_master_key_store_provider_name;column_master_key_path;column_encryption_key_encryption_algorithm_name"))
    let r = mkRel("parameter_ordinal i;parameter_name;column_encryption_algorithm t;column_encryption_type t;column_encryption_key_ordinal i;column_encryption_normalization_rule_version t")
    var noms: seq[string]
    let jetons = tokenize(a(1, "@params"))
    for t in jetons: (if t.k == tkVar: noms.add t.s)
    for i, p in paramDefs(a(1, "@params")): r.rows.add @[iv(i + 1), sv(if i < noms.len: noms[i] else: p.name), iv(0), iv(0), iv(0), iv(0)]
    s.sendRel(r); return 0
  of "sp_addmessage":
    let n = (try: parseInt(a(0, "@msgnum")) except ValueError: 0)
    if n < 50001: raise err(15040, "User-defined error messages must have an ID greater than 50000.")
    let sev = (try: parseInt(a(1, "@severity")) except ValueError: raise err(15041, "User-defined error messages must have a severity level between 1 and 25."))
    let lang = (let l = a(3, "@lang"); if l == "": "us_english" else: lc(l))
    let m = srv.dbs["master"]
    let cle = okey("$msg", $n)
    if cle in m.objs and a(5, "@replace").toLowerAscii != "replace" and lang notin m.objs[cle].chemin: 
      m.objs[cle].chemin.add lang
      return 0
    if cle in m.objs and a(5, "@replace").toLowerAscii != "replace": raise err(15043, "You must specify 'REPLACE' to overwrite an existing message.")
    s.atomic: s.addObj(m, Obj(id: newId(), k: oMsg, schema: "$msg", name: $n, text: a(2, "@msgtext"), start: sev, created: nowTicks(), modified: nowTicks()))
    return 0
  of "sp_dropmessage":
    let cle = okey("$msg", a(0, "@msgnum"))
    if cle notin srv.dbs["master"].objs: raise err(15179, "The message number " & a(0, "@msgnum") & " or specified language version does not exist.")
    s.atomic: s.delObj(srv.dbs["master"], cle)
    return 0
  of "sp_prepare", "sp_execute", "sp_unprepare", "sp_prepexec": low(int)
  else: low(int)
