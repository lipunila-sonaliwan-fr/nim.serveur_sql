# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Partage du moteur entre plusieurs cœurs.
##
## 1. Verrou du moteur. « Partagé » : plusieurs sessions à la fois, chacune avec la liste des tables dont elle a besoin, à lire
##    ou à modifier : une table est lue par plusieurs, ou modifiée par une seule. « Exclusif » : tout le reste, une seule
##    session. Une demande est accordée d'un coup ou pas du tout, dans l'ordre d'arrivée ; une demande passe devant celles
##    qui ne la gênent pas. Qui attend ne tient rien : pas d'interblocage ici.
## 2. Arrêt du monde. Évincer une page du cache peut retirer des données qu'un autre fil est en train de lire. Celui
##    qui évince attend donc que tous les autres soient à un point sûr (« garés ») : `souffler`, appelé à chaque ligne,
##    ou une attente. Personne n'évince pendant ce temps, et les lectures ordinaires n'ont aucun verrou à prendre.
## 3. Équipe de fils auxiliaires, qui prêtent main forte à une requête : `equipe`.
import std/[locks, cpuinfo]
import fils

type
  ModeMoteur* = enum mAucun, mPartage, mExclusif, mEquipier
  Acces* = ref object           ## une par table
    lect: int
    ecr: bool
  Besoins* = object
    tables*: seq[tuple[a: Acces, x: bool]]     ## x : à modifier
    toutes*: bool               ## lit n'importe quelle table
  Demande = object
    excl, passe, admise: bool
    b: ptr Besoins
  Travail = object
    corps: proc(k: int) {.closure.}
    k: int
    reste: ptr int

var
  mx: Lock                      ## protège tout ce qui suit
  cAdm, cGare, cRep, cTrav, cFini: Cond
  lecteurs: int                 ## passages partagés en cours
  modifieurs, omnivores: int    ## parmi eux, ceux qui modifient une table ; ceux qui lisent n'importe laquelle
  ecrivain: bool
  file: seq[ptr Demande]        ## dans l'ordre d'arrivée
  nFile: int                    ## sa longueur, lisible sans verrou
  actifs, gares: int            ## fils qui travaillent dans le moteur ; ceux qui sont à un point sûr
  stop: bool                    ## un fil a demandé l'arrêt du monde
  epoque*: int                  ## change à chaque passage d'un écrivain
  coeursMax* = 1                ## fils de calcul au plus, toutes requêtes confondues
  travaux: seq[Travail]
  libres, crees: int
  mesures*: tuple[equipes, morceaux: int]      ## requêtes réparties ; morceaux traités
var
  mode* {.threadvar.}: ModeMoteur
  arretMoi {.threadvar.}: int   ## profondeur : ce fil a arrêté le monde
  besoins* {.threadvar.}: Besoins     ## ce que ce fil demandera à son prochain passage partagé
  tenus {.threadvar.}: Besoins        ## ce qu'il tient en ce moment
initLock(mx)
for c in [addr cAdm, addr cGare, addr cRep, addr cTrav, addr cFini]: initCond(c[])

template vu(x: bool): bool = atomicLoadN(addr x, ATOMIC_RELAXED)

# ---------------------------------------------------------------- verrou du moteur
proc epoqueVue*(): int {.inline.} = atomicLoadN(addr epoque, ATOMIC_RELAXED)
proc attendent*(): bool {.inline.} = atomicLoadN(addr nFile, ATOMIC_RELAXED) > 0       ## quelqu'un attend-il le moteur ? (indication, sans verrou)
proc entrer() {.inline.} =
  while stop: wait(cRep, mx)
  atomicStoreN(addr actifs, actifs + 1, ATOMIC_RELAXED)
proc sortir() {.inline.} =
  atomicStoreN(addr actifs, actifs - 1, ATOMIC_RELAXED)
  if stop: signal(cGare)
proc demander*(b: var Besoins, a: Acces, x: bool) =
  ## ajoute une table à la liste
  if a == nil: return
  for y in b.tables.mitems: (if y.a == a: (y.x = y.x or x; return))
  b.tables.add (a, x)
proc modifie(b: Besoins): bool = (for y in b.tables: (if y.x: return true))
proc peut(d: Demande): bool =
  ## compatible avec ceux qui sont dans le moteur ?
  if ecrivain: return false
  if d.excl: return lecteurs == 0
  if d.b.toutes and modifieurs > 0: return false
  for (a, x) in d.b.tables: (if a.ecr or x and (a.lect > 0 or omnivores > 0): return false)
  true
proc gene(d, e: Demande): bool =
  ## d et e ne peuvent pas passer ensemble
  if d.excl or e.excl: return true
  if d.b.toutes and e.b[].modifie or e.b.toutes and d.b[].modifie: return true
  for x in d.b.tables: (for y in e.b.tables: (if x.a == y.a and (x.x or y.x): return true))
proc accorder(d: var Demande) =
  if d.excl: (ecrivain = true; atomicStoreN(addr epoque, epoque + 1, ATOMIC_RELAXED))
  else:
    inc lecteurs
    if d.b.toutes: inc omnivores
    if d.b[].modifie: (inc modifieurs; atomicStoreN(addr epoque, epoque + 1, ATOMIC_RELAXED))
    for (a, x) in d.b.tables: (if x: a.ecr = true else: inc a.lect)
  d.admise = true
proc admettre() =
  ## qui peut entrer, dans l'ordre d'arrivée ?
  var i = 0
  var n = 0
  while i < file.len:
    let d = file[i]
    var ok = peut(d[])
    if ok and not d.passe: (for k in 0 ..< i: (if gene(file[k][], d[]): (ok = false; break)))
    if ok: (accorder(d[]); file.delete i; inc n) else: inc i
  if n > 0: (atomicStoreN(addr nFile, file.len, ATOMIC_RELAXED); broadcast(cAdm))
proc obtenir(excl, passe: bool) =
  ## mx est tenu
  var d = Demande(excl: excl, passe: passe)
  if not excl: (tenus = besoins; d.b = addr tenus)
  if (file.len == 0 or passe) and peut(d): accorder(d)
  else:
    file.add addr d
    atomicStoreN(addr nFile, file.len, ATOMIC_RELAXED)
    admettre()
    while not d.admise: wait(cAdm, mx)
  entrer()
  mode = (if excl: mExclusif else: mPartage)
proc lacher() =
  ## rend ce que tient ce fil, sans laisser entrer personne
  if mode == mExclusif: ecrivain = false
  else:
    dec lecteurs
    if tenus.toutes: dec omnivores
    if tenus.modifie: dec modifieurs
    for (a, x) in tenus.tables: (if x: a.ecr = false else: dec a.lect)
    tenus = default(Besoins)
  mode = mAucun
proc rendreTout() =
  sortir()
  lacher()
  admettre()
proc prendreMoteur*(partage = false, passe = false) =
  ## partage : avec les tables de `besoins`
  acquire(mx)
  obtenir(not (partage and coeursMax > 1), passe)
  release(mx)
proc rendreMoteur*() =
  if mode == mAucun: return
  acquire(mx); rendreTout(); release(mx)
proc tient*(a: Acces, x: bool): bool =
  ## ce fil a-t-il le droit de lire, ou de modifier (x), cette table ?
  if mode == mExclusif: return true
  if mode != mPartage: return false
  for y in tenus.tables: (if y.a == a: return y.x or not x)
  not x and tenus.toutes
proc monter*() =
  ## partagé -> exclusif. D'autres sessions ont pu passer entre-temps : `epoque` le dit.
  acquire(mx); rendreTout(); obtenir(true, false); release(mx)
proc descendre*() =
  ## exclusif -> partagé avec `besoins`, sans laisser passer personne ; avec un seul cœur, chacun son tour comme toujours
  if coeursMax <= 1: return
  assert mode == mExclusif
  acquire(mx)
  ecrivain = false
  tenus = besoins
  var d = Demande(b: addr tenus)
  accorder(d)
  mode = mPartage
  admettre()
  release(mx)
proc changer*() =
  ## déjà en partagé : échange les tables tenues contre celles de `besoins`
  if mode != mPartage: return
  var pareil = tenus.toutes == besoins.toutes and tenus.tables.len == besoins.tables.len
  if pareil: (for i in 0 ..< tenus.tables.len: (if tenus.tables[i].a != besoins.tables[i].a or tenus.tables[i].x != besoins.tables[i].x: pareil = false))
  if pareil: return
  acquire(mx); rendreTout(); obtenir(false, false); release(mx)
template exclusif*(body: untyped) =
  ## body modifie des données communes : il lui faut le moteur pour lui seul
  if mode == mPartage:
    let avant = besoins
    monter()
    try: body
    finally:
      besoins = avant
      if mode == mExclusif: descendre() else: changer()       # body a pu valider une transaction, donc redescendre de lui-même
  else: body

# ---------------------------------------------------------------- arrêt du monde
proc garer() =
  acquire(mx)
  inc gares
  signal(cGare)
  while stop: wait(cRep, mx)
  dec gares
  release(mx)
template souffler*() =
  ## point sûr : ce fil ne tient aucune adresse dans une page qui ne soit pas épinglée
  if atomicLoadN(addr stop, ATOMIC_RELAXED) and arretMoi == 0: garer()
proc arreter*() =
  ## attend que tous les autres fils du moteur soient à un point sûr
  if arretMoi == 0:
    acquire(mx)
    if stop:
      inc gares
      signal(cGare)
      while stop: wait(cRep, mx)
      dec gares
    atomicStoreN(addr stop, true, ATOMIC_RELAXED)
    let moi = int(mode != mAucun)
    while gares < actifs - moi: wait(cGare, mx)
    release(mx)
  inc arretMoi
proc repartir*() =
  dec arretMoi
  if arretMoi == 0:
    acquire(mx)
    atomicStoreN(addr stop, false, ATOMIC_RELAXED)
    broadcast(cRep)
    release(mx)
proc partir() =
  acquire(mx); inc gares; signal(cGare); release(mx)
proc revenir() =
  acquire(mx)
  while stop: wait(cRep, mx)
  dec gares
  release(mx)
template horsMonde*(body: untyped) =
  ## body peut attendre longtemps et ne touche pas au cache : il ne retarde pas une éviction
  if mode == mAucun or arretMoi > 0: body
  else:
    partir()
    try: body
    finally: revenir()

# ---------------------------------------------------------------- verrous courts
var
  vPool*: Lock                  ## inscription au cache, pages libres des fichiers temporaires
  vFic*: Lock                   ## position courante des fichiers (systèmes sans lecture positionnée)
  vPages: array[64, Lock]       ## chargement d'une page : un seul fil la lit, les autres l'attendent
  vIndex: Lock                  ## construction paresseuse des index en mémoire
initLock(vPool); initLock(vFic); initLock(vIndex)
for v in vPages.mitems: initLock(v)
template verrouPage*(p: pointer): ptr Lock = addr vPages[(cast[uint](p) shr 5) mod 64]
proc prendreIndex*() =
  if not tryAcquire(vIndex):
    horsMonde: acquire(vIndex)
proc rendreIndex*() = release(vIndex)

# ---------------------------------------------------------------- équipe
proc boucle(n: int) {.thread.} =
  mode = mAucun
  acquire(mx)
  while true:
    while travaux.len == 0: wait(cTrav, mx)
    var t = travaux.pop
    entrer()
    mode = mEquipier
    release(mx)
    t.corps(t.k)
    t.corps = nil                # rendue avant de signaler la fin : le demandeur reste le dernier propriétaire
    acquire(mx)
    mode = mAucun
    sortir()
    inc libres
    dec t.reste[]
    if t.reste[] == 0: broadcast(cFini)
proc disponibles*(): int =
  ## fils qu'une requête peut occuper maintenant, elle comprise
  if coeursMax <= 1 or mode in {mAucun, mEquipier} or arretMoi > 0: return 1
  max(1, coeursMax - atomicLoadN(addr actifs, ATOMIC_RELAXED) + 1)
proc recruter(n: int): bool = lancer(proc() {.gcsafe.} = boucle(n))
var cpuAides {.threadvar.}: int64       ## temps de processeur dépensé pour ce fil par ses auxiliaires, en ns
when defined(windows):
  proc GetThreadTimes(h: pointer, a, b, k, u: ptr int64): int32 {.importc, stdcall, dynlib: "kernel32".}
  proc GetCurrentThread(): pointer {.importc, stdcall, dynlib: "kernel32".}
  proc cpuFil(): int64 =
    var a, b, k, u: int64
    if GetThreadTimes(GetCurrentThread(), addr a, addr b, addr k, addr u) != 0: (k + u) * 100 else: 0
else:
  import std/posix
  when defined(macosx):
    let CLOCK_THREAD_CPUTIME_ID {.importc, header: "<time.h>".}: ClockId
  proc cpuFil(): int64 =
    var t: Timespec
    if clock_gettime(CLOCK_THREAD_CPUTIME_ID, t) == 0: t.tv_sec.int64 * 1_000_000_000 + t.tv_nsec.int64 else: 0
proc cpuPris*(): int64 = cpuFil() + cpuAides        ## temps de processeur pris pour ce fil depuis son départ, auxiliaires compris, en ns
proc equipe*(n: int, corps: proc(k: int)): int {.discardable.} =
  ## exécute corps(0) ici et corps(1..) dans des fils auxiliaires, n en tout au plus ; renvoie le nombre de fils employés.
  ## corps ne doit pas lever d'exception.
  var reste = 0
  var aides = 0
  let pa = addr aides
  let corps0 = corps
  let corps = proc(k: int) =
    if k == 0: corps0(0)
    else:
      let c = cpuFil()
      corps0(k)
      atomicInc pa[], int(cpuFil() - c)
  acquire(mx)
  let k = min(n, coeursMax - actifs + 1) - 1
  while libres < k and crees < min(coeursMax - 1, 256):
    if not recruter(crees): break
    inc crees; inc libres
  for i in 1 .. min(k, libres):
    dec libres; inc reste
    travaux.add Travail(corps: corps, k: i, reste: addr reste)
    signal(cTrav)
  result = reste + 1
  if reste > 0: inc mesures.equipes
  release(mx)
  corps(0)
  if result > 1:
    horsMonde:
      acquire(mx)
      while reste > 0: wait(cFini, mx)
      release(mx)
    cpuAides += aides
proc coeursMachine*(): int = max(1, countProcessors())
proc etat*(): tuple[actifs, lecteurs, attente, fils: int] =
  acquire(mx)
  result = (actifs, lecteurs, file.len, crees)
  release(mx)
