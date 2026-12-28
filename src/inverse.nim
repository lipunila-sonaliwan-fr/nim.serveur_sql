# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Index inversé : pour chaque mot, les lignes et les positions où il se trouve. Il sert à CONTAINS et aux index Lucene.
## Une ligne modifiée reçoit un nouveau numéro de document, l'ancien est marqué mort ; quand les morts sont trop nombreux, l'index est refait.
## Sur disque, l'index forme un socle qui ne change plus : vocabulaire et listes en morceaux lus à la demande par le cache de pages. Ce qui
## arrive ensuite reste en mémoire ; seuls les numéros des lignes touchées sont gardés, et relues au redémarrage. Quand il y en a trop, un point
## de contrôle fond le tout en un nouveau socle.
## Puis le langage de recherche de Lucene (analyseur classique) et son classement BM25.
import std/[strutils, unicode, tables, sets, math, algorithm, hashes]
import valeurs, fonctions, pages, racines

const
  Decoupe* = 1                  ## à changer si mots() découpe autrement : les index déjà écrits sont alors refaits
  MorcListe = 65536             ## octets d'un morceau des listes
  MorcVoc = 8000                ## octets d'un morceau du vocabulaire
type
  Morceau* = ref object of PagedObj
    s: string
  Socle* = ref object
    fiche*: Morceau             ## lignes, longueurs, sommes et premiers mots des morceaux du vocabulaire
    voc*, listes*: seq[Morceau]
    docs*: int
    prem: seq[string]           ## premier mot de chaque morceau du vocabulaire
    lu: bool                    ## la fiche est en place
  Post = object
    b: string                   ## suite d'entiers de longueur variable : écart de document, nombre, écarts de position
    dern, n: int32              ## dernier document ; documents
  InvIx* = ref object
    cols*: seq[int]             ## colonnes de la table
    ai*: seq[bool]              ## accents ignorés
    voc: Table[string, int32]   ## « champ, mot » -> rang
    posts: seq[Post]
    tri, neufs: seq[string]     ## vocabulaire trié ; mots arrivés depuis
    rids: seq[int32]            ## document -> ligne
    docDe: seq[int32]           ## ligne -> document, -1 s'il n'y en a pas
    vivant: seq[bool]
    lens: seq[int32]            ## mots de chaque champ de chaque document
    sommes: seq[int64]
    nb*, morts*: int
    sales*: HashSet[int32]      ## lignes à relire
    depuis*: HashSet[int32]     ## lignes relues depuis que le socle est écrit
    socle*: Socle               ## partie sur disque : documents 0 ..< socle.docs
    emp*: seq[Hash]             ## vue : empreinte de la ligne de chaque document du socle
    sig*: string                ## vue : ses colonnes, telles qu'indexées
    tout*: bool                 ## tout est à refaire
proc neufInv*(cols: seq[int], ai: seq[bool] = @[]): InvIx = InvIx(cols: cols, ai: (if ai.len > 0: ai else: newSeq[bool](cols.len)), sommes: newSeq[int64](cols.len), tout: true)
proc vider*(x: InvIx) =
  x.voc.clear; x.posts = @[]; x.tri = @[]; x.neufs = @[]; x.rids = @[]; x.docDe = @[]; x.vivant = @[]; x.lens = @[]
  for s in x.sommes.mitems: s = 0
  x.nb = 0; x.morts = 0; x.sales.clear; x.depuis.clear; x.socle = nil; x.emp = @[]; x.tout = false
proc nDocs*(x: InvIx): int = (if x.socle != nil and not x.socle.lu: x.socle.docs else: x.rids.len)
proc marquer*(x: InvIx, r: int) {.inline.} =
  ## la ligne r a changé
  if x.tout: return
  x.sales.incl r.int32
  if x.sales.len > 50_000 and x.sales.len > x.nDocs: (x.tout = true; x.sales.clear)
proc total*(x: InvIx): int64 = (for s in x.sommes: result += s)

proc vI*(b: var string, v: int) =
  var v = v
  while v >= 128: (b.add chr((v and 127) or 128); v = v shr 7)
  b.add chr(v)
proc rI*(b: string, i: var int): int {.inline.} =
  var d = 0
  while true:
    let c = b[i].ord
    inc i
    result = result or ((c and 127) shl d)
    if c < 128: break
    d += 7
proc sansAccent(r: Rune): string = (let k = baseChar(r); (if k < 128: $chr(k) else: $Rune(k)))
iterator mots*(s: string, ai = false): string =
  ## suites de lettres, de chiffres et de _, en minuscules
  var w = ""
  var i = 0
  while i < s.len:
    let c = s[i]
    if c < '\x80':
      inc i
      if c in Letters + Digits + {'_'}: w.add toLowerAscii(c)
      elif w.len > 0:
        yield w
        w.setLen 0
    else:
      var r: Rune
      fastRuneAt(s, i, r)
      if r.isAlpha or w.len > 0 and r.int in 0x300 .. 0x36F: (let l = r.toLower; (if ai: w.add sansAccent(l) else: w.add $l))
      elif w.len > 0:
        yield w
        w.setLen 0
  if w.len > 0: yield w
proc plierMot(s: string, ai: bool): string = (for r in runes(s): (let l = r.toLower; (if ai: result.add sansAccent(l) else: result.add $l)))

proc retirer*(x: InvIx, rid: int32) =
  if rid >= x.docDe.len or x.docDe[rid] < 0: return
  let d = x.docDe[rid]
  x.docDe[rid] = -1
  if x.vivant[d]:
    x.vivant[d] = false; dec x.nb; inc x.morts
    for f in 0 ..< x.cols.len: x.sommes[f] -= x.lens[d * x.cols.len + f]
proc ajouter*(x: InvIx, rid: int32, textes: openArray[string]) =
  ## un document : le texte de chaque champ
  x.retirer rid
  let d = x.rids.len.int32
  x.rids.add rid
  while x.docDe.len <= rid: x.docDe.add -1
  x.docDe[rid] = d
  x.vivant.add true
  inc x.nb
  var ici: OrderedTable[string, seq[int32]]
  for f, t in textes:
    ici.clear
    var p = 0'i32
    var cle = $chr(f + 1)
    for m in mots(t, x.ai[f]):
      cle.setLen 1; cle.add m
      ici.mgetOrPut(cle, @[]).add p
      inc p
    x.lens.add p
    x.sommes[f] += p
    for k, l in ici:
      var r = x.voc.getOrDefault(k, -1)
      if r < 0:
        r = x.posts.len.int32
        x.voc[k] = r; x.posts.add Post(dern: 0); x.neufs.add k
      let q = addr x.posts[r]
      q.b.vI int(d - q.dern); q.b.vI l.len
      var av = 0'i32
      for z in l: (q.b.vI int(z - av); av = z)
      q.dern = d; inc q.n
proc rangerVoc(x: InvIx) =
  if x.neufs.len > 256 or x.tri.len == 0 and x.neufs.len > 0:
    x.tri.add x.neufs; x.neufs = @[]
    x.tri.sort
proc rangeVoc*(x: InvIx) = x.rangerVoc        ## à faire sous verrou, avant toute recherche

# ---------------------------------------------------------------- socle sur disque
method isMain*(m: Morceau): bool = true
method encode*(m: Morceau): string = m.s
method unload*(m: Morceau) = m.s = ""
proc neufMorceau(s: sink string): Morceau =
  result = Morceau(s: s)
  result.dirty = true
  result.enter(result.s.len + 120)
proc lire*(m: Morceau) =
  if not pret(m):
    charger(m, m.loc.len.int + 120):
      m.s = m.fetch
      m.inscrire(m.s.len + 120)
  chaud(m)
proc octets(k: Socle, off, n: int): string =
  ## une liste, recopiée : elle peut être à cheval sur plusieurs morceaux
  result = newString(n)
  var i = 0
  while i < n:
    let m = k.listes[(off + i) div MorcListe]
    m.lire
    let d = (off + i) mod MorcListe
    let z = min(n - i, m.s.len - d)
    if z <= 0: raise err(824, "Index inversé illisible.", 24)
    copyMem(addr result[i], addr m.s[d], z)
    i += z
iterator duMorceau(m: Morceau): tuple[mot: string, n, off, lg: int] =
  m.lire
  var b = ""                   # une vraie copie : le morceau peut quitter le cache pendant le parcours
  b.add m.s
  var i = 0
  var mot = ""
  var off = rI(b, i)
  while i < b.len:
    let commun = rI(b, i)
    let z = rI(b, i)
    mot.setLen commun
    mot.add b[i ..< i + z]
    i += z
    let n = rI(b, i)
    let lg = rI(b, i)
    yield (mot, n, off, lg)
    off += lg
proc trouver(k: Socle, cle: string): tuple[off, lg: int] =
  if k == nil: return
  let i = k.prem.upperBound(cle) - 1
  if i < 0: return
  for (m, n, off, lg) in k.voc[i].duMorceau:
    if m == cle: return (off, lg)
    if m > cle: return
iterator listesDe(x: InvIx, cle: string): string =
  ## la liste du socle, puis celle des documents arrivés depuis ; les deux portent des numéros absolus
  let (off, lg) = x.socle.trouver(cle)
  if lg > 0: yield x.socle.octets(off, lg)
  let r = x.voc.getOrDefault(cle, -1)
  if r >= 0: yield x.posts[r].b
iterator occurrences(x: InvIx, cle: string): tuple[d: int32, pos: seq[int32]] =
  var pos: seq[int32]
  for b in x.listesDe(cle):
    var i = 0
    var d = 0
    while i < b.len:
      d += rI(b, i)
      let n = rI(b, i)
      if x.vivant[d]:
        pos.setLen n
        var p = 0
        for k in 0 ..< n: (p += rI(b, i); pos[k] = p.int32)
        yield (d.int32, pos)
      else: (for k in 0 ..< n: discard rI(b, i))
iterator frequences(x: InvIx, cle: string): tuple[d: int32, n: int] =
  for b in x.listesDe(cle):
    var i = 0
    var d = 0
    while i < b.len:
      d += rI(b, i)
      let n = rI(b, i)
      for k in 0 ..< n: (while b[i] >= '\x80': inc i); inc i
      if x.vivant[d]: yield (d.int32, n)
iterator motsDe*(x: InvIx, f: int, debut: string): string =
  ## vocabulaire d'un champ, sans son numéro, à partir d'un début
  let c = chr(f + 1) & debut
  if x.socle != nil:
    var j = max(0, x.socle.prem.upperBound(c) - 1)
    block socle:
      while j < x.socle.voc.len:
        for e in x.socle.voc[j].duMorceau:
          if e.mot.startsWith(c): yield e.mot[1 .. ^1]
          elif e.mot > c: break socle
        inc j
  var i = x.tri.lowerBound(c)
  while i < x.tri.len and x.tri[i].startsWith(c):
    if x.socle.trouver(x.tri[i]).lg == 0: yield x.tri[i][1 .. ^1]
    inc i
  for k in x.neufs:
    if k.startsWith(c) and x.socle.trouver(k).lg == 0: yield k[1 .. ^1]
iterator tousMots(x: InvIx): tuple[mot: string, off, lg, r: int] =
  ## tout le vocabulaire, trié : place de la liste dans le socle et rang de celle des ajouts, -1 s'il n'y en a pas
  var nv = x.tri & x.neufs
  nv.sort
  var i = 0
  if x.socle != nil:
    for m in x.socle.voc:
      for e in m.duMorceau:
        while i < nv.len and nv[i] < e.mot:
          yield (nv[i], 0, 0, x.voc[nv[i]].int)
          inc i
        var r = -1
        if i < nv.len and nv[i] == e.mot: (r = x.voc[nv[i]].int; inc i)
        yield (e.mot, e.off, e.lg, r)
  while i < nv.len:
    yield (nv[i], 0, 0, x.voc[nv[i]].int)
    inc i
proc ecrireFiche(x: InvIx) =
  ## documents du socle : ligne (-1 : mort), longueur de chaque champ, empreinte
  let k = x.socle
  var s = ""
  s.wI Decoupe; s.wI k.docs; s.wI x.cols.len
  var av = 0
  for d in 0 ..< k.docs:
    let l = (if x.vivant[d]: x.rids[d].int else: -1)
    s.wI l - av; av = l
  for i in 0 ..< k.docs * x.cols.len: s.vI x.lens[i].int
  s.wI k.prem.len
  for p in k.prem: s.wS p
  s.wI x.emp.len
  let o = s.len
  s.setLen o + 8 * x.emp.len
  if x.emp.len > 0: copyMem(addr s[o], addr x.emp[0], 8 * x.emp.len)
  k.fiche = neufMorceau(s)
proc ouvrirSocle*(x: InvIx): bool =
  ## met en mémoire la fiche du socle ; faux : l'index est à refaire
  let k = x.socle
  if k == nil or k.lu: return true
  try:
    k.fiche.lire
    var r = Rd(s: k.fiche.s)
    if r.rI != Decoupe or r.rI != k.docs or r.rI != x.cols.len: raise newException(ValueError, "")
    x.rids = newSeq[int32](k.docs); x.vivant = newSeq[bool](k.docs); x.lens = newSeq[int32](k.docs * x.cols.len)
    x.nb = 0; x.morts = 0
    for z in x.sommes.mitems: z = 0
    var av = 0
    var mx = -1
    for d in 0 ..< k.docs:
      av += r.rI.int
      x.rids[d] = av.int32; x.vivant[d] = av >= 0
      mx = max(mx, av)
      if av >= 0: inc x.nb else: inc x.morts
    x.docDe = newSeq[int32](mx + 1)
    for z in x.docDe.mitems: z = -1
    for d in 0 ..< k.docs: (if x.vivant[d]: x.docDe[x.rids[d]] = d.int32)
    for i in 0 ..< x.lens.len:
      let l = rI(r.s, r.i)
      x.lens[i] = l.int32
      if x.vivant[i div x.cols.len]: x.sommes[i mod x.cols.len] += l
    k.prem = @[]
    for _ in 1 .. r.rI: k.prem.add r.rS
    x.emp = newSeq[Hash](r.rI.int)
    if x.emp.len > 0: copyMem(addr x.emp[0], addr r.s[r.i], 8 * x.emp.len)
    if k.prem.len != k.voc.len: raise newException(ValueError, "")
    for l in x.depuis: x.sales.incl l
    k.lu = true
    result = true
  except SqlErr, ValueError, IndexDefect, RangeDefect:
    x.vider
    x.tout = true
proc aFondre*(x: InvIx): bool =
  ## trop de choses en mémoire à côté du socle ?
  if x.tout: false
  elif x.socle == nil: x.rids.len > 0
  elif not x.socle.lu: false
  else: x.rids.len - x.socle.docs + x.morts > max(2000, x.nb div 8)
proc fondre*(x: InvIx, emp: proc(ligne: int): Hash = nil) =
  ## socle et ajouts deviennent un nouveau socle, sans les documents morts. Moteur pour soi seul.
  var nov = newSeq[int32](x.rids.len)
  var n = 0'i32
  for d in 0 ..< nov.len: (if x.vivant[d]: (nov[d] = n; inc n) else: nov[d] = -1)
  let k = Socle(docs: n.int, lu: true)
  var liste, voc, dernier = ""
  var base = 0
  proc rendre(tout: bool) =
    var i = 0
    while liste.len - i >= MorcListe or tout and i < liste.len:
      k.listes.add neufMorceau(liste[i ..< min(liste.len, i + MorcListe)])
      i += MorcListe
    base += min(i, liste.len)
    liste = (if i >= liste.len: "" else: liste[i .. ^1])
  for (m, off, lg, r) in x.tousMots:
    let o = liste.len
    var df, av = 0
    for tour in 0 .. 1:
      if tour == 0 and lg == 0 or tour == 1 and r < 0: continue
      let b = (if tour == 0: x.socle.octets(off, lg) else: x.posts[r].b)
      var i, d = 0
      while i < b.len:
        d += rI(b, i)
        let a = i
        let c = rI(b, i)
        for q in 0 ..< c: (while b[i] >= '\x80': inc i); inc i
        if nov[d] >= 0:
          liste.vI int(nov[d]) - av
          let z = liste.len
          liste.setLen z + i - a
          copyMem(addr liste[z], unsafeAddr b[a], i - a)
          av = nov[d]; inc df
    if df == 0: continue
    if voc.len == 0: (voc.vI base + o; dernier = ""; k.prem.add m)
    var c = 0
    while c < min(m.len, dernier.len) and m[c] == dernier[c]: inc c
    voc.vI c; voc.vI m.len - c; voc.add m[c .. ^1]; voc.vI df; voc.vI liste.len - o
    dernier = m
    if voc.len >= MorcVoc: (k.voc.add neufMorceau(voc); voc = "")
    if liste.len >= 4 * MorcListe: rendre(false)
  if voc.len > 0: k.voc.add neufMorceau(voc)
  rendre(true)
  # tout est bâti : le nouveau socle prend la place de l'ancien
  let nc = x.cols.len
  var (rids, lens) = (newSeqOfCap[int32](n), newSeqOfCap[int32](n.int * nc))
  for d in 0 ..< nov.len: (if nov[d] >= 0: (rids.add x.rids[d]; (for f in 0 ..< nc: lens.add x.lens[d * nc + f])))
  x.rids = rids; x.lens = lens
  x.vivant = newSeq[bool](n)
  for d in 0 ..< n.int: (x.vivant[d] = true; x.docDe[rids[d]] = d.int32)
  x.voc.clear; x.posts = @[]; x.tri = @[]; x.neufs = @[]
  x.nb = n.int; x.morts = 0
  x.depuis.clear
  x.socle = k
  x.emp = @[]
  if emp != nil: (for r in rids: x.emp.add emp(r.int))
  x.ecrireFiche
proc renumeroter*(x: InvIx, nouveau: proc(ligne: int): int) =
  ## les lignes de la table ont changé de numéro ; -1 : ligne disparue
  if x.tout or not x.ouvrirSocle: return
  for r in 0 ..< x.docDe.len: (if x.docDe[r] >= 0 and nouveau(r) < 0: x.retirer r.int32)
  var mx = -1
  for d in 0 ..< x.rids.len: (if x.vivant[d]: (x.rids[d] = nouveau(x.rids[d].int).int32; mx = max(mx, x.rids[d].int)))
  x.docDe = newSeq[int32](mx + 1)
  for z in x.docDe.mitems: z = -1
  for d in 0 ..< x.rids.len: (if x.vivant[d]: x.docDe[x.rids[d]] = d.int32)
  proc refait(h: var HashSet[int32]) =
    var g: HashSet[int32]
    for r in h: (let q = nouveau(r.int); if q >= 0: g.incl q.int32)
    h = g
  x.sales.refait; x.depuis.refait
  if x.socle != nil: x.ecrireFiche
proc rattacher*(x: InvIx, lignes: Table[Hash, seq[int32]], n: int) =
  ## vue relue après un démarrage : chaque document retrouve sa ligne par son contenu, le reste est à indexer
  if not x.ouvrirSocle: return
  if x.emp.len != x.socle.docs: (x.vider; x.tout = true; return)
  var reste = lignes
  x.docDe = newSeq[int32](n)
  for z in x.docDe.mitems: z = -1
  for d in 0 ..< x.socle.docs:
    if not x.vivant[d]: continue
    var l = -1'i32
    reste.withValue(x.emp[d], q): (if q[].len > 0: l = q[].pop)
    if l >= 0: (x.rids[d] = l; x.docDe[l] = d.int32)
    else:
      x.vivant[d] = false; dec x.nb; inc x.morts
      for f in 0 ..< x.cols.len: x.sommes[f] -= x.lens[d * x.cols.len + f]
  x.sales.clear; x.depuis.clear
  for q in reste.values: (for l in q: x.sales.incl l)
proc pareil*(x, y: InvIx): string =
  ## contrôle de cohérence : mêmes mots, mêmes lignes, mêmes places ; "" si c'est le cas
  if x.nb != y.nb: return $x.nb & " documents for " & $y.nb & " rows"
  if x.sommes != y.sommes: return "wrong lengths"
  proc vus(z: InvIx, m: string): seq[(int32, seq[int32])] =
    for (d, p) in z.occurrences(m): result.add (z.rids[d], p)
    result.sort(proc(a, b: (int32, seq[int32])): int = cmp(a[0], b[0]))
  var a: HashSet[string]
  for (m, off, lg, r) in x.tousMots:
    let v = x.vus(m)
    if v.len == 0: continue
    a.incl m
    if v != y.vus(m): return "word '" & m[1 .. ^1] & "' does not match the rows"
  for (m, off, lg, r) in y.tousMots:
    if m notin a and y.vus(m).len > 0: return "word '" & m[1 .. ^1] & "' is missing"
proc octetsDisque*(x: InvIx): int =
  if x.socle != nil:
    for m in x.socle.voc & x.socle.listes & @[x.socle.fiche]: result += (if m.loc.len > 0: m.loc.len.int else: m.s.len)

# ---------------------------------------------------------------- résultats : documents croissants et leurs notes
type
  Trouves* = object
    d*: seq[int32]
    s*: seq[float32]
proc et(a, b: Trouves): Trouves =
  var (i, j) = (0, 0)
  while i < a.d.len and j < b.d.len:
    if a.d[i] == b.d[j]: (result.d.add a.d[i]; result.s.add a.s[i] + b.s[j]; inc i; inc j)
    elif a.d[i] < b.d[j]: inc i else: inc j
proc ou(a, b: Trouves, maxi = false): Trouves =
  if a.d.len == 0: return b
  if b.d.len == 0: return a
  var (i, j) = (0, 0)
  while i < a.d.len or j < b.d.len:
    if j >= b.d.len or i < a.d.len and a.d[i] < b.d[j]: (result.d.add a.d[i]; result.s.add a.s[i]; inc i)
    elif i >= a.d.len or b.d[j] < a.d[i]: (result.d.add b.d[j]; result.s.add b.s[j]; inc j)
    else: (result.d.add a.d[i]; result.s.add (if maxi: max(a.s[i], b.s[j]) else: a.s[i] + b.s[j]); inc i; inc j)
proc sans(a, b: Trouves): Trouves =
  var j = 0
  for i, d in a.d:
    while j < b.d.len and b.d[j] < d: inc j
    if j >= b.d.len or b.d[j] != d: (result.d.add d; result.s.add a.s[i])
proc aussi(a, b: Trouves): Trouves =
  ## a, dont la note monte quand b y est aussi
  result = a
  var j = 0
  for i, d in a.d:
    while j < b.d.len and b.d[j] < d: inc j
    if j < b.d.len and b.d[j] == d: result.s[i] += b.s[j]
proc fois(a: var Trouves, k: float) = (if k != 1: (for s in a.s.mitems: s = s * k))
proc tous(x: InvIx): Trouves = (for d in 0 ..< x.rids.len: (if x.vivant[d]: (result.d.add d.int32; result.s.add 1)))
proc bm25(x: InvIx, d: int32, f: int, tf: float, df: int): float =
  let idf = ln(1 + (x.nb.float - df.float + 0.5) / (df.float + 0.5))
  let moy = max(1.0, x.sommes[f].float / max(1, x.nb).float)
  idf * tf / (tf + 1.2 * (0.25 + 0.75 * x.lens[d.int * x.cols.len + f].float / moy))
proc parMot(x: InvIx, f: int, m: string): Trouves =
  var n: seq[int]
  for (d, k) in x.frequences(chr(f + 1) & m): (result.d.add d; n.add k)
  for i, d in result.d: result.s.add x.bm25(d, f, n[i].float, n.len).float32
proc memeRacine(x: InvIx, f: int, r: string, l: Langue): seq[string] =
  ## les mots du vocabulaire du champ f qui ont cette racine
  var c: seq[string]
  for z in x.motsDe(f, debutCommun(r)): c.add z
  for z in c: (if racine(z, l) == r: result.add z)
proc variantes(x: InvIx, f: int, m: string, lg: seq[Langue]): seq[string] =
  for l in lg: (for z in x.memeRacine(f, racine(m, l), l): (if z notin result: result.add z))
  if result.len == 0: result = @[m]
proc parRacine(x: InvIx, f: int, l: seq[string]): Trouves =
  ## toutes les formes comptent comme un seul mot
  if l.len == 1: return x.parMot(f, l[0])
  var n: Table[int32, int]
  for m in l: (for (d, k) in x.frequences(chr(f + 1) & m): n.mgetOrPut(d, 0) += k)
  for d in n.keys: result.d.add d
  result.d.sort
  for d in result.d: result.s.add x.bm25(d, f, n[d].float, n.len).float32
proc phrase(x: InvIx, f: int, m: seq[string], ecart: int, lg: seq[Langue]): Trouves =
  ## mots à la suite ; ecart : déplacements permis en tout
  if m.len == 1: return (if lg.len > 0: x.parRacine(f, x.variantes(f, m[0], lg)) else: x.parMot(f, m[0]))
  # du mot le plus rare au plus courant : les documents communs d'abord
  var listes: seq[Table[int32, seq[int32]]]
  var communs: seq[int32]
  for k, w in m:
    var t: Table[int32, seq[int32]]
    var ds: seq[int32]
    var j = 0
    var occ: seq[tuple[d: int32, pos: seq[int32]]]
    if lg.len == 0: (for (d, pos) in x.occurrences(chr(f + 1) & w): occ.add (d, pos))
    else:
      var u: Table[int32, seq[int32]]
      for z in x.variantes(f, w, lg): (for (d, pos) in x.occurrences(chr(f + 1) & z): u.mgetOrPut(d, @[]).add pos)
      for d, pos in u.mpairs: (pos.sort; occ.add (d, pos))
      occ.sort(proc(a, b: tuple[d: int32, pos: seq[int32]]): int = cmp(a.d, b.d))
    for (d, pos) in occ:
      if k > 0:
        while j < communs.len and communs[j] < d: inc j
        if j >= communs.len: break
        if communs[j] != d: continue
      var p = pos
      for z in p.mitems: z -= k.int32         # place du début de la phrase si ce mot est à la sienne
      t[d] = p; ds.add d
    communs = ds
    listes.add t
    if ds.len == 0: return
  var tf: seq[float]
  for d in communs:
    var n = 0.0
    if ecart == 0:
      for p in listes[0][d]:
        var ok = true
        for k in 1 .. listes.high: (if listes[k][d].binarySearch(p) < 0: (ok = false; break))
        if ok: n += 1
    else:
      # plus petit intervalle qui contient une place de chaque mot
      var ii = newSeq[int](listes.len)
      while true:
        var (mn, mx, qui) = (high(int32), low(int32), 0)
        for k in 0 .. listes.high: (let v = listes[k][d][ii[k]]; (if v < mn: (mn = v; qui = k)); mx = max(mx, v))
        if mx - mn <= ecart: n += 1 / (1 + int(mx - mn))
        inc ii[qui]
        if ii[qui] >= listes[qui][d].len: break
    if n > 0: (result.d.add d; tf.add n)
  for i, d in result.d: result.s.add x.bm25(d, f, tf[i], result.d.len).float32
proc union(x: InvIx, f: int, l: seq[string]): Trouves =
  ## documents qui contiennent l'un des mots ; note constante, comme Lucene
  if l.len == 0: return
  var vu = newSeq[bool](x.rids.len)
  for m in l: (for (d, n) in x.frequences(chr(f + 1) & m): vu[d] = true)
  for d in 0 ..< vu.len: (if vu[d]: (result.d.add d.int32; result.s.add 1))

# ---------------------------------------------------------------- CONTAINS : lignes possibles
proc lignesAvec*(x: InvIx, m: seq[string], prefixe: bool, champs: seq[int]): seq[int32] =
  ## documents où chaque mot se trouve dans l'un des champs ; le contrôle exact de la phrase vient après
  var r: Trouves
  for k, w in m:
    var t: Trouves
    for f in champs:
      if w[0] == '\1':
        let l = (if w[1 .. 2] == "fr": lgFr else: lgEn)
        t = ou(t, x.union(f, x.memeRacine(f, w[3 .. ^1], l)))
      elif prefixe and k == m.high:
        var l: seq[string]
        for z in x.motsDe(f, w): l.add z
        t = ou(t, x.union(f, l))
      else: t = ou(t, x.parMot(f, w))
    r = (if k == 0: t else: et(r, t))
  r.d
proc ligneDe*(x: InvIx, d: int32): int32 = x.rids[d]

# ---------------------------------------------------------------- langage de recherche de Lucene
type
  LuK* = enum luMot, luPhrase, luJoker, luFlou, luRegex, luPlage, luTout, luBool, luTexte
  LuQ* = ref object
    k*: LuK
    champ*: int                  ## -1 : tous
    t*, t2*: string              ## texte ; seconde borne
    n: int                       ## écart d'une phrase, distance d'un mot flou
    ina, inb: bool               ## bornes comprises
    boost: float
    a: seq[tuple[q: LuQ, o: char]]        ## '+' exigé, '-' exclu, ' ' souhaité
  Typee* = proc(champ: int, op: char, a, b: string, ina, inb: bool): seq[int32]      ## champ qui n'est pas du texte : '=' ou 'p' plage ; numéros de ligne
proc lireLucene*(s: string, noms: seq[string]): LuQ =
  var i = 0
  var prof = 0
  proc faux(m = "") = raise err(7630, "Syntaxe Lucene incorrecte" & (if m != "": " (" & m & ")" else: "") & " près de « " & (if i < s.len: s[i ..< min(s.len, i + 20)] else: "la fin") & " » dans « " & s[0 ..< min(s.len, 200)] & " ».", 15)
  proc bl() = (while i < s.len and s[i] in Whitespace: inc i)
  proc est(m: string): bool =
    bl()
    s.continuesWith(m, i) and (i + m.len >= s.len or s[i + m.len] in Whitespace + {'(', '"', '+', '-', '/', '['})
  const Fin = Whitespace + {'(', ')', '"', '[', ']', '{', '}', '^', '~', ':'}
  proc nombre(): float =
    let d = i
    while i < s.len and s[i] in Digits + {'.'}: inc i
    if d == i: return -1
    try: parseFloat(s[d ..< i]) except ValueError: (faux("nombre"); 0.0)
  proc requete(champ: int): LuQ
  proc terme(champ: int): LuQ =
    bl()
    if i >= s.len: faux()
    var champ = champ
    result = LuQ(boost: 1, champ: champ)
    let c = s[i]
    if c == '(':
      inc i; inc prof
      if prof > 100: faux("trop de parenthèses")
      result = LuQ(k: luBool, boost: 1, a: @[(requete(champ), '+')])
      bl()
      if i >= s.len or s[i] != ')': faux("parenthèse")
      inc i; dec prof
    elif c == '"':
      inc i
      var t = ""
      while i < s.len and s[i] != '"': ((if s[i] == '\\' and i + 1 < s.len: inc i); t.add s[i]; inc i)
      if i >= s.len: faux("guillemet")
      inc i
      result.k = luPhrase; result.t = t
      if i < s.len and s[i] == '~': (inc i; result.n = max(0, nombre().int))
    elif c == '/':
      inc i
      var t = ""
      while i < s.len and s[i] != '/': ((if s[i] == '\\' and i + 1 < s.len and s[i + 1] == '/': inc i); t.add s[i]; inc i)
      if i >= s.len: faux("expression régulière")
      inc i
      result.k = luRegex; result.t = t
    elif c in {'[', '{'}:
      result.k = luPlage; result.ina = c == '['
      inc i
      proc borne(): string =
        bl()
        if i < s.len and s[i] == '"': (inc i; (while i < s.len and s[i] != '"': (result.add s[i]; inc i)); inc i)
        else: (while i < s.len and s[i] notin Whitespace + {']', '}'}: ((if s[i] == '\\' and i + 1 < s.len: inc i); result.add s[i]; inc i))
      result.t = borne()
      bl()
      if not s.continuesWith("TO", i): faux("TO attendu")
      i += 2
      result.t2 = borne()
      bl()
      if i >= s.len or s[i] notin {']', '}'}: faux("borne")
      result.inb = s[i] == ']'
      inc i
    else:
      var t = ""
      var joker = false
      var brut = ""                  # avec ses échappements, pour les jokers
      while i < s.len and s[i] notin Fin:
        if s[i] == '\\' and i + 1 < s.len: (t.add s[i + 1]; brut.add '\\'; brut.add s[i + 1]; i += 2)
        else: ((if s[i] in {'*', '?'}: joker = true); t.add s[i]; brut.add s[i]; inc i)
      if t == "" or brut in ["AND", "OR", "NOT"]: faux()
      if i < s.len and s[i] == ':':
        inc i
        if t == "*":
          if i < s.len and s[i] == '*': (inc i; result.k = luTout; return)
          champ = -1
        else:
          champ = noms.find(t.toLowerAscii)
          if champ < 0: raise err(207, "Champ « " & t & " » absent de l'index Lucene : " & noms.join(", ") & ".")
        return terme(champ)
      result.k = (if joker: luJoker else: luMot); result.t = (if joker: brut else: t)
      if i < s.len and s[i] == '~':
        inc i
        let n = nombre()
        result.k = luFlou
        # ancienne notation, ~0.8 : part de lettres communes
        result.n = (if n < 0: 2 elif n >= 1: min(2, n.int) else: min(2, int((1 - n) * t.runeLen.float)))
    if i < s.len and s[i] == '^': (inc i; let n = nombre(); (if n < 0: faux("poids")); result.boost = n)
  proc requete(champ: int): LuQ =
    ## mêmes règles que l'analyseur classique : AND exige ses deux voisins, OR les laisse facultatifs
    result = LuQ(k: luBool, boost: 1)
    while true:
      bl()
      if i >= s.len or s[i] == ')': break
      var conj = ' '
      if result.a.len > 0:
        if est("AND"): (conj = '&'; i += 3) elif s.continuesWith("&&", i): (conj = '&'; i += 2)
        elif est("OR"): i += 2 elif s.continuesWith("||", i): i += 2
      bl()
      var o = ' '
      if est("NOT"): (o = '-'; i += 3)
      elif i < s.len and s[i] in {'+', '-', '!'}: (o = (if s[i] == '+': '+' else: '-'); inc i)
      let q = terme(champ)
      if conj == '&':
        if result.a[^1].o == ' ': result.a[^1].o = '+'
        if o == ' ': o = '+'
      result.a.add (q, o)
    if result.a.len == 0: faux("requête vide")
  if s.strip == "": raise err(7645, "Null or empty full-text predicate.", 15)
  result = requete(-1)
  bl()
  if i < s.len: faux()
proc distance(a, b: seq[Rune], maxi: int): int =
  ## insertions, retraits, remplacements et échanges de voisins ; maxi + 1 au-delà
  if abs(a.len - b.len) > maxi: return maxi + 1
  var p2, p1, p0: seq[int]
  p1 = newSeq[int](b.len + 1); p0 = newSeq[int](b.len + 1); p2 = newSeq[int](b.len + 1)
  for j in 0 .. b.len: p1[j] = j
  for i in 1 .. a.len:
    p0[0] = i
    var mn = i
    for j in 1 .. b.len:
      p0[j] = min(min(p1[j] + 1, p0[j - 1] + 1), p1[j - 1] + ord(a[i - 1] != b[j - 1]))
      if i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]: p0[j] = min(p0[j], p2[j - 2] + 1)
      mn = min(mn, p0[j])
    if mn > maxi: return maxi + 1
    swap(p2, p1); swap(p1, p0)
  p1[b.len]
proc joker(m, p: seq[Rune], esc: seq[bool]): bool =
  var (i, j, et, mk) = (0, 0, -1, 0)
  while i < m.len:
    if j < p.len and not esc[j] and p[j] == Rune('*'): (et = j; mk = i; inc j)
    elif j < p.len and (not esc[j] and p[j] == Rune('?') or p[j] == m[i]): (inc i; inc j)
    elif et >= 0: (j = et + 1; inc mk; i = mk)
    else: return false
  while j < p.len and not esc[j] and p[j] == Rune('*'): inc j
  j == p.len
proc evaluer*(x: InvIx, q: LuQ, texte: seq[bool], typee: Typee, lg: seq[Langue] = @[]): Trouves =
  ## lg : l'analyseur rapproche les formes d'un même mot, selon ces langues
  ## texte : quels champs sont du texte ; typee répond pour les autres
  proc parLignes(l: seq[int32]): Trouves =
    for r in l: (if r < x.docDe.len and x.docDe[r] >= 0: result.d.add x.docDe[r])
    result.d.sort
    for _ in result.d: result.s.add 1
  proc surChamps(q: LuQ, f: proc(c: int): Trouves): Trouves = (if q.champ >= 0: f(q.champ) else: (var r: Trouves; (for c in 0 ..< x.cols.len: r = ou(r, f(c))); r))
  proc go(q: LuQ): Trouves =
    case q.k
    of luTout: result = x.tous
    of luMot, luPhrase, luFlou, luTexte:
      result = surChamps(q, proc(c: int): Trouves =
        if not texte[c]: return parLignes(typee(c, '=', q.t, "", true, true))
        var l: seq[string]
        for m in mots(q.t, x.ai[c]): l.add m
        if l.len == 0: return
        if q.k == luPhrase: return x.phrase(c, l, q.n, lg)
        if q.k == luFlou:
          let w = plierMot(q.t, x.ai[c]).toRunes
          for m in x.motsDe(c, ""):
            let d = distance(w, m.toRunes, q.n)
            if d <= q.n: (var t = x.parMot(c, m); t.fois(1 - d.float / max(1, min(w.len, m.runeLen)).float); result = ou(result, t, true))
          return
        for m in l: result = ou(result, (if lg.len > 0: x.parRacine(c, x.variantes(c, m, lg)) else: x.parMot(c, m))))
    of luJoker, luRegex:
      result = surChamps(q, proc(c: int): Trouves =
        if q.k == luJoker and q.t == "*":         # champ rempli
          if not texte[c]: return parLignes(typee(c, 'p', "*", "*", true, true))
          for d in 0 ..< x.rids.len: (if x.vivant[d] and x.lens[d * x.cols.len + c] > 0: (result.d.add d.int32; result.s.add 1))
          return
        var l: seq[string]
        if q.k == luRegex:
          let mo = motif("^(?:" & q.t & ")$", "")
          for m in x.motsDe(c, ""): (if mo.trouver(m.toRunes, 0).len > 0: l.add m)
        else:
          var p: seq[Rune]
          var e: seq[bool]
          var ec = false
          for r in runes(plierMot(q.t, x.ai[c])): (if r == Rune('\\') and not ec: ec = true else: (p.add r; e.add ec; ec = false))
          var deb = ""
          for k, r in p: (if not e[k] and r in [Rune('*'), Rune('?')]: break else: deb.add $r)
          for m in x.motsDe(c, deb): (if joker(m.toRunes, p, e): l.add m)
        x.union(c, l))
    of luPlage:
      result = surChamps(q, proc(c: int): Trouves =
        if not texte[c]: return parLignes(typee(c, 'p', q.t, q.t2, q.ina, q.inb))
        let (a, b) = (plierMot(q.t, x.ai[c]), plierMot(q.t2, x.ai[c]))
        var l: seq[string]
        for m in x.motsDe(c, ""):
          if (a == "*" or m > a or q.ina and m == a) and (b == "*" or m < b or q.inb and m == b): l.add m
        x.union(c, l))
    of luBool:
      var (exige, premier) = (Trouves(), true)
      var souhait, exclu: Trouves
      for (y, o) in q.a:
        let t = go(y)
        case o
        of '+': (exige = (if premier: t else: et(exige, t)); premier = false)
        of '-': exclu = ou(exclu, t)
        else: souhait = ou(souhait, t)
      result = (if not premier: aussi(exige, souhait) else: souhait)
      if exclu.d.len > 0: result = sans(result, exclu)
    result.fois(q.boost)
  go(q)
