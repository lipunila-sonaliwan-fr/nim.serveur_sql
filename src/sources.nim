# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Les sources du programme, copiées dans l'exécutable à la compilation (article 13 de l'AGPL).
## Qui modifie le code et recompile propose donc d'office sa propre version.
import std/[os, strutils, algorithm]
proc lire(racine: string): seq[(string, string)] {.compileTime.} =
  var noms: seq[string]
  for d in ["src", "tests", "tests/comparaison"]:
    for k, p in walkDir(racine & "/" & d, relative = true):
      let n = p.replace('\\', '/')
      if k == pcFile and (n.endsWith(".nim") or d == "src" and n.endsWith(".cfg") or d == "tests" and n.endsWith(".py") or n.endsWith(".sql")): noms.add d & "/" & n
  for n in ["LICENSE.txt", "LICENSE-documentation.txt", "LEGAL.md", "LISEZMOI.md", "nim.cfg", "serveur.ini", "serveur_sql_nim.nimble"]:
    if fileExists(racine & "/" & n): noms.add n
  noms.sort
  for n in noms:
    var t = staticRead(racine & "/" & n)
    if n == "serveur.ini":             # un mot de passe déjà saisi ne doit pas partir avec les sources
      var l = t.splitLines
      for x in l.mitems: (if x.strip.toLowerAscii.startsWith("mot_de_passe"): x = "mot_de_passe = \"\"")
      t = l.join("\n")
    result.add (n, t)
# compilation croisée vers Windows : parentDir écrit des « \\ » que le système hôte ne comprend pas
const Sources* = lire(currentSourcePath().parentDir.parentDir.replace('\\', '/'))
static: doAssert Sources.len > 20, "sources introuvables : l'exécutable doit pouvoir les rendre (AGPL, article 13)"
