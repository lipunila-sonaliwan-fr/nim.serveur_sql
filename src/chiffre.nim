# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Chiffrements en Nim pur : AES-256-CBC, 3DES-CBC (lecture seule), et le format d'ENCRYPTBYPASSPHRASE de SQL Server.
import std/sysrand
import hachage

# ---------------------------------------------------------------- AES
proc x2(a: int): int {.inline.} = ((a shl 1) xor (if (a and 128) != 0: 0x1B else: 0)) and 255
proc fois(a, b: int): int =
  var (x, y) = (a, b)
  while y > 0: (if (y and 1) != 0: result = result xor x); x = x2(x); y = y shr 1
proc tables(): tuple[s, inv: array[256, uint8]] =
  ## tables de substitution calculées : inverse dans GF(2^8), puis transformation affine
  for a in 0 .. 255:
    var i = 0
    if a > 0: (for b in 1 .. 255: (if fois(a, b) == 1: (i = b; break)))
    var r = i
    for k in 1 .. 4: r = r xor (((i shl k) or (i shr (8 - k))) and 255)
    r = r xor 0x63
    result.s[a] = r.uint8
    result.inv[r] = a.uint8
const (SBox, SInv) = tables()
type Cles = array[60, array[4, uint8]]
proc etendre(cle: string): Cles =
  doAssert cle.len == 32
  for i in 0 .. 7: (for j in 0 .. 3: result[i][j] = cle[4 * i + j].uint8)
  var rc = 1
  for i in 8 .. 59:
    var t = result[i - 1]
    if i mod 8 == 0:
      let v = t                  # une copie : le tableau se remplit pendant qu'on le lit
      t = [SBox[v[1]] xor rc.uint8, SBox[v[2]], SBox[v[3]], SBox[v[0]]]
      rc = x2(rc)
    elif i mod 8 == 4: (for j in 0 .. 3: t[j] = SBox[t[j]])
    for j in 0 .. 3: result[i][j] = result[i - 8][j] xor t[j]
type Bloc = array[16, uint8]
proc cle(b: var Bloc, k: Cles, r: int) = (for i in 0 .. 15: b[i] = b[i] xor k[4 * r + i div 4][i mod 4])
proc chiffrer(b: var Bloc, k: Cles) =
  b.cle(k, 0)
  for r in 1 .. 14:
    var t: Bloc
    for i in 0 .. 15: t[i] = SBox[b[(i + 4 * (i mod 4)) mod 16]]
    if r < 14:
      for c in 0 .. 3:
        let (a0, a1, a2, a3) = (t[4*c].int, t[4*c+1].int, t[4*c+2].int, t[4*c+3].int)
        let z = a0 xor a1 xor a2 xor a3
        b[4*c] = uint8(a0 xor z xor x2(a0 xor a1)); b[4*c+1] = uint8(a1 xor z xor x2(a1 xor a2))
        b[4*c+2] = uint8(a2 xor z xor x2(a2 xor a3)); b[4*c+3] = uint8(a3 xor z xor x2(a3 xor a0))
    else: b = t
    b.cle(k, r)
proc dechiffrer(b: var Bloc, k: Cles) =
  b.cle(k, 14)
  for r in countdown(13, 0):
    var t: Bloc
    for i in 0 .. 15: t[(i + 4 * (i mod 4)) mod 16] = SInv[b[i]]
    t.cle(k, r)
    if r > 0:
      for c in 0 .. 3:
        let (a0, a1, a2, a3) = (t[4*c].int, t[4*c+1].int, t[4*c+2].int, t[4*c+3].int)
        b[4*c] = uint8(fois(a0, 14) xor fois(a1, 11) xor fois(a2, 13) xor fois(a3, 9))
        b[4*c+1] = uint8(fois(a0, 9) xor fois(a1, 14) xor fois(a2, 11) xor fois(a3, 13))
        b[4*c+2] = uint8(fois(a0, 13) xor fois(a1, 9) xor fois(a2, 14) xor fois(a3, 11))
        b[4*c+3] = uint8(fois(a0, 11) xor fois(a1, 13) xor fois(a2, 9) xor fois(a3, 14))
    else: b = t
proc aesCbc*(cle, iv, clair: string): string =
  ## AES-256-CBC, remplissage PKCS#7
  let k = etendre(cle)
  let n = 16 - clair.len mod 16
  var p: Bloc
  for i in 0 .. 15: p[i] = iv[i].uint8
  for a in countup(0, clair.len + n - 1, 16):
    for i in 0 .. 15: p[i] = p[i] xor (if a + i < clair.len: clair[a + i].uint8 else: n.uint8)
    p.chiffrer(k)
    for x in p: result.add chr(x)
proc sansFin(s: string, bloc: int): tuple[ok: bool, s: string] =
  if s.len == 0: return
  let n = s[^1].ord
  if n < 1 or n > bloc or n > s.len: return
  for i in s.len - n ..< s.len: (if s[i].ord != n: return)
  (true, s[0 ..< s.len - n])
proc aesCbcClair*(cle, iv, secret: string): tuple[ok: bool, s: string] =
  if secret.len == 0 or secret.len mod 16 != 0: return
  let k = etendre(cle)
  var p: Bloc
  for i in 0 .. 15: p[i] = iv[i].uint8
  var r = ""
  for a in countup(0, secret.len - 1, 16):
    var b: Bloc
    for i in 0 .. 15: b[i] = secret[a + i].uint8
    let c = b
    b.dechiffrer(k)
    for i in 0 .. 15: r.add chr(b[i] xor p[i])
    p = c
  sansFin(r, 16)

# ---------------------------------------------------------------- DES, pour relire ce qu'ont écrit SQL Server 2005 à 2016
const
  IP = [58,50,42,34,26,18,10,2,60,52,44,36,28,20,12,4,62,54,46,38,30,22,14,6,64,56,48,40,32,24,16,8,57,49,41,33,25,17,9,1,59,51,43,35,27,19,11,3,61,53,45,37,29,21,13,5,63,55,47,39,31,23,15,7]
  Ex = [32,1,2,3,4,5,4,5,6,7,8,9,8,9,10,11,12,13,12,13,14,15,16,17,16,17,18,19,20,21,20,21,22,23,24,25,24,25,26,27,28,29,28,29,30,31,32,1]
  Pm = [16,7,20,21,29,12,28,17,1,15,23,26,5,18,31,10,2,8,24,14,32,27,3,9,19,13,30,6,22,11,4,25]
  Pc1 = [57,49,41,33,25,17,9,1,58,50,42,34,26,18,10,2,59,51,43,35,27,19,11,3,60,52,44,36,63,55,47,39,31,23,15,7,62,54,46,38,30,22,14,6,61,53,45,37,29,21,13,5,28,20,12,4]
  Pc2 = [14,17,11,24,1,5,3,28,15,6,21,10,23,19,12,4,26,8,16,7,27,20,13,2,41,52,31,37,47,55,30,40,51,45,33,48,44,49,39,56,34,53,46,42,50,36,29,32]
  Tours = [1,1,2,2,2,2,2,2,1,2,2,2,2,2,2,1]
  Sb = ["E4D12FB83A6C59070F74E2D1A6CB953841E8D62BFC973A50FC8249175B3EA06D",
    "F18E6B34972DC05A3D47F28EC01A69B50E7BA4D158C6932FD8A13F42B67C05E9",
    "A09E63F51DC7B428D709346A285ECBF1D6498F30B12C5AE71AD069874FE3B52C",
    "7DE3069A1285BC4FD8B56F03472C1AE9A690CB7DF13E52843F06A1D8945BC72E",
    "2C417AB6853FD0E9EB2C47D150FA3986421BAD78F9C5630EB8C71E2D6F09A453",
    "C1AF92680D34E75BAF427C9561DE0B389EF528C3704A1DB6432C95FABE17608D",
    "4B2EF08D3C975A61D0B7491AE35C2F8614BDC37EAF6805926BD814A7950FE23C",
    "D2846FB1A93E50C71FD8A374C56B0E927B419CE206ADF35821E74A8DFC90356B"]
proc perm(x: uint64, n: int, t: openArray[int]): uint64 = (for i in t: result = (result shl 1) or ((x shr (n - i)) and 1))
type Des = array[16, uint64]
proc clesDes(cle: string): Des =
  var k = 0'u64
  for i in 0 .. 7: k = (k shl 8) or cle[i].uint64
  let q = perm(k, 64, Pc1)
  var (c, d) = (q shr 28, q and 0xFFFFFFF)
  for r in 0 .. 15:
    for _ in 1 .. Tours[r]: (c = ((c shl 1) or (c shr 27)) and 0xFFFFFFF; d = ((d shl 1) or (d shr 27)) and 0xFFFFFFF)
    result[r] = perm((c shl 28) or d, 56, Pc2)
proc des(x: uint64, k: Des, clair: bool): uint64 =
  let q = perm(x, 64, IP)
  var (l, r) = (q shr 32, q and 0xFFFFFFFF'u64)
  for i in 0 .. 15:
    let e = perm(r, 32, Ex) xor k[if clair: 15 - i else: i]
    var f = 0'u64
    for b in 0 .. 7:
      let v = int((e shr (42 - 6 * b)) and 63)
      let c = Sb[b][(((v shr 4) and 2) or (v and 1)) * 16 + ((v shr 1) and 15)]
      f = (f shl 4) or (if c <= '9': c.ord - 48 else: c.ord - 55).uint64
    (l, r) = (r, l xor perm(f, 32, Pm))
  let z = (r shl 32) or l
  for i, p in IP: result = result or (((z shr (63 - i)) and 1) shl (64 - p))      # permutation inverse
proc des3CbcClair*(cle, iv, secret: string): tuple[ok: bool, s: string] =
  ## 3DES à deux clés (16 octets)
  if secret.len == 0 or secret.len mod 8 != 0: return
  let (a, b) = (clesDes(cle[0 .. 7]), clesDes(cle[8 .. 15]))
  proc lire(s: string, i: int): uint64 = (for j in 0 .. 7: result = (result shl 8) or s[i + j].uint64)
  var p = lire(iv, 0)
  var r = ""
  for i in countup(0, secret.len - 1, 8):
    let c = lire(secret, i)
    let v = des(des(des(c, a, true), b, false), a, true) xor p
    for j in countdown(7, 0): r.add chr(int((v shr (8 * j)) and 255))
    p = c
  sansFin(r, 8)

# ---------------------------------------------------------------- ENCRYPTBYPASSPHRASE
const Magique = "\x0D\xF0\xAD\xBA"
proc entete(n, auth: int): string = Magique & chr(auth and 255) & chr(auth shr 8) & chr(n and 255) & chr(n shr 8)
proc chiffrerPhrase*(phrase, clair, auth: string): string =
  ## phrase en UTF-16 ; format 2 (SQL Server 2017 et suivants) : version, vecteur, AES-256-CBC(en-tête, empreinte, texte)
  let iv = block:
    var b: array[16, byte]
    if not urandom(b): raise newException(IOError, "aucune source d'aléa")
    var r = ""
    for x in b: r.add chr(x)
    r
  let preuve = (if auth == "": "" else: sha1(clair & auth))
  "\x02\0\0\0" & iv & aesCbc(sha256(phrase), iv, entete(clair.len, preuve.len) & preuve & clair)
proc dechiffrerPhrase*(phrase, secret, auth: string): tuple[ok: bool, s: string] =
  ## faux si la phrase, l'authentificateur ou le message ne conviennent pas
  if secret.len < 12: return
  let r = (case secret[0]
    of '\x02': (if secret.len < 36: return else: aesCbcClair(sha256(phrase), secret[4 .. 19], secret[20 .. ^1]))
    of '\x01': des3CbcClair(sha1(phrase)[0 .. 15], secret[4 .. 11], secret[12 .. ^1])
    else: return)
  if not r.ok or r.s.len < 8 or r.s[0 .. 3] != Magique: return
  let (na, n) = (r.s[4].ord + (r.s[5].ord shl 8), r.s[6].ord + (r.s[7].ord shl 8))
  if r.s.len != 8 + na + n: return
  let clair = r.s[8 + na .. ^1]
  if na > 0 and (auth == "" or r.s[8 ..< 8 + na] != sha1(clair & auth)) or na == 0 and auth != "": return
  (true, clair)
