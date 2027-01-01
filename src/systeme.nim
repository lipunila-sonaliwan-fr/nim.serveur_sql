# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- catalogue système (sys.*, INFORMATION_SCHEMA.*) et procédures système ----
proc tdsDe(t: SqlType, nul: bool): tuple[id, lg: int] =
  ## type et longueur tels qu'ils sont annoncés sur le réseau
  proc f(fixe, var1, n: int): tuple[id, lg: int] = ((if nul: var1 else: fixe), n)
  case t.id
  of tBit: f(50, 104, 1)
  of tTiny: f(48, 38, 1)
  of tSmall: f(52, 38, 2)
  of tInt: f(56, 38, 4)
  of tBig: f(127, 38, 8)
  of tReal: f(59, 109, 4)
  of tFloat: f(62, 109, 8)
  of tMoney: f(60, 110, 8)
  of tSmallMoney: f(122, 110, 4)
  of tDateTime: f(61, 111, 8)
  of tSmallDT: f(58, 111, 4)
  of tDate: (40, 3)
  of tTime: (41, t.maxLen)
  of tDateTime2: (42, t.maxLen)
  of tDTO: (43, t.maxLen)
  of tGuid: (36, 16)
  of tDec: ((if t.len == 1: 108 else: 106), 17)
  of tVarchar: (167, (if t.len < 0: 65535 else: t.len))
  of tChar: (175, t.len)
  of tNVarchar: (231, (if t.len < 0: 65535 else: 2 * t.len))
  of tNChar: (239, 2 * t.len)
  of tVarbinary: (165, (if t.len < 0: 65535 else: t.len))
  of tBinary: (173, t.len)
  of tTimestamp: (173, 8)
  of tText: (35, 2147483647)
  of tNText: (99, 2147483646)
  of tImage: (34, 2147483647)
  of tXml: (241, 2147483647)
  of tJson: (231, 65535)
  of tVector: (167, 65535)
  of tGeog, tGeom: (240, 65535)
  else: (98, 8009)
proc sysTypeId*(t: Tid): int =
  case t
  of tBit: 104
  of tTiny: 48
  of tSmall: 52
  of tInt, tNull: 56
  of tBig: 127
  of tReal: 59
  of tFloat: 62
  of tDec: 106
  of tMoney: 60
  of tSmallMoney: 122
  of tChar: 175
  of tVarchar: 167
  of tNChar: 239
  of tNVarchar: 231
  of tText: 35
  of tNText: 99
  of tXml: 241
  of tJson: 244
  of tVector: 245
  of tGeog: 130
  of tGeom: 129
  of tVariant: 98
  of tBinary: 173
  of tVarbinary: 165
  of tImage: 34
  of tTimestamp: 189
  of tGuid: 36
  of tDate: 40
  of tTime: 41
  of tSmallDT: 58
  of tDateTime: 61
  of tDateTime2: 42
  of tDTO: 43
  of tTable: 243
  of tCursor: 0
proc sysTypeId*(t: SqlType): int = (if t.id == tDec and t.len == 1: 108 else: sysTypeId(t.id))
proc sysTypeSys(t: SqlType): int = (if t.id in Geos: 240 else: sysTypeId(t))
proc sysTypeSys(t: Tid): int = (if t in Geos: 240 else: sysTypeId(t))        ## types CLR : un même type système
proc tempKb(): int = (for x in sessions: (if x.space != nil and x.space.pf != nil: result += x.space.pf.n * 8))
proc mkRel(spec: string): Rel =
  ## "nom type?;..." — ? = accepte null
  result = relOf(@[])
  for x in spec.split(';'):
    let p = x.strip.split(' ')
    let nul = p.len > 1 and p[1].endsWith("?")
    let tn = if p.len > 1: p[1].strip(chars = {'?'}) else: "n"
    result.cols.add RCol(name: p[0], nullable: nul, typ: (case tn
      of "i": ty(tInt)
      of "b": ty(tBit)
      of "d": ty(tDateTime)
      of "t": ty(tTiny)
      of "s": ty(tSmall)
      of "B": ty(tBig)
      of "c": ty(tChar, 2)
      of "x": ty(tNVarchar, -1)
      of "v": ty(tVarbinary, 85)
      of "D": ty(tDateTime2, 0, 0, 7)
      of "O": ty(tDTO, 0, 0, 7)
      of "g": ty(tGuid)
      of "f": ty(tFloat)
      of "N": ty(tDec, 1, 25, 0)
      of "M": ty(tDec, 1, 20, 0)
      of "w": ty(tVariant)
      of "X": ty(tXml)
      elif tn[0] == 'a': ty(tVarchar, parseInt(tn[1 .. ^1]))
      elif tn.len > 1: ty(tNVarchar, parseInt(tn[1 .. ^1]))
      else: ty(tNVarchar, 128)))
var vuesSys: Table[string, string]
for l in VuesSys.splitLines: (let k = l.find(' '); if k > 0: vuesSys[l[0 ..< k]] = l[k + 1 .. ^1])
const Infos = """
info.columns TABLE_CATALOG;TABLE_SCHEMA;TABLE_NAME;COLUMN_NAME;ORDINAL_POSITION i;COLUMN_DEFAULT n4000?;IS_NULLABLE a3;DATA_TYPE;CHARACTER_MAXIMUM_LENGTH i?;CHARACTER_OCTET_LENGTH i?;NUMERIC_PRECISION t?;NUMERIC_PRECISION_RADIX s?;NUMERIC_SCALE i?;DATETIME_PRECISION s?;CHARACTER_SET_CATALOG n?;CHARACTER_SET_SCHEMA n?;CHARACTER_SET_NAME n?;COLLATION_CATALOG n?;COLLATION_SCHEMA n?;COLLATION_NAME n?;DOMAIN_CATALOG n?;DOMAIN_SCHEMA n?;DOMAIN_NAME n?
info.parameters SPECIFIC_CATALOG;SPECIFIC_SCHEMA;SPECIFIC_NAME;ORDINAL_POSITION i;PARAMETER_MODE n10;IS_RESULT n10;AS_LOCATOR n10;PARAMETER_NAME;DATA_TYPE;CHARACTER_MAXIMUM_LENGTH i?;CHARACTER_OCTET_LENGTH i?;COLLATION_CATALOG n?;COLLATION_SCHEMA n?;COLLATION_NAME n?;CHARACTER_SET_CATALOG n?;CHARACTER_SET_SCHEMA n?;CHARACTER_SET_NAME n?;NUMERIC_PRECISION t?;NUMERIC_PRECISION_RADIX s?;NUMERIC_SCALE i?;DATETIME_PRECISION s?;INTERVAL_TYPE n30?;INTERVAL_PRECISION s?;USER_DEFINED_TYPE_CATALOG n?;USER_DEFINED_TYPE_SCHEMA n?;USER_DEFINED_TYPE_NAME n?;SCOPE_CATALOG n?;SCOPE_SCHEMA n?;SCOPE_NAME n?
info.routines SPECIFIC_CATALOG;SPECIFIC_SCHEMA;SPECIFIC_NAME;ROUTINE_CATALOG;ROUTINE_SCHEMA;ROUTINE_NAME;ROUTINE_TYPE n20;MODULE_CATALOG n?;MODULE_SCHEMA n?;MODULE_NAME n?;UDT_CATALOG n?;UDT_SCHEMA n?;UDT_NAME n?;DATA_TYPE n?;CHARACTER_MAXIMUM_LENGTH i?;CHARACTER_OCTET_LENGTH i?;COLLATION_CATALOG n?;COLLATION_SCHEMA n?;COLLATION_NAME n?;CHARACTER_SET_CATALOG n?;CHARACTER_SET_SCHEMA n?;CHARACTER_SET_NAME n?;NUMERIC_PRECISION t?;NUMERIC_PRECISION_RADIX s?;NUMERIC_SCALE i?;DATETIME_PRECISION s?;INTERVAL_TYPE n30?;INTERVAL_PRECISION s?;TYPE_UDT_CATALOG n?;TYPE_UDT_SCHEMA n?;TYPE_UDT_NAME n?;SCOPE_CATALOG n?;SCOPE_SCHEMA n?;SCOPE_NAME n?;MAXIMUM_CARDINALITY B?;DTD_IDENTIFIER n?;ROUTINE_BODY n30;ROUTINE_DEFINITION x?;EXTERNAL_NAME n?;EXTERNAL_LANGUAGE n30?;PARAMETER_STYLE n30?;IS_DETERMINISTIC n10;SQL_DATA_ACCESS n30;IS_NULL_CALL n10?;SQL_PATH n?;SCHEMA_LEVEL_ROUTINE n10;MAX_DYNAMIC_RESULT_SETS s?;IS_USER_DEFINED_CAST n10;IS_IMPLICITLY_INVOCABLE n10;CREATED d;LAST_ALTERED d
info.domains DOMAIN_CATALOG;DOMAIN_SCHEMA;DOMAIN_NAME;DATA_TYPE;CHARACTER_MAXIMUM_LENGTH i?;CHARACTER_OCTET_LENGTH i?;COLLATION_CATALOG n?;COLLATION_SCHEMA n?;COLLATION_NAME n?;CHARACTER_SET_CATALOG n?;CHARACTER_SET_SCHEMA n?;CHARACTER_SET_NAME n?;NUMERIC_PRECISION t?;NUMERIC_PRECISION_RADIX s?;NUMERIC_SCALE i?;DATETIME_PRECISION s?;DOMAIN_DEFAULT n4000?
info.schemata CATALOG_NAME;SCHEMA_NAME;SCHEMA_OWNER n?;DEFAULT_CHARACTER_SET_CATALOG n?;DEFAULT_CHARACTER_SET_SCHEMA n?;DEFAULT_CHARACTER_SET_NAME n?"""
for l in Infos.splitLines: (let k = l.find(' '); if k > 0: vuesSys[l[0 ..< k]] = l[k + 1 .. ^1])
proc nomsVuesSys(): seq[string] =
  {.cast(gcsafe).}: (for k in vuesSys.keys: (if '.' notin k: result.add k))
  result.sort
proc completer(nm: string, r: Rel): Rel =
  ## toutes les colonnes documentées, dans leur ordre ; celles que le serveur ne tient pas ont leur valeur ordinaire (0, NULL…)
  {.cast(gcsafe).}:
    let d = vuesSys.getOrDefault(nm)
    if d == "": return r
    result = mkRel(d)
  if r == nil: return
  var de: seq[int]
  var pris: HashSet[int]
  for x in result.cols.mitems:
    var j = -1
    for i, y in r.cols: (if j < 0 and ciEq(x.name, y.name): j = i)
    de.add j
    if j >= 0: (pris.incl j; x.typ = r.cols[j].typ; x.nullable = r.cols[j].nullable)
    elif x.typ.id in {tDateTime, tDateTime2, tDTO, tGuid, tVarbinary, tXml, tVariant} or x.name.endsWith("_lsn"): x.nullable = true
  let n = result.cols.len
  for i, y in r.cols: (if i notin pris: result.cols.add y)
  var defaut: Row
  for k in 0 ..< n:
    let x = result.cols[k]
    defaut.add (if x.nullable: Null elif x.typ.id == tBit: bv(false) elif x.typ.id in Ints: iv(0) elif x.typ.id == tFloat: fv(0) else: sv(""))
  for l in r.rows:
    var q = newSeqOfCap[Value](result.cols.len)
    for k in 0 ..< n: q.add (if de[k] >= 0: l[de[k]] else: defaut[k])
    for i in 0 ..< l.len: (if i notin pris: q.add l[i])
    result.rows.add q
proc normal(e: Expr, niv = 0): string =
  ## expression réécrite comme SQL Server la range : noms entre crochets, nombres entre parenthèses, IN et BETWEEN développés.
  ## niv : 0 rien autour, 1 OU, 2 ET, 3 NON, 4 comparaison, 5 addition, 6 multiplication, 7 signe
  proc par(n: int, t: string): string = (if niv > n: "(" & t & ")" else: t)
  proc typ(t: SqlType, parts: seq[string]): string =
    if parts.len > 0: return parts.mapIt("[" & it & "]").join(".")
    let n = t.typeName
    let k = n.find('(')
    if k < 0: "[" & n & "]" else: "[" & n[0 ..< k] & "]" & n[k .. ^1]
  if e == nil: raise newException(ValueError, "")
  case e.k
  of ekLit:
    case e.val.kind
    of vNull: "NULL"
    of vInt, vDec: "(" & toStr(e.val, e.typ, 2) & ")"
    of vFloat: "(" & e.text.strip & ")"
    of vStr: (if e.typ.id in NStrs: "N'" else: "'") & e.val.s[].replace("'", "''") & "'"
    of vBin: "0x" & toHex(e.val.s[])
    else: raise newException(ValueError, "")
  of ekCol: e.parts.mapIt("[" & it.replace("]", "]]") & "]").join(".")
  of ekUn: (if e.a[0].k == ekLit and e.op == "-" and e.a[0].val.kind in {vInt, vDec}: "(-" & toStr(e.a[0].val, e.a[0].typ, 2) & ")" else: par(7, e.op & normal(e.a[0], 7)))
  of ekBin:
    case e.op
    of "+", "-", "&", "|", "^": par(5, normal(e.a[0], 5) & e.op & normal(e.a[1], 6))
    of "*", "/", "%": par(6, normal(e.a[0], 6) & e.op & normal(e.a[1], 7))
    of "=", "<>", "<", ">", "<=", ">=": par(4, normal(e.a[0], 5) & e.op & normal(e.a[1], 5))
    of "!=": par(4, normal(e.a[0], 5) & "<>" & normal(e.a[1], 5))
    else: raise newException(ValueError, "")
  of ekAnd: par(2, e.a.mapIt(normal(it, 2)).join(" AND "))
  of ekOr: par(1, e.a.mapIt(normal(it, 1)).join(" OR "))
  of ekNot: par(3, "NOT " & normal(e.a[0], 3))
  of ekIsNull: par(4, normal(e.a[0], 5) & (if e.neg: " IS NOT NULL" else: " IS NULL"))
  of ekBetween:
    let x = normal(e.a[0], 5)
    if e.neg: par(1, x & "<" & normal(e.a[1], 5) & " OR " & x & ">" & normal(e.a[2], 5))
    else: par(2, x & ">=" & normal(e.a[1], 5) & " AND " & x & "<=" & normal(e.a[2], 5))
  of ekInList:
    let x = normal(e.a[0], 5)
    var l: seq[string]
    for i in countdown(e.a.high, 1): l.add x & (if e.neg: "<>" else: "=") & normal(e.a[i], 5)
    par((if e.neg: 2 else: 1), l.join(if e.neg: " AND " else: " OR "))
  of ekLike: par((if e.neg: 3 else: 4), (if e.neg: "NOT " else: "") & normal(e.a[0], 5) & " like " & normal(e.a[1], 5) & (if e.a.len > 2: " escape " & normal(e.a[2], 5) else: ""))
  of ekCast:
    let c = e.op.startsWith("TRY")
    (if c: "TRY_CAST(" & normal(e.a[0]) & " AS " & typ(e.typ, e.parts) & ")" else: "CONVERT(" & typ(e.typ, e.parts) & "," & normal(e.a[0]) & (if e.a.len > 1: "," & normal(e.a[1]) else: "") & ")")
  of ekCase:
    var r = "case"
    var i = 0
    while i + 1 < e.a.len: (r.add " when " & normal(e.a[i]) & " then " & normal(e.a[i + 1]); i += 2)
    if i < e.a.len: r.add " else " & normal(e.a[i])
    r & " end"
  of ekFunc:
    if e.over != nil or e.sel != nil or e.ord.len > 0 or e.dist or e.s.startsWith("$") or "::" in e.s: raise newException(ValueError, "")
    if e.parts.len == 1 and e.s notin ["DATEADD", "DATEDIFF", "DATEDIFF_BIG", "DATEPART", "DATENAME", "DATETRUNC"] and e.op != "": raise newException(ValueError, "")
    if e.parts.len == 1 and not e.text.contains('('): return lc(e.parts[0]) & (if e.s == "CURRENT_TIMESTAMP": "" else: "()")
    (if e.parts.len > 1: e.parts.mapIt("[" & it & "]").join(".") else: lc(e.parts[0])) & "(" & (if e.op != "" and e.parts.len == 1: e.op & (if e.a.len > 0: "," else: "") else: "") & e.a.mapIt(normal(it)).join(",") & ")"
  else: raise newException(ValueError, "")
proc texteEntre(e: Expr): string =
  ## texte d'une expression, entre parenthèses, tel que le catalogue de SQL Server le montre
  try:
    let r = normal(e)
    return (if r.startsWith("(") and e.k in {ekLit, ekUn} or not r.startsWith("("): "(" & r & ")" else: r)
  except ValueError: discard          # forme que normal ne sait pas écrire : le texte d'origine
  var t = e.text.strip
  var (n, q) = (0, false)
  for c in t: (if c == '\'': q = not q elif not q: (if c == '(': inc n elif c == ')': dec n))
  while n < 0 and t.endsWith(")"): (t.setLen t.len - 1; t = t.strip; inc n)       # la parenthèse fermante du texte d'origine, sans son ouvrante
  if e.k == ekLit and e.val.kind in {vInt, vDec, vFloat}: "((" & t & "))" else: "(" & t & ")"
proc sN(x: string): Value = (if x == "": Null else: sv(x))
proc objType(o: Obj): (string, string) =
  case o.k
  of oTable: ("U ", "USER_TABLE")
  of oView: ("V ", "VIEW")
  of oProc: ("P ", "SQL_STORED_PROCEDURE")
  of oTrig: ("TR", "SQL_TRIGGER")
  of oSeq: ("SO", "SEQUENCE_OBJECT")
  of oSyn: ("SN", "SYNONYM")
  of oLie: ("LS", "LINKED_SERVER")
  of oAud: ("AU", "AUDIT")
  of oXsd: ("  ", "XML_SCHEMA_COLLECTION")
  of oLuc: ("  ", "LUCENE_INDEX")
  of oFunc: (case o.st.s
    of "FN": ("FN", "SQL_SCALAR_FUNCTION")
    of "IF": ("IF", "SQL_INLINE_TABLE_VALUED_FUNCTION")
    else: ("TF", "SQL_TABLE_VALUED_FUNCTION"))
  else: ("  ", "")
proc hid(id: int, name: string): int = 100_000_000 + abs(hash(lc(name)) xor id * 7919) mod 1_900_000_000
iterator tempTbls(): tuple[s: Sess, t: Tbl] =
  ## tables temporaires de toutes les sessions ; chacune ne peut nommer que les siennes
  for x in sessions:
    var vus: seq[Frame]
    var file = @[x.frame]
    while file.len > 0:
      let f = file.pop
      if f == nil or f in vus: continue
      vus.add f; file.add f.parent; file.add f.caller
      for t in f.temps.values: yield (x, t)
proc longName(x: Sess, t: Tbl): string = t.name & repeat('_', max(0, 116 - t.name.len)) & toHex(x.id * 65536 + (t.id and 0xffff), 12)   ## nom unique, comme SQL Server
proc vueCatalogue(s: Sess, schema, name: string): Rel =
  let db = s.db
  let nm = lc(name)
  if not s.estSysadmin:
    s.accesBase(db)
    if nm.startsWith("dm_") and nm notin ["dm_exec_sessions", "dm_exec_requests", "dm_exec_connections", "dm_db_index_usage_stats", "dm_db_partition_stats"]: s.exigeServeur("VIEW SERVER STATE")
  proc sid(n: string): Value = (for i, x in db.schemas: (if ciEq(x, n): return iv(i + 1))); iv(1)
  var objs: seq[Obj]
  for o in db.objs.values: (if o.k in {oTable, oView, oProc, oFunc, oTrig, oSeq, oSyn} and not o.estDdl and s.voit(db, o): objs.add o)
  var ddls: seq[Obj]             # déclencheurs DDL : visibles par sys.triggers et sys.sql_modules, non par sys.objects
  if nbDdl != 0 and nm in ["triggers", "sql_modules", "all_sql_modules"]: (for o in db.objs.values: (if o.estDdl: ddls.add o))
  if db.name == "tempdb": (for x, t in tempTbls(): objs.add Obj(id: -t.id, k: oTable, schema: "dbo", name: longName(x, t), tbl: t, created: x.login, modified: x.login))
  proc colsOf(o: Obj): seq[ColInfo] =
    if o.k == oTable or o.tbl != nil: o.tbl.cols
    elif o.k == oView: (var r: seq[ColInfo]; (for c in s.viewCols(o): r.add ColInfo(name: c.name, typ: c.typ, nullable: c.nullable)); r)
    else: @[]
  proc parentId(o: Obj): int = (let p = db.objs.getOrDefault(o.parent); if p == nil: 0 else: p.id)
  if schema == "information_schema":
    case nm
    of "tables":
      result = mkRel("TABLE_CATALOG;TABLE_SCHEMA;TABLE_NAME;TABLE_TYPE")
      for o in objs: (if o.k in {oTable, oView}: result.rows.add @[sv(db.name), sv(o.schema), sv(o.name), sv(if o.k == oTable: "BASE TABLE" else: "VIEW")])
    of "columns":
      result = mkRel("TABLE_CATALOG;TABLE_SCHEMA;TABLE_NAME;COLUMN_NAME n?;ORDINAL_POSITION i;COLUMN_DEFAULT n4000?;IS_NULLABLE a3?;DATA_TYPE n?;CHARACTER_MAXIMUM_LENGTH i?;CHARACTER_OCTET_LENGTH i?;NUMERIC_PRECISION t?;NUMERIC_PRECISION_RADIX s?;NUMERIC_SCALE i?;DATETIME_PRECISION s?;CHARACTER_SET_NAME n?;COLLATION_NAME n?")
      for o in objs:
        for i, c in colsOf(o):
          let t = c.typ
          let ch = t.id in Strs + Bins
          let p = case t.id
            of tInt: 10
            of tBig: 19
            of tSmall: 5
            of tTiny: 3
            of tFloat: 53
            of tReal: 24
            of tDec, tMoney, tSmallMoney: t.prec
            else: 0
          result.rows.add @[sv(db.name), sv(o.schema), sv(o.name), sv(c.name), iv(i + 1), (if c.def == nil or c.computed: Null else: sv(c.def.texteEntre)), sv(if c.nullable: "YES" else: "NO"), sv(t.baseName),
            (if ch: iv(t.len) else: Null), (if ch: iv(t.maxLen) else: Null), (if p > 0: iv(p) else: Null), (if p > 0: iv(if t.id in {tFloat, tReal}: 2 else: 10) else: Null), (if p > 0 and t.id notin {tFloat, tReal}: iv(t.scale) else: Null),
            (if t.id in Dates: iv(if t.id == tDateTime: 3 else: t.scale) else: Null), (if t.id in Strs: sv(if t.id in NStrs: "UNICODE" else: "iso_1") else: Null), (if t.id in Strs: sv(t.collation(db)) else: Null)]
    of "views":
      result = mkRel("TABLE_CATALOG;TABLE_SCHEMA;TABLE_NAME;VIEW_DEFINITION x?;CHECK_OPTION;IS_UPDATABLE")
      for o in objs: (if o.k == oView: result.rows.add @[sv(db.name), sv(o.schema), sv(o.name), (if s.texteVisible(db, o): sv(o.text) else: Null), sv("NONE"), sv("NO")])
    of "routines":
      result = mkRel("SPECIFIC_CATALOG;SPECIFIC_SCHEMA;SPECIFIC_NAME;ROUTINE_CATALOG;ROUTINE_SCHEMA;ROUTINE_NAME;ROUTINE_TYPE;DATA_TYPE n?;ROUTINE_DEFINITION x?;CREATED d;LAST_ALTERED d")
      for o in objs: (if o.k in {oProc, oFunc}: result.rows.add @[sv(db.name), sv(o.schema), sv(o.name), sv(db.name), sv(o.schema), sv(o.name), sv(if o.k == oProc: "PROCEDURE" else: "FUNCTION"), (if o.k == oFunc: sv(if o.st.s == "FN": o.st.ret.baseName else: "TABLE") else: Null), (if s.texteVisible(db, o): sv(o.text) else: Null), dtv(o.created), dtv(o.modified)])
    of "schemata":
      result = mkRel("CATALOG_NAME;SCHEMA_NAME;SCHEMA_OWNER;DEFAULT_CHARACTER_SET_NAME")
      for x in db.schemas: result.rows.add @[sv(db.name), sv(x), sv("dbo"), sv("iso_1")]
    of "table_constraints", "key_column_usage":
      result = if nm[0] == 't': mkRel("CONSTRAINT_CATALOG;CONSTRAINT_SCHEMA;CONSTRAINT_NAME;TABLE_CATALOG;TABLE_SCHEMA;TABLE_NAME;CONSTRAINT_TYPE;IS_DEFERRABLE;INITIALLY_DEFERRED") else: mkRel("CONSTRAINT_CATALOG;CONSTRAINT_SCHEMA;CONSTRAINT_NAME;TABLE_CATALOG;TABLE_SCHEMA;TABLE_NAME;COLUMN_NAME;ORDINAL_POSITION i")
      for ob in objs:
        let o = ob
        if o.k != oTable: continue
        let h = @[sv(db.name), sv(o.schema)]
        proc add(res: Rel, cn, ct: string, cs: seq[int]) =
          if nm[0] == 't': res.rows.add h & @[sv(cn)] & h & @[sv(o.name), sv(ct), sv("NO"), sv("NO")]
          else: (for i, c in cs: res.rows.add h & @[sv(cn)] & h & @[sv(o.name), sv(o.tbl.cols[c].name), iv(i + 1)])
        for x in o.tbl.ixs: (if x.pk or x.uq: (var cs: seq[int]; (for k in x.keys: cs.add k.c); result.add(x.name, (if x.pk: "PRIMARY KEY" else: "UNIQUE"), cs)))
        for f in o.tbl.fks: result.add(f.name, "FOREIGN KEY", f.cols)
        if nm[0] == 't': (for c in o.tbl.checks: result.add(c.name, "CHECK", @[]))
    of "parameters":
      result = mkRel("SPECIFIC_CATALOG;SPECIFIC_SCHEMA;SPECIFIC_NAME;ORDINAL_POSITION i;PARAMETER_MODE;PARAMETER_NAME;DATA_TYPE;CHARACTER_MAXIMUM_LENGTH i?")
      result.cols.add mkRel("IS_RESULT n10;AS_LOCATOR n10;CHARACTER_OCTET_LENGTH i?;NUMERIC_PRECISION t?;NUMERIC_PRECISION_RADIX s?;NUMERIC_SCALE i?;USER_DEFINED_TYPE_CATALOG n?;USER_DEFINED_TYPE_SCHEMA n?;USER_DEFINED_TYPE_NAME n?;COLLATION_NAME n?;CHARACTER_SET_NAME n?;DATETIME_PRECISION s?").cols
      for o in objs:
        if o.k notin {oProc, oFunc}: continue
        proc ligne(o: Obj, rang: int, mode, nom: string, t: SqlType, tn: seq[string], ret: bool): Row =
          let table = tn.len > 0 and (let y = db.objs.getOrDefault("$type." & lc(tn[^1])); y != nil and y.tbl != nil)
          let num = not table and t.id in Nums - {tBit}
          @[sv(db.name), sv(o.schema), sv(o.name), iv(rang), sv(mode), sv(nom), sv(if table: "table type" else: t.baseName), (if t.id in Strs + Bins: iv(t.len) else: Null),
            sv(if ret: "YES" else: "NO"), sv("NO"), (if t.id in Strs + Bins: iv(t.maxLen) else: Null), (if num: iv(precSys(t)) else: Null), (if num: iv(if t.id in {tFloat, tReal}: 2 else: 10) else: Null), (if num and t.id notin {tFloat, tReal}: iv(echSys(t)) else: Null),
            (if tn.len > 0: sv(db.name) else: Null), (if tn.len > 0: sv(if tn.len > 1: tn[^2] else: "dbo") else: Null), (if tn.len > 0: sv(tn[^1]) else: Null),
            (if t.id in Strs and not table: sv(t.collation(db)) else: Null), (if t.id in Strs and not table: sv(if t.id in NStrs: "UNICODE" else: "iso_1") else: Null), (if t.id in Dates: iv(if t.id == tDateTime: 3 else: t.scale) else: Null)]
        if o.k == oFunc and o.st.s == "FN": result.rows.add ligne(o, 0, "OUT", "", o.st.ret, @[], true)
        for i, p in o.st.params: result.rows.add ligne(o, i + 1, (if p.output: "INOUT" else: "IN"), p.name, p.typ, p.typName, false)
    of "referential_constraints":
      result = mkRel("CONSTRAINT_CATALOG;CONSTRAINT_SCHEMA;CONSTRAINT_NAME;UNIQUE_CONSTRAINT_CATALOG n?;UNIQUE_CONSTRAINT_SCHEMA n?;UNIQUE_CONSTRAINT_NAME n?;MATCH_OPTION n7;UPDATE_RULE n11;DELETE_RULE n11")
      for o in objs:
        if o.k != oTable: continue
        for f in o.tbl.fks:
          let po = db.objs.getOrDefault(okey(f.refT[0], f.refT[^1]))
          var (cle, tri) = ("", newSeq[int]())
          if po != nil and po.tbl != nil:
            for n in f.refCols: tri.add po.tbl.colIdx(n)
            for x in po.tbl.ixs: (if (x.pk or x.uq) and (tri.len == 0 and x.pk or x.keys.mapIt(it.c).sorted == tri.sorted) and (cle == "" or x.pk): cle = x.name)
          proc regle(x: string): Value = sv(if x == "": "NO ACTION" else: x.toUpperAscii)
          result.rows.add @[sv(db.name), sv(o.schema), sv(f.name), sv(db.name), sv(f.refT[0]), sN(cle), sv("SIMPLE"), regle(f.onUpd), regle(f.onDel)]
    of "check_constraints":
      result = mkRel("CONSTRAINT_CATALOG;CONSTRAINT_SCHEMA;CONSTRAINT_NAME;CHECK_CLAUSE n4000?")
      for o in objs: (if o.k == oTable: (for c in o.tbl.checks: result.rows.add @[sv(db.name), sv(o.schema), sv(c.name), sv(c.e.texteEntre)]))
    of "constraint_column_usage", "constraint_table_usage":
      let col = nm == "constraint_column_usage"
      result = mkRel("TABLE_CATALOG;TABLE_SCHEMA;TABLE_NAME;" & (if col: "COLUMN_NAME n?;" else: "") & "CONSTRAINT_CATALOG;CONSTRAINT_SCHEMA;CONSTRAINT_NAME")
      for o0 in objs:
        let o = o0
        if o.k != oTable: continue
        proc add(res: Rel, cn: string, cs: seq[int]) =
          for c in (if col: cs else: @[0]): res.rows.add @[sv(db.name), sv(o.schema), sv(o.name)] & (if col: @[sv(o.tbl.cols[c].name)] else: @[]) & @[sv(db.name), sv(o.schema), sv(cn)]
        for x in o.tbl.ixs: (if x.pk or x.uq: result.add(x.name, x.keys.mapIt(it.c)))
        for f in o.tbl.fks: result.add(f.name, f.cols)
        for c in o.tbl.checks:
          var cs: seq[int]
          let t = o.tbl
          walk(c.e, proc(e: Expr): bool = (if e.k == ekCol: (let i = t.colIdx(e.parts[^1]); if i >= 0 and i notin cs: cs.add i)); true)
          result.add(c.name, cs)
    of "sequences":
      result = mkRel("SEQUENCE_CATALOG;SEQUENCE_SCHEMA;SEQUENCE_NAME;DATA_TYPE;NUMERIC_PRECISION t?;NUMERIC_PRECISION_RADIX s?;NUMERIC_SCALE i?;START_VALUE w?;MINIMUM_VALUE w?;MAXIMUM_VALUE w?;INCREMENT w?;CYCLE_OPTION i?;DECLARED_DATA_TYPE i?;DECLARED_NUMERIC_PRECISION i?;DECLARED_NUMERIC_SCALE i?")
      for o in objs: (if o.k == oSeq: result.rows.add @[sv(db.name), sv(o.schema), sv(o.name), sv(o.typ.baseName), iv(precSys(o.typ)), iv(10), iv(echSys(o.typ)), iv(o.start), Null, Null, iv(o.inc), iv(ord(o.cycle)), Null, Null, Null])
    of "domains":
      result = mkRel("DOMAIN_CATALOG;DOMAIN_SCHEMA;DOMAIN_NAME;DATA_TYPE;CHARACTER_MAXIMUM_LENGTH i?")
      for o in db.objs.values: (if o.k == oType and o.tbl == nil: result.rows.add @[sv(db.name), sv(if o.schema.startsWith("$"): "dbo" else: o.schema), sv(o.name), sv(o.typ.baseName), (if o.typ.id in Strs + Bins: iv(o.typ.len) else: Null)])
    else: return nil
    result = completer("info." & nm, result)
    return
  if schema notin ["sys", "dbo"] or schema == "dbo" and not nm.startsWith("sys") and nm != "spt_values": return nil
  case nm
  of "spt_values":
    result = mkRel("name n?;number i;type c;low i?;high i?;status i?")
    for i in 0 .. 2047: result.rows.add @[Null, iv(i), sv("P  "), iv(i div 8 + 1), iv(1 shl (i mod 8)), iv(0)]
    result.rows.add @[sv("WINDOWS/NT"), iv(1), sv("E  "), iv(8192), Null, iv(0)]
  of "databases", "sysdatabases":
    result = mkRel("name;database_id i;source_database_id i?;owner_sid v?;create_date d;compatibility_level t;collation_name n?;user_access t;user_access_desc;is_read_only b;is_auto_close_on b;is_auto_shrink_on b;state t;state_desc;is_in_standby b;snapshot_isolation_state t;snapshot_isolation_state_desc;is_read_committed_snapshot_on b;recovery_model t;recovery_model_desc;page_verify_option t;is_fulltext_enabled b;is_trustworthy_on b;is_encrypted b;is_query_store_on b;containment t;dbid i;is_ansi_null_default_on b;is_ansi_nulls_on b;is_concat_null_yields_null_on b;is_auto_create_stats_on b;is_auto_update_stats_on b;page_verify_option_desc;service_broker_guid g;log_reuse_wait t;log_reuse_wait_desc")
    for d in srv.dbs.values: result.rows.add @[sv(d.name), iv(d.id), Null, binv("\x01"), dtv(d.created), iv(d.compat), sv(d.collation), iv(0), sv("MULTI_USER"), bv(false), bv(false), bv(false), iv(d.etatBase.k), sv(d.etatBase.t), bv(false), iv(ord(d.snap)), sv(if d.snap: "ON" else: "OFF"), bv(d.rcsi), iv([3, 1, 2][d.modele]), sv(["SIMPLE", "FULL", "BULK_LOGGED"][d.modele]), iv(2), bv(true), bv(false), bv(false), bv(false), iv(0), iv(d.id),
      bv(false), bv(false), bv(false), bv(true), bv(true), sv("CHECKSUM"), binv(md5(d.name & $d.id)[0 .. 15]), iv(d.attenteJournal.k), sv(d.attenteJournal.t)]
  of "database_recovery_status":
    result = mkRel("database_id i;database_guid g?;family_guid g?;last_log_backup_lsn N?;recovery_fork_guid g?;first_recovery_fork_guid g?;fork_point_lsn N?")
    for d in srv.dbs.values:
      let g = (if d.chaine != "": binv(guidPq(d.chaine)) else: Null)
      result.rows.add @[iv(d.id), binv(md5(d.name & $d.id)[0 .. 15]), g, (if d.chaine != "": dv(parseDec(lsnTexte(d.lsnLog))) else: Null), g, Null, Null]
  of "dm_db_log_space_usage":
    result = mkRel("database_id s;total_log_size_in_bytes B;used_log_space_in_bytes B;used_log_space_in_percent f;log_space_in_bytes_since_last_backup B")
    let n = octetsJournal()
    result.rows.add @[iv(db.id), iv(n), iv(n), fv(if n > 0: 100.0 else: 0.0), iv(if db.chaine != "": n else: 0)]
  of "dm_db_log_stats":
    result = mkRel("database_id i;recovery_model n60;total_log_size_mb f;active_log_size_mb f;log_truncation_holdup_reason n60;log_backup_lsn n24?")
    for d in srv.dbs.values: result.rows.add @[iv(d.id), sv(["SIMPLE", "FULL", "BULK_LOGGED"][d.modele]), fv(octetsJournal().float / 1048576), fv(octetsJournal().float / 1048576), sv(d.attenteJournal.t), (if d.chaine != "": sv(lsnTexte(d.lsnLog)) else: Null)]
  of "schemas":
    result = mkRel("name;schema_id i;principal_id i")
    for i, x in db.schemas: result.rows.add @[sv(x), iv(i + 1), iv(if i > 0 and i < 4: i + 1 else: db.proprioSchema(x))]
  of "objects", "all_objects", "sysobjects", "tables", "views", "procedures", "all_views", "triggers", "system_objects", "system_views":
    result = mkRel("name;object_id i;principal_id i?;schema_id i;parent_object_id i;type c;type_desc;create_date d;modify_date d;is_ms_shipped b;is_published b;is_schema_published b;id i;xtype c;is_disabled b;temporal_type t;temporal_type_desc;is_memory_optimized b;durability_desc;parent_id i;is_instead_of_trigger b;history_table_id i?;uid i;lob_data_space_id i;is_replicated b;is_filetable b;is_external b;is_node b;is_edge b;ledger_type t;current_value B?;start_value B?;increment B?;parent_class t;parent_class_desc")
    for o in (if nm == "triggers": objs & ddls else: objs):
      let ok = (case nm
        of "tables": o.k == oTable
        of "views", "all_views", "system_views": o.k == oView
        of "procedures": o.k == oProc
        of "triggers": o.k == oTrig
        of "sequences": o.k == oSeq
        else: true)
      if not ok: continue
      let (t, d) = objType(o)
      let te = o.k == oTable and o.tbl.hist.len > 0
      result.rows.add @[sv(o.name), iv(o.id), Null, sid(o.schema), iv(parentId(o)), sv(t), sv(d), dtv(o.created), dtv(o.modified), bv(false), bv(false), bv(false), iv(o.id), sv(t), bv(o.disabled), iv(if te: 2 else: 0), sv(if te: "SYSTEM_VERSIONED_TEMPORAL_TABLE" else: "NON_TEMPORAL_TABLE"),
        bv(o.k == oTable and o.tbl.memOpt), sv(if o.k == oTable and o.tbl.schemaOnly: "SCHEMA_ONLY" else: "SCHEMA_AND_DATA"), iv(parentId(o)), bv(o.k == oTrig and o.st.s == "INSTEAD"), Null, sid(o.schema), iv(0), bv(false), bv(false), bv(false), bv(false), bv(false), iv(0), (if o.k == oSeq: iv(o.cur) else: Null), (if o.k == oSeq: iv(o.start) else: Null), (if o.k == oSeq: iv(o.inc) else: Null), iv(if o.estDdl: 0 else: 1), sv(if o.estDdl: "DATABASE" else: "OBJECT_OR_COLUMN")]
      if nm in ["objects", "all_objects", "sysobjects"] and o.k == oTable:
        for x in o.tbl.ixs: (if x.pk or x.uq: (var r = result.rows[^1]; r[0] = sv(x.name); r[1] = iv(hid(o.id, x.name)); r[4] = iv(o.id); r[5] = sv(if x.pk: "PK" else: "UQ"); r[6] = sv(if x.pk: "PRIMARY_KEY_CONSTRAINT" else: "UNIQUE_CONSTRAINT"); r[13] = r[5]; result.rows.add r))
    let noms = (if nm in ["all_objects", "system_objects", "all_views", "system_views"]: nomsVuesSys() else: @[])
    if nm in ["system_objects", "system_views"]: result.rows = newRows()
    if noms.len > 0:   # objets système : beaucoup de scripts s'en servent comme générateur de lignes
      for i in 1 .. (if nm in ["all_views", "system_views"]: noms.len else: 2200):
        var r = newSeq[Value](result.cols.len)
        r[0] = sv(if i <= noms.len: noms[i - 1] else: "sys_objet_" & align($i, 4, '0')); r[1] = iv(-i); r[3] = iv(4); r[4] = iv(0); r[5] = sv("V "); r[6] = sv("VIEW")
        r[7] = iv(0); r[8] = iv(0); r[9] = bv(true); r[10] = bv(false); r[11] = bv(false); r[12] = iv(-i); r[13] = sv("V ")
        for k in [7, 8]: r[k] = dtv(srv.dbs["master"].created)
        for k in [14, 15, 17, 19, 20, 22, 23, 24, 25, 26, 27, 28, 29]: r[k] = iv(0)
        result.rows.add r
  of "sequences":
    result = mkRel("name;object_id i;principal_id i?;schema_id i;parent_object_id i;type c;type_desc;create_date d;modify_date d;is_ms_shipped b;is_published b;is_schema_published b;start_value w?;increment w?;minimum_value w?;maximum_value w?;is_cycling b;is_cached b;cache_size i?;system_type_id t;user_type_id i;precision t;scale t?;current_value w?;is_exhausted b;last_used_value w?")
    for o in objs:
      if o.k == oSeq:
        let ts = o.typ
        proc v(x: int64): Value = iv(x).marquer(ts)
        result.rows.add @[sv(o.name), iv(o.id), Null, sid(o.schema), iv(0), sv("SO"), sv("SEQUENCE_OBJECT"), dtv(o.created), dtv(o.modified), bv(false), bv(false), bv(false), v(o.start), v(o.inc), v(o.mn), v(o.mx), bv(o.cycle), bv(true), Null, iv(sysTypeSys(o.typ)), iv(sysTypeId(o.typ)), iv(precSys(o.typ)), iv(echSys(o.typ)), v(o.cur), bv(false), (if o.used: v(o.cur) else: Null)]
  of "columns", "all_columns", "system_columns", "syscolumns", "identity_columns", "computed_columns":
    if nm != "syscolumns": (for o in db.objs.values: (if o.k == oType and o.tbl != nil: objs.add o))          # colonnes des types table
    result = mkRel("object_id i;name n?;column_id i;system_type_id t;user_type_id i;max_length s;precision t;scale t;collation_name n?;is_nullable b;is_ansi_padded b;is_rowguidcol b;is_identity b;is_computed b;is_filestream b;is_replicated b;is_xml_document b;default_object_id i;rule_object_id i;is_sparse b;is_column_set b;generated_always_type t;generated_always_type_desc;is_hidden b;is_masked b;definition x?;is_persisted b;seed_value B?;increment_value B?;last_value B?;id i;encryption_type i?;graph_type i?;xml_collection_id i;vector_dimensions i?;vector_base_type t?;vector_base_type_desc n?")
    for o in objs:
      if o.k notin {oTable, oView, oType}: continue
      for i, c in colsOf(o):
        if nm == "identity_columns" and not c.identity or nm == "computed_columns" and not c.computed: continue
        let t = c.typ
        let pr = case t.id
          of tInt: 10
          of tBig: 19
          of tSmall: 5
          of tTiny: 3
          of tBit: 1
          of tFloat: 53
          of tReal: 24
          of tDateTime: 23
          of tDate: 10
          of tSmallDT: 16
          of tDateTime2: 19 + (if t.scale > 0: t.scale + 1 else: 0)
          of tDTO: 26 + (if t.scale > 0: t.scale + 1 else: 0)
          of tTime: 8 + (if t.scale > 0: t.scale + 1 else: 0)
          else: t.prec
        let g = if c.gen == "START": 1 elif c.gen == "END": 2 else: 0
        result.rows.add @[iv(o.id), sN(c.name), iv(i + 1), iv(sysTypeSys(t)), iv(sysTypeId(t)), iv(t.maxLen), iv(pr), iv(if t.id == tDateTime: 3 elif t.id in {tXml, tVector}: 0 else: t.scale), (if t.id in Strs: sv(t.collation(db)) else: Null), bv(c.nullable), bv(true), bv(c.rowGuid), bv(c.identity), bv(c.computed), bv(false), bv(false), bv(false),
          iv(if c.def != nil and not c.computed: hid(o.id, c.defName) else: 0), iv(0), bv(c.sparse), bv(c.jeu), iv(g), sv(case g
            of 1: "AS_ROW_START"
            of 2: "AS_ROW_END"
            else: "NOT_APPLICABLE"), bv(false), bv(c.masque != ""), (if c.computed: sv(c.def.texteEntre) else: Null), bv(c.persisted), (if c.identity: iv(c.seed) else: Null), (if c.identity: iv(c.incr) else: Null), (if c.identity and o.tbl.idUsed: iv(o.tbl.lastId) else: Null), iv(o.id), Null, Null, iv(if t.id == tXml: t.scale else: 0), (if t.id == tVector: iv(t.len) else: Null), (if t.id == tVector: iv(t.scale) else: Null), (if t.id == tVector: sv(if t.scale == 1: "float16" else: "float32") else: Null)]
    if nm == "system_columns": result.rows = newRows()
    if nm in ["all_columns", "system_columns"]:
      # colonnes des vues système
      for k, v in nomsVuesSys():
        let cs = (block: ({.cast(gcsafe).}: mkRel(vuesSys[v]).cols))
        for j, c in cs:
          let t = c.typ
          var l = newSeqOfCap[Value](result.cols.len)
          l.add [iv(-(k + 1)), sv(c.name), iv(j + 1), iv(sysTypeSys(t)), iv(sysTypeId(t)), iv(t.maxLen), iv(precSys(t)), iv(echSys(t)), (if t.id in Strs: sv(srv.cfg.collation) else: Null), bv(c.nullable)]
          for q in l.len ..< result.cols.len: l.add (let y = result.cols[q]; if y.nullable: Null elif y.typ.id == tBit: bv(false) elif y.typ.id in Ints: iv(0) else: sv(""))
          result.rows.add l
  of "masked_columns":
    result = mkRel("object_id i;name;column_id i;system_type_id t;is_masked b;masking_function")
    for o in objs: (if o.k == oTable: (for i, c in o.tbl.cols: (if c.masque != "": result.rows.add @[iv(o.id), sv(c.name), iv(i + 1), iv(sysTypeId(c.typ)), bv(true), sv(c.masque)])))
  of "types", "systypes":
    result = mkRel("name;system_type_id t;user_type_id i;schema_id i;principal_id i?;max_length s;precision t;scale t;collation_name n?;is_nullable b;is_user_defined b;is_assembly_type b;default_object_id i;rule_object_id i;is_table_type b;xtype t;xusertype i")
    for t in Tid:
      if t in {tNull, tTable, tCursor}: continue
      let q = ty(t, 1)
      result.rows.add @[sv(q.baseName), iv(sysTypeSys(t)), iv(sysTypeId(t)), iv(4), Null, iv(if t in {tChar, tVarchar, tBinary, tVarbinary, tNChar, tNVarchar}: 8000 else: q.maxLen), iv(if t == tDec: 38 else: q.prec), iv(if t == tDec: 38 else: q.scale), (if t in Strs: sv(srv.cfg.collation) else: Null), bv(true), bv(false), bv(t in Geos), iv(0), iv(0), bv(false), iv(sysTypeSys(t)), iv(sysTypeId(t))]
      if t == tNVarchar: (var r = result.rows[^1]; r[0] = sv("sysname"); r[2] = iv(256); r[5] = iv(256); r[9] = bv(false); result.rows.add r)
      if t == tDec: (var r = result.rows[^1]; r[0] = sv("numeric"); r[1] = iv(108); r[2] = iv(108); result.rows.add r)
    for o in db.objs.values: (if o.k == oType: result.rows.add @[sv(o.name), iv(sysTypeId(if o.tbl != nil: tTable else: o.typ.id)), iv(o.id), iv(1), Null, iv(o.typ.maxLen), iv(o.typ.prec), iv(o.typ.scale), (if o.typ.id in Strs: sv(o.typ.collation(db)) else: Null), bv(not o.cycle), bv(true), bv(false), iv(0), iv(0), bv(o.tbl != nil), iv(0), iv(o.id)])
  of "vector_indexes", "spatial_indexes", "json_indexes", "json_index_paths":
    result = mkRel("object_id i;name;index_id i;type t;type_desc;is_unique b;is_disabled b;" & (case nm
      of "vector_indexes": "vector_index_type;distance_metric;build_parameters x?"
      of "spatial_indexes": "spatial_index_type t;spatial_index_type_desc;tessellation_scheme"
      of "json_indexes": "optimize_for_array_search b"
      else: "path x"))
    for o in objs:
      if o.tbl == nil: continue
      for x in o.tbl.ixs:
        if x.genre != (case nm
          of "vector_indexes": 'V'
          of "spatial_indexes": 'G'
          else: 'J'): continue
        let debut = @[iv(o.id), sv(x.name), iv(x.id), iv(case x.genre
          of 'V': 8
          of 'G': 4
          else: 9), sv(case x.genre
          of 'V': "VECTOR"
          of 'G': "SPATIAL"
          else: "JSON"), bv(false), bv(x.disabled)]
        case nm
        of "vector_indexes": result.rows.add debut & @[sv("DISKANN"), sv(case x.reglages.mesureDe
          of 'e': "EUCLIDEAN"
          of 'd': "DOT"
          else: "COSINE"), sv("{\"groupes\":" & (if x.spe == nil or x.spe.tout: "null" else: (x.spe.ouvrir; (if x.spe.tout: "null" else: $SpeV(x.spe).groupes))) & "}")]
        of "spatial_indexes":
          let g = o.tbl.cols[x.incl[0]].typ.id == tGeog
          result.rows.add debut & @[iv(if g: 2 else: 1), sv(if g: "GEOGRAPHY" else: "GEOMETRY"), sv(if x.reglages[0] != "": x.reglages[0] elif g: "GEOGRAPHY_AUTO_GRID" else: "GEOMETRY_AUTO_GRID")]
        of "json_indexes": result.rows.add debut & @[bv(true)]
        else: (let l = x.reglages.filterIt(it != ""); (for y in (if l.len == 0: @["$"] else: l): result.rows.add debut & @[sv(y)]))
  of "indexes", "sysindexes", "index_columns", "partitions", "dm_db_partition_stats", "allocation_units", "dm_db_index_usage_stats", "key_constraints":
    result = case nm
      of "indexes", "sysindexes": mkRel("object_id i;name n?;index_id i;type t;type_desc;is_unique b;data_space_id i;ignore_dup_key b;is_primary_key b;is_unique_constraint b;fill_factor t;is_padded b;is_disabled b;is_hypothetical b;allow_row_locks b;allow_page_locks b;has_filter b;filter_definition x?;is_ignored_in_optimization b")
      of "index_columns": mkRel("object_id i;index_id i;index_column_id i;column_id i;key_ordinal t;partition_ordinal t;is_descending_key b;is_included_column b;column_store_order_ordinal t")
      of "partitions": mkRel("partition_id B;object_id i;index_id i;partition_number i;hobt_id B;rows B;filestream_filegroup_id s;data_compression t;data_compression_desc")
      of "dm_db_partition_stats": mkRel("partition_id B;object_id i;index_id i;partition_number i;in_row_data_page_count B;in_row_used_page_count B;in_row_reserved_page_count B;used_page_count B;reserved_page_count B;row_count B;lob_used_page_count B;row_overflow_used_page_count B")
      of "dm_db_index_usage_stats": mkRel("database_id i;object_id i;index_id i;user_seeks B;user_scans B;user_lookups B;user_updates B")
      of "key_constraints": mkRel("name;object_id i;principal_id i?;schema_id i;parent_object_id i;type c;type_desc;unique_index_id i;is_system_named b")
      else: mkRel("allocation_unit_id B;type t;type_desc;container_id B;data_space_id i;total_pages B;used_pages B;data_pages B")
    for o in db.objs.values: (if o.k == oType and o.tbl != nil and nm in ["indexes", "index_columns", "key_constraints"]: objs.add o)
    for o in objs:
      if o.tbl == nil: continue
      let t = o.tbl
      var l: seq[Index]
      var cl = false
      for x in t.ixs: (if x.clustered: cl = true)
      if not cl: l.add Index(id: 0)
      l.add t.ixs
      var parts = @[(1, t.live)]
      if t.part.len > 1 and nm in ["partitions", "dm_db_partition_stats"]:
        let ps = db.objs.getOrDefault("$ps." & lc(t.part[0]))
        let pf = if ps != nil: db.objs.getOrDefault("$pf." & lc(ps.pf)) else: nil
        if pf != nil:
          var cnt = newSeq[int](pf.bounds.len + 1)
          let ci = t.colIdx(t.part[1])
          for r in 0 ..< t.alive.len: (if t.alive[r]: inc cnt[partNo(pf, t.data[ci].get(r)) - 1])
          parts = @[]
          for i, n0 in cnt: parts.add (i + 1, n0)
      for x in l:
        let td = if x.id == 0: (0, "HEAP") elif x.genre == 'V': (8, "VECTOR") elif x.genre == 'G': (4, "SPATIAL") elif x.genre == 'J': (9, "JSON") elif x.column: (if x.clustered: (5, "CLUSTERED COLUMNSTORE") else: (6, "NONCLUSTERED COLUMNSTORE")) elif x.hashIx: (7, "NONCLUSTERED HASH") elif x.clustered: (1, "CLUSTERED") else: (2, "NONCLUSTERED")
        case nm
        of "indexes", "sysindexes": result.rows.add @[iv(o.id), sN(x.name), iv(x.id), iv(td[0]), sv(td[1]), bv(x.unique), iv(1), bv(false), bv(x.pk), bv(x.uq), iv(0), bv(false), bv(x.disabled), bv(false), bv(true), bv(true), bv(x.filter != nil), (if x.filter == nil: Null else: sv(x.filter.texteEntre)), bv(false)]
        of "index_columns":
          for i, k in x.keys: result.rows.add @[iv(o.id), iv(x.id), iv(i + 1), iv(k.c + 1), iv(i + 1), iv(0), bv(k.desc), bv(false), iv(0)]
          for i, k in x.incl: result.rows.add @[iv(o.id), iv(x.id), iv(x.keys.len + i + 1), iv(k + 1), iv(0), iv(0), bv(false), bv(true), iv(0)]
        of "partitions":
          let c = if x.genre != '\0': "NONE" elif x.column: "COLUMNSTORE" elif x.compress != "": x.compress elif x.id <= 1 and t.compress != "": t.compress else: "NONE"
          for (p, n0) in parts: result.rows.add @[iv(o.id * 1000 + x.id * 100 + p), iv(o.id), iv(x.id), iv(p), iv(o.id * 1000 + x.id * 100 + p), iv(n0), iv(0), iv(case c
            of "NONE": 0
            of "ROW": 1
            of "PAGE": 2
            of "COLUMNSTORE": 3
            else: 4), sv(c)]
        of "dm_db_partition_stats": (for (p, n0) in parts: (let pg = t.pages(n0); result.rows.add @[iv(o.id * 1000 + x.id * 100 + p), iv(o.id), iv(x.id), iv(p), iv(pg), iv(pg), iv(pg), iv(pg), iv(pg), iv(n0), iv(0), iv(0)]))
        of "dm_db_index_usage_stats": result.rows.add @[iv(db.id), iv(o.id), iv(x.id), iv(x.seeks), iv(x.scans), iv(0), iv(x.updates)]
        of "key_constraints": (if x.pk or x.uq: result.rows.add @[sv(x.name), iv(hid(o.id, x.name)), Null, sid(o.schema), iv(o.id), sv(if x.pk: "PK" else: "UQ"), sv(if x.pk: "PRIMARY_KEY_CONSTRAINT" else: "UNIQUE_CONSTRAINT"), iv(x.id), bv(false)])
        else: (let pg = t.pages(t.live); result.rows.add @[iv(o.id * 1000 + x.id * 100 + 1), iv(1), sv("IN_ROW_DATA"), iv(o.id * 1000 + x.id * 100 + 1), iv(1), iv(pg), iv(pg), iv(pg)])
    if result.rows.len == 0 and nm in ["partitions", "allocation_units"]:         # base sans table : SQL Server a toujours ses tables système
      if nm == "partitions": result.rows.add @[iv(196608), iv(3), iv(1), iv(1), iv(196608), iv(0), iv(0), iv(0), sv("NONE")]
      else: result.rows.add @[iv(196608), iv(1), sv("IN_ROW_DATA"), iv(196608), iv(1), iv(1), iv(1), iv(1)]
  of "foreign_keys", "foreign_key_columns":
    result = if nm == "foreign_keys": mkRel("name;object_id i;principal_id i?;schema_id i;parent_object_id i;type c;type_desc;create_date d;modify_date d;is_ms_shipped b;referenced_object_id i;key_index_id i;is_disabled b;is_not_for_replication b;is_not_trusted b;delete_referential_action t;delete_referential_action_desc;update_referential_action t;update_referential_action_desc;is_system_named b") else: mkRel("constraint_object_id i;constraint_column_id i;parent_object_id i;parent_column_id i;referenced_object_id i;referenced_column_id i")
    for o in objs:
      if o.k != oTable: continue
      for f in o.tbl.fks:
        let po = s.findObj(f.refT)
        if po == nil: continue
        proc ac(x: string): (int, string) = (case x
          of "CASCADE": (1, "CASCADE")
          of "SET NULL": (2, "SET_NULL")
          of "SET DEFAULT": (3, "SET_DEFAULT")
          else: (0, "NO_ACTION"))
        if nm == "foreign_keys": result.rows.add @[sv(f.name), iv(hid(o.id, f.name)), Null, sid(o.schema), iv(o.id), sv("F "), sv("FOREIGN_KEY_CONSTRAINT"), dtv(o.created), dtv(o.modified), bv(false), iv(po.id), iv(1), bv(f.disabled), bv(false), bv(false), iv(ac(f.onDel)[0]), sv(ac(f.onDel)[1]), iv(ac(f.onUpd)[0]), sv(ac(f.onUpd)[1]), bv(false)]
        else:
          let (_, pc) = s.fkParent(o.tbl, f)
          for i, c in f.cols: result.rows.add @[iv(hid(o.id, f.name)), iv(i + 1), iv(o.id), iv(c + 1), iv(po.id), iv(pc[i] + 1)]
  of "default_constraints", "check_constraints":
    result = mkRel("name;object_id i;principal_id i?;schema_id i;parent_object_id i;type c;type_desc;create_date d;modify_date d;parent_column_id i;definition x?;is_system_named b;is_disabled b;is_not_trusted b")
    for o in objs:
      if o.k != oTable: continue
      if nm[0] == 'd': (for i, c in o.tbl.cols: (if c.def != nil and not c.computed: result.rows.add @[sv(c.defName), iv(hid(o.id, c.defName)), Null, sid(o.schema), iv(o.id), sv("D "), sv("DEFAULT_CONSTRAINT"), dtv(o.created), dtv(o.modified), iv(i + 1), sv(c.def.texteEntre), bv(false), bv(false), bv(false)]))
      else: (for c in o.tbl.checks: result.rows.add @[sv(c.name), iv(hid(o.id, c.name)), Null, sid(o.schema), iv(o.id), sv("C "), sv("CHECK_CONSTRAINT"), dtv(o.created), dtv(o.modified), iv(0), sv(c.e.texteEntre), bv(false), bv(c.disabled), bv(false)])
  of "sql_modules", "all_sql_modules", "syscomments":
    result = mkRel("object_id i;definition x?;uses_ansi_nulls b;uses_quoted_identifier b;is_schema_bound b;execute_as_principal_id i?;id i;text x?")
    for o in objs & ddls: (if o.text != "": (let t = (if s.texteVisible(db, o): sv(o.text) else: Null); result.rows.add @[iv(o.id), t, bv(true), bv(o.inc != TexteGuillemets), bv(false), Null, iv(o.id), t]))
  of "parameters", "all_parameters":
    result = mkRel("object_id i;name;parameter_id i;system_type_id t;user_type_id i;max_length s;precision t;scale t;is_output b;is_cursor_ref b;has_default_value b;is_readonly b;is_nullable b;default_value n?")
    for o in objs:
      if o.k notin {oProc, oFunc}: continue
      if o.k == oFunc and o.st.s == "FN": (let t = o.st.ret; result.rows.add @[iv(o.id), sv(""), iv(0), iv(sysTypeId(t)), iv(sysTypeId(t)), iv(t.maxLen), iv(t.prec), iv(t.scale), bv(true), bv(false), bv(false), bv(false), bv(true), Null])
      for i, p in o.st.params: result.rows.add @[iv(o.id), sv(p.name), iv(i + 1), iv(sysTypeId(p.typ)), iv(sysTypeId(p.typ)), iv(p.typ.maxLen), iv(p.typ.prec), iv(p.typ.scale), bv(p.output), bv(false), bv(p.def != nil), bv(p.readonly), bv(true), Null]
  of "partition_functions", "partition_schemes", "partition_range_values":
    result = if nm == "partition_range_values": mkRel("function_id i;boundary_id i;parameter_id i;value n?") else: mkRel("name;function_id i;data_space_id i;type c;type_desc;fanout i;boundary_value_on_right b;create_date d;modify_date d")
    for o in db.objs.values:
      if nm == "partition_range_values" and o.k == oPF: (for i, b in o.bounds: result.rows.add @[iv(o.id), iv(i + 1), iv(1), sv(toStr(b, o.typ, (if b.kind == vDT: 121 else: 0)))])
      elif nm == "partition_functions" and o.k == oPF: result.rows.add @[sv(o.name), iv(o.id), iv(0), sv("R "), sv("RANGE"), iv(o.bounds.len + 1), bv(o.right), dtv(o.created), dtv(o.modified)]
      elif nm == "partition_schemes" and o.k == oPS: (let pf = db.objs.getOrDefault("$pf." & lc(o.pf)); result.rows.add @[sv(o.name), iv(if pf != nil: pf.id else: 0), iv(o.id), sv("PS"), sv("PARTITION_SCHEME"), iv(0), bv(false), dtv(o.created), dtv(o.modified)])
  of "dm_exec_sessions", "sysprocesses", "dm_exec_requests", "dm_exec_connections":
    result = mkRel("session_id i;spid i;login_time d;host_name n?;program_name n?;login_name;loginame;status;database_id i;dbid i;open_transaction_count i;is_user_process b;blocking_session_id i;blocked i;command n?;client_net_address n?;auth_scheme;net_transport;encrypt_option;encrypt_protocol n?;transaction_isolation_level s;language n?;cpu_time i;total_elapsed_time i")
    let toutes = s.aServeur("VIEW SERVER STATE")
    for x in sessions: (if toutes or x == s: result.rows.add @[iv(x.id), iv(x.id), dtv(roundDatetime(x.login)), sv(x.host), sv(x.app), sv(x.user), sv(x.user), sv(x.status), iv(x.db.id), iv(x.db.id), iv(x.tran), bv(true), iv(srv.waits.getOrDefault(x.id, 0)), iv(srv.waits.getOrDefault(x.id, 0)), sv(short(x.lastSql, 60)), sv(if x.adresse == "": "127.0.0.1" else: x.adresse), sv("SQL"), sv("TCP"), sv(if x.chiffre == "": "FALSE" else: "TRUE"), (if x.chiffre == "": Null else: sv(x.chiffre)), iv(max(1, 1 + ["READ UNCOMMITTED", "READ COMMITTED", "REPEATABLE READ", "SERIALIZABLE", "SNAPSHOT"].find(x.isolation))), sv(x.lang), iv(x.cpuUs div 1000), iv(x.dureeUs div 1000)])
  of "dm_tran_locks", "syslockinfo":
    result = mkRel("resource_type;resource_subtype;resource_database_id i;resource_description;resource_associated_entity_id B;request_mode;request_type;request_status;request_session_id i;request_owner_type")
    let rs = result
    proc add(t: Tbl, typ, desc, mode: string, id: int, st = "GRANT") =
      let d = t.dbOf
      rs.rows.add @[sv(typ), sv(""), iv(if d == nil: 0 else: d.id), sv(desc), iv(t.id), sv(mode), sv("LOCK"), sv(st), iv(id), sv("TRANSACTION")]
    var vus: HashSet[int]
    for x in sessions:
      for t in x.tbls:
        if t.id in vus: continue
        vus.incl t.id
        for l in t.tl: (for m in l.m: add(t, "OBJECT", "", $m, l.who))
        for r, l in t.rl:
          let d = "1:" & $(r div SegRows) & ":" & $(r mod SegRows)
          if l.x != 0: add(t, "RID", d, (if l.xm: "X" else: "U"), l.x)
          for q in l.s: add(t, "RID", d, "S", q)
        for g in t.rg: add(t, "KEY", g.ix.name, "RangeS-S", g.who)
    for x in sessions: (if x.waitOn.t != nil: add(x.waitOn.t, (if x.waitOn.r >= 0: "RID" else: "OBJECT"), (if x.waitOn.r >= 0: "1:" & $(x.waitOn.r div SegRows) & ":" & $(x.waitOn.r mod SegRows) else: ""), $x.waitOn.m, x.id, "WAIT"))
  of "dm_os_waiting_tasks":
    result = mkRel("session_id i;wait_duration_ms B;wait_type;blocking_session_id i;resource_description")
    for x in sessions: (if x.waitOn.t != nil: result.rows.add @[iv(x.id), iv((getMonoTime() - x.waitT0).inMilliseconds), sv("LCK_M_" & (if x.waitOn.m == lkSch: "SCH_M" else: $x.waitOn.m)), iv(srv.waits.getOrDefault(x.id, 0)), sv("objectlock " & x.waitOn.t.fullName & (if x.waitOn.r >= 0: " ligne " & $x.waitOn.r else: ""))])
  of "dm_db_session_space_usage", "dm_db_task_space_usage":
    result = mkRel("session_id i;database_id i;user_objects_alloc_page_count B;user_objects_dealloc_page_count B;internal_objects_alloc_page_count B;internal_objects_dealloc_page_count B")
    for x in sessions: result.rows.add @[iv(x.id), iv(srv.dbs["tempdb"].id), iv((x.space.user + PageSize - 1) div PageSize), iv(0), iv((x.space.work + PageSize - 1) div PageSize), iv(0)]
  of "dm_tran_version_store_space_usage":
    result = mkRel("database_id i;reserved_page_count B;reserved_space_kb B;version_count B")
    for d in srv.dbs.values:
      var k = 0
      for t in srv.verTbls: (if t.dbOf == d: ((for l in t.vers.values: k += l.len); (for m in t.anc: k += m.n)))
      result.rows.add @[iv(d.id), iv(0), iv(0), iv(k)]
  of "dm_tran_active_transactions", "dm_tran_session_transactions":
    result = mkRel("session_id i;transaction_id B;name;open_transaction_count i;is_user_transaction b;isolation;changes B")
    for x in sessions: (if x.tran > 0: result.rows.add @[iv(x.id), iv(x.id), sv("user_transaction"), iv(x.tran), bv(true), sv(x.tranIso), iv(x.undo.len)])
  of "dm_os_sys_info":
    result = mkRel("cpu_count i;physical_memory_kb B;sqlserver_start_time d;committed_kb B;max_workers_count i;scheduler_count i;affinity_type i;affinity_type_desc n60;socket_count i;numa_node_count i")
    result.rows.add @[iv(cpuCount()), iv(0), dtv(roundDatetime(srv.started)), iv(pool.used div 1024), iv(512), iv(coeursMax), iv(2), sv("AUTO"), iv(1), iv(1)]
  of "dm_os_workers":
    ## fils auxiliaires, créés au premier besoin
    result = mkRel("worker_id i;scheduler_id i;state")
    let e = etat()
    for i in 1 .. e.fils: result.rows.add @[iv(i), iv(i mod coeursMax), sv("AVAILABLE")]
  of "dm_os_nodes":
    result = mkRel("node_id s;node_state_desc n256;memory_node_id s;cpu_affinity_mask B;online_scheduler_count s;online_scheduler_mask B;processor_group s;cpu_count i")
    let m = (if coeursMax >= 64: -1 else: (1 shl coeursMax) - 1)
    result.rows.add @[iv(0), sv("ONLINE"), iv(0), iv(m), iv(coeursMax), iv(m), iv(0), iv(cpuCount())]
  of "dm_os_memory_nodes":
    result = mkRel("memory_node_id s;virtual_address_space_committed_kb B;pages_kb B")
    result.rows.add @[iv(0), iv(pool.used div 1024), iv(pool.used div 1024)]
  of "dm_os_schedulers":
    result = mkRel("scheduler_id i;cpu_id i;status;is_online b;current_workers_count i;active_workers_count i;work_queue_count B")
    let e = etat()
    for i in 0 ..< coeursMax: result.rows.add @[iv(i), iv(i), sv("VISIBLE ONLINE"), bv(true), iv(if i == 0: sessions.len else: int(i <= e.fils)), iv(int(i < e.actifs)), iv(if i == 0: e.attente else: 0)]
  of "configurations":
    result = mkRel("configuration_id i;name n35;value w?;minimum w?;maximum w?;value_in_use w?;description n255;is_dynamic b;is_advanced b")
    for l in Reglages.splitLines:
      let e = l.find(' ')
      if e < 0: continue
      let p = l[e + 1 .. ^1].split('|')
      let v = iv(case p[3]
        of "@dop": 0
        of "@mem": (if srv.cfg.bufferMb > 0: srv.cfg.bufferMb else: 2147483647)
        else: parseInt(p[3]))
      result.rows.add @[iv(parseInt(l[0 ..< e])), sv(p[0]), v, iv(parseInt(p[1])), iv(parseInt(p[2])), v, sv(p[0]), bv(p[4] == "1"), bv(p[5] == "1")]
  of "syslanguages":
    result = mkRel("langid s;dateformat a3;datefirst t;upgrade i;name;alias;months n372;shortmonths n132;days n217;lcid i;msglangid s")
    for x in Langues: result.rows.add @[iv(x[0]), sv(x[1]), iv(x[2]), iv(0), sv(x[3]), sv(x[4]), sv(x[5]), sv(x[6]), sv(x[7]), iv(x[8]), iv(x[8])]
  of "database_principals", "sysusers":
    result = mkRel("name;principal_id i;type c;type_desc;default_schema_name n?;create_date d;modify_date d;owning_principal_id i?;sid v?;is_fixed_role b;authentication_type i;authentication_type_desc;uid i;islogin b;issqlrole b")
    let moi = s.contexte(db)
    let tout = s.estSysadmin or s.aBase("VIEW DEFINITION", db) or s.aBase("ALTER ANY USER", db)
    for p in db.secu.princs:
      if not tout and not p.fixe and p.id notin moi.roles: continue
      let role = p.typ == 'R'
      let c = (if p.id == 1: compteDe(db.proprio) elif p.login != "": compteDe(p.login) else: nil)
      result.rows.add @[sv(p.name), iv(p.id), sv(if role: "R " else: "S "), sv(if role: "DATABASE_ROLE" else: "SQL_USER"), sN(p.schema), dtv(max(p.created, db.created)), dtv(max(p.modified, db.created)), (if role: iv(1) else: Null),
        (if c == nil: Null else: binv(sidDe(c))), bv(role and p.id >= 16384), iv(ord(c != nil)), sv(if c != nil: "INSTANCE" else: "NONE"), iv(p.id), bv(not role), bv(role)]
  of "server_principals", "syslogins", "sql_logins":
    result = mkRel("name;principal_id i;sid v?;type c;type_desc;is_disabled b;create_date d;modify_date d;default_database_name n?;default_language_name n?;owning_principal_id i?;is_fixed_role b;loginname;sysadmin i;is_policy_checked b;is_expiration_checked b")
    let tout = s.aServeur("ALTER ANY LOGIN") or s.aServeur("VIEW ANY DEFINITION")
    for p in srv.secu.princs:
      let role = p.typ == 'Z'
      if role and nm != "server_principals" or not tout and not role and p.id != 1 and not ciEq(p.name, s.user): continue
      let n = (if p.id == 1: srv.cfg.user else: p.name)
      result.rows.add @[sv(n), iv(p.id), binv(sidDe(p)), sv(if role: "R " else: "S "), sv(if role: "SERVER_ROLE" else: "SQL_LOGIN"), bv(p.off), dtv(max(p.created, srv.dbs["master"].created)), dtv(max(p.modified, srv.dbs["master"].created)),
        sv(if p.base == "": "master" else: p.base), sv("us_english"), (if role: iv(1) else: Null), bv(role and p.fixe), sv(n), iv(ord(not role and (p.id == 1 or 3 in srv.secu.cloture([p.id])))), bv(not role and not p.sansPolitique), bv(false)]
  of "database_role_members":
    result = mkRel("role_principal_id i;member_principal_id i")
    for p in db.secu.princs: (for m in p.membres: result.rows.add @[iv(p.id), iv(m)])
    result.rows.add @[iv(16384), iv(1)]
  of "server_role_members":
    result = mkRel("role_principal_id i;member_principal_id i")
    for p in srv.secu.princs: (for m in p.membres: result.rows.add @[iv(p.id), iv(m)])
    result.rows.add @[iv(3), iv(1)]
  of "database_permissions", "server_permissions":
    result = mkRel("class t;class_desc;major_id i;minor_id i;grantee_principal_id i;grantor_principal_id i;type c;permission_name;state c;state_desc")
    result.cols[6].typ = ty(tChar, 4)
    let sv1 = nm == "server_permissions"
    let x = (if sv1: srv.secu else: db.secu)
    let moi = (if sv1: s.rolesServeur else: s.contexte(db).roles)
    let tout = s.estSysadmin or not sv1 and (s.aBase("CONTROL", db) or 16386 in moi)
    let sortie = result
    proc ligne(cl: int, cd: string, maj, mn, who, by: int, p: string, st: char) =
      sortie.rows.add @[iv(cl), sv(cd), iv(maj), iv(mn), iv(who), iv(by), sv((codePerm(p) & "    ")[0 .. 3]), sv(p), sv($st & " "), sv(case st
        of 'G': "GRANT"
        of 'W': "GRANT_WITH_GRANT_OPTION"
        else: "DENY")]
    if not sv1:
      for p in x.princs: (if p.typ == 'S' and (p.id == 1 or not p.fixe) and (tout or p.id in moi): ligne(0, "DATABASE", 0, 0, p.id, 1, "CONNECT", 'G'))
    for p in x.perms:
      if p.perm == "OWNER" or not tout and p.who notin moi: continue
      var mn = 0
      if p.col != "": (for o in db.objs.values: (if o.objId == p.maj and o.tbl != nil: mn = o.tbl.colIdx(p.col) + 1))
      case p.cls
      of 'O': ligne(1, "OBJECT_OR_COLUMN", p.maj, mn, p.who, p.by, p.perm, p.st)
      of 'C': ligne(3, "SCHEMA", p.maj, 0, p.who, p.by, p.perm, p.st)
      of 'P': ligne(4, "DATABASE_PRINCIPAL", p.maj, 0, p.who, p.by, p.perm, p.st)
      of 'L': ligne(101, "SERVER_PRINCIPAL", p.maj, 0, p.who, p.by, p.perm, p.st)
      of 'S': ligne(100, "SERVER", 0, 0, p.who, p.by, p.perm, p.st)
      else: ligne(0, "DATABASE", 0, 0, p.who, p.by, p.perm, p.st)
  of "filegroups", "data_spaces":
    result = mkRel("name;data_space_id i;type c;type_desc;is_default b;is_system b;filegroup_guid g?;log_filegroup_id i?;is_read_only b;is_autogrow_all_files b")
    result.rows.add @[sv("PRIMARY"), iv(1), sv("FG"), sv("ROWS_FILEGROUP"), bv(true), bv(false), Null, Null, bv(false), bv(false)]
    if nm == "data_spaces": (for o in db.objs.values: (if o.k == oPS: result.rows.add @[sv(o.name), iv(o.id), sv("PS"), sv("PARTITION_SCHEME"), bv(false), bv(false), Null, Null, bv(false), bv(false)]))
  of "database_scoped_configurations":
    result = mkRel("configuration_id i;name n60;value w?;value_for_secondary w?;is_value_default b")
    for i, x in [("MAXDOP", 0), ("LEGACY_CARDINALITY_ESTIMATION", 0), ("PARAMETER_SNIFFING", 1), ("QUERY_OPTIMIZER_HOTFIXES", 0)]: result.rows.add @[iv(i + 1), sv(x[0]), iv(x[1]), Null, bv(true)]
  of "dm_io_virtual_file_stats":
    # le fichier est commun à toutes les bases : les lectures comptées sont celles du fil qui interroge
    result = mkRel("database_id i;file_id i;sample_ms B;num_of_reads B;num_of_bytes_read B;io_stall_read_ms B;num_of_writes B;num_of_bytes_written B;io_stall_write_ms B;io_stall B;size_on_disk_bytes B;file_handle v?;io_stall_queued_read_ms B;io_stall_queued_write_ms B")
    proc taille(f: string): Value = iv(try: getFileSize(f) except OSError: 0'i64)
    for d in srv.dbs.values:
      for (f, l, p) in [(1, physReads(), srv.cfg.dir / "donnees.sdb"), (2, 0, walPath(srv.walGen))]:
        result.rows.add @[iv(d.id), iv(f), iv(0), iv(l), iv(l * 8192), iv(0), iv(0), iv(0), iv(0), iv(0), taille(p), Null, iv(0), iv(0)]
  of "dm_db_file_space_usage":
    result = mkRel("database_id i;file_id i;filegroup_id i;total_page_count B;allocated_extent_page_count B;unallocated_extent_page_count B;version_store_reserved_page_count B;user_object_reserved_page_count B;internal_object_reserved_page_count B;mixed_extent_page_count B;modified_extent_page_count B;distribution_id i")
    var n = 0
    for o in db.objs.values: (if o.k == oTable and o.tbl != nil: n += o.tbl.pages(o.tbl.live))
    let tot = max(n, (try: getFileSize(srv.cfg.dir / "donnees.sdb").int div 8192 except OSError: 0))
    result.rows.add @[iv(db.id), iv(1), iv(1), iv(tot), iv(n), iv(tot - n), iv(0), iv(n), iv(0), iv(0), iv(0), iv(0)]
  of "database_files", "master_files":
    # toutes les bases partagent le même fichier de données et le même journal
    result = mkRel("database_id i;file_id i;type t;type_desc;name;physical_name;size i;max_size i;growth i;state_desc;data_space_id i;is_default b;is_percent_growth b;state t")
    proc pages(f: string): Value = iv(try: max(1024'i64, getFileSize(f) div 8192) except OSError: 1024'i64)
    let (fd, fj) = (srv.cfg.dir / "donnees.sdb", walPath(srv.walGen))
    for d in (if nm == "master_files": toSeq(srv.dbs.values) else: @[db]):
      result.rows.add @[iv(d.id), iv(1), iv(0), sv("ROWS"), sv(d.name), sv(fd), pages(fd), iv(-1), iv(8192), sv("ONLINE"), iv(1), bv(true), bv(false), iv(0)]
      result.rows.add @[iv(d.id), iv(2), iv(1), sv("LOG"), sv(d.name & "_log"), sv(fj), pages(fj), iv(-1), iv(8192), sv("ONLINE"), iv(0), bv(false), bv(false), iv(0)]
  of "server_audits", "server_file_audits":
    result = mkRel("audit_id i;name;audit_guid;create_date d;modify_date d;principal_id i;type c;type_desc;on_failure t;on_failure_desc;is_state_enabled b;queue_delay i;predicate x?;max_file_size B;max_rollover_files i;max_files i;reserve_disk_space b;log_file_path x;log_file_name x")
    if s.aServeur("ALTER ANY SERVER AUDIT") or s.aServeur("VIEW SERVER STATE"):
      for o in srv.dbs["master"].objs.values:
        if o.schema != SchAudit: continue
        let a = lireAudit(o)
        let q = ["CONTINUE", "SHUTDOWN", "FAIL_OPERATION"].find(a.echec)
        result.rows.add @[iv(o.id), sv(o.name), sv(a.guid), dtv(o.created), dtv(o.modified), iv(1), sv("FL"), sv("FILE"), iv(q), sv(["CONTINUE", "SHUTDOWN SERVER INSTANCE", "FAIL_OPERATION"][q]), bv(a.actif), iv(a.delai), sN(a.filtre),
          iv(a.tailleMax div 1048576), iv(if a.arretFichiers: 0 else: a.fichiers), iv(if a.arretFichiers: a.fichiers else: 0), bv(false), sv(dossierAudit(a.chemin)), sv(a.nom & "_" & a.guid & ".sqlaudit")]
  of "server_audit_specifications", "database_audit_specifications", "server_audit_specification_details", "database_audit_specification_details":
    let (b, det) = (nm.startsWith("database"), nm.endsWith("details"))
    let sp = (if b: "database_specification_id" else: "server_specification_id")
    result = (if det: mkRel(sp & " i;audit_action_name;class_desc n?;major_id i;audited_result;is_group b;audited_principal_name n?;object_name n?") else: mkRel(sp & " i;name;create_date d;modify_date d;audit_guid n?;audit_name;is_state_enabled b"))
    if (if b: s.aBase("CONTROL", db) or s.aBase("ALTER ANY DATABASE AUDIT", db) or s.aServeur("ALTER ANY SERVER AUDIT") else: s.aServeur("ALTER ANY SERVER AUDIT") or s.aServeur("VIEW SERVER STATE")):
      let d = (if b: db else: srv.dbs["master"])
      for o in d.objs.values:
        if o.schema != (if b: SchSpecB else: SchSpecS): continue
        let x = lireSpec(o)
        let a = trouverAudit(x.audit)
        if not det: result.rows.add @[iv(o.id), sv(o.name), dtv(o.created), dtv(o.modified), (if a == nil: Null else: sv(lireAudit(a).guid)), sv(x.audit), bv(x.actif)]
        else:
          for r in x.regles:
            let c = (if r.cls == "OBJECT": d.objs.getOrDefault(lc(nomDe(r.nom).join("."))) else: nil)
            result.rows.add @[iv(o.id), sv(r.quoi), (if r.cls == "": sv(if b: "DATABASE" else: "SERVER") else: sv(if r.cls == "OBJECT": "OBJECT_OR_COLUMN" else: r.cls)), iv(if c != nil: c.id elif r.cls == "SCHEMA": d.schemaId(r.nom) else: 0),
              sv("SUCCESS AND FAILURE"), bv(r.cls == ""), sN(r.princ), sN(r.nom)]
  of "dm_audit_actions":
    result = mkRel("name;class_desc;configuration_level n?;is_group b")
    for x in GroupesServeur: result.rows.add @[sv(x), sv("SERVER"), sv("Group"), bv(true)]
    for x in GroupesDeux: (result.rows.add @[sv(x), sv("SERVER"), sv("Group"), bv(true)]; result.rows.add @[sv(x), sv("DATABASE"), sv("Group"), bv(true)])
    for x in ActionsBase: result.rows.add @[sv(x), sv("OBJECT"), sv("Action"), bv(false)]
  of "dm_server_audit_status":
    result = mkRel("audit_id i;name;status s;status_desc;events_written i;audit_file_path x?;audit_file_size B;last_error x?")
    acquire(vAudit)
    try:
      if not auPret: (let muet = s.auMuet; s.auMuet = true; s.preparerAudit; s.auMuet = muet)
      for e in ecrivains.values: result.rows.add @[iv(e.id), sv(e.def.nom), iv(if e.panne == "": 1 else: 2), sv(if e.panne == "": "STARTED" else: "FAILED"), iv(e.n), sN(e.chemin), iv(e.taille), sN(e.panne)]
    finally: release(vAudit)
  of "servers", "sysservers":
    result = mkRel("server_id i;name;product;provider;data_source n?;location n?;provider_string n?;catalog n?;connect_timeout i;query_timeout i;is_linked b;is_remote_login_enabled b;is_rpc_out_enabled b;is_data_access_enabled b;is_collation_compatible b;is_remote_proc_transaction_promotion_enabled b;modify_date d;srvid i;srvname;datasource n?")
    result.rows.add @[iv(0), sv(srv.cfg.serverName), sv("SQL Server"), sv("SQLNCLI"), sv(srv.cfg.serverName), Null, Null, Null, iv(0), iv(0), bv(false), bv(true), bv(true), bv(false), bv(false), bv(true), dtv(srv.started), iv(0), sv(srv.cfg.serverName), sv(srv.cfg.serverName)]
    for o in srv.dbs["master"].objs.values:
      if o.k != oLie: continue
      let f = lireFiche(o)
      let delai = (try: parseInt(f.options.getOrDefault("query timeout", "0")) except ValueError: 0)
      result.rows.add @[iv(o.id), sv(o.name), sv(f.produit), sv(if f.fournisseur == "": "SQLNCLI" else: f.fournisseur), sv(f.source), Null, sN(f.chaine), sN(f.catalogue), iv(0), iv(delai), bv(true), bv(false), bv(f.vrai("rpc out", false)), bv(f.vrai("data access", true)), bv(f.vrai("collation compatible", false)), bv(f.vrai("remote proc transaction promotion", true)), dtv(o.modified), iv(o.id), sv(o.name), sv(f.source)]
  of "linked_logins":
    result = mkRel("server_id i;local_principal_id i;uses_self_credential b;remote_name n?;modify_date d")
    for o in srv.dbs["master"].objs.values:
      if o.k == oLie: (for x in lireFiche(o).acces: result.rows.add @[iv(o.id), iv(if x.local == "": 0 else: (let c = compteDe(x.local); if c == nil: -1 else: c.id)), bv(x.moi), (if x.moi: Null else: sv(x.util)), dtv(o.modified)])
  of "server_triggers", "trigger_events", "server_trigger_events":
    result = mkRel("name;object_id i;parent_class t;parent_class_desc;parent_id i;type c;type_desc;create_date d;modify_date d;is_ms_shipped b;is_disabled b;event n?;type_desc_event n?;is_trigger_event b")
    let d = (if nm == "trigger_events": db else: srv.dbs["master"])
    for o in d.objs.values:
      if o.k != oTrig or (o.schema == DdlServeur) == (nm == "trigger_events"): continue
      let cl = (if o.schema == DdlServeur: (100, "SERVER") elif o.schema == DdlBase: (0, "DATABASE") else: (1, "OBJECT_OR_COLUMN"))
      for e in (if nm == "server_triggers": @[""] elif o.estDdl: evenementsDe(o.st.cols) else: o.st.cols):
        result.rows.add @[sv(o.name), iv(o.id), iv(cl[0]), sv(cl[1]), iv(if cl[0] == 1: parentId(o) else: 0), sv("TR"), sv(if e == "": "SQL_TRIGGER" else: e), dtv(o.created), dtv(o.modified), bv(false), bv(o.disabled), (if e == "": Null else: sv(e)), (if e == "": Null else: sv(e)), bv(e != "")]
  of "xml_schema_collections", "xml_schema_namespaces", "xml_schema_components", "xml_schema_elements", "xml_schema_types":
    result = (case nm
      of "xml_schema_collections": mkRel("xml_collection_id i;schema_id i;principal_id i?;name;create_date d;modify_date d")
      of "xml_schema_namespaces": mkRel("xml_collection_id i;name;xml_namespace_id i")
      else: mkRel("xml_component_id i;xml_collection_id i;xml_namespace_id i;kind c;kind_desc;name n?"))
    if nm == "xml_schema_collections": result.rows.add @[iv(1), iv(db.schemaId("sys")), Null, sv("sys"), dtv(db.created), dtv(db.created)]
    var n = 0
    for o in db.objs.values:
      if o.k != oXsd: continue
      let p = o.name.split('.', 1)
      if nm == "xml_schema_collections": (result.rows.add @[iv(o.id), iv(db.schemaId(p[0])), Null, sv(p[1]), dtv(o.created), dtv(o.modified)]; continue)
      let sc = collectionDe(o.id)
      if nm == "xml_schema_namespaces": (for i, u in sc.uris: result.rows.add @[iv(o.id), sv(u), iv(i + 1)])
      else:
        for x in sc.composants:
          if nm.endsWith("elements") and x.genre != "ELEMENT" or nm.endsWith("types") and not x.genre.endsWith("TYPE"): continue
          inc n
          result.rows.add @[iv(n), iv(o.id), iv(sc.uris.find(x.uri) + 1), sv(if x.genre == "ELEMENT": "E" elif x.genre == "ATTRIBUTE": "A" elif x.genre == "SIMPLE_TYPE": "S" elif x.genre == "COMPLEX_TYPE": "C" else: "M"), sv(x.genre), sv(x.nom)]
  of "lucene_indexes", "lucene_index_columns":
    let det = nm.endsWith("columns")
    result = (if det: mkRel("index_id i;object_id i;column_name;index_column_id i;is_key b") else: mkRel("index_id i;name;object_id i;object_name;key_name;fields x;create_date d;documents i?;size_on_disk i?;pending i?;analyzer"))
    for x in db.objs.values:
      if x.k != oLuc: continue
      let f = lireLuc(x)
      let o = db.objDe(f.base)
      if o == nil or not s.voit(db, o): continue
      if det: (for i, c in @[f.cle] & f.champs: result.rows.add @[iv(x.id), iv(o.id), sv(c), iv(i), bv(i == 0)])
      else:
        var n, d, q = Null
        let t = (if o.k == oTable: o.tbl elif o.id in vuesLuc: vuesLuc[o.id].t else: nil)
        if t != nil: (try: (let cs = s.colonnesLuc(f, o).rangs; (for y in t.inv: (if y.cols == cs and not y.tout: (n = iv(if y.socle != nil and y.nb == 0: y.socle.docs else: y.nb); d = iv(y.octetsDisque); q = iv(y.sales.len + y.depuis.len))))) except SqlErr: discard)
        result.rows.add @[iv(x.id), sv(x.name), iv(o.id), sv(o.schema & "." & o.name), sv(f.cle), sv(f.champs.join(", ")), dtv(x.created), n, d, q, sv(case f.langue
          of "fr": "français"
          of "en": "anglais"
          else: "standard")]
  of "column_xml_schema_collection_usages":
    result = mkRel("object_id i;column_id i;xml_collection_id i")
    for o in objs: (if o.k == oTable: (for i, c in o.tbl.cols: (if c.typ.id == tXml and c.typ.scale > 0: result.rows.add @[iv(o.id), iv(i + 1), iv(c.typ.scale)])))
  of "synonyms":
    result = mkRel("name;object_id i;principal_id i?;schema_id i;parent_object_id i;type c;type_desc;create_date d;modify_date d;is_ms_shipped b;is_published b;is_schema_published b;base_object_name")
    for o in objs: (if o.k == oSyn: result.rows.add @[sv(o.name), iv(o.id), Null, sid(o.schema), iv(0), sv("SN"), sv("SYNONYM"), dtv(o.created), dtv(o.modified), bv(false), bv(false), bv(false), sv(o.pf)])
  of "fn_helpcollations":
    result = mkRel("name;description n1000")
    for l in ["French", "French_100", "Latin1_General", "Latin1_General_100", "Modern_Spanish", "Modern_Spanish_100", "German_PhoneBook", "German_PhoneBook_100", "SQL_Latin1_General_CP1", "Danish_Norwegian", "Finnish_Swedish", "Polish", "Turkish", "Greek", "Cyrillic_General", "Arabic", "Hebrew", "Japanese", "Chinese_PRC", "Korean_Wansung"]:
      for x in ["_BIN", "_BIN2", "_CI_AI", "_CI_AS", "_CS_AI", "_CS_AS"]:
        if l.startsWith("SQL_") and x.startsWith("_BIN"): continue
        result.rows.add @[sv(l & x), sv(l.replace("_", "-") & (if x.startsWith("_BIN"): ", binary sort" else: ", case-" & (if "CS" in x: "sensitive" else: "insensitive") & ", accent-" & (if "AI" in x: "insensitive" else: "sensitive")))]
  of "time_zone_info":
    result = mkRel("name;current_utc_offset n12;is_currently_dst b")
    let u = (nowUtcTicks() - epochTicksP()) div TicksSec
    for i, z in zones:
      let d = i.decalage(u)
      # l'heure d'été : le plus grand des deux décalages de l'année
      let bas = min(i.decalage(u), min(i.decalage(u + 182 * 86400), i.decalage(u - 182 * 86400)))
      result.rows.add @[sv(z.nom), sv((if d < 0: "-" else: "+") & align($(abs(d) div 60), 2, '0') & ":" & align($(abs(d) mod 60), 2, '0')), bv(d > bas)]
  of "dm_os_host_info":
    result = mkRel("host_platform;host_distribution;host_release;host_service_pack_level;host_sku i?;os_language_version i;host_architecture")
    result.rows.add @[sv(when defined(windows): "Windows" else: "Linux"), sv(when defined(windows): "Windows" elif defined(macosx): "macOS" else: "Linux"), sv(""), sv(""), Null, iv(0), sv(when defined(arm64): "ARM64" else: "X64")]
  of "extended_properties":
    result = mkRel("class t;class_desc;major_id i;minor_id i;name;value w?")
    for o in db.objs.values:
      if o.k == oMsg and o.schema == "$prop":
        result.rows.add @[iv(o.start), sv(case o.start
          of 0: "DATABASE"
          of 3: "SCHEMA"
          of 6: "TYPE"
          of 7: "INDEX"
          else: "OBJECT_OR_COLUMN"), iv(o.cur), iv(o.inc), sv(o.pf), sv(o.text)]
  of "messages":
    result = mkRel("message_id i;language_id s;severity t;is_event_logged b;text x")
    for o in srv.dbs["master"].objs.values: (if o.k == oMsg and o.schema == "$msg": result.rows.add @[iv(parseInt(o.name)), iv(1033), iv(o.start), bv(false), sv(o.text)])
  of "stats", "stats_columns":
    result = (if nm == "stats": mkRel("object_id i;name;stats_id i;auto_created b;user_created b;no_recompute b;has_filter b;filter_definition x?") else: mkRel("object_id i;stats_id i;stats_column_id i;column_id i"))
    for o in objs:
      if o.tbl == nil: continue
      for x in o.tbl.ixs:
        if x.genre != '\0' or x.column: continue
        if nm == "stats": result.rows.add @[iv(o.id), sv(x.name), iv(x.id), bv(false), bv(false), bv(false), bv(x.filter != nil), (if x.filter == nil: Null else: sv(x.filter.texteEntre))]
        else: (for i, k in x.keys: result.rows.add @[iv(o.id), iv(x.id), iv(i + 1), iv(k.c + 1)])
  of "table_types":
    result = mkRel("name;system_type_id t;user_type_id i;schema_id i;max_length s;is_user_defined b;is_table_type b;type_table_object_id i;is_memory_optimized b")
    for o in db.objs.values: (if o.k == oType and o.tbl != nil: result.rows.add @[sv(o.name), iv(243), iv(o.id), iv(1), iv(-1), bv(true), bv(true), iv(o.id), bv(o.tbl.memOpt)])
  of "fulltext_indexes":
    result = mkRel("object_id i;unique_index_id i;fulltext_catalog_id i;is_enabled b;change_tracking_state c;change_tracking_state_desc;stoplist_id i")
    for o in objs: (if o.tbl != nil and o.tbl.ftCols.len > 0: (var u = 0; (for x in o.tbl.ixs: (if u == 0 and x.unique: u = x.id)); result.rows.add @[iv(o.id), iv(u), iv(1), bv(true), sv("A"), sv("AUTO"), iv(0)]))
  else:
    if nm == "dm_exec_query_stats" or nm.startsWith("query_store_") or nm == "database_query_store_options":
      if nm != "dm_exec_query_stats": s.exigeBase("VIEW DATABASE STATE", db)
      return s.vuesHisto(nm)
    return nil

# ---- procédures système ----
const Rien0 = -999
proc decrire(s: Sess, tsql, declares: string, fonction: bool): Rel =
  ## sp_describe_first_result_set et la vue-fonction du même nom : colonnes du premier résultat d'un lot, sans l'exécuter
  var trouve = false
  var cs: seq[RCol]
  proc premier(l: seq[Stmt], prof: int) =
    for x in l:
      if trouve or x == nil: return
      case x.k
      of sSelect:
        if x.sel.into.len == 0 and not (x.sel.items.len > 0 and x.sel.items[0].setVar != ""): (cs = s.describe(x.sel, nil); trouve = true)
      of sBlock: premier(x.body, prof)
      of sIf, sTry: (premier(x.body, prof); premier(x.els, prof))
      of sExec:
        let o = (if x.name.len > 0: s.findObj(x.name) else: nil)
        if o != nil and o.k == oProc and o.st != nil and prof < 8:
          let fr = s.frame
          s.frame = s.newFrame(o, "", s.frame)
          for p in o.st.params: s.frame.vars[p.name] = VarBox(t: (if p.typName.len > 0: s.userType(p.typName) else: p.typ), v: Null)
          try: premier(o.st.body, prof + 1) finally: s.frame = fr
      else: discard
  let (anc, fr) = (s.devine, s.frame)
  var faute: SqlErr
  s.devine = newTable[string, SqlType]()
  s.frame = s.newFrame(nil, "", s.frame)
  inc s.dry
  try:
    for p in paramDefs(declares): s.frame.vars[p.name] = VarBox(t: (if p.typName.len > 0: s.userType(p.typName) else: p.typ), v: Null)
    premier(parseBatch(tsql), 0)
  except SqlErr as e:
    if not fonction: raise
    faute = e
  finally: (dec s.dry; s.devine = anc; s.frame = fr)
  let r = mkRel("is_hidden b;column_ordinal i;name n?;is_nullable b;system_type_id i;system_type_name n?;max_length s;precision t;scale t;collation_name n?;user_type_id i?;user_type_database n?;user_type_schema n?;user_type_name n?;assembly_qualified_type_name n?;xml_collection_id i?;xml_collection_database n?;xml_collection_schema n?;xml_collection_name n?;is_xml_document b;is_case_sensitive b;is_fixed_length_clr_type b;source_server n?;source_database n?;source_schema n?;source_table n?;source_column n?;is_identity_column b?;is_part_of_unique_key b?;is_updateable b?;is_computed_column b?;is_sparse_column_set b?;ordinal_in_order_by_list s?;order_by_list_length s?;order_by_is_descending s?;tds_type_id i;tds_length i;tds_collation_id i?;tds_collation_sort_id t?")
  for i, c in cs:
    let t = c.typ
    let tx = t.id in Strs
    let xmlTexte = t.id == tNVarchar and c.name.startsWith("XML_F52E2B61-")        # FOR XML sans TYPE : SQL Server l'annonce ntext
    let (ti, tl) = tdsDe(t, c.nullable)
    var oc = octetsColl(t.collN)
    if oc == "": oc = octetsColl(collDe(s.db.collation).n)
    if oc.len < 5: oc = repeat('\0', 5)
    let bc = (if c.tbl != nil and c.ob > 0 and c.ob <= c.tbl.cols.len: c.tbl.cols[c.ob - 1] else: nil)
    r.rows.add @[bv(false), iv(i + 1), sN(c.name), bv(c.nullable), iv(if xmlTexte: 99 else: sysTypeId(t)), sv(if xmlTexte: "ntext" else: t.typeName), iv(t.maxLen), iv(precSys(t)), iv(echSys(t)), (if tx: sv(collation(t, s.db)) else: Null),
      Null, Null, Null, Null, Null, Null, Null, Null, Null, bv(false), bv(tx and (t.coll and CollCS) != 0), bv(false), Null, Null, Null, Null, Null,
      bv(c.ident), Null, bv(bc != nil and not bc.computed and not c.ident), bv(bc != nil and bc.computed), bv(false), Null, Null, Null, iv(ti), iv(tl), (if tx: iv(oc[0].int or oc[1].int shl 8 or oc[2].int shl 16 or oc[3].int shl 24) else: Null), (if tx: iv(oc[4].int) else: Null)]
  if not fonction: (let k = r.cols.len - 5; swap(r.cols[k], r.cols[k - 1]))          # la procédure ne range pas ces deux colonnes comme la fonction
  if fonction:
    r.cols.add mkRel("error_number i?;error_severity i?;error_state i?;error_message n?;error_type i?;error_type_desc n60?").cols
    let n = r.cols.len
    var o = newRows()
    if faute != nil:
      var l = newSeq[Value](n)
      l[0] = bv(false); l[1] = iv(0)
      l[n - 6] = iv(faute.num); l[n - 5] = iv(faute.sev); l[n - 4] = iv(faute.state); l[n - 3] = sv(faute.msg); l[n - 2] = iv(2); l[n - 1] = sv("SYNTAX")
      o.add l
    for k in 0 ..< r.rows.len: (var l = r.rows[k]; (for _ in 1 .. 6: l.add Null); o.add l)
    r.rows = o
  r
proc cataloguePilotes(s: Sess, nm: string, a: proc(i: int, n: string): string, donne: proc(i: int, n: string): bool): int
proc sysProc(s: Sess, nm: string, args: seq[Arg]): int =
  proc a(i: int, n = ""): string =
    for x in args: (if n != "" and ciEq(x.name, n): return (if x.v.isNull: "" else: toStr(x.v, x.t)))
    if i < args.len and args[i].name == "": toStr(args[i].v, args[i].t) else: ""
  proc q(sql: string) = s.sendRel(s.execSelect(parseBatch(sql)[0].sel, nil, newCtx(s)))
  proc e(x: string): string = "'" & x.replace("'", "''") & "'"
  proc id(x: string): string = "[" & x.replace("]", "]]") & "]"
  proc fais(sql: string) = (for x in parseBatch(sql): s.doDroit(x))
  if not s.estSysadmin:
    if nm.startsWith("sp_debug") or nm in ["sp_atlas_compacter", "sp_configure"]: s.interdit
    if nm in ["sp_atlas_verrous", "sp_atlas_transactions", "sp_atlas_temporaires", "sp_lock"]: s.exigeServeur("VIEW SERVER STATE")
    if nm == "sp_rename": (let q = nomDe(a(0, "@objname")); let t = (if a(2, "@objtype").toUpperAscii in ["COLUMN", "INDEX"]: q[0 ..< ^1] else: q); (if t.len > 0: s.exigeAlter(s.db, s.findObj(t), "")))
  if s.gererLies(nm, proc(i: int, n: string): string = a(i, n), proc(i: int, n: string): bool = (i < args.len and args[i].name == "" and not args[i].v.isNull) or args.anyIt(it.name == n and not it.v.isNull)): return 0
  if (let r = s.cataloguePilotes(nm, proc(i: int, n: string): string = a(i, n), proc(i: int, n: string): bool = (i < args.len and args[i].name == "" and not args[i].v.isNull) or args.anyIt(ciEq(it.name, n) and not it.v.isNull)); r != low(int)): return r
  case nm
  of "sp_linkedservers": (q("select name as SRV_NAME, provider as SRV_PROVIDERNAME, product as SRV_PRODUCT, data_source as SRV_DATASOURCE, provider_string as SRV_PROVIDERSTRING, location as SRV_LOCATION, catalog as SRV_CAT from sys.servers order by name"); return 0)
  of "sp_helplinkedsrvlogin": (q("select s.name as [Linked Server], p.name as [Local Login], l.uses_self_credential as [Is Self Mapping], l.remote_name as [Remote Login] from sys.linked_logins l join sys.servers s on s.server_id = l.server_id left join sys.server_principals p on p.principal_id = l.local_principal_id" & (if a(0, "@rmtsrvname") == "": "" else: " where s.name = " & e(a(0, "@rmtsrvname")))); return 0)
  of "sp_addlogin":
    s.doDroit(Stmt(k: sDroit, s: "CREATE LOGIN", name: @[a(0, "@loginame")], sets: @[SelItem(alias: "PASSWORD", e: Expr(k: ekLit, val: sv(a(1, "@passwd")), typ: ty(tNVarchar, 128)))] & (if a(2, "@defdb") != "": @[SelItem(alias: "DEFAULT_DATABASE", e: Expr(k: ekLit, val: sv(a(2, "@defdb")), typ: ty(tNVarchar, 128)))] else: @[])))
    return 0
  of "sp_droplogin": fais("drop login " & id(a(0, "@loginame"))); return 0
  of "sp_password":
    let qui = (if a(2, "@loginame") == "": s.user else: a(2, "@loginame"))
    var o = @[SelItem(alias: "PASSWORD", e: Expr(k: ekLit, val: sv(a(1, "@new")), typ: ty(tNVarchar, 128)))]
    if a(0, "@old") != "": o.add SelItem(alias: "OLD_PASSWORD", e: Expr(k: ekLit, val: sv(a(0, "@old")), typ: ty(tNVarchar, 128)))
    s.doDroit(Stmt(k: sDroit, s: "ALTER LOGIN", name: @[qui], sets: o)); return 0
  of "sp_adduser", "sp_grantdbaccess":
    let u = (if a(1, "@name_in_db") == "": a(0, "@loginame") else: a(1, "@name_in_db"))
    fais("create user " & id(u) & " for login " & id(a(0, "@loginame")))
    if nm == "sp_adduser" and a(2, "@grpname") != "": fais("alter role " & id(a(2, "@grpname")) & " add member " & id(u))
    return 0
  of "sp_dropuser", "sp_revokedbaccess": fais("drop user " & id(a(0, "@name_in_db"))); return 0
  of "sp_addrole": fais("create role " & id(a(0, "@rolename"))); return 0
  of "sp_droprole": fais("drop role " & id(a(0, "@rolename"))); return 0
  of "sp_addrolemember": fais("alter role " & id(a(0, "@rolename")) & " add member " & id(a(1, "@membername"))); return 0
  of "sp_droprolemember": fais("alter role " & id(a(0, "@rolename")) & " drop member " & id(a(1, "@membername"))); return 0
  of "sp_addsrvrolemember": fais("alter server role " & id(a(1, "@rolename")) & " add member " & id(a(0, "@loginame"))); return 0
  of "sp_dropsrvrolemember": fais("alter server role " & id(a(1, "@rolename")) & " drop member " & id(a(0, "@loginame"))); return 0
  of "sp_changedbowner":
    let c = compteDe(a(0, "@loginame"))
    s.exigeBase("CONTROL", s.db)
    if c == nil: raise err(15007, "'" & a(0, "@loginame") & "' is not a valid login or you do not have permission.")
    if not s.estSysadmin: s.interdit
    let d = s.db
    if d.secu.princs.anyIt(it.id != 1 and ciEq(it.login, c.name)): raise err(15110, "The proposed new database owner is already a user or aliased in the database.")
    s.secuChange(d, proc() = d.secu.princ(1).login = (if c.id == 1: "" else: c.name))
    return 0
  of "sp_helplogins": q("select name as LoginName, sid as SID, default_database_name as DefDBName, is_disabled as Desactive, sysadmin as Sysadmin from sys.sql_logins order by name"); return 0
  of "sp_helpuser": q("select u.name as UserName, isnull(r.name, 'public') as RoleName, l.name as LoginName, u.default_schema_name as DefSchemaName, u.principal_id as UserID from sys.database_principals u left join sys.database_role_members m on m.member_principal_id = u.principal_id left join sys.database_principals r on r.principal_id = m.role_principal_id left join sys.server_principals l on l.sid = u.sid where u.type = 'S' order by u.principal_id"); return 0
  of "sp_helprole": q("select name as RoleName, principal_id as RoleId, 0 as IsAppRole from sys.database_principals where type = 'R' order by principal_id"); return 0
  of "sp_helprolemember": q("select r.name as DbRole, u.name as MemberName from sys.database_role_members m join sys.database_principals r on r.principal_id = m.role_principal_id join sys.database_principals u on u.principal_id = m.member_principal_id" & (if a(0, "@rolename") == "": "" else: " where r.name = " & e(a(0, "@rolename"))) & " order by 1, 2"); return 0
  of "sp_helpsrvrolemember": q("select r.name as ServerRole, u.name as MemberName from sys.server_role_members m join sys.server_principals r on r.principal_id = m.role_principal_id join sys.server_principals u on u.principal_id = m.member_principal_id order by 1, 2"); return 0
  of "sp_helprotect": q("select isnull(schema_name(o.schema_id), '.') as Owner, isnull(o.name, '.') as Object, g.name as Grantee, b.name as Grantor, p.state_desc as ProtectType, p.permission_name as Action, isnull(c.name, '.') as [Column] from sys.database_permissions p join sys.database_principals g on g.principal_id = p.grantee_principal_id join sys.database_principals b on b.principal_id = p.grantor_principal_id left join sys.objects o on p.class = 1 and o.object_id = p.major_id left join sys.columns c on p.class = 1 and p.minor_id > 0 and c.object_id = p.major_id and c.column_id = p.minor_id order by 1, 2, 3"); return 0
  of "sp_rename":
    let o = nomDe(a(0, "@objname"))
    let nw = a(1, "@newname")
    let ty0 = a(2, "@objtype").toUpperAscii
    let ses = s
    proc agir() =
      let s = ses
      s.atomic:
        if ty0 == "COLUMN" or (ty0 == "" and o.len >= 2 and s.findTbl(o) == nil and s.findTbl(o[0 ..< ^1]) != nil):
          let t = s.findTbl(o[0 ..< ^1])
          if t == nil or t.colIdx(o[^1]) < 0: raise err(15248, "Either the parameter @objname is ambiguous or the claimed @objtype (COLUMN) is wrong.", 11)
          s.snap(t); t.cols[t.colIdx(o[^1])].name = nw
          for x in s.db.indexLucDe(s.findObj(o[0 ..< ^1]).id):
            var f = lireLuc(x)
            if ciEq(f.cle, o[^1]): f.cle = nw
            for c in f.champs.mitems: (if ciEq(c, o[^1]): c = nw)
            let y = Obj(); y[] = x[]; y.pf = ecrireLuc(f)
            s.addObj(s.db, y)
          s.logTable(s.db, s.findObj(o[0 ..< ^1]))
        elif ty0 == "INDEX":
          let t = s.findTbl(o[0 ..< ^1])
          for x in t.ixs: (if ciEq(x.name, o[^1]): x.name = nw)
          s.logTable(s.db, s.findObj(o[0 ..< ^1]))
        else:
          let ob = s.findObjBrut(o)
          if ob == nil: raise err(15225, "No item by the name of '" & o.join(".") & "' could be found in the current database '" & s.db.name & "', given that @itemtype was input as '(null)'.", 11)
          if okey(ob.schema, nw) in s.db.objs: raise err(15335, "Error: The new name '" & nw & "' is already in use as a OBJECT name and would cause a duplicate that is not permitted.", 11)
          s.delObj(s.db, okey(ob.schema, ob.name), renomme = true)
          let old = ob.name
          ob.name = nw; (if ob.tbl != nil: ob.tbl.name = nw)
          s.undo.add Undo(k: uProc, p: proc() = (ob.name = old; (if ob.tbl != nil: ob.tbl.name = old)))
          s.addObj(s.db, ob)
          if ob.k == oTable: s.logTable(s.db, ob, true)
    var l: seq[Evt]
    if nbDdl != 0:
      let enf = ty0 in ["COLUMN", "INDEX"]
      let ob = s.findObjBrut(if enf: o[0 ..< ^1] else: o)
      if ob != nil and declencheursDdl(s.db, "RENAME").len > 0:
        var e = Evt(ev: "RENAME", genre: (if ty0 == "": "OBJECT" else: ty0), schema: ob.schema, nom: o[^1], neufNom: nw, db: s.db)
        if enf: (e.cible = ob.name; e.genreCible = "TABLE")
        l.add e
    if l.len > 0: s.avecDdl(l, "exec sp_rename " & args.mapIt("'" & toStr(it.v, it.t).replace("'", "''") & "'").join(", "), agir) else: agir()
    s.sink.info(15477, 1, 0, "Caution: Changing any part of an object name could break scripts and stored procedures.", 1, "sp_rename")
    return 0
  of "sp_helptext":
    let o = s.findObj(nomDe(a(0, "@objname")))
    if o != nil and not s.estSysadmin and not s.aObjet("VIEW DEFINITION", s.db, o).ok: raise err(15197, "There is no text for object '" & a(0, "@objname") & "'.")
    if o == nil: raise err(15009, "The object '" & a(0, "@objname") & "' does not exist in database '" & s.db.name & "' or is invalid for this operation.")
    if o.chiffre: raise err(15471, "The text for object '" & a(0, "@objname") & "' is encrypted.")
    let r = relOf(@[RCol(name: "Text", typ: ty(tNVarchar, 4000), nullable: true)])
    for l in o.text.splitLines(true): r.rows.add @[sv(l)]
    s.sendRel(r); return 0
  of "sp_help":
    if a(0, "@objname") == "": q("select name as Name, 'dbo' as Owner, type_desc as Object_type from sys.objects order by 3, 1")
    else:
      q("select name as Name, 'dbo' as Owner, type_desc as Type, create_date as Created_datetime from sys.objects where object_id = object_id(" & e(a(0, "@objname")) & ")")
      q("select c.name as Column_name, t.name as Type, iif(c.is_computed = 1, 'yes', 'no') as Computed, c.max_length as Length, c.precision as Prec, c.scale as Scale, iif(c.is_nullable = 1, 'yes', 'no') as Nullable, c.collation_name as Collation from sys.columns c join sys.types t on t.user_type_id = c.user_type_id where c.object_id = object_id(" & e(a(0, "@objname")) & ") order by c.column_id")
    return 0
  of "sp_databases": q("select name as DATABASE_NAME, 0 as DATABASE_SIZE, cast(null as varchar(254)) as REMARKS from sys.databases"); return 0
  of "sp_who", "sp_who2": q("select session_id as spid, status, login_name as loginame, host_name as hostname, blocking_session_id as blk, db_name(database_id) as dbname, command as cmd from sys.dm_exec_sessions"); return 0
  of "sp_spaceused":
    if a(0, "@objname") == "": q("select db_name() as database_name, '0 MB' as database_size, '0 MB' as [unallocated space]"); return 0
    let t = s.findTbl(nomDe(a(0, "@objname")))
    if t == nil: raise err(15009, "The object '" & a(0, "@objname") & "' does not exist in database '" & s.db.name & "' or is invalid for this operation.")
    checkpoint()
    var b, x = 0'i64
    for c in t.data: b += c.diskBytes
    for i in t.ixs: (if i.tree != nil: x += (i.tree.nodes.len - i.tree.free.len) * PageSize)
    proc kb(n: int64): Value = sv($((n + PageSize - 1) div PageSize * 8) & " KB")
    let r = mkRel("name;rows;reserved;data;index_size;unused")
    r.rows.add @[sv(t.name), sv($t.live), kb(b + x), kb(b), kb(x), sv("0 KB")]
    s.sendRel(r); return 0
  of "sp_getapplock":
    let res = a(0, "@Resource")
    let m = (case a(1, "@LockMode").toLowerAscii
      of "shared": lkS
      of "update": lkU
      of "exclusive": lkX
      of "intentshared": lkIS
      of "intentexclusive": lkIX
      else: raise err(50000, "sp_getapplock : @LockMode vaut Shared, Update, IntentShared, IntentExclusive ou Exclusive."))
    let parTran = a(2, "@LockOwner").toLowerAscii notin ["session"]
    if parTran and s.tran == 0: raise err(50000, "sp_getapplock : @LockOwner = 'Transaction' demande une transaction ouverte.")
    let k = s.db.name.toLowerAscii & "\0" & (if a(4, "@DbPrincipal") == "": "public" else: lc(a(4, "@DbPrincipal"))) & "\0" & res
    let lim0 = s.lockTimeout
    if a(3, "@LockTimeout") != "": s.lockTimeout = (try: parseInt(a(3, "@LockTimeout")) except ValueError: lim0)
    try:
      let attendu = s.attendre(nil, -1, m, proc(): int = (for v in verrousApp.getOrDefault(k): (if v.who != s.id and v.m notin CompatApp[m]: return v.who)))
      s.appPris = true
      verrousApp.mgetOrPut(k, @[]).add (s.id, m, parTran)
      return ord(attendu)
    except SqlErr as e:
      if e.num == 1222: return -1
      raise e
    finally: s.lockTimeout = lim0
  of "sp_releaseapplock":
    let k = s.db.name.toLowerAscii & "\0" & (if a(2, "@DbPrincipal") == "": "public" else: lc(a(2, "@DbPrincipal"))) & "\0" & a(0, "@Resource")
    let parTran = a(1, "@LockOwner").toLowerAscii notin ["session"]
    if k in verrousApp:
      for i in countdown(verrousApp[k].high, 0):
        if verrousApp[k][i].who == s.id and verrousApp[k][i].tran == parTran:
          verrousApp[k].delete i
          if verrousApp[k].len == 0: verrousApp.del k
          return 0
    raise err(1223, "Cannot release the application lock (Database Principal: 'public', Resource: '" & a(0, "@Resource") & "') because it is not currently held.")
  of "sp_set_session_context":
    let c = a(0, "@key")
    if c in s.ctxSess and s.ctxSess[c].fige: raise err(15664, "Cannot set key '" & c & "' in the session context. The key has been set as read_only for this session.")
    var v = Null
    for i, x in args: (if x.name == "@value" or x.name == "" and i == 1: v = nu(x.v))
    s.ctxSess[c] = (v, a(2, "@read_only") in ["1", "True", "true"])
    return 0
  of "sp_configure", "sp_updatestats", "sp_recompile", "sp_dboption", "sp_refreshview", "sp_fulltext_database", "sp_reset_connection", "sp_tableoption", "sp_autostats", "sp_estimate_data_compression_savings", "sp_settriggerorder":
    if nm notin ["sp_reset_connection"]: s.sink.info(50000, 1, 0, nm & " : acceptée sans effet.", 1, "")
    return 0
  of "sp_addextendedproperty", "sp_updateextendedproperty", "sp_dropextendedproperty":
    let nom = a(0, "@name")
    let dec = (if nm == "sp_dropextendedproperty": 1 else: 2)
    proc niv(k: int): tuple[t, n: string] = (a(dec + 2 * k, "@level" & $k & "type").toUpperAscii, a(dec + 2 * k + 1, "@level" & $k & "name"))
    var (cls, maj, mnr) = (0, 0, 0)
    let (n0, n1, n2) = (niv(0), niv(1), niv(2))
    proc introuvable() = raise err(15135, "Object is invalid. Extended properties are not permitted on '" & [n0.n, n1.n, n2.n].filterIt(it != "").join(".") & "', or the object does not exist.")
    if n0.t in ["SCHEMA", "USER"]:
      let k = s.db.schemas.mapIt(lc(it)).find(lc(n0.n))
      if k < 0: introuvable()
      cls = 3; maj = k + 1
      if n1.t != "":
        let o = (if n1.t == "TYPE": s.db.objs.getOrDefault("$type." & lc(n1.n)) else: s.db.objs.getOrDefault(okey(n0.n, n1.n)))
        if o == nil: introuvable()
        cls = (if n1.t == "TYPE": 6 else: 1); maj = o.id
        if n2.t == "COLUMN":
          let k = (if o.tbl != nil: o.tbl.colIdx(n2.n) else: s.viewCols(o).mapIt(lc(it.name)).find(lc(n2.n)))
          if k < 0: introuvable()
          mnr = k + 1
        elif n2.t == "INDEX":
          if o.tbl != nil: (for x in o.tbl.ixs: (if ciEq(x.name, n2.n): mnr = x.id))
          if mnr == 0: introuvable()
          cls = 7
        elif n2.t == "PARAMETER":
          for i, p in o.st.params: (if ciEq(p.name, n2.n): mnr = i + 1)
          if mnr == 0: introuvable()
          cls = 2
        elif n2.t in ["CONSTRAINT", "TRIGGER"]:
          if n2.t == "TRIGGER": (let t = s.db.objs.getOrDefault(okey(n0.n, n2.n)); (if t == nil: introuvable()); maj = t.id)
          else: maj = hid(o.id, n2.n)
    elif n0.t != "": introuvable()
    let cle = $cls & "." & $maj & "." & $mnr & "." & lc(nom)
    let vieux = s.db.objs.getOrDefault(okey("$prop", cle))
    if nm == "sp_addextendedproperty" and vieux != nil: raise err(15233, "Property cannot be added. Property '" & nom & "' already exists for '" & [n0.n, n1.n, n2.n].filterIt(it != "").join(".") & "'.")
    if nm != "sp_addextendedproperty" and vieux == nil: raise err(15217, "Property cannot be updated or deleted. Property '" & nom & "' does not exist for '" & [n0.n, n1.n, n2.n].filterIt(it != "").join(".") & "'.")
    s.atomic:
      if nm == "sp_dropextendedproperty": s.delObj(s.db, okey("$prop", cle))
      else: s.addObj(s.db, Obj(id: (if vieux != nil: vieux.id else: newId()), k: oMsg, schema: "$prop", name: cle, pf: nom, text: a(1, "@value"), start: cls, cur: maj, inc: mnr, created: nowTicks(), modified: nowTicks()))
    return 0
  of "sp_describe_first_result_set":
    s.sendRel(s.decrire(a(0, "@tsql"), a(1, "@params"), false)); return 0
  of "xp_instance_regread", "xp_regread", "xp_instance_regwrite", "xp_regwrite", "xp_instance_regenumvalues":
    # les outils de SQL Server lisent la configuration dans la base de registre : réponses tirées de celle du serveur
    if nm.endsWith("write") or nm.endsWith("values"): return 0
    let v = (case lc(a(2, "@value_name"))
      of "backupdirectory": sv((if srv.cfg.sauveDir != "": srv.cfg.sauveDir else: srv.cfg.dir))
      of "defaultdata", "defaultlog", "sqldataroot", "sqlpath": sv(srv.cfg.dir)
      of "loginmode": iv(2)
      of "auditlevel": iv(2)
      of "numerrorlogs": iv(6)
      of "tcpport": sv($srv.cfg.port)
      of "objectname": sv("sonaliwan")
      else: Null)
    for i, x in args: (if x.box != nil: x.box.v = (if v.isNull: v elif x.box.t.id in Strs + {tVariant}: sv(toStr(v, ty(tNVarchar))) elif v.kind == vInt and x.box.t.id in Ints: v else: Null))
    if not args.anyIt(it.box != nil) and not v.isNull: (let r = mkRel("Value;Data n?"); r.rows.add @[sv(a(2, "@value_name")), sv(toStr(v, ty(tNVarchar)))]; s.sendRel(r))
    return 0
  of "sp_get_sqlagent_properties":
    let r = mkRel("auto_start i;msx_server_name n?;sqlagent_type i;startup_account n?;sqlserver_restart i;jobhistory_max_rows i;jobhistory_max_rows_per_job i;errorlog_file n255?;errorlogging_level i;errorlog_recipient n30?;monitor_autostart i;local_host_server n?;job_shutdown_timeout i;cmdexec_account v?;regular_connections i;host_login_name n?;host_login_password v?;login_timeout i;idle_cpu_percent i;idle_cpu_duration i;oem_errorlog i;sysadmin_only i?;email_profile n64?;email_save_in_sent_folder i;cpu_poller_enabled i;alert_replace_runtime_tokens i")
    r.rows.add @[iv(1), Null, iv(1), sv("sonaliwan"), iv(1), iv(1000), iv(100), Null, iv(3), Null, iv(0), Null, iv(15), Null, iv(0), Null, Null, iv(30), iv(10), iv(600), iv(0), Null, Null, iv(0), iv(0), iv(0)]
    s.sendRel(r); return 0
  of "sp_help_category":
    let c = (case a(0, "@class").toUpperAscii
      of "ALERT": 2
      of "OPERATOR": 3
      else: 1)
    q("select category_id, " & (if a(3, "@suffix") == "1": "case category_type when 1 then N'LOCAL' else N'NONE' end" else: "category_type") & " as category_type, name from msdb.dbo.syscategories where category_class = " & $c & " order by category_type, name"); return 0
  of "sp_help_operator":
    q("select id, name, enabled, email_address, 0 as last_email_date, 0 as last_email_time, cast(null as nvarchar(100)) as pager_address, 0 as last_pager_date, 0 as last_pager_time, 0 as weekday_pager_start_time, 0 as weekday_pager_end_time, 0 as saturday_pager_start_time, 0 as saturday_pager_end_time, 0 as sunday_pager_start_time, 0 as sunday_pager_end_time, 0 as pager_days, cast(null as nvarchar(100)) as netsend_address, 0 as last_netsend_date, 0 as last_netsend_time, N'[Uncategorized]' as category_name from msdb.dbo.sysoperators order by name"); return 0
  of "sp_help_alert", "sp_help_proxy", "sp_help_targetserver", "sp_help_targetservergroup", "sp_msx_get_account", "sp_help_notification", "sp_enum_proxy_for_subsystem", "sp_getprocessorusage":
    return 0
  of "xp_qv", "xp_fixeddrives", "xp_enumerrorlogs", "sp_enumerrorlogs", "xp_readerrorlog", "sp_readerrorlog", "sp_enum_oledb_providers", "xp_enum_oledb_providers", "sp_helpextendedproc", "xp_logininfo":
    return 0
  of "xp_msver", "sp_server_info":
    let r = mkRel("Index s;Name;Internal_Value i?;Character_Value n?")
    let mem = srv.cfg.memPhys
    let l = @[("ProductName", Rien0, "sonaliwan SQL Server"), ("ProductVersion", 983040, srv.cfg.version), ("Language", 1036, "Français (France)"), ("Platform", Rien0, "NT x64"), ("Comments", Rien0, "SQL"), ("CompanyName", Rien0, "sonaliwan.fr"), ("FileDescription", Rien0, "sonaliwan SQL Server"),
      ("FileVersion", Rien0, srv.cfg.version), ("InternalName", Rien0, "SERVEUR"), ("LegalCopyright", Rien0, "AGPL-3.0-only"), ("LegalTrademarks", Rien0, ""), ("OriginalFilename", Rien0, "serveur"), ("PrivateBuild", Rien0, ""), ("SpecialBuild", 0, ""), ("WindowsVersion", 0, (when defined(windows): "Windows" elif defined(macosx): "macOS" else: "Linux")),
      ("ProcessorCount", coeursMachine(), $coeursMachine()), ("ProcessorActiveMask", (1 shl min(coeursMachine(), 30)) - 1, ""), ("ProcessorType", 8664, ""), ("PhysicalMemory", int(mem div 1048576), $(mem div 1048576) & " (" & $mem & ")"), ("Product ID", Rien0, "")]
    for i, x in l: (if a(0, "@optname") == "" or ciEq(a(0, "@optname"), x[0]): r.rows.add @[iv(i + 1), sv(x[0]), (if x[1] == Rien0: Null else: iv(x[1])), sN(x[2])])
    s.sendRel(r); return 0
  of "sp_lock": q("select request_session_id as spid, resource_database_id as dbid, resource_associated_entity_id as ObjId, 0 as IndId, iif(resource_type = 'OBJECT', 'TAB', resource_type) as Type, resource_description as Resource, request_mode as Mode, request_status as Status from sys.dm_tran_locks" & (if a(0, "@spid1") != "": " where request_session_id = " & $parseInt(a(0, "@spid1")) else: "") & " order by 1, 3, 5"); return 0
  # ---- extensions du moteur ----
  of "sp_licence":
    let r = mkRel("Licence x")
    for x in Licence.splitLines: r.rows.add @[sv(x)]
    s.sendRel(r); return 0
  of "sp_sources":
    ## les sources de ce programme : toutes, ou celles dont le nom correspond au motif
    let m = (if a(0, "@nom") == "": "%" else: a(0, "@nom"))
    let r = mkRel("Fichier;Octets i;Contenu x")
    for (n, t) in Sources: (if likeMatch(n, m, Rune(0), false): r.rows.add @[sv(n), iv(t.len), sv(t)])
    s.sendRel(r); return 0
  of "sp_atlas_blocages":
    ## échecs de connexion en cours de comptage et blocages ; @liberer : un compte, une adresse, ou * pour tout
    s.exigeServeur("ALTER ANY LOGIN")
    let qui = a(0, "@liberer")
    if qui != "":
      let ok = (if qui == "*": debloquer("") elif estSa(qui): debloquer("c:sa") else: debloquer("c:" & lc(qui)) or debloquer("a:" & qui))
      s.sink.info(50000, 1, 0, (if ok: "Compteur remis à zéro : " & qui else: "Rien à libérer pour « " & qui & " »."), 1, "")
    let r = mkRel("Genre;Nom;Adresse n?;Echecs i;Premier d;Dernier d;Bloque b;Jusqu d?")
    let t = nowTicks()
    withLock vEssais:
      for k, e in essais:
        if e.perime(t): continue
        let (g, n) = (k[0], k[2 .. ^1])
        r.rows.add @[sv(if g == 'a': "adresse" else: "compte"), (if g == 'a': Null elif n.startsWith("sa@"): sv(srv.cfg.user) else: sv(n)), (if g == 'a': sv(n) elif n.startsWith("sa@"): sv(n[3 .. ^1]) else: Null), iv(e.n),
          dtv(e.premier), dtv(e.dernier), bv(e.jusqu > t), (if e.jusqu > 0: dtv(e.jusqu) else: Null)]
    s.sendRel(r); return 0
  of "sp_atlas_agent": return s.ordreAgent(lc(a(0, "@ordre")), a(1, "@job_id"), (try: parseInt(a(2, "@etape")) except ValueError: 0))
  of "sp_atlas_prochain":
    # quand cette planification se déclenchera-t-elle ? @schedule_id, @nombre = 10, @depuis = maintenant
    s.prochainsAgent(a(0, "@schedule_id"), a(1, "@nombre"), a(2, "@depuis")); return 0
  of "sp_atlas_preparer": s.preparer(a(0, "@transaction")); return 0
  of "sp_atlas_terminer":
    if a(1, "@valide") notin ["0", "1"]: raise err(8522, "sp_atlas_terminer @transaction, @valide : 1 pour valider, 0 pour annuler.")
    if not s.terminer(a(0, "@transaction"), a(1, "@valide") == "1"): s.sink.info(50000, 1, 0, "Transaction inconnue ici : elle est déjà terminée.", 1, "")
    return 0
  of "sp_atlas_reparties":
    ## transactions réparties en attente, des deux côtés ; @oublier : le coordinateur renonce à porter sa décision
    s.exigeServeur("VIEW SERVER STATE")
    if a(0, "@oublier") != "":
      if not s.estSysadmin: s.interdit
      if not oublierReste(a(0, "@oublier")): raise err(8522, "Aucune décision en attente sous cet identifiant.")
    exclusif: s.sendRel(s.listeReparties)
    return 0
  of "sp_atlas_verrous":
    ## qui tient quoi, qui attend qui ; puis compteurs du serveur
    let r = mkRel("Session i;Etat;Isolation;Transactions i;Objet n?;VerrousTable n?;VerrousLignes i;LignesModifiees i;Intervalles i;AttendSession i?;Attend n?;DepuisMs B?;Requete x")
    for x0 in sessions:
      let x = x0
      let w = x.waitOn
      let b = srv.waits.getOrDefault(x.id, 0)
      proc row(t: Tbl) =
        var m, k, g = 0
        if t != nil:
          for (tt, _) in x.chgs: (if tt == t and t.mass == nil: inc m)
          if t.mass != nil and t.mass.who == x.id: m += t.mass.n
          for rl in t.rl.values: (if rl.x == x.id or x.id.int32 in rl.s: inc k)
          for q in t.rg: (if q.who == x.id: inc g)
        var modes = ""
        if t != nil: (for z in t.mine(x.id): modes.add((if modes == "": "" else: ", ") & $z))
        r.rows.add @[iv(x.id), sv(x.status), sv(x.isolation), iv(x.tran), (if t == nil: Null else: sv(t.fullName)), sN(modes), iv(k), iv(m), iv(g),
          (if b == 0: Null else: iv(b)), (if w.t == nil: Null else: sv($w.m & " sur " & w.t.fullName & (if w.r >= 0: ", ligne " & $w.r else: ""))),
          (if w.t == nil: Null else: iv((getMonoTime() - x.waitT0).inMilliseconds)), sv(short(x.lastSql, 200))]
      if x.tbls.len == 0: row(nil)
      for t in x.tbls: row(t)
    s.sendRel(r)
    let g = mkRel("Attentes B;AttenteTotaleMs B;Interblocages B;Escalades B;VersionsGardees B;Validations B")
    g.rows.add @[iv(srv.lockWaits), iv(srv.lockMs), iv(srv.deadlocks), iv(srv.escalades), iv(srv.nVers), iv(srv.cts)]
    s.sendRel(g); return 0
  of "sp_atlas_transactions":
    ## transactions ouvertes : ce qui est déjà au journal, ce qui attend en mémoire, de quoi annuler
    let r = mkRel("Session i;Transactions i;Isolation;Operations B;JournalEcritKo B;JournalMemoireKo B;AnnulationKo B;AnnulationDisqueKo B;Requete x")
    for x in sessions:
      if x.tran == 0 and x.undo.len == 0: continue
      let p = x.undo.sp
      r.rows.add @[iv(x.id), iv(x.tran), sv(x.isolation), iv(x.undo.len), iv(x.walBase div 1024), iv(x.wal.len div 1024), iv(if p == nil: 0 else: p.work div 1024), iv(if p == nil or p.pf == nil: 0 else: p.pf.n * 8), sv(short(x.lastSql, 200))]
    s.sendRel(r); return 0
  of "sp_atlas_temporaires":
    ## espace temporaire de chaque session, puis tables temporaires
    let g = mkRel("Session i;TablesKo B;TrisJointuresKo B;PicKo B;QuotaKo B?;Fichier x?;FichierKo B;PagesLibres B")
    for x in sessions:
      let p = x.space
      g.rows.add @[iv(x.id), iv(p.user div 1024), iv(p.work div 1024), iv(p.peak div 1024), (if p.limit == 0: Null else: iv(p.limit div 1024)), (if p.pf == nil: Null else: sv(p.path)), iv(if p.pf == nil: 0 else: p.pf.n * 8), iv(if p.pf == nil: 0 else: p.pf.freePages)]
    s.sendRel(g)
    let r = mkRel("Session i;Table;Portee;Colonnes i;Index i;Lignes B")
    for x, t in tempTbls(): r.rows.add @[iv(x.id), sv(t.name), sv(if x == s: "cette session" else: "autre session"), iv(t.cols.len), iv(t.ixs.len), iv(t.live)]
    for o in srv.dbs["tempdb"].objs.values: (if o.k == oTable and o.tbl.glob: r.rows.add @[iv(o.tbl.maker), sv(o.name), sv("globale"), iv(o.tbl.cols.len), iv(o.tbl.ixs.len), iv(o.tbl.live)])
    s.sendRel(r); return 0
  of "sp_debug_attacher", "sp_debug_commande", "sp_debug_point", "sp_debug_source", "sp_debug_evaluer", "sp_debug_etat": return s.debugProc(nm, a)
  of "sp_atlas_compacter": (s.compacter(nil); return 0)
  of "sp_atlas_stockage":
    ## fichier de données, cache, puis tables et index de la base courante
    let g = mkRel("Fichier x;TailleKo B;PagesLibres B;CacheKo B;CacheLimiteKo B;ElementsEnCache B;PagesLues B;PagesEcrites B;AccesDisque B;Evictions B;PointsDeControle B;JournalKo B;TempKo B")
    let m = pool.main
    if m != nil: g.rows.add @[sv(m.path), iv(m.n * 8), iv(m.freePages), iv(pool.used div 1024), iv(pool.limit div 1024), iv(cached()), iv(m.reads + pool.tReads), iv(m.writes + pool.tWrites), iv(m.ios), iv(pool.evicted), iv(srv.ckpts), iv(srv.walSize div 1024), iv(tempKb())]
    s.sendRel(g)
    let r = mkRel("Objet x;Element;Type;Lignes B;Niveaux i?;Pages B;OctetsParLigne f;PartEnCache i")
    for o in s.db.objs.values:
      if o.k != oTable or (args.len > 0 and not ciEq(o.name, a(0, "@table"))): continue
      let t = o.tbl
      for i, c in t.data:
        var ld = 0
        for q in c.ch: (if q.loaded: inc ld)
        r.rows.add @[sv(t.fullName), sv(t.cols[i].name), sv("colonne " & t.cols[i].typ.typeName), iv(t.live), Null, iv((c.diskBytes + PageSize - 1) div PageSize), fv(c.diskBytes.float / max(1, t.alive.len).float), iv(ld * 100 div max(1, c.ch.len))]
      for x in t.ixs:
        if x.genre != '\0':
          var ld, nb = 0
          if x.spe != nil: (for q in x.spe.briques: (inc nb; (if q.loaded: inc ld)))
          let o = (if x.spe == nil or x.spe.tout: 0 else: x.spe.octetsDisque)
          r.rows.add @[sv(t.fullName), sv(x.name), sv((case x.genre
            of 'J': "index JSON"
            of 'G': "index spatial"
            else: "index vectoriel") & (if o == 0: ", à construire" else: "")), iv(t.live), Null, iv((o + PageSize - 1) div PageSize), fv(o.float / max(1, t.live).float), iv(ld * 100 div max(1, nb))]
        elif x.tree == nil: r.rows.add @[sv(t.fullName), sv(x.name), sv(if x.column: "columnstore (segments des colonnes)" elif x.hashIx: "hachage en mémoire" else: "à construire"), iv(t.live), Null, iv(0), fv(0.0), iv(100)]
        else:
          var ld = 0
          let k = x.tree.nodes.len - x.tree.free.len
          for q in x.tree.nodes: (if q.loaded: inc ld)
          r.rows.add @[sv(t.fullName), sv(x.name), sv("B+tree"), iv(x.tree.count), iv(x.tree.height), iv(k), fv(k.float * PageSize / max(1, t.live).float), iv(ld * 100 div max(1, k))]
    s.sendRel(r); return 0
  of "sp_atlas_historique":
    ## @tri, @nb, @base, @jours ; @id : une requête en détail ; @vider = 1 : efface l'historique (de @base, sinon de toutes)
    proc n(i: int, k: string, def: int): int = (try: (let v = a(i, k); if v == "": def else: parseInt(v)) except ValueError: def)
    let id = n(4, "@id", 0)
    if a(5, "@vider") in ["1", "True"]:
      s.exigeServeur("ALTER SERVER STATE")
      viderHisto(a(2, "@base"), true); return 0
    s.sendRel(s.histoRel(lc(a(0, "@tri")), a(2, "@base"), n(1, "@nb", 20), n(3, "@jours", 0), id))
    if id > 0: (for r in s.histoDetail(id): s.sendRel(r))
    return 0
  of "sp_query_store_flush_db": sauverHisto(); return 0
  of "sp_query_store_remove_query":
    s.exigeBase("ALTER", s.db)
    let id = (try: parseInt(a(0, "@query_id")) except ValueError: 0)
    withLock vHisto:
      var k: Hash
      var vu = false
      for h, x in histo: (if x.id == id and ciEq(x.base, s.db.name): (k = h; vu = true))
      if vu: histo.del k
      else: raise err(12406, "Query with provided query_id (" & $id & ") does not exist in the Query Store for database (" & $s.db.id & ").")
    return 0
  of "sp_atlas_arbre":
    if s.lastTree == nil: raise err(50000, "Aucune exécution mesurée : faites SET STATISTICS TREE ON puis relancez le traitement.")
    s.sendRel(s.treeRel(s.lastTree)); return 0
  of "sp_atlas_conseils":
    if s.lastTree == nil: raise err(50000, "Aucune exécution mesurée : faites SET STATISTICS TREE ON puis relancez le traitement.")
    s.sendRel(s.adviceRel(s.lastTree)); return 0
  else: return low(int)

proc catalogView*(s: Sess, schema, name: string): Rel =
  ## les vues du catalogue lisent l'état des autres sessions : celles-ci sont arrêtées à un point sûr pendant ce temps
  arreter()
  try:
    result = s.vueCatalogue(schema, name)
    if schema == "sys" or result != nil and schema == "dbo" or lc(name).startsWith("sys") and schema == "dbo" and lc(name) in vuesSys: result = completer(lc(name), result)
    elif schema == "dbo" and s.db.name == "msdb": (if lc(name) in ["backupset", "backupmediafamily", "backupmediaset", "restorehistory"]: result = historiqueSauves(lc(name)); result = completer("msdb." & lc(name), result))
  finally: repartir()
