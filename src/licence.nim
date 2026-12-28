# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Nom du produit, licence, et écriture des sources sur disque
import std/[os, strutils]
const
  VersionProgramme* = "1.14.0"
  VersionProduit* = "15.0.2000.5"
  Copyright* = "Copyright (C) 2026 Jean-Marc Quéré, http://sonaliwan.fr"
  Spdx* = "SPDX-License-Identifier: AGPL-3.0-only"
proc produit*(nom, version: string): string =
  ## les quatre lignes de @@version et de l'aide de la console
  "sonaliwan SQL " & nom & " 2019 (RTM) - " & version & " (X64) \n\tSep 24 2019 13:48:23 \n\t" & Copyright & "\n\t" & Spdx & "\n"
const Licence* = """
Copyright (C) 2026 Jean-Marc Quéré, http://sonaliwan.fr
SPDX-License-Identifier: AGPL-3.0-only

Ce programme est un logiciel libre : vous pouvez le redistribuer et le modifier selon
les termes de la GNU Affero General Public License, version 3, publiée par la Free
Software Foundation. Il est fourni SANS AUCUNE GARANTIE. Texte complet : LICENSE.txt,
ou https://www.gnu.org/licenses/agpl-3.0.html

Obtenir les sources exactes de ce programme :
  serveur --sources DOSSIER                      depuis l'exécutable
  console -S hôte,port -U sa --sources DOSSIER   depuis un serveur, par le réseau
  exec sp_sources;                               depuis n'importe quel client SQL

La documentation est sous licence CC BY-SA 4.0 : LICENSE-documentation.txt.

Ce logiciel est un projet indépendant, sans affiliation avec Microsoft Corporation.
Il n'est ni développé, ni approuvé, ni certifié, ni sponsorisé par Microsoft.
Les références à Microsoft SQL Server, T-SQL et TDS sont exclusivement destinées à
décrire les technologies avec lesquelles le logiciel vise à assurer une compatibilité.
Microsoft et SQL Server sont des marques de leurs titulaires respectifs. Leur mention
n'implique aucune relation commerciale ou institutionnelle avec Microsoft Corporation.
Note juridique : LEGAL.md."""
proc ecrireSources*(dossier: string, fichiers: openArray[(string, string)]): int =
  ## crée les fichiers dans un dossier neuf ou vide ; un nom qui en sortirait est refusé
  if fileExists(dossier): raise newException(IOError, dossier & " est un fichier")
  if dirExists(dossier): (for k, p in walkDir(dossier): raise newException(IOError, "le dossier " & dossier & " n'est pas vide"))
  for (nom, _) in fichiers:
    if nom == "" or nom.isAbsolute or nom[0] in {'/', '\\'} or ':' in nom or '\\' in nom or ".." in nom.split('/'): raise newException(IOError, "nom de fichier refusé : " & nom)
  for (nom, texte) in fichiers:
    let p = dossier / nom
    createDir(p.parentDir)
    writeFile(p, texte)
    inc result
