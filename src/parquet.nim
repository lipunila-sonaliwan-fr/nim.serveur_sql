# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Fichiers Apache Parquet, en Nim pur : colonnes simples (sans imbrication), pages v1, dictionnaires, Snappy, CRC-32 ; en lecture aussi pages v2, Gzip, Zstandard et LZ4.
## Écrit ce que DuckDB, pandas, Spark ou Excel relisent ; relit ses propres fichiers et ceux de ces outils tant qu'ils
## emploient ces mêmes codages (c'est leur réglage par défaut).
import std/[tables, os, strutils]
import compression

type
  PqErr* = object of CatchableError
  PqT* = enum pBool = 0, pI32 = 1, pI64 = 2, pI96 = 3, pF32 = 4, pF64 = 5, pBytes = 6, pFixed = 7
  PqL* = enum lNone, lString, lDecimal, lDate, lTime, lTimestamp, lInt, lUuid
  PqU* = enum uMs, uUs, uNs
  PqCol* = object
    name*: string
    t*: PqT
    len*: int                   ## octets, pour pFixed
    l*: PqL
    prec*, scale*: int
    unit*: PqU
    bits*: int
    signed*, opt*: bool
    i96: bool                   ## date et heure sur 96 bits (anciens fichiers Spark, Impala, Hive), rendue en microsecondes
  Lot* = object                 ## une colonne d'un groupe de lignes ; seules les valeurs non nulles sont dans ints, flts ou strs
    n*: int
    nul*: seq[bool]             ## vide : aucune valeur nulle
    ints*: seq[int64]
    flts*: seq[float]
    strs*: seq[ref string]
  Bloc* = object                ## colonne encodée, prête à écrire
    data*: string
    dico: int                   ## longueur de la page de dictionnaire ; 0 : aucune
    brut: int
    n, nuls: int
    mn, mx: string
    codes: seq[int]
    snappy: bool
  Colonne = object              ## place d'une colonne dans le fichier
    off, dico, taille, brut: int64
    n: int64
    codec: int
  Groupe = object
    n: int64
    cols: seq[Colonne]
  PqEcrit* = ref object
    f: File
    chemin: string
    cols: seq[PqCol]
    pos, lignes: int64
    groupes: seq[string]
    kv*: seq[(string, string)]
    auteur*: string
  PqLu* = ref object
    chemin*, auteur*: string
    cols*: seq[PqCol]
    groupes: seq[Groupe]
    lignes*, taille*: int64
    crcPied*: uint32
    kv*: seq[(string, string)]

proc ko(m: string) {.noreturn, noinline.} = raise newException(PqErr, m)

# ---------------------------------------------------------------- CRC-32
const Crc = block:
  var t: array[4, array[256, uint32]]
  for i in 0 .. 255:
    var c = uint32(i)
    for _ in 1 .. 8: c = (if (c and 1) != 0: 0xEDB88320'u32 xor (c shr 1) else: c shr 1)
    t[0][i] = c
  for i in 0 .. 255:
    for k in 1 .. 3: t[k][i] = (t[k-1][i] shr 8) xor t[0][int(t[k-1][i] and 255)]
  t
let crcT = Crc
proc crc32*(s: string, a = 0, b = -1): uint32 =
  let fin = if b < 0: s.len else: b
  var c = 0xFFFFFFFF'u32
  var i = a
  while i + 4 <= fin:
    var x: uint32
    copyMem(addr x, unsafeAddr s[i], 4)
    c = c xor x
    c = crcT[3][int(c and 255)] xor crcT[2][int((c shr 8) and 255)] xor crcT[1][int((c shr 16) and 255)] xor crcT[0][int(c shr 24)]
    i += 4
  while i < fin: (c = (c shr 8) xor crcT[0][int((c xor uint32(s[i])) and 255)]; inc i)
  c xor 0xFFFFFFFF'u32

# ---------------------------------------------------------------- Snappy
proc wU(s: var string, x: uint64) =
  var u = x
  while u >= 128: (s.add chr(int(u and 127) or 128); u = u shr 7)
  s.add chr(int(u))
proc litteral(o: var string, s: string, a, n: int) =
  if n <= 0: return
  let m = n - 1
  if m < 60: o.add chr(m shl 2)
  elif m < 256: (o.add chr(60 shl 2); o.add chr(m))
  elif m < 65536: (o.add chr(61 shl 2); o.add chr(m and 255); o.add chr(m shr 8))
  else: (o.add chr(62 shl 2); o.add chr(m and 255); o.add chr((m shr 8) and 255); o.add chr(m shr 16))
  let k = o.len
  o.setLen k + n
  copyMem(addr o[k], unsafeAddr s[a], n)
proc comprimer*(s: string): string =
  ## format « bloc » de Snappy
  result = newStringOfCap(s.len div 2 + 64)
  result.wU s.len.uint64
  var tete: array[16384, int32]
  var debut = 0
  template m32(i: int): uint32 = (var x: uint32; copyMem(addr x, unsafeAddr s[i], 4); x)
  while debut < s.len:
    # fenêtres de 64 Ko, indépendantes
    let fin = min(s.len, debut + 65536)
    for x in tete.mitems: x = -1
    var i = debut
    var lit = debut
    var rate = 32
    while i + 4 <= fin:
      let x = m32(i)
      let h = int((x * 0x1e35a7bd'u32) shr 18)
      let c = tete[h].int
      tete[h] = i.int32
      if c >= debut and m32(c) == x:
        var n = 4
        while i + n < fin and s[c + n] == s[i + n]: inc n
        result.litteral(s, lit, i - lit)
        let d = i - c
        var r = n
        while r > 0:
          let k = (if r > 64: (if r < 68: r - 4 else: 64) else: r)
          if k >= 4 and k <= 11 and d < 2048: (result.add chr(1 or ((k - 4) shl 2) or ((d shr 8) shl 5)); result.add chr(d and 255))
          else: (result.add chr(2 or ((k - 1) shl 2)); result.add chr(d and 255); result.add chr(d shr 8))
          r -= k
        i += n
        lit = i
        rate = 32
      else: (i += rate shr 5; inc rate)       # données incompressibles : on avance de plus en plus vite
    result.litteral(s, lit, fin - lit)
    debut = fin
type Huff = object
  n: array[16, int]
  s: seq[int]
proc huff(l: openArray[int]): Huff =
  for x in l: inc result.n[x]
  result.n[0] = 0
  var o: array[16, int]
  for i in 1 .. 14: o[i + 1] = o[i] + result.n[i]
  result.s = newSeq[int](l.len)
  for i, x in l: (if x != 0: (result.s[o[x]] = i; inc o[x]))
const
  LBase* = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
  LSup* = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
  DBase* = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
  DSup* = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
proc gunzip*(s: string, a, b, attendu: int): string =
  ## décompression Gzip (RFC 1951 et 1952)
  template mal() = raise newException(PqErr, "données Gzip illisibles")
  if b - a < 18 or s[a] != '\x1f' or s[a + 1] != '\x8b' or s[a + 2] != '\x08': mal()
  let dr = s[a + 3].ord
  var i = a + 10
  if (dr and 4) != 0: i += 2 + s[i].ord + 256 * s[i + 1].ord
  for k in [8, 16]:
    if (dr and k) != 0:
      while i < b and s[i] != '\0': inc i
      inc i
  if (dr and 2) != 0: i += 2
  var tampon, nb = 0
  var r = newStringOfCap(attendu)
  proc bits(n: int): int =
    while nb < n:
      if i >= b: raise newException(PqErr, "données Gzip tronquées")
      tampon = tampon or (s[i].ord shl nb); inc i; nb += 8
    result = tampon and ((1 shl n) - 1)
    tampon = tampon shr n; nb -= n
  proc lire(h: Huff): int =
    var code, prem, k = 0
    for l in 1 .. 15:
      code = code or bits(1)
      let c = h.n[l]
      if code - c < prem: return h.s[k + code - prem]
      k += c; prem = (prem + c) shl 1; code = code shl 1
    raise newException(PqErr, "données Gzip illisibles")
  var dernier = false
  while not dernier:
    dernier = bits(1) == 1
    let genre = bits(2)
    case genre
    of 0:
      tampon = 0; nb = 0
      if i + 4 > b: mal()
      let n = s[i].ord + 256 * s[i + 1].ord
      i += 4
      if i + n > b: mal()
      r.add s[i ..< i + n]; i += n
    of 3: mal()
    else:
      var hl, hd: Huff
      if genre == 1:
        var l: array[288, int]
        for k in 0 .. 287: l[k] = (if k < 144: 8 elif k < 256: 9 elif k < 280: 7 else: 8)
        var d: array[30, int]
        for x in d.mitems: x = 5
        hl = huff(l); hd = huff(d)
      else:
        let (nl, nd, nc) = (bits(5) + 257, bits(5) + 1, bits(4) + 4)
        var c: array[19, int]
        for k in 0 ..< nc: c[[16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15][k]] = bits(3)
        let hc = huff(c)
        var l: seq[int]
        while l.len < nl + nd:
          let x = lire(hc)
          if x < 16: (l.add x; continue)
          if x == 16 and l.len == 0: mal()
          let v = (if x == 16: l[^1] else: 0)
          for _ in 1 .. (if x == 16: 3 + bits(2) elif x == 17: 3 + bits(3) else: 11 + bits(7)): l.add v
        if l.len != nl + nd: mal()
        hl = huff(l[0 ..< nl]); hd = huff(l[nl .. ^1])
      while true:
        let x = lire(hl)
        if x < 256: r.add chr(x)
        elif x == 256: break
        else:
          if x > 285: mal()
          let n = LBase[x - 257] + bits(LSup[x - 257])
          let y = lire(hd)
          if y > 29: mal()
          let d = DBase[y] + bits(DSup[y])
          if d > r.len or r.len + n > attendu: mal()
          for _ in 1 .. n: r.add r[r.len - d]
  if r.len != attendu: mal()
  r
proc decomprimer*(s: string, a, b, attendu: int): string =
  var i = a
  template octet(): int = (if i >= b: ko("page Snappy tronquée"); let q = s[i].ord; inc i; q)
  var n, sh = 0
  while true:
    let x = octet()
    n = n or ((x and 127) shl sh); sh += 7
    if x < 128: break
    if sh > 35: ko("page Snappy illisible")
  if n != attendu: ko("page Snappy : taille inattendue")
  result = newString(n)
  var o = 0
  while i < b:
    let t = octet()
    var l, d = 0
    case t and 3
    of 0:
      l = t shr 2
      if l >= 60:
        let k = l - 59
        l = 0
        for j in 0 ..< k: l = l or (octet() shl (8 * j))
      inc l
      if l > b - i or l > n - o: ko("page Snappy illisible")
      copyMem(addr result[o], unsafeAddr s[i], l)
      i += l; o += l
      continue
    of 1: (l = ((t shr 2) and 7) + 4; d = ((t shr 5) shl 8) or octet())
    of 2: (l = (t shr 2) + 1; d = octet(); d = d or (octet() shl 8))
    else: (l = (t shr 2) + 1; for j in 0 .. 3: d = d or (octet() shl (8 * j)))
    if d <= 0 or d > o or l > n - o: ko("page Snappy illisible")
    if d >= l: copyMem(addr result[o], addr result[o - d], l)
    else: (for j in 0 ..< l: result[o + j] = result[o + j - d])
    o += l
  if o != n: ko("page Snappy tronquée")

# ---------------------------------------------------------------- Thrift, protocole compact
type
  Th = object                   ## écriture
    s: string
    last: seq[int]
  Nd = ref object               ## lecture : arbre générique
    k: int
    i: int64
    s: string
    l: seq[Nd]
    f: Table[int, Nd]
  Rp = object
    s: ptr string
    i, fin: int
proc zz(x: int64): uint64 = (cast[uint64](x) shl 1) xor (if x < 0: high(uint64) else: 0'u64)
proc champ(t: var Th, id, k: int) =
  let d = id - t.last[^1]
  if d in 1 .. 15: t.s.add chr((d shl 4) or k)
  else: (t.s.add chr(k); t.s.wU zz(id))
  t.last[^1] = id
proc debut(t: var Th) = t.last.add 0
proc fini(t: var Th) = (t.s.add '\0'; discard t.last.pop)
proc i32(t: var Th, id: int, x: int64) = (t.champ(id, 5); t.s.wU zz(x))
proc i64(t: var Th, id: int, x: int64) = (t.champ(id, 6); t.s.wU zz(x))
proc boo(t: var Th, id: int, x: bool) = t.champ(id, (if x: 1 else: 2))
proc str(t: var Th, id: int, x: string) = (t.champ(id, 8); t.s.wU x.len.uint64; t.s.add x)
proc liste(t: var Th, id, k, n: int) =
  t.champ(id, 9)
  if n < 15: t.s.add chr((n shl 4) or k) else: (t.s.add chr(0xF0 or k); t.s.wU n.uint64)
template obj(t: var Th, id: int, body: untyped) = (t.champ(id, 12); t.debut; body; t.fini)
template elem(t: var Th, body: untyped) = (t.debut; body; t.fini)

proc oct(r: var Rp): int {.inline.} =
  if r.i >= r.fin: ko("fichier tronqué")
  result = r.s[][r.i].ord; inc r.i
proc rU(r: var Rp): uint64 =
  var sh = 0
  while true:
    let x = r.oct
    if sh > 63: ko("entier illisible")
    result = result or (uint64(x and 127) shl sh); sh += 7
    if x < 128: break
proc rZ(r: var Rp): int64 = (let u = r.rU; cast[int64](u shr 1) xor -cast[int64](u and 1))
proc noeud(r: var Rp, k, prof: int): Nd =
  if prof > 24: ko("métadonnées trop imbriquées")
  result = Nd(k: k)
  case k
  of 1, 2: result.i = int64(k == 1)
  of 3: (let x = r.oct; result.i = cast[int8](x.uint8).int64)
  of 4, 5, 6: result.i = r.rZ
  of 7: (if r.i + 8 > r.fin: ko("fichier tronqué"); r.i += 8)
  of 8:
    let n = r.rU
    if n > uint64(r.fin - r.i): ko("texte tronqué")
    result.s = r.s[][r.i ..< r.i + n.int]; r.i += n.int
  of 9, 10:
    let h = r.oct
    var n = uint64(h shr 4)
    if n == 15: n = r.rU
    if n > uint64(r.fin - r.i): ko("liste tronquée")
    for _ in 1 .. n.int:
      if (h and 15) in [1, 2]: result.l.add Nd(k: 1, i: int64(r.oct == 1))
      else: result.l.add r.noeud(h and 15, prof + 1)
  of 12:
    var id = 0
    while true:
      let h = r.oct
      if h == 0: break
      if (h shr 4) == 0: id = r.rZ.int else: id += h shr 4
      result.f[id] = r.noeud(h and 15, prof + 1)
  else: ko("métadonnées illisibles")
proc de(n: Nd, id: int): Nd = (if n == nil: nil else: n.f.getOrDefault(id))
proc ent(n: Nd, id: int, def = 0'i64): int64 = (let x = n.de(id); if x == nil: def else: x.i)
proc txt(n: Nd, id: int): string = (let x = n.de(id); if x == nil: "" else: x.s)

# ---------------------------------------------------------------- RLE / bits groupés
proc largeur(mx: int): int = (var m = mx; while m > 0: (inc result; m = m shr 1))
proc rle(s: var string, v: openArray[int32], w: int) =
  ## suites répétées d'au moins 8 valeurs, sinon paquets de 8 valeurs sur w bits
  let no = (w + 7) div 8
  var i = 0
  while i < v.len:
    var j = i + 1
    while j < v.len and v[j] == v[i]: inc j
    if j - i >= 8 or j == v.len and i mod 8 == 0 and j - i > 1:
      s.wU uint64(j - i) shl 1
      for b in 0 ..< no: s.add chr((v[i].int shr (8 * b)) and 255)
      i = j
      continue
    # paquet : s'arrête quand une suite longue commence, sur un multiple de 8
    var k = i
    while k < v.len:
      var e = k + 1
      while e < v.len and e - k < 16 and v[e] == v[k]: inc e
      if e - k >= 16 and (k - i) mod 8 == 0: break
      k = min(v.len, k + 1)
    let g = (k - i + 7) div 8
    s.wU (uint64(g) shl 1) or 1
    var acc = 0'u64
    var nb = 0
    for q in i ..< i + g * 8:
      acc = acc or (uint64(if q < v.len: v[q] else: 0) shl nb)
      nb += w
      while nb >= 8: (s.add chr(int(acc and 255)); acc = acc shr 8; nb -= 8)
    i = min(v.len, i + g * 8)
proc unRle(s: string, a, b, w, n: int): seq[int32] =
  var r = Rp(s: unsafeAddr s, i: a, fin: b)
  result = newSeqOfCap[int32](n)
  let masque = (1'u64 shl w) - 1
  while result.len < n:
    let h = r.rU
    if (h and 1) == 0:
      let k = int(min(h shr 1, uint64(n - result.len)))
      if h == 0: ko("suite vide")
      var x = 0
      for q in 0 ..< (w + 7) div 8: x = x or (r.oct shl (8 * q))
      for _ in 1 .. k: result.add x.int32
    else:
      let g = h shr 1
      if g * uint64(w) > uint64(b - r.i) + 8: ko("paquet tronqué")
      var acc = 0'u64
      var nb = 0
      let fin = min(b, r.i + int(g) * w)
      for _ in 1 .. int(g) * 8:
        while nb < w: (acc = acc or (uint64(if r.i < fin: r.oct else: 0) shl nb); nb += 8)
        if result.len < n: result.add int32(acc and masque)
        acc = acc shr w; nb -= w
      r.i = max(r.i, fin)

# ---------------------------------------------------------------- écriture
const PageLignes = 16384
proc le(s: var string, x: uint64, n: int) =
  let k = s.len
  s.setLen k + n
  copyMem(addr s[k], unsafeAddr x, n)
proc enPage(b: var Bloc, corps: string, t, n, code: int) =
  let c = (if b.snappy: comprimer(corps) else: corps)
  var h: Th
  h.elem:
    h.i32(1, t); h.i32(2, corps.len); h.i32(3, c.len); h.i32(4, cast[int32](crc32(c)).int64)
    if t == 0:
      h.obj 5:
        h.i32(1, n); h.i32(2, code); h.i32(3, 3); h.i32(4, 3)
    else:
      h.obj 7:
        h.i32(1, n); h.i32(2, code)
  b.brut += h.s.len + corps.len
  b.data.add h.s
  b.data.add c
proc plat(s: var string, c: PqCol, l: Lot, a, b: int) =
  case c.t
  of pBool:
    var x = 0
    for i in a ..< b:
      if l.ints[i] != 0: x = x or (1 shl ((i - a) and 7))
      if ((i - a) and 7) == 7 or i == b - 1: (s.add chr(x); x = 0)
  of pI32: (for i in a ..< b: s.le(cast[uint64](l.ints[i]), 4))
  of pI64: (if b > a: (let k = s.len; s.setLen k + 8 * (b - a); copyMem(addr s[k], unsafeAddr l.ints[a], 8 * (b - a))))
  of pF32: (for i in a ..< b: s.le(cast[uint32](float32(l.flts[i])).uint64, 4))
  of pF64: (if b > a: (let k = s.len; s.setLen k + 8 * (b - a); copyMem(addr s[k], unsafeAddr l.flts[a], 8 * (b - a))))
  of pBytes: (for i in a ..< b: (s.le(l.strs[i][].len.uint64, 4); s.add l.strs[i][]))
  of pFixed: (for i in a ..< b: s.add l.strs[i][])
  of pI96: ko("INT96")
proc encoder*(c: PqCol, l: Lot, snappy = true): Bloc =
  ## une colonne d'un groupe de lignes : dictionnaire s'il fait gagner de la place, puis pages de 16 384 lignes
  result.snappy = snappy
  result.n = l.n
  let nv = max(l.ints.len, max(l.flts.len, l.strs.len))
  result.nuls = l.n - nv
  # dictionnaire
  var codes: seq[int32]
  var d = Lot()
  let mxd = min(32768, nv div 3)
  if nv >= 8:
    if l.strs.len > 0:
      var t: Table[string, int32]
      codes = newSeqOfCap[int32](nv)
      var oct = 0
      for x in l.strs:
        var k = t.getOrDefault(x[], -1)
        if k < 0:
          if d.strs.len >= mxd or oct > 1_000_000: (codes.setLen 0; break)
          k = d.strs.len.int32
          t[x[]] = k; d.strs.add x; oct += x[].len + 4
        codes.add k
    elif l.ints.len > 0 and c.t != pBool:
      var t: Table[int64, int32]
      codes = newSeqOfCap[int32](nv)
      for x in l.ints:
        var k = t.getOrDefault(x, -1)
        if k < 0:
          if d.ints.len >= mxd: (codes.setLen 0; break)
          k = d.ints.len.int32
          t[x] = k; d.ints.add x
        codes.add k
  let avec = codes.len > 0
  if avec:
    var s = ""
    let nd = d.ints.len + d.strs.len
    s.plat(c, d, 0, nd)
    result.enPage(s, 2, nd, 0)
    result.dico = result.data.len
    result.codes = @[0, 3, 8]
  else: result.codes = @[0, 3]
  let w = (if avec: max(1, largeur(d.ints.len + d.strs.len - 1)) else: 0)
  var a = 0
  var v = 0
  while a < l.n or a == 0:
    var b = min(l.n, a + PageLignes)
    var s = ""
    var ve = v
    if c.opt:
      var df = newSeq[int32](b - a)
      if l.nul.len == 0: (for x in df.mitems: x = 1); ve += b - a
      else: (for i in a ..< b: (if not l.nul[i]: (df[i - a] = 1; inc ve)))
      var q = ""
      if df.len > 0: q.rle(df, 1)
      s.le(q.len.uint64, 4); s.add q
    else: ve += b - a
    if avec:
      s.add chr(w)
      if ve > v: s.rle(codes.toOpenArray(v, ve - 1), w)
    else: s.plat(c, l, v, ve)
    result.enPage(s, 0, b - a, (if avec: 8 else: 0))
    v = ve
    if b == a: break
    a = b
  # bornes : seulement là où leur ordre est sans ambiguïté
  if l.ints.len > 0 and c.t in {pI32, pI64}:
    var (mn, mx) = (l.ints[0], l.ints[0])
    for x in l.ints: (mn = min(mn, x); mx = max(mx, x))
    result.mn.le(cast[uint64](mn), (if c.t == pI32: 4 else: 8)); result.mx.le(cast[uint64](mx), (if c.t == pI32: 4 else: 8))

proc creer*(chemin: string, cols: seq[PqCol], auteur: string): PqEcrit =
  result = PqEcrit(chemin: chemin, cols: cols, auteur: auteur)
  if not open(result.f, chemin, fmWrite): ko("impossible de créer " & chemin & " : " & osErrorMsg(osLastError()))
  result.f.write "PAR1"
  result.pos = 4
proc ajouter*(p: PqEcrit, n: int, bs: openArray[Bloc]) =
  ## écrit un groupe de n lignes
  var t: Th
  var brut, taille = 0'i64
  let depart = p.pos
  t.elem:
    t.liste(1, 12, bs.len)
    for i, b in bs:
      brut += b.brut; taille += b.data.len
      let c = p.cols[i]
      t.elem:
        t.i64(2, p.pos)
        t.obj (3):
          t.i32(1, ord(c.t))
          t.liste(2, 5, b.codes.len); (for x in b.codes: t.s.wU zz(x))
          t.liste(3, 8, 1); t.s.wU c.name.len.uint64; t.s.add c.name
          t.i32(4, int64(b.snappy)); t.i64(5, b.n); t.i64(6, b.brut); t.i64(7, b.data.len)
          t.i64(9, p.pos + b.dico)
          if b.dico > 0: t.i64(11, p.pos)
          t.obj (12):
            t.i64(3, b.nuls)
            if b.mn != "": (t.str(5, b.mx); t.str(6, b.mn))
      if b.data.len > 0 and p.f.writeBuffer(unsafeAddr b.data[0], b.data.len) != b.data.len: ko("écriture incomplète dans " & p.chemin & " (disque plein ?)")
      p.pos += b.data.len
    t.i64(2, brut); t.i64(3, n)
    t.i64(5, depart); t.i64(6, taille)
  p.groupes.add t.s
  p.lignes += n
proc terminer*(p: PqEcrit, sync: proc(f: File)): tuple[taille: int64, crc: uint32] =
  ## pied de fichier ; renvoie la taille du fichier et la somme de contrôle du pied, qui décrit tout le contenu
  var t: Th
  t.elem:
    t.i32(1, 1)
    t.liste(2, 12, p.cols.len + 1)
    t.elem:
      t.str(4, "schema"); t.i32(5, p.cols.len)
    for c in p.cols:
      t.elem:
        t.i32(1, ord(c.t))
        if c.t == pFixed: t.i32(2, c.len)
        t.i32(3, int64(c.opt)); t.str(4, c.name)
        case c.l                                  # ancien repère, pour les vieux lecteurs
        of lString: t.i32(6, 0)
        of lDecimal: (t.i32(6, 5); t.i32(7, c.scale); t.i32(8, c.prec))
        of lDate: t.i32(6, 6)
        of lInt: t.i32(6, (case c.bits
          of 8: (if c.signed: 15 else: 11)
          of 16: (if c.signed: 16 else: 12)
          of 32: (if c.signed: 17 else: 13)
          else: (if c.signed: 18 else: 14)))
        else: discard
        if c.l != lNone:
          t.obj (10):
            case c.l
            of lString:
              t.obj 1:
                discard
            of lDecimal:
              t.obj 5:
                t.i32(1, c.scale); t.i32(2, c.prec)
            of lDate:
              t.obj 6:
                discard
            of lTime, lTimestamp:
              t.obj (if c.l == lTime: 7 else: 8):
                t.boo(1, false)
                t.obj (2):
                  t.obj ord(c.unit) + 1:
                    discard
            of lInt:
              t.obj 10:
                t.champ(1, 3); t.s.add chr(c.bits); t.boo(2, c.signed)
            of lUuid:
              t.obj 14:
                discard
            of lNone: discard
    t.i64(3, p.lignes)
    t.liste(4, 12, p.groupes.len); (for g in p.groupes: t.s.add g)
    if p.kv.len > 0:
      t.liste(5, 12, p.kv.len)
      for (k, v) in p.kv:
        t.elem:
          t.str(1, k); t.str(2, v)
    t.str(6, p.auteur)
    t.liste(7, 12, p.cols.len)
    for _ in p.cols:
      t.elem:
        t.obj 1:
          discard
  let n = t.s.len
  result.crc = crc32(t.s)
  t.s.le(n.uint64, 4); t.s.add "PAR1"
  try:
    p.f.write t.s
    sync(p.f)
    p.f.close
  except IOError: ko("écriture impossible dans " & p.chemin & " : " & getCurrentExceptionMsg())
  p.f = nil
  p.pos += t.s.len
  result.taille = p.pos
proc abandonner*(p: PqEcrit) = (if p.f != nil: (p.f.close; p.f = nil))

# ---------------------------------------------------------------- lecture
proc lire(f: File, off: int64, n: int, nom: string): string =
  result = newString(n)
  if n > 0:
    f.setFilePos(off)
    if f.readBuffer(addr result[0], n) != n: ko("fichier tronqué : " & nom)
proc ouvrir*(chemin: string): PqLu =
  var f: File
  let nom = chemin.extractFilename
  if not fileExists(chemin): ko("fichier absent : " & nom)
  if not open(f, chemin, fmRead): ko("fichier illisible : " & nom)
  defer: f.close
  let z = getFileSize(f)
  if z < 12: ko("ce n'est pas un fichier Parquet : " & nom)
  let q = f.lire(z - 8, 8, nom)
  if q[4 .. 7] != "PAR1" or f.lire(0, 4, nom) != "PAR1": ko("ce n'est pas un fichier Parquet, ou il est tronqué : " & nom)
  var n: uint32
  copyMem(addr n, unsafeAddr q[0], 4)
  if n.int64 > z - 12: ko("pied de fichier illisible : " & nom)
  let m = f.lire(z - 8 - n.int64, n.int, nom)
  var r = Rp(s: unsafeAddr m, i: 0, fin: m.len)
  let d = r.noeud(12, 0)
  result = PqLu(chemin: chemin, lignes: d.ent(3), taille: z, auteur: d.txt(6), crcPied: crc32(m))
  let sch = d.de(2)
  if sch == nil or sch.l.len == 0: ko("schéma absent : " & nom)
  for e in sch.l[1 .. ^1]:
    if e.ent(5) > 0 or e.ent(3) > 1: ko("colonnes imbriquées non prises en charge : " & nom)
    let t = e.ent(1)
    if t < 0 or t > 7: ko("type inconnu : " & nom)
    var c = PqCol(name: e.txt(4), t: PqT(t), len: e.ent(2).int, opt: e.ent(3) == 1, bits: 64, signed: true)
    let g = e.de(10)
    let ct = e.ent(6, -1)
    if g != nil:
      if g.de(1) != nil: c.l = lString
      elif g.de(5) != nil: (c.l = lDecimal; c.scale = g.de(5).ent(1).int; c.prec = g.de(5).ent(2).int)
      elif g.de(6) != nil: c.l = lDate
      elif g.de(7) != nil or g.de(8) != nil:
        c.l = (if g.de(7) != nil: lTime else: lTimestamp)
        let u = (if g.de(7) != nil: g.de(7) else: g.de(8)).de(2)
        c.unit = (if u.de(3) != nil: uNs elif u.de(2) != nil: uUs else: uMs)
      elif g.de(10) != nil: (c.l = lInt; c.bits = g.de(10).ent(1).int; c.signed = g.de(10).ent(2) == 1)
      elif g.de(14) != nil: c.l = lUuid
    else:
      case ct
      of 0: c.l = lString
      of 5: (c.l = lDecimal; c.scale = e.ent(7).int; c.prec = e.ent(8).int)
      of 6: c.l = lDate
      of 7, 8: (c.l = lTime; c.unit = (if ct == 7: uMs else: uUs))
      of 9, 10: (c.l = lTimestamp; c.unit = (if ct == 9: uMs else: uUs))
      of 11 .. 14: (c.l = lInt; c.signed = false; c.bits = 8 shl (ct - 11).int)
      of 15 .. 18: (c.l = lInt; c.bits = 8 shl (ct - 15).int)
      else: discard
    if c.t == pI96: (c.i96 = true; c.t = pI64; c.l = lTimestamp; c.unit = uUs)
    if c.t == pFixed and c.len notin 1 .. 65536: ko("longueur fixe illisible : " & nom)
    result.cols.add c
  var tot = 0'i64
  if d.de(4) != nil:
    for g in d.de(4).l:
      var q = Groupe(n: g.ent(3))
      if g.de(1) == nil or g.de(1).l.len != result.cols.len: ko("groupe de lignes illisible : " & nom)
      for e in g.de(1).l:
        let k = e.de(3)
        if k == nil: ko("colonne sans description : " & nom)
        var c = Colonne(off: k.ent(9), dico: k.ent(11), taille: k.ent(7), brut: k.ent(6), n: k.ent(5), codec: k.ent(4).int)
        if c.dico <= 0 or c.dico > c.off: c.dico = c.off
        if c.dico < 4 or c.taille < 0 or c.dico + c.taille > z or c.n != q.n: ko("place de colonne illisible : " & nom)
        q.cols.add c
      tot += q.n
      result.groupes.add q
  if tot != result.lignes: ko("nombre de lignes incohérent : " & nom)
  if d.de(5) != nil: (for x in d.de(5).l: result.kv.add (x.txt(1), x.txt(2)))
proc nbGroupes*(p: PqLu): int = p.groupes.len
proc lignesDe*(p: PqLu, g: int): int = p.groupes[g].n.int
proc deplat(c: PqCol, s: string, a, b, n: int, l: var Lot) =
  ## n valeurs codées telles quelles dans s[a ..< b], qu'elles doivent remplir exactement
  var i = a
  template reste(k: int) = (if k > b - i: ko("page tronquée"))
  template juste(k: int) = (if k != b - i: ko("page de longueur inattendue"))
  case c.t
  of pBool:
    juste((n + 7) div 8)
    for k in 0 ..< n: l.ints.add int64((s[i + k div 8].ord shr (k and 7)) and 1)
  of pI32:
    juste(4 * n)
    for k in 0 ..< n:
      var x: int32
      copyMem(addr x, unsafeAddr s[i + 4 * k], 4)
      l.ints.add (if c.l == lInt and not c.signed: int64(cast[uint32](x)) else: x.int64)
  of pI64:
    if c.i96:
      juste(12 * n)
      for k in 0 ..< n:
        var ns: int64
        var j: int32                     # nanosecondes du jour, puis jour julien
        copyMem(addr ns, unsafeAddr s[i + 12 * k], 8)
        copyMem(addr j, unsafeAddr s[i + 12 * k + 8], 4)
        l.ints.add (j.int64 - 2440588) * 86_400_000_000 + ns div 1000
      return
    juste(8 * n)
    let k = l.ints.len
    l.ints.setLen k + n
    if n > 0: copyMem(addr l.ints[k], unsafeAddr s[i], 8 * n)
  of pF32:
    juste(4 * n)
    for k in 0 ..< n: (var x: float32; copyMem(addr x, unsafeAddr s[i + 4 * k], 4); l.flts.add x.float)
  of pF64:
    juste(8 * n)
    let k = l.flts.len
    l.flts.setLen k + n
    if n > 0: copyMem(addr l.flts[k], unsafeAddr s[i], 8 * n)
  of pBytes, pFixed:
    for k in 0 ..< n:
      var m = c.len
      if c.t == pBytes:
        reste(4)
        var u: uint32
        copyMem(addr u, unsafeAddr s[i], 4)
        i += 4
        if u.int > b - i: ko("page tronquée")
        m = u.int
      else: reste(m)
      var q: ref string
      new q
      q[] = s[i ..< i + m]
      l.strs.add q
      i += m
    if i != b: ko("page de longueur inattendue")
  of pI96: ko("type INT96 non pris en charge")
proc ecarts(s: string, i: var int, b, n: int): seq[int64] =
  ## DELTA_BINARY_PACKED : la première valeur, puis des blocs d'écarts serrés au bit près
  template mal() = ko("page d'écarts illisible")
  proc u(i: var int): uint64 =
    var d = 0
    while true:
      if i >= b or d > 63: mal()
      let c = s[i].uint64
      inc i
      result = result or ((c and 127) shl d)
      if c < 128: return
      d += 7
  proc z(i: var int): int64 = (let x = u(i); cast[int64](x shr 1) xor -cast[int64](x and 1))
  let (bloc, mini, total) = (u(i), u(i), u(i))
  var v = z(i)
  if bloc == 0 or bloc > 1 shl 20 or mini == 0 or mini > 512 or bloc mod mini != 0 or (bloc div mini) mod 8 != 0 or total != n.uint64: mal()
  let par = int(bloc div mini)
  result = newSeqOfCap[int64](n)
  if n > 0: result.add v
  while result.len < n:
    let mn = z(i)
    let lg = i
    i += mini.int
    if i > b: mal()
    for m in 0 ..< mini.int:
      if result.len >= n: break
      let w = s[lg + m].ord
      if w > 64 or par div 8 * w > b - i: mal()
      for k in 0 ..< par:
        if result.len >= n: break
        var x = 0'u64
        var (o, fait) = (k * w, 0)
        while fait < w:                    # octet par octet
          let pris = min(8 - (o and 7), w - fait)
          x = x or (((s[i + o shr 3].uint64 shr (o and 7)) and ((1'u64 shl pris) - 1)) shl fait)
          o += pris; fait += pris
        v = cast[int64](cast[uint64](v) + cast[uint64](mn) + x)
        result.add v
      i += par div 8 * w
proc codee(c: PqCol, s: string, a, b, n, code: int, l: var Lot) =
  ## codages de Parquet 2 : écarts (5), textes à longueurs groupées (6), textes à début commun (7), octets répartis (9)
  var i = a
  case code
  of 5:
    if c.t notin {pI32, pI64} or c.i96: ko("codage inattendu")
    for v in ecarts(s, i, b, n):
      l.ints.add (if c.t == pI64: v elif c.l == lInt and not c.signed: int64(cast[uint32](v)) else: cast[int32](cast[uint32](v and 0xFFFFFFFF)).int64)
  of 6, 7:
    if c.t notin {pBytes, pFixed}: ko("codage inattendu")
    let com = (if code == 7: ecarts(s, i, b, n) else: newSeq[int64](n))
    let lg = ecarts(s, i, b, n)
    var av = ""
    for k in 0 ..< n:
      if lg[k] < 0 or lg[k] > b - i or com[k] < 0 or com[k] > av.len: ko("page de textes illisible")
      var q: ref string
      new q
      q[] = av[0 ..< com[k].int]
      q[].add s[i ..< i + lg[k].int]
      if c.t == pFixed and q[].len != c.len: ko("page de textes illisible")
      i += lg[k].int
      if code == 7: av = q[]
      l.strs.add q
  of 9:
    let w = (case c.t
      of pI32, pF32: 4
      of pI64, pF64: 8
      of pFixed: c.len
      else: 0)
    if w == 0 or w * n != b - a: ko("page de longueur inattendue")
    var r = newString(w * n)
    for k in 0 ..< n: (for j in 0 ..< w: r[k * w + j] = s[a + j * n + k])
    c.deplat(r, 0, r.len, n, l)
  else: ko("codage de page non pris en charge")
proc lireColonne*(p: PqLu, g, ci: int): Lot =
  ## décode une colonne d'un groupe de lignes, en vérifiant le CRC de chaque page
  let c = p.cols[ci]
  let k = p.groupes[g].cols[ci]
  let nom = p.chemin.extractFilename & ", colonne " & c.name
  if k.codec notin [0, 1, 2, 5, 6, 7]: ko("compression " & (case k.codec
    of 3: "LZO"
    of 4: "Brotli"
    else: "inconnue") & " non prise en charge (Zstandard, LZ4, Snappy, Gzip ou aucune) : " & nom)
  proc deplie(s: string, a, b, attendu: int): string =
    if attendu < 0: ko("page illisible : " & nom)
    try:
      case k.codec
      of 2: gunzip(s, a, b, attendu)
      of 5: lz4Ancien(s, a, b, attendu)
      of 6: zstd(s, a, b, attendu)
      of 7: lz4Brut(s, a, b, attendu)
      else: decomprimer(s, a, b, attendu)
    except DecErr as e: ko(e.msg & " : " & nom)
  var f: File
  if not open(f, p.chemin, fmRead): ko("fichier illisible : " & nom)
  defer: f.close
  let s = f.lire(k.dico, k.taille.int, nom)
  var r = Rp(s: unsafeAddr s, i: 0, fin: s.len)
  var d: Lot
  result.n = k.n.int
  var fait = 0
  var nuls = false
  while fait < result.n:
    let h = r.noeud(12, 0)
    let (t, brut, taille) = (h.ent(1), h.ent(2), h.ent(3))
    if brut < 0 or taille < 0 or taille > s.len - r.i or brut > 1 shl 31: ko("page illisible : " & nom)
    let (a, b) = (r.i, r.i + taille.int)
    r.i = b
    if h.de(4) != nil and cast[uint32](h.ent(4).int32) != crc32(s, a, b): ko("somme de contrôle fausse, fichier abîmé : " & nom)
    if t == 2:
      let u = (if k.codec > 0: deplie(s, a, b, brut.int) else: s[a ..< b])
      c.deplat(u, 0, u.len, h.de(7).ent(1).int, d)
      continue
    if t notin [0'i64, 3]: continue
    let v2 = t == 3
    let e = h.de(if v2: 8 else: 5)
    let n = e.ent(1).int
    if n <= 0 or n > result.n - fait: ko("page illisible : " & nom)
    var df: seq[int32]
    var u: string
    var i = 0
    if v2:
      let (nd, nr) = (e.ent(5).int, e.ent(6).int)
      if nd < 0 or nr < 0 or nd + nr > b - a: ko("page illisible : " & nom)
      if c.opt: df = unRle(s, a + nr, a + nr + nd, 1, n)
      if k.codec > 0 and e.ent(7, 1) == 1: u = deplie(s, a + nd + nr, b, brut.int - nd - nr)
      else: u = s[a + nd + nr ..< b]
    else:
      u = (if k.codec > 0: deplie(s, a, b, brut.int) else: s[a ..< b])
      if c.opt:
        if u.len < 4: ko("page tronquée : " & nom)
        var m: uint32
        copyMem(addr m, unsafeAddr u[0], 4)
        if m.int > u.len - 4: ko("page tronquée : " & nom)
        df = unRle(u, 4, 4 + m.int, 1, n)
        i = 4 + m.int
    var nv = n
    if c.opt:
      nv = 0
      for x in df: nv += int(x != 0)
    if nv < n and not nuls: (nuls = true; result.nul = newSeq[bool](result.n))
    if nv < n: (for q in 0 ..< n: (if df[q] == 0: result.nul[fait + q] = true))
    case e.ent(if v2: 4 else: 2)
    of 0: c.deplat(u, i, u.len, nv, result)
    of 2, 8:
      if nv > 0:
        if i >= u.len: ko("page tronquée : " & nom)
        let w = u[i].ord
        if w > 32: ko("page illisible : " & nom)
        for x in unRle(u, i + 1, u.len, w, nv):
          if d.ints.len > 0: (if x < 0 or x >= d.ints.len: ko("code hors dictionnaire : " & nom); result.ints.add d.ints[x])
          elif d.strs.len > 0: (if x < 0 or x >= d.strs.len: ko("code hors dictionnaire : " & nom); result.strs.add d.strs[x])
          else: (if x < 0 or x >= d.flts.len: ko("code hors dictionnaire : " & nom); result.flts.add d.flts[x])
    of 3:
      if c.t != pBool: ko("codage non pris en charge : " & nom)
      if nv > 0: (for x in unRle(u, i + 4, u.len, 1, nv): result.ints.add x.int64)
    of 5, 6, 7, 9: c.codee(u, i, u.len, nv, e.ent(if v2: 4 else: 2).int, result)
    else: ko("codage de page non pris en charge : " & nom)
    fait += n
