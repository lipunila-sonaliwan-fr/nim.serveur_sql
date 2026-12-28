# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- comptes, utilisateurs, rôles et permissions ----
# Une permission se cherche du plus précis au plus large : colonne, objet, schéma, base, serveur. Un refus (DENY) trouvé à
# n'importe quel niveau l'emporte. Dans une procédure, une fonction, une vue ou un déclencheur, les objets de la même base
# ne sont pas contrôlés (chaîne de propriété : tout appartient à dbo) ; le SQL dynamique, lui, l'est.
type
  Contexte = object             ## ce que vaut l'identité courante dans une base
    ok: bool                    ## accès à la base
    uid: int
    roles: HashSet[int]         ## l'utilisateur, et tous ses rôles de proche en proche
const
  PermsObjet = ["SELECT", "INSERT", "UPDATE", "DELETE", "EXECUTE", "REFERENCES", "ALTER", "CONTROL", "VIEW DEFINITION", "TAKE OWNERSHIP", "VIEW CHANGE TRACKING"]
  PermsBase = ["CONNECT", "CREATE TABLE", "CREATE VIEW", "CREATE PROCEDURE", "CREATE FUNCTION", "CREATE SCHEMA", "CREATE TYPE", "CREATE XML SCHEMA COLLECTION", "CREATE ROLE", "CREATE SYNONYM", "CREATE DEFAULT", "CREATE RULE",
    "ALTER ANY USER", "ALTER ANY ROLE", "ALTER ANY SCHEMA", "BACKUP DATABASE", "BACKUP LOG", "UNMASK", "IMPERSONATE", "VIEW DATABASE STATE", "SHOWPLAN", "CHECKPOINT", "ALTER ANY DATABASE AUDIT"]
  PermsServeur = ["CONNECT SQL", "CONTROL SERVER", "ALTER ANY LOGIN", "ALTER ANY SERVER ROLE", "CREATE ANY DATABASE", "ALTER ANY DATABASE", "VIEW ANY DATABASE", "VIEW ANY DEFINITION",
    "VIEW SERVER STATE", "ALTER SERVER STATE", "ALTER ANY CONNECTION", "ADMINISTER BULK OPERATIONS", "SHUTDOWN", "ALTER TRACE", "IMPERSONATE ANY LOGIN", "SELECT ALL USER SECURABLES", "ALTER ANY SERVER AUDIT"]
  Iter = 100_000

# ---------------------------------------------------------------- mots de passe
proc hexa(s: string): string = (for c in s: result.add toHex(c.ord, 2))
proc sidDe(c: Princ): string =
  if c.id == 1: return "\1"
  result = newString(16)
  for i in 0 .. 3: result[15 - i] = chr((c.id shr (8 * i)) and 255)
proc hacher*(mdp: string): string =
  var b: array[16, byte]
  if not urandom(b): raise err(15118, "Aucune source d'aléa pour saler le mot de passe.")
  var sel = ""
  for x in b: sel.add chr(x)
  "pbkdf2-sha512$" & $Iter & "$" & hexa(sel) & "$" & hexa(pbkdf2(mdp, sel, Iter))
var
  dejaVus: Table[string, string]        ## mot de passe haché -> empreinte rapide du mot de passe déjà vérifié
  vVus: Lock
  grainVus: string
initLock(vVus)
proc bonMdp*(mdp, h: string): bool =
  ## compare en temps constant ; une vérification réussie est retenue en mémoire, pour les clients qui se reconnectent sans cesse
  let p = h.split('$')
  if p.len != 4: (discard pbkdf2(mdp, "x", Iter); return false)
  {.cast(gcsafe).}:
    var vu = ""
    withLock vVus:
      if grainVus == "": (var b: array[16, byte]; discard urandom(b); (for x in b: grainVus.add chr(x)))
      vu = dejaVus.getOrDefault(h)
    let e = sha512(grainVus & h & mdp)
    if vu != "" and vu == e: return true
    let d = hexa(pbkdf2(mdp, parseHexStr(p[2]), parseInt(p[1])))
    var dif = d.len xor p[3].len
    for i in 0 ..< min(d.len, p[3].len): dif = dif or (d[i].ord xor p[3][i].ord)
    if dif == 0:
      withLock vVus: dejaVus[h] = e
    dif == 0

proc sansSecret*(sql: string): string =
  ## le texte d'une instruction qui porte un mot de passe n'est ni affiché, ni conservé
  let u = sql.toUpperAscii
  if "PASSWORD" in u and ("LOGIN" in u or "SP_PASSWORD" in u or "USER" in u) or "SP_ADDLOGIN" in u or "PASSPHRASE" in u: "-- texte masqué : il contient un mot de passe" else: sql

# ---------------------------------------------------------------- recherche
proc princ*(x: Secu, n: string): Princ = (for p in x.princs: (if ciEq(p.name, n): return p))
proc princ*(x: Secu, id: int): Princ = (for p in x.princs: (if p.id == id: return p))
proc estSa*(n: string): bool = ciEq(n, srv.cfg.user) or ciEq(n, "sa")
proc compteDe*(n: string): Princ =
  if estSa(n): return srv.secu.princ(1)
  result = srv.secu.princ(n)
  if result != nil and result.typ != 'L': result = nil
proc cloture(x: Secu, depart: openArray[int]): HashSet[int] =
  ## ces principaux et tous les rôles dont ils sont membres, directement ou non
  for i in depart: result.incl i
  var change = true
  while change:
    change = false
    for p in x.princs:
      if p.typ in {'R', 'Z'} and p.id notin result: (for m in p.membres: (if m in result: (result.incl p.id; change = true; break)))
proc rolesServeur(s: Sess): HashSet[int] =
  let c = (if s.ident.login == "": nil else: compteDe(s.ident.login))
  if c == nil: srv.secu.cloture([2]) else: srv.secu.cloture([2, c.id])
proc aServeur(s: Sess, perm: string): bool
proc rafraichir(s: Sess) =
  if s.verDroits == srv.verSecu: return
  s.verDroits = srv.verSecu
  s.ctxs.clear
  s.toutPuissant = s.ident.login != "" and (estSa(s.ident.login) or 3 in s.rolesServeur)
proc estSysadmin*(s: Sess): bool {.inline.} =
  s.rafraichir
  s.toutPuissant
proc proprio(d: Db): string =
  let p = d.secu.princ(1)
  if p.login == "": srv.cfg.user else: p.login
proc contexte(s: Sess, d: Db): Contexte =
  if s.estSysadmin: return Contexte(ok: true, uid: 1, roles: toHashSet([0, 1, 16384]))
  if d.id in s.ctxs: (let x = s.ctxs[d.id]; return Contexte(ok: x.ok, uid: x.uid, roles: x.roles))
  if s.ident.user != "":        # EXECUTE AS USER : l'identité ne vaut que dans sa base
    if d == s.ident.db: (let p = d.secu.princ(s.ident.user); (if p != nil: (result.ok = true; result.uid = p.id)))
  else:
    if ciEq(d.proprio, s.ident.login): (result.ok = true; result.uid = 1)
    else: (for p in d.secu.princs: (if p.typ == 'S' and p.login != "" and ciEq(p.login, s.ident.login): (result.ok = true; result.uid = p.id)))
  if result.ok and result.uid != 1:
    let r = d.secu.cloture([0, result.uid])
    for p in d.secu.perms: (if p.perm == "CONNECT" and p.st == 'D' and p.who in r: result.ok = false)
  if not result.ok:
    # invité : d'office dans master et tempdb, ailleurs s'il a reçu CONNECT
    var inv = lc(d.name) in ["master", "tempdb"]
    for p in d.secu.perms: (if p.perm == "CONNECT" and p.who == 2: inv = p.st != 'D')
    if inv: (result.ok = true; result.uid = 2)
  result.roles = d.secu.cloture([0, result.uid])
  if result.uid == 1: result.roles.incl 16384
  s.ctxs[d.id] = (result.ok, result.uid, result.roles)
proc aServeur(s: Sess, perm: string): bool =
  if s.estSysadmin: return true
  let r = s.rolesServeur
  for p in srv.secu.perms: (if p.cls == 'S' and p.st == 'D' and p.who in r and p.perm in [perm, "CONTROL SERVER"]: return false)
  for p in srv.secu.perms: (if p.cls == 'S' and p.st != 'D' and p.who in r and (p.perm in [perm, "CONTROL SERVER"] or perm == "VIEW SERVER STATE" and p.perm == "ALTER SERVER STATE"): return true)
  case perm
  of "ALTER ANY LOGIN": 4 in r
  of "ALTER ANY CONNECTION": 7 in r
  of "CREATE ANY DATABASE", "ALTER ANY DATABASE": 9 in r
  of "ADMINISTER BULK OPERATIONS": 10 in r
  of "VIEW SERVER STATE", "ALTER SERVER STATE": 5 in r or 7 in r and perm[0] == 'A'
  of "VIEW ANY DATABASE", "CONNECT SQL": true
  else: false

proc objId(o: Obj): int = o.id
proc schemaId(d: Db, n: string): int = (for i, x in d.schemas: (if ciEq(x, n): return i + 1))
proc impliquee(p, voulue: string, cls: char): bool =
  ## la permission p, accordée au niveau cls, donne-t-elle celle qui est voulue ?
  if p == voulue or p == "CONTROL" or p == "OWNER": return true
  if p == "ALTER": return voulue in ["ALTER", "VIEW DEFINITION"] or cls == 'D' and (voulue.startsWith("CREATE ") or voulue.startsWith("ALTER ANY ") or voulue == "CHECKPOINT")
  if cls == 'D' and p == "ALTER ANY SCHEMA": return voulue in ["ALTER", "CREATE SCHEMA"]
  if cls == 'D' and p == "ALTER ANY ROLE": return voulue == "CREATE ROLE"
  false
proc aBase(s: Sess, perm: string, d: Db): bool =
  ## permission sur la base entière
  let c = s.contexte(d)
  if not c.ok: return false
  if c.uid == 1: return true
  for p in d.secu.perms: (if p.st == 'D' and p.cls == 'D' and p.who in c.roles and p.perm in [perm, "CONTROL"]: return false)
  if 16384 in c.roles: return true
  for p in d.secu.perms: (if p.st != 'D' and p.cls == 'D' and p.who in c.roles and impliquee(p.perm, perm, 'D'): return true)
  if s.aServeur("CONTROL SERVER"): return true
  case perm
  of "CONNECT": true
  of "ALTER ANY USER": 16385 in c.roles
  of "ALTER ANY ROLE", "CREATE ROLE": 16386 in c.roles
  of "CREATE TABLE", "CREATE VIEW", "CREATE PROCEDURE", "CREATE FUNCTION", "CREATE SCHEMA", "CREATE TYPE", "CREATE SYNONYM", "ALTER ANY SCHEMA", "ALTER": 16387 in c.roles and perm != "ALTER"
  of "BACKUP DATABASE", "BACKUP LOG", "CHECKPOINT": 16389 in c.roles
  of "VIEW DATABASE STATE": s.aServeur("VIEW SERVER STATE")
  else: false
proc aObjet(s: Sess, perm: string, d: Db, o: Obj, cols: openArray[string] = []): tuple[ok: bool, col: string] =
  ## permission sur un objet, ou sur ses colonnes cols (en minuscules) ; col : la colonne qui manque
  let c = s.contexte(d)
  if not c.ok: return (false, "")
  if c.uid == 1: return (true, "")
  let (oid, sid) = (o.objId, d.schemaId(o.schema))
  var acc = false
  var colsOk, colsKo: HashSet[string]
  for p in d.secu.perms:
    if p.who notin c.roles: continue
    let ici = p.cls == 'O' and p.maj == oid or p.cls == 'C' and p.maj == sid or p.cls == 'D'
    if not ici: continue
    if p.st == 'D':
      if p.perm == perm or p.perm == "CONTROL":
        if p.col == "": return (false, "")
        colsKo.incl p.col
    elif impliquee(p.perm, perm, p.cls) and not (p.cls == 'D' and p.perm == "ALTER" and perm notin ["ALTER", "VIEW DEFINITION"]):
      if p.col == "": acc = true else: colsOk.incl p.col
  let donnees = o.k in {oTable, oView} or o.k == oFunc and o.st.s != "FN"
  if perm == "SELECT" and 16392 in c.roles or perm in ["INSERT", "UPDATE", "DELETE"] and 16393 in c.roles: return (false, "")
  if 16384 in c.roles: acc = true
  elif perm == "SELECT" and donnees and 16390 in c.roles: acc = true
  elif perm in ["INSERT", "UPDATE", "DELETE"] and 16391 in c.roles: acc = true
  elif perm in ["ALTER", "VIEW DEFINITION"] and 16387 in c.roles: acc = true
  elif perm == "VIEW DEFINITION" and s.aServeur("VIEW ANY DEFINITION"): acc = true
  elif not acc and s.aServeur("CONTROL SERVER"): acc = true
  if colsKo.len > 0:
    for x in cols: (if x in colsKo: return (false, x))
  if acc: return (true, "")
  if colsOk.len == 0: return (false, "")
  for x in cols: (if x notin colsOk: return (false, x))
  (true, "")

# ---------------------------------------------------------------- contrôles
proc proprioSchema(d: Db, schema: string): int =
  ## propriétaire d'un schéma, donc de tous ses objets : dbo, ou l'utilisateur nommé par AUTHORIZATION
  let i = d.schemaId(schema)
  for p in d.secu.perms: (if p.cls == 'C' and p.maj == i and p.perm == "OWNER": return p.who)
  1
proc chaine(s: Sess, d: Db, o: Obj): bool =
  ## chaîne de propriété : le code en cours est celui d'un module de la même base, et les deux objets ont le même propriétaire
  if s.frame == nil or s.frame.obj == nil or s.frame.src != nil or d != s.db: return false
  let m = s.frame.obj
  ciEq(m.schema, o.schema) or d.proprioSchema(m.schema) == d.proprioSchema(o.schema)
proc sansControle(s: Sess): bool {.inline.} = s.estSysadmin or s.tacite > 0
proc libre(s: Sess, d: Db, o: Obj): bool {.inline.} = s.sansControle or s.chaine(d, o)
proc interdit(s: Sess) = raise err(15247, "User does not have permission to perform this action.")
proc accesBase*(s: Sess, d: Db) =
  if s.estSysadmin or s.contexte(d).ok: return
  raise err(916, "The server principal \"" & (if s.ident.login == "": s.user else: s.ident.login) & "\" is not able to access the database \"" & d.name & "\" under the current security context.", 14)
proc exige(s: Sess, perm: string, d: Db, o: Obj, cols: openArray[string] = []) =
  if o == nil: return
  if s.libre(d, o): ((if auditActif(): s.auditerAcces(perm, d, o, true)); return)
  s.accesBase(d)
  let (ok, col) = s.aObjet(perm, d, o, cols)
  if auditActif(): s.auditerAcces(perm, d, o, ok)
  if ok: return
  if col != "": raise err(230, "The " & perm & " permission was denied on the column '" & col & "' of the object '" & o.name & "', database '" & d.name & "', schema '" & o.schema & "'.", 14)
  raise err(229, "The " & perm & " permission was denied on the object '" & o.name & "', database '" & d.name & "', schema '" & o.schema & "'.", 14, 5)
proc baseDe(s: Sess, t: Tbl): Db =
  if t.db == nil: (for d in srv.dbs.values: (for o in d.objs.values: (if o.tbl == t: return d)))
  if t.db != nil: t.db else: s.db
proc exigeTable(s: Sess, perm: string, t: Tbl, cols: openArray[string] = []) =
  ## tables temporaires et variables : toujours permises
  if t == nil or t.isTemp or t.isVar or s.estSysadmin and not auditActif(): return
  let d = s.baseDe(t)
  s.exige(perm, d, d.objs.getOrDefault(okey(t.schema, t.name)), cols)
proc exigeInsertion*(s: Sess, t: Tbl) = s.exigeTable("INSERT", t)       ## copie en masse par le client
proc exigeLecture(s: Sess, nm: seq[string], t: Tbl, need: HashSet[string]) =
  ## colonnes lues parmi celles de la table ou de la vue
  if s.estSysadmin and not auditActif() or nm[^1].startsWith("#"): return
  let r = s.resolve(nm)
  let o = s.findObj(nm)
  if o == nil: return
  if s.libre(r.db, o): (s.auditerAcces("SELECT", r.db, o, true); return)
  var cs: seq[string]
  if t != nil: (for c in t.cols: (if "*" in need or lc(c.name) in need: cs.add lc(c.name)))
  elif "*" in need: (for c in s.viewCols(o): cs.add lc(c.name))
  else: (for c in s.viewCols(o): (if lc(c.name) in need: cs.add lc(c.name)))
  s.exige("SELECT", r.db, o, cs)
proc exigeBase(s: Sess, perm: string, d: Db) =
  if s.sansControle or s.aBase(perm, d): return
  s.accesBase(d)
  raise err(262, perm & " permission denied in database '" & d.name & "'.", 14)
proc exigeServeur(s: Sess, perm: string) =
  if s.estSysadmin or s.tacite > 0 or s.aServeur(perm): return
  case perm
  of "VIEW SERVER STATE": raise err(300, "VIEW SERVER STATE permission was denied on object 'server', database 'master'.", 14)
  of "ADMINISTER BULK OPERATIONS": raise err(4834, "You do not have permission to use the bulk load statement.")
  of "CREATE ANY DATABASE": raise err(262, "CREATE DATABASE permission denied in database 'master'.", 14)
  else: s.interdit
proc exigeAlter(s: Sess, d: Db, o: Obj, schema: string) =
  ## modifier ou supprimer un objet : ALTER sur lui, sur son schéma ou sur la base
  if s.sansControle or o == nil: return
  s.accesBase(d)
  if not s.aObjet("ALTER", d, o).ok: raise err(1088, "Cannot find the object \"" & o.schema & "." & o.name & "\" because it does not exist or you do not have permissions.")
proc exigeSchema(s: Sess, d: Db, schema: string) =
  ## créer un objet dans un schéma : ALTER sur ce schéma
  if s.sansControle: return
  let c = s.contexte(d)
  if c.uid == 1 or 16384 in c.roles or 16387 in c.roles: return
  let sid = d.schemaId(schema)
  var ok = false
  for p in d.secu.perms:
    if p.who in c.roles and (p.cls == 'C' and p.maj == sid or p.cls == 'D') and (p.perm in ["ALTER", "CONTROL", "OWNER"] or p.cls == 'D' and p.perm == "ALTER ANY SCHEMA"):
      if p.st == 'D': (ok = false; break)
      ok = true
  if not ok: raise err(2760, "The specified schema name \"" & schema & "\" either does not exist or you do not have permission to use it.")
proc voit(s: Sess, d: Db, o: Obj): bool =
  ## un objet n'apparaît au catalogue que pour qui a au moins une permission sur lui
  if s.estSysadmin: return true
  let c = s.contexte(d)
  if c.uid == 1 or 16384 in c.roles: return true
  if o.k == oSyn:                   # visible à qui voit l'objet désigné
    let sv0 = s.db
    s.db = d
    try: (let r = s.resolve(@[o.schema, o.name]); let v = s.chercher(r); return v == nil or v.k == oSyn or s.voit(r.db, v))
    except SqlErr: return false
    finally: s.db = sv0
  let ob = (if o.k == oTrig and o.parent != "": d.objs.getOrDefault(o.parent) else: o)
  if ob == nil: return false
  for p in ["SELECT", "INSERT", "UPDATE", "DELETE", "EXECUTE", "REFERENCES", "ALTER", "VIEW DEFINITION"]: (if s.aObjet(p, d, ob).ok: return true)
proc texteVisible(s: Sess, d: Db, o: Obj): bool = not o.chiffre and (s.estSysadmin or s.aObjet("VIEW DEFINITION", d, o).ok)

proc autorise(s: Sess, st: Stmt) =
  ## contrôle, avant de l'exécuter, une instruction qui n'est ni une lecture ni une modification de lignes
  if s.estSysadmin or s.tacite > 0: return
  template nouveau(perm: string) =
    let r = s.resolveBrut(st.name)
    let sch = (if r.schema == "": s.schemaDefaut(r.db) else: r.schema)
    let o = r.db.objs.getOrDefault(okey(sch, r.name))
    if (st.alter or st.orAlter) and o != nil: s.exigeAlter(r.db, o, sch)
    else: (s.exigeBase(perm, r.db); s.exigeSchema(r.db, sch))
  case st.k
  of sCreateTable: (if not st.name[^1].startsWith("#"): nouveau("CREATE TABLE"))
  of sCreateView: nouveau("CREATE VIEW")
  of sCreateProc: (if not st.name[^1].startsWith("#"): nouveau("CREATE PROCEDURE"))
  of sCreateFunc: nouveau("CREATE FUNCTION")
  of sCreateType: (s.exigeBase("CREATE TYPE", s.db))
  of sCreateSeq: nouveau("CREATE TABLE")
  of sCreateSchema: s.exigeBase("CREATE SCHEMA", s.db)
  of sCreateSyn: nouveau("CREATE SYNONYM")
  of sPartFunc, sPartScheme: s.exigeBase("ALTER ANY SCHEMA", s.db)
  of sXsd: (let r = s.resolveBrut(st.name); s.exigeBase("CREATE XML SCHEMA COLLECTION", r.db); s.exigeSchema(r.db, (if r.schema == "": s.schemaDefaut(r.db) else: r.schema)))
  of sAlterTable, sCreateIndex, sTruncate, sAlterIndex, sFulltext:
    if not st.name[^1].startsWith("#"): (let r = s.resolve(st.name); s.exigeAlter(r.db, s.findObj(st.name), r.schema))
  of sCreateTrig, sTrigState:
    if st.s2 != "": return             # déclencheur DDL : contrôlé à sa création
    let n = (if st.names.len > 0: st.names[0] else: st.name)
    s.exigeAlter(s.resolve(n).db, s.findObj(n), "")
  of sDrop:
    if st.s == "TRIGGER" and st.s2 != "": return
    case st.s
    of "DATABASE":
      for n in st.names:
        let d = findDb(n[^1])
        if d != nil and not s.aServeur("ALTER ANY DATABASE") and not s.aBase("CONTROL", d): raise err(3701, "Cannot drop the database '" & n[^1] & "', because it does not exist or you do not have permission.", 11)
    of "SCHEMA": s.exigeBase("ALTER ANY SCHEMA", s.db)
    of "TYPE", "PARTITION FUNCTION", "PARTITION SCHEME": s.exigeBase("ALTER ANY SCHEMA", s.db)
    else:
      for n in st.names:
        if n[^1].startsWith("#") or n[0].startsWith("#"): continue
        let nm = (if st.s == "INDEX": n[1 .. ^1] else: n)
        if nm.len == 0 or nm[^1].startsWith("#"): continue
        let o = s.findObjBrut(nm)
        if o != nil and not s.aObjet("ALTER", s.resolveBrut(nm).db, o).ok:
          raise err(3701, "Cannot drop the " & st.s.toLowerAscii & " '" & nm.join(".") & "', because it does not exist or you do not have permission.", 11)
  of sCreateDb: s.exigeServeur("CREATE ANY DATABASE")
  of sAlterDb:
    let d = (if st.name[0] == "" or st.name[0].ciEq("CURRENT"): s.db else: findDb(st.name[0]))
    if d != nil and not s.aServeur("ALTER ANY DATABASE") and not s.aBase("CONTROL", d): raise err(5011, "User does not have permission to alter database '" & d.name & "', the database does not exist, or the database is not in a state that allows access checks.", 14)
  of sBackup:
    let d = findDb(s.nomBase(st))
    if d != nil: s.exigeBase("BACKUP DATABASE", d)
  of sRestore: s.exigeServeur("CREATE ANY DATABASE")
  of sBulk: s.exigeServeur("ADMINISTER BULK OPERATIONS")
  of sCheckpoint: s.exigeBase("CHECKPOINT", s.db)
  of sIgnore:
    if st.s2 == "KILL": s.exigeServeur("ALTER ANY CONNECTION")
    elif st.s2 == "DBCC":
      let u = st.s.toUpperAscii
      if "CHECK" in u or "SHRINK" in u: (if not s.aBase("CONTROL", s.db): s.interdit)
      elif "DROPCLEANBUFFERS" in u or "FREEPROCCACHE" in u: s.exigeServeur("ALTER SERVER STATE")
    elif st.s2 == "RECONFIGURE": s.interdit
  of sSelect:
    if st.sel != nil and st.sel.into.len > 0 and not st.sel.into[^1].startsWith("#"):
      let r = s.resolve(st.sel.into)
      s.exigeBase("CREATE TABLE", r.db); s.exigeSchema(r.db, (if r.schema == "": s.schemaDefaut(r.db) else: r.schema))
  of sUse: (let d = findDb(st.s); (if d != nil: s.accesBase(d)))
  else: discard

# ---------------------------------------------------------------- noms de l'identité courante
proc nomUtil(s: Sess, d: Db): string =
  let c = s.contexte(d)
  let p = d.secu.princ(c.uid)
  if p == nil or not c.ok: "guest" else: p.name
proc nomCompte(s: Sess): string =
  if s.ident.login != "": return s.ident.login
  let p = s.ident.db.secu.princ(s.ident.user)
  if p == nil: "S-1-9-3-0" elif p.id == 1: s.ident.db.proprio elif p.login == "": "S-1-9-3-" & $p.id else: p.login
proc schemaDefaut(s: Sess, d: Db): string =
  if s.estSysadmin: return "dbo"
  let p = d.secu.princ(s.contexte(d).uid)
  if p == nil or p.schema == "" or p.schema == "guest": "dbo" else: p.schema
proc aPermNom(s: Sess, nom, classe, perm: string, col = ""): Value =
  ## HAS_PERMS_BY_NAME
  let p = perm.toUpperAscii
  let k = classe.toUpperAscii
  if nom == "" and k in ["", "SERVER"]: return bv(s.aServeur(p))
  if k == "DATABASE" or nom == "": (let d = (if nom == "": s.db else: findDb(nom)); (if d == nil: return Null); return bv(if p == "ANY": s.contexte(d).ok else: s.aBase(p, d)))
  if k == "SCHEMA": return bv(s.estSysadmin or s.aBase(p, s.db) or s.aObjet(p, s.db, Obj(id: -1, k: oTable, schema: nom)).ok)
  if k in ["LOGIN", "USER", "ROLE"]: return bv(s.estSysadmin or s.aBase("CONTROL", s.db))
  var nm: seq[string]
  try:
    var q = initParser(nom)
    nm = q.qname
  except SqlErr: return Null
  let o = s.findObj(nm)
  if o == nil: return Null
  let d = s.resolve(nm).db
  if p == "ANY": return bv(s.voit(d, o))
  var cs: seq[string]
  if col != "": cs.add lc(col)
  bv(s.aObjet(p, d, o, cs).ok)
proc estMembre(s: Sess, role: string, qui = ""): Value =
  let r = s.db.secu.princ(role)
  if r == nil or r.typ != 'R': return Null
  if qui != "":
    let p = s.db.secu.princ(qui)
    if p == nil: return Null
    return bv(p.id == 1 and r.id == 16384 or r.id in s.db.secu.cloture([0, p.id]))
  bv(r.id in s.contexte(s.db).roles)
proc estMembreServeur(s: Sess, role: string, qui = ""): Value =
  let r = srv.secu.princ(role)
  if r == nil or r.typ != 'Z': return Null
  if qui != "":
    let c = compteDe(qui)
    if c == nil: return Null
    return bv(c.id == 1 and r.id == 3 or r.id in srv.secu.cloture([2, c.id]))
  bv(s.ident.login != "" and (r.id == 3 and s.estSysadmin or r.id in s.rolesServeur))

proc accede*(s: Sess, d: Db): bool = s.contexte(d).ok
proc baseDefaut*(n: string): string = (let c = compteDe(n); if c == nil or c.base == "": "master" else: c.base)
