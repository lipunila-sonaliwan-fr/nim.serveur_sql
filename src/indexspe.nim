# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Index de vecteurs, de formes et de JSON, sur disque. Chacun donne des lignes à examiner, un peu trop plutôt que trop peu.
## Le socle est écrit une fois : une fiche, puis des briques lues à la demande par le cache de pages. Une ligne modifiée ensuite est notée
## dans `sales`, relue à la recherche suivante, et sa nouvelle version reste en mémoire à côté du socle. Seuls les numéros de ces lignes sont
## gardés par le catalogue. Quand il y en a trop, un point de contrôle fond le tout en un nouveau socle.
import std/[tables, sets, algorithm, hashes, math, json, strutils, sequtils]
import valeurs, pages, geo, textes, inverse

const
  FormeSpe = 1                  ## à changer si le contenu des briques change : les index déjà écrits sont alors refaits
  TailleListe = 65536
  TailleClefs = 8000
  ParFeuille = 280              ## formes par brique : 28 octets chacune
  Branches = 16
  LotTri = 4_000_000            ## entrées triées d'un coup en mémoire
type
  Cle* = tuple[a, b: uint64]    ## JSON : empreinte du chemin et du genre ; empreinte du texte, ou nombre dans l'ordre
  Entree = tuple[c: Cle, r: int32]
  Brique* = ref object of PagedObj
    s*: string
    fugace: bool                ## table temporaire : jamais dans le fichier de données
  IxSpe* = ref object of RootObj
    col*: int
    sales*: HashSet[int32]      ## lignes à relire
    depuis*: HashSet[int32]     ## lignes relues depuis que le socle est écrit : ce qu'il en dit est périmé
    tout*: bool                 ## tout est à refaire
    nb*: int                    ## lignes du socle
    fugace*, commun*: bool
    fiche*: Brique
    clefs*, listes*: seq[Brique]
    lu*: bool                   ## la fiche est en place
  SocleJ = object
    clefs, listes: seq[Brique]
    prem: seq[Cle]              ## première clé de chaque brique de clés
  SpeJ* = ref object of IxSpe
    chemins*: seq[string]       ## vide : tous
    prem: seq[Cle]
    toujours: HashSet[int32]    ## documents trop imbriqués pour être indexés
    post: Table[Cle, seq[int32]]           ## ajouts
    deLigne: Table[int32, seq[Cle]]
  SpeG* = ref object of IxSpe
    niveaux: seq[seq[Boite]]    ## niveaux[0] : une boîte par brique
    plus: Table[int32, Boite]   ## ajouts
    vides: HashSet[int32]       ## NULL et formes vides
    srid*: int                  ## celui de toutes les formes ; -1 : plusieurs, -2 : aucune
  SpeV* = ref object of IxSpe
    d*: int
    d16*: bool
    mesure*: char               ## 'c' cosinus, 'e' euclidienne, 'd' produit scalaire
    appris*: int                ## vecteurs présents quand les centres ont été choisis
    centres*: seq[float32]
    off: seq[int]               ## début de chaque liste ; une de plus à la fin
    plus: seq[seq[int32]]       ## ajouts
    ou: Table[int32, int32]     ## groupe des lignes ajoutées

# ---------------------------------------------------------------- briques
method isMain*(m: Brique): bool = not m.fugace
method encode*(m: Brique): string = m.s
method unload*(m: Brique) = m.s = ""
proc lire*(m: Brique) =
  if not pret(m):
    charger(m, m.loc.len.int + 120):
      m.s = m.fetch
      m.inscrire(m.s.len + 120)
  chaud(m)
proc brique(x: IxSpe, s: sink string): Brique =
  result = Brique(s: s, fugace: x.fugace)
  if x.fugace: result.owner(shared = x.commun)
  result.dirty = true
  result.enter(result.s.len + 120)
proc octets(l: seq[Brique], off, n: int): string =
  ## recopiée : elle peut être à cheval sur plusieurs briques
  result = newString(n)
  var i = 0
  while i < n:
    let m = l[(off + i) div TailleListe]
    m.lire
    let d = (off + i) mod TailleListe
    let z = min(n - i, m.s.len - d)
    if z <= 0: raise err(824, "Index illisible.", 24)
    copyMem(addr result[i], addr m.s[d], z)
    i += z
iterator briques*(x: IxSpe): Brique =
  if x.fiche != nil:
    yield x.fiche
    for m in x.clefs: yield m
    for m in x.listes: yield m
proc octetsDisque*(x: IxSpe): int = (for m in x.briques: result += (if m.loc.len > 0: m.loc.len.int else: m.s.len))
type Suite = object
  ## octets écrits à la suite, coupés en briques
  l: seq[Brique]
  s: string
  base: int
proc ici(w: Suite): int = w.base + w.s.len
proc rendre(w: var Suite, x: IxSpe, tout = false) =
  var i = 0
  while w.s.len - i >= TailleListe or tout and i < w.s.len:
    let j = min(w.s.len, i + TailleListe)
    w.l.add x.brique(w.s[i ..< j])
    w.base += j - i
    i = j
  if i > 0: w.s = (if i >= w.s.len: "" else: w.s[i .. ^1])
proc rangsVers(s: var string, l: openArray[int32]) = (var av = 0'i32; (for r in l: (s.vI int(r - av); av = r)))
proc rangsDe(s: string, i: var int, fin: int, l: var seq[int32]) = (var r = 0; (while i < fin: (r += rI(s, i); l.add r.int32)))
proc trie(h: HashSet[int32]): seq[int32] = (result = toSeq(h); result.sort)
proc ensemble(s: var string, h: HashSet[int32]) = (s.wI h.len; s.rangsVers h.trie)
proc ensemble(r: var Rd): HashSet[int32] = (var v = 0; (for _ in 1 .. r.rI: (v += rI(r.s, r.i); result.incl v.int32)))
proc change(nov: seq[int32], r: int32): int32 {.inline.} = (if nov.len == 0: r elif r < nov.len: nov[r] else: -1)
proc change(h: var HashSet[int32], nov: seq[int32]) =
  if nov.len == 0: return
  var g: HashSet[int32]
  for r in h: (let q = nov.change(r); (if q >= 0: g.incl q))
  h = g
proc marques(h: HashSet[int32]): seq[bool] =
  for r in h: (if r >= result.len: result.setLen r + 1 + result.len div 2); result[r] = true
template dans(m: seq[bool], r: int32): bool = r < m.len and m[r]
proc nettes*(l: var seq[int32]) =
  l.sort
  l = l.deduplicate(isSorted = true)
proc neuf*(x: IxSpe) =
  ## plus rien : prêt à être bâti
  x.sales.clear; x.depuis.clear; x.nb = 0; x.fiche = nil; x.clefs = @[]; x.listes = @[]; x.lu = false

# ---------------------------------------------------------------- JSON
proc empr(genre: char, chemin: string): uint64 = cast[uint64](!$(hash(chemin) !& ord(genre)))
proc ordre(x: float): uint64 =
  ## les nombres, dans le même ordre que leurs clés
  let u = cast[uint64](x + 0.0)
  if (u shr 63) != 0: not u else: u or (1'u64 shl 63)
proc cleE*(chemin: string): Cle = (empr('e', chemin), 0'u64)
proc cleS*(chemin: string, v: Value): Cle = (empr('s', chemin), cast[uint64](hashV(v)))
proc cleN*(chemin: string, x: float): Cle = (empr('n', chemin), ordre(x))
proc nombreDe*(s: string): tuple[ok: bool, x: float] =
  let t = s.strip
  if t == "": return (true, 0.0)                       # '' vaut 0 une fois converti
  try: (true, parseFloat(t) + 0.0) except ValueError: (false, 0.0)
proc couvre*(x: SpeJ, c: string): bool = x.chemins.len == 0 or x.chemins.anyIt(c == it or c.startsWith(it & ".") or c.startsWith(it & "["))
proc entrees(x: SpeJ, j: JsonNode, l: var HashSet[Cle]): bool =
  ## faux : document trop imbriqué
  var n = 0
  let l = addr l
  proc go(j: JsonNode, c: string, tab: int): bool =
    inc n
    if tab > 5 or n > 200_000: return false
    if x.couvre(c):
      l[].incl cleE(c)
      if j.kind notin {JObject, JArray, JNull}:
        let t = jscalar(j)
        l[].incl cleS(c, sv(t))
        let q = nombreDe(t)
        if q.ok: l[].incl cleN(c, q.x)
    if j.kind == JObject: (for k, v in j: (if not go(v, c & "." & k, tab): return false))
    elif j.kind == JArray:
      for i, v in j.elems:
        if not go(v, c & "[" & $i & "]", tab + 1): return false
        if not go(v, c & "[*]", tab + 1): return false
    true
  go(j, "$", 0)
# Une brique de clés : la place de la première liste, puis pour chaque clé un octet (début commun avec la précédente ; longueur de la
# liste, 14 si elle est rangée à part), la fin de la clé, et la liste elle-même si elle est courte.
proc enOctets(c: Cle): array[16, char] = (for i in 0 .. 7: (result[i] = chr((c.a shr (56 - 8 * i)) and 255); result[8 + i] = chr((c.b shr (56 - 8 * i)) and 255)))
proc deOctets(k: array[16, char]): Cle = (for i in 0 .. 7: (result.a = result.a shl 8 or k[i].ord.uint64; result.b = result.b shl 8 or k[8 + i].ord.uint64))
type
  EcrivainJ = object
    x: SpeJ
    k: SocleJ
    voc, b: string
    w: Suite
    av: array[16, char]
  LecteurJ = object
    ## parcourt des clés croissantes : celles d'un socle, ou des entrées triées
    k: SocleJ
    m: string
    i, n, off: int
    q: array[16, char]
    e: seq[Entree]
    j: int
    fini: bool
    c: Cle
    l: seq[int32]
proc poser(w: var EcrivainJ, c: Cle, l: openArray[int32]) =
  let o = c.enOctets
  w.b.setLen 0
  w.b.rangsVers l
  if w.voc.len == 0:
    w.voc.vI w.w.ici
    w.k.prem.add c
    for z in w.av.mitems: z = '\0'
  var n = 0
  while n < 15 and w.voc.len > 0 and o[n] == w.av[n]: inc n
  let court = w.b.len < 14
  w.voc.add chr(n shl 4 or (if court: w.b.len else: 14))
  for i in n .. 15: w.voc.add o[i]
  if court: w.voc.add w.b
  else:
    w.voc.vI w.b.len
    w.w.s.add w.b
    if w.w.s.len > 4 * TailleListe: w.w.rendre w.x
  w.av = o
  if w.voc.len >= TailleClefs: (w.k.clefs.add w.x.brique(w.voc); w.voc = "")
proc clore(w: var EcrivainJ): SocleJ =
  if w.voc.len > 0: w.k.clefs.add w.x.brique(w.voc)
  w.w.rendre(w.x, true)
  w.k.listes = w.w.l
  w.k
proc ouvre(r: var LecteurJ, i: int) =
  r.k.clefs[i].lire
  r.m = ""                      # une vraie copie : la brique peut quitter le cache pendant le parcours
  r.m.add r.k.clefs[i].s
  r.n = i; r.i = 0
  r.off = rI(r.m, r.i)
  for z in r.q.mitems: z = '\0'
proc suivant(r: var LecteurJ, utile = true) =
  ## la clé suivante et ses lignes
  r.l.setLen 0
  if r.k.clefs.len == 0:
    if r.j >= r.e.len: (r.fini = true; return)
    r.c = r.e[r.j].c
    while r.j < r.e.len and r.e[r.j].c == r.c: ((if r.l.len == 0 or r.l[^1] != r.e[r.j].r: r.l.add r.e[r.j].r); inc r.j)
    return
  if r.i >= r.m.len:
    if r.n + 1 >= r.k.clefs.len: (r.fini = true; return)
    r.ouvre r.n + 1
  let h = r.m[r.i].ord
  inc r.i
  for i in (h shr 4) .. 15: (r.q[i] = r.m[r.i]; inc r.i)
  r.c = r.q.deOctets
  let n = h and 15
  if n < 14: (let f = r.i + n; (if utile: rangsDe(r.m, r.i, f, r.l) else: r.i = f))
  else:
    let lg = rI(r.m, r.i)
    if utile: (let b = r.k.listes.octets(r.off, lg); var i = 0; rangsDe(b, i, lg, r.l))
    r.off += lg
proc lecteur(k: SocleJ): LecteurJ =
  result = LecteurJ(k: k)
  if k.clefs.len == 0: result.fini = true else: (result.ouvre 0; result.suivant)
proc lecteur(e: sink seq[Entree]): LecteurJ =
  result = LecteurJ(e: e)
  result.e.sort
  result.suivant
proc fusion(x: SpeJ, l: var seq[LecteurJ], sauf: seq[bool], nov: seq[int32]): SocleJ =
  ## plusieurs suites de clés en une seule. sauf : lignes que la première ne connaît plus ; nov : nouveaux numéros
  var w = EcrivainJ(x: x)
  var t: seq[int32]
  while true:
    var m = -1
    for i in 0 ..< l.len: (if not l[i].fini and (m < 0 or l[i].c < l[m].c): m = i)
    if m < 0: break
    let c = l[m].c
    t.setLen 0
    var nb = 0
    for i in m ..< l.len:
      if l[i].fini or l[i].c != c: continue
      inc nb
      for r in l[i].l:
        if i == 0 and sauf.dans(r): continue
        let q = nov.change(r)
        if q >= 0: t.add q
      l[i].suivant
    if nb > 1: nettes(t)
    if t.len > 0: w.poser(c, t)
  w.clore
type BatisseurJ* = object
  x: SpeJ
  e: seq[Entree]
  k: seq[SocleJ]
  l: HashSet[Cle]
proc batisseur*(x: SpeJ): BatisseurJ = (x.neuf; x.toujours.clear; x.post.clear; x.deLigne.clear; BatisseurJ(x: x))
proc vider(b: var BatisseurJ) =
  var l = @[lecteur(move b.e)]
  b.k.add b.x.fusion(l, @[], @[])
  b.e = @[]
proc ajouter*(b: var BatisseurJ, r: int32, v: Value) =
  inc b.x.nb
  if v.isNull: return
  b.l.clear
  if b.x.entrees(jparse(v.s[]), b.l): (for h in b.l: b.e.add (h, r)) else: b.x.toujours.incl r
  if b.e.len > LotTri: b.vider
proc poserFiche(x: IxSpe)
proc clore*(b: var BatisseurJ) =
  if b.e.len > 0 or b.k.len == 0: b.vider
  var k = b.k[0]
  if b.k.len > 1:
    var l = b.k.mapIt(it.lecteur)
    k = b.x.fusion(l, @[], @[])
  b.x.clefs = k.clefs; b.x.listes = k.listes; b.x.prem = k.prem
  b.x.poserFiche
proc relire*(x: SpeJ, r: int32, v: Value) =
  ## nouvelle version d'une ligne ; NULL : elle a disparu, ou n'a pas de document
  x.toujours.excl r
  x.deLigne.del r
  if v.isNull: return
  var l: HashSet[Cle]
  if not x.entrees(jparse(v.s[]), l): (x.toujours.incl r; return)
  var s: seq[Cle]
  for h in l: (x.post.mgetOrPut(h, @[]).add r; s.add h)
  x.deLigne[r] = s
proc lignes*(x: SpeJ, a, b: Cle, l: var seq[int32]) =
  ## les lignes dont une clé est entre a et b
  if x.clefs.len > 0:
    var r = LecteurJ(k: SocleJ(clefs: x.clefs, listes: x.listes))
    r.ouvre max(0, x.prem.upperBound(a) - 1)
    while true:
      # la liste n'est lue qu'une fois la clé atteinte : on revient alors d'un pas
      let (i, o, q, n) = (r.i, r.off, r.q, r.n)
      r.suivant(false)
      if r.fini or r.c > b: break
      if r.c >= a:
        if r.n == n: (r.i = i; r.off = o; r.q = q) else: r.ouvre r.n
        r.suivant
        while not r.fini and r.c <= b: (l.add r.l; r.suivant)
        break
  if a == b: (if a in x.post: l.add x.post[a])
  elif x.post.len > 0: (for c, z in x.post: (if c >= a and c <= b: l.add z))
proc partout*(x: SpeJ): seq[int32] = toSeq(x.toujours)

# ---------------------------------------------------------------- formes
proc union(a: var Boite, b: Boite) = (for i in 0 .. 2: (a[i] = min(a[i], b[i]); a[i + 3] = max(a[i + 3], b[i + 3])))
proc etages(x: SpeG) =
  while x.niveaux[^1].len > Branches:
    let bas = x.niveaux.high
    var h = newSeq[Boite]((x.niveaux[bas].len + Branches - 1) div Branches)
    for i in 0 ..< h.len:
      h[i] = x.niveaux[bas][i * Branches]
      for j in i * Branches + 1 ..< min(x.niveaux[bas].len, (i + 1) * Branches): h[i].union x.niveaux[bas][j]
    x.niveaux.add h
type Forme* = tuple[b: Boite, r: int32]
proc batir*(x: SpeG, l: seq[Forme]) =
  ## les formes, rangées le long d'une courbe qui garde les voisines ensemble
  var g: Boite = [Inf.float32, Inf, Inf, -Inf, -Inf, -Inf]
  for y in l: g.union y.b
  proc cle(b: Boite): uint64 =
    for i in 0 .. 2:
      let e = g[i + 3].float - g[i].float
      var v = (if e <= 0: 0'u64 else: uint64(clamp(((b[i].float + b[i + 3].float) / 2 - g[i].float) / e, 0, 1) * 2097151))
      for k in 0 ..< 21: result = result or (((v shr k) and 1) shl (3 * k + i))
  var ix = newSeq[tuple[k: uint64, i: int32]](l.len)
  for i, y in l: ix[i] = (y.b.cle, i.int32)
  ix.sort
  var f: seq[Brique]
  var h: seq[Boite]
  var i = 0
  while i < ix.len:
    let n = min(ParFeuille, ix.len - i)
    var s = newString(28 * n)
    h.add l[ix[i].i].b
    for j in 0 ..< n:
      let y = l[ix[i + j].i]
      copyMem(addr s[28 * j], unsafeAddr y.b[0], 24)
      copyMem(addr s[28 * j + 24], unsafeAddr y.r, 4)
      h[^1].union y.b
    f.add x.brique(s)
    i += n
  x.clefs = f; x.niveaux = @[h]
  x.etages
  x.plus.clear
  x.nb = l.len + x.vides.len
  x.poserFiche
iterator formes(m: Brique): Forme =
  m.lire
  var s = ""
  s.add m.s
  for j in 0 ..< s.len div 28:
    var y: Forme
    copyMem(addr y.b[0], addr s[28 * j], 24)
    copyMem(addr y.r, addr s[28 * j + 24], 4)
    yield y
proc visiter(x: SpeG, bon: proc(b: Boite): bool, l: var seq[int32]) =
  var fs: seq[int]
  proc go(n, i: int) =
    if not bon(x.niveaux[n][i]): return
    if n == 0: fs.add i
    else: (for j in i * Branches ..< min(x.niveaux[n - 1].len, (i + 1) * Branches): go(n - 1, j))
  if x.niveaux.len > 0: (for i in 0 ..< x.niveaux[^1].len: go(x.niveaux.high, i))
  for i in fs:
    let m = x.clefs[i]
    m.lire
    # pas de point sûr dans cette boucle : la brique ne peut pas partir
    for j in 0 ..< m.s.len div 28:
      var b: Boite
      copyMem(addr b[0], addr m.s[28 * j], 24)
      if bon(b): (var r: int32; copyMem(addr r, addr m.s[28 * j + 24], 4); l.add r)
  for r, b in x.plus: (if bon(b): l.add r)
proc chercher*(x: SpeG, b: Boite): seq[int32] =
  x.visiter(proc(y: Boite): bool = secoupent(y, b), result)
  nettes(result)
proc entre(a, b: Boite): tuple[pres, loin: float] =
  ## écart au moins et au plus entre deux points de ces boîtes
  for i in 0 .. 2:
    let p = max(0.0, max(a[i].float - b[i + 3].float, b[i].float - a[i + 3].float))
    let l = max(abs(a[i + 3].float - b[i].float), abs(b[i + 3].float - a[i].float))
    result.pres += p * p; result.loin += l * l
  result = (sqrt(result.pres), sqrt(result.loin))
proc voisines*(x: SpeG, q: Boite, k: int, geog: bool, rayon: float): seq[int32] =
  ## assez de lignes pour contenir les k formes les plus proches de q, et celles dont la distance est inconnue. rayon : demi-grand axe
  # un tas borné : les k plus petites distances « au plus » disent jusqu'où regarder
  var tas: seq[float]
  proc retenir(v: float) =
    if tas.len < k: (tas.add v; (if tas.len == k: tas.sort(Descending)))
    elif v < tas[0]:
      var i = 0
      tas[0] = v
      while true:
        var j = 2 * i + 1
        if j >= k: break
        if j + 1 < k and tas[j + 1] > tas[j]: inc j
        if tas[j] <= tas[i]: break
        swap(tas[i], tas[j]); i = j
  proc angle(c: float): float = 2 * arcsin(min(1.0, c / 2))
  proc auPlus(b: Boite): float = (let e = b.entre(q).loin; (if geog: angle(e) * rayon * 1.01 + 1 else: e * (1 + 1e-6)))
  proc auMoins(b: Boite): float = (let e = b.entre(q).pres; (if geog: max(0.0, angle(e) - 1e-6) * rayon * 0.99 else: e * (1 - 1e-6)))
  let perimees = marques(x.depuis)
  var ordre = newSeq[tuple[d: float, i: int32]](x.clefs.len)
  for i in 0 ..< ordre.len: ordre[i] = (x.niveaux[0][i].auMoins, i.int32)
  ordre.sort
  for r, b in x.plus: retenir(b.auPlus)
  for o in ordre:
    if tas.len == k and o.d > tas[0]: break
    for y in x.clefs[o.i].formes: (if not perimees.dans(y.r): retenir(y.b.auPlus))
  let lim = (if tas.len < k: Inf else: tas[0])
  x.visiter(proc(b: Boite): bool = b.auMoins <= lim, result)
  for r in x.vides: result.add r
  nettes(result)
proc relire*(x: SpeG, r: int32, g: Geo, b: Boite, vide: bool) =
  x.plus.del r; x.vides.excl r
  if vide: x.vides.incl r
  else:
    x.plus[r] = b
    x.srid = (if x.srid in [-2, g.srid]: g.srid else: -1)
proc oublier*(x: SpeG, r: int32) = (x.plus.del r; x.vides.excl r)
proc viderFormes*(x: SpeG) = (x.plus.clear; x.vides.clear; x.niveaux = @[]; x.srid = -2)
proc noterVide*(x: SpeG, r: int32) = x.vides.incl r

# ---------------------------------------------------------------- vecteurs
proc groupes*(x: SpeV): int = max(0, x.off.len - 1)
proc taille*(x: SpeV, g: int): int = x.off[g + 1] - x.off[g] + x.plus[g].len          ## à peu près
proc batir*(x: SpeV, listes: seq[seq[int32]]) =
  ## les centres sont en place
  var w: Suite
  var off = newSeqOfCap[int](listes.len + 1)
  x.nb = 0
  for l in listes:
    off.add w.ici
    w.s.rangsVers l
    x.nb += l.len
    if w.s.len > 4 * TailleListe: w.rendre x
  off.add w.ici
  w.rendre(x, true)
  x.off = off; x.listes = w.l
  x.plus = newSeq[seq[int32]](listes.len)
  x.ou.clear
  x.poserFiche
proc groupe*(x: SpeV, g: int, l: var seq[int32]) =
  let n = x.off[g + 1] - x.off[g]
  if n > 0: (let b = x.listes.octets(x.off[g], n); var i = 0; rangsDe(b, i, n, l))
  l.add x.plus[g]
proc relire*(x: SpeV, r: int32, g: int) =
  ## g : groupe du nouveau vecteur ; -1 : il n'y en a plus
  x.ou.del r
  if g >= 0: (x.ou[r] = g.int32; x.plus[g].add r)

# ---------------------------------------------------------------- fiche
proc reperes(): int64 = cast[int64](cleS("$.é", sv("Été")).b xor empr('n', "$.a[0]"))       ## change si les empreintes changent
proc poserFiche(x: IxSpe) =
  var s = ""
  s.wI FormeSpe; s.wI reperes(); s.wI x.nb
  if x of SpeJ:
    let x = SpeJ(x)
    s.wI x.prem.len
    for c in x.prem: (for o in c.enOctets: s.add o)
    s.ensemble x.toujours
    s.wI x.chemins.len
    for c in x.chemins: s.wS c
  elif x of SpeG:
    let x = SpeG(x)
    s.wI x.srid
    s.wI x.niveaux[0].len
    let o = s.len
    s.setLen o + 24 * x.niveaux[0].len
    if x.niveaux[0].len > 0: copyMem(addr s[o], addr x.niveaux[0][0], 24 * x.niveaux[0].len)
    s.ensemble x.vides
  else:
    let x = SpeV(x)
    s.wI x.d; s.wI x.appris; s.wS $x.mesure; s.wI x.groupes
    var av = 0
    for o in x.off: (s.wI o - av; av = o)
    let o = s.len
    s.setLen o + 4 * x.centres.len
    if x.centres.len > 0: copyMem(addr s[o], addr x.centres[0], 4 * x.centres.len)
  x.fiche = x.brique(s)
  x.lu = true; x.tout = false
proc ouvrir*(x: IxSpe) =
  ## met en place la fiche d'un index relu du disque ; si elle ne convient pas, l'index est à refaire
  if x.lu or x.tout: return
  try:
    x.fiche.lire
    var r = Rd(s: x.fiche.s)
    template exige(b: bool) = (if not b: raise newException(ValueError, ""))
    exige r.rI == FormeSpe
    exige r.rI == reperes()
    x.nb = r.rI.int
    if x of SpeJ:
      let x = SpeJ(x)
      x.prem = @[]
      for _ in 1 .. r.rI:
        var k: array[16, char]
        for i in 0 .. 15: k[i] = r.s[r.i + i]
        r.i += 16
        x.prem.add k.deOctets
      x.toujours = r.ensemble
      var c: seq[string]
      for _ in 1 .. r.rI: c.add r.rS
      exige c == x.chemins and x.prem.len == x.clefs.len
    elif x of SpeG:
      let x = SpeG(x)
      x.srid = r.rI.int
      var h = newSeq[Boite](r.rI.int)
      if h.len > 0: copyMem(addr h[0], addr r.s[r.i], 24 * h.len)
      r.i += 24 * h.len
      x.niveaux = @[h]
      x.etages
      x.vides = r.ensemble
      exige h.len == x.clefs.len
    else:
      let x = SpeV(x)
      exige r.rI == x.d
      x.appris = r.rI.int
      exige r.rS == $x.mesure
      let k = r.rI.int
      x.off = @[]
      var av = 0
      if k > 0 or r.i < r.s.len: (for _ in 0 .. k: (av += r.rI.int; x.off.add av))
      x.centres = newSeq[float32](k * x.d)
      exige r.s.len - r.i == 4 * x.centres.len
      if x.centres.len > 0: copyMem(addr x.centres[0], addr r.s[r.i], 4 * x.centres.len)
      x.plus = newSeq[seq[int32]](k)
    for l in x.depuis: x.sales.incl l        # leur nouvelle version n'était qu'en mémoire
    x.lu = true
  except SqlErr, ValueError, IndexDefect, RangeDefect:
    x.neuf
    x.tout = true
proc aFondre*(x: IxSpe): bool = not x.tout and x.lu and x.depuis.len > max(2000, x.nb div 8)
proc fondre*(x: IxSpe, nov: seq[int32] = @[]) =
  ## socle et ajouts deviennent un nouveau socle. nov : la table renumérote ses lignes, -1 pour celles qui disparaissent
  let sauf = marques(x.depuis)
  if x of SpeJ:
    let x = SpeJ(x)
    var e: seq[Entree]
    for r, l in x.deLigne: (for c in l: e.add (c, r))
    var l = @[SocleJ(clefs: x.clefs, listes: x.listes, prem: x.prem).lecteur, lecteur(move e)]
    let k = x.fusion(l, sauf, nov)
    x.clefs = k.clefs; x.listes = k.listes; x.prem = k.prem
    x.post.clear; x.deLigne.clear
    x.toujours.change nov
    if nov.len > 0: x.nb = nov.countIt(it >= 0)
  elif x of SpeG:
    let x = SpeG(x)
    var l: seq[Forme]
    proc garder(y: Forme) = (let q = nov.change(y.r); (if q >= 0: l.add (b: y.b, r: q)))
    for m in x.clefs: (for y in m.formes: (if not sauf.dans(y.r): garder(y)))
    for r, b in x.plus: garder((b, r))
    x.vides.change nov
    x.batir l
  else:
    let x = SpeV(x)
    var ls = newSeq[seq[int32]](x.groupes)
    for g in 0 ..< ls.len:
      x.plus[g] = @[]
      var l: seq[int32]
      x.groupe(g, l)
      for r in l: (if not sauf.dans(r): (let q = nov.change(r); (if q >= 0: ls[g].add q)))
    for r, g in x.ou: (let q = nov.change(r); (if q >= 0: ls[g].add q))
    for l in ls.mitems: l.sort
    x.batir ls
  x.depuis.clear
  x.sales.change nov
  if not (x of SpeG or x of SpeV): x.poserFiche

# ---------------------------------------------------------------- contrôle
proc controler*(x: IxSpe, n: int, val: proc(r: int): Value, boite: proc(v: Value): tuple[b: Boite, vide: bool]): string =
  ## chaque ligne se retrouve-t-elle dans l'index ? "" si c'est le cas. sales est vide
  let sauf = marques(x.depuis)
  var vu = newSeq[uint64](n)
  proc note(r: int32, h: uint64): bool = (if r < 0 or r >= n: return false); vu[r] += h * 0x9E3779B97F4A7C15'u64 or 1; true
  const Hors = "an entry points outside the table"
  if x of SpeJ:
    let x = SpeJ(x)
    var l = SocleJ(clefs: x.clefs, listes: x.listes).lecteur
    while not l.fini:
      for r in l.l: (if not sauf.dans(r) and not note(r, l.c.a xor (l.c.b * 31)): return Hors)
      l.suivant
    for r, s in x.deLigne: (for c in s: (if not note(r, c.a xor (c.b * 31)): return Hors))
    for r in 0 ..< n:
      let v = val(r)
      var m = 0'u64
      if not v.isNull:
        var e: HashSet[Cle]
        if x.entrees(jparse(v.s[]), e): (for c in e: m += (c.a xor (c.b * 31)) * 0x9E3779B97F4A7C15'u64 or 1)
        elif r.int32 notin x.toujours: return "row " & $r & " is missing"
      if vu[r] != m: return "row " & $r & " does not match its document"
  elif x of SpeG:
    let x = SpeG(x)
    proc emp(b: Boite): uint64 = cast[uint64](hash(b))
    for m in x.clefs: (for y in m.formes: (if not sauf.dans(y.r) and not note(y.r, y.b.emp): return Hors))
    for r, b in x.plus: (if not note(r, b.emp): return Hors)
    for r in 0 ..< n:
      let v = val(r)
      var m = 0'u64
      if not v.isNull:
        let (b, vide) = boite(v)
        if vide: (if r.int32 notin x.vides: return "row " & $r & " is missing")
        else: m = b.emp * 0x9E3779B97F4A7C15'u64 or 1
      if vu[r] != m: return "row " & $r & " does not match its shape"
  else:
    let x = SpeV(x)
    for g in 0 ..< x.groupes:
      var l: seq[int32]
      let p = x.plus[g]
      x.plus[g] = @[]
      x.groupe(g, l)
      x.plus[g] = p
      for r in l: (if not sauf.dans(r) and not note(r, 1): return Hors)
    for r, g in x.ou: (if not note(r, 1): return Hors)
    for r in 0 ..< n: (if vu[r] != (if val(r).isNull: 0'u64 else: 0x9E3779B97F4A7C15'u64): return "row " & $r & " is missing or listed twice")

# ---------------------------------------------------------------- réglages
proc cheminNet*(p: string): string =
  ## le chemin sous sa forme indexée ; vide s'il ne s'y prête pas
  result = "$"
  let ps = p.split("[*]")
  for i in 0 ..< ps.len:
    let q = ps[i]
    if i > 0: result.add "[*]"
    if q == "" or q == "$": continue
    let s = (try: jpath(if i == 0 or q[0] == '$': q else: "$" & q) except SqlErr: return "")
    for (k, n) in s.st: result.add (if n >= 0: "[" & $n & "]" else: "." & k)
proc mesureDe*(reglages: seq[string]): char =
  for r in reglages: (if r.startsWith("METRIC="): return (case r[7 .. ^1].toLowerAscii
    of "euclidean": 'e'
    of "dot": 'd'
    else: 'c'))
  'c'
