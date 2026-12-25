# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Point d'entrée : configuration, écoute TCP, mode script.
import licence, std/[os, net, strutils, parsecfg, locks, terminal, random]
import sources, valeurs, analyse, base, moteur, tds
when defined(posix): import std/posix except Socket

type ConSink = ref object of Sink
  cols: seq[RCol]
  err: int
  quiet: bool
method meta(k: ConSink, cols: seq[RCol]) =
  k.cols = cols
  var p: seq[string]
  for c in cols: p.add c.name
  if not k.quiet: echo p.join(" | ")
method row(k: ConSink, r: Row) =
  var p: seq[string]
  for i, v in r: p.add (if v.isNull: "NULL" else: toStr(v, k.cols[i].typ, (if v.kind == vBin: 1 else: 0)))
  if not k.quiet: echo p.join(" | ")
method done(k: ConSink, count: int, cmd: int) = (if count >= 0 and not k.quiet: echo "(", count, " ligne(s))")
method info(k: ConSink, num, state, sev: int, msg: string, line: int, prc: string) =
  if num == -1: return
  if sev > 10: inc k.err; echo "Msg ", num, ", niveau ", sev, ", état ", state, (if prc != "": ", procédure " & prc else: ""), ", ligne ", line, "\n", msg
  elif not k.quiet and num != 5701: echo msg

when defined(posix):
  # déclaration globale : dans une procédure, Nim redéclare le nom, ce que les en-têtes de macOS refusent (c'est une macro)
  let SC_PHYS {.importc: "_SC_PHYS_PAGES", header: "<unistd.h>", nodecl.}: cint

when defined(linux):
  # Une réserve de mémoire par connexion la disperserait ; une seule ferait attendre les cœurs les uns derrière les autres.
  {.emit: """/*INCLUDESECTION*/
#include <malloc.h>
""".}
  proc reserves(n: cint) =
    {.emit: """
#ifdef __GLIBC__
    mallopt(M_ARENA_MAX, `n`);
#endif
""".}
else:
  proc reserves(n: cint) = discard

proc readText(f: string): string =
  result = readFile(f)
  if result.startsWith("\xFF\xFE"): result = from16(result[2 .. ^1])
  elif result.startsWith("\xEF\xBB\xBF"): result = result[3 .. ^1]
proc runScript(f: string, db: string, quiet: bool): int =
  let k = ConSink(quiet: quiet)
  let s = newSess(k)
  s.user = srv.cfg.user; s.app = "script"; s.host = "local"
  sessions.add s
  if db != "": s.db = findDb(db)
  prendreMoteur()
  for b in splitGo(readText(f)): s.runBatch(b)
  s.closeSess
  rendreMoteur()
  k.err

proc physMb(): int =
  ## mémoire vive de la machine, en Mo ; 0 si inconnue
  when defined(windows):
    type MemStat {.importc: "MEMORYSTATUSEX", header: "<windows.h>".} = object
      dwLength: int32
      ullTotalPhys: uint64
    proc GlobalMemoryStatusEx(p: ptr MemStat): int32 {.importc, header: "<windows.h>", stdcall.}
    var m: MemStat
    m.dwLength = sizeof(MemStat).int32
    if GlobalMemoryStatusEx(addr m) != 0: result = int(m.ullTotalPhys div 1048576)
  else:
    let (n, z) = (sysconf(SC_PHYS), sysconf(SC_PAGESIZE))
    if n > 0 and z > 0: result = int(n.int64 * z.int64 div 1048576)
proc memLimit(v: string): int =
  ## « auto » : la moitié de la mémoire vive ; 0 : sans limite
  if v.toLowerAscii != "auto": return parseInt(v)
  physMb() div 2

var threads: seq[ref Thread[Socket]]
const Titre = """

   ________    __       ____                    
  / __/ __ \  / /      / __/__ _____  _____ ____
 _\ \/ /_/ / / /__    _\ \/ -_) __/ |/ / -_) __/
/___/\___\_\/____/   /___/\__/_/  |___/\__/_/    
"""
proc main() =
  randomize()
  var ini = "serveur.ini"
  var scripts: seq[string]
  var db = ""
  var only, quiet, compacte = false
  var ov: seq[(string, string)]
  var i = 1
  while i <= paramCount():
    let a = paramStr(i)
    case a
    of "--config": inc i; ini = paramStr(i)
    of "--script": inc i; scripts.add paramStr(i)
    of "--base": inc i; db = paramStr(i)
    of "--sans-serveur": only = true
    of "--silencieux": quiet = true
    of "--compacter": (only = true; compacte = true)
    of "--licence", "--license": (echo Licence; quit 0)
    of "--sources":
      inc i
      if i > paramCount(): quit "Dossier manquant après --sources", 2
      try: echo ecrireSources(paramStr(i), Sources), " fichiers écrits dans ", absolutePath(paramStr(i))
      except CatchableError as e: quit "Erreur : " & e.msg, 1
      quit 0
    of "--aide", "-h", "--help":
      echo "serveur [--config serveur.ini] [--script f.sql]... [--base nom] [--sans-serveur] [--silencieux] [--compacter] [--cle=valeur]... [--licence] [--sources DOSSIER]"
      return
    else:
      if a.startsWith("--") and '=' in a: (let p = a[2 .. ^1].split('=', 1); ov.add (p[0], p[1]))
      else: quit "Option inconnue : " & a, 2
    inc i
  let ex = fileExists(ini)
  let d = if ex: loadConfig(ini) else: newConfig()
  proc g(k, def: string): string =
    result = d.getSectionValue("serveur", k)
    if result == "": result = def
    for (a, b) in ov: (if a == k: result = b)
  let cfg = base.Config(dir: g("dossier", "donnees"), host: g("adresse", "127.0.0.1"), user: g("utilisateur", "sa"), password: g("mot_de_passe", ""),
    version: g("version", VersionProduit), texteVersion: g("texte_version", "").multiReplace(("\\n", "\n"), ("\\t", "\t")), collation: g("collation", "French_CI_AS"), serverName: g("nom", getEnv("COMPUTERNAME", getEnv("HOSTNAME", "SQLNIM"))),
    port: parseInt(g("port", "1433")), memOltpMb: parseInt(g("memoire_oltp_mo", "0")), bufferMb: memLimit(g("memoire_max_mo", "auto")),
    maxRowsMemo: parseInt(g("memo_sous_requetes", "200000")), checkpointMb: parseInt(g("point_de_controle_mo", "256")), txKb: parseInt(g("memoire_journal_ko", "1024")), escal: parseInt(g("escalade_verrous", "5000")), workKb: parseInt(g("memoire_tri_ko", "0")), tempMb: parseInt(g("temp_session_max_mo", "0")), fsync: g("ecriture_sure", "oui") in ["oui", "1", "true"], repair: g("reparer", "non") in ["oui", "1", "true"])
  if cfg.password == "" and not only: quit "Aucun mot de passe : définissez mot_de_passe dans " & ini & " ou --mot_de_passe=...", 2
  if cfg.dir == "memoire": cfg.dir = ""
  let l = newSocket()
  if compacte and not dirExists(cfg.dir) and cfg.dir != "": quit "Dossier de données absent : " & cfg.dir, 2
  if not only:
    l.setSockOpt(OptReuseAddr, true)
    l.bindAddr(Port(cfg.port), cfg.host)
  coeursMax = (let v = g("coeurs", "auto").strip.toLowerAscii; clamp((if v in ["auto", "", "0"]: coeursMachine() else: parseInt(v)), 1, 256))
  cfg.sauveDir = g("dossier_sauvegardes", "sauvegardes")
  cfg.seuilPar = max(1, parseInt(g("seuil_parallele", "20000")))
  reserves(cint(if coeursMax == 1: 1 else: 2 * coeursMax))
  when defined(posix): signal(SIGPIPE, SIG_IGN)      # un client qui coupe ne doit pas arrêter le serveur
  startStorage(cfg)
  if compacte:
    if cfg.dir == "": quit "Rien à recompacter : les données sont en mémoire seule.", 2
    proc mo(n: int): string = formatFloat(n * 8 / 1024, ffDecimal, 1) & " Mo"
    prendreMoteur()
    let b = try: recompacter(proc() = discard) except SqlErr as e: quit("Recompactage interrompu, données intactes : " & e.msg, 1)
    rendreMoteur()
    echo "donnees.sdb : ", mo(b.avant), " -> ", mo(b.apres), " (", b.mortes, " lignes mortes retirées, ", b.index, " index refaits, ", b.morceaux, " morceaux déplacés)"
  var bad = 0
  for f in scripts: bad += runScript(f, db, quiet)
  if scripts.len > 0 and quiet: echo "Scripts exécutés, ", bad, " erreur(s)"
  if only: (if cfg.dir != "": checkpoint()); quit(if bad > 0: 1 else: 0)
  l.listen
  echo Titre, "sonaliwan - compatible TDS, version annoncée ", cfg.version
  echo "- écoute sur ", cfg.host, ":", cfg.port
  echo "- cœurs employés : ", coeursMax, " sur ", coeursMachine()
  echo "- répertoire des données : ", (if cfg.dir == "": "aucun, mémoire seule" else: absolutePath(cfg.dir))
  if cfg.host notin ["127.0.0.1", "localhost", "::1"]: echo "ATTENTION : écoute réseau sans chiffrement TLS ; mots de passe et données circulent en clair."
  while true:
    var c: Socket
    try:
      l.accept(c)
      c.setSockOpt(OptNoDelay, true, level = 6)
    except OSError: continue
    var k = 0
    while k < threads.len: (if not threads[k][].running: (joinThread(threads[k][]); threads.del k) else: inc k)
    let t = new Thread[Socket]
    threads.add t
    createThread(t[], proc(s: Socket) {.thread.} = serve(s), c)
main()
