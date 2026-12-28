# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- CREATE LOGIN, USER, ROLE ; GRANT, DENY, REVOKE ; EXECUTE AS ----
proc secuChange(s: Sess, d: Db, corps: proc()) =
  ## d = nil : comptes du serveur ; la modification suit la transaction, comme toute autre
  let x = (if d == nil: srv.secu else: d.secu)
  let avant = Secu(nid: x.nid, neuf: x.neuf, perms: x.perms)
  for p in x.princs: (let q = Princ(); q[] = p[]; avant.princs.add q)
  s.atomic:
    corps()
    x.neuf = false
    atomicInc srv.verSecu
    s.undo.add Undo(k: uProc, p: proc() =
      if d == nil: srv.secu = avant else: d.secu = avant
      atomicInc srv.verSecu)
    s.logDb(if d == nil: srv.dbs["master"] else: d)
proc valOpt(s: Sess, st: Stmt, k: string): tuple[ok: bool, v: string] =
  for x in st.sets: (if x.alias == k: (let ce = s.compile(x.e, nil); let v = ce.f(newCtx(s)); return (true, (if v.isNull: "" else: toStr(v, ce.t)))))
proc nouveauMdp(m: string, st: Stmt): string =
  for x in st.sets: (if x.alias == "PASSWORD" and x.setOp == "HASHED": raise err(15021, "PASSWORD … HASHED n'est pas pris en charge : les mots de passe hachés de SQL Server ne se transportent pas ici."))
  if m.len < 8 and not st.sets.anyIt(it.alias == "CHECK_POLICY" and it.e.val.kind == vStr and ciEq(it.e.val.s[], "OFF")): raise err(15116, "Password validation failed. The password does not meet the operating system policy requirements because it is too short. (8 caractères au moins)")
  hacher(m)
proc introuvablePrinc(quoi, n: string) = raise err(15151, "Cannot find the " & quoi & " '" & n & "', because it does not exist or you do not have permission.")
proc oter(x: Secu, id: int) =
  for i in countdown(x.perms.high, 0):
    if x.perms[i].who == id or x.perms[i].cls == 'P' and x.perms[i].maj == id: x.perms.delete i
  for p in x.princs:
    let k = p.membres.find(id)
    if k >= 0: p.membres.delete k
  for i in countdown(x.princs.high, 0):
    if x.princs[i].id == id: x.princs.delete i

proc codePerm(p: string): string =
  case p
  of "SELECT": "SL"
  of "INSERT": "IN"
  of "UPDATE": "UP"
  of "DELETE": "DL"
  of "EXECUTE": "EX"
  of "REFERENCES": "RF"
  of "ALTER": "AL"
  of "CONTROL": "CL"
  of "VIEW DEFINITION": "VW"
  of "CONNECT": "CO"
  of "CONNECT SQL": "COSQ"
  of "CREATE TABLE": "CRTB"
  of "CREATE VIEW": "CRVW"
  of "CREATE PROCEDURE": "CRPR"
  of "CREATE FUNCTION": "CRFN"
  of "CREATE SCHEMA": "CRSM"
  of "IMPERSONATE": "IM"
  of "UNMASK": "UMSK"
  of "VIEW SERVER STATE": "VWSS"
  of "CONTROL SERVER": "CL"
  of "ALTER ANY LOGIN": "ALLG"
  of "ADMINISTER BULK OPERATIONS": "ADBO"
  else: (var r = ""; (for m in p.split(' '): (if m != "": r.add m[0])); r)
proc accorder(s: Sess, st: Stmt) =
  ## GRANT, DENY, REVOKE
  let verbe = st.s
  var cls = 'D'
  var maj = 0
  var d = s.db
  var ob: Obj
  let c0 = st.s2
  case c0
  of "": discard
  of "OBJECT", "TYPE":
    let r = s.resolve(st.name)
    d = r.db
    ob = (if c0 == "TYPE": d.objs.getOrDefault("$type." & lc(st.name[^1])) else: s.findObj(st.name))
    if ob == nil: introuvablePrinc("object", st.name[^1])
    cls = 'O'; maj = ob.objId
  of "SCHEMA":
    cls = 'C'; maj = d.schemaId(st.name[^1])
    if maj == 0: introuvablePrinc("schema", st.name[^1])
  of "DATABASE": (d = findDb(st.name[^1]); (if d == nil: introuvablePrinc("database", st.name[^1])))
  of "USER", "ROLE":
    cls = 'P'
    let p = d.secu.princ(st.name[^1])
    if p == nil: introuvablePrinc("user", st.name[^1])
    maj = p.id
  of "LOGIN":
    cls = 'L'
    let p = compteDe(st.name[^1])
    if p == nil: introuvablePrinc("login", st.name[^1])
    maj = p.id
  of "SERVER": cls = 'S'
  else: raise err(15151, "GRANT ON " & c0 & ":: n'est pas pris en charge.")
  var perms: seq[tuple[p: string, cols: seq[string]]]
  for q in st.cols:
    let v = q.split('\1')
    var cols = v[1 .. ^1].mapIt(lc(it)) & st.outCols.mapIt(lc(it))
    if v[0] == "ALL":
      if cls == 'O': (for x in (if ob.k in {oTable, oView}: @["SELECT", "INSERT", "UPDATE", "DELETE", "REFERENCES"] elif ob.k == oFunc and ob.st.s != "FN": @["SELECT", "REFERENCES"] else: @["EXECUTE"]): perms.add (x, @[]))
      elif cls == 'D': (for x in ["BACKUP DATABASE", "BACKUP LOG", "CREATE DEFAULT", "CREATE FUNCTION", "CREATE PROCEDURE", "CREATE RULE", "CREATE TABLE", "CREATE VIEW"]: perms.add (x, @[]))
      else: raise err(1031, "Percent values must be between 0 and 100.") # ne se produit pas : ALL n'existe que pour ces classes
      continue
    var bon = false
    case cls
    of 'O', 'C': bon = v[0] in PermsObjet
    of 'P': bon = v[0] in ["IMPERSONATE", "CONTROL", "ALTER", "VIEW DEFINITION"]
    of 'L': bon = v[0] in ["IMPERSONATE", "CONTROL", "ALTER", "VIEW DEFINITION"]
    of 'S': bon = v[0] in PermsServeur
    else:
      bon = v[0] in PermsObjet or v[0] in PermsBase
      if not bon and v[0] in PermsServeur and c0 == "": (cls = 'S'; bon = true)
    if not bon: raise err(102, "Incorrect syntax near '" & v[0] & "'. (permission inconnue ou non prise en charge)", 15)
    if cls == 'O' and cols.len > 0:
      if v[0] notin ["SELECT", "UPDATE", "REFERENCES"]: raise err(1020, "Sub-entity lists (such as column or security expressions) cannot be specified for entity-level permissions.", 15)
      let noms = (if ob.tbl != nil: ob.tbl.cols.mapIt(lc(it.name)) else: s.viewCols(ob).mapIt(lc(it.name)))
      for x in cols: (if x notin noms: raise err(1911, "Column name '" & x & "' does not exist in the target table or view."))
    elif cls == 'O':
      if v[0] == "EXECUTE" and not (ob.k == oProc or ob.k == oFunc and ob.st.s == "FN" or ob.k == oType) or v[0] in ["SELECT", "INSERT", "UPDATE", "DELETE"] and not (ob.k in {oTable, oView} or ob.k == oFunc and ob.st.s != "FN"):
        raise err(4606, "Granted or revoked privilege " & v[0] & " is not compatible with object.")
    perms.add (v[0], cols)
  let serveur = cls in {'S', 'L'}
  let x = (if serveur: srv.secu else: d.secu)
  # qui peut accorder : le propriétaire, CONTROL, les rôles de sécurité, ou qui a reçu WITH GRANT OPTION
  if not s.estSysadmin and s.tacite == 0:
    var ok = false
    if serveur: ok = s.aServeur("CONTROL SERVER") or s.aServeur("ALTER ANY LOGIN") and perms.allIt(it.p in ["CONNECT SQL", "VIEW ANY DATABASE"])
    else:
      s.accesBase(d)
      let c = s.contexte(d)
      ok = s.aBase("CONTROL", d) or 16386 in c.roles or cls == 'O' and s.aObjet("CONTROL", d, ob).ok
      if not ok and cls == 'C': (for p in x.perms: (if p.who in c.roles and p.st != 'D' and p.cls == 'C' and p.maj == maj and p.perm == "CONTROL": ok = true))
      if not ok and verbe != "DENY":
        ok = perms.allIt((block:
          let w = it
          x.perms.anyIt(it.who in c.roles and it.st == 'W' and it.cls == cls and it.maj == maj and it.perm == w.p and (it.col == "" or w.cols == @[it.col]))))
    if not ok: raise err(4613, "Grantor does not have GRANT permission.")
  let auteur = (if serveur: (let c = compteDe(s.ident.login); if c == nil: 1 else: c.id) else: s.contexte(d).uid)
  s.secuChange((if serveur: nil else: d), proc() =
    for n in st.names:
      let p = (if serveur: (let c = compteDe(n[0]); (if c != nil: c else: srv.secu.princ(n[0]))) else: d.secu.princ(n[0]))
      if p == nil: introuvablePrinc((if serveur: "login" else: "user"), n[0])
      if p.id == 1 or p.fixe and p.typ in {'R', 'Z'} and lc(p.name) != "public" or p.id in [3, 4] and not serveur: raise err(4604, "Cannot grant, deny, or revoke permissions to sa, dbo, entity owner, information_schema, sys, or yourself.")
      for (q, cols) in perms:
        for col in (if cols.len == 0: @[""] else: cols):
          var ancien = ' '
          for i in countdown(x.perms.high, 0):
            let y = x.perms[i]
            if y.who == p.id and y.cls == cls and y.maj == maj and y.perm == q and (y.col == col or col == ""): (ancien = y.st; x.perms.delete i)
          if verbe == "REVOKE":
            if st.percent and ancien in {'G', 'W'}: x.perms.add Permis(who: p.id, by: auteur, maj: maj, cls: cls, st: 'G', col: col, perm: q)      # GRANT OPTION FOR : le droit reste
          else: x.perms.add Permis(who: p.id, by: auteur, maj: maj, cls: cls, st: (if verbe == "DENY": 'D' elif st.flag: 'W' else: 'G'), col: col, perm: q))

proc connecte(n: string): bool = (for y in sessions: (if ciEq(y.user, n): return true))
proc membre(s: Sess, x: Secu, d: Db, role, qui: string, ajoute: bool) =
  let r = x.princ(role)
  if r == nil or r.typ notin {'R', 'Z'} or r.typ == 'R' and r.id == 0 or r.typ == 'Z' and r.id == 2: introuvablePrinc((if d == nil: "server role" else: "role"), role)
  let p = (if d == nil: (let c = compteDe(qui); (if c != nil: c else: x.princ(qui))) else: x.princ(qui))
  if p == nil or p.fixe and p.typ in {'R', 'Z'} or p.id == 1: (if p != nil and p.id == 1: raise err(15405, "Cannot use the special principal '" & qui & "'.")); introuvablePrinc((if d == nil: "login" else: "user"), qui)
  if not s.estSysadmin and s.tacite == 0:
    if d == nil:
      # on ne donne que les rôles dont on est membre ; securityadmin n'accorde pas sysadmin
      if not (s.aServeur("CONTROL SERVER") and r.id != 3 or r.id in s.rolesServeur or s.aServeur("ALTER ANY SERVER ROLE") and not r.fixe): s.interdit
    else:
      let c = s.contexte(d)
      if r.fixe and not s.aBase("CONTROL", d) or not s.aBase("ALTER ANY ROLE", d) and c.uid != 1: s.interdit
  if ajoute and r.id in x.cloture([p.id]) and p.typ == r.typ and p.id in x.cloture([r.id]): raise err(15413, "Cannot make a role a member of itself.")
  if ajoute and p.typ in {'R', 'Z'} and p.id in x.cloture([r.id]): raise err(15413, "Cannot make a role a member of itself.")
  s.secuChange(d, proc() =
    let k = r.membres.find(p.id)
    if ajoute: (if k < 0: r.membres.add p.id)
    elif k >= 0: r.membres.delete k)

proc nouvelleIdentite(s: Sess, i: Ident) = (s.ident = i; s.verDroits = -1)
proc doDroit(s: Sess, st: Stmt) =
  let n = (if st.name.len > 0: st.name[^1] else: "")
  let cree = st.s.startsWith("CREATE")
  case st.s
  of "GRANT", "DENY", "REVOKE": s.accorder(st)
  of "REVERT":
    if s.pileId.len > s.basId: s.nouvelleIdentite(s.pileId.pop)
  of "EXECUTE AS":
    let av = s.ident
    if st.s2 == "CALLER": (s.pileId.add av; return)
    let v = s.evalK(st.e)
    let q = (if v.isNull: "" else: toStr(v, ty(tNVarchar)))
    if st.s2 == "LOGIN":
      let c = compteDe(q)
      if c == nil or c.off and c.id != 1: raise err(15406, "Cannot execute as the server principal because the principal \"" & q & "\" does not exist, this type of principal cannot be impersonated, or you do not have permission.")
      if not s.estSysadmin and not s.aServeur("IMPERSONATE ANY LOGIN"):
        let r = s.rolesServeur
        if c.id == 1 or not srv.secu.perms.anyIt(it.cls == 'L' and it.maj == c.id and it.st != 'D' and it.who in r and it.perm in ["IMPERSONATE", "CONTROL"]):
          raise err(15406, "Cannot execute as the server principal because the principal \"" & q & "\" does not exist, this type of principal cannot be impersonated, or you do not have permission.")
      s.pileId.add av
      s.nouvelleIdentite(Ident(login: (if c.id == 1: srv.cfg.user else: c.name)))
    else:
      let p = s.db.secu.princ(q)
      let c = s.contexte(s.db)
      template non() = raise err(15517, "Cannot execute as the database principal because the principal \"" & q & "\" does not exist, this type of principal cannot be impersonated, or you do not have permission.")
      if p == nil or p.typ != 'S' or p.id in [3, 4]: non()
      if not s.estSysadmin and c.uid != p.id:
        if s.db.secu.perms.anyIt(it.cls == 'P' and it.maj == p.id and it.st == 'D' and it.who in c.roles and it.perm == "IMPERSONATE"): non()
        if not (s.aBase("CONTROL", s.db) or s.aBase("IMPERSONATE", s.db) or s.db.secu.perms.anyIt(it.cls == 'P' and it.maj == p.id and it.st != 'D' and it.who in c.roles and it.perm in ["IMPERSONATE", "CONTROL"])): non()
      s.pileId.add av
      s.nouvelleIdentite(Ident(user: p.name, db: s.db))
  # ---- comptes
  of "CREATE LOGIN", "ALTER LOGIN", "DROP LOGIN":
    let c = compteDe(n)
    let soi = c != nil and ciEq(s.ident.login, c.name)
    if not s.aServeur("ALTER ANY LOGIN") and not (st.s == "ALTER LOGIN" and soi and st.s2 == "" and st.sets.allIt(it.alias in ["PASSWORD", "OLD_PASSWORD"])):
      if st.s == "CREATE LOGIN": s.interdit else: introuvablePrinc("login", n)
    # un compte sysadmin ne se modifie que par un sysadmin
    if c != nil and c.id != 1 and not s.estSysadmin and not soi and 3 in srv.secu.cloture([c.id]): introuvablePrinc("login", n)
    if c != nil and c.id == 1 and st.s2 == "UNLOCK" and st.sets.len == 0: (discard debloquer("c:sa"); return)
    for x in st.sets:
      if x.setOp == "MUST_CHANGE" or x.alias == "CHECK_EXPIRATION" and (try: toStr(s.evalK(x.e), ty(tNVarchar)) except SqlErr: "").ciEq("ON"):
        s.sink.info(50000, 1, 0, (if x.setOp != "": "MUST_CHANGE" else: "CHECK_EXPIRATION") & " accepté sans effet : les mots de passe n'expirent pas ici.", st.line, "")
    let pol = s.valOpt(st, "CHECK_POLICY")
    if c != nil and c.id == 1 and not cree: raise err(15151, "Le compte « " & srv.cfg.user & " » se règle dans serveur.ini (utilisateur, mot_de_passe).")
    if cree:
      if c != nil or srv.secu.princ(n) != nil: raise err(15025, "The server principal '" & n & "' already exists.")
      if n == "" or '\\' in n: raise err(15006, "'" & n & "' is not a valid name because it contains invalid characters.")
      let m = s.valOpt(st, "PASSWORD")
      if not m.ok: raise err(102, "Incorrect syntax near 'LOGIN'. (WITH PASSWORD est obligatoire)", 15)
      let b = s.valOpt(st, "DEFAULT_DATABASE")
      if b.ok and findDb(b.v) == nil: raise err(15010, "The database '" & b.v & "' does not exist. Supply a valid database name. To see available databases, use sys.databases.")
      let h = nouveauMdp(m.v, st)
      s.secuChange(nil, proc() =
        srv.secu.princs.add Princ(id: srv.secu.nid, name: n, typ: 'L', pw: h, base: (if b.ok: b.v else: "master"), schema: (if pol.ok and pol.v.ciEq("OFF"): "\1" else: ""), created: nowTicks(), modified: nowTicks())
        inc srv.secu.nid)
    elif c == nil: (if not st.flag: introuvablePrinc("login", n))
    elif st.s == "DROP LOGIN":
      if connecte(n): raise err(15434, "Could not drop login '" & n & "' as the user is currently logged in.")
      for d in srv.dbs.values: (if ciEq(d.proprio, n): raise err(15174, "Login '" & n & "' owns one or more database(s). Change the owner of the database(s) before dropping the login."))
      s.secuChange(nil, proc() = srv.secu.oter(c.id))
      discard debloquer("c:" & lc(n))
    else:
      let (m, o, nn, b) = (s.valOpt(st, "PASSWORD"), s.valOpt(st, "OLD_PASSWORD"), s.valOpt(st, "NAME"), s.valOpt(st, "DEFAULT_DATABASE"))
      if m.ok and (o.ok or not s.aServeur("ALTER ANY LOGIN")) and not bonMdp(o.v, c.pw): raise err(15151, "Cannot alter the login '" & n & "', because it does not exist or you do not have permission. (ancien mot de passe faux ou absent)")
      if nn.ok and compteDe(nn.v) != nil: raise err(15025, "The server principal '" & nn.v & "' already exists.")
      if b.ok and findDb(b.v) == nil: raise err(15010, "The database '" & b.v & "' does not exist. Supply a valid database name. To see available databases, use sys.databases.")
      let h = (if m.ok: nouveauMdp(m.v, st) else: "")
      let vieux = c.name
      s.secuChange(nil, proc() =
        if m.ok: c.pw = h
        if b.ok: c.base = b.v
        if pol.ok: c.schema = (if pol.v.ciEq("OFF"): "\1" else: "")
        if st.s2 in ["ENABLE", "DISABLE"]: c.off = st.s2 == "DISABLE"
        c.modified = nowTicks()
        if nn.ok: c.name = nn.v)
      if nn.ok:
        for d in srv.dbs.values:
          for p in d.secu.princs:
            if ciEq(p.login, vieux):
              let (q, nv) = (p, nn.v)
              s.secuChange(d, proc() = q.login = nv)
        discard debloquer("c:" & lc(vieux))
        for y in sessions: (if ciEq(y.user, vieux): (y.user = nn.v; (if ciEq(y.ident.login, vieux): y.ident.login = nn.v)))
      # comme dans SQL Server : UNLOCK, ou changer de réglage de politique, lève le blocage
      if st.s2 == "UNLOCK" or pol.ok: discard debloquer("c:" & lc(vieux))
  # ---- utilisateurs
  of "CREATE USER", "ALTER USER", "DROP USER":
    let d = s.db
    s.exigeBase("ALTER ANY USER", d)
    let p = d.secu.princ(n)
    if cree:
      if p != nil: raise err(15023, "User, group, or role '" & n & "' already exists in the current database.")
      let l = (if st.cols.len > 0: st.cols[0] elif st.s2 == "WITHOUT": "" else: n)
      for x in st.sets: (if x.alias == "PASSWORD": raise err(33233, "You can only create a user with a password in a contained database. (bases autonomes non prises en charge)"))
      if st.s2 != "WITHOUT":
        let c = compteDe(l)
        if c == nil: raise err(15007, "'" & l & "' is not a valid login or you do not have permission.")
        if ciEq(d.proprio, l) or c.id == 1 or d.secu.princs.anyIt(it.login != "" and ciEq(it.login, l)): raise err(15063, "The login already has an account under a different user name.")
      let sc = s.valOpt(st, "DEFAULT_SCHEMA")
      s.secuChange(d, proc() =
        d.secu.princs.add Princ(id: d.secu.nid, name: n, typ: 'S', login: l, schema: (if sc.ok: sc.v else: "dbo"), created: nowTicks(), modified: nowTicks())
        inc d.secu.nid)
    elif p == nil or p.typ != 'S': (if not st.flag: introuvablePrinc("user", n))
    elif st.s == "DROP USER":
      if p.fixe: raise err(15150, "Cannot drop the user '" & n & "'.")
      if d.secu.perms.anyIt(it.perm == "OWNER" and it.who == p.id): raise err(15138, "The database principal owns a schema in the database, and cannot be dropped.")
      s.secuChange(d, proc() = d.secu.oter(p.id))
    else:
      if p.fixe: raise err(15150, "Cannot alter the user '" & n & "'.")
      let (nn, sc, l) = (s.valOpt(st, "NAME"), s.valOpt(st, "DEFAULT_SCHEMA"), s.valOpt(st, "LOGIN"))
      if nn.ok and d.secu.princ(nn.v) != nil: raise err(15023, "User, group, or role '" & nn.v & "' already exists in the current database.")
      if l.ok and compteDe(l.v) == nil: raise err(15007, "'" & l.v & "' is not a valid login or you do not have permission.")
      if l.ok and not s.aServeur("ALTER ANY LOGIN") and not s.estSysadmin: s.interdit
      s.secuChange(d, proc() =
        if nn.ok: p.name = nn.v
        if sc.ok: p.schema = sc.v
        if l.ok: p.login = l.v
        p.modified = nowTicks())
  # ---- rôles
  of "CREATE ROLE", "ALTER ROLE", "DROP ROLE", "CREATE SERVER ROLE", "ALTER SERVER ROLE", "DROP SERVER ROLE":
    let serveur = "SERVER" in st.s
    let d = (if serveur: nil else: s.db)
    let x = (if serveur: srv.secu else: d.secu)
    let mot = (if serveur: "server role" else: "role")
    if st.s2 in ["ADD", "DROP"] and not cree: (s.membre(x, d, n, st.cols[0], st.s2 == "ADD"); return)
    if serveur: s.exigeServeur("ALTER ANY SERVER ROLE") else: s.exigeBase("ALTER ANY ROLE", d)
    let r = x.princ(n)
    if cree:
      if r != nil: raise err((if serveur: 15025 else: 15023), "User, group, or role '" & n & "' already exists in the current database.")
      s.secuChange(d, proc() =
        x.princs.add Princ(id: x.nid, name: n, typ: (if serveur: 'Z' else: 'R'), created: nowTicks(), modified: nowTicks())
        inc x.nid)
    elif r == nil or r.typ notin {'R', 'Z'}: (if not st.flag: introuvablePrinc(mot, n))
    elif r.fixe: raise err(15150, "Cannot " & st.s.split(' ')[0].toLowerAscii & " the " & mot & " '" & n & "'.")
    elif st.s.startsWith("DROP"):
      if r.membres.len > 0: raise err(15144, "The role has members. It must be empty before it can be dropped.")
      s.secuChange(d, proc() = x.oter(r.id))
    else:
      let nn = s.valOpt(st, "NAME")
      if nn.ok and x.princ(nn.v) != nil: raise err(15023, "User, group, or role '" & nn.v & "' already exists in the current database.")
      s.secuChange(d, proc() = (if nn.ok: r.name = nn.v))
  else: discard

proc nomPour(d: Db, schema, v: string): string =
  ## utilisateur que désigne EXECUTE AS 'nom', OWNER ou SELF
  if v[0] == '\'': return v[1 .. ^1]
  let p = (if v == "OWNER": d.secu.princ(d.proprioSchema(schema)) else: nil)
  if p == nil: "dbo" else: p.name
template enTantQue(s: Sess, o: Obj, body: untyped) =
  ## exécute un module sous l'identité que demande sa clause EXECUTE AS ; à la sortie, l'appelant retrouve la sienne
  let (idAv, basAv, nAv) = (s.ident, s.basId, s.pileId.len)
  s.basId = nAv
  try:
    for (k, v) in o.st.opts:
      if k == "EXECUTE AS" and v != "CALLER": s.nouvelleIdentite(Ident(user: s.db.nomPour(o.schema, v), db: s.db))
    body
  finally:
    s.basId = basAv
    s.pileId.setLen nAv
    if s.ident != idAv: s.nouvelleIdentite(idAv)
proc controleModule(s: Sess, st: Stmt) =
  ## la clause EXECUTE AS d'un module que l'on crée
  for (k, v) in st.opts:
    if k != "EXECUTE AS" or v == "CALLER": continue
    if v == "SELF" and not s.estSysadmin and s.contexte(s.db).uid != 1: raise err(15151, "EXECUTE AS SELF n'est accepté que de dbo : nommez l'utilisateur.")
    let r = s.resolve(st.name)
    let q = s.db.nomPour((if r.schema == "": s.schemaDefaut(s.db) else: r.schema), v)
    let p = s.db.secu.princ(q)
    if p == nil or p.typ != 'S': introuvablePrinc("user", q)
    if not s.estSysadmin and s.contexte(s.db).uid != p.id and not s.aBase("CONTROL", s.db) and not s.db.secu.perms.anyIt(it.cls == 'P' and it.maj == p.id and it.st != 'D' and it.who in s.contexte(s.db).roles and it.perm in ["IMPERSONATE", "CONTROL"]): introuvablePrinc("user", q)

