# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- serveurs liés : noms à quatre éléments, OPENQUERY, EXEC … AT, procédures distantes ----
# Le distant est un serveur qui parle TDS : un SQL Server, ou un autre exemplaire de ce programme. Chaque session garde ses
# connexions. Le moteur est rendu aux autres sessions pendant l'attente du réseau : un serveur peut ainsi se lier à lui-même.
# Au milieu d'une transaction, une écriture distante y engage le serveur lié : voir reparties.nim.
const SchLie = "$srv"
type
  AccesLie = tuple[local: string, moi: bool, util, mdp: string]        ## local vide : tous les comptes
  FicheLie = object
    nom, produit, fournisseur, source, chaine, catalogue: string
    options: Table[string, string]
    acces: seq[AccesLie]
proc lireFiche(o: Obj): FicheLie =
  result.nom = o.name
  for l in voiler(o.pf, o.id).split('\1'):
    let c = l.split('\2')
    case c[0]
    of "produit": result.produit = c[1]
    of "fournisseur": result.fournisseur = c[1]
    of "source": result.source = c[1]
    of "chaine": result.chaine = c[1]
    of "catalogue": result.catalogue = c[1]
    of "option": result.options[c[1]] = c[2]
    of "acces": result.acces.add (c[1], c[2] == "1", c[3], c[4])
    else: discard
proc ecrireFiche(s: Sess, f: FicheLie, vieux: Obj) =
  ## le mot de passe distant doit pouvoir être relu : il est voilé dans les fichiers, pas chiffré
  var l = @["produit\2" & f.produit, "fournisseur\2" & f.fournisseur, "source\2" & f.source, "chaine\2" & f.chaine, "catalogue\2" & f.catalogue]
  for k, v in f.options: l.add "option\2" & k & "\2" & v
  for a in f.acces: l.add ["acces", a.local, $ord(a.moi), a.util, a.mdp].join("\2")
  let o = Obj(id: (if vieux != nil: vieux.id else: newId()), k: oLie, schema: SchLie, name: f.nom, created: (if vieux != nil: vieux.created else: nowTicks()), modified: nowTicks())
  o.pf = voiler(l.join("\1"), o.id)
  s.atomic: s.addObj(srv.dbs["master"], o)
proc vrai(f: FicheLie, option: string, defaut: bool): bool = (if option in f.options: f.options[option] in ["true", "on", "1"] else: defaut)
proc objLie(nom: string): Obj =
  result = srv.dbs["master"].objs.getOrDefault(okey(SchLie, nom))
  if result == nil or result.k != oLie: raise err(7202, "Could not find server '" & nom & "' in sys.servers. Verify that the correct server name was specified. If necessary, execute the stored procedure sp_addlinkedserver to add the server to sys.servers.")

proc crochets(n: string): string = "[" & n.replace("]", "]]") & "]"
proc litteral(v: Value, t: SqlType): string =
  ## une valeur écrite pour le serveur distant
  if v.isNull: return "NULL"
  case v.kind
  of vInt: $v.i
  of vFloat: (let x = formatFloat(v.f, ffScientific, 17); if t.id == tReal: "cast(" & x & " as real)" else: x)
  of vDec: $v.d
  of vBin: (if t.id == tGuid: "'" & toStr(v, t) & "'" else: "0x" & v.s[].toHex)
  of vStr: "N'" & v.s[].replace("'", "''") & "'"
  of vDT, vDto:
    let tt = (if t.id in Dates: t elif v.kind == vDto: ty(tDTO, 0, 0, 7) else: ty(tDateTime2, 0, 0, 7))
    # 126 : ISO avec T, compris quel que soit le réglage de langue
    "cast('" & (case tt.id
      of tDate: dtStyle(v.i, tDate, 0, 23, 0)
      of tTime: toStr(v, tt)
      of tDTO: toStr(v, tt)
      else: dtStyle(v.i, tt.id, (if tt.id == tDateTime2: tt.scale else: 3), 126, 0)) & "' as " & tt.typeName & ")"
  else: "NULL"

proc oublierLien(s: Sess, nom: string) =
  let k = lc(nom)
  if k in s.liens:
    if s.liens[k].engage and s.tran > 0: s.doomed = true          # sa part de la transaction est perdue
    s.liens[k].c.close; s.liens.del k
proc fermerLiens*(s: Sess) =
  for l in s.liens.values: l.c.close
  s.liens.clear
proc attendreReseau(s: Sess, l: Lien, limite: int) =
  ## avant chaque paquet : rend le moteur tant que rien n'est arrivé
  if l.c.net.apercu != -1: return
  let m = mode
  rendreMoteur()
  var stop = ""
  let t0 = getMonoTime()
  try:
    while l.c.net.apercu == -1:
      if pret(l.c.net.sock.getFd, 100) < 0: (stop = "fermée"; break)
      if limite > 0 and (getMonoTime() - t0).inSeconds >= limite: (stop = "délai"; break)
      if s.cancelReq: (stop = "arrêt"; break)
      if s.poll != nil and s.poll(): (stop = "client"; break)
  finally: s.prendre(m == mPartage)
  if stop == "": return
  s.oublierLien(l.nom)                    # la réponse en suspens est perdue avec la connexion
  case stop
  of "délai": raise err(7399, "The linked server \"" & l.nom & "\" did not answer within " & $limite & " seconds (option 'query timeout').")
  of "arrêt": s.arret
  of "fermée": raise err(7390, "The connection to the linked server \"" & l.nom & "\" was lost.")
  else: (s.cancel = true; raise err(0, "Annulé par le client", 11))
proc lien(s: Sess, nom: string): Lien =
  ## connexion de cette session au serveur lié, ouverte au premier besoin
  let o = objLie(nom)
  let f = lireFiche(o)
  let k = lc(nom)
  let moi = s.nomCompte
  if k in s.liens:
    let l = s.liens[k]
    if l.engage and not ciEq(l.compte, moi): raise err(7391, "Le serveur lié « " & nom & " » est entré dans la transaction sous un autre compte.")
    if (l.quand == o.modified or l.engage) and ciEq(l.compte, moi) and l.c.net.apercu == -1: return l
    let perdu = l.engage and s.tran > 0
    s.oublierLien(nom)
    if perdu: raise err(7390, "The connection to the linked server \"" & nom & "\" was lost: the distributed transaction can only be rolled back.")
  var qui: AccesLie
  var ok = false
  for a in f.acces: (if a.local == "" and not ok or a.local != "" and ciEq(a.local, moi): (qui = a; ok = true; (if a.local != "": break)))
  if not ok: raise err(7416, "Access to the remote server is denied because no login-mapping exists. (sp_addlinkedsrvlogin)")
  var (util, mdp) = (qui.util, qui.mdp)
  if qui.moi:
    # seul le compte de serveur.ini a un mot de passe connu : les autres ne sont gardés que hachés
    if not ciEq(moi, srv.cfg.user): raise err(7416, "@useself = true n'est possible que pour « " & srv.cfg.user & " » : les autres mots de passe ne sont gardés que hachés. Donnez @rmtuser et @rmtpassword à sp_addlinkedsrvlogin.")
    (util, mdp) = (srv.cfg.user, srv.cfg.password)
  var h = (if f.source == "": f.nom else: f.source)
  if h.toLowerAscii.startsWith("tcp:"): h = h[4 .. ^1]
  if '\\' in h: raise err(7303, "Le serveur lié \"" & nom & "\" vise une instance nommée (« " & h & " ») : donnez plutôt son port, @datasrc = 'machine,port'.")
  var port = 1433
  if ',' in h: (let q = h.split(','); h = q[0]; port = (try: parseInt(q[1].strip) except ValueError: raise err(7303, "Port incorrect dans « " & f.source & " ».")))
  var (chiffrer, confiance) = ("", false)
  for x in f.chaine.split(';'):
    let q = x.split('=', 1)
    if q.len < 2: continue
    let v = q[1].strip.toLowerAscii
    case q[0].strip.toLowerAscii.replace(" ", "")
    of "encrypt": chiffrer = (if v in ["yes", "true", "mandatory", "1"]: "exige" elif v == "strict": "strict" elif v in ["no", "false", "optional", "0"]: "auto" else: v)
    of "trustservercertificate": confiance = v in ["yes", "true", "1"]
    else: discard
  let l = Lien(nom: f.nom, compte: moi, quand: o.modified)
  let m = mode
  var pb = ""
  rendreMoteur()
  try:
    try: l.c = connect(h.strip, port, util, mdp, f.catalogue, "Serveur SQL Nim " & VersionProduit & " (serveur lié)", chiffrer, confiance)
    except CatchableError as e: pb = e.msg
  finally: s.prendre(m == mPartage)
  if pb != "": raise err(7303, "Cannot initialize the data source object of OLE DB provider \"TDS\" for linked server \"" & f.nom & "\". " & pb)
  let limite = (try: parseInt(f.options.getOrDefault("query timeout", "600")) except ValueError: 600)
  let ses = s
  l.c.attente = proc() = ses.attendreReseau(l, (if limite == 0: 600 else: limite))
  l.compatible = f.vrai("collation compatible", false)
  l.rpc = f.vrai("rpc out", false)
  l.sansDtc = f.options.getOrDefault("remote proc transaction promotion", "true") in ["false", "off", "0"]
  l.lecture = f.vrai("data access", true)
  l.unTemps = f.vrai("one phase commit", false)
  s.liens[k] = l
  l
type Rendu = object
  rels: seq[Rel]
  n: int64                     ## lignes touchées, selon le dernier compte reçu
proc appeler(s: Sess, l: Lien, sql: string, infos = false): Rendu =
  ## exécute un lot sur le serveur lié
  var r: Rendu
  var pb: SqlErr
  let ses = s
  l.c.brut = proc(cols: seq[ColBrut], x: sink Row) =
    if cols.len > 0:
      let q = relOf(@[])
      for c in cols: q.cols.add RCol(name: c.nom, typ: c.t, nullable: c.nul)
      r.rels.add q
    else:
      ses.check
      r.rels[^1].rows.add x
  try:
    l.c.exec(sql, proc(e: sink Ev) =
      case e.k
      of evErr: (if pb == nil: pb = err(e.num, e.msg & " (serveur lié " & l.nom & ")", max(11, min(e.sev, 18))))
      of evInfo: (if infos and e.num != 5701 and e.num != 5703: ses.sink.info(e.num, 1, e.sev, e.msg, e.line, e.prc))
      of evDone: r.n = e.n
      else: discard)
  except IOError, OSError, TlsErr:
    let m = getCurrentExceptionMsg()
    s.oublierLien(l.nom)
    raise err(7390, "The connection to the linked server \"" & l.nom & "\" was lost: " & m)
  except SqlErr as e: (s.oublierLien(l.nom); raise e)
  finally: l.c.brut = nil
  if pb != nil:
    if l.engage and s.tran > 0 and not s.doomed:
      # l'erreur a-t-elle annulé la transaction de l'autre côté ?
      l.engage = false
      let q = (try: s.appeler(l, "select @@trancount, xact_state()") except SqlErr: Rendu())
      l.engage = lc(l.nom) in s.liens
      if q.rels.len == 0 or q.rels[0].rows[0][0].i != 1 or q.rels[0].rows[0][1].i != 1: s.doomed = true
    raise pb
  r
proc engager(s: Sess, l: Lien)
proc nomDistant(d: seq[string]): string = d[1 .. 3].mapIt(if it == "": "" else: crochets(it)).join(".")
proc colonnesDistantes(s: Sess, l: Lien, d: seq[string]): seq[RCol] =
  let k = lc(d[1 .. 3].join("\1"))
  if k in l.metas and (getMonoTime() - l.metas[k].quand).inSeconds < 5: return l.metas[k].cols
  if s.repartie and s.tran > 0 and s.dry == 0: s.engager(l)
  let r = (try: s.appeler(l, "select * from " & nomDistant(d) & " where 1 = 0") except SqlErr as e:
    (if e.num == 208: raise err(7314, "The OLE DB provider \"TDS\" for linked server \"" & l.nom & "\" does not contain the table \"" & d[1 .. 3].join(".") & "\". The table either does not exist or the current user does not have permissions on that table.") else: raise e))
  result = r.rels[0].cols
  l.metas[k] = (getMonoTime(), result)
proc lireDistant(s: Sess, d: seq[string], need: HashSet[string], preds: seq[Pred], alias: string): Rel =
  ## lit une table distante : seulement les colonnes utiles, et les lignes que retiennent les conditions que le distant juge comme nous
  let l = s.lien(d[0])
  if not l.lecture: raise err(7411, "Server '" & l.nom & "' is not configured for DATA ACCESS.")
  let cs = s.colonnesDistantes(l, d)
  var gardees: seq[RCol]
  for c in cs: (if "*" in need or lc(c.name) in need: gardees.add c)
  if gardees.len == 0: gardees.add cs[0]
  if s.dry > 0: return relOf(gardees)
  var ou: seq[string]
  for x in s.cherchables(preds, alias):
    let c = cs.filterIt(ciEq(it.name, x.nom))
    if c.len != 1 or c[0].typ.id in {tXml, tText, tNText, tImage, tVariant, tFloat, tReal}: continue
    # deux serveurs peuvent ne pas ranger les textes de la même façon : ils ne se comparent là-bas que si l'option l'assure
    if c[0].typ.id in Strs + {tGuid} and not l.compatible: continue
    var bon = true
    for i, a in x.e.a: (if i != x.pos and (a.typ.id in Strs) != (c[0].typ.id in Strs): bon = false)
    if not bon: continue
    let n = crochets(c[0].name)
    proc lit(a: Expr): string = litteral(a.val, a.typ)
    case x.e.k
    of ekBin:
      let op = (if x.pos == 0: x.e.op else: (case x.e.op
        of "<": ">"
        of ">": "<"
        of "<=": ">="
        of ">=": "<="
        else: "="))
      ou.add n & " " & op & " " & lit(x.e.a[1 - x.pos])
    of ekBetween: ou.add n & " between " & lit(x.e.a[1]) & " and " & lit(x.e.a[2])
    else: discard
  s.stat("lie" & lc(d.join(".")), "Lecture distante", d.join(".")):
    let r = s.appeler(l, "select " & gardees.mapIt(crochets(it.name)).join(", ") & " from " & nomDistant(d) & (if ou.len > 0: " where " & ou.join(" and ") else: ""))
    result = r.rels[0]
    if n != nil: (n.read += result.rows.len; n.outp += result.rows.len; n.detail = (if ou.len > 0: "filtré là-bas : " & ou.join(" et ") else: "table entière"))
proc openQuery(s: Sess, nom, sql: string): Rel =
  let k = lc(nom) & "\1" & sql
  if k notin s.lusLies:            # la requête est décrite, puis lue : elle ne part qu'une fois
    let l = s.lien(nom)
    if not l.lecture: raise err(7411, "Server '" & l.nom & "' is not configured for DATA ACCESS.")
    if s.repartie: s.engager(l)
    s.stat("oq" & k, "Requête distante", nom):
      let r = s.appeler(l, sql)
      if r.rels.len == 0: raise err(7357, "Cannot process the object \"" & short(sql, 100) & "\". The OLE DB provider \"TDS\" for linked server \"" & l.nom & "\" indicates that either the object has no columns or the current user does not have permissions on that object.")
      s.lusLies[k] = r.rels[0]
      if n != nil: (n.read += r.rels[0].rows.len; n.outp += r.rels[0].rows.len)
  let r = s.lusLies[k]
  if s.dry > 0: relOf(r.cols) else: Rel(cols: r.cols, rows: r.rows)

proc envoyerRels(s: Sess, r: Rendu) = (for x in r.rels: s.sendRel(x))
proc textePour(s: Sess, st: Stmt, l: Lien): string =
  ## l'instruction telle qu'écrite, noms à quatre éléments raccourcis, variables déclarées avec leur valeur
  var noms: seq[seq[string]]             ## tels qu'écrits
  var vers: seq[string]
  proc table(t: Src, ctes: seq[string]) =
    if t == nil: return
    table(t.l, ctes); table(t.r, ctes)
    case t.k
    of tsName:
      if t.parts.len == 1 and (lc(t.parts[0]) in ctes): return
      let d = s.distant(t.parts)
      if d.len == 0:
        if t == st.tgt or t.parts.len == 1 and st.frm.len > 0: return       # alias du FROM
        raise err(50000, "« " & t.parts.join(".") & " » est local : une modification distante ne se joint pas à une table d'ici. Copiez-la dans une table distante, ou lisez le distant dans une table temporaire.")
      if not ciEq(d[0], l.nom): raise err(50000, "Une modification distante ne vise qu'un seul serveur lié.")
      if noms.allIt(it != t.parts): (noms.add t.parts; vers.add nomDistant(d))
    of tsVar: raise err(50000, "Une variable table ne peut pas servir dans une modification distante.")
    of tsFunc: (if t.parts.len > 1 or lc(t.parts[0]) notin ["string_split", "openjson", "generate_series"]: raise err(50000, "La fonction « " & t.parts.join(".") & " » ne peut pas servir dans une modification distante."))
    else: discard
  proc requete(q: Select, ctes: seq[string]) =
    if q == nil: return
    var c = ctes
    for x in q.ctes: (c.add lc(x.name); requete(x.sel, c))
    requete(q.l, c); requete(q.r, c)
    for t in q.frm: (table(t, c); (if t.sel != nil: requete(t.sel, c)))
    proc ex(e: Expr) = walk(e, proc(x: Expr): bool = (if x.sel != nil: requete(x.sel, c)); true)
    for e in [q.where, q.having]: ex(e)
    for i in q.items: ex(i.e)
  var c: seq[string]
  for x in st.ctes: (c.add lc(x.name); requete(x.sel, c))
  for t in st.frm: (table(t, c); (if t.sel != nil: requete(t.sel, c)))
  table(st.tgt, c)
  for e in @[st.where] & st.sets.mapIt(it.e) & st.output.mapIt(it.e):
    walk(e, proc(x: Expr): bool =
      if x.sel != nil: requete(x.sel, c)
      if x.k == ekFunc and x.parts.len > 1: raise err(50000, "La fonction « " & x.parts.join(".") & " » est locale : elle ne peut pas servir dans une modification distante.")
      true)
  if st.outInto != nil: raise err(50000, "OUTPUT … INTO n'est pas possible dans une modification distante.")
  let src = st.src[]
  let ts = tokenize(src)
  var i = 0
  while i < ts.len and ts[i].pos < st.pos: inc i
  var fait: HashSet[string]
  var ecrit = st.pos
  var corps, tete = ""
  while i < ts.len and ts[i].k != tkEof and ts[i].pos < st.fin:
    let t = ts[i]
    if t.k == tkVar:
      if t.s.startsWith("@@"): raise err(50000, t.s & " ne peut pas servir dans une modification distante.")
      if not fait.containsOrIncl(lc(t.s)):
        let b = s.findVar(lc(t.s))
        tete.add "declare " & t.s & " " & b.t.typeName & " = " & litteral(b.v, b.t) & "; "
    elif t.k in {tkId, tkQid} and (i == 0 or ts[i - 1].s != "."):
      for q, n in noms:
        var (j, ok) = (i, true)
        for k, p in n:
          if p != "":
            if j < ts.len and ts[j].k in {tkId, tkQid} and ciEq(ts[j].s, p): inc j else: (ok = false; break)
          if k < n.high: (if j < ts.len and ts[j].s == "." and ts[j].k == tkOp: inc j else: (ok = false; break))
        if ok:
          corps.add src[ecrit ..< t.pos] & vers[q]
          ecrit = ts[j - 1].fin; i = j - 1
          break
    inc i
  corps.add src[ecrit ..< st.fin]
  tete & corps
proc modifierDistant(s: Sess, st: Stmt, d: seq[string], cmd: int) =
  ## UPDATE, DELETE : l'instruction s'exécute là-bas
  if st.s != "": raise err(50000, "WHERE CURRENT OF ne vise pas une table distante.")
  let l = s.lien(d[0])
  s.engager(l)
  let r = s.appeler(l, (if l.engage: "set nocount off; " & s.textePour(st, l) else: "set nocount off; set xact_abort on; " & s.textePour(st, l) & "\nset xact_abort off"))
  s.envoyerRels(r)
  s.rowcount = r.n.int
  s.sink.done((if s.nocount: -1 else: s.rowcount), cmd)
proc insererDistant(s: Sess, st: Stmt, d: seq[string]) =
  ## INSERT : la source est calculée ici, les lignes partent par paquets dans une seule transaction distante
  let l = s.lien(d[0])
  s.engager(l)
  if st.output.len > 0: raise err(405, "A remote table cannot be used as a DML target in a statement which includes an OUTPUT clause or a nested DML statement.")
  var debut = "insert into " & nomDistant(d)
  if st.cols.len > 0: debut.add " (" & st.cols.mapIt(crochets(it)).join(", ") & ")"
  if st.flag: (let r = s.appeler(l, debut & " default values"); s.rowcount = r.n.int; s.sink.done((if s.nocount: -1 else: 1), 0xC3); return)
  var lignes: seq[string]
  var total = 0
  var ouvert = false
  var taille = 0
  proc partir() =
    if lignes.len == 0: return
    discard s.appeler(l, (if ouvert: "" elif l.engage: "set nocount on; save tran [$ins]; " else: "set xact_abort on; set nocount on; begin tran; ") & debut & " values " & lignes.join(","))
    ouvert = true
    total += lignes.len; lignes = @[]; taille = 0
  proc ajouter(x: string) =
    lignes.add "(" & x & ")"; taille += x.len
    if lignes.len >= 1000 or taille > 400_000: partir()
  try:
    if st.exec == nil and st.sel.frm.len == 1 and st.sel.frm[0].k == tsValues and st.sel.items.len == 0:
      let (sc, c) = (s.withScope(st), newCtx(s))
      for x in st.sel.frm[0].rows: ajouter x.mapIt(if it.k == ekSlot: "DEFAULT" else: (let ce = s.compile(it, sc); litteral(ce.f(c), ce.t))).join(", ")
    else:
      var rs: seq[Rel]
      if st.exec != nil:
        let k = CapSuivi(suite: s.sink)
        let av = s.sink
        s.sink = k
        try: s.runStmts(@[st.exec]) finally: s.sink = av
        rs = k.rels
      else: rs = @[s.masquer(s.execSelect(st.sel, s.withScope(st), newCtx(s)))]
      for r in rs:
        for i in 0 ..< r.rows.len:
          let x = r.rows[i]
          var o: seq[string]
          for j, c in r.cols: o.add litteral(x[j], c.typ)
          ajouter o.join(", ")
    partir()
    if ouvert: discard s.appeler(l, (if l.engage: "set nocount off" else: "commit; set xact_abort off; set nocount off"))
  except SqlErr as e:
    if lc(l.nom) in s.liens: (try: discard s.appeler(l, (if l.engage: (if ouvert: "if @@trancount > 0 rollback tran [$ins]; " else: "") & "set nocount off" else: "if @@trancount > 0 rollback; set xact_abort off; set nocount off")) except SqlErr: discard)
    raise e
  s.rowcount = total
  s.sink.done((if s.nocount: -1 else: total), 0xC3)
proc appelDistant(s: Sess, d: seq[string], args: seq[Arg]): int =
  ## EXEC serveur.base.schéma.procédure
  let l = s.lien(d[0])
  if not l.rpc: raise err(7411, "Server '" & l.nom & "' is not configured for RPC. (exec sp_serveroption '" & l.nom & "', 'rpc out', 'true')")
  if not l.sansDtc: s.engager(l)
  var tete = "declare @$r int; "
  var pa: seq[string]
  var so: seq[int]
  for i, a in args:
    if a.box != nil and a.box.tbl != nil: raise err(50000, "Un paramètre table ne se passe pas à une procédure distante.")
    let nom = (if a.name == "": "" else: a.name & " = ")
    if a.box != nil and a.v.kind != vNull or a.box != nil:
      tete.add "declare @$p" & $i & " " & a.t.typeName & " = " & litteral(a.v, a.t) & "; "
      pa.add nom & "@$p" & $i & " output"; so.add i
    elif a.t.id == tTable: pa.add nom & "default"
    elif a.v.kind in {vDT, vDto}: (tete.add "declare @$p" & $i & " " & a.t.typeName & " = " & litteral(a.v, a.t) & "; "; pa.add nom & "@$p" & $i)       # EXEC n'accepte pas d'expression
    else: pa.add nom & litteral(a.v, a.t)
  var r = s.appeler(l, tete & "exec @$r = " & nomDistant(d) & " " & pa.join(", ") & "; select @$r as [$r]" & so.mapIt(", @$p" & $it & " as [$p" & $it & "]").join, infos = true)
  let fin = r.rels.pop
  s.envoyerRels(r)
  for j, i in so: args[i].box.v = nu(convertTo(fin.rows[0][j + 1], fin.cols[j + 1].typ, args[i].box.t))
  if fin.rows[0][0].isNull: 0 else: fin.rows[0][0].i.int
proc executerA(s: Sess, st: Stmt) =
  ## EXEC ('texte' [, valeurs des ?]) AT serveur
  let l = s.lien(st.name[0])
  if not l.rpc: raise err(7411, "Server '" & l.nom & "' is not configured for RPC. (exec sp_serveroption '" & l.nom & "', 'rpc out', 'true')")
  if not l.sansDtc: s.engager(l)
  let t = s.evalScalar(st.e, ty(tNVarchar, -1))
  if t.isNull: return
  var vals: seq[string]
  for e in st.es: (let ce = s.compile(e, nil); vals.add litteral(ce.f(newCtx(s)), ce.t))
  var sql = ""
  if vals.len == 0: sql = t.s[]
  else:
    var (g, k) = ('\0', 0)
    for c in t.s[]:
      if g != '\0': (if c == g: g = '\0')
      elif c in {'\'', '"', '['}: g = (if c == '[': ']' else: c)
      if c == '?' and g == '\0':
        if k >= vals.len: raise err(7215, "Could not execute statement on remote server '" & l.nom & "': il manque une valeur pour « ? ».")
        sql.add vals[k]; inc k
      else: sql.add c
  let r = s.appeler(l, sql, infos = true)
  s.envoyerRels(r)
  s.rowcount = r.n.int
  if r.rels.len == 0: s.sink.done((if s.nocount: -1 else: s.rowcount), 0xE0)

# ---- gestion ----
proc gererLies(s: Sess, nm: string, a: proc(i: int, n: string): string, donne: proc(i: int, n: string): bool): bool =
  ## sp_addlinkedserver et ses voisines ; faux si ce n'en est pas une
  if nm notin ["sp_addlinkedserver", "sp_addlinkedsrvlogin", "sp_droplinkedsrvlogin", "sp_dropserver", "sp_serveroption", "sp_testlinkedserver"]: return false
  if nm != "sp_testlinkedserver" and not s.estSysadmin: s.interdit
  let n = a(0, (case nm
    of "sp_addlinkedsrvlogin", "sp_droplinkedsrvlogin": "@rmtsrvname"
    of "sp_testlinkedserver": "@servername"
    else: "@server"))
  if n == "": raise err(201, "Procedure or function '" & nm & "' expects parameter '@server', which was not supplied.")
  case nm
  of "sp_addlinkedserver":
    if okey(SchLie, n) in srv.dbs["master"].objs or ciEq(n, srv.cfg.serverName): raise err(15028, "The server '" & n & "' already exists.")
    var f = FicheLie(nom: n, produit: a(1, "@srvproduct"), fournisseur: a(2, "@provider"), source: a(3, "@datasrc"), chaine: a(5, "@provstr"), catalogue: a(6, "@catalog"))
    let p = f.fournisseur.toUpperAscii
    if p != "" and not (p.startsWith("SQLNCLI") or p.startsWith("MSOLEDBSQL") or p in ["SQLOLEDB", "TDS"]): raise err(7403, "The OLE DB provider \"" & f.fournisseur & "\" has not been registered. (Un serveur lié est ici un serveur SQL joint par TDS : SQLNCLI, MSOLEDBSQL.)")
    f.acces.add ("", true, "", "")            # comme SQL Server : chacun se présente sous son propre compte
    s.ecrireFiche(f, nil)
  of "sp_testlinkedserver": discard s.appeler(s.lien(n), "select 1")
  else:
    let o = objLie(n)
    var f = lireFiche(o)
    case nm
    of "sp_dropserver":
      if f.acces.anyIt(it.local != "" or not it.moi) and a(1, "@droplogins").toLowerAscii != "droplogins": raise err(15190, "There are still remote logins or linked logins for the server '" & n & "'.")
      s.oublierLien(n)
      s.atomic: s.delObj(srv.dbs["master"], okey(SchLie, n))
    of "sp_serveroption":
      let k = a(1, "@optname").toLowerAscii
      if k notin ["collation compatible", "data access", "rpc", "rpc out", "query timeout", "connect timeout", "remote proc transaction promotion", "one phase commit", "use remote collation", "collation name", "lazy schema validation", "name", "dist", "pub", "sub"]: raise err(15600, "An invalid parameter or option was specified for procedure 'sys.sp_serveroption'.")
      if k notin ["collation compatible", "data access", "rpc out", "query timeout", "remote proc transaction promotion", "one phase commit"]: s.sink.info(50000, 1, 0, "Option « " & k & " » enregistrée sans effet.", 1, nm)
      f.options[k] = a(2, "@optvalue").toLowerAscii
      s.ecrireFiche(f, o)
    of "sp_addlinkedsrvlogin":
      let loc = a(2, "@locallogin")
      let moi = (not donne(1, "@useself")) or a(1, "@useself").toLowerAscii in ["true", "1"]
      if loc != "" and compteDe(loc) == nil: raise err(15007, "'" & loc & "' is not a valid login or you do not have permission.")
      f.acces = f.acces.filterIt(not ciEq(it.local, loc))
      f.acces.add (loc, moi, (if moi: "" else: a(3, "@rmtuser")), (if moi: "" else: a(4, "@rmtpassword")))
      s.ecrireFiche(f, o)
    else:
      let loc = a(1, "@locallogin")
      f.acces = f.acces.filterIt(not ciEq(it.local, loc))
      s.ecrireFiche(f, o)
  true
