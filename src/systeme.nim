# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- catalogue système (sys.*, INFORMATION_SCHEMA.*) et procédures système ----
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
      else: ty(tNVarchar, 128)))
proc sN(x: string): Value = (if x == "": Null else: sv(x))
proc objType(o: Obj): (string, string) =
  case o.k
  of oTable: ("U ", "USER_TABLE")
  of oView: ("V ", "VIEW")
  of oProc: ("P ", "SQL_STORED_PROCEDURE")
  of oTrig: ("TR", "SQL_TRIGGER")
  of oSeq: ("SO", "SEQUENCE_OBJECT")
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
  proc sid(n: string): Value = (for i, x in db.schemas: (if ciEq(x, n): return iv(i + 1))); iv(1)
  var objs: seq[Obj]
  for o in db.objs.values: (if o.k in {oTable, oView, oProc, oFunc, oTrig, oSeq}: objs.add o)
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
      result = mkRel("TABLE_CATALOG;TABLE_SCHEMA;TABLE_NAME;COLUMN_NAME;ORDINAL_POSITION i;COLUMN_DEFAULT n?;IS_NULLABLE;DATA_TYPE;CHARACTER_MAXIMUM_LENGTH i?;CHARACTER_OCTET_LENGTH i?;NUMERIC_PRECISION t?;NUMERIC_PRECISION_RADIX s?;NUMERIC_SCALE i?;DATETIME_PRECISION s?;CHARACTER_SET_NAME n?;COLLATION_NAME n?")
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
          result.rows.add @[sv(db.name), sv(o.schema), sv(o.name), sv(c.name), iv(i + 1), (if c.def == nil or c.computed: Null else: sv("(" & c.def.text & ")")), sv(if c.nullable: "YES" else: "NO"), sv(t.baseName),
            (if ch: iv(t.len) else: Null), (if ch: iv(t.maxLen) else: Null), (if p > 0: iv(p) else: Null), (if p > 0: iv(if t.id in {tFloat, tReal}: 2 else: 10) else: Null), (if p > 0 and t.id notin {tFloat, tReal}: iv(t.scale) else: Null),
            (if t.id in Dates: iv(if t.id == tDateTime: 3 else: t.scale) else: Null), (if t.id in Strs: sv(if t.id in NStrs: "UNICODE" else: "iso_1") else: Null), (if t.id in Strs: sv(srv.cfg.collation) else: Null)]
    of "views":
      result = mkRel("TABLE_CATALOG;TABLE_SCHEMA;TABLE_NAME;VIEW_DEFINITION x?;CHECK_OPTION;IS_UPDATABLE")
      for o in objs: (if o.k == oView: result.rows.add @[sv(db.name), sv(o.schema), sv(o.name), sv(o.text), sv("NONE"), sv("NO")])
    of "routines":
      result = mkRel("SPECIFIC_CATALOG;SPECIFIC_SCHEMA;SPECIFIC_NAME;ROUTINE_CATALOG;ROUTINE_SCHEMA;ROUTINE_NAME;ROUTINE_TYPE;DATA_TYPE n?;ROUTINE_DEFINITION x?;CREATED d;LAST_ALTERED d")
      for o in objs: (if o.k in {oProc, oFunc}: result.rows.add @[sv(db.name), sv(o.schema), sv(o.name), sv(db.name), sv(o.schema), sv(o.name), sv(if o.k == oProc: "PROCEDURE" else: "FUNCTION"), (if o.k == oFunc: sv(if o.st.s == "FN": o.st.ret.baseName else: "TABLE") else: Null), sv(o.text), dtv(o.created), dtv(o.modified)])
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
      for o in objs: (if o.k in {oProc, oFunc}: (for i, p in o.st.params: result.rows.add @[sv(db.name), sv(o.schema), sv(o.name), iv(i + 1), sv(if p.output: "INOUT" else: "IN"), sv(p.name), sv(p.typ.baseName), (if p.typ.id in Strs: iv(p.typ.len) else: Null)]))
    else: return nil
    return
  if schema notin ["sys", "dbo"]: return nil
  case nm
  of "spt_values":
    result = mkRel("name n?;number i;type c;low i?;high i?;status i?")
    for i in 0 .. 2047: result.rows.add @[Null, iv(i), sv("P  "), iv(i div 8 + 1), iv(1 shl (i mod 8)), iv(0)]
  of "databases", "sysdatabases":
    result = mkRel("name;database_id i;source_database_id i?;owner_sid v?;create_date d;compatibility_level t;collation_name n?;user_access t;user_access_desc;is_read_only b;is_auto_close_on b;is_auto_shrink_on b;state t;state_desc;is_in_standby b;snapshot_isolation_state t;snapshot_isolation_state_desc;is_read_committed_snapshot_on b;recovery_model t;recovery_model_desc;page_verify_option t;is_fulltext_enabled b;is_trustworthy_on b;is_encrypted b;is_query_store_on b;containment t;dbid i")
    for d in srv.dbs.values: result.rows.add @[sv(d.name), iv(d.id), Null, binv("\x01"), dtv(d.created), iv(d.compat), sv(srv.cfg.collation), iv(0), sv("MULTI_USER"), bv(false), bv(false), bv(false), iv(0), sv("ONLINE"), bv(false), iv(ord(d.snap)), sv(if d.snap: "ON" else: "OFF"), bv(d.rcsi), iv(3), sv("SIMPLE"), iv(2), bv(true), bv(false), bv(false), bv(false), iv(0), iv(d.id)]
  of "schemas":
    result = mkRel("name;schema_id i;principal_id i")
    for i, x in db.schemas: result.rows.add @[sv(x), iv(i + 1), iv(1)]
  of "objects", "all_objects", "sysobjects", "tables", "views", "procedures", "all_views", "triggers", "sequences":
    result = mkRel("name;object_id i;principal_id i?;schema_id i;parent_object_id i;type c;type_desc;create_date d;modify_date d;is_ms_shipped b;is_published b;is_schema_published b;id i;xtype c;is_disabled b;temporal_type t;temporal_type_desc;is_memory_optimized b;durability_desc;parent_id i;is_instead_of_trigger b;history_table_id i?;uid i;lob_data_space_id i;is_replicated b;is_filetable b;is_external b;is_node b;is_edge b;ledger_type t;current_value B?;start_value B?;increment B?")
    for o in objs:
      let ok = (case nm
        of "tables": o.k == oTable
        of "views", "all_views": o.k == oView
        of "procedures": o.k == oProc
        of "triggers": o.k == oTrig
        of "sequences": o.k == oSeq
        else: true)
      if not ok: continue
      let (t, d) = objType(o)
      let te = o.k == oTable and o.tbl.hist.len > 0
      result.rows.add @[sv(o.name), iv(o.id), Null, sid(o.schema), iv(parentId(o)), sv(t), sv(d), dtv(o.created), dtv(o.modified), bv(false), bv(false), bv(false), iv(o.id), sv(t), bv(o.disabled), iv(if te: 2 else: 0), sv(if te: "SYSTEM_VERSIONED_TEMPORAL_TABLE" else: "NON_TEMPORAL_TABLE"),
        bv(o.k == oTable and o.tbl.memOpt), sv(if o.k == oTable and o.tbl.schemaOnly: "SCHEMA_ONLY" else: "SCHEMA_AND_DATA"), iv(parentId(o)), bv(o.k == oTrig and o.st.s == "INSTEAD"), Null, sid(o.schema), iv(0), bv(false), bv(false), bv(false), bv(false), bv(false), iv(0), (if o.k == oSeq: iv(o.cur) else: Null), (if o.k == oSeq: iv(o.start) else: Null), (if o.k == oSeq: iv(o.inc) else: Null)]
      if nm in ["objects", "all_objects", "sysobjects"] and o.k == oTable:
        for x in o.tbl.ixs: (if x.pk or x.uq: (var r = result.rows[^1]; r[0] = sv(x.name); r[1] = iv(hid(o.id, x.name)); r[4] = iv(o.id); r[5] = sv(if x.pk: "PK" else: "UQ"); r[6] = sv(if x.pk: "PRIMARY_KEY_CONSTRAINT" else: "UNIQUE_CONSTRAINT"); r[13] = r[5]; result.rows.add r))
    if nm == "all_objects":   # objets système : beaucoup de scripts s'en servent comme générateur de lignes
      for i in 1 .. 2200:
        var r = newSeq[Value](result.cols.len)
        r[0] = sv("sys_objet_" & align($i, 4, '0')); r[1] = iv(-i); r[3] = iv(4); r[4] = iv(0); r[5] = sv("V "); r[6] = sv("VIEW")
        r[7] = iv(0); r[8] = iv(0); r[9] = bv(true); r[10] = bv(false); r[11] = bv(false); r[12] = iv(-i); r[13] = sv("V ")
        for k in [7, 8]: r[k] = dtv(srv.dbs["master"].created)
        for k in [14, 15, 17, 19, 20, 22, 23, 24, 25, 26, 27, 28, 29]: r[k] = iv(0)
        result.rows.add r
  of "columns", "all_columns", "syscolumns", "identity_columns", "computed_columns":
    result = mkRel("object_id i;name n?;column_id i;system_type_id t;user_type_id i;max_length s;precision t;scale t;collation_name n?;is_nullable b;is_ansi_padded b;is_rowguidcol b;is_identity b;is_computed b;is_filestream b;is_replicated b;is_xml_document b;default_object_id i;rule_object_id i;is_sparse b;is_column_set b;generated_always_type t;generated_always_type_desc;is_hidden b;is_masked b;definition x?;is_persisted b;seed_value B?;increment_value B?;last_value B?;id i;encryption_type i?;graph_type i?;xml_collection_id i")
    for o in objs:
      if o.k notin {oTable, oView}: continue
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
          of tDateTime2: 27
          of tTime: 16
          else: t.prec
        let g = if c.gen == "START": 1 elif c.gen == "END": 2 else: 0
        result.rows.add @[iv(o.id), sN(c.name), iv(i + 1), iv(sysTypeId(t.id)), iv(sysTypeId(t.id)), iv(t.maxLen), iv(pr), iv(if t.id == tDateTime: 3 else: t.scale), (if t.id in Strs: sv(srv.cfg.collation) else: Null), bv(c.nullable), bv(true), bv(c.rowGuid), bv(c.identity), bv(c.computed), bv(false), bv(false), bv(false),
          iv(if c.def != nil and not c.computed: hid(o.id, c.defName) else: 0), iv(0), bv(false), bv(false), iv(g), sv(case g
            of 1: "AS_ROW_START"
            of 2: "AS_ROW_END"
            else: "NOT_APPLICABLE"), bv(false), bv(false), (if c.computed: sv("(" & c.def.text & ")") else: Null), bv(c.persisted), (if c.identity: iv(c.seed) else: Null), (if c.identity: iv(c.incr) else: Null), (if c.identity and o.tbl.idUsed: iv(o.tbl.lastId) else: Null), iv(o.id), Null, Null, iv(0)]
  of "types", "systypes":
    result = mkRel("name;system_type_id t;user_type_id i;schema_id i;principal_id i?;max_length s;precision t;scale t;collation_name n?;is_nullable b;is_user_defined b;is_assembly_type b;default_object_id i;rule_object_id i;is_table_type b;xtype t;xusertype i")
    for t in Tid:
      if t in {tNull, tTable, tCursor}: continue
      let q = ty(t, 1)
      result.rows.add @[sv(q.baseName), iv(sysTypeId(t)), iv(sysTypeId(t)), iv(4), Null, iv(if t in {tChar, tVarchar, tBinary, tVarbinary, tNChar, tNVarchar}: 8000 else: q.maxLen), iv(if t == tDec: 38 else: q.prec), iv(if t == tDec: 38 else: q.scale), (if t in Strs: sv(srv.cfg.collation) else: Null), bv(true), bv(false), bv(false), iv(0), iv(0), bv(false), iv(sysTypeId(t)), iv(sysTypeId(t))]
      if t == tNVarchar: (var r = result.rows[^1]; r[0] = sv("sysname"); r[2] = iv(256); r[5] = iv(256); r[9] = bv(false); result.rows.add r)
      if t == tDec: (var r = result.rows[^1]; r[0] = sv("numeric"); r[1] = iv(108); r[2] = iv(108); result.rows.add r)
    for o in db.objs.values: (if o.k == oType: result.rows.add @[sv(o.name), iv(sysTypeId(if o.tbl != nil: tTable else: o.typ.id)), iv(o.id), iv(1), Null, iv(o.typ.maxLen), iv(o.typ.prec), iv(o.typ.scale), Null, bv(true), bv(true), bv(false), iv(0), iv(0), bv(o.tbl != nil), iv(0), iv(o.id)])
  of "indexes", "sysindexes", "index_columns", "partitions", "dm_db_partition_stats", "allocation_units", "dm_db_index_usage_stats", "key_constraints":
    result = case nm
      of "indexes", "sysindexes": mkRel("object_id i;name n?;index_id i;type t;type_desc;is_unique b;data_space_id i;ignore_dup_key b;is_primary_key b;is_unique_constraint b;fill_factor t;is_padded b;is_disabled b;is_hypothetical b;allow_row_locks b;allow_page_locks b;has_filter b;filter_definition x?;is_ignored_in_optimization b")
      of "index_columns": mkRel("object_id i;index_id i;index_column_id i;column_id i;key_ordinal t;partition_ordinal t;is_descending_key b;is_included_column b;column_store_order_ordinal t")
      of "partitions": mkRel("partition_id B;object_id i;index_id i;partition_number i;hobt_id B;rows B;filestream_filegroup_id s;data_compression t;data_compression_desc")
      of "dm_db_partition_stats": mkRel("partition_id B;object_id i;index_id i;partition_number i;in_row_data_page_count B;in_row_used_page_count B;in_row_reserved_page_count B;used_page_count B;reserved_page_count B;row_count B;lob_used_page_count B;row_overflow_used_page_count B")
      of "dm_db_index_usage_stats": mkRel("database_id i;object_id i;index_id i;user_seeks B;user_scans B;user_lookups B;user_updates B")
      of "key_constraints": mkRel("name;object_id i;principal_id i?;schema_id i;parent_object_id i;type c;type_desc;unique_index_id i;is_system_named b")
      else: mkRel("allocation_unit_id B;type t;type_desc;container_id B;data_space_id i;total_pages B;used_pages B;data_pages B")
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
        let td = if x.id == 0: (0, "HEAP") elif x.column: (if x.clustered: (5, "CLUSTERED COLUMNSTORE") else: (6, "NONCLUSTERED COLUMNSTORE")) elif x.hashIx: (7, "NONCLUSTERED HASH") elif x.clustered: (1, "CLUSTERED") else: (2, "NONCLUSTERED")
        case nm
        of "indexes", "sysindexes": result.rows.add @[iv(o.id), sN(x.name), iv(x.id), iv(td[0]), sv(td[1]), bv(x.unique), iv(1), bv(false), bv(x.pk), bv(x.uq), iv(0), bv(false), bv(x.disabled), bv(false), bv(true), bv(true), bv(x.filter != nil), (if x.filter == nil: Null else: sv("(" & x.filter.text & ")")), bv(false)]
        of "index_columns":
          for i, k in x.keys: result.rows.add @[iv(o.id), iv(x.id), iv(i + 1), iv(k.c + 1), iv(i + 1), iv(0), bv(k.desc), bv(false), iv(0)]
          for i, k in x.incl: result.rows.add @[iv(o.id), iv(x.id), iv(x.keys.len + i + 1), iv(k + 1), iv(0), iv(0), bv(false), bv(true), iv(0)]
        of "partitions":
          let c = if x.column: "COLUMNSTORE" elif x.compress != "": x.compress elif x.id <= 1 and t.compress != "": t.compress else: "NONE"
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
      if nm[0] == 'd': (for i, c in o.tbl.cols: (if c.def != nil and not c.computed: result.rows.add @[sv(c.defName), iv(hid(o.id, c.defName)), Null, sid(o.schema), iv(o.id), sv("D "), sv("DEFAULT_CONSTRAINT"), dtv(o.created), dtv(o.modified), iv(i + 1), sv("(" & c.def.text & ")"), bv(false), bv(false), bv(false)]))
      else: (for c in o.tbl.checks: result.rows.add @[sv(c.name), iv(hid(o.id, c.name)), Null, sid(o.schema), iv(o.id), sv("C "), sv("CHECK_CONSTRAINT"), dtv(o.created), dtv(o.modified), iv(0), sv("(" & c.e.text & ")"), bv(false), bv(c.disabled), bv(false)])
  of "sql_modules", "all_sql_modules", "syscomments":
    result = mkRel("object_id i;definition x?;uses_ansi_nulls b;uses_quoted_identifier b;is_schema_bound b;execute_as_principal_id i?;id i;text x?")
    for o in objs: (if o.text != "": result.rows.add @[iv(o.id), sv(o.text), bv(true), bv(true), bv(false), Null, iv(o.id), sv(o.text)])
  of "parameters", "all_parameters":
    result = mkRel("object_id i;name;parameter_id i;system_type_id t;user_type_id i;max_length s;precision t;scale t;is_output b;is_cursor_ref b;has_default_value b;is_readonly b;is_nullable b;default_value n?")
    for o in objs:
      if o.k notin {oProc, oFunc}: continue
      if o.k == oFunc and o.st.s == "FN": (let t = o.st.ret; result.rows.add @[iv(o.id), sv(""), iv(0), iv(sysTypeId(t.id)), iv(sysTypeId(t.id)), iv(t.maxLen), iv(t.prec), iv(t.scale), bv(true), bv(false), bv(false), bv(false), bv(true), Null])
      for i, p in o.st.params: result.rows.add @[iv(o.id), sv(p.name), iv(i + 1), iv(sysTypeId(p.typ.id)), iv(sysTypeId(p.typ.id)), iv(p.typ.maxLen), iv(p.typ.prec), iv(p.typ.scale), bv(p.output), bv(false), bv(p.def != nil), bv(p.readonly), bv(true), Null]
  of "partition_functions", "partition_schemes", "partition_range_values":
    result = if nm == "partition_range_values": mkRel("function_id i;boundary_id i;parameter_id i;value n?") else: mkRel("name;function_id i;data_space_id i;type c;type_desc;fanout i;boundary_value_on_right b;create_date d;modify_date d")
    for o in db.objs.values:
      if nm == "partition_range_values" and o.k == oPF: (for i, b in o.bounds: result.rows.add @[iv(o.id), iv(i + 1), iv(1), sv(toStr(b, o.typ, (if b.kind == vDT: 121 else: 0)))])
      elif nm == "partition_functions" and o.k == oPF: result.rows.add @[sv(o.name), iv(o.id), iv(0), sv("R "), sv("RANGE"), iv(o.bounds.len + 1), bv(o.right), dtv(o.created), dtv(o.modified)]
      elif nm == "partition_schemes" and o.k == oPS: (let pf = db.objs.getOrDefault("$pf." & lc(o.pf)); result.rows.add @[sv(o.name), iv(if pf != nil: pf.id else: 0), iv(o.id), sv("PS"), sv("PARTITION_SCHEME"), iv(0), bv(false), dtv(o.created), dtv(o.modified)])
  of "dm_exec_sessions", "sysprocesses", "dm_exec_requests", "dm_exec_connections":
    result = mkRel("session_id i;spid i;login_time d;host_name n?;program_name n?;login_name;loginame;status;database_id i;dbid i;open_transaction_count i;is_user_process b;blocking_session_id i;blocked i;command n?;client_net_address n?;auth_scheme;net_transport;encrypt_option;transaction_isolation_level s;language n?")
    for x in sessions: result.rows.add @[iv(x.id), iv(x.id), dtv(roundDatetime(x.login)), sv(x.host), sv(x.app), sv(x.user), sv(x.user), sv(x.status), iv(x.db.id), iv(x.db.id), iv(x.tran), bv(true), iv(srv.waits.getOrDefault(x.id, 0)), iv(srv.waits.getOrDefault(x.id, 0)), sv(short(x.lastSql, 60)), sv("127.0.0.1"), sv("SQL"), sv("TCP"), sv("FALSE"), iv(max(1, 1 + ["READ UNCOMMITTED", "READ COMMITTED", "REPEATABLE READ", "SERIALIZABLE", "SNAPSHOT"].find(x.isolation))), sv(x.lang)]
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
    result = mkRel("cpu_count i;physical_memory_kb B;sqlserver_start_time d;committed_kb B;max_workers_count i;scheduler_count i")
    result.rows.add @[iv(cpuCount()), iv(0), dtv(roundDatetime(srv.started)), iv(pool.used div 1024), iv(512), iv(coeursMax)]
  of "dm_os_workers":
    ## fils auxiliaires, créés au premier besoin
    result = mkRel("worker_id i;scheduler_id i;state")
    let e = etat()
    for i in 1 .. e.fils: result.rows.add @[iv(i), iv(i mod coeursMax), sv("AVAILABLE")]
  of "dm_os_schedulers":
    result = mkRel("scheduler_id i;cpu_id i;status;is_online b;current_workers_count i;active_workers_count i;work_queue_count B")
    let e = etat()
    for i in 0 ..< coeursMax: result.rows.add @[iv(i), iv(i), sv("VISIBLE ONLINE"), bv(true), iv(if i == 0: sessions.len else: int(i <= e.fils)), iv(int(i < e.actifs)), iv(if i == 0: e.attente else: 0)]
  of "configurations":
    result = mkRel("configuration_id i;name;value i;minimum i;maximum i;value_in_use i;description;is_dynamic b;is_advanced b")
    result.rows.add @[iv(1544), sv("max server memory (MB)"), iv(if srv.cfg.bufferMb > 0: srv.cfg.bufferMb else: 2147483647), iv(128), iv(2147483647), iv(if srv.cfg.bufferMb > 0: srv.cfg.bufferMb else: 2147483647), sv("Maximum size of server memory (MB)"), bv(true), bv(true)]
    result.rows.add @[iv(1539), sv("max degree of parallelism"), iv(coeursMax), iv(0), iv(32767), iv(coeursMax), sv("maximum degree of parallelism"), bv(true), bv(true)]
  of "database_principals", "server_principals", "sysusers", "syslogins":
    result = mkRel("name;principal_id i;sid v?;type c;type_desc;default_schema_name n?;create_date d;is_fixed_role b;is_disabled b;uid i")
    result.rows.add @[sv(if nm == "server_principals": srv.cfg.user else: "dbo"), iv(1), binv("\x01"), sv("S "), sv("SQL_USER"), sv("dbo"), dtv(db.created), bv(false), bv(false), iv(1)]
  of "database_files", "master_files", "filegroups", "data_spaces":
    result = mkRel("database_id i;file_id i;type t;type_desc;name;physical_name;size i;max_size i;growth i;state_desc;data_space_id i;is_default b")
    result.rows.add @[iv(db.id), iv(1), iv(0), sv("ROWS"), sv(if nm in ["filegroups", "data_spaces"]: "PRIMARY" else: db.name), sv(srv.cfg.dir / "journal.wal"), iv(1024), iv(-1), iv(8192), sv("ONLINE"), iv(1), bv(true)]
  of "extended_properties", "synonyms", "assemblies", "sql_expression_dependencies", "xml_schema_collections", "stats", "fulltext_indexes", "server_triggers", "trigger_events", "periods", "credentials", "symmetric_keys", "certificates", "database_role_members", "database_permissions", "table_types", "messages", "column_master_keys", "external_tables", "external_data_sources", "database_scoped_configurations", "plan_guides", "numbered_procedures":
    result = mkRel("name;object_id i;schema_id i;type c;type_desc;major_id i;minor_id i;class t;value n?;parent_id i;stats_id i;user_type_id i;type_table_object_id i;base_object_name n?;principal_id i;referenced_id i?;referencing_id i;value_in_use n?;is_enabled b;message_id i;language_id s;text n?")
  else: return nil

# ---- procédures système ----
proc treeRel*(s: Sess, root: StatNode): Rel
proc adviceRel*(s: Sess, root: StatNode): Rel
proc sysProc(s: Sess, nm: string, args: seq[Arg]): int =
  proc a(i: int, n = ""): string =
    for x in args: (if x.name == n and n != "": return toStr(x.v, x.t))
    if i < args.len and args[i].name == "": toStr(args[i].v, args[i].t) else: ""
  proc q(sql: string) = s.sendRel(s.execSelect(parseBatch(sql)[0].sel, nil, newCtx(s)))
  proc e(x: string): string = "'" & x.replace("'", "''") & "'"
  case nm
  of "sp_rename":
    var p = initParser(a(0, "@objname"))
    let o = p.qname
    let nw = a(1, "@newname")
    let ty0 = a(2, "@objtype").toUpperAscii
    s.atomic:
      if ty0 == "COLUMN" or (ty0 == "" and o.len >= 2 and s.findTbl(o) == nil and s.findTbl(o[0 ..< ^1]) != nil):
        let t = s.findTbl(o[0 ..< ^1])
        if t == nil or t.colIdx(o[^1]) < 0: raise err(15248, "Either the parameter @objname is ambiguous or the claimed @objtype (COLUMN) is wrong.", 11)
        s.snap(t); t.cols[t.colIdx(o[^1])].name = nw
        s.logTable(s.db, s.findObj(o[0 ..< ^1]))
      elif ty0 == "INDEX":
        let t = s.findTbl(o[0 ..< ^1])
        for x in t.ixs: (if ciEq(x.name, o[^1]): x.name = nw)
        s.logTable(s.db, s.findObj(o[0 ..< ^1]))
      else:
        let ob = s.findObj(o)
        if ob == nil: raise err(15225, "No item by the name of '" & o.join(".") & "' could be found in the current database '" & s.db.name & "', given that @itemtype was input as '(null)'.", 11)
        if okey(ob.schema, nw) in s.db.objs: raise err(15335, "Error: The new name '" & nw & "' is already in use as a OBJECT name and would cause a duplicate that is not permitted.", 11)
        s.delObj(s.db, okey(ob.schema, ob.name))
        let old = ob.name
        ob.name = nw; (if ob.tbl != nil: ob.tbl.name = nw)
        s.undo.add Undo(k: uProc, p: proc() = (ob.name = old; (if ob.tbl != nil: ob.tbl.name = old)))
        s.addObj(s.db, ob)
        if ob.k == oTable: s.logTable(s.db, ob, true)
    s.sink.info(15477, 1, 0, "Caution: Changing any part of an object name could break scripts and stored procedures.", 1, "sp_rename")
    return 0
  of "sp_helptext":
    var p = initParser(a(0, "@objname"))
    let o = s.findObj(p.qname)
    if o == nil: raise err(15009, "The object '" & a(0, "@objname") & "' does not exist in database '" & s.db.name & "' or is invalid for this operation.")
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
  of "sp_tables", "sp_tables_ex": q("select TABLE_CATALOG as TABLE_QUALIFIER, TABLE_SCHEMA as TABLE_OWNER, TABLE_NAME, iif(TABLE_TYPE = 'VIEW', 'VIEW', 'TABLE') as TABLE_TYPE, cast(null as varchar(254)) as REMARKS from INFORMATION_SCHEMA.TABLES" & (if a(0, "@table_name") != "": " where TABLE_NAME like " & e(a(0, "@table_name")) else: "") & " order by 4, 1, 2, 3"); return 0
  of "sp_columns", "sp_columns_100": q("select TABLE_CATALOG as TABLE_QUALIFIER, TABLE_SCHEMA as TABLE_OWNER, TABLE_NAME, COLUMN_NAME, cast(0 as smallint) as DATA_TYPE, DATA_TYPE as TYPE_NAME, isnull(CHARACTER_MAXIMUM_LENGTH, NUMERIC_PRECISION) as PRECISION, CHARACTER_OCTET_LENGTH as LENGTH, cast(NUMERIC_SCALE as smallint) as SCALE, cast(10 as smallint) as RADIX, cast(iif(IS_NULLABLE = 'YES', 1, 0) as smallint) as NULLABLE, cast(null as varchar(254)) as REMARKS, COLUMN_DEFAULT as COLUMN_DEF, ORDINAL_POSITION, IS_NULLABLE from INFORMATION_SCHEMA.COLUMNS where TABLE_NAME = " & e(a(0, "@table_name")) & " order by ORDINAL_POSITION"); return 0
  of "sp_pkeys": q("select TABLE_CATALOG as TABLE_QUALIFIER, TABLE_SCHEMA as TABLE_OWNER, TABLE_NAME, COLUMN_NAME, cast(ORDINAL_POSITION as smallint) as KEY_SEQ, CONSTRAINT_NAME as PK_NAME from INFORMATION_SCHEMA.KEY_COLUMN_USAGE where TABLE_NAME = " & e(a(0, "@table_name"))); return 0
  of "sp_who", "sp_who2": q("select session_id as spid, status, login_name as loginame, host_name as hostname, blocking_session_id as blk, db_name(database_id) as dbname, command as cmd from sys.dm_exec_sessions"); return 0
  of "sp_spaceused":
    if a(0, "@objname") == "": q("select db_name() as database_name, '0 MB' as database_size, '0 MB' as [unallocated space]"); return 0
    var p = initParser(a(0, "@objname"))
    let t = s.findTbl(p.qname)
    if t == nil: raise err(15009, "The object '" & a(0, "@objname") & "' does not exist in database '" & s.db.name & "' or is invalid for this operation.")
    checkpoint()
    var b, x = 0'i64
    for c in t.data: b += c.diskBytes
    for i in t.ixs: (if i.tree != nil: x += (i.tree.nodes.len - i.tree.free.len) * PageSize)
    proc kb(n: int64): Value = sv($((n + PageSize - 1) div PageSize * 8) & " KB")
    let r = mkRel("name;rows;reserved;data;index_size;unused")
    r.rows.add @[sv(t.name), sv($t.live), kb(b + x), kb(b), kb(x), sv("0 KB")]
    s.sendRel(r); return 0
  of "sp_getapplock", "sp_releaseapplock", "sp_configure", "sp_updatestats", "sp_recompile", "sp_dboption", "sp_addextendedproperty", "sp_updateextendedproperty", "sp_dropextendedproperty", "sp_refreshview", "sp_set_session_context", "sp_changedbowner", "sp_addrolemember", "sp_grantdbaccess", "sp_fulltext_database", "sp_reset_connection", "sp_tableoption", "sp_autostats", "sp_estimate_data_compression_savings", "sp_settriggerorder":
    if nm notin ["sp_reset_connection"]: s.sink.info(50000, 1, 0, nm & " : acceptée sans effet.", 1, "")
    return 0
  of "sp_describe_first_result_set":
    let cs = (let l = parseBatch(a(0, "@tsql")); var rr: seq[RCol]; (for x in l: (if x.k == sSelect and x.sel.into.len == 0: (rr = s.describe(x.sel, nil); break))); rr)
    let r = mkRel("is_hidden b;column_ordinal i;name n?;is_nullable b;system_type_id i;system_type_name;max_length s;precision t;scale t;collation_name n?;user_type_id i?;is_identity_column b?;is_part_of_unique_key b?;is_updateable b?;is_computed_column b?;ordinal_in_order_by_list s?;order_by_is_descending s?;order_by_list_length s?;tds_type_id i;tds_length i")
    for i, c in cs: r.rows.add @[bv(false), iv(i + 1), sN(c.name), bv(c.nullable), iv(sysTypeId(c.typ.id)), sv(c.typ.typeName), iv(c.typ.maxLen), iv(c.typ.prec), iv(c.typ.scale), Null, Null, bv(c.ident), Null, bv(false), bv(false), Null, Null, Null, iv(0), iv(0)]
    s.sendRel(r); return 0
  of "xp_msver", "sp_server_info":
    let r = mkRel("Index s;Name;Internal_Value i?;Character_Value n?")
    r.rows = @[@[iv(1), sv("ProductName"), Null, sv("sonaliwan SQL Server")], @[iv(2), sv("ProductVersion"), iv(983040), sv(srv.cfg.version)]]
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
        if x.tree == nil: r.rows.add @[sv(t.fullName), sv(x.name), sv(if x.column: "columnstore (segments des colonnes)" elif x.hashIx: "hachage en mémoire" else: "à construire"), iv(t.live), Null, iv(0), fv(0.0), iv(100)]
        else:
          var ld = 0
          let k = x.tree.nodes.len - x.tree.free.len
          for q in x.tree.nodes: (if q.loaded: inc ld)
          r.rows.add @[sv(t.fullName), sv(x.name), sv("B+tree"), iv(x.tree.count), iv(x.tree.height), iv(k), fv(k.float * PageSize / max(1, t.live).float), iv(ld * 100 div max(1, k))]
    s.sendRel(r); return 0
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
  try: s.vueCatalogue(schema, name)
  finally: repartir()
