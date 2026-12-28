# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Décompression Zstandard (RFC 8878, sans dictionnaire) et LZ4, en Nim pur, pour les pages des fichiers Parquet.
## Chaque longueur est contrôlée avant toute copie : un fichier abîmé donne une erreur, jamais un accès hors limites.
import std/bitops
type DecErr* = object of ValueError
proc ko(m: string) {.noreturn, noinline.} = raise newException(DecErr, m)

proc copier(r: var string, o: var int, d, l: int) {.inline.} =
  ## l octets pris d octets en arrière ; les deux zones peuvent se recouvrir
  if d <= 0 or d > o or l > r.len - o: ko("renvoi hors limites")
  if d >= l: copyMem(addr r[o], addr r[o - d], l)
  elif d == 1: (let c = r[o - 1]; for j in o ..< o + l: r[j] = c)
  else: (for j in o ..< o + l: r[j] = r[j - d])
  o += l

# ---------------------------------------------------------------- LZ4
proc blocLz4(s: string, a, b: int, r: var string, o: var int) =
  var i = a
  template octet(): int = (if i >= b: ko("bloc LZ4 tronqué"); let q = s[i].ord; inc i; q)
  while i < b:
    let t = octet()
    var l = t shr 4
    if l == 15: (while true: (let x = octet(); l += x; if x < 255: break))
    if l > b - i or l > r.len - o: ko("bloc LZ4 illisible")
    if l > 0: (copyMem(addr r[o], unsafeAddr s[i], l); i += l; o += l)
    if i >= b: break                    # la dernière suite n'a pas de renvoi
    let lo = octet()
    let d = lo or (octet() shl 8)
    l = (t and 15) + 4
    if l == 19: (while true: (let x = octet(); l += x; if x < 255: break))
    r.copier(o, d, l)
proc lz4Brut*(s: string, a, b, attendu: int): string =
  result = newString(attendu)
  var o = 0
  blocLz4(s, a, b, result, o)
  if o != attendu: ko("bloc LZ4 : taille inattendue")
proc be(s: string, i: int): int = (s[i].ord shl 24) or (s[i + 1].ord shl 16) or (s[i + 2].ord shl 8) or s[i + 3].ord
proc le(s: string, i, n: int): int = (for j in 0 ..< n: result = result or (s[i + j].ord shl (8 * j)))
proc lz4Ancien*(s: string, a, b, attendu: int): string =
  ## l'ancien codec « LZ4 » de Parquet : blocs à la façon de Hadoop, sinon une trame LZ4, sinon un bloc nu
  if b - a >= 8:
    var i = a
    var n = 0
    while i + 8 <= b:                     # la suite de blocs tombe-t-elle juste ?
      let (brut, z) = (s.be(i), s.be(i + 4))
      if z > b - i - 8 or brut > attendu - n: break
      n += brut; i += 8 + z
    if i == b and n == attendu:
      try:
        result = newString(attendu)
        var o = 0
        i = a
        while i < b:
          let z = s.be(i + 4)
          let fin = o + s.be(i)
          blocLz4(s, i + 8, i + 8 + z, result, o)
          if o != fin: ko("bloc LZ4 : taille inattendue")
          i += 8 + z
        return
      except DecErr: discard
    if s.le(a, 4) == 0x184D2204:
      let f = s[a + 4].ord
      i = a + 6 + (if (f and 8) != 0: 8 else: 0) + (if (f and 1) != 0: 4 else: 0) + 1
      result = newString(attendu)
      var o = 0
      while true:
        if i + 4 > b: ko("trame LZ4 tronquée")
        let z = s.le(i, 4)
        i += 4
        if z == 0: break
        let l = z and 0x7fffffff
        if l > b - i: ko("trame LZ4 tronquée")
        if z shr 31 != 0:
          if l > attendu - o: ko("trame LZ4 illisible")
          if l > 0: copyMem(addr result[o], unsafeAddr s[i], l)
          o += l
        else: blocLz4(s, i, i + l, result, o)
        i += l + (if (f and 16) != 0: 4 else: 0)
      if o != attendu: ko("trame LZ4 : taille inattendue")
      return
  lz4Brut(s, a, b, attendu)

# ---------------------------------------------------------------- Zstandard : lecture à rebours, bit à bit
type
  Rebours = object
    p: ptr UncheckedArray[byte]
    n: int                      ## octets
    pos: int                    ## bits encore à lire ; négatif : on a lu au-delà du début
  Case1 = object
    sym, nb: uint8
    base: uint16
  Fse = object
    log: int
    t: seq[Case1]
  Huf = object
    log: int
    t: seq[tuple[sym, nb: uint8]]
proc rebours(s: string, a, b: int): Rebours =
  if b <= a or s[b - 1] == '\0': ko("flux Zstandard vide")
  Rebours(p: cast[ptr UncheckedArray[byte]](unsafeAddr s[a]), n: b - a, pos: (b - a - 1) * 8 + fastLog2(s[b - 1].uint32))
proc voir(r: Rebours, q, n: int): int {.inline.} =
  ## les n bits qui précèdent la place q ; ceux d'avant le début valent zéro
  if n == 0: return 0
  let d = q - n
  if d >= 0:
    let o = d shr 3
    var x: uint64
    if o + 8 <= r.n: copyMem(addr x, addr r.p[o], 8)
    else: copyMem(addr x, addr r.p[o], r.n - o)
    int((x shr (d and 7)) and ((1'u64 shl n) - 1))
  elif q <= 0: 0
  else:
    var x: uint64
    copyMem(addr x, addr r.p[0], min(8, r.n))
    int((x and ((1'u64 shl q) - 1)) shl (n - q))
proc lire(r: var Rebours, n: int): int {.inline.} = (result = r.voir(r.pos, n); r.pos -= n)

proc batirFse(norm: openArray[int], log: int): Fse =
  let n = 1 shl log
  result = Fse(log: log, t: newSeq[Case1](n))
  var suiv = newSeq[int](norm.len)
  var haut = n - 1
  for s, k in norm:
    if k == -1: (result.t[haut].sym = s.uint8; dec haut; suiv[s] = 1) else: suiv[s] = k
  let pas = (n shr 1) + (n shr 3) + 3
  var p = 0
  for s, k in norm:
    for _ in 1 .. k:
      result.t[p].sym = s.uint8
      p = (p + pas) and (n - 1)
      while p > haut: p = (p + pas) and (n - 1)
  if p != 0: ko("table Zstandard illisible")
  for e in result.t.mitems:
    let x = suiv[e.sym]
    inc suiv[e.sym]
    let nb = log - fastLog2(x.uint32)
    e.nb = nb.uint8
    e.base = uint16((x shl nb) - n)
proc lireFse(s: string, i: var int, b, logMax, symMax: int): Fse =
  ## fréquences normalisées, écrites à l'endroit
  var q = i * 8
  proc bits(n: int): int =
    var x = 0
    for k in 0 .. 3: (let o = q div 8 + k; (if o < b: x = x or (s[o].ord shl (8 * k))))
    (x shr (q and 7)) and ((1 shl n) - 1)
  let log = bits(4) + 5
  q += 4
  if log > logMax: ko("table Zstandard illisible")
  var norm: seq[int]
  var reste = (1 shl log) + 1
  var seuil = 1 shl log
  var nb = log + 1
  while reste > 1:
    if norm.len > symMax or q > b * 8: ko("table Zstandard illisible")
    let v = bits(nb)
    let mx = 2 * seuil - 1 - reste
    var c: int
    if (v and (seuil - 1)) < mx: (c = v and (seuil - 1); q += nb - 1)
    else:
      c = v and (2 * seuil - 1)
      if c >= seuil: c -= mx
      q += nb
    dec c
    reste -= abs(c)
    if reste < 1: ko("table Zstandard illisible")
    norm.add c
    while reste < seuil: (dec nb; seuil = seuil shr 1)
    if c == 0:
      while true:
        let z = bits(2)
        q += 2
        for _ in 1 .. z: norm.add 0
        if z < 3 or q > b * 8: break
  i = (q + 7) div 8
  if norm.len > symMax + 1 or i > b: ko("table Zstandard illisible")
  batirFse(norm, log)
proc lireHuf(s: string, i: var int, b: int): Huf =
  if i >= b: ko("bloc Zstandard tronqué")
  let h = s[i].ord
  inc i
  var w: seq[int]
  if h >= 128:
    let n = h - 127
    if i + (n + 1) div 2 > b: ko("bloc Zstandard tronqué")
    for k in 0 ..< n: w.add (if (k and 1) == 0: s[i + k div 2].ord shr 4 else: s[i + k div 2].ord and 15)
    i += (n + 1) div 2
  else:
    let fin = i + h
    if fin > b: ko("bloc Zstandard tronqué")
    let f = lireFse(s, i, fin, 6, 12)
    var r = rebours(s, i, fin)
    var e: array[2, int]
    e[0] = r.lire(f.log); e[1] = r.lire(f.log)
    var k = 0
    while true:
      let c = f.t[e[k]]
      w.add c.sym.int
      if w.len > 255: ko("table Zstandard illisible")
      e[k] = c.base.int + r.lire(c.nb.int)
      k = 1 - k
      if r.pos < 0: (w.add f.t[e[k]].sym.int; break)
    i = fin
  var som = 0
  for x in w: (if x > 12: ko("table Zstandard illisible")); (if x > 0: som += 1 shl (x - 1))
  if som == 0: ko("table Zstandard illisible")
  let log = fastLog2(som.uint32) + 1
  let reste = (1 shl log) - som
  if log > 11 or (reste and (reste - 1)) != 0: ko("table Zstandard illisible")
  w.add fastLog2(reste.uint32) + 1
  if w.len > 256: ko("table Zstandard illisible")
  result.log = log
  for p in 1 .. log:
    for y, x in w: (if x == p: (for _ in 1 .. 1 shl (p - 1): result.t.add (y.uint8, uint8(log + 1 - p))))
  if result.t.len != 1 shl log: ko("table Zstandard illisible")
proc litteraux(h: Huf, s: string, a, b: int, r: var string, o, n: int) =
  var x = rebours(s, a, b)
  let log = h.log
  for k in o ..< o + n:
    let c = h.t[x.voir(x.pos, log)]
    r[k] = chr(c.sym)
    x.pos -= c.nb.int
  if x.pos != 0: ko("flux Zstandard illisible")
const
  LlBase = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536]
  LlBits = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
  MlBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387, 32771, 65539]
  MlBits = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
  LlDef = [4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1]
  MlDef = [1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1]
  OfDef = [1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1]
type Trame = object
  huf: Huf
  ll, off, ml: Fse
  rep: array[3, int]
proc bloc(e: var Trame, s: string, a, b: int, r: var string, o: var int) =
  ## un bloc compressé : des littéraux, puis des suites « tant de littéraux, puis un renvoi »
  var i = a
  template besoin(n: int) = (if i + n > b: ko("bloc Zstandard tronqué"))
  besoin(1)
  let h = s[i].ord
  let (k, sf) = (h and 3, (h shr 2) and 3)
  var lit = ""
  if k < 2:
    let nh = (if sf == 1: 2 elif sf == 3: 3 else: 1)
    besoin(nh)
    let n = (if nh == 1: h shr 3 else: s.le(i, nh) shr 4)
    i += nh
    if n > 131072: ko("bloc Zstandard illisible")
    if k == 0:
      besoin(n)
      lit = s[i ..< i + n]
      i += n
    else:
      besoin(1)
      lit = newString(n)
      for c in lit.mitems: c = s[i]
      inc i
  else:
    let nh = [3, 3, 4, 5][sf]
    let nb = [10, 10, 14, 18][sf]
    besoin(nh)
    let x = s.le(i, nh) shr 4
    let (n, z) = (x and ((1 shl nb) - 1), x shr nb)
    i += nh
    besoin(z)
    if n > 131072: ko("bloc Zstandard illisible")
    let fin = i + z
    if k == 2: e.huf = lireHuf(s, i, fin)
    elif e.huf.t.len == 0: ko("table Zstandard absente")
    lit = newString(n)
    if sf == 0: e.huf.litteraux(s, i, fin, lit, 0, n)
    else:
      if i + 6 > fin: ko("bloc Zstandard tronqué")
      let q = (n + 3) div 4
      if 3 * q > n: ko("bloc Zstandard illisible")
      var d = i + 6
      for j in 0 .. 3:
        let f = (if j < 3: d + s.le(i + 2 * j, 2) else: fin)
        if f > fin: ko("bloc Zstandard tronqué")
        e.huf.litteraux(s, d, f, lit, j * q, (if j < 3: q else: n - 3 * q))
        d = f
    i = fin
  besoin(1)
  var ns = s[i].ord
  inc i
  if ns >= 128:
    if ns < 255: (besoin(1); ns = ((ns - 128) shl 8) + s[i].ord; inc i)
    else: (besoin(2); ns = s.le(i, 2) + 0x7F00; i += 2)
  var l = 0
  if ns > 0:
    besoin(1)
    let m = s[i].ord
    inc i
    proc table(t: var Fse, mode: int, def: openArray[int], logDef, logMax, symMax: int) =
      case mode
      of 0: t = batirFse(def, logDef)
      of 1:
        if i >= b or s[i].ord > symMax: ko("bloc Zstandard illisible")
        t = Fse(log: 0, t: @[Case1(sym: s[i].uint8)])
        inc i
      of 2: t = lireFse(s, i, b, logMax, symMax)
      else: (if t.t.len == 0: ko("table Zstandard absente"))
    e.ll.table(m shr 6, LlDef, 6, 9, 35)
    e.off.table((m shr 4) and 3, OfDef, 5, 8, 31)
    e.ml.table((m shr 2) and 3, MlDef, 6, 9, 52)
    var x = rebours(s, i, b)
    var el = x.lire(e.ll.log)
    var eo = x.lire(e.off.log)
    var em = x.lire(e.ml.log)
    for j in 1 .. ns:
      let (cl, co, cm) = (e.ll.t[el], e.off.t[eo], e.ml.t[em])
      let v = (1 shl co.sym.int) + x.lire(co.sym.int)
      let lm = MlBase[cm.sym] + x.lire(MlBits[cm.sym])
      let ll = LlBase[cl.sym] + x.lire(LlBits[cl.sym])
      var d: int
      if v > 3: (d = v - 3; e.rep[2] = e.rep[1]; e.rep[1] = e.rep[0]; e.rep[0] = d)
      else:
        let q = v - 1 + int(ll == 0)
        d = (if q < 3: e.rep[q] else: e.rep[0] - 1)
        if q > 1: e.rep[2] = e.rep[1]
        if q > 0: (e.rep[1] = e.rep[0]; e.rep[0] = d)
      if ll > 0:
        if ll > lit.len - l or ll > r.len - o: ko("bloc Zstandard illisible")
        copyMem(addr r[o], addr lit[l], ll)
        o += ll; l += ll
      r.copier(o, d, lm)
      if j < ns:
        el = cl.base.int + x.lire(cl.nb.int)
        em = cm.base.int + x.lire(cm.nb.int)
        eo = co.base.int + x.lire(co.nb.int)
      if x.pos < 0: ko("flux Zstandard illisible")
    if x.pos != 0: ko("flux Zstandard illisible")
  let z = lit.len - l
  if z > r.len - o: ko("bloc Zstandard : taille inattendue")
  if z > 0: (copyMem(addr r[o], addr lit[l], z); o += z)
proc xxh64(s: string, a, n: int): uint64 =
  const (P1, P2, P3, P4, P5) = (0x9E3779B185EBCA87'u64, 0xC2B2AE3D27D4EB4F'u64, 0x165667B19E3779F9'u64, 0x85EBCA77C2B2AE63'u64, 0x27D4EB2F165667C5'u64)
  proc m(i, k: int): uint64 = (for j in 0 ..< k: result = result or (s[a + i + j].uint64 shl (8 * j)))
  proc tour(x, y: uint64): uint64 = rotateLeftBits(x + y * P2, 31) * P1
  var i = 0
  if n >= 32:
    var v = [P1 + P2, P2, 0'u64, 0'u64 - P1]
    while i + 32 <= n:
      for k in 0 .. 3: v[k] = tour(v[k], m(i + 8 * k, 8))
      i += 32
    result = rotateLeftBits(v[0], 1) + rotateLeftBits(v[1], 7) + rotateLeftBits(v[2], 12) + rotateLeftBits(v[3], 18)
    for x in v: result = (result xor tour(0, x)) * P1 + P4
  else: result = P5
  result += n.uint64
  while i + 8 <= n: (result = rotateLeftBits(result xor tour(0, m(i, 8)), 27) * P1 + P4; i += 8)
  if i + 4 <= n: (result = rotateLeftBits(result xor m(i, 4) * P1, 23) * P2 + P3; i += 4)
  while i < n: (result = rotateLeftBits(result xor m(i, 1) * P5, 11) * P1; inc i)
  result = (result xor (result shr 33)) * P2
  result = (result xor (result shr 29)) * P3
  result = result xor (result shr 32)
proc zstd*(s: string, a, b, attendu: int): string =
  ## une ou plusieurs trames à la suite
  result = newString(attendu)
  var i = a
  var o = 0
  while i < b:
    if i + 5 > b: ko("trame Zstandard tronquée")
    let mg = s.le(i, 4)
    if (mg and 0xFFFFFFF0) == 0x184D2A50:         # trame à ignorer
      if i + 8 > b: ko("trame Zstandard tronquée")
      i += 8 + s.le(i + 4, 4)
      continue
    if mg != 0xFD2FB528: ko("trame Zstandard inconnue")
    let h = s[i + 4].ord
    let seul = (h and 32) != 0
    let nd = [0, 1, 2, 4][h and 3]
    let nt = [ord(seul), 2, 4, 8][h shr 6]
    i += 5 + ord(not seul)
    if i + nd + nt > b: ko("trame Zstandard tronquée")
    if nd > 0 and s.le(i, nd) != 0: ko("Zstandard avec dictionnaire : non pris en charge")
    i += nd + nt
    var e = Trame(rep: [1, 4, 8])
    let d = o
    while true:
      if i + 3 > b: ko("trame Zstandard tronquée")
      let x = s.le(i, 3)
      let n = x shr 3
      i += 3
      case (x shr 1) and 3
      of 0:
        if n > b - i or n > attendu - o: ko("bloc Zstandard illisible")
        if n > 0: copyMem(addr result[o], unsafeAddr s[i], n)
        i += n; o += n
      of 1:
        if i >= b or n > attendu - o: ko("bloc Zstandard illisible")
        for j in o ..< o + n: result[j] = s[i]
        inc i; o += n
      of 2:
        if n > b - i: ko("bloc Zstandard tronqué")
        e.bloc(s, i, i + n, result, o)
        i += n
      else: ko("bloc Zstandard illisible")
      if (x and 1) != 0: break
    if (h and 4) != 0:
      if i + 4 > b: ko("trame Zstandard tronquée")
      if (xxh64(result, d, o - d) and 0xFFFFFFFF'u64).int != s.le(i, 4): ko("trame Zstandard : somme de contrôle fausse")
      i += 4
  if o != attendu: ko("page Zstandard : taille inattendue")
