# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- blocage après plusieurs échecs de connexion ----
# Deux compteurs : par compte, et par adresse du client (essais d'un même poste sur plusieurs comptes). Le compte de
# serveur.ini est compté adresse par adresse, sinon n'importe qui pourrait en priver son propriétaire. Un essai refusé parce
# que le compte est déjà bloqué ne prolonge pas le blocage et ne charge pas l'adresse. L'état est gardé dans blocages.dat.
type
  Essais* = object
    n*: int
    premier*, dernier*, jusqu*: int64        ## premier et dernier échec de la série ; fin du blocage, 0 s'il n'y en a pas
var
  essais*: Table[string, Essais]             ## « c:compte », « c:sa@adresse », « a:adresse »
  vEssais: Lock
initLock(vEssais)
const Minute = 600_000_000'i64
proc fichierBlocages(): string = (if srv.cfg.dir == "": "" else: srv.cfg.dir / "blocages.dat")
proc garderEssais() =
  ## vEssais requis
  let f = fichierBlocages()
  if f == "": return
  var b = "blocages1"
  b.wI essais.len
  for k, e in essais: (b.wS k; b.wI e.n; b.wI e.premier; b.wI e.dernier; b.wI e.jusqu)
  try: (writeFile(f & ".neuf", b); remplacer(f & ".neuf", f))
  except IOError, OSError: stderr.writeLine "blocages.dat : ", getCurrentExceptionMsg()
proc chargerEssais*() =
  let f = fichierBlocages()
  if f == "" or not fileExists(f): return
  try:
    var r = Rd(s: readFile(f), i: 9)
    for _ in 1 .. r.rI: (let k = r.rS; essais[k] = Essais(n: r.rI.int, premier: r.rI, dernier: r.rI, jusqu: r.rI))
  except IndexDefect, RangeDefect, IOError: (essais.clear; stderr.writeLine "blocages.dat illisible : compteurs remis à zéro")
proc perime(e: Essais, t: int64): bool =
  if e.jusqu > 0: t >= e.jusqu else: t - e.premier > srv.cfg.echecsFenetre * Minute
proc cleCompte*(nom, adresse: string): string = (if estSa(nom): "c:sa@" & adresse else: "c:" & lc(nom))
proc bloqueJusqu*(k: string): int64 =
  ## 0 : libre
  withLock vEssais:
    essais.withValue(k, e):
      if e.jusqu > nowTicks(): result = e.jusqu
proc sansPolitique*(c: Princ): bool = c.schema == "\1"          ## CHECK_POLICY = OFF : ni longueur minimale, ni blocage
proc echec(k: string, maxi: int): bool =
  ## compte un échec ; vrai s'il déclenche le blocage
  if maxi <= 0: return
  let t = nowTicks()
  withLock vEssais:
    if essais.len > 20_000:
      var ks: seq[string]
      for q, e in essais: (if e.perime(t): ks.add q)
      for q in ks: essais.del q
    var e = essais.getOrDefault(k)
    if e.n == 0 or e.perime(t): e = Essais(premier: t)
    if e.jusqu > 0: return
    inc e.n; e.dernier = t
    if e.n >= maxi: (e.jusqu = t + srv.cfg.verrouMin * Minute; result = true)
    essais[k] = e
    garderEssais()
proc debloquer*(k: string): bool =
  ## une clé, ou tout si elle est vide ; « c:sa » vaut pour toutes les adresses
  withLock vEssais:
    var ks: seq[string]
    for q in essais.keys: (if k == "" or q == k or k == "c:sa" and q.startsWith("c:sa@"): ks.add q)
    for q in ks: essais.del q
    result = ks.len > 0
    if result: garderEssais()

proc net*(x: string): string = (for c in x: (if result.len < 128: result.add (if c < ' ': '?' else: c)))       ## un nom reçu du réseau ne doit pas pouvoir imiter une ligne du journal
proc connexion*(s: Sess, mdp: string): tuple[ok: bool, motif: string] =
  ## vérifie le compte et place son identité. Le motif est pour le journal et l'audit : le client reçoit toujours la même réponse.
  let (cfg, sa) = (srv.cfg, estSa(s.user) and ciEq(s.user, srv.cfg.user))
  let c = (if sa: nil else: compteDe(s.user))
  let (kc, ka) = (cleCompte(s.user, s.adresse), "a:" & s.adresse)
  let compte = sa or c != nil and c.id != 1 and not c.sansPolitique
  # trop d'échecs : le mot de passe n'est même pas examiné
  if bloqueJusqu(ka) > 0: return (false, "adresse bloquée après plusieurs échecs")
  if compte and bloqueJusqu(kc) > 0: return (false, "compte bloqué après plusieurs échecs")
  let (h, m) = ((if c != nil: c.pw else: ""), mode)
  rendreMoteur()                          # le hachage est lent à dessein : les autres sessions n'attendent pas
  let bon = (if sa: sha512(mdp) == sha512(cfg.password) else: bonMdp(mdp, h) and h != "")
  s.prendre(m == mPartage, true)          # devant les écrivains en attente : on doit pouvoir entrer pour voir ce qui bloque
  if not bon:
    let b1 = compte and echec(kc, cfg.echecsMax)
    let b2 = echec(ka, cfg.echecsAdresse)
    if b1: echo "Compte « ", net(s.user), " » bloqué ", cfg.verrouMin, " minutes", (if sa: " depuis " & s.adresse else: ""), " : ", cfg.echecsMax, " échecs, dernier depuis ", s.adresse
    if b2: echo "Adresse ", s.adresse, " bloquée ", cfg.verrouMin, " minutes : ", cfg.echecsAdresse, " échecs"
    return (false, (if sa or c != nil and c.id != 1: "mot de passe incorrect" else: "compte inconnu") & (if b1: ", compte bloqué" else: "") & (if b2: ", adresse bloquée" else: ""))
  # des essais simultanés ont pu bloquer le compte pendant le calcul : celui-ci ne passe pas non plus
  if bloqueJusqu(ka) > 0 or compte and bloqueJusqu(kc) > 0: return (false, "bloqué après plusieurs échecs")
  if not sa:
    if c.off: return (false, "compte désactivé")
    if c.pw != h: return (false, "mot de passe changé pendant la connexion")
    s.ident = Ident(login: c.name)
    if srv.secu.perms.anyIt(it.cls == 'S' and it.perm == "CONNECT SQL" and it.st == 'D' and it.who in srv.secu.cloture([2, c.id])): return (false, "CONNECT SQL refusé")
    s.user = c.name
  s.ident = Ident(login: (if sa: cfg.user else: c.name))
  if compte: discard debloquer(kc)
  (true, "")

proc proprieteCompte*(s: Sess, nom, quoi: string): Value =
  ## LOGINPROPERTY
  let c = compteDe(nom)
  if c == nil or not (ciEq(nom, s.user) or s.aServeur("ALTER ANY LOGIN") or s.aServeur("VIEW ANY DEFINITION")): return Null
  var e: Essais
  let t = nowTicks()
  withLock vEssais:
    if c.id == 1:            # le plus chargé des postes
      for k, x in essais: (if k.startsWith("c:sa@") and not x.perime(t) and (x.jusqu, x.n) > (e.jusqu, e.n): e = x)
    else: (let x = essais.getOrDefault("c:" & lc(c.name)); (if not x.perime(t): e = x))
  case quoi.toLowerAscii
  of "islocked": iv(ord(e.jusqu > t))
  of "badpasswordcount": iv(e.n)
  of "badpasswordtime": (if e.n == 0: dtv(Day1900 * TicksDay) else: dtv(roundDatetime(e.dernier)))
  of "lockouttime": (if e.jusqu <= t: dtv(Day1900 * TicksDay) else: dtv(roundDatetime(e.dernier)))
  of "passwordlastsettime": dtv(roundDatetime(max(c.modified, srv.dbs["master"].created)))
  of "isexpired", "ismustchange", "historylength": iv(0)
  of "daysuntilexpiration": Null
  of "defaultdatabase": sv(if c.base == "": "master" else: c.base)
  of "defaultlanguage": sv("us_english")
  else: Null
