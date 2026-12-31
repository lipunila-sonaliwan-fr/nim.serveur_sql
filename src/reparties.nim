# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- transactions réparties : validation en deux temps avec les serveurs liés ----
# Une écriture distante au milieu d'une transaction y engage le serveur lié : il ouvre sa propre transaction sur la même connexion.
# Au COMMIT, chaque engagé met la sienne à l'abri dans son journal et promet de pouvoir la valider (sp_atlas_preparer) ; la décision est
# écrite ici, avec la transaction locale ; puis elle est portée à chacun (sp_atlas_terminer). Après une panne, le coordinateur relit
# reparties.dat et son journal : une décision écrite est une validation, son absence une annulation. Il la porte jusqu'à être entendu.
# Un engagé qui a promis garde ses verrous jusque-là, même s'il redémarre entre-temps (fichiers suspens-….tx).
type
  Reste = object                         ## une transaction dont la décision n'a pas encore été portée à tous
    gt: string
    etat: char                           ## p en cours, c validée, a annulée
    qui: seq[tuple[nom, compte: string]]
var
  restes: seq[Reste]
  vRestes: Lock
  suspendues: Table[string, Sess]        ## transactions promises dont la session a disparu ; moteur exclusif requis
  fantomes: Table[string, Sess]          ## ... retrouvées au démarrage : une session sans client tient leurs verrous
initLock(vRestes)
proc fichierRestes(): string = (if srv.cfg.dir == "": "" else: srv.cfg.dir / "reparties.dat")
proc garderRestes() =
  ## vRestes requis
  let f = fichierRestes()
  if f == "": return
  var b = "reparties1"
  b.wI restes.len
  for r in restes: (b.wS r.gt; b.add r.etat; b.wI r.qui.len; (for q in r.qui: (b.wS q.nom; b.wS q.compte)))
  let h = open(f & ".neuf", fmWrite)
  try: (h.write b; sync(h, srv.cfg.fsync)) finally: h.close
  remplacer(f & ".neuf", f)
proc noterReste(gt: string, etat: char, qui: seq[tuple[nom, compte: string]] = @[]) =
  withLock vRestes:
    var k = -1
    for i, r in restes: (if r.gt == gt: k = i)
    if k < 0: restes.add Reste(gt: gt, etat: etat, qui: qui) else: restes[k].etat = etat
    garderRestes()
proc porte(gt, nom, compte: string) =
  ## ce serveur a entendu la décision
  withLock vRestes:
    for i in countdown(restes.high, 0):
      if restes[i].gt == gt:
        for j in countdown(restes[i].qui.high, 0): (if ciEq(restes[i].qui[j].nom, nom) and ciEq(restes[i].qui[j].compte, compte): restes[i].qui.delete j)
        if restes[i].qui.len == 0: restes.delete i
    garderRestes()
proc noterDecision(s: Sess) = (if s.gtrid != "": (noterReste(s.gtrid, 'c'); s.gtrid = ""))

# ---- côté coordinateur ----
proc engager(s: Sess, l: Lien) =
  ## le serveur lié entre dans la transaction en cours
  if s.tran == 0 or l.engage: return
  if s.prepare != "" : raise err(3930, "The current transaction cannot be committed and cannot support operations that write to the log file. Roll back the transaction.")
  if not l.connu:
    let r = s.appeler(l, "select cast(serverproperty('instance') as nvarchar(64)), cast(serverproperty('deuxtemps') as int)")
    l.connu = true
    if r.rels.len > 0 and not r.rels[0].rows[0][0].isNull:
      l.meme = r.rels[0].rows[0][0].s[] == InstanceId
      l.deux = not r.rels[0].rows[0][1].isNull
  if l.meme: raise err(3910, "Transaction context in use by another session. (le serveur lié « " & l.nom & " » est ce serveur même : ses verrous attendraient les nôtres)")
  if not l.deux:
    if not l.unTemps: raise err(7391, "The operation could not be performed because OLE DB provider \"TDS\" for linked server \"" & l.nom & "\" was unable to begin a distributed transaction. (Ce serveur ne connaît pas notre validation en deux temps, et MS DTC n'est pas pris en charge. L'option 'one phase commit' de sp_serveroption l'accepte en dernier participant, sans garantie si la liaison tombe pendant sa validation.)")
    for k in s.engages: (if k in s.liens and not s.liens[k].deux: raise err(7391, "Un seul serveur sans validation en deux temps peut entrer dans une transaction : « " & s.liens[k].nom & " » y est déjà."))
  discard s.appeler(l, "set transaction isolation level " & (if s.isolation == "SNAPSHOT": "READ COMMITTED" else: s.isolation) & "; begin tran")
  l.engage = true
  s.engages.add lc(l.nom)
proc rompre(s: Sess) =
  ## annulation : fermer la connexion suffit, le serveur lié annule ce qui était ouvert
  let q = s.engages
  s.engages = @[]
  for k in q: (if k in s.liens: (s.liens[k].engage = false; s.liens[k].c.close; s.liens.del k))
proc terminerChez(s: Sess, l: Lien, gt: string, valide: bool) = discard s.appeler(l, "exec sp_atlas_terminer N'" & gt & "', " & $ord(valide))
proc validerEngages(s: Sess) =
  ## COMMIT d'une transaction répartie ; au retour, s.gtrid est à joindre à la validation locale
  let q = s.engages
  for k in q: (if k notin s.liens or not s.liens[k].engage: raise err(8522, "The distributed transaction has been cancelled: the connection to a linked server was lost."))
  let ls = q.mapIt(s.liens[it])
  let deux = ls.filterIt(it.deux)
  let seul = ls.filterIt(not it.deux)
  if deux.len == 1 and seul.len == 0 and s.wal.len == 0 and s.walBase == 0 or deux.len == 0 and s.wal.len == 0 and s.walBase == 0:
    # rien à valider ici : le seul engagé valide directement
    discard s.appeler(ls[0], "commit")
    ls[0].engage = false; s.engages = @[]
    return
  var b: array[16, byte]
  if not urandom(b): raise err(8522, "Aucune source d'aléa pour nommer la transaction.")
  var gt = ""
  for x in b: gt.add toHex(x.int, 2)
  let qui = deux.mapIt((it.nom, it.compte))
  if deux.len > 0: noterReste(gt, 'p', qui)
  s.gtrid = gt
  try:
    for l in deux: discard s.appeler(l, "exec sp_atlas_preparer N'" & gt & "'")
    # le serveur sans deuxième temps passe en dernier : sa réponse fait la décision
    for l in seul: (discard s.appeler(l, "commit"); l.engage = false)
  except SqlErr as e:
    s.gtrid = ""
    if deux.len > 0: noterReste(gt, 'a')
    for l in deux: (if lc(l.nom) in s.liens: (try: (s.terminerChez(l, gt, false); l.engage = false; porte(gt, l.nom, l.compte)) except SqlErr: discard))
    raise err(8522, "The distributed transaction has been cancelled by a participant: " & e.msg)
  s.wal.add 'G'; s.wal.wS gt               # la décision voyage avec la transaction locale
proc porterDecision(s: Sess, gt: string, q: seq[string]) =
  ## après la validation locale ; ce qui n'aboutit pas ici sera repris en tâche de fond
  for k in q:
    if k notin s.liens: continue
    let l = s.liens[k]
    if not l.engage: continue
    try: (s.terminerChez(l, gt, true); porte(gt, l.nom, l.compte)) except SqlErr as e: stderr.writeLine "Transaction répartie ", gt, " : validation à porter plus tard à ", l.nom, " (", e.msg, ")"
    l.engage = false
var dernierSouci: Table[string, string]
proc reprendreReparties*() =
  ## porte les décisions qui restent ; appelée de temps en temps par un fil à part
  var l: seq[Reste]
  withLock vRestes: (for r in restes: (if r.etat != 'p': l.add r))
  if l.len == 0: return
  prendreMoteur(true, true)
  let s = Sess(id: -1, db: srv.dbs["master"], sink: Sink(), lockTimeout: 5000, isolation: "READ COMMITTED", datefirst: 7, textsize: 2147483647, lang: "us_english", app: "transactions réparties")
  s.frame = s.newFrame(nil, "", nil)
  s.space = newSpace(-1, 0)
  try:
    for r in l:
      for q in r.qui:
        s.user = q.compte; s.ident = Ident(login: q.compte)
        try:
          let li = s.lien(q.nom)
          s.terminerChez(li, r.gt, r.etat == 'c')
          porte(r.gt, q.nom, q.compte)
          stderr.writeLine "Transaction répartie ", r.gt, " : ", (if r.etat == 'c': "validation" else: "annulation"), " portée à ", q.nom
          dernierSouci.del r.gt & q.nom
        except SqlErr as e:
          if dernierSouci.getOrDefault(r.gt & q.nom) != e.msg: (dernierSouci[r.gt & q.nom] = e.msg; stderr.writeLine "Transaction répartie ", r.gt, " : ", q.nom, " injoignable pour l'instant (", e.msg, ")")
        s.fermerLiens
  except CatchableError as e: stderr.writeLine "Transactions réparties : ", e.msg
  finally: (s.fermerLiens; s.space.close; rendreMoteur())

# ---- côté engagé ----
proc preparer(s: Sess, gt: string) =
  ## promesse : la transaction pourra être validée, même après une panne
  if s.tran == 0: raise err(3902, "The COMMIT TRANSACTION request has no corresponding BEGIN TRANSACTION.")
  if s.doomed or s.tran > 1: raise err(3930, "The current transaction cannot be committed and cannot support operations that write to the log file. Roll back the transaction.")
  if s.engages.len > 0: raise err(8522, "Une transaction répartie ne se propage pas à un troisième serveur.")
  if s.ddl: raise err(8522, "La transaction a créé, modifié ou supprimé des objets : elle ne peut pas être validée en deux temps.")
  if gt.len notin 16 .. 64 or not gt.allCharsInSet(HexDigits): raise err(8522, "Identifiant de transaction incorrect.")
  exclusif:
    s.walPart
    if srv.wal != nil: (var b = "V"; b.wI s.txId; b.wS gt; b.wS s.user; writeWal(b))
    s.prepare = gt
proc tablesDuJournal(b: string): seq[int] =
  ## tables que touchent ces enregistrements
  var r = Rd(s: b)
  while r.i < b.len:
    let k = b[r.i]
    inc r.i
    if k in {'G', 'M'}: (discard r.rS; continue)
    if k == 'H': (discard r.rI; continue)
    let id = r.rI.int
    if id notin result: result.add id
    case k
    of 'I':
      discard r.rI
      for d in srv.dbs.values: (for o in d.objs.values: (if o.tbl != nil and o.tbl.id == id: (for _ in o.tbl.cols: discard r.rV)))
    of 'J': (discard r.rI; (for _ in 1 .. r.rI: discard r.rV))
    of 'X', 'Z', 'Y': (if k == 'X': discard r.rI)
    of 'U': (discard r.rI; (for _ in 1 .. r.rI: (discard r.rI; discard r.rV)))
    of 'N': discard r.rI
    else: raise newException(ValueError, "enregistrement inattendu")
proc reprendreSuspens*() =
  ## au démarrage : décisions en attente, et promesses faites avant l'arrêt
  let f = fichierRestes()
  if f != "" and fileExists(f):
    var r = Rd(s: readFile(f), i: 10)
    for _ in 1 .. r.rI:
      var x = Reste(gt: r.rS, etat: r.s[r.i])
      inc r.i
      for _ in 1 .. r.rI: x.qui.add (r.rS, r.rS)
      if x.etat == 'p': x.etat = (if x.gt in srv.decisions: 'c' else: 'a')
      restes.add x
    withLock vRestes: garderRestes()
  for gt, p in srv.suspens:
    let s = Sess(id: 0, db: srv.dbs["master"], sink: Sink(), user: p.compte, isolation: "READ COMMITTED", lockTimeout: -1, status: "suspendue")
    inc srv.nextSess
    s.id = srv.nextSess
    s.frame = s.newFrame(nil, "", nil)
    let ids = tablesDuJournal(p.data)
    eachTbl(proc(t: Tbl) = (if t.id in ids: (s.note t; s.tblGrant(t, lkSch))))         # sans attendre : deux promesses peuvent toucher la même table
    fantomes[gt] = s
    echo "Transaction répartie ", gt, " en suspens : ses tables restent verrouillées jusqu'à la décision du coordinateur."
proc fichierSuspens(gt: string): string = srv.cfg.dir / ("suspens-" & gt & ".tx")
proc terminer(s: Sess, gt: string, valide: bool): bool =
  ## la décision du coordinateur ; la répéter est sans effet. Faux : transaction inconnue, donc déjà terminée
  proc permis(compte: string) = (if not s.estSysadmin and not ciEq(compte, s.user): s.interdit)
  proc finir(x: Sess) =
    permis(x.user)
    let esp = espace
    if x.space != nil: espace = x.space
    try: (if valide: x.commitAll else: x.rollbackAll) finally: espace = esp
  if s.prepare == gt: (finir(s); return true)
  exclusif:
    if gt in suspendues:
      let x = suspendues[gt]
      finir(x)
      suspendues.del gt
      return true
    if gt in fantomes:
      let x = fantomes[gt]
      permis(x.user)
      if valide:
        writeWal(srv.suspens[gt].data)
        appliquer(srv.suspens[gt].data)
      if srv.cfg.dir != "": removeFile(fichierSuspens(gt))
      srv.suspens.del gt
      x.unlock(true)
      fantomes.del gt
      return true
    # la session d'origine n'a pas encore vu tomber sa connexion
    for y in sessions: (if y != s and y.prepare == gt: (finir(y); return true))
  false
proc garderSuspendue*(s: Sess): bool =
  ## fin de session : une transaction promise lui survit
  if s.prepare == "": return false
  exclusif: suspendues[s.prepare] = s
  stderr.writeLine "Transaction répartie ", s.prepare, " en suspens : elle garde ses verrous jusqu'à la décision du coordinateur."
  true
proc listeReparties(s: Sess): Rel =
  result = mkRel("Role;Transaction_;Etat;Serveur n?;Compte n?")
  withLock vRestes:
    for r in restes: (for q in r.qui: result.rows.add @[sv("coordinateur"), sv(r.gt), sv(if r.etat == 'p': "en cours" elif r.etat == 'c': "validée, à porter" else: "annulée, à porter"), sv(q.nom), sv(q.compte)])
  for y in sessions: (if y.prepare != "": result.rows.add @[sv("engagé"), sv(y.prepare), sv("promise"), Null, sv(y.user)])
  for gt, x in suspendues: result.rows.add @[sv("engagé"), sv(gt), sv("en suspens"), Null, sv(x.user)]
  for gt, x in fantomes: result.rows.add @[sv("engagé"), sv(gt), sv("en suspens"), Null, sv(x.user)]
proc oublierReste(gt: string): bool =
  withLock vRestes:
    for i in countdown(restes.high, 0): (if restes[i].gt == gt and restes[i].etat != 'p': (restes.delete i; result = true))
    if result: garderRestes()
proc abandonner(s: Sess, gt: string) = noterReste(gt, 'a')
