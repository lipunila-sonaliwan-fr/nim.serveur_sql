# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- historique des requêtes : ce que chaque requête a coûté, conservé d'un démarrage à l'autre ----
# Deux textes qui ne diffèrent que par leurs valeurs, leurs blancs ou leur casse sont une même requête. Les mesures sont
# cumulées heure par heure, puis jour par jour au-delà de deux jours. Le fichier historique.dat est réécrit une fois par
# minute au plus ; il ne contient aucune donnée des tables, hors les valeurs écrites dans le texte du dernier exemple.
type
  Cumul* = object
    debut*, premiere*, derniere*: int64      ## début de l'intervalle ; première et dernière exécution (heure de l'horloge)
    n*, erreurs*: int
    us*, mini*, maxi*, dern*: int64          ## durées, en microsecondes
    lues*, rendues*, luesMax*, rendMax*, luesDern*, rendDern*: int64
    phys*, physDern*, attente*: int64
    cpu*, cpuDern*: int64                    ## temps de processeur, auxiliaires compris ; non gardé sur disque
  Suivi* = ref object
    id*: int
    cle*: Hash
    base*, module*, texte*, norme*: string   ## texte : dernier exemple ; norme : sans les valeurs
    ligne*, genre*: int
    mem*: Cumul                              ## depuis le démarrage du serveur, ou DBCC FREEPROCCACHE
    ivs*: seq[Cumul]                         ## par heure, puis par jour
    conseils*: seq[(string, string, string)] ## type, constat, script
    arbre*: string
    sonde*: int64                            ## dernière analyse détaillée
const
  Heure = 36_000_000_000'i64
  Suivies = {sSelect, sInsert, sUpdate, sDelete, sMerge}
  SeuilSonde = 50_000                        ## une requête d'au moins 50 ms de moyenne est analysée en détail, une fois par jour
var
  histo: Table[Hash, Suivi]
  vHisto: Lock
  histoId, histoChange: int
initLock(vHisto)

proc normaliser*(x: string, a, b: int): string =
  ## texte d'une requête sans commentaires, sans valeurs, à blancs simples
  var i = a
  var blanc = false
  proc mot(c: char): bool = c in Letters + Digits + {'_', '#', '@', '$', '.'} or c >= '\x80'
  result = newStringOfCap(min(b - a, 2000))
  template pose(t: string) =
    # un blanc ne sépare que deux mots : « a = 1 » et « a=1 » sont la même requête
    if blanc and result.len > 0 and (mot(result[^1]) or result[^1] in {'?', ']', '"'}) and (mot(t[0]) or t[0] in {'?', '[', '"'}): result.add ' '
    blanc = false
    result.add t
  while i < b:
    let c = x[i]
    if c in Whitespace: (blanc = true; inc i)
    elif c == '-' and i + 1 < b and x[i + 1] == '-':
      while i < b and x[i] != '\n': inc i
      blanc = true
    elif c == '/' and i + 1 < b and x[i + 1] == '*':
      i += 2
      while i + 1 < b and not (x[i] == '*' and x[i + 1] == '/'): inc i
      i += 2; blanc = true
    elif c == '\'' or c in {'N', 'n'} and i + 1 < b and x[i + 1] == '\'' and (i == a or not mot(x[i - 1])):
      if c != '\'': inc i
      inc i
      while i < b:
        if x[i] == '\'':
          if i + 1 < b and x[i + 1] == '\'': (i += 2; continue)
          break
        inc i
      inc i
      pose "?"
    elif c in {'[', '"'}:
      let f = (if c == '[': ']' else: '"')
      let d = i
      inc i
      while i < b and x[i] != f: inc i
      inc i
      pose x[d ..< min(i, b)].toLowerAscii
    elif c in Digits:
      while i < b and mot(x[i]): inc i
      pose "?"
    elif mot(c):
      let d = i
      while i < b and mot(x[i]): inc i
      pose x[d ..< i].toLowerAscii
    else: (pose $c; inc i)
  # listes de valeurs : in (?, ?, ?) et in (?, ?) sont la même requête
  while true:
    let n = result.len
    result = result.replace("?,?", "?")
    if result.len == n: break
  while true:
    let n = result.len
    result = result.replace("(?),(?)", "(?)")
    if result.len == n: break

var hBase {.threadvar.}: int64
var hMono {.threadvar.}: int64
proc horloge(): int64 =
  ## l'heure, sans la redemander au système à chaque requête : elle avance avec l'horloge monotone, recalée chaque minute
  let m = getMonoTime().ticks
  if hBase == 0 or m - hMono > 60_000_000_000 or m < hMono: (hBase = nowTicks(); hMono = m)
  hBase + (m - hMono) div 100
proc ajoute(c: var Cumul, quand, us: int64, lues, rendues, phys: int, attente: int64, faute: bool, cpu: int64) =
  c.cpu += cpu; c.cpuDern = cpu
  if c.n == 0: (c.premiere = quand; c.mini = us)
  inc c.n
  if faute: inc c.erreurs
  c.derniere = quand; c.us += us; c.dern = us
  c.mini = min(c.mini, us); c.maxi = max(c.maxi, us)
  c.lues += lues; c.rendues += rendues; c.phys += phys; c.attente += attente
  c.luesDern = lues; c.rendDern = rendues; c.physDern = phys
  c.luesMax = max(c.luesMax, lues.int64); c.rendMax = max(c.rendMax, rendues.int64)
proc fusionne(a: var Cumul, b: Cumul) =
  ## b suit a dans le temps
  if b.n == 0: return
  if a.n == 0: (let d = a.debut; a = b; (if d != 0: a.debut = d); return)
  a.n += b.n; a.erreurs += b.erreurs; a.us += b.us; a.lues += b.lues; a.rendues += b.rendues; a.phys += b.phys; a.attente += b.attente
  a.mini = min(a.mini, b.mini); a.maxi = max(a.maxi, b.maxi); a.luesMax = max(a.luesMax, b.luesMax); a.rendMax = max(a.rendMax, b.rendMax)
  a.derniere = b.derniere; a.dern = b.dern; a.luesDern = b.luesDern; a.rendDern = b.rendDern; a.physDern = b.physDern
proc total(x: Suivi, depuis = 0'i64): Cumul = (for c in x.ivs: (if c.derniere >= depuis: result.fusionne c))
proc tasser(x: Suivi, maintenant: int64) =
  ## les heures de plus de deux jours deviennent des jours ; les plus anciennes sont oubliées
  let (vieux, fini) = (maintenant - 2 * TicksDay, maintenant - srv.cfg.histoJours * TicksDay)
  var r: seq[Cumul]
  for c in x.ivs:
    if c.derniere < fini: continue
    if c.debut < vieux:
      let j = c.debut div TicksDay * TicksDay
      if r.len > 0 and r[^1].debut == j: r[^1].fusionne c
      else: (r.add c; r[^1].debut = j)
    else: r.add c
  x.ivs = r
proc place(maintenant: int64) =
  ## table pleine : un dixième s'en va, les requêtes les moins coûteuses parmi celles qu'on ne voit plus
  if histo.len < srv.cfg.histoMax: return
  var l: seq[(int64, int64, Hash)]
  for k, x in histo:
    let t = x.total
    l.add ((if t.derniere > maintenant - Heure: 1'i64 else: 0'i64), t.us, k)
  l.sort
  for i in 0 ..< max(1, l.len div 10): histo.del l[i][2]
proc texteCache(s: Sess): bool
proc noter(s: Sess, st: Stmt, us: int64, lues, phys: int, attente: int64, faute: bool, sonde: StatNode, cpu: int64) =
  let q = horloge()
  let m = (if s.frame != nil and s.frame.obj != nil and s.frame.src == nil: s.frame.obj.schema & "." & s.frame.obj.name else: "")
  let fin = min(st.fin, st.src[].len)
  if st.cle == 0:
    st.norme = normaliser(st.src[], st.pos, fin)
    st.cle = hash(st.norme)
    if st.cle == 0: st.cle = 1
  let k = !$(st.cle !& hash(s.db.name) !& hash(m))
  let rendues = (if faute: 0 else: s.rowcount)
  var tips: seq[(string, string, string)]
  var arbre = ""
  if sonde != nil:
    let a = s.adviceRel(sonde)
    for i in 0 ..< min(a.rows.len, 6): (let r = a.rows[i]; tips.add (toStr(r[1], ty(tNVarchar)), toStr(r[3], ty(tNVarchar)) & " " & toStr(r[4], ty(tNVarchar)), (if r[5].isNull: "" else: r[5].s[])))
    let t = s.treeRel(sonde)
    for i in 0 ..< min(t.rows.len, 60): arbre.add toStr(t.rows[i][3], ty(tNVarchar)) & "\n"
  withLock vHisto:
    var x = histo.getOrDefault(k)
    if x == nil:
      place(q)
      inc histoId
      x = Suivi(id: histoId, cle: k, base: s.db.name, module: m, norme: (if st.norme.len > 4000: st.norme[0 ..< 4000] else: st.norme), genre: ord(st.k))
      histo[k] = x
    let n = min(fin - st.pos, 8000)
    if s.texteCache: (x.texte = "-- texte chiffré (WITH ENCRYPTION)"; x.norme = "\1" & $st.cle)
    else: x.texte = st.src[][st.pos ..< st.pos + n].strip.sansSecret
    if validateUtf8(x.texte) >= 0: x.texte.setLen validateUtf8(x.texte)
    x.ligne = st.line
    x.mem.ajoute(q, us, lues, rendues, phys, attente, faute, cpu)
    let h = q div Heure * Heure
    if x.ivs.len == 0 or x.ivs[^1].debut != h:
      x.ivs.add Cumul(debut: h)
      if x.ivs.len > 49: x.tasser(q)
    x.ivs[^1].ajoute(q, us, lues, rendues, phys, attente, faute, cpu)
    if sonde != nil: (x.conseils = tips; x.arbre = arbre; x.sonde = q)
    inc histoChange
proc texteCache(s: Sess): bool = s.frame != nil and s.frame.obj != nil and s.frame.src == nil and s.frame.obj.chiffre
proc aSonder(s: Sess, st: Stmt): bool =
  ## la requête est-elle assez coûteuse, et pas encore analysée aujourd'hui, pour mesurer cette fois chaque opérateur ?
  if st.cle == 0 or s.statsOn or s.texteCache: return false
  let m = (if s.frame != nil and s.frame.obj != nil and s.frame.src == nil: s.frame.obj.schema & "." & s.frame.obj.name else: "")
  withLock vHisto:
    let x = histo.getOrDefault(!$(st.cle !& hash(s.db.name) !& hash(m)))
    if x != nil and x.mem.n > 0 and x.mem.us div x.mem.n >= SeuilSonde and x.sonde < horloge() - TicksDay: result = true
template suivre(s: Sess, st: Stmt, body: untyped) =
  ## exécute body et note ce qu'il a coûté
  if srv.cfg.histoMax <= 0 or st.k notin Suivies or s.interne or s.inExpr > 0 or s.dry > 0 or st.src == nil or st.k == sSelect and (st.sel == nil or st.sel.frm.len == 0 and st.sel.setop == ""): body
  else:
    if st.cle == 0:
      st.norme = normaliser(st.src[], st.pos, min(st.fin, st.src[].len))
      st.cle = hash(st.norme)
      if st.cle == 0: st.cle = 1
    let (hr, hp, ha) = (s.nread, physReads(), s.attenteUs)
    let sonde = (if s.aSonder(st): StatNode() else: nil)
    let (on, nd) = (s.statsOn, s.node)
    if sonde != nil: (s.sonde = not on; s.statsOn = true; s.node = sonde)
    let ht = getMonoTime()
    let hc = cpuPris()
    var faute = true
    try:
      body
      faute = false
    finally:
      let us = max(0'i64, (getMonoTime() - ht).inMicroseconds)
      if sonde != nil: (s.sonde = false; s.statsOn = on; s.node = nd; sonde.ns = us * 1000)
      try: s.noter(st, us, s.nread - hr, physReads() - hp, s.attenteUs - ha, faute, (if faute: nil else: sonde), (cpuPris() - hc) div 1000)
      except SqlErr: discard

# ---------------------------------------------------------------- fichier
proc cheminHisto(): string = srv.cfg.dir / "historique.dat"
proc wC(s: var string, c: Cumul) =
  for x in [c.debut, c.premiere, c.derniere, c.n.int64, c.erreurs.int64, c.us, c.mini, c.maxi, c.dern, c.lues, c.rendues, c.luesMax, c.rendMax, c.luesDern, c.rendDern, c.phys, c.physDern, c.attente]: s.wI x
proc rC(r: var Rd): Cumul =
  result.debut = r.rI; result.premiere = r.rI; result.derniere = r.rI; result.n = r.rI.int; result.erreurs = r.rI.int; result.us = r.rI; result.mini = r.rI; result.maxi = r.rI; result.dern = r.rI
  result.lues = r.rI; result.rendues = r.rI; result.luesMax = r.rI; result.rendMax = r.rI; result.luesDern = r.rI; result.rendDern = r.rI; result.phys = r.rI; result.physDern = r.rI; result.attente = r.rI
proc sauverHisto*() =
  ## réécrit le fichier s'il y a du nouveau ; un renommage le remplace d'un coup
  if srv.cfg.dir == "" or srv.cfg.histoMax <= 0: return
  var b = "SQLHISTO1"
  withLock vHisto:
    if histoChange == 0: return
    histoChange = 0
    b.wI histoId; b.wI histo.len
    for x in histo.values:
      x.tasser(nowTicks())
      b.wI x.id; b.wS x.base; b.wS x.module; b.wS x.texte; b.wS x.norme; b.wI x.ligne; b.wI x.genre; b.wS x.arbre; b.wI x.sonde
      b.wI x.conseils.len
      for (t, c, z) in x.conseils: (b.wS t; b.wS c; b.wS z)
      b.wI x.ivs.len
      for c in x.ivs: b.wC c
  let c = crc32(b)
  for k in 0 .. 3: b.add chr(int((c shr (8 * k)) and 255))
  try:
    writeFile(cheminHisto() & ".tmp", b)
    remplacer(cheminHisto() & ".tmp", cheminHisto())
  except IOError, OSError: discard            # disque plein : l'historique attendra
proc chargerHisto*(): string =
  ## renvoie un avertissement si le fichier est inutilisable
  if srv.cfg.dir == "" or srv.cfg.histoMax <= 0 or not fileExists(cheminHisto()): return
  try:
    let b = readFile(cheminHisto())
    if b.len < 13 or not b.startsWith("SQLHISTO1"): return "historique.dat n'est pas reconnu : l'historique repart de zéro"
    var c = 0'u32
    for k in 0 .. 3: c = c or (b[b.len - 4 + k].uint32 shl (8 * k))
    if crc32(b, 0, b.len - 4) != c: return "historique.dat est abîmé : l'historique repart de zéro"
    var r = Rd(s: b, i: 9)
    histoId = r.rI.int
    for _ in 1 .. r.rI:
      let x = Suivi(id: r.rI.int, base: r.rS, module: r.rS, texte: r.rS, norme: r.rS, ligne: r.rI.int, genre: r.rI.int, arbre: r.rS)
      x.sonde = r.rI
      for _ in 1 .. r.rI: (let a = r.rS; let d = r.rS; let z = r.rS; x.conseils.add (a, d, z))
      for _ in 1 .. r.rI: x.ivs.add r.rC
      x.cle = !$((if x.norme.startsWith("\1"): Hash(parseInt(x.norme[1 .. ^1])) else: hash(x.norme)) !& hash(x.base) !& hash(x.module))
      histo[x.cle] = x
  except IOError, OSError, IndexDefect, RangeDefect: return "historique.dat est illisible : l'historique repart de zéro"

# ---------------------------------------------------------------- lecture
proc poignee(cle: Hash): string = (var h = cast[uint64](cle); result = "\2\0\0\0"; (for k in countdown(7, 0): result.add chr(int((h shr (8 * k)) and 255))))
proc deLaBase(s: Sess, x: Suivi): bool = s.aServeur("VIEW SERVER STATE") or (let d = findDb(x.base); d != nil and s.aBase("VIEW DATABASE STATE", d))
proc vuesHisto(s: Sess, nm: string): Rel =
  ## sys.dm_exec_query_stats et les vues du Magasin des requêtes (sys.query_store_…)
  let db = s.db
  proc dt(t: int64): Value = dtv(roundDatetime(t))
  case nm
  of "dm_exec_query_stats":
    s.exigeServeur("VIEW SERVER STATE")
    result = mkRel("sql_handle v;statement_start_offset i;statement_end_offset i;plan_generation_num B;plan_handle v;creation_time d;last_execution_time d;execution_count B;total_worker_time B;last_worker_time B;min_worker_time B;max_worker_time B;total_physical_reads B;last_physical_reads B;total_logical_reads B;last_logical_reads B;max_logical_reads B;total_elapsed_time B;last_elapsed_time B;min_elapsed_time B;max_elapsed_time B;query_hash v;query_plan_hash v;total_rows B;last_rows B;max_rows B;total_wait_time B;database_name")
    withLock vHisto:
      for x in histo.values:
        let c = x.mem
        if c.n == 0: continue
        let h = poignee(x.cle)
        result.rows.add @[binv(h), iv(0), iv(-1), iv(1), binv(h), dt(c.premiere), dt(c.derniere), iv(c.n), iv(c.cpu), iv(c.cpuDern), iv(c.mini), iv(c.maxi), iv(c.phys), iv(c.physDern), iv(c.lues), iv(c.luesDern), iv(c.luesMax),
          iv(c.us), iv(c.dern), iv(c.mini), iv(c.maxi), binv(h[4 .. ^1]), binv(h[4 .. ^1]), iv(c.rendues), iv(c.rendDern), iv(c.rendMax), iv(c.attente), sv(x.base)]
  of "query_store_query_text":
    result = mkRel("query_text_id B;query_sql_text x;statement_sql_handle v;is_part_of_encrypted_module b;has_restricted_text b")
    withLock vHisto: (for x in histo.values: (if ciEq(x.base, db.name): result.rows.add @[iv(x.id), sv(x.texte), binv(poignee(x.cle)), bv(false), bv(false)]))
  of "query_store_query":
    result = mkRel("query_id B;query_text_id B;context_settings_id B;object_id B;query_hash v;is_internal_query b;initial_compile_start_time d;last_execution_time d;count_compiles B")
    withLock vHisto:
      for x in histo.values:
        if not ciEq(x.base, db.name): continue
        let t = x.total
        let o = (if x.module == "": nil else: db.objs.getOrDefault(lc(x.module)))
        result.rows.add @[iv(x.id), iv(x.id), iv(1), iv(if o == nil: 0 else: o.id), binv(poignee(x.cle)[4 .. ^1]), bv(false), dt(t.premiere), dt(t.derniere), iv(1)]
  of "query_store_plan":
    result = mkRel("plan_id B;query_id B;query_plan_hash v;is_forced_plan b;query_plan x?;last_execution_time d;count_compiles B")
    withLock vHisto:
      for x in histo.values: (if ciEq(x.base, db.name): result.rows.add @[iv(x.id), iv(x.id), binv(poignee(x.cle)[4 .. ^1]), bv(false), sN(x.arbre), dt(x.total.derniere), iv(1)])
  of "query_store_runtime_stats":
    result = mkRel("runtime_stats_id B;plan_id B;runtime_stats_interval_id B;execution_type t;execution_type_desc;first_execution_time d;last_execution_time d;count_executions B;avg_duration f;last_duration B;min_duration B;max_duration B;avg_cpu_time f;avg_logical_io_reads f;last_logical_io_reads B;max_logical_io_reads B;avg_physical_io_reads f;avg_rowcount f;last_rowcount B;max_rowcount B;avg_query_wait_time f")
    for j, c in result.cols: (if c.name.startsWith("avg_"): result.cols[j].typ = ty(tFloat))
    var k = 0
    withLock vHisto:
      for x in histo.values:
        if not ciEq(x.base, db.name): continue
        for c in x.ivs:
          inc k
          let n = max(1, c.n).float
          result.rows.add @[iv(k), iv(x.id), iv(c.debut div Heure), iv(0), sv("Regular"), dt(c.premiere), dt(c.derniere), iv(c.n), fv(c.us.float / n), iv(c.dern), iv(c.mini), iv(c.maxi), fv((c.us - c.attente).float / n), fv(c.lues.float / n), iv(c.luesDern), iv(c.luesMax),
            fv(c.phys.float / n), fv(c.rendues.float / n), iv(c.rendDern), iv(c.rendMax), fv(c.attente.float / n)]
  of "query_store_runtime_stats_interval":
    result = mkRel("runtime_stats_interval_id B;start_time d;end_time d")
    var vus: HashSet[int64]
    withLock vHisto: (for x in histo.values: (if ciEq(x.base, db.name): (for c in x.ivs: vus.incl c.debut)))
    for d in vus: result.rows.add @[iv(d div Heure), dt(d), dt(d + Heure)]
  of "database_query_store_options":
    result = mkRel("desired_state s;desired_state_desc;actual_state s;actual_state_desc;readonly_reason i;current_storage_size_mb B;flush_interval_seconds B;interval_length_minutes B;max_storage_size_mb B;stale_query_threshold_days B;query_capture_mode_desc;query_capture_mode s;size_based_cleanup_mode s;size_based_cleanup_mode_desc;max_plans_per_query B;wait_stats_capture_mode s;wait_stats_capture_mode_desc")
    let on = srv.cfg.histoMax > 0
    let t = (try: getFileSize(cheminHisto()) except OSError, IOError: 0'i64)
    result.rows.add @[iv(if on: 2 else: 0), sv(if on: "READ_WRITE" else: "OFF"), iv(if on: 2 else: 0), sv(if on: "READ_WRITE" else: "OFF"), iv(0), iv(t div 1048576), iv(60), iv(60), iv(1000), iv(srv.cfg.histoJours), sv("ALL"), iv(1), iv(1), sv("AUTO"), iv(200), iv(0), sv("OFF")]
  else: return nil
proc texteDe(s: Sess, h: Value): Rel =
  ## sys.dm_exec_sql_text(@handle)
  result = mkRel("dbid s?;objectid i?;number s?;encrypted b;text x?")
  if s.dry > 0 or h.isNull or h.kind != vBin: return
  s.exigeServeur("VIEW SERVER STATE")
  withLock vHisto:
    for x in histo.values:
      if poignee(x.cle) != h.s[]: continue
      let d = findDb(x.base)
      let o = (if d == nil or x.module == "": nil else: d.objs.getOrDefault(lc(x.module)))
      result.rows.add @[(if d == nil: Null else: iv(d.id)), (if o == nil: Null else: iv(o.id)), Null, bv(false), sv(x.texte)]
      break
proc viderHisto(base: string, tout: bool) =
  ## tout : l'historique d'une base (ou de toutes) est effacé ; sinon seuls les compteurs depuis le démarrage repartent de zéro
  withLock vHisto:
    var l: seq[Hash]
    for k, x in histo:
      if base != "" and not ciEq(x.base, base): continue
      if tout: l.add k else: x.mem = Cumul()
    for k in l: histo.del k
    inc histoChange
proc histoRel(s: Sess, tri, base: string, nb, jours, id: int): Rel =
  ## sp_atlas_historique : les requêtes les plus coûteuses, avec ce qu'il y a à en faire
  result = mkRel("Id i;Base;Module n?;Ligne i;Executions B;Erreurs B;DureeTotaleMs f;PartDuree f;DureeMoyenneMs f;DureeMaxMs f;Evolution f?;LignesLuesMoy B;LignesRenduesMoy B;PagesDisque B;AttenteMs f;Derniere d;Constat x?;Script x?;Requete x")
  for n in ["DureeTotaleMs", "PartDuree", "DureeMoyenneMs", "DureeMaxMs", "Evolution", "AttenteMs"]: (for c in result.cols.mitems: (if c.name == n: c.typ = ty(tDec, 0, 18, (if n in ["PartDuree", "Evolution"]: 2 else: 3))))
  type L = tuple[cle: float, x: Suivi, c: Cumul, ev: float]
  var l: seq[L]
  var tout = 0.0
  let maintenant = nowTicks()
  let depuis = (if jours > 0: maintenant - jours * TicksDay else: 0'i64)
  let voit = s.aServeur("VIEW SERVER STATE")
  withLock vHisto:
    for x in histo.values:
      if id > 0 and x.id != id or base != "" and not ciEq(x.base, base): continue
      if not voit and not (let d = findDb(x.base); d != nil and s.aBase("VIEW DATABASE STATE", d)): continue
      let c = x.total(depuis)
      if c.n == 0: continue
      # évolution : durée moyenne des dernières 24 heures d'activité, rapportée à celle d'avant
      var (av, ap) = (Cumul(), Cumul())
      for v in x.ivs: (if v.debut > c.derniere - TicksDay: ap.fusionne v else: av.fusionne v)
      let ev = (if av.n >= 5 and ap.n >= 5 and av.us > 0: (ap.us.float / ap.n.float) / (av.us.float / av.n.float) else: 0.0)
      tout += c.us.float
      let n = c.n.float
      let cle = (case tri
        of "", "duree", "durée": c.us.float
        of "moyenne": c.us.float / n
        of "lectures": c.lues.float
        of "executions", "exécutions": n
        of "attente": c.attente.float
        of "disque": c.phys.float
        of "evolution", "évolution", "regression": ev
        of "recentes", "récentes": c.derniere.float
        of "erreurs": c.erreurs.float
        else: raise err(50000, "sp_atlas_historique : @tri vaut duree, moyenne, lectures, executions, attente, disque, evolution, recentes ou erreurs."))
      let y = Suivi(); y[] = x[]
      l.add (cle, y, c, ev)
  l.sort(proc(a, b: L): int = cmp(b.cle, a.cle))
  proc d(x: float, sc = 3): Value = convertTo(fv(x), ty(tFloat), ty(tDec, 0, 18, sc))
  for i in 0 ..< min(l.len, nb):
    let (_, x, c, ev) = l[i]
    let (lm, rm) = (c.lues div c.n, c.rendues div c.n)
    var cons: seq[string]
    var script = ""
    for (t, k, z) in x.conseils: (cons.add t & " : " & k; (if z != "": script.add z & "\n"))
    if ev >= 2: cons.add "Ralentissement : " & formatFloat(ev, ffDecimal, 1) & " fois plus lente qu'avant."
    if cons.len == 0 and lm > 10_000 and lm > 100 * max(1, rm): cons.add "Lit " & $lm & " lignes pour en rendre " & $rm & " : un index sur les colonnes filtrées est à étudier."
    if c.attente * 2 > c.us and c.attente > 100_000: cons.add "Passe plus de la moitié de son temps à attendre un verrou."
    if c.n >= 1000 and c.us div c.n < 2000 and lm <= 10 and x.module == "": cons.add "Exécutée très souvent pour peu de lignes : une seule requête sur l'ensemble ferait mieux."
    result.rows.add @[iv(x.id), sv(x.base), sN(x.module), iv(x.ligne), iv(c.n), iv(c.erreurs), d(c.us.float / 1000), d(if tout > 0: c.us.float * 100 / tout else: 0, 2), d(c.us.float / 1000 / c.n.float), d(c.maxi.float / 1000), (if ev == 0: Null else: d(ev, 2)),
      iv(lm), iv(rm), iv(c.phys), d(c.attente.float / 1000), dtv(roundDatetime(c.derniere)), sN(cons.join("\n")), sN(script.strip), sv(x.texte)]
proc histoDetail(s: Sess, id: int): seq[Rel] =
  ## une requête : son évolution dans le temps, puis l'arbre des volumes de sa dernière analyse
  let a = mkRel("Debut d;Executions B;Erreurs B;DureeMoyenneMs f;DureeMaxMs f;LignesLuesMoy B;LignesRenduesMoy B;PagesDisque B;AttenteMs f")
  for c in a.cols.mitems: (if c.name in ["DureeMoyenneMs", "DureeMaxMs", "AttenteMs"]: c.typ = ty(tDec, 0, 18, 3))
  let b = mkRel("Arbre x")
  proc d(x: float): Value = convertTo(fv(x), ty(tFloat), ty(tDec, 0, 18, 3))
  withLock vHisto:
    for x in histo.values:
      if x.id != id: continue
      for c in x.ivs: a.rows.add @[dtv(roundDatetime(c.debut)), iv(c.n), iv(c.erreurs), d(c.us.float / 1000 / c.n.float), d(c.maxi.float / 1000), iv(c.lues div c.n), iv(c.rendues div c.n), iv(c.phys), d(c.attente.float / 1000)]
      for y in x.arbre.strip(leading = false).splitLines: (if y != "": b.rows.add @[sv(y)])
  @[a, b]
