# Compiler le serveur et la console :  nimble build -d:release
# Aucune dépendance : seule la bibliothèque standard de Nim est utilisée.
version       = "1.21.0"
author        = "Jean-Marc QUERE"
description   = "Serveur SQL en Nim pur, compatible avec le protocole TDS de SQL Server 2019, et sa console"
license       = "AGPL-3.0-only"
srcDir        = "src"
binDir        = "bin"
bin           = @["serveur", "console"]

requires "nim >= 2.2.0"

task windows, "Compile serveur.exe et console.exe depuis Linux (MinGW requis)":
  for x in ["serveur", "console"]:
    exec "nim c -d:mingw --cpu:amd64 -d:release --passL:-static -o:bin/" & x & ".exe src/" & x & ".nim"

task test, "Essais du stockage : tri externe et B+tree (les essais Python demandent un serveur lancé)":
  for x in ["tri", "btree"]: exec "nim c -r -d:release -o:bin/essai_" & x & " tests/" & x & ".nim"

task clean, "Supprime les exécutables compilés":
  for x in ["serveur", "console", "serveur.exe", "console.exe", "essai_tri", "essai_btree", "essai_tri.exe", "essai_btree.exe"]:
    if fileExists("bin/" & x): rmFile "bin/" & x
