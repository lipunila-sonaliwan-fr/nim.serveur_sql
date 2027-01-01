# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- suites de sauvegardes : différentielles, journal, retour à un instant ----
# Le journal du serveur est commun à toutes les bases, et disparaît d'ordinaire à chaque point de contrôle. Quand une base est en
# récupération complète et qu'une première sauvegarde complète existe, les journaux restent jusqu'à BACKUP LOG.
#  - BACKUP LOG relit ces journaux, garde les transactions validées de la base, et les range dans journal.parquet, une ligne chacune.
#  - BACKUP … WITH DIFFERENTIAL n'écrit que les groupes de 4 096 lignes dont l'empreinte a changé depuis la sauvegarde complète.
#  - RESTORE … WITH NORECOVERY garde la base fermée. Ses lignes y ont exactement la place qu'elles avaient dans la base sauvegardée,
#    trous compris : le journal les désigne par leur numéro.
const
  Positions = "positions.parquet"      ## nombre de lignes et trous de chaque table
  Groupes = "groupes.parquet"          ## différentielle : groupes écrits
  JournalPq = "journal.parquet"
proc controler(d: string, f: FicheTable, strict: bool): PqLu
proc attendreCalme(s: Sess)
type Suite = ref object
  ## où en est une base en cours de restauration ; gardé dans Db.restaure
  chaine, guid: string            ## suite des journaux ; sauvegarde complète d'où elle part
  lsn, lsnBase, instant: int64    ## appliqué jusqu'ici ; place de la sauvegarde complète ; heure de la dernière transaction
  ids: Table[int, int]
proc ecrire(x: Suite): string =
  result.wS x.chaine; result.wS x.guid; result.wI x.lsn; result.wI x.lsnBase; result.wI x.instant; result.wI x.ids.len
  for a, b in x.ids: (result.wI a; result.wI b)
proc lireSuite(d: Db): Suite =
  if d.restaure == "!": raise err(3456, "La restauration de la base '" & d.name & "' s'est arrêtée au milieu d'un journal. Reprenez depuis la sauvegarde complète, WITH REPLACE.")
  var r = Rd(s: d.restaure)
  result = Suite(chaine: r.rS, guid: r.rS, lsn: r.rI, lsnBase: r.rI, instant: r.rI)
  for _ in 1 .. r.rI: (let a = r.rI.int; result.ids[a] = r.rI.int; srv.nextId = max(srv.nextId, result.ids[a]))      # un numéro déjà promis ne sert à personne d'autre
proc guidNeuf(): string =
  var b = newString(16)
  for c in b.mitems: c = chr(rand(255))
  for i, c in md5(b & $nowUtcTicks() & $srv.lastTx): (if i < 16: result.add toHex(c.ord, 2); (if i in [3, 5, 7, 9]: result.add '-'))
proc lsnTexte(l: int64): string = (if l == 0: "0" else: $l.genDe & align($(l and (1'i64 shl 36 - 1)), 15, '0'))
proc cheminEmpreintes(guid: string): string = srv.cfg.dir / ("empreintes-" & guid & ".bin")

# ---------------------------------------------------------------- historique, pour msdb
proc fichierHisto(): string = srv.cfg.dir / "sauvegardes.tsv"
var vSuiv: Lock
initLock vSuiv
proc noterHisto(champs: varargs[string]) =
  if srv.cfg.dir == "": return
  acquire vSuiv
  try:
    let f = open(fichierHisto(), fmAppend)
    f.write champs.mapIt(it.multiReplace(("\t", " "), ("\n", " "), ("\r", " "))).join("\t") & "\n"
    f.close
  except IOError, OSError: discard
  finally: release vSuiv
proc historiqueSauves(genre: string): Rel =
  ## msdb.dbo.backupset, backupmediafamily, backupmediaset, restorehistory
  result = (case genre
    of "backupset": mkRel("backup_set_id i;backup_set_uuid g;media_set_id i;position i?;name n128?;description n255?;user_name n128?;first_lsn N?;last_lsn N?;checkpoint_lsn N?;database_backup_lsn N?;database_creation_date d?;backup_start_date d?;backup_finish_date d?;type a1?;backup_size M?;compressed_backup_size M?;database_name n128?;server_name n128?;machine_name n128?;recovery_model n60;is_copy_only b;differential_base_guid g?;has_backup_checksums b;compatibility_level t?")
    of "backupmediafamily": mkRel("media_set_id i;family_sequence_number t;physical_device_name n260?;device_type t?;mirror t")
    of "backupmediaset": mkRel("media_set_id i;media_family_count t?;is_compressed b?")
    else: mkRel("restore_history_id i;restore_date d?;destination_database_name n128?;user_name n128?;backup_set_id i;restore_type a1?;replace b?;recovery b?;stop_at d?"))
  if srv.cfg.dir == "" or not fileExists(fichierHisto()): return
  var uid: Table[string, int]
  var n, k = 0
  proc g(x: string): Value = (if x.len == 36: binv(guidPq(x)) else: Null)
  proc num(x: string): Value = dv(try: parseDec(x) except CatchableError: parseDec("0"))
  proc dt(x: string): Value = dtv(try: parseBiggestInt(x) except ValueError: 0'i64)
  acquire vSuiv
  let texte = (try: readFile(fichierHisto()) except IOError: "")
  release vSuiv
  for l in texte.splitLines:
    let c = l.split('\t')
    if c.len >= 18 and c[0] == "S":
      # S guid base genre debut fin taille chemin nom desc compte lsn1 lsn2 copie modele guidBase creation compat
      inc n; uid[c[1]] = n
      case genre
      of "backupset":
        result.rows.add @[iv(n), g(c[1]), iv(n), iv(1), (if c[8] == "": Null else: sv(c[8])), (if c[9] == "": Null else: sv(c[9])), sv(c[10]), num(c[11]), num(c[12]), num(c[12]), num(c[11]), dt(c[16]), dt(c[4]), dt(c[5]), sv(c[3]),
          num(c[6]), num(c[6]), sv(c[2]), sv(srv.cfg.serverName), sv(srv.cfg.serverName), sv(c[14]), bv(c[13] == "1"), g(c[15]), bv(true), iv(try: parseInt(c[17]) except ValueError: 150)]
      of "backupmediafamily": result.rows.add @[iv(n), iv(1), sv(c[7]), iv(2), iv(0)]
      of "backupmediaset": result.rows.add @[iv(n), iv(1), bv(true)]
      else: discard
    elif c.len >= 9 and c[0] == "R" and genre == "restorehistory":
      # R guid base genre date compte remplace ouverte arret
      inc k
      result.rows.add @[iv(k), dt(c[4]), sv(c[2]), sv(c[5]), iv(uid.getOrDefault(c[1])), sv(c[3]), bv(c[6] == "1"), bv(c[7] == "1"), (if c[8] == "": Null else: dt(c[8]))]

# ---------------------------------------------------------------- positions et empreintes
proc petitPq(chemin: string, noms: seq[tuple[n: string, entier: bool]], remplir: proc(ls: var seq[Lot])): int64 {.discardable.} =
  ## un fichier d'annexe, en un groupe de lignes
  var cols: seq[PqCol]
  for x in noms: cols.add (if x.entier: PqCol(name: x.n, t: pI64) else: PqCol(name: x.n, t: pBytes, l: lString))
  var ls = newSeq[Lot](cols.len)
  remplir(ls)
  let p = creer(chemin, cols, auteurPq())
  try:
    var bs: seq[Bloc]
    for i, c in cols: bs.add encoder(c, ls[i], true)
    if ls[0].n > 0: p.ajouter(ls[0].n, bs)
    result = p.terminer(proc(f: File) = sync(f, srv.cfg.fsync)).taille
  finally: p.abandonner
proc sommeFichier(f: string): string = toHex(crc32(readFile(f)).int64, 8)
proc ecrirePositions(chemin: string, ts: seq[tuple[nom: string, t: Tbl]]) =
  petitPq(chemin, @[("objet", false), ("lignes", true), ("trou", true), ("nombre", true)], proc(ls: var seq[Lot]) =
    for (nom, t) in ts:
      let n = t.alive.len
      var seul = true
      var r = 0
      while r < n:
        if t.alive[r]: (inc r; continue)
        let a = r
        while r < n and not t.alive[r]: inc r
        ls[0].ajouterVal(nom); ls[1].ajouterVal(n); ls[2].ajouterVal(a); ls[3].ajouterVal(r - a)
        seul = false
      if seul: (ls[0].ajouterVal(nom); ls[1].ajouterVal(n); ls[2].ajouterVal(0); ls[3].ajouterVal(0)))
type Place = object
  n: int                                        ## lignes physiques, trous compris
  trous: seq[tuple[a, n: int]]
proc lireAnnexe(d, nom, somme: string, f: proc(ls: seq[Lot], i: int)) =
  if somme == "" or not fileExists(d / nom): raise newException(PqErr, "le fichier " & nom & " manque")
  if sommeFichier(d / nom) != somme: raise newException(PqErr, "somme de contrôle de " & nom & " fausse")
  let p = ouvrir(d / nom)
  for g in 0 ..< p.nbGroupes:
    var ls: seq[Lot]
    for c in 0 ..< p.cols.len: ls.add p.lireColonne(g, c)
    for i in 0 ..< ls[0].n: f(ls, i)
proc lirePositions(d, somme: string): Table[string, Place] =
  var r: Table[string, Place]
  let pr = addr r
  lireAnnexe(d, Positions, somme, proc(ls: seq[Lot], i: int) =
    var p = pr[].getOrDefault(ls[0].strs[i][])
    p.n = ls[1].ints[i].int
    if ls[3].ints[i] > 0: p.trous.add (ls[2].ints[i].int, ls[3].ints[i].int)
    pr[][ls[0].strs[i][]] = p)
  r
proc empreintes(s: Sess, t: Tbl): seq[int64] =
  ## une empreinte par groupe de lignes, sur ce qui est ou serait écrit sur le disque ; la première est celle des colonnes
  var sig = ""
  for c in t.cols: sig.add c.name & " " & c.typ.typeName & "\x1f"
  proc e(x: string): int64 = (crc32(x).int64 shl 32) or (hash(x).int64 and 0xffffffff)
  result = @[e(sig)]
  for g in 0 ..< (t.alive.len + SegRows - 1) div SegRows:
    var b = ""
    for w in g * (SegRows div 64) ..< min(t.alive.w.len, (g + 1) * (SegRows div 64)): b.add toHex(cast[int64](t.alive.w[w]))
    for c in t.data:
      let q = c.ch[g]
      if q.inMain and not q.dirty: b.wI e(pool.main.readAt(q.loc))
      else:
        let garde = q.pinned
        q.pinned = true
        if not q.loaded: discard c.get(g shl SegBits)
        b.wI e(q.encode)
        q.pinned = garde
    result.add e(b)
    if (g and 63) == 63: s.ceQuiSuit
proc ecrireEmpreintes(guid: string, m: Table[int, seq[int64]]) =
  var b = "empreintes1"
  b.wI m.len
  for id, l in m: (b.wI id; b.wI l.len; (for x in l: b.wI x))
  let f = open(cheminEmpreintes(guid), fmWrite)
  try: (f.write b; f.write toHex(crc32(b).int64, 8); sync(f, srv.cfg.fsync)) finally: f.close
proc lireEmpreintes(guid: string): Table[int, seq[int64]] =
  let b = (try: readFile(cheminEmpreintes(guid)) except IOError: "")
  if b.len < 20 or not b.startsWith("empreintes1") or toHex(crc32(b[0 ..< ^8]).int64, 8) != b[^8 .. ^1]: raise err(3035, "Les empreintes de la dernière sauvegarde complète manquent : faites d'abord une nouvelle sauvegarde complète.")
  var r = Rd(s: b, i: 11)
  for _ in 1 .. r.rI:
    let id = r.rI.int
    var l = newSeq[int64](r.rI.int)
    for x in l.mitems: x = r.rI
    result[id] = l
proc nettoyerEmpreintes() =
  if srv.cfg.dir == "": return
  var gardes: HashSet[string]
  for d in srv.dbs.values: gardes.incl d.guidBase
  for f in walkFiles(srv.cfg.dir / "empreintes-*.bin"): (if f.extractFilename[11 .. ^5] notin gardes: (try: removeFile f except OSError: discard))

# ---------------------------------------------------------------- lecture du journal
proc sauterV(r: var Rd) =
  let b = r.s[r.i].ord; inc r.i
  if (b and 32) != 0: discard r.rI
  case Kind(b and 15)
  of vNull: discard
  of vInt, vDT: discard r.rI
  of vDto: (discard r.rI; discard r.rI)
  of vFloat: r.i += 8
  of vDec, vStr, vBin: (let n = r.rI.int; r.i += n)
type Tri = ref object
  base: string
  aQui: Table[int, string]                 ## table -> base
  relu: bool
  relire: proc(t: Tri)
proc trierOps(t: Tri, b: string, noter = false): string =
  ## les opérations de b qui touchent la base ; noter : retient seulement à qui sont les tables
  var r = Rd(s: b)
  while r.i < b.len:
    let a = r.i
    let k = r.s[r.i]; inc r.i
    var mien = false
    var tid = -1
    case k
    of 'B':
      let n = r.rS
      discard r.rI; discard r.rI; discard r.rI; discard r.rL
      let v = srv.versions
      r.rFlags Db()
      srv.versions = v
      mien = lc(n) == t.base
    of 'b': mien = lc(r.rS) == t.base
    of 'G', 'M': discard r.rS
    of 'H': discard r.rI
    of 'O':
      let (dn, o) = r.rObj
      if o.tbl != nil: t.aQui[o.tbl.id] = lc(dn)
      mien = lc(dn) == t.base
    of 'o': (let dn = r.rS; discard r.rS; mien = lc(dn) == t.base)
    of 'q':
      let dn = r.rS
      discard r.rS
      if (let i = r.rI.int; i notin t.aQui): t.aQui[i] = lc(dn)
      mien = lc(dn) == t.base
    of 'J':
      tid = r.rI.int; discard r.rI
      for _ in 1 .. r.rI: r.sauterV
    of 'X', 'N', 'n': (tid = r.rI.int; discard r.rI)
    of 'U':
      tid = r.rI.int; discard r.rI
      for _ in 1 .. r.rI: (discard r.rI; r.sauterV)
    of 'Z', 'Y': tid = r.rI.int
    else: raise newException(ValueError, "opération inconnue : " & $k)
    if noter: continue
    if tid >= 0:
      if tid notin t.aQui and not t.relu: (t.relu = true; t.relire(t))      # une table supprimée depuis : son nom vient plus loin
      mien = t.aQui.getOrDefault(tid) == t.base
    when defined(voir): (if not noter: stderr.writeLine t.base, " ", k, " tid ", tid, " ", t.aQui.getOrDefault(tid), " mien ", mien, " ligne ", (if tid >= 0 and k in {'J', 'X', 'U'}: (var z = Rd(s: b, i: a + 1); discard z.rI; $z.rI) else: ""))
    if mien: result.add r.s[a ..< r.i]
proc parcourirJournaux(s: Sess, de, a: int64, f: proc(lsn: int64, b: string), entete: proc(lsn: int64, instant: int64, marque: string)) =
  ## transactions validées entre deux places, dans l'ordre de leur validation. Une grosse transaction vient en plusieurs morceaux
  for gen in de.genDe .. a.genDe:
    let chemin = walPath(gen)
    if not fileExists(chemin): raise err(4214, "BACKUP LOG cannot be performed because there is no current database backup.")
    let fin = (if gen == a.genDe: a and (1'i64 shl 36 - 1) else: getFileSize(chemin))
    let g = open(chemin, fmRead)
    defer: g.close
    proc lis(off: int64, n: int): string =
      result = newString(n)
      g.setFilePos(off)
      result.setLen(if n == 0: 0 else: g.readBuffer(addr result[0], n))
    type Part = tuple[pos, len, off: int64]
    var txs: Table[int64, seq[Part]]
    var at = WalMagic.len.int64
    while at < fin:
      var h = Rd(s: lis(at, 24))
      var n = 0
      var somme = 0'i64
      try: (n = h.rI.int; somme = h.rI)
      except IndexDefect: break
      let d = at + h.i
      if n < 0 or d + n > fin: break
      let ici = lsn(gen, d + n)
      at = d + n
      if n == 0: continue
      let utile = ici > de
      let q = (if utile: lis(d, n) else: lis(d, min(n, 24)))
      if utile and (hash(q).int64 and 0xffffffff) != somme:
        if at < fin: raise err(3241, "Le journal " & chemin.extractFilename & " est abîmé : la suite des sauvegardes est rompue. Faites une sauvegarde complète.")
        break
      var r = Rd(s: q, i: 1)
      case q[0]
      of 'P':
        let x = r.rI
        let pos = r.rI
        txs.mgetOrPut(x, @[]).add (pos, int64(n - r.i), d + r.i)
      of 'T':
        let x = r.rI
        let pos = r.rI
        if x in txs:
          var l = txs[x]
          while l.len > 0 and l[^1].pos >= pos: l.setLen l.len - 1
          if l.len > 0: l[^1].len = min(l[^1].len, pos - l[^1].pos)
          txs[x] = l
      of 'V': discard
      of 'A': txs.del r.rI
      else:
        var x = -1'i64
        if q[0] == 'C': x = r.rI else: r.i = 0
        if utile:
          var instant = 0'i64
          var marque = ""
          if r.i < n and q[r.i] == 'H':
            inc r.i; instant = r.rI
            if r.i < n and q[r.i] == 'M': (inc r.i; marque = r.rS)
          entete(ici, instant, marque)
          if x >= 0: (for p in txs.getOrDefault(x): f(ici, lis(p.off, p.len.int)))
          f(ici, q[r.i ..< n])
        if x >= 0: txs.del x
      s.ceQuiSuit
proc placeCourante(): int64 =
  lsn(srv.walGen, atomicLoadN(addr srv.walSize, ATOMIC_RELAXED))

# ---------------------------------------------------------------- BACKUP LOG
proc exigePlace(but: string, remplace: bool) =
  if fileExists(but): raise err(3201, "Cannot open backup device '" & but & "': un fichier porte ce nom ; une sauvegarde est un dossier.")
  if dirExists(but):
    if not remplace: raise err(3201, "Le dossier '" & but & "' existe déjà. Choisissez un autre nom, ou ajoutez WITH INIT pour le remplacer.")
    if not fileExists(but / Catalogue): raise err(3201, "Le dossier '" & but & "' n'est pas une sauvegarde : il n'est pas remplacé.")
proc poserSauvegarde(s: Sess, tmp, but: string, remplace: bool) =
  exigePlace(but, remplace)
  if dirExists(but):
    let vieux = but & ".ancienne-" & $s.id
    effacerSauvegarde(vieux)
    moveDir(but, vieux)
    try: moveDir(tmp, but)
    except OSError as x: (moveDir(vieux, but); raise x)
    effacerSauvegarde(vieux)
  else: moveDir(tmp, but)
proc ecrireSomme(tmp: string) =
  let g = open(tmp / Controle, fmWrite)
  try: (g.write sommeFichier(tmp / Catalogue) & "\n"; sync(g, srv.cfg.fsync))
  finally: g.close
proc noterDb(s: Sess, d: Db) =
  ## l'état des sauvegardes d'une base, dans le journal
  var b = ""
  b.add 'B'; b.wS d.name; b.wI d.id; b.wI d.created; b.wI d.compat; b.wL d.schemas; b.wFlags d
  writeWal(b)
proc doBackupLog(s: Sess, st: Stmt, d: Db) =
  if d.modele == 0: raise err(4208, "The statement BACKUP LOG is not allowed while the recovery model is SIMPLE. Use BACKUP DATABASE or change the recovery model using ALTER DATABASE.")
  if srv.wal == nil: raise err(3013, "Le serveur n'écrit pas sur le disque : il n'y a pas de journal à sauvegarder.")
  for k in ["NORECOVERY", "STANDBY"]: (if st.aOption(k): raise err(3013, "BACKUP LOG … WITH " & k & " n'est pas pris en charge."))
  let but = s.cheminSauve(st)
  let remplace = st.aOption("INIT") or st.aOption("FORMAT")
  let copie = st.aOption("COPY_ONLY")
  exigePlace(but, remplace)
  let t0 = getMonoTime()
  let debut = nowTicks()
  var de, a: int64
  let tri = Tri(base: lc(d.name))
  exclusif:
    if d.chaine == "": raise err(4214, "BACKUP LOG cannot be performed because there is no current database backup.")
    if d.enSauve: raise err(3023, "Backup, file manipulation operations (such as ALTER DATABASE ADD FILE) and encryption changes on a database must be serialized. Reissue the statement after the current backup or file manipulation operation is completed.")
    d.enSauve = true
    atomicInc srv.activeTx                 # ni point de contrôle ni effacement d'un journal pendant la lecture
    de = d.lsnLog; a = placeCourante()
    for x in srv.dbs.values: (for o in x.objs.values: (if o.tbl != nil: tri.aQui[o.tbl.id] = lc(x.name)))
  let chaine = d.chaine
  let tmp = but & ".en-cours-" & $s.id
  var ok = false
  var nb, taille = 0'i64
  let guid = guidNeuf()
  try:
    walSync(a and (1'i64 shl 36 - 1))
    if mode == mExclusif and s.enInstr <= 1: (besoins = default(Besoins); descendre())
    enParquet:
      effacerSauvegarde(tmp)
      createDir(tmp)
      tri.relire = proc(t: Tri) =
        s.parcourirJournaux(de, a, proc(l: int64, b: string) = discard t.trierOps(b, true), proc(l, i: int64, m: string) = discard)
      let cols = @[PqCol(name: "lsn", t: pI64), PqCol(name: "instant", t: pBytes, l: lString), PqCol(name: "ticks", t: pI64), PqCol(name: "marque", t: pBytes, l: lString, opt: true), PqCol(name: "operations", t: pBytes)]
      let p = creer(tmp / JournalPq, cols, auteurPq())
      var z: tuple[taille: int64, crc: uint32]
      var i1, i2 = 0'i64
      var lignes = 0'i64
      try:
        var ls = newSeq[Lot](cols.len)
        var gros = 0
        proc vider() =
          if ls[0].n == 0: return
          var bs: seq[Bloc]
          for i, c in cols: bs.add encoder(c, ls[i], true)
          p.ajouter(ls[0].n, bs)
          lignes += ls[0].n
          ls = newSeq[Lot](cols.len); gros = 0
        var inst = 0'i64
        var marq = ""
        var dernier = 0'i64
        s.parcourirJournaux(de, a, proc(l: int64, b: string) =
          let o = tri.trierOps(b)
          if o == "" and marq == "": return
          if l != dernier: (inc nb; dernier = l)
          ls[0].ajouterVal(l); ls[1].ajouterVal(isoLocal(inst)); ls[2].ajouterVal(inst); ls[3].ajouterVal(marq, marq == ""); ls[4].ajouterVal(o)
          marq = ""
          gros += o.len + 40
          if gros > 4_000_000: vider(),
          proc(l, i: int64, m: string) =
            inst = max(inst, i); marq = m
            if i > 0: (if i1 == 0: i1 = i); i2 = max(i2, i))
        vider()
        z = p.terminer(proc(f: File) = sync(f, srv.cfg.fsync))
      finally: p.abandonner
      # catalogue : la base seule
      let cc = colsCatalogue()
      var ls = newSeq[Lot](cc.len)
      var rb = "B"
      rb.wS d.name; rb.wI d.id; rb.wI d.created; rb.wI d.compat; rb.wL d.schemas; rb.wFlags d
      ls[0].ajouterVal(""); ls[1].ajouterVal(JournalPq); ls[2].ajouterVal("LOG"); ls[3].ajouterVal(lignes); ls[4].ajouterVal(z.taille); ls[5].ajouterVal(z.crc.int64); ls[6].ajouterVal(JournalPq); ls[7].ajouterVal("", true); ls[8].ajouterVal("")
      ls[0].ajouterVal(""); ls[1].ajouterVal(d.name); ls[2].ajouterVal("DATABASE")
      for i in 3 .. 5: ls[i].ajouterVal(0, true)
      ls[6].ajouterVal("", true); ls[7].ajouterVal("", true); ls[8].ajouterVal(rb)
      let q = creer(tmp / Catalogue, cc, auteurPq())
      try:
        q.kv = @[("sonaliwan.sauvegarde", "2"), ("sonaliwan.genre", "L"), ("sonaliwan.catalogue", CatalogueSauve), ("sonaliwan.base", d.name), ("sonaliwan.nom", s.optionSauve(st, "NAME")), ("sonaliwan.description", s.optionSauve(st, "DESCRIPTION")),
          ("sonaliwan.debut", isoLocal(debut)), ("sonaliwan.fin", isoLocal(nowTicks())), ("sonaliwan.compat", $d.compat), ("sonaliwan.octets", $z.taille), ("sonaliwan.version", VersionProgramme),
          ("sonaliwan.id", guid), ("sonaliwan.chaine", chaine), ("sonaliwan.lsn1", $de), ("sonaliwan.lsn", $a), ("sonaliwan.modele", $d.modele), ("sonaliwan.instant1", $i1), ("sonaliwan.instant", $i2), ("sonaliwan.copie", $ord(copie)), ("sonaliwan.transactions", $nb)]
        var bs: seq[Bloc]
        for i, c in cc: bs.add encoder(c, ls[i], true)
        q.ajouter(ls[0].n, bs)
        taille = z.taille + q.terminer(proc(f: File) = sync(f, srv.cfg.fsync)).taille
      finally: q.abandonner
      ecrireSomme(tmp)
      s.poserSauvegarde(tmp, but, remplace)
      ok = true
  finally:
    if mode == mPartage: monter()
    d.enSauve = false
    if ok and not copie and d.chaine == chaine:
      d.lsnLog = a
      try: s.noterDb(d) except SqlErr: discard
      purgerJournaux()
    atomicDec srv.activeTx
    if not ok: (try: effacerSauvegarde(tmp) except CatchableError: discard)
  noterHisto("S", guid, d.name, "L", $debut, $nowTicks(), $taille, but, s.optionSauve(st, "NAME"), s.optionSauve(st, "DESCRIPTION"), s.ident.login, lsnTexte(de), lsnTexte(a), $ord(copie), ["SIMPLE", "FULL", "BULK_LOGGED"][d.modele], "", $d.created, $d.compat)
  let ms = max(1, int((getMonoTime() - t0).inMilliseconds))
  s.sink.info(3014, 1, 0, "BACKUP LOG successfully processed " & $nb & " transactions in " & formatFloat(ms / 1000, ffDecimal, 3) & " seconds (" & formatFloat(taille.float / 1048576, ffDecimal, 1) & " MB written to '" & but & "').", st.line, "")
  s.sink.done(-1, 0)
proc changerModele(s: Sess, d: Db, m: int) =
  ## ALTER DATABASE … SET RECOVERY
  if m == d.modele: return
  if m == 0: (d.chaine = ""; d.lsnLog = 0)               # la suite est rompue : il faudra une sauvegarde complète pour en commencer une
  d.modele = m
  majGarde()
proc attenteJournal(d: Db): tuple[k: int, t: string] =
  ## sys.databases.log_reuse_wait
  if d.chaine != "" and d.lsnLog.genDe < srv.walGen: (2, "LOG_BACKUP") elif srv.activeTx > 0: (4, "ACTIVE_TRANSACTION") else: (0, "NOTHING")
proc octetsJournal(): int64 =
  if srv.cfg.dir == "": return
  for f in walkFiles(srv.cfg.dir / "journal-*.wal"): result += (try: getFileSize(f) except OSError: 0)
proc etatBase(d: Db): tuple[k: int, t: string] =
  if d.restaure == "": (0, "ONLINE") elif d.restaure == "!": (4, "SUSPECT") else: (1, "RESTORING")

# ---------------------------------------------------------------- RESTORE
proc convertirPerms(d: Db, num: proc(i: int): int) =
  for i in countdown(d.secu.perms.high, 0):
    if d.secu.perms[i].cls == 'O':
      let n = num(d.secu.perms[i].maj)
      if n > 0: d.secu.perms[i].maj = n else: d.secu.perms.delete i
proc etendre(s: Sess, t: Tbl, p: Place) =
  ## rend à chaque ligne la place qu'elle avait : les trous reviennent
  if p.trous.len == 0:
    if p.n != t.alive.len: raise newException(PqErr, "les positions ne correspondent pas aux lignes")
    return
  let vieux = t.data
  let nb = t.alive.len
  t.initData
  let po = addr p
  let c0 = newCtx(s)
  discard s.repartirLignes(c0, s.degre(p.n), t.cols.len, proc(w: Ouvrier, m, a, b: int) =
    for i in a ..< b:
      var k, r = 0
      for (x, n) in po[].trous & @[(po[].n, 0)]:
        while r < x:
          if k >= nb: raise newException(PqErr, "les positions ne correspondent pas aux lignes")
          t.data[i].add vieux[i].get(k); inc k; inc r
        for _ in 1 .. n: (t.data[i].add Null; inc r)
      if k != nb: raise newException(PqErr, "les positions ne correspondent pas aux lignes"), sansRetour = true)
  var r = 0
  for (x, n) in p.trous & @[(p.n, 0)]:
    while r < x: (t.alive.add true; inc r)
    for _ in 1 .. n: (t.alive.add false; inc r)
  t.live = nb
proc terminerRestauration(s: Sess, b: Db) =
  ## la base s'ouvre : index bâtis, plus de journal à appliquer
  for o in b.objs.values:
    if o.k == oTable: (for x in o.tbl.ixs: (if not x.disabled and not x.built and o.tbl.onTree(x): (o.tbl.build(x); s.ceQuiSuit)))
  b.restaure = ""; b.chaine = ""; b.lsnLog = 0; b.lsnBase = 0; b.guidBase = ""
proc arretVoulu(s: Sess, st: Stmt): tuple[instant: int64, marque: string, avant: bool] =
  if st.aOption("STOPAT"):
    let x = s.optionSauve(st, "STOPAT")
    var off = 0
    try: result.instant = parseDT(x, off)
    except SqlErr, ValueError: result.instant = 0
    if result.instant <= 0: raise err(3034, "La date de STOPAT est illisible : " & x & ".")
  for (k, av) in [("STOPATMARK", false), ("STOPBEFOREMARK", true)]: (if st.aOption(k): (result.marque = s.optionSauve(st, k); result.avant = av))
  if result.marque.startsWith("lsn:"): raise err(3013, "STOPATMARK = 'lsn:…' n'est pas pris en charge : nommez la transaction par BEGIN TRANSACTION … WITH MARK, ou donnez une heure par STOPAT.")
proc baseEnCours(s: Sess, nom: string, quoi: string): Db =
  result = findDb(nom)
  if result == nil: raise err(3118, "The database \"" & nom & "\" does not exist. RESTORE can only create a database when restoring either a full backup or a file backup of the primary file.")
  if result.restaure == "": raise err(3117, "The " & quoi & " cannot be restored because no files are ready to rollforward.")
proc restaurerJournal(s: Sess, st: Stmt, d: string, e: Entete, ouvrir1: bool) =
  let t0 = getMonoTime()
  let nom = s.nomBase(st)
  let arret = s.arretVoulu(st)
  if e.genre != "L": raise err(3143, "The data set on device '" & d & "' is not a log backup set.")
  let ps = controler(d, e.fiches[0], true)
  for g in 0 ..< ps.nbGroupes: (for c in 0 ..< ps.cols.len: (discard ps.lireColonne(g, c)); s.ceQuiSuit)       # tout se relit avant de toucher à la base
  var nb = 0
  var atteint = false
  var b: Db
  exclusif:
    b = s.baseEnCours(nom, "log or differential backup")
    let x = b.lireSuite
    if x.chaine == "" or x.chaine != e.chaine: raise err(4330, "This backup set cannot be applied because it is on a recovery path that is inconsistent with the database. The recovery path is the sequence of data and log backups that have brought the database to a particular recovery point. Find a compatible backup set to restore, or restore the rest of the database to match a recovery point within this backup set, which will restore the database to a different point in time.")
    if e.lsn1 > x.lsn: raise err(4305, "The log in this backup set begins at LSN " & lsnTexte(e.lsn1) & ", which is too recent to apply to the database. An earlier log backup that includes LSN " & lsnTexte(x.lsn) & " can be restored.")
    if e.lsn < x.lsn: raise err(4326, "The log in this backup set terminates at LSN " & lsnTexte(e.lsn) & ", which is too early to apply to the database. A more recent log backup that includes LSN " & lsnTexte(x.lsn) & " can be restored.")
    if arret.instant > 0 and x.instant > arret.instant: raise err(4338, "The STOPAT clause specifies a point too early to allow this backup set to be restored. Choose a different stop point or use RESTORE DATABASE WITH RECOVERY to recover at the current point.")
    atomicInc srv.activeTx
    var enCours = true
    let avant = b.restaure
    b.restaure = "!"
    var touche = false
    try:
      let cible = Cible(d: b, ids: x.ids)
      cible.perms = proc(q: Db) = q.convertirPerms(proc(i: int): int = cible.numero(i))
      var byId, inv: Table[int, Tbl]
      for o in b.objs.values: (if o.tbl != nil: inv[o.tbl.id] = o.tbl)
      for a, n in x.ids: (if a < 0 and n in inv: byId[-a] = inv[n])
      block tout:
        for g in 0 ..< ps.nbGroupes:
          var ls: seq[Lot]
          for c in 0 ..< ps.cols.len: ls.add ps.lireColonne(g, c)
          var km = 0
          for i in 0 ..< ls[0].n:
            var marque = ""
            if ls[3].nul.len == 0 or not ls[3].nul[i]: (marque = ls[3].strs[km][]; inc km)
            let l = ls[0].ints[i]
            if l <= x.lsn and not (touche and l == x.lsn): continue
            if arret.instant > 0 and ls[2].ints[i] > arret.instant: (atteint = true; break tout)
            if arret.marque != "" and atteint and l != x.lsn: break tout
            if arret.marque != "" and ciEq(marque, arret.marque):
              atteint = true
              if arret.avant: break tout
            var r = Rd(s: ls[4].strs[i][])
            touche = true
            if l != x.lsn: inc nb
            x.lsn = l; x.instant = max(x.instant, ls[2].ints[i])
            r.rejoue(r.s.len, byId, cible)
          s.ceQuiSuit
      if not atteint: x.lsn = e.lsn
      x.ids = cible.ids
      for o in b.objs.values: (if o.tbl != nil: o.tbl.db = b)
      atomicDec srv.activeTx; enCours = false
      b.restaure = x.ecrire
      let ouvre = ouvrir1 and (atteint or arret.instant == 0 and arret.marque == "")
      if ouvre: s.terminerRestauration(b)
      s.attendreCalme
      if ouvre: (srv.versions = false; for q in srv.dbs.values: (if q.rcsi or q.snap: srv.versions = true))
      checkpoint()
      atomicInc srv.verSecu
    except CatchableError, IndexDefect, RangeDefect, KeyError:
      b.restaure = (if touche: "!" else: avant)
      if enCours: atomicDec srv.activeTx
      let m = getCurrentExceptionMsg()
      if getCurrentException() of SqlErr: raise
      raise err(3456, "Le journal n'a pas pu être appliqué : " & m & ". Reprenez depuis la sauvegarde complète.")
  noterHisto("R", e.guid, nom, "L", $nowTicks(), s.ident.login, "0", $ord(b.restaure == ""), (if arret.instant > 0: $arret.instant else: ""))
  let ms = max(1, int((getMonoTime() - t0).inMilliseconds))
  if (arret.instant > 0 or arret.marque != "") and not atteint:
    s.sink.info(4803, 1, 0, "Ce journal s'arrête avant le point demandé : la base reste en cours de restauration, appliquez le journal suivant.", st.line, "")
  s.sink.info(3014, 1, 0, "RESTORE LOG successfully processed " & $nb & " transactions in " & formatFloat(ms / 1000, ffDecimal, 3) & " seconds.", st.line, "")
  s.sink.done(-1, 0)
proc ouvrirSeule(s: Sess, st: Stmt) =
  ## RESTORE DATABASE x WITH RECOVERY
  exclusif:
    let b = s.baseEnCours(s.nomBase(st), "log or differential backup")
    discard b.lireSuite
    let avant = (b.restaure, b.chaine)
    s.terminerRestauration(b)
    s.attendreCalme
    srv.versions = false
    for q in srv.dbs.values: (if q.rcsi or q.snap: srv.versions = true)
    try: checkpoint()
    except SqlErr as x: (b.restaure = avant[0]; raise x)
  s.sink.info(3014, 1, 0, "RESTORE DATABASE successfully processed 0 rows in 0.001 seconds.", st.line, "")
  s.sink.done(-1, 0)
