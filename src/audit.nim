# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- audit : CREATE SERVER AUDIT, SERVER et DATABASE AUDIT SPECIFICATION, sys.fn_get_audit_file ----
# Un audit dit où écrire, une spécification dit quoi. Chaque événement est une ligne JSON d'un fichier .sqlaudit, écrite avant que
# l'instruction ne rende la main. Un événement reste écrit même si la transaction est annulée ensuite.
const
  SchAudit = "$aud"
  SchSpecS = "$auds"
  SchSpecB = "$audb"
  GroupesServeur = ["FAILED_LOGIN_GROUP", "SUCCESSFUL_LOGIN_GROUP", "LOGOUT_GROUP", "AUDIT_CHANGE_GROUP", "SERVER_PRINCIPAL_CHANGE_GROUP", "LOGIN_CHANGE_PASSWORD_GROUP",
    "SERVER_ROLE_MEMBER_CHANGE_GROUP", "SERVER_PERMISSION_CHANGE_GROUP", "SERVER_PRINCIPAL_IMPERSONATION_GROUP", "SERVER_OBJECT_CHANGE_GROUP"]
  GroupesDeux = ["DATABASE_CHANGE_GROUP", "DATABASE_OBJECT_CHANGE_GROUP", "SCHEMA_OBJECT_CHANGE_GROUP", "SCHEMA_OBJECT_ACCESS_GROUP", "DATABASE_PRINCIPAL_CHANGE_GROUP",
    "DATABASE_ROLE_MEMBER_CHANGE_GROUP", "DATABASE_PERMISSION_CHANGE_GROUP", "SCHEMA_OBJECT_PERMISSION_CHANGE_GROUP", "DATABASE_PRINCIPAL_IMPERSONATION_GROUP",
    "BACKUP_RESTORE_GROUP", "DBCC_GROUP", "BATCH_STARTED_GROUP", "BATCH_COMPLETED_GROUP"]
  ActionsBase = ["SELECT", "INSERT", "UPDATE", "DELETE", "EXECUTE", "REFERENCES"]
type
  DefAudit = object
    nom, dest, chemin, echec, guid, filtre: string
    tailleMax: int64                     ## octets ; 0 : sans limite
    fichiers, delai: int                 ## fichiers gardés ; 0 : sans limite
    arretFichiers, actif: bool           ## MAX_FILES : au bout du compte, l'audit échoue au lieu de remplacer le plus ancien
  RegleAudit = tuple[quoi, cls, nom, princ: string]      ## groupe, ou action avec OBJECT, SCHEMA, DATABASE, sa cible et son principal
  SpecAudit = object
    nom, audit: string
    actif: bool
    regles: seq[RegleAudit]
  AuEv* = object                         ## un événement
    act*, perm*, cls*: string            ## action sur 4 lettres au plus ; permission employée ; classe de l'objet
    groupes*: seq[string]
    ok*: bool
    d*: Db
    oid*: int
    schema*, nom*, cible*, info*, texte*, qui*: string
    us*, rendues*: int64
  Ecrivain = ref object
    def: DefAudit
    id: int
    f: File
    chemin: string
    taille: int64
    n: int
    panne: string
  RegleActive = tuple[e: Ecrivain, d: int, r: RegleAudit]
var
  ecrivains: Table[string, Ecrivain]
  regles: seq[RegleActive]
  auPret: bool                           ## les règles ci-dessus sont à jour
  auVide: bool                           ## aucune règle active : rien à faire
  vAudit: Lock
initLock(vAudit)

proc lireAudit(o: Obj): DefAudit =
  let c = o.pf.split('\2')
  DefAudit(nom: o.name, dest: c[0], chemin: c[1], echec: c[2], guid: c[3], filtre: c[4], tailleMax: parseBiggestInt(c[5]), fichiers: parseInt(c[6]), delai: parseInt(c[7]), arretFichiers: c[8] == "1", actif: c[9] == "1")
proc ecrireAudit(d: DefAudit): string =
  [d.dest, d.chemin, d.echec, d.guid, d.filtre, $d.tailleMax, $d.fichiers, $d.delai, $ord(d.arretFichiers), $ord(d.actif)].join("\2")
proc lireSpec(o: Obj): SpecAudit =
  let l = o.pf.split('\1')
  let c = l[0].split('\2')
  result = SpecAudit(nom: o.name, audit: c[0], actif: c[1] == "1")
  for x in l[1 .. ^1]: (let q = x.split('\2'); result.regles.add (q[0], q[1], q[2], q[3]))
proc ecrireSpec(x: SpecAudit): string =
  result = x.audit & "\2" & $ord(x.actif)
  for r in x.regles: result.add "\1" & [r.quoi, r.cls, r.nom, r.princ].join("\2")

proc dossierAudit(chemin: string): string =
  (if chemin.isAbsolute: chemin else: (if srv.cfg.dir == "": getCurrentDir() else: srv.cfg.dir.absolutePath) / (if chemin == "": "audit" else: chemin))
proc fichiersDe(e: Ecrivain): seq[string] =
  for f in walkFiles(dossierAudit(e.def.chemin) / (e.def.nom.multiReplace(("/", "_"), ("\\", "_"), ("*", "_"), ("?", "_"), (":", "_")) & "_" & e.def.guid & "_*.sqlaudit")): result.add f
  result.sort
proc ouvrirFichier(e: Ecrivain) =
  ## fichier suivant de la série ; le plus ancien disparaît si le nombre est limité
  if e.f != nil: (e.f.close; e.f = nil)
  let dos = dossierAudit(e.def.chemin)
  if not dirExists(dos): createDir(dos)
  var l = e.fichiersDe
  if e.def.fichiers > 0 and l.len >= e.def.fichiers:
    if e.def.arretFichiers: raise newException(IOError, "nombre de fichiers atteint (MAX_FILES = " & $e.def.fichiers & ")")
    while l.len >= e.def.fichiers: (removeFile(l[0]); l.delete 0)
  e.chemin = dos / (e.def.nom.multiReplace(("/", "_"), ("\\", "_"), ("*", "_"), ("?", "_"), (":", "_")) & "_" & e.def.guid & "_" & align($(nowUtcTicks() div 10), 18, '0') & ".sqlaudit")
  e.f = open(e.chemin, fmAppend)
  when defined(posix): setFilePermissions(e.chemin, {fpUserRead, fpUserWrite})
  e.taille = 0
proc ligneAudit(s: Sess, v: AuEv, n: int): JsonNode =
  let d = v.d
  var uid = ""
  if d != nil: (try: uid = s.nomUtil(d) except SqlErr: discard)
  %*{"event_time": dtStyle(nowUtcTicks(), tDateTime2, 7, 126, 0), "sequence_number": n, "action_id": v.act, "succeeded": v.ok, "session_id": s.id,
    "session_server_principal_name": (if v.qui != "": v.qui else: s.user), "server_principal_name": (if v.qui != "": v.qui else: s.nomCompte), "database_principal_name": uid,
    "target_principal_name": v.cible, "server_instance_name": srv.cfg.serverName, "database_name": (if d == nil: "" else: d.name), "schema_name": v.schema, "object_id": v.oid, "object_name": v.nom,
    "class_type": v.cls, "statement": v.texte, "additional_information": v.info, "client_ip": s.adresse, "application_name": s.app, "host_name": s.host,
    "duration_milliseconds": v.us div 1000, "response_rows": v.rendues}
const ColsAudit = "event_time D;sequence_number i;action_id;succeeded b;session_id i;session_server_principal_name n?;server_principal_name n?;database_principal_name n?;target_principal_name n?;server_instance_name n?;database_name n?;schema_name n?;object_id i;object_name n?;class_type n?;statement x?;additional_information x?;client_ip n?;application_name n?;host_name n?;duration_milliseconds B;response_rows B;file_name x?;audit_file_offset B"
proc relAudit(): Rel = (result = mkRel(ColsAudit); result.cols[0].typ = ty(tDateTime2, 0, 0, 7))
proc rangee(j: JsonNode, r: Rel, fichier: string, pos: int64): Row =
  for i, c in r.cols:
    if c.name == "file_name": result.add sv(fichier)
    elif c.name == "audit_file_offset": result.add iv(pos)
    else:
      let x = j{c.name}
      result.add (if x == nil: Null elif c.name == "event_time": convertTo(sv(x.getStr), ty(tNVarchar, 40), c.typ) else: (case x.kind
        of JInt: iv(x.getBiggestInt)
        of JBool: bv(x.getBool)
        of JString: (if x.getStr == "": Null else: sv(x.getStr))
        else: Null))
proc filtreVrai(s: Sess, e: Ecrivain, j: JsonNode): bool =
  if e.def.filtre == "": return true
  let r = relAudit()
  var x = rangee(j, r, e.chemin, e.taille)
  let c = newCtx(s)
  c.cur[0] = addr x
  s.compile(parseExprStr(e.def.filtre), Scope(cols: r.cols)).f(c).isTrue
proc noter(s: Sess, e: Ecrivain, v: AuEv, dur = true) =
  ## vAudit requis. Un échec d'écriture suit ON_FAILURE.
  try:
    let j = s.ligneAudit(v, 1)
    if v.act != "AUSC" and not s.filtreVrai(e, j): return
    if e.f == nil or e.def.tailleMax > 0 and e.taille >= e.def.tailleMax: e.ouvrirFichier
    let l = $j & "\n"
    e.f.write l
    e.f.flushFile
    if e.def.delai == 0: sync(e.f, srv.cfg.fsync)
    e.taille += l.len; inc e.n
    e.panne = ""
  except IOError, OSError, SqlErr:
    let m = getCurrentExceptionMsg()
    if e.panne == "": stderr.writeLine "Audit « ", e.def.nom, " » : écriture impossible : ", m
    e.panne = m
    if e.f != nil: (try: e.f.close except IOError: discard)
    e.f = nil
    if not dur: return
    case e.def.echec
    of "FAIL_OPERATION": raise err(33206, "SQL Server Audit failed to write to the audit file of '" & e.def.nom & "' (" & m & "). L'opération est refusée (ON_FAILURE = FAIL_OPERATION).", 17)
    of "SHUTDOWN": (stderr.writeLine "ON_FAILURE = SHUTDOWN : arrêt du serveur."; quit 6)
    else: discard
proc preparerAudit(s: Sess, strict = false) =
  ## vAudit requis : relit les définitions ; strict : un audit qui ne peut pas démarrer est une erreur
  regles = @[]
  let m = srv.dbs["master"]
  var vus: HashSet[string]
  for o in m.objs.values:
    if o.schema != SchAudit: continue
    let k = lc(o.name)
    let d = lireAudit(o)
    vus.incl k
    if not d.actif: (if k in ecrivains: (let e = ecrivains[k]; s.noter(e, AuEv(act: "AUSC", ok: true, cls: "A", nom: o.name, info: "arrêt"), dur = false); (if e.f != nil: e.f.close); ecrivains.del k))
    elif k notin ecrivains or ecrivains[k].def != d:
      if k in ecrivains and ecrivains[k].f != nil: ecrivains[k].f.close
      let e = Ecrivain(def: d, id: o.id)
      ecrivains[k] = e
      s.noter(e, AuEv(act: "AUSC", ok: true, cls: "A", nom: o.name, info: "démarrage"), dur = false)
      if strict and e.panne != "":
        ecrivains.del k
        raise err(33206, "SQL Server Audit failed to create the audit file for '" & o.name & "' (" & e.panne & ").")
  var perdus: seq[string]
  for k, e in ecrivains: (if k notin vus: (perdus.add k; (if e.f != nil: e.f.close)))
  for k in perdus: ecrivains.del k
  proc ajoute(d: Db, base: int, sch: string) =
    for o in d.objs.values:
      if o.schema != sch: continue
      let x = lireSpec(o)
      if x.actif and lc(x.audit) in ecrivains: (for r in x.regles: regles.add (ecrivains[lc(x.audit)], base, r))
  ajoute(m, 0, SchSpecS)
  for d in srv.dbs.values: ajoute(d, d.id, SchSpecB)
  auVide = regles.len == 0
  auPret = true
proc auditActif*(): bool {.inline.} = not (auPret and auVide)
proc auditer(s: Sess, v: AuEv) =
  if not auditActif() or s.auMuet: return
  {.cast(gcsafe).}:
    acquire(vAudit)
    s.auMuet = true                 # évaluer un filtre ou un nom ne doit rien auditer
    defer: (s.auMuet = false; release(vAudit))
    if not auPret: s.preparerAudit
    var faits: seq[Ecrivain]
    for x in regles:
      if x.e in faits or x.d != 0 and (v.d == nil or v.d.id != x.d): continue
      var oui = x.r.quoi in v.groupes
      if not oui and x.d != 0 and v.perm != "" and x.r.quoi == v.perm:
        oui = (case x.r.cls
          of "OBJECT": ciEq(x.r.nom, v.schema & "." & v.nom)
          of "SCHEMA": ciEq(x.r.nom, v.schema)
          else: true)
        if oui and lc(x.r.princ) != "public":
          let p = v.d.secu.princ(x.r.princ)
          let c = s.contexte(v.d)
          oui = p != nil and (p.id in c.roles or p.id == c.uid)
      if oui: (faits.add x.e; s.noter(x.e, v))
proc texteCourant(s: Sess): string =
  if s.instr == nil or s.texteCache: return ""
  let st = s.instr
  st.src[][st.pos ..< min(max(st.pos, st.fin), st.src[].len)].sansSecret
proc auditerAcces(s: Sess, perm: string, d: Db, o: Obj, ok: bool) =
  ## lecture, modification ou exécution d'un objet, une fois par instruction
  if not auditActif() or s.auMuet or o == nil or o.schema.startsWith("$") or s.dry > 0: return
  let act = codePerm(perm)
  let cle = act & $o.id & $ok
  if cle in s.auVus: return
  s.auVus.incl cle
  s.auditer AuEv(act: act, perm: perm, cls: objType(o)[0].strip, groupes: @["SCHEMA_OBJECT_ACCESS_GROUP"], ok: ok, d: d, oid: o.id, schema: o.schema, nom: o.name, texte: s.texteCourant)
proc auditerConnexion*(s: Sess, ok: bool, motif: string) =
  s.auditer AuEv(act: (if ok: "LGIS" else: "LGIF"), cls: "LX", ok: ok, groupes: @[if ok: "SUCCESSFUL_LOGIN_GROUP" else: "FAILED_LOGIN_GROUP"], qui: s.user, info: motif)
proc auditerDepart*(s: Sess) =
  try: s.auditer AuEv(act: "LGO", cls: "LX", ok: true, groupes: @["LOGOUT_GROUP"], qui: s.user)
  except SqlErr: discard
proc auditerLot*(s: Sess, act, sql: string, ok: bool, us = 0'i64) =
  s.auditer AuEv(act: act, cls: "DB", ok: ok, d: s.db, groupes: @[if act == "BST": "BATCH_STARTED_GROUP" else: "BATCH_COMPLETED_GROUP"], texte: sql.sansSecret, us: us, rendues: s.rowcount)
proc auditerFin*(s: Sess, act, sql: string, ok: bool, us: int64): bool =
  ## après le lot : l'audit impossible devient l'erreur du lot
  result = ok
  try: s.auditerLot(act, sql, ok, us)
  except SqlErr as e: (s.sink.info(e.num, 1, e.sev, e.msg, 1, ""); result = false)

# ---- définitions ----
proc trouverAudit(nom: string): Obj = srv.dbs["master"].objs.getOrDefault(okey(SchAudit, nom))
proc auditChange(s: Sess) =
  auPret = false
  s.undo.add Undo(k: uProc, p: proc() = auPret = false)
proc tailleDe(v: string): int64 =
  let q = strutils.splitWhitespace(v.toUpperAscii)
  if q.len == 0 or q[0] in ["UNLIMITED", "0"]: return 0
  let n = (try: parseBiggestInt(q[0]) except ValueError: raise err(102, "Incorrect syntax near '" & v & "'.", 15))
  n * (if q.len > 1 and q[1] == "GB": 1 shl 30 elif q.len > 1 and q[1] == "TB": 1 shl 40 else: 1 shl 20)
proc doAudit(s: Sess, st: Stmt) =
  let spec = st.s2.endsWith("SPECIFICATION")
  let base = st.s2.startsWith("DATABASE")
  let d = (if base: s.db else: srv.dbs["master"])
  if not s.estSysadmin and not (if base: s.aBase("CONTROL", d) or s.aBase("ALTER ANY DATABASE AUDIT", d) or s.aServeur("ALTER ANY SERVER AUDIT") else: s.aServeur("ALTER ANY SERVER AUDIT")): s.interdit
  let sch = (if not spec: SchAudit elif base: SchSpecB else: SchSpecS)
  let quoi = (if not spec: "audit" elif base: "database audit specification" else: "server audit specification")
  let nom = st.name[^1]
  let k = okey(sch, nom)
  let vieux = d.objs.getOrDefault(k)
  if st.s == "CREATE" and vieux != nil: raise err((if spec: 33230 else: 33075), "The " & quoi & " '" & nom & "' already exists.")
  if st.s != "CREATE" and vieux == nil:
    if st.flag: return
    raise err(15151, "Cannot " & st.s.toLowerAscii & " the " & quoi & " '" & nom & "', because it does not exist or you do not have permission.")
  proc pose(pf, n: string) =
    let o = Obj(id: (if vieux != nil: vieux.id else: newId()), k: oAud, schema: sch, name: n, created: (if vieux != nil: vieux.created else: nowTicks()), modified: nowTicks(), pf: pf)
    s.atomic:
      if vieux != nil and not ciEq(n, nom): s.delObj(d, k)
      s.addObj(d, o)
      s.auditChange
      acquire(vAudit)
      let muet = s.auMuet
      s.auMuet = true
      try: s.preparerAudit(true)
      finally: (s.auMuet = muet; release(vAudit))
  template exigeArret(actif: bool) = (if actif: raise err(33071, "This command requires " & quoi & " to be disabled. Disable the " & quoi & " and rerun this command. (WITH (STATE = OFF))"))
  var etat = -1
  for (o, v) in st.opts:
    if o == "STATE": etat = (case v.toUpperAscii
      of "ON": 1
      of "OFF": 0
      else: raise err(102, "Incorrect syntax near '" & v & "'.", 15))
  if spec:
    var x = (if vieux != nil: lireSpec(vieux) else: SpecAudit(nom: nom, audit: st.vers))
    if st.s == "DROP": (exigeArret(x.actif); s.atomic: (s.delObj(d, k); s.auditChange)); return
    if st.vers != "" or st.cols.len > 0: exigeArret(x.actif)
    if st.vers != "": x.audit = st.vers
    if trouverAudit(x.audit) == nil: raise err(33073, "Cannot find audit '" & x.audit & "' or audit is not valid.")
    for l in st.cols:
      let q = l.split('\1')               # ADD | DROP, action, classe, nom, principal
      var r: RegleAudit = (q[1], q[2], q[3], q[4])
      if r.cls == "":
        if r.quoi notin GroupesDeux and (base or r.quoi notin GroupesServeur): raise err(33088, "« " & r.quoi & " » n'est pas un groupe d'actions connu ici" & (if base and r.quoi in GroupesServeur: " : il vaut pour le serveur, dans une SERVER AUDIT SPECIFICATION" else: "") & ". Voir sys.dm_audit_actions.", 15)
      else:
        if not base: raise err(33088, "Une SERVER AUDIT SPECIFICATION n'accepte que des groupes d'actions.", 15)
        if r.quoi notin ActionsBase: raise err(33088, "Action « " & r.quoi & " » inconnue : SELECT, INSERT, UPDATE, DELETE, EXECUTE ou REFERENCES.", 15)
        if r.cls == "OBJECT":
          var p = initParser(r.nom)
          let n = p.qname
          let o = s.findObj(n)
          if o == nil: raise err(15151, "Cannot find the object '" & r.nom & "', because it does not exist or you do not have permission.")
          r.nom = o.schema & "." & o.name
        elif r.cls == "SCHEMA" and d.schemaId(r.nom) == 0: raise err(15151, "Cannot find the schema '" & r.nom & "', because it does not exist or you do not have permission.")
        elif r.cls == "DATABASE" and not ciEq(r.nom, d.name): raise err(15151, "Cannot find the database '" & r.nom & "', because it does not exist or you do not have permission.")
        if d.secu.princ(r.princ) == nil: raise err(15151, "Cannot find the user '" & r.princ & "', because it does not exist or you do not have permission.")
      let i = x.regles.find(r)
      if q[0] == "ADD": (if i < 0: x.regles.add r)
      elif i >= 0: x.regles.delete i
      else: raise err(33089, "La spécification ne contient pas « " & r.quoi & (if r.nom != "": " ON " & r.nom else: "") & " ».")
    if etat >= 0: x.actif = etat == 1
    pose(ecrireSpec(x), nom)
  else:
    var a = (if vieux != nil: lireAudit(vieux) else: DefAudit(nom: nom, dest: "FILE", echec: "CONTINUE", delai: 1000))
    if st.s == "DROP": (exigeArret(a.actif); s.atomic: (s.delObj(d, k); s.auditChange)); return
    if st.s == "CREATE":
      var b: array[16, byte]
      discard urandom(b)
      var h = ""
      for x in b: h.add toHex(x.int, 2)
      a.guid = [h[0 .. 7], h[8 .. 11], h[12 .. 15], h[16 .. 19], h[20 .. 31]].join("-")
    var nn = nom
    if st.vers != "" or st.e != nil or st.percent or st.opts.anyIt(it.k notin ["STATE"]): exigeArret(a.actif)
    for (o, v) in st.opts:
      case o
      of "DEST": a.dest = v
      of "FILEPATH": a.chemin = v.replace("\\", "/")
      of "MAXSIZE": a.tailleMax = tailleDe(v)
      of "MAX_ROLLOVER_FILES", "MAX_FILES":
        a.fichiers = (if v.toUpperAscii == "UNLIMITED": 0 else: (try: parseInt(v) except ValueError: raise err(102, "Incorrect syntax near '" & v & "'.", 15)))
        a.arretFichiers = o == "MAX_FILES"
      of "RESERVE_DISK_SPACE": (if v.toUpperAscii == "ON": s.sink.info(50000, 1, 0, "RESERVE_DISK_SPACE accepté sans effet.", st.line, ""))
      of "QUEUE_DELAY": a.delai = (try: parseInt(v) except ValueError: raise err(102, "Incorrect syntax near '" & v & "'.", 15))
      of "ON_FAILURE":
        a.echec = v.toUpperAscii
        if a.echec notin ["CONTINUE", "SHUTDOWN", "FAIL_OPERATION"]: raise err(102, "Incorrect syntax near '" & v & "'.", 15)
      of "AUDIT_GUID": a.guid = v.toUpperAscii.filterIt0(HexDigits + {'-'})
      of "NAME": nn = v
      of "STATE": discard
      else: raise err(102, "Incorrect syntax near '" & o & "'.", 15)
    if a.dest != "FILE": raise err(33000, "TO " & a.dest & " n'est pas pris en charge : l'audit s'écrit dans un fichier, TO FILE (FILEPATH = 'dossier').")
    if a.tailleMax > 0 and a.tailleMax < (2 shl 20): raise err(33001, "MAXSIZE : 2 Mo au moins.")
    if st.percent: a.filtre = ""
    if st.e != nil:
      a.filtre = st.e.text
      discard s.compile(st.e, Scope(cols: relAudit().cols))       # refuse d'emblée une colonne inconnue
    if etat >= 0: a.actif = etat == 1
    if a.actif:
      try: createDir(dossierAudit(a.chemin))
      except OSError, IOError: raise err(33206, "SQL Server Audit failed to create the audit file in '" & dossierAudit(a.chemin) & "' (" & getCurrentExceptionMsg() & ").")
    if nn != nom:
      if trouverAudit(nn) != nil: raise err(33075, "The audit '" & nn & "' already exists.")
      for dd in srv.dbs.values:           # les spécifications suivent
        for o in toSeq(dd.objs.values):
          if o.schema in [SchSpecS, SchSpecB]:
            var x = lireSpec(o)
            if ciEq(x.audit, nom):
              x.audit = nn
              let o2 = Obj(); o2[] = o[]; o2.pf = ecrireSpec(x)
              s.atomic: s.addObj(dd, o2)
    pose(ecrireAudit(a), nn)

proc lireFichiersAudit(s: Sess, motif: string): Rel =
  ## sys.fn_get_audit_file
  s.exigeServeur("CONTROL SERVER")
  result = relAudit()
  var m = motif.replace("\\", "/")
  if not m.isAbsolute: m = dossierAudit(m)
  if m.endsWith("/"): m.add "*"
  if not m.endsWith(".sqlaudit"): m = m.strip(leading = false, chars = {'*'}) & "*.sqlaudit"
  var l: seq[string]
  for f in walkFiles(m): l.add f
  if l.len == 0: raise err(33224, "The specified pattern did not return any files or does not represent a valid file share. Verify the pattern parameter and rerun the command.")
  l.sort
  for f in l:
    var pos = 0'i64
    for x in lines(f):
      s.check
      if x.len > 0:
        try: result.rows.add rangee(parseJson(x), result, f, pos)
        except JsonParsingError, SqlErr: raise err(33225, "Le fichier d'audit '" & f & "' est abîmé à l'octet " & $pos & ".")
      pos += x.len + 1

# ---- ce qu'une instruction a fait ----
proc auditerInstr(s: Sess, st: Stmt, l: seq[Evt], ok: bool, erreur: string) =
  let tx = (if st.opts.anyIt(it.k == "ENCRYPTION"): "" else: st.src[][st.pos ..< min(max(st.pos, st.fin), st.src[].len)].sansSecret)
  template note(a, c: string, g: seq[string], base: Db, sch, n: string, vers = "") =
    s.auditer AuEv(act: a, cls: c, ok: ok, groupes: g, d: base, schema: sch, nom: n, cible: vers, texte: tx, info: erreur)
  case st.k
  of sAudit: note(st.s[0 .. 1], (if st.s2.endsWith("SPECIFICATION"): (if st.s2[0] == 'S': "SA" else: "DA") else: "A"), @["AUDIT_CHANGE_GROUP"], (if st.s2[0] == 'D': s.db else: nil), "", st.name[^1])
  of sBackup, sRestore: note((if st.k == sBackup: "BA" else: "RS"), "DB", @["BACKUP_RESTORE_GROUP"], (let d = findDb(s.nomBase(st)); (if d == nil: s.db else: d)), "", s.nomBase(st))
  of sIgnore: (if st.s2 == "DBCC": note("DBCC", "DB", @["DBCC_GROUP"], s.db, "", ""))
  of sDroit:
    let n = (if st.name.len > 0: st.name[^1] else: "")
    if st.s in ["GRANT", "DENY", "REVOKE"]:
      let a = (if st.s == "GRANT": "G" elif st.s == "DENY": "D" else: "R")
      let serveur = st.s2 in ["LOGIN", "SERVER"] or st.s2 == "" and st.cols.anyIt(it.split('\1')[0] in PermsServeur)
      note(a, (if serveur: "SR" elif st.s2 == "OBJECT": "U" else: "DB"), @[if serveur: "SERVER_PERMISSION_CHANGE_GROUP" elif st.s2 in ["OBJECT", "SCHEMA", "TYPE"]: "SCHEMA_OBJECT_PERMISSION_CHANGE_GROUP" else: "DATABASE_PERMISSION_CHANGE_GROUP"],
        (if serveur: nil else: s.db), (if st.name.len > 1: st.name[^2] else: ""), n, st.names.mapIt(it[0]).join(", "))
    elif st.s == "EXECUTE AS": (if st.s2 != "CALLER": note("IMP", (if st.s2 == "LOGIN": "SL" else: "SU"), @[if st.s2 == "LOGIN": "SERVER_PRINCIPAL_IMPERSONATION_GROUP" else: "DATABASE_PRINCIPAL_IMPERSONATION_GROUP"], (if st.s2 == "LOGIN": nil else: s.db), "", "", (try: toStr(s.evalK(st.e), ty(tNVarchar)) except SqlErr: "")))
    elif st.s == "REVERT": discard
    elif st.s2 in ["ADD", "DROP"] and st.cols.len > 0:
      let serveur = "SERVER" in st.s
      note((if st.s2 == "ADD": "APRL" else: "DPRL"), (if serveur: "SG" else: "RL"), @[if serveur: "SERVER_ROLE_MEMBER_CHANGE_GROUP" else: "DATABASE_ROLE_MEMBER_CHANGE_GROUP"], (if serveur: nil else: s.db), "", n, st.cols[0])
    else:
      let serveur = st.s.endsWith("LOGIN") or "SERVER" in st.s
      let mdp = st.s == "ALTER LOGIN" and st.sets.anyIt(it.alias == "PASSWORD")
      var g = @[if serveur: "SERVER_PRINCIPAL_CHANGE_GROUP" else: "DATABASE_PRINCIPAL_CHANGE_GROUP"]
      if mdp: g.add "LOGIN_CHANGE_PASSWORD_GROUP"
      note((if mdp: "PWC" else: st.s[0 .. 1]), (if st.s.endsWith("LOGIN"): "SL" elif st.s.endsWith("USER"): "SU" elif serveur: "SG" else: "RL"), g, (if serveur: nil else: s.db), "", n)
  else:
    for e in l:
      let g = (case e.genre
        of "DATABASE": "DATABASE_CHANGE_GROUP"
        of "SCHEMA", "PARTITION FUNCTION", "PARTITION SCHEME": "DATABASE_OBJECT_CHANGE_GROUP"
        else: "SCHEMA_OBJECT_CHANGE_GROUP")
      let c = (case e.genre
        of "TABLE": "U"
        of "VIEW": "V"
        of "PROCEDURE": "P"
        of "FUNCTION": "FN"
        of "TRIGGER": "TR"
        of "SEQUENCE": "SO"
        of "SYNONYM": "SN"
        of "INDEX": "IX"
        of "TYPE": "TY"
        of "SCHEMA": "SC"
        of "XML SCHEMA COLLECTION": "SX"
        of "DATABASE": "DB"
        else: "OB")
      note(e.ev[0 .. 1], c, @[g], (if e.genre == "DATABASE": findDb(e.nom) else: e.db), e.schema, e.nom, e.cible)
