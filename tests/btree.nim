# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Ordre des clés binaires et B+tree sous pression mémoire (cache de 3 à 120 nœuds), comparés à une référence.
import std/[math, random, algorithm, sets, os, strutils, tables]
import ../src/[valeurs, pages]
randomize(5)
var nb = 0
proc cle(t: SqlType, k: ColK, v: Value, d: bool): string = discard encKey(result, t, k, v, d)
let mots = ["", "a", "A", "ab", "abc", "é", "e", "É", "été", "ete", "eté", "ète", "z", "Zoë", "zoe", "a b", "a-b", "a1", "1", "10", "2", "ж", "жa", "_x", "a ", "œ", "日本", "😀", "~", "a\x01", "ç", "ca", "cé"]
proc val(k: int): Value =
  if rand(9) == 0: return Null
  case k
  of 0: iv(sample([-5, 0, 5, 1 shl 40, low(int64), high(int64), rand(1000) - 500]))
  of 1: fv(sample([0.0, -0.0, 1.5, -1.5, 1e300, -1e300, rand(2.0) - 1]))
  of 2: dv(rescale(parseDec(sample(["0", "-0.01", "12345678901234567890123.45", "-12345678901234567890123.45", $(rand(200) - 100) & "." & $rand(99)])), 2))
  of 3: sv(sample(mots) & (if rand(1) == 0: sample(mots) else: ""))
  else: binv(sample(["", "\0", "\0\0", "a", "a\0", "a\0b", "\xFF", "a\xFF"]))
let types = [(ty(tBig), kInt), (ty(tFloat), kFlt), (ty(tDec, 0, 38, 2), kVal), (ty(tNVarchar, 50), kDict), (ty(tVarbinary, 50), kDict)]
for i in 0 ..< 400_000:
  let k = rand(4)
  let (a, b) = (val(k), val(k))
  let c = (if a.isNull or b.isNull: cmp(ord(not a.isNull), ord(not b.isNull)) else: compare(a, b))
  for d in [false, true]:
    let r = cmp(cle(types[k][0], types[k][1], a, d), cle(types[k][0], types[k][1], b, d))
    if sgn(r) != (if d: -sgn(c) else: sgn(c)): echo "ORDRE ", k, " ", a, " ", b, " ", c, " ", r, " ", d; quit 1
  inc nb
echo "ordre des clés : ", nb, " couples"
let f = getTempDir() / "essai.sdb"
pool.main = openPages(f, true); createDir(f & ".d"); pool.tempDir = f & ".d"; pool.space = newSpace(1); pool.limit = 1 shl 20
for tour in 0 .. 11:
  pool.limit = (if tour < 6: 1 shl 20 else: 3 * 8400)
  var refs: HashSet[string]
  var ks: seq[string]
  proc mk(): string =
    result = (case tour mod 6
      of 0: align($rand(1_000_000), 8, '0')
      of 1: repeat(chr(97 + rand(25)), rand(2600)) & $rand(1000)
      of 2: align($refs.len, 10, '0')
      of 3: "prefixe commun tres long " & $rand(100_000)
      else: $rand(3000))
    result.addRid rand(1000)
  let n = (if tour mod 6 == 1: 6000 elif tour < 6: 60_000 else: 9000)
  if tour mod 6 in [3, 5]: (for i in 0 ..< n: (let k = mk(); (if not refs.containsOrIncl(k): ks.add k)))
  var t = (if ks.len > 0: bulk(true, ks) else: newTree(true))
  for i in 0 ..< n:
    let k = mk()
    if rand(99) < (if i > n div 2: 25 else: 65): (if not refs.containsOrIncl(k): t.insert k)
    elif refs.len > 0:
      if tour mod 6 in [4, 5] or rand(3) == 0: (let q = mk(); t.delete q; refs.excl q)
      else: (for q in refs: (t.delete q; refs.excl q; break))
  if (let m = t.check; m != ""): echo "tour ", tour, " : ", m; quit 1
  ks = @[]
  for k in refs: ks.add k
  ks.sort
  for _ in 0 ..< 300:
    var (a, b) = (mk(), mk())
    if rand(2) == 0: a = a[0 ..< a.len div 2]; b = b[0 ..< b.len div 2]
    if b < a: swap a, b
    var x, y: seq[string]
    for r in t.scan(a, b): x.add $r
    for k in ks: (if k >= a and (k <= b or k.startsWith(b)): y.add $((k[^4].ord shl 24) or (k[^3].ord shl 16) or (k[^2].ord shl 8) or k[^1].ord))
    if x != y: echo "PLAGE ", tour, " ", x.len, " ", y.len; quit 1
  for k in ks: t.delete k
  if t.check != "" or t.count != 0: echo "vidage : ", t.check; quit 1
  echo "tour ", tour, " : ", ks.len, " clés, ", t.nodes.len, " nœuds créés, hauteur finale ", t.height, ", évincés ", pool.evicted
if pool.used > pool.limit * 5 div 4: echo "budget dépassé : ", pool.used; quit 1
echo "B+tree : correct"
