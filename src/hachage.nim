# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## MD5, SHA-1, SHA-256 et SHA-512 pour HASHBYTES.
import std/math
proc be(x: uint64, n: int): string = (for k in countdown(n - 1, 0): result.add chr(int((x shr (8 * k)) and 255)))
proc pad(s: string, blk, lb: int, big: bool): string =
  result = s & "\x80"
  while result.len mod blk != blk - lb: result.add '\0'
  let bits = uint64(s.len) * 8
  if lb == 16: result.add be(0, 8)
  if big: result.add be(bits, 8)
  else: (for k in 0..7: result.add chr(int((bits shr (8 * k)) and 255)))
proc rl(x: uint32, n: int): uint32 = (x shl n) or (x shr (32 - n))
proc rr(x: uint32, n: int): uint32 = (x shr n) or (x shl (32 - n))
proc rr(x: uint64, n: int): uint64 = (x shr n) or (x shl (64 - n))
proc md5*(s: string): string =
  var h = [0x67452301'u32, 0xefcdab89'u32, 0x98badcfe'u32, 0x10325476'u32]
  const r = [7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21]
  let m = pad(s, 64, 8, false)
  for b in 0 ..< m.len div 64:
    var w: array[16, uint32]
    for i in 0..15: (for k in 0..3: w[i] = w[i] or (m[b*64 + i*4 + k].uint32 shl (8 * k)))
    var (a, bb, c, d) = (h[0], h[1], h[2], h[3])
    for i in 0..63:
      var f: uint32
      var g: int
      case i div 16
      of 0: f = (bb and c) or ((not bb) and d); g = i
      of 1: f = (d and bb) or ((not d) and c); g = (5 * i + 1) mod 16
      of 2: f = bb xor c xor d; g = (3 * i + 5) mod 16
      else: f = c xor (bb or (not d)); g = (7 * i) mod 16
      let kk = uint32(uint64(floor(abs(sin(float(i + 1))) * 4294967296.0)))
      let t = d
      d = c; c = bb
      bb = bb + rl(a + f + kk + w[g], r[(i div 16) * 4 + i mod 4])
      a = t
    h[0] += a; h[1] += bb; h[2] += c; h[3] += d
  for x in h: (for k in 0..3: result.add chr(int((x shr (8 * k)) and 255)))
proc sha1*(s: string): string =
  var h = [0x67452301'u32, 0xEFCDAB89'u32, 0x98BADCFE'u32, 0x10325476'u32, 0xC3D2E1F0'u32]
  let m = pad(s, 64, 8, true)
  for b in 0 ..< m.len div 64:
    var w: array[80, uint32]
    for i in 0..15: (for k in 0..3: w[i] = (w[i] shl 8) or m[b*64 + i*4 + k].uint32)
    for i in 16..79: w[i] = rl(w[i-3] xor w[i-8] xor w[i-14] xor w[i-16], 1)
    var (a, bb, c, d, e) = (h[0], h[1], h[2], h[3], h[4])
    for i in 0..79:
      let (f, k) = if i < 20: ((bb and c) or ((not bb) and d), 0x5A827999'u32) elif i < 40: (bb xor c xor d, 0x6ED9EBA1'u32)
                   elif i < 60: ((bb and c) or (bb and d) or (c and d), 0x8F1BBCDC'u32) else: (bb xor c xor d, 0xCA62C1D6'u32)
      let t = rl(a, 5) + f + e + k + w[i]
      e = d; d = c; c = rl(bb, 30); bb = a; a = t
    h[0] += a; h[1] += bb; h[2] += c; h[3] += d; h[4] += e
  for x in h: result.add be(x, 4)
proc primes(n: int): seq[int] =
  var x = 2
  while result.len < n:
    var ok = true
    for p in result: (if x mod p == 0: ok = false)
    if ok: result.add x
    inc x
proc fracRoot(p: int, cube: bool): uint64 =
  ## 64 bits de la partie fractionnaire de la racine (carrée ou cubique), par dichotomie sur entiers longs
  type L = array[10, uint32]
  proc mul(a, b: L): L =
    for i in 0..9:
      var c = 0'u64
      for j in 0 .. 9 - i:
        let t = a[i].uint64 * b[j].uint64 + result[i+j].uint64 + c
        result[i+j] = uint32(t and 0xffffffff'u64); c = t shr 32
  var lo: array[3, uint32]
  for bit in countdown(68, 0):
    lo[bit div 32] = lo[bit div 32] or (1'u32 shl (bit mod 32))
    var x: L
    for k in 0..2: x[k] = lo[k]
    var y = mul(x, x)
    if cube: y = mul(y, x)
    # comparer à p * 2^(128 ou 192)
    let w = if cube: 6 else: 4
    var hi = 0'u64
    for k in countdown(9, w): hi = (hi shl 32) or y[k].uint64
    if hi >= p.uint64: lo[bit div 32] = lo[bit div 32] and not (1'u32 shl (bit mod 32))
  (lo[1].uint64 shl 32) or lo[0].uint64
let pr80 = primes(80)
var
  h256: array[8, uint32]        # constantes, calculées une fois au démarrage
  k256: array[64, uint32]
  h512: array[8, uint64]
  k512: array[80, uint64]
for i in 0..79: k512[i] = fracRoot(pr80[i], true)
for i in 0..63: k256[i] = uint32(k512[i] shr 32)
for i in 0..7: (h512[i] = fracRoot(pr80[i], false); h256[i] = uint32(h512[i] shr 32))
proc sha256*(s: string): string =
  var h = h256
  let m = pad(s, 64, 8, true)
  for b in 0 ..< m.len div 64:
    var w: array[64, uint32]
    for i in 0..15: (for q in 0..3: w[i] = (w[i] shl 8) or m[b*64 + i*4 + q].uint32)
    for i in 16..63: w[i] = w[i-16] + (rr(w[i-15], 7) xor rr(w[i-15], 18) xor (w[i-15] shr 3)) + w[i-7] + (rr(w[i-2], 17) xor rr(w[i-2], 19) xor (w[i-2] shr 10))
    var v = h
    for i in 0..63:
      let t1 = v[7] + (rr(v[4], 6) xor rr(v[4], 11) xor rr(v[4], 25)) + ((v[4] and v[5]) xor ((not v[4]) and v[6])) + k256[i] + w[i]
      let t2 = (rr(v[0], 2) xor rr(v[0], 13) xor rr(v[0], 22)) + ((v[0] and v[1]) xor (v[0] and v[2]) xor (v[1] and v[2]))
      let (nA, nE) = (t1 + t2, v[3] + t1)
      for q in countdown(7, 1): v[q] = v[q-1]
      v[0] = nA; v[4] = nE
    for i in 0..7: h[i] += v[i]
  for x in h: result.add be(x, 4)
type Bloc512 = array[16, uint64]
{.push checks: off.}
proc comprime(h: var array[8, uint64], m: Bloc512) =
  ## un bloc de 128 octets
  var w: array[80, uint64]
  for i in 0..15: w[i] = m[i]
  for i in 16..79: w[i] = w[i-16] + (rr(w[i-15], 1) xor rr(w[i-15], 8) xor (w[i-15] shr 7)) + w[i-7] + (rr(w[i-2], 19) xor rr(w[i-2], 61) xor (w[i-2] shr 6))
  var (a, b, c, d, e, f, g, x) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
  for i in 0..79:
    let t1 = x + (rr(e, 14) xor rr(e, 18) xor rr(e, 41)) + ((e and f) xor ((not e) and g)) + k512[i] + w[i]
    let t2 = (rr(a, 28) xor rr(a, 34) xor rr(a, 39)) + ((a and b) xor (a and c) xor (b and c))
    x = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2
  h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e; h[5] += f; h[6] += g; h[7] += x
{.pop.}
proc bloc(m: string, a: int): Bloc512 = (for i in 0..15: (for q in 0..7: result[i] = (result[i] shl 8) or m[a + i*8 + q].uint64))
proc sha512*(s: string): string =
  var h = h512
  let m = pad(s, 128, 16, true)
  for b in 0 ..< m.len div 128: h.comprime(bloc(m, b * 128))
  for x in h: result.add be(x, 8)
proc pbkdf2*(mdp, sel: string, n: int): string =
  ## PBKDF2-HMAC-SHA-512 (RFC 8018), un bloc de 64 octets
  var k = (if mdp.len > 128: sha512(mdp) else: mdp)
  while k.len < 128: k.add '\0'
  var (a, b) = (k, k)
  for i in 0..127: (a[i] = chr(k[i].ord xor 0x36); b[i] = chr(k[i].ord xor 0x5c))
  var (ha, hb) = (h512, h512)               # états après la clé : ils servent à chaque tour
  ha.comprime(bloc(a, 0)); hb.comprime(bloc(b, 0))
  proc suite(h0: array[8, uint64], d: array[8, uint64]): array[8, uint64] =
    var m: Bloc512
    for i in 0..7: m[i] = d[i]
    m[8] = 1'u64 shl 63; m[15] = 192 * 8
    result = h0
    result.comprime(m)
  let premier = sha512(b & sha512(a & sel & "\0\0\0\1"))
  var u: array[8, uint64]
  for i in 0..7: (for q in 0..7: u[i] = (u[i] shl 8) or premier[i*8 + q].uint64)
  var t = u
  for _ in 2 .. n:
    u = suite(hb, suite(ha, u))
    for i in 0..7: t[i] = t[i] xor u[i]
  for x in t: result.add be(x, 8)
