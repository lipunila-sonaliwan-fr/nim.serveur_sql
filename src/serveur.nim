# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Point d'entrée : configuration, écoute TCP, mode script.
import licence, std/[os, net, strutils, parsecfg, locks, terminal, random]
import arret, sources, fils, valeurs, analyse, base, moteur, tds, tls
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
    {.emit: """;

#ifdef __GLIBC__
    mallopt(M_ARENA_MAX, `n`);
    mallopt(M_MMAP_THRESHOLD, 65536);     /* un grand tableau rendu l'est aussitôt au système, au lieu de trouer la réserve */
    mallopt(M_MMAP_MAX, 20000);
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
  s.user = srv.cfg.user; s.ident = Ident(login: srv.cfg.user); s.app = "script"; s.host = "local"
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

const Titre = """

   ________    __       ____                    
  / __/ __ \  / /      / __/__ _____  _____ ____
 _\ \/ /_/ / / /__    _\ \/ -_) __/ |/ / -_) __/
/___/\___\_\/____/   /___/\__/_/  |___/\__/_/    
"""
proc servir(c: Socket): bool = lancer(proc() {.gcsafe.} = serve(c))      # une procédure : chaque connexion a ainsi sa propre variable
proc sauverIndex() =
  ## un index vient d'être bâti : sans attendre les prochaines écritures, un point de contrôle le met sur disque
  if not indexASauver or srv.cfg.dir == "" or srv.activeTx > 0: return
  prendreMoteur()
  try: checkpoint()
  except SqlErr, IOError, OSError: (indexASauver = false; stderr.writeLine "Index inversés non écrits : ", getCurrentExceptionMsg())
  finally: rendreMoteur()
proc main() =
  randomize()
  var ini = "serveur.ini"
  permisPile = 5 shl 20            # le fil principal n'a que la pile que lui donne le système, souvent 8 Mo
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
  let cfg = base.Config(memPhys: physMb().int64 * 1048576, dir: g("dossier", "donnees"), host: g("adresse", "127.0.0.1"), user: g("utilisateur", "sa"), password: g("mot_de_passe", ""),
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
  cfg.histoMax = max(0, parseInt(g("historique_requetes", "5000")))
  cfg.histoJours = clamp(parseInt(g("historique_jours", "30")), 1, 3650)
  cfg.importDir = g("dossier_imports", "imports")
  cfg.sansEffet = g("sans_effet", "refuser_securite").strip.toLowerAscii
  if cfg.sansEffet notin ["refuser_securite", "refuser", "tolerer"]: quit "sans_effet : refuser_securite, refuser ou tolerer", 2
  cfg.sansLots = lc(g("lots", "oui")) in ["non", "0", "off", "no", "false"]
  cfg.seuilPar = max(1, parseInt(g("seuil_parallele", "20000")))
  reserves(cint(if coeursMax == 1: 1 else: 2 * coeursMax))
  when defined(posix): signal(SIGPIPE, SIG_IGN)      # un client qui coupe ne doit pas arrêter le serveur
  if collDe(cfg.collation).c < 0: quit "collation inconnue dans " & ini & " : " & cfg.collation, 2
  cfg.echecsMax = max(0, parseInt(g("echecs_max", "5")))
  cfg.echecsAdresse = max(0, parseInt(g("echecs_adresse_max", "50")))
  cfg.echecsFenetre = clamp(parseInt(g("echecs_periode_min", "15")), 1, 525_600)
  cfg.logon = g("declencheurs_connexion", "oui").strip.toLowerAscii in ["oui", "1", "true"]
  cfg.verrouMin = clamp(parseInt(g("blocage_min", "15")), 1, 5_256_000)
  startStorage(cfg)
  if cfg.dir != "": surveiller(absolutePath(cfg.dir / "arret.log"), VersionProgramme)
  chargerEssais()
  if not only: reprendreSuspens()
  cfg.tls = g("chiffrement", "possible").strip.toLowerAscii
  if cfg.tls notin ["non", "possible", "obligatoire"]: quit "chiffrement : non, possible ou obligatoire", 2
  if cfg.tls != "non" and not only:
    dossierSsl = g("dossier_openssl", "")
    let cert = g("certificat", "")
    try: tlsServeur = contexteServeur(cfg.serverName, cert, g("cle_privee", ""), cfg.dir)
    except TlsErr, IOError, OSError:
      let m = getCurrentExceptionMsg()
      # un réglage explicite qui ne peut pas être tenu arrête le serveur ; le réglage par défaut se contente de prévenir
      if cfg.tls == "obligatoire" or cert != "": quit "Chiffrement TLS impossible : " & m, 2
      echo "ATTENTION : chiffrement TLS indisponible, connexions en clair. ", m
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
  let avis = chargerHisto()
  if avis != "": echo "ATTENTION : ", avis
  if cfg.histoMax > 0 and cfg.dir != "":
    var gardien {.global.}: Thread[void]
    createThread(gardien, proc() {.thread.} =
      while true:
        sleep(60_000)
        try: sauverHisto() except Exception as e: noterFaute("historique, " & $e.name & ", " & e.msg))
  var porteur {.global.}: Thread[void]
  createThread(porteur, proc() {.thread.} =
    while true:
      sleep(3_000)
      {.cast(gcsafe).}:
        try: (reprendreReparties(); sauverIndex())
        except Exception as e: noterFaute("entretien, " & $e.name & ", " & e.msg))
  if lc(g("agent", "oui")) in ["oui", "1", "true", "on"]:
    var agent {.global.}: Thread[void]
    createThread(agent, proc() {.thread.} = ({.cast(gcsafe).}: boucleAgent()))
  l.listen
  echo Titre, "sonaliwan - compatible TDS, version annoncée ", cfg.version
  echo "- écoute sur ", cfg.host, ":", cfg.port
  echo "- cœurs employés : ", coeursMax, " sur ", coeursMachine()
  echo "- répertoire des données : ", (if cfg.dir == "": "aucun, mémoire seule" else: absolutePath(cfg.dir))
  echo "- chiffrement TLS : ", (if tlsServeur == nil: "non" else: cfg.tls & (if tlsServeur.autosigne: ", certificat auto-signé" else: ", certificat " & g("certificat", "")) &
    ", OpenSSL " & (if origineSsl == "": "du système" else: "de " & absolutePath(origineSsl)))
  if cfg.dir != "" and fileExists(cfg.dir / "arret.log"): echo "- arrêts brutaux passés : voir ", absolutePath(cfg.dir / "arret.log")
  if cfg.host notin ["127.0.0.1", "localhost", "::1"]:
    if tlsServeur == nil: echo "ATTENTION : écoute réseau sans chiffrement TLS ; mots de passe et données circulent en clair."
    elif cfg.tls == "possible": echo "ATTENTION : un client peut encore choisir de ne pas chiffrer ; chiffrement = \"obligatoire\" l'interdit."
  while true:
    var c: Socket
    try:
      l.accept(c)
      c.setSockOpt(OptNoDelay, true, level = 6)
    except OSError: continue
    if not servir(c): c.close
main()
