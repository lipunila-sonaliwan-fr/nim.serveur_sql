# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- déclencheurs DDL : CREATE TRIGGER … ON DATABASE | ON ALL SERVER ----
# Un déclencheur DDL se range parmi les objets de sa base (de master s'il vaut pour tout le serveur), sous un schéma réservé.
const
  DdlBase = "$ddl"
  DdlServeur = "$ddls"
type Evt = object
  ev, genre, schema, nom: string       ## CREATE_TABLE, TABLE, dbo, Client
  cible, genreCible: string            ## index, déclencheur : table visée
  neufNom: string                      ## sp_rename
  db: Db
const GroupesDdl = {
  "DDL_TABLE_EVENTS": "CREATE_TABLE ALTER_TABLE DROP_TABLE",
  "DDL_VIEW_EVENTS": "CREATE_VIEW ALTER_VIEW DROP_VIEW",
  "DDL_INDEX_EVENTS": "CREATE_INDEX ALTER_INDEX DROP_INDEX CREATE_FULLTEXT_INDEX",
  "DDL_TABLE_VIEW_EVENTS": "DDL_TABLE_EVENTS DDL_VIEW_EVENTS DDL_INDEX_EVENTS",
  "DDL_SYNONYM_EVENTS": "CREATE_SYNONYM DROP_SYNONYM",
  "DDL_FUNCTION_EVENTS": "CREATE_FUNCTION ALTER_FUNCTION DROP_FUNCTION",
  "DDL_PROCEDURE_EVENTS": "CREATE_PROCEDURE ALTER_PROCEDURE DROP_PROCEDURE",
  "DDL_TRIGGER_EVENTS": "CREATE_TRIGGER ALTER_TRIGGER DROP_TRIGGER",
  "DDL_TYPE_EVENTS": "CREATE_TYPE DROP_TYPE",
  "DDL_SCHEMA_EVENTS": "CREATE_SCHEMA DROP_SCHEMA",
  "DDL_SEQUENCE_EVENTS": "CREATE_SEQUENCE ALTER_SEQUENCE DROP_SEQUENCE",
  "DDL_PARTITION_FUNCTION_EVENTS": "CREATE_PARTITION_FUNCTION ALTER_PARTITION_FUNCTION DROP_PARTITION_FUNCTION",
  "DDL_PARTITION_SCHEME_EVENTS": "CREATE_PARTITION_SCHEME DROP_PARTITION_SCHEME",
  "DDL_PARTITION_EVENTS": "DDL_PARTITION_FUNCTION_EVENTS DDL_PARTITION_SCHEME_EVENTS",
  "DDL_XML_SCHEMA_COLLECTION_EVENTS": "CREATE_XML_SCHEMA_COLLECTION ALTER_XML_SCHEMA_COLLECTION DROP_XML_SCHEMA_COLLECTION",
  "DDL_USER_EVENTS": "CREATE_USER ALTER_USER DROP_USER",
  "DDL_ROLE_EVENTS": "CREATE_ROLE ALTER_ROLE DROP_ROLE",
  "DDL_GDR_DATABASE_EVENTS": "GRANT_DATABASE DENY_DATABASE REVOKE_DATABASE",
  "DDL_DATABASE_SECURITY_EVENTS": "DDL_USER_EVENTS DDL_ROLE_EVENTS DDL_GDR_DATABASE_EVENTS",
  "DDL_DATABASE_LEVEL_EVENTS": "RENAME DDL_XML_SCHEMA_COLLECTION_EVENTS DDL_TABLE_VIEW_EVENTS DDL_SYNONYM_EVENTS DDL_FUNCTION_EVENTS DDL_PROCEDURE_EVENTS DDL_TRIGGER_EVENTS DDL_TYPE_EVENTS DDL_SCHEMA_EVENTS DDL_SEQUENCE_EVENTS DDL_PARTITION_EVENTS DDL_DATABASE_SECURITY_EVENTS",
  "DDL_DATABASE_EVENTS": "CREATE_DATABASE ALTER_DATABASE DROP_DATABASE",
  "DDL_LOGIN_EVENTS": "CREATE_LOGIN ALTER_LOGIN DROP_LOGIN",
  "DDL_GDR_SERVER_EVENTS": "GRANT_SERVER DENY_SERVER REVOKE_SERVER",
  "DDL_SERVER_SECURITY_EVENTS": "DDL_LOGIN_EVENTS DDL_GDR_SERVER_EVENTS",
  "DDL_SERVER_LEVEL_EVENTS": "DDL_DATABASE_EVENTS DDL_SERVER_SECURITY_EVENTS",
  "DDL_EVENTS": "DDL_SERVER_LEVEL_EVENTS DDL_DATABASE_LEVEL_EVENTS"}.toTable
proc evenementsDe(l: seq[string]): seq[string] =
  ## groupes remplacés par leurs événements
  for x in l:
    if x in GroupesDdl: result.add evenementsDe(GroupesDdl[x].split(' ')) elif x notin result: result.add x
let EvtsServeur = evenementsDe(@["DDL_SERVER_LEVEL_EVENTS"])
let EvtsConnus = evenementsDe(@["DDL_EVENTS"])
var nbDdl: int                 ## déclencheurs DDL du serveur ; -1 : à recompter
nbDdl = -1
proc estDdl(o: Obj): bool = o.k == oTrig and o.schema in [DdlBase, DdlServeur]
proc declencheursDdl(d: Db, ev: string): seq[Obj] =
  ## ceux de la base, puis ceux du serveur
  if d != nil and ev notin EvtsServeur: (for o in d.objs.values: (if o.schema == DdlBase and not o.disabled and ev in evenementsDe(o.st.cols): result.add o))
  for o in srv.dbs["master"].objs.values: (if o.schema == DdlServeur and not o.disabled and ev in evenementsDe(o.st.cols): result.add o)

proc creerDdl(s: Sess, st: Stmt) =
  let serveur = st.s2 == "SERVER"
  if serveur and not s.estSysadmin: s.interdit
  let d = (if serveur: srv.dbs["master"] else: s.db)
  if not serveur and not s.estSysadmin and not s.aBase("CONTROL", d): raise err(1088, "Cannot find the object \"DATABASE\" because it does not exist or you do not have permissions.")
  if st.name.len > 1: raise err(1094, "Cannot specify a schema name as a prefix to the trigger name for database and server level triggers.", 15)
  if st.s == "INSTEAD": raise err(1098, "INSTEAD OF n'existe pas pour un déclencheur DDL.", 15)
  for x in st.cols:
    if x == "LOGON":
      if not serveur or st.cols.len > 1: raise err(1098, "The specified event type(s) is/are not valid on the specified target object. (LOGON : ON ALL SERVER, seul)", 15)
      continue
    if x notin GroupesDdl and x notin EvtsConnus: raise err(1084, "'" & x & "' is an invalid event type.", 15)
    if not serveur and evenementsDe(@[x]).anyIt(it in EvtsServeur): raise err(1098, "The specified event type(s) is/are not valid on the specified target object.", 15)
  let sch = (if serveur: DdlServeur else: DdlBase)
  let old = d.objs.getOrDefault(okey(sch, st.name[0]))
  if old != nil and not (st.orAlter or st.alter): raise err(2714, "There is already an object named '" & st.name[0] & "' in the database.", 16, 2)
  if old == nil and st.alter: raise err(208, "Invalid object name '" & st.name[0] & "'.", 16, 6)
  let o = Obj(id: (if old != nil: old.id else: newId()), k: oTrig, schema: sch, name: st.name[0], created: (if old != nil: old.created else: nowTicks()), modified: nowTicks(), st: st, text: st.src[].strip(leading = false))
  if st.alter:
    let i = o.text.toUpperAscii.find("ALTER", st.pos)
    o.text = o.text[0 ..< i] & "CREATE" & o.text[i + 5 .. ^1]
  s.addObj(d, o)
  nbDdl = -1
  s.undo.add Undo(k: uProc, p: proc() = nbDdl = -1)
proc trouverDdl(s: Sess, nom, portee: string): tuple[d: Db, k: string] =
  result.d = (if portee == "SERVER": srv.dbs["master"] else: s.db)
  result.k = okey((if portee == "SERVER": DdlServeur else: DdlBase), nom)
  if portee == "SERVER" and not s.estSysadmin: s.interdit
  if not s.estSysadmin and not s.aBase("CONTROL", result.d): s.interdit
proc etatDdl(s: Sess, st: Stmt) =
  ## ENABLE | DISABLE TRIGGER { nom | ALL } ON DATABASE | ALL SERVER
  let sch = (if st.s2 == "SERVER": DdlServeur else: DdlBase)
  let (d, k) = s.trouverDdl(st.name[^1], st.s2)
  var n = 0
  for kk, o in d.objs:
    if o.schema == sch and (kk == k or st.name[0] == "ALL"):
      let (p, av) = (o, o.disabled)
      s.undo.add Undo(k: uProc, p: proc() = p.disabled = av)
      o.disabled = not st.flag
      s.wal.wObj(d, o); inc n
  if n == 0 and st.name[0] != "ALL": raise err(4902, "Cannot find the object \"" & st.name[^1] & "\" because it does not exist or you do not have permissions.")
proc supprimerDdl(s: Sess, st: Stmt) =
  for nm in st.names:
    let (d, k) = s.trouverDdl(nm[^1], st.s2)
    if k notin d.objs: (if st.flag: continue else: raise err(3701, "Cannot drop the trigger '" & nm[^1] & "', because it does not exist or you do not have permission.", 11, 5))
    s.delObj(d, k)
  nbDdl = -1
  s.undo.add Undo(k: uProc, p: proc() = nbDdl = -1)

proc evtsDe(s: Sess, st: Stmt): seq[Evt] =
  ## ce que l'instruction va faire ; à appeler avant de l'exécuter
  proc prive(n: seq[string]): bool = n.len > 0 and n[^1].startsWith("#")
  proc genreObj(o: Obj): string =
    case o.k
    of oTable: "TABLE"
    of oView: "VIEW"
    of oProc: "PROCEDURE"
    of oFunc: "FUNCTION"
    of oTrig: "TRIGGER"
    of oSeq: "SEQUENCE"
    of oSyn: "SYNONYM"
    else: "OBJECT"
  proc sur(verbe, genre: string, nm: seq[string]): Evt =
    let r = s.resolveBrut(nm)
    Evt(ev: verbe & "_" & genre, genre: genre, schema: (if r.schema == "": (let o = s.findObjBrut(nm); if o != nil: o.schema else: s.schemaDefaut(r.db)) else: r.schema), nom: r.name, db: r.db)
  proc module(genre: string): Evt = sur((if st.alter or st.orAlter and s.findObjBrut(st.name) != nil: "ALTER" else: "CREATE"), genre, st.name)
  proc surTable(e: var Evt, nm: seq[string]) =
    let o = s.findObjBrut(nm)
    if o != nil: (e.cible = o.name; e.genreCible = genreObj(o); e.schema = o.schema; e.db = s.resolveBrut(nm).db)
  case st.k
  of sCreateTable: (if not prive(st.name): result.add sur("CREATE", "TABLE", st.name))
  of sSelect: (if st.sel != nil and st.sel.into.len > 0 and not prive(st.sel.into): result.add sur("CREATE", "TABLE", st.sel.into))
  of sAlterTable: (if not prive(st.name): result.add sur("ALTER", "TABLE", st.name))
  of sCreateView: result.add module("VIEW")
  of sCreateProc: (if not prive(st.name): result.add module("PROCEDURE"))
  of sCreateFunc: result.add module("FUNCTION")
  of sCreateSeq: result.add sur((if st.alter: "ALTER" else: "CREATE"), "SEQUENCE", st.name)
  of sXsd: (let r = s.resolveBrut(st.name); result.add Evt(ev: st.s & "_XML_SCHEMA_COLLECTION", genre: "XML SCHEMA COLLECTION", schema: (if r.schema == "": s.schemaDefaut(r.db) else: r.schema), nom: r.name, db: r.db))
  of sCreateSyn: result.add sur("CREATE", "SYNONYM", st.name)
  of sCreateType: result.add sur("CREATE", "TYPE", st.name)
  of sCreateTrig:
    if st.s2 != "":
      let d = (if st.s2 == "SERVER": srv.dbs["master"] else: s.db)
      let k = okey((if st.s2 == "SERVER": DdlServeur else: DdlBase), st.name[^1])
      result.add Evt(ev: (if k in d.objs: "ALTER" else: "CREATE") & "_TRIGGER", genre: "TRIGGER", nom: st.name[^1], db: s.db)
    else:
      var e = module("TRIGGER")
      e.surTable(st.names[0]); result.add e
  of sCreateIndex, sAlterIndex, sFulltext:
    if not prive(st.name):
      var e = Evt(ev: (if st.k == sCreateIndex: "CREATE_INDEX" elif st.k == sAlterIndex: "ALTER_INDEX" else: "CREATE_FULLTEXT_INDEX"), genre: "INDEX", nom: (if st.k == sCreateIndex: st.con.name elif st.k == sAlterIndex: st.s else: ""), db: s.db)
      e.surTable(st.name); result.add e
  of sLucene:
    var e = Evt(ev: st.s & "_INDEX", genre: "INDEX", nom: st.name[^1], db: s.db)
    e.surTable(st.names[0]); result.add e
  of sCreateSchema: result.add Evt(ev: "CREATE_SCHEMA", genre: "SCHEMA", schema: st.name[0], nom: st.name[0], db: s.db)
  of sPartFunc: result.add Evt(ev: (if st.alter: "ALTER" else: "CREATE") & "_PARTITION_FUNCTION", genre: "PARTITION FUNCTION", nom: st.name[^1], db: s.db)
  of sPartScheme: result.add Evt(ev: "CREATE_PARTITION_SCHEME", genre: "PARTITION SCHEME", nom: st.name[^1], db: s.db)
  of sCreateDb: result.add Evt(ev: "CREATE_DATABASE", genre: "DATABASE", nom: st.name[0])
  of sAlterDb: result.add Evt(ev: "ALTER_DATABASE", genre: "DATABASE", nom: (if st.name[0] == "" or st.name[0].ciEq("CURRENT"): s.db.name else: st.name[0]))
  of sDroit:
    if st.s in ["GRANT", "DENY", "REVOKE"]:
      let srvPerm = st.name.len == 0 and st.cols.anyIt("SERVER" in it or "ANY LOGIN" in it or "ANY DATABASE" in it or "CONNECT SQL" in it or "BULK" in it) or st.s2 == "LOGIN"
      result.add Evt(ev: st.s & (if srvPerm: "_SERVER" else: "_DATABASE"), genre: "", nom: (if st.name.len > 0: st.name[^1] else: ""), db: s.db)
    elif st.s.split(' ')[0] in ["CREATE", "ALTER", "DROP"] and st.s.split(' ')[^1] in ["LOGIN", "USER", "ROLE"] and "SERVER" notin st.s:
      let g = st.s.split(' ')[^1]
      result.add Evt(ev: st.s.replace(" ", "_"), genre: (if g == "USER": "SQL USER" else: g), nom: st.name[^1], db: (if g == "LOGIN": nil else: s.db))
  of sDrop:
    for nm in st.names:
      if prive(nm) or nm[0].startsWith("#"): continue
      case st.s
      of "INDEX":
        var e = Evt(ev: "DROP_INDEX", genre: "INDEX", nom: nm[0], db: s.db)
        if nm.len > 1: e.surTable(nm[1 .. ^1])
        if e.cible != "": result.add e
      of "DATABASE": (if findDb(nm[0]) != nil: result.add Evt(ev: "DROP_DATABASE", genre: "DATABASE", nom: nm[0]))
      of "SCHEMA": result.add Evt(ev: "DROP_SCHEMA", genre: "SCHEMA", schema: nm[0], nom: nm[0], db: s.db)
      of "TYPE", "PARTITION FUNCTION", "PARTITION SCHEME": result.add Evt(ev: "DROP_" & st.s.replace(" ", "_"), genre: st.s, nom: nm[^1], db: s.db)
      of "TRIGGER":
        if st.s2 != "": result.add Evt(ev: "DROP_TRIGGER", genre: "TRIGGER", nom: nm[^1], db: s.db)
        elif s.findObjBrut(nm) != nil:
          var e = sur("DROP", "TRIGGER", nm)
          let p = e.db.objs.getOrDefault(s.findObjBrut(nm).parent)
          if p != nil: (e.cible = p.name; e.genreCible = genreObj(p))
          result.add e
      else: (if s.findObjBrut(nm) != nil: result.add sur("DROP", (if st.s == "PROC": "PROCEDURE" else: st.s), nm))
  else: discard

proc xmlEvt(s: Sess, e: Evt, commande: string): string =
  ## ce que rend EVENTDATA()
  template b(n, v: string) = result.add "<" & n & ">" & xesc(v) & "</" & n & ">"
  result = "<EVENT_INSTANCE>"
  b "EventType", e.ev
  b "PostTime", dtStyle(nowTicks(), tDateTime, 3, 126, 0)
  b "SPID", $s.id
  b "ServerName", srv.cfg.serverName
  b "LoginName", s.nomCompte
  if e.ev == "LOGON":
    let c = compteDe(s.user)
    b "LoginType", "SQL Login"
    b "SID", base64.encode(if c == nil: "\1" else: sidDe(c))
    b "ClientHost", (if s.adresse in ["127.0.0.1", "::1", ""]: "<local machine>" else: s.adresse)
    b "IsPooled", "0"
    result.add "</EVENT_INSTANCE>"
    return
  if e.db != nil:
    b "UserName", s.nomUtil(e.db)
    b "DatabaseName", e.db.name
  elif e.genre == "DATABASE": b "DatabaseName", e.nom
  if e.schema != "": b "SchemaName", e.schema
  if e.genre != "DATABASE": b "ObjectName", e.nom
  if e.genre != "": b "ObjectType", e.genre
  if e.cible != "": (b("TargetObjectName", e.cible); b("TargetObjectType", e.genreCible))
  if e.neufNom != "": b "NewObjectName", e.neufNom
  result.add "<TSQLCommand><SetOptions ANSI_NULLS=\"ON\" ANSI_NULL_DEFAULT=\"ON\" ANSI_PADDING=\"ON\" QUOTED_IDENTIFIER=\"ON\" ENCRYPTED=\"" & (if commande == "": "TRUE" else: "FALSE") & "\"/>"
  b "CommandText", (if commande == "": "--ENCRYPTED--" else: commande)
  result.add "</TSQLCommand></EVENT_INSTANCE>"
proc tirerDdl(s: Sess, l: seq[Evt], commande: string) =
  for e in l:
    for o in declencheursDdl(e.db, e.ev):
      if s.nest >= 32: raise err(217, "Maximum stored procedure, function, trigger, or view nesting level exceeded (limit 32).")
      let fr = s.frame
      let (db0, rc) = (s.db, s.rowcount)
      s.frame = Frame(vars: initTable[string, VarBox](), obj: o, procName: o.name, parent: fr, trig: true, identity: Null, ret: Null, caller: fr, evenement: s.xmlEvt(e, commande))
      inc s.nest; inc s.inExpr
      let xa = s.xabort
      s.xabort = true
      try:
        s.db = (if o.schema == DdlServeur: srv.dbs["master"] elif e.db != nil: e.db else: s.db)
        s.stat("trig" & o.name, "Déclencheur DDL", o.name):
          s.enTantQue(o):
            s.hoist(o.st.body)
            discard s.runBody(o.st.body)
        if s.tran == 0: raise err(3609, "The transaction ended in the trigger. The batch has been aborted.")
      except SqlErr as e:
        (if s.xabort: e.abat = true)
        raise e
      finally: s.xabort = xa; s.frame = fr; s.db = db0; dec s.nest; dec s.inExpr
      s.rowcount = rc
proc avecDdl(s: Sess, l: seq[Evt], commande: string, agir: proc()) =
  ## exécute une définition puis ses déclencheurs : un ROLLBACK ou une erreur dans l'un d'eux annule tout
  let seul = l.allIt(it.genre == "DATABASE")          # CREATE et DROP DATABASE ne s'annulent pas
  if seul: agir()
  let ouverte = s.tran == 0
  if ouverte: s.beginTran
  let (u0, w0) = (s.undo.len, s.walPos)
  try:
    if not seul: agir()
    s.tirerDdl(l, commande)
  except CatchableError as e:
    if s.tran > 0:
      if ouverte: s.rollbackAll
      elif s.undo.len >= u0: (s.undoTo(u0); s.walCoupe(w0))
    nbDdl = -1
    raise e
  if ouverte and s.tran > 0: s.commitAll

proc guarded*(s: Sess, body: proc()): bool
type SinkJournal = ref object of Sink     ## ce que dit un déclencheur LOGON va dans le journal du serveur : le client n'est pas encore entré
method info*(k: SinkJournal, num, state, sev: int, msg: string, line: int, prc: string) = stderr.writeLine "Déclencheur LOGON ", prc, " : ", msg
proc tirerLogon*(s: Sess): bool =
  ## faux : un déclencheur a annulé la connexion, par ROLLBACK ou par une erreur
  if not srv.cfg.logon or declencheursDdl(nil, "LOGON").len == 0: return true
  let (sortie, db0) = (s.sink, s.db)
  s.sink = SinkJournal()
  exclusif:
    try:
      result = s.guarded(proc() =
        s.beginTran
        s.tirerDdl(@[Evt(ev: "LOGON")], "")
        s.commitAll)
    finally:
      if s.tran > 0: s.rollbackAll
      s.sink = sortie; s.db = db0
      s.nest = 0; s.inExpr = 0
