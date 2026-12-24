# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Conteneur de lignes et tri externe sous un cache minuscule, comparés à un tri en mémoire.
import std/[random, algorithm, os, strutils]
import ../src/[valeurs, pages, lignes]
randomize(7)
let f = getTempDir() / "essai_tri"
createDir(f)
pool.tempDir = f; pool.limit = 3 shl 20; pool.space = newSpace(1)
for tour in 0 .. 5:
  let n = [500, 1024, 1025, 60_000, 200_000, 90_000][tour]
  let lim = (if tour == 5: 777 else: high(int))
  var r, k: Rows
  var refs: seq[(int, string, int)]
  for i in 0 ..< n:
    let (a, b) = (rand(if tour == 4: 50 else: 100_000), "clé " & $rand(300))
    refs.add (a, b, i)
    r.add @[iv(i), sv(repeat('x', rand(60))), dv(parseDec($i & ".25")), Value(kind: vDT, i: i.int64 * TicksDay, aux: 1), Null]
    k.add @[iv(a), sv(b)]
  let partage = r.share
  refs.sort(proc(x, y: (int, string, int)): int = (result = cmp(x[0], y[0]); (if result == 0: result = -cmpStr(x[1], y[1])); (if result == 0: result = cmp(x[2], y[2]))))
  let runs = sortRows(r, k, @[false, true], 1 shl 20, lim)
  doAssert r.len == min(n, lim) and k.len == r.len
  for i in 0 ..< r.len:
    doAssert r[i][0].i == refs[i][2] and k[i][0].i == refs[i][0] and toFloat(r[i][2].d) == refs[i][2].float + 0.25 and r[i][3].aux == 1 and r[i][4].isNull, $tour & " " & $i
  for i in 0 ..< partage.len: doAssert partage[i][0].i == i          # la source partagée n'a pas bougé
  r.edit(3)[0] = iv(-1)
  let s2 = r.share
  s2.edit(3)[0] = iv(-2)
  doAssert r[3][0].i == -1 and s2[3][0].i == -2
  s2.setLen 100; s2.edit(99)[0] = iv(5)
  doAssert s2.len == 100 and r[99][0].i != 5 and r.len == min(n, lim)
  echo n, " lignes, ", runs, " suites, évincés ", pool.evicted, ", écrites ", pool.tWrites, " pages, occupation ", pool.space.work div 1024, " Ko"
doAssert pool.space.work == 0, $pool.space.work
doAssert pool.used == 0, $pool.used
pool.space.close
doAssert not fileExists(f / "session-1.sdb")
echo "tri externe : correct"
