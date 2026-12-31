# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
# ---- BACKUP DATABASE, RESTORE DATABASE : un dossier de fichiers Parquet ----
# Une sauvegarde est un dossier : catalogue.parquet décrit la base (tables, index, vues, procédures…), et chaque table a
# son fichier, lisible tel quel par DuckDB, pandas, Spark… Le dossier est écrit sous un nom provisoire, puis renommé :
# il est complet ou il n'existe pas.
#  - BACKUP prend un verrou partagé sur chaque table, garde ces verrous jusqu'au bout, et lit avec les autres sessions :
#    il ne voit que des données validées, toutes du même instant. Les écritures dans la base attendent, pas les lectures.
#  - RESTORE charge les tables à côté, sans que personne ne les voie, puis publie la base d'un coup par un point de contrôle.
const
  Catalogue = "catalogue.parquet"
  Controle = "catalogue.crc32"  ## somme de contrôle du catalogue, qui contient lui-même celles des tables
  FormatSauvegarde = "1"        ## complète ; "2" : différentielle ou journal, qu'une version d'avant 1.19 ne doit pas prendre pour une base
  CatalogueSauve = "3"          ## format des enregistrements du catalogue
  LignesGroupe = 131072
  Epoque = 719162'i64           ## 1970-01-01, en jours depuis 0001-01-01
type
  FicheTable = object
    o: Obj
    nom, fichier: string
    lignes, taille, crc: int64
  Entete = object
    base, nom, desc, debut, fin, version: string
    genre, guid, chaine, guidBase, positions, groupes: string      ## D complète, I différentielle, L journal
    lsn1, lsn, instant1, instant: int64
    modele: int
    copie: bool
    compat: int
    objets, taille: int64
    enreg: seq[string]
    fiches: seq[FicheTable]
    genres, schemas, noms: seq[string]

proc auteurPq(): string = "sonaliwan version " & VersionProgramme & " (build serveur)"
template enParquet(body: untyped) =
  ## une erreur de fichier devient une erreur SQL
  try: body
  except PqErr as e: raise err(3241, "The backup set is incorrectly formed: " & e.msg & ".")
  except IOError, OSError: raise err(3201, "Cannot open backup device: " & getCurrentExceptionMsg() & ".")
  except IndexDefect, RangeDefect: raise err(3241, "The backup set is incorrectly formed: " & getCurrentExceptionMsg() & ".")

proc cheminSauve(s: Sess, st: Stmt): string =
  if st.es.len != 1: raise err(3013, "Une sauvegarde occupe un seul dossier : indiquez un seul DISK = '…'.")
  let ce = s.compile(st.es[0], nil)
  let v = ce.f(newCtx(s))
  if v.isNull or toStr(v, ce.t).strip == "": raise err(3044, "Invalid zero-length device name. Reissue the BACKUP statement with a valid device name.")
  result = toStr(v, ce.t).strip
  if '\0' in result: raise err(3201, "Cannot open backup device: invalid name.")
  if not result.isAbsolute: result = srv.cfg.sauveDir / result
  result = absolutePath(result)
  while result.len > 1 and result[^1] in {'/', '\\'} and not result.isRootDir: result.setLen result.len - 1
  if result.extractFilename.ciEq(Catalogue): result = result.parentDir
proc optionSauve(s: Sess, st: Stmt, k: string): string =
  for x in st.sets:
    if x.alias == k and x.e != nil:
      let ce = s.compile(x.e, nil)
      let v = ce.f(newCtx(s))
      return (if v.isNull: "" else: toStr(v, ce.t))
proc aOption(st: Stmt, k: string): bool = (for x in st.sets: (if x.alias == k: return true))
proc nomBase(s: Sess, st: Stmt): string =
  if st.e == nil: return st.s
  let ce = s.compile(st.e, nil)
  let v = ce.f(newCtx(s))
  if v.isNull: "" else: toStr(v, ce.t).strip

proc effacerSauvegarde(d: string) =
  ## n'efface que ce que BACKUP a pu écrire ; tout autre contenu arrête l'opération
  if not dirExists(d): return
  for k, f in walkDir(d): (if k != pcFile or not (f.endsWith(".parquet") or f.extractFilename == Controle): raise err(3201, "Le dossier '" & d & "' contient autre chose qu'une sauvegarde (" & f.extractFilename & ") : il n'est pas remplacé."))
  for k, f in walkDir(d): removeFile(f)
  removeDir(d)

proc sendRel*(s: Sess, r: Rel, cmd = 0xC1)

# ---------------------------------------------------------------- types
proc colPq(c: ColInfo, d: ColData, alive: Bits): PqCol =
  ## type Parquet le plus naturel qui garde la valeur exacte
  let t = c.typ
  result = PqCol(name: c.name, opt: true)
  case t.id
  of tBit: result.t = pBool
  of tTiny: (result.t = pI32; result.l = lInt; result.bits = 8)
  of tSmall: (result.t = pI32; result.l = lInt; result.bits = 16; result.signed = true)
  of tInt: result.t = pI32
  of tBig: result.t = pI64
  of tReal: result.t = pF32
  of tFloat: result.t = pF64
  of tDec, tMoney, tSmallMoney:
    result.l = lDecimal; result.prec = t.prec; result.scale = t.scale
    if t.prec <= 9: result.t = pI32 elif t.prec <= 18: result.t = pI64 else: (result.t = pFixed; result.len = 16)
  of tDate: (result.t = pI32; result.l = lDate)
  of tTime: (result.t = pI64; result.l = lTime; result.unit = uNs)
  of tSmallDT, tDateTime, tDateTime2:
    # microsecondes si elles suffisent ; sinon nanosecondes, qui ne couvrent que 1678 à 2262 ; sinon ticks de 100 ns bruts
    result.t = pI64; result.l = lTimestamp; result.unit = uUs
    if t.id != tDateTime2 or t.scale == 7:
      var fin, loin = false
      for r in 0 ..< alive.len:
        if not alive[r]: continue
        let v = d.get(r)
        if v.kind != vDT: continue
        if v.i mod 10 != 0: fin = true
        if v.i < (Epoque - 106000) * TicksDay or v.i > (Epoque + 106000) * TicksDay: loin = true
      if fin: (if loin: (result.l = lNone) else: result.unit = uNs)
  of tGuid: (result.t = pFixed; result.len = 16; result.l = lUuid)
  of tBinary, tVarbinary, tImage, tTimestamp, tVariant, tVector, tGeog, tGeom: result.t = pBytes
  else: (result.t = pBytes; result.l = lString)
proc refS(x: sink string): ref string = (new result; result[] = x)
proc guidPq(x: string): string =
  ## les trois premiers champs d'un uniqueidentifier sont rangés petit-boutistes par SQL Server, gros-boutistes par Parquet
  if x.len != 16: return x
  for i in [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15]: result.add x[i]
proc vers128(d: Dec): string =
  var (h, l) = (d.hi, d.lo)
  if d.neg: (h = not h; l = not l; inc l; (if l == 0: inc h))
  for k in countdown(7, 0): result.add chr(int((h shr (8 * k)) and 255))
  for k in countdown(7, 0): result.add chr(int((l shr (8 * k)) and 255))
proc de128(s: string, scale: int): Dec =
  if s.len notin 1 .. 16: raise newException(PqErr, "décimal trop large")
  var h, l = (if s[0].ord >= 128: high(uint64) else: 0'u64)
  for c in s: (h = (h shl 8) or (l shr 56); l = (l shl 8) or c.ord.uint64)
  let neg = (h shr 63) == 1
  if neg: (h = not h; l = not l; inc l; (if l == 0: inc h))
  Dec(neg: neg, hi: h, lo: l, scale: scale)
proc versLot(t: SqlType, p: PqCol, d: ColData, rs: openArray[int32]): Lot =
  result.n = rs.len
  let ent = p.t in {pBool, pI32, pI64}
  let flt = p.t in {pF32, pF64}
  if ent: result.ints = newSeqOfCap[int64](rs.len) elif flt: result.flts = newSeqOfCap[float](rs.len) else: result.strs = newSeqOfCap[ref string](rs.len)
  for i, r in rs:
    let v = d.get(r.int)
    if v.kind == vNull:
      if result.nul.len == 0: result.nul = newSeq[bool](rs.len)
      result.nul[i] = true
      continue
    if flt: (result.flts.add v.f; continue)
    if t.id == tVariant: (var q = ""; q.wV v; result.strs.add refS(q); continue)
    case v.kind
    of vInt: result.ints.add v.i
    of vStr: result.strs.add v.s
    of vBin: result.strs.add (if t.id == tGuid: refS(guidPq(v.s[])) else: v.s)
    of vDec:
      let x = v.d.rescale(p.scale)
      if ent: result.ints.add (if x.neg: -int64(x.lo) else: int64(x.lo)) else: result.strs.add refS(vers128(x))
    of vDT:
      result.ints.add (case p.l
        of lDate: v.i div TicksDay - Epoque
        of lTime: v.i * 100
        of lTimestamp: (if p.unit == uUs: (v.i - Epoque * TicksDay) div 10 else: (v.i - Epoque * TicksDay) * 100)
        else: v.i)
    of vDto: result.strs.add refS(dtStyle(v.i + int64(v.aux) * 60 * TicksSec, tDTO, t.scale, 121, v.aux).replace(" +", "+").replace(" -", "-"))
    else: raise err(3013, "Type inattendu dans la colonne " & p.name & ".")
proc duLot(c: ColData, t: SqlType, p: PqCol, l: Lot) =
  ## ajoute à la colonne c les valeurs lues dans un fichier
  template ko(m: string) = raise newException(PqErr, "colonne " & p.name & " : " & m)
  let ent = p.t in {pBool, pI32, pI64}
  let attendu = (case t.id
    of tBit, tTiny, tSmall, tInt, tBig: ent and p.l in {lNone, lInt}
    of tReal, tFloat: p.t in {pF32, pF64}
    of tDec, tMoney, tSmallMoney: p.l == lDecimal
    of tDate: ent and p.l == lDate
    of tTime: ent and p.l == lTime
    of tSmallDT, tDateTime, tDateTime2: p.t == pI64 and p.l in {lTimestamp, lNone}
    of tGuid: p.t == pFixed and p.len == 16
    else: p.t == pBytes)
  if not attendu: ko("type de fichier incompatible avec " & t.typeName)
  let m = (case p.unit
    of uMs: 10_000'i64
    of uUs: 10'i64
    of uNs: 1'i64)
  proc ticks(x: int64): int64 = (if p.unit == uNs: x div 100 else: x * m)
  var k = 0
  let nv = l.ints.len + l.flts.len + l.strs.len
  for i in 0 ..< l.n:
    if l.nul.len > 0 and l.nul[i]: (c.add Null; continue)
    if k >= nv: ko("valeurs manquantes")
    case t.id
    of tBit: c.add bv(l.ints[k] != 0)
    of tTiny, tSmall, tInt, tBig: c.add iv(l.ints[k])
    of tReal, tFloat: c.add fv(l.flts[k])
    of tDec, tMoney, tSmallMoney:
      if ent: (let x = l.ints[k]; c.add dv(Dec(neg: x < 0, lo: (if x < 0: 0'u64 - cast[uint64](x) else: x.uint64), scale: p.scale).rescale(t.scale)))
      else: c.add dv(de128(l.strs[k][], p.scale).rescale(t.scale))
    of tDate: c.add dtv((l.ints[k] + Epoque) * TicksDay)
    of tTime: c.add dtv(ticks(l.ints[k]))
    of tSmallDT, tDateTime, tDateTime2: c.add dtv(if p.l == lNone: l.ints[k] else: ticks(l.ints[k]) + Epoque * TicksDay)
    of tGuid: c.add binv(guidPq(l.strs[k][]))
    of tBinary, tVarbinary, tImage, tTimestamp, tVector, tGeog, tGeom: c.add Value(kind: vBin, s: l.strs[k])
    of tVariant: (var r = Rd(s: l.strs[k][]); c.add r.rV)
    of tDTO: c.add convertTo(Value(kind: vStr, s: l.strs[k]), ty(tVarchar, -1), t)
    else: c.add Value(kind: vStr, s: l.strs[k])
    inc k

# ---------------------------------------------------------------- écriture
proc nomFichier(vus: var HashSet[string], o: Obj): string =
  var r = o.schema & "." & o.name
  for c in r.mitems: (if c < ' ' or c in {'/', '\\', ':', '*', '?', '"', '<', '>', '|', '\x7f'}: c = '_')
  if r.len > 150: r = "table-" & $o.id
  if r.toLower in vus or r.toLower == "catalogue": r.add "-" & $o.id
  vus.incl r.toLower
  r & ".parquet"
proc avancer(s: Sess, pct: int, vu: var int, fait, total: int64, st: Stmt) =
  if pct <= 0 or total <= 0: return
  let p = int(fait * 100 div total) div pct * pct
  if p > vu: (vu = p; s.sink.info(3211, 1, 0, $p & " percent processed.", st.line, ""))
proc ceQuiSuit(s: Sess) =
  ## entre deux paquets : annulation, puis tour des autres sessions
  s.check
  if s.poll != nil and s.poll(): (s.cancel = true; raise err(0, "Annulé par le client", 11))
  if attendent(): s.dormir(0)
proc ecrireTable(s: Sess, t: Tbl, chemin: string, comp: bool, dop: int, progres: proc(n: int), voulus: seq[bool] = @[]): tuple[taille: int64, crc: uint32] =
  let c0 = newCtx(s)
  var cols = newSeq[PqCol](t.cols.len)
  let pc = addr cols
  discard s.repartirLignes(c0, dop, cols.len, proc(w: Ouvrier, m, a, b: int) = (for i in a ..< b: pc[][i] = colPq(t.cols[i], t.data[i], t.alive)), sansRetour = true)
  for i, c in t.cols: cols[i].opt = c.nullable or c.computed
  let p = creer(chemin, cols, auteurPq())
  try:
    var types = ""
    for c in t.cols: types.add (if types == "": "" else: ", ") & c.name & " " & c.typ.typeName & (if c.nullable: "" else: " not null")
    p.kv = @[("sonaliwan.table", t.schema & "." & t.name), ("sonaliwan.colonnes", types)]
    var r = 0
    while r < t.alive.len or r == 0 and t.cols.len > 0:
      # un paquet : autant de groupes de lignes que de cœurs
      var gs: seq[seq[int32]]
      while gs.len < dop and r < t.alive.len:
        var l = newSeqOfCap[int32](min(LignesGroupe, t.live))
        while r < t.alive.len and l.len < LignesGroupe: (if t.alive[r] and (voulus.len == 0 or voulus[r shr SegBits]): l.add r.int32; inc r)
        if l.len > 0: gs.add l
      if gs.len == 0: break
      var bs = newSeq[Bloc](gs.len * cols.len)
      let (pb, pg) = (addr bs, addr gs)
      discard s.repartirLignes(c0, dop, bs.len, proc(w: Ouvrier, m, a, b: int) =
        for i in a ..< b:
          w.verifier
          let c = i mod pc[].len
          pb[][i] = encoder(pc[][c], versLot(t.cols[c].typ, pc[][c], t.data[c], pg[][i div pc[].len]), comp), sansRetour = true)
      for g in 0 ..< gs.len: p.ajouter(gs[g].len, bs.toOpenArray(g * cols.len, (g + 1) * cols.len - 1))
      var n = 0
      for g in gs: n += g.len
      progres(n)
      s.ceQuiSuit
    result = p.terminer(proc(f: File) = sync(f, srv.cfg.fsync))
  finally: p.abandonner
proc colsCatalogue(): seq[PqCol] =
  for n in ["schema", "objet", "genre"]: result.add PqCol(name: n, t: pBytes, l: lString)
  for n in ["lignes", "octets", "controle"]: result.add PqCol(name: n, t: pI64, opt: true)
  for n in ["fichier", "definition"]: result.add PqCol(name: n, t: pBytes, l: lString, opt: true)
  result.add PqCol(name: "enregistrement", t: pBytes)
proc ajouterVal(l: var Lot, v: string, vide = false) =
  if vide: (while l.nul.len <= l.n: l.nul.add false; l.nul[l.n] = true) else: l.strs.add refS(v)
  if not vide and l.nul.len > 0: l.nul.add false
  inc l.n
proc ajouterVal(l: var Lot, v: int64, vide = false) =
  if vide: (while l.nul.len <= l.n: l.nul.add false; l.nul[l.n] = true) else: l.ints.add v
  if not vide and l.nul.len > 0: l.nul.add false
  inc l.n
proc genreDe(o: Obj): string =
  case o.k
  of oTable: "TABLE"
  of oView: "VIEW"
  of oProc: "PROCEDURE"
  of oFunc: "FUNCTION"
  of oTrig: "TRIGGER"
  of oSeq: "SEQUENCE"
  of oSyn: "SYNONYM"
  of oLie: "LINKED SERVER"
  of oAud: "AUDIT"
  of oXsd: "XML SCHEMA COLLECTION"
  of oLuc: "LUCENE INDEX"
  of oMsg: "MESSAGE"
  of oPF: "PARTITION FUNCTION"
  of oPS: "PARTITION SCHEME"
  of oType: "TYPE"
proc isoLocal(t: int64): string = dtStyle(t, tDateTime2, 3, 126, 0)
include suites

proc doBackup(s: Sess, st: Stmt) =
  if st.s2 notin ["DATABASE", "LOG"]: raise err(3013, "BACKUP " & st.s2 & " n'est pas pris en charge.")
  for k in ["ENCRYPTION", "MEDIANAME", "MIRROR"]: (if st.aOption(k) and k != "MEDIANAME": raise err(3013, "L'option " & k & " de BACKUP n'est pas prise en charge."))
  if s.tran > 0: raise err(3021, "Cannot perform a backup or restore operation within a transaction.")
  let d = findDb(s.nomBase(st))
  if d == nil: raise err(911, "Database '" & s.nomBase(st) & "' does not exist. Make sure that the name is entered correctly.")
  if d.id == 2 or d.name == "tempdb": raise err(3147, "Backup and restore operations are not allowed on database tempdb.")
  if d.restaure != "": raise err(927, "Database '" & d.name & "' cannot be opened. It is in the middle of a restore.", 14, 2)
  if st.s2 == "LOG": s.doBackupLog(st, d); return
  let differentielle = st.aOption("DIFFERENTIAL")
  let copie = st.aOption("COPY_ONLY")
  if differentielle and copie: raise err(3013, "DIFFERENTIAL et COPY_ONLY ne vont pas ensemble.")
  if differentielle and d.guidBase == "": raise err(3035, "Cannot perform a differential backup for database \"" & d.name & "\", because a current database backup does not exist. Perform a full database backup by reissuing BACKUP DATABASE, omitting the WITH DIFFERENTIAL option.")
  let base = (if differentielle: lireEmpreintes(d.guidBase) else: initTable[int, seq[int64]]())
  let guidBase = d.guidBase
  let guid = guidNeuf()
  var lsnIci = 0'i64
  var chaine = ""
  let but = s.cheminSauve(st)
  let remplace = st.aOption("INIT") or st.aOption("FORMAT")
  proc libre() =
    if fileExists(but): raise err(3201, "Cannot open backup device '" & but & "': un fichier porte ce nom ; une sauvegarde est un dossier.")
    if dirExists(but):
      if not remplace: raise err(3201, "Le dossier '" & but & "' existe déjà. Choisissez un autre nom, ou ajoutez WITH INIT pour le remplacer.")
      if not fileExists(but / Catalogue): raise err(3201, "Le dossier '" & but & "' n'est pas une sauvegarde : il n'est pas remplacé.")
  libre()
  let comp = not st.aOption("NO_COMPRESSION")
  let pct = (if st.aOption("STATS"): (try: max(1, parseInt(s.optionSauve(st, "STATS"))) except ValueError: 10) else: 0)
  let t0 = getMonoTime()
  let debutT = nowTicks()
  let debut = isoLocal(debutT)
  # verrous : tables dans l'ordre du catalogue ; une définition modifiée par une transaction ouverte est attendue
  exclusif:
    atomicInc srv.activeTx                # ni point de contrôle ni rangement des tables pendant la lecture
  let tmp = but & ".en-cours-" & $s.id
  var ok = false
  try:
    var e = Entete(base: d.name)
    exclusif:
      let limite = s.lockTimeout
      while true:
        var qui = 0
        for x in sessions: (if x != s and x.tran > 0 and x.ddl: qui = x.id)
        if qui == 0: break
        if limite >= 0 and (getMonoTime() - t0).inMilliseconds >= limite: raise err(1222, "Lock request time out period exceeded.", 16, 51)
        if s.poll != nil and s.poll(): (s.cancel = true; raise err(0, "Annulé par le client", 11))
        if s.cancelReq: s.check
        s.dormir(5)
      # toutes les tables d'un coup, ou aucune : une transaction qui en touche plusieurs ne peut pas se croiser avec la sauvegarde
      proc tables(): seq[Tbl] = (for o in d.objs.values: (if o.k == oTable: result.add o.tbl))
      while d.sauve != 0:                  # une autre sauvegarde de la même base attend déjà
        if s.poll != nil and s.poll(): (s.cancel = true; raise err(0, "Annulé par le client", 11))
        if s.cancelReq: s.check
        s.dormir(5)
      d.sauve = s.id
      atomicInc sauvegardes
      try:
        let l = tables()
        if l.len > 0: s.attendre(l[0], -1, lkS, proc(): int = (for t in tables(): (let b = t.tblBlk(s.id, lkS); (if b != 0: return b))))
        for t in tables(): s.tblGrant(t, lkS)
      finally:
        d.sauve = 0
        atomicDec sauvegardes
      var vus: HashSet[string]
      lsnIci = placeCourante()             # tout ce qui est validé dans la base est avant, le reste viendra après
      chaine = d.chaine
      if not differentielle and not copie and d.modele != 0 and chaine == "": chaine = guidNeuf()
      for o in d.objs.values:
        var r = ""
        r.wObj(d, o)
        var f = FicheTable(o: o, nom: o.schema & "." & o.name)
        if o.k == oTable and not o.tbl.schemaOnly: (f.fichier = nomFichier(vus, o); f.lignes = o.tbl.live)
        e.enreg.add r; e.fiches.add f
      var r = "B"
      r.wS d.name; r.wI d.id; r.wI d.created; r.wI d.compat; r.wL d.schemas; r.wFlags d
      e.enreg.add r
    # tout est figé : la suite se lit avec les autres sessions
    if mode == mExclusif and s.enInstr <= 1:
      besoins = default(Besoins)
      for o in d.objs.values: (if o.tbl != nil: besoins.demander(o.tbl.acces, false))
      descendre()
    enParquet:
      effacerSauvegarde(tmp)
      createDir(tmp)
      var total, fait = 0'i64
      for f in e.fiches: total += f.lignes
      var vu = 0
      var emp: Table[int, seq[int64]]
      var voulus = newSeq[seq[bool]](e.fiches.len)
      if not copie and srv.cfg.dir != "":
        for i, f in e.fiches.mpairs:
          if f.fichier == "": continue
          let t = f.o.tbl
          let m = s.empreintes(t)
          emp[t.id] = m
          if not differentielle: continue
          let v = base.getOrDefault(t.id)
          let meme = v.len > 0 and v[0] == m[0]
          voulus[i] = newSeq[bool](m.len - 1)
          var n = 0
          for g in 0 ..< m.len - 1:
            voulus[i][g] = not meme or g + 1 >= v.len or v[g + 1] != m[g + 1]
            if voulus[i][g]: (for r in g * SegRows ..< min(t.alive.len, (g + 1) * SegRows): (if t.alive[r]: inc n))
          total += n - f.lignes
          f.lignes = n
          if n == 0: f.fichier = ""
      block:
        var ts: seq[tuple[nom: string, t: Tbl]]
        for f in e.fiches: (if f.o.k == oTable and not f.o.tbl.schemaOnly: ts.add (f.nom, f.o.tbl))
        ecrirePositions(tmp / Positions, ts)
        if differentielle:
          petitPq(tmp / Groupes, @[("objet", false), ("groupe", true)], proc(ls: var seq[Lot]) =
            for i, f in e.fiches: (for g, x in voulus[i]: (if x: (ls[0].ajouterVal(f.nom); ls[1].ajouterVal(g)))))
      for f in e.fiches.mitems:
        if f.fichier == "": continue
        let t = f.o.tbl
        let (z, c) = s.ecrireTable(t, tmp / f.fichier, comp, s.degre(t.live), proc(n: int) = (fait += n; s.avancer(pct, vu, fait, total, st)), voulus[(cast[int](addr f) - cast[int](addr e.fiches[0])) div sizeof(FicheTable)])
        f.taille = z; f.crc = c.int64
        e.taille += z
      # catalogue, écrit en dernier
      let cols = colsCatalogue()
      var ls = newSeq[Lot](cols.len)
      for i, f in e.fiches:
        ls[0].ajouterVal(f.o.schema); ls[1].ajouterVal(f.o.name); ls[2].ajouterVal(f.o.genreDe)
        let v = f.fichier == ""
        ls[3].ajouterVal(f.lignes, v); ls[4].ajouterVal(f.taille, v); ls[5].ajouterVal(f.crc, v); ls[6].ajouterVal(f.fichier, v)
        ls[7].ajouterVal((if f.o.chiffre: "" else: f.o.text), f.o.text == "" or f.o.chiffre); ls[8].ajouterVal(e.enreg[i])
      ls[0].ajouterVal(""); ls[1].ajouterVal(d.name); ls[2].ajouterVal("DATABASE")
      for i in 3 .. 5: ls[i].ajouterVal(0, true)
      ls[6].ajouterVal("", true); ls[7].ajouterVal("", true); ls[8].ajouterVal(e.enreg[^1])
      let p = creer(tmp / Catalogue, cols, auteurPq())
      try:
        p.kv = @[("sonaliwan.sauvegarde", (if differentielle: "2" else: FormatSauvegarde)), ("sonaliwan.genre", (if differentielle: "I" else: "D")), ("sonaliwan.catalogue", CatalogueSauve), ("sonaliwan.id", guid), ("sonaliwan.chaine", chaine),
          ("sonaliwan.lsn", $lsnIci), ("sonaliwan.lsn1", $lsnIci), ("sonaliwan.modele", $d.modele), ("sonaliwan.copie", $ord(copie)), ("sonaliwan.guidbase", (if differentielle: guidBase else: "")), ("sonaliwan.positions", sommeFichier(tmp / Positions)),
          ("sonaliwan.groupes", (if differentielle: sommeFichier(tmp / Groupes) else: "")), ("sonaliwan.instant", $debutT), ("sonaliwan.base", d.name), ("sonaliwan.nom", s.optionSauve(st, "NAME")),
          ("sonaliwan.description", s.optionSauve(st, "DESCRIPTION")), ("sonaliwan.debut", debut), ("sonaliwan.fin", isoLocal(nowTicks())), ("sonaliwan.compat", $d.compat),
          ("sonaliwan.octets", $e.taille), ("sonaliwan.version", VersionProgramme)]
        var bs: seq[Bloc]
        for i, c in cols: bs.add encoder(c, ls[i], comp)
        p.ajouter(ls[0].n, bs)
        e.taille += p.terminer(proc(f: File) = sync(f, srv.cfg.fsync)).taille
      finally: p.abandonner
      let g = open(tmp / Controle, fmWrite)
      try: (g.write toHex(crc32(readFile(tmp / Catalogue)).int64, 8) & "\n"; sync(g, srv.cfg.fsync))
      finally: g.close
      if not differentielle and not copie and srv.cfg.dir != "": ecrireEmpreintes(guid, emp)
      s.poserSauvegarde(tmp, but, remplace)
      ok = true
      if not differentielle and not copie and srv.cfg.dir != "":
        exclusif:
          # la base repart d'ici : différentielles, et suite des journaux si elle n'était pas commencée
          d.guidBase = guid; d.lsnBase = lsnIci
          if d.modele != 0 and d.chaine == "": (d.chaine = chaine; d.lsnLog = lsnIci)
          s.noterDb(d)
          majGarde()
          nettoyerEmpreintes()
      noterHisto("S", guid, d.name, (if differentielle: "I" else: "D"), $debutT, $nowTicks(), $e.taille, but, s.optionSauve(st, "NAME"), s.optionSauve(st, "DESCRIPTION"), s.ident.login, lsnTexte(lsnIci), lsnTexte(lsnIci), $ord(copie),
        ["SIMPLE", "FULL", "BULK_LOGGED"][d.modele], (if differentielle: guidBase else: ""), $d.created, $d.compat)
      let ms = max(1, int((getMonoTime() - t0).inMilliseconds))
      for f in e.fiches: (if f.fichier != "": s.sink.info(4035, 1, 0, "Processed " & $f.lignes & " rows for table '" & f.nom & "', file '" & f.fichier & "' (" & $((f.taille + 1023) div 1024) & " KB).", st.line, ""))
      s.sink.info(3014, 1, 0, "BACKUP DATABASE " & (if differentielle: "WITH DIFFERENTIAL " else: "") & "successfully processed " & $total & " rows in " & formatFloat(ms / 1000, ffDecimal, 3) & " seconds (" & formatFloat(e.taille.float / 1048576, ffDecimal, 1) & " MB written to '" & but & "').", st.line, "")
  finally:
    atomicDec srv.activeTx
    if not ok: (try: effacerSauvegarde(tmp) except CatchableError: discard)
  s.sink.done(-1, 0)

# ---------------------------------------------------------------- lecture
proc lireEntete(d: string, strict: bool): Entete =
  if not dirExists(d): raise err(3201, "Cannot open backup device '" & d & "'. Operating system error 2(The system cannot find the file specified.).")
  if strict:
    if not fileExists(d / Catalogue) or not fileExists(d / Controle): raise newException(PqErr, "le dossier ne contient pas une sauvegarde complète")
    if readFile(d / Controle).strip != toHex(crc32(readFile(d / Catalogue)).int64, 8): raise newException(PqErr, "somme de contrôle du catalogue fausse")
  let p = ouvrir(d / Catalogue)
  var kv: Table[string, string]
  for (k, v) in p.kv: kv[k] = v
  if kv.getOrDefault("sonaliwan.sauvegarde") == "": raise newException(PqErr, "le catalogue n'a pas été écrit par BACKUP DATABASE")
  if kv["sonaliwan.sauvegarde"] notin [FormatSauvegarde, "2"] or kv.getOrDefault("sonaliwan.catalogue") != CatalogueSauve:
    raise err(3169, "The database was backed up on a server running a version whose format this server does not know (" & kv.getOrDefault("sonaliwan.version") & ").")
  result = Entete(base: kv.getOrDefault("sonaliwan.base"), nom: kv.getOrDefault("sonaliwan.nom"), desc: kv.getOrDefault("sonaliwan.description"), debut: kv.getOrDefault("sonaliwan.debut"),
    fin: kv.getOrDefault("sonaliwan.fin"), version: kv.getOrDefault("sonaliwan.version"))
  result.genre = kv.getOrDefault("sonaliwan.genre", "D"); result.guid = kv.getOrDefault("sonaliwan.id"); result.chaine = kv.getOrDefault("sonaliwan.chaine"); result.guidBase = kv.getOrDefault("sonaliwan.guidbase")
  result.positions = kv.getOrDefault("sonaliwan.positions"); result.groupes = kv.getOrDefault("sonaliwan.groupes"); result.copie = kv.getOrDefault("sonaliwan.copie") == "1"
  try:
    result.lsn = parseBiggestInt(kv.getOrDefault("sonaliwan.lsn", "0")); result.lsn1 = parseBiggestInt(kv.getOrDefault("sonaliwan.lsn1", "0")); result.modele = parseInt(kv.getOrDefault("sonaliwan.modele", "0"))
    result.instant = parseBiggestInt(kv.getOrDefault("sonaliwan.instant", "0")); result.instant1 = parseBiggestInt(kv.getOrDefault("sonaliwan.instant1", "0"))
  except ValueError: raise newException(PqErr, "catalogue illisible")
  try: (result.compat = parseInt(kv.getOrDefault("sonaliwan.compat")); result.taille = parseInt(kv.getOrDefault("sonaliwan.octets")))
  except ValueError: raise newException(PqErr, "catalogue illisible")
  let w = colsCatalogue()
  if p.cols.len != w.len: raise newException(PqErr, "catalogue illisible")
  for i, c in w: (if p.cols[i].name != c.name or p.cols[i].t != c.t: raise newException(PqErr, "catalogue illisible"))
  for g in 0 ..< p.nbGroupes:
    var ls: seq[Lot]
    for i in 0 ..< w.len: ls.add p.lireColonne(g, i)
    var kn, kf = 0
    for i in 0 ..< ls[0].n:
      result.schemas.add ls[0].strs[i][]; result.noms.add ls[1].strs[i][]; result.genres.add ls[2].strs[i][]
      var f = FicheTable(nom: ls[0].strs[i][] & "." & ls[1].strs[i][])
      if ls[6].nul.len == 0 or not ls[6].nul[i]:
        f.fichier = ls[6].strs[kf][]; inc kf
        f.lignes = ls[3].ints[kn]; f.taille = ls[4].ints[kn]; f.crc = ls[5].ints[kn]; inc kn
        # le nom vient d'un fichier : jamais de chemin
        if f.fichier != f.fichier.extractFilename or f.fichier in ["", ".", ".."] or '\\' in f.fichier or ':' in f.fichier or not f.fichier.endsWith(".parquet"): raise newException(PqErr, "nom de fichier refusé : " & f.fichier)
      result.fiches.add f
      result.enreg.add ls[8].strs[i][]
  if result.enreg.len == 0 or result.genres[^1] != "DATABASE": raise newException(PqErr, "catalogue incomplet")
proc restaurerBak(s: Sess, st: Stmt, chemin: string)
proc controler(d: string, f: FicheTable, strict: bool): PqLu =
  result = ouvrir(d / f.fichier)
  if strict and (result.taille != f.taille or result.crcPied.int64 != f.crc or result.lignes != f.lignes):
    raise err(3189, "Damage to the backup set was detected: le fichier '" & f.fichier & "' n'est pas celui que BACKUP a écrit. WITH NO_CHECKSUM accepte un fichier Parquet modifié par un autre outil.")
proc chargerTable(s: Sess, t: Tbl, p: PqLu, dop: int, progres: proc(n: int)) =
  let c0 = newCtx(s)
  var ou = newSeq[int](t.cols.len)
  for i, c in t.cols:
    ou[i] = -1
    for k, x in p.cols: (if x.name == c.name: ou[i] = k)
    if ou[i] < 0: raise newException(PqErr, "la colonne " & c.name & " manque dans " & p.chemin.extractFilename)
  let po = addr ou
  var g = 0
  while g < p.nbGroupes:
    let h = min(p.nbGroupes, g + 4)
    let (ga, gb) = (g, h)
    discard s.repartirLignes(c0, dop, t.cols.len, proc(w: Ouvrier, m, a, b: int) =
      for i in a ..< b:
        for q in ga ..< gb:
          w.verifier
          let l = p.lireColonne(q, po[][i])
          if l.nul.len > 0 and not (t.cols[i].nullable or t.cols[i].computed): raise newException(PqErr, "NULL dans la colonne obligatoire " & t.cols[i].name)
          t.data[i].duLot(t.cols[i].typ, p.cols[po[][i]], l), sansRetour = true)
    var n = 0
    for q in g ..< h: n += p.lignesDe(q)
    for _ in 1 .. n: t.alive.add true
    t.live += n; inc t.ver
    if t.memOpt: (for r in t.alive.len - n ..< t.alive.len: t.memCheck(t.getRow(r)))
    progres(n)
    g = h
    s.ceQuiSuit

proc chargerDiff(s: Sess, t: Tbl, socle: Db, p: PqLu, place: Place, changes: HashSet[int], progres: proc(n: int)) =
  ## une table de la différentielle : les groupes changés viennent du fichier, les autres de la base déjà restaurée
  let neuf = Tbl(cols: t.cols, live: 0)
  neuf.initData
  if p != nil: s.chargerTable(neuf, p, s.degre(p.lignes.int), progres)
  var av: Tbl
  for o in socle.objs.values: (if o.tbl != nil and o.tbl.id == t.id: av = o.tbl)
  var vivant = newSeq[bool](place.n)
  for x in vivant.mitems: x = true
  for (a, n) in place.trous: (for r in a ..< a + n: vivant[r] = false)
  var attendues = 0
  for g in 0 ..< (place.n + SegRows - 1) div SegRows:
    let k = g in changes
    for r in g * SegRows ..< min(place.n, (g + 1) * SegRows):
      if not vivant[r]: continue
      if k: inc attendues
      elif av == nil or r >= av.alive.len or not av.alive[r]: raise err(3136, "Cette différentielle ne correspond pas à la base restaurée (table " & t.name & ").")
  if attendues != neuf.alive.len: raise newException(PqErr, "les groupes de " & t.name & " ne correspondent pas à ses lignes")
  let (pv, pc, n) = (addr vivant, unsafeAddr changes, place.n)
  let c0 = newCtx(s)
  discard s.repartirLignes(c0, s.degre(n), t.cols.len, proc(w: Ouvrier, m, a, b: int) =
    for i in a ..< b:
      var k = 0
      for g in 0 ..< (n + SegRows - 1) div SegRows:
        w.verifier
        let c = g in pc[]
        for r in g * SegRows ..< min(n, (g + 1) * SegRows):
          if not pv[][r]: t.data[i].add Null
          elif c: (t.data[i].add neuf.data[i].get(k); inc k)
          else: (t.data[i].add av.data[i].get(r)), sansRetour = true)
  for x in vivant: (t.alive.add x; (if x: inc t.live))
  inc t.ver
proc attendreCalme(s: Sess) =
  ## moteur pour soi seul, et aucune transaction ouverte nulle part : condition d'un point de contrôle
  let t0 = getMonoTime()
  defer: (if portail == s.id: portail = 0)
  while srv.activeTx > 0:
    # les nouvelles transactions patientent trois secondes sur quatre : une transaction oubliée ne bloque pas tout le monde
    let ms = (getMonoTime() - t0).inMilliseconds
    if ms mod 4000 < 3000: (if portail == 0: portail = s.id)
    elif portail == s.id: portail = 0
    if s.lockTimeout >= 0 and (getMonoTime() - t0).inMilliseconds >= s.lockTimeout: raise err(1222, "Lock request time out period exceeded.", 16, 51)
    if s.poll != nil and s.poll(): (s.cancel = true; raise err(0, "Annulé par le client", 11))
    if s.cancelReq: (s.tick = 4095; s.check)
    s.dormir(5)

proc doRestore(s: Sess, st: Stmt) =
  let t0 = getMonoTime()
  if st.es.len == 0 and st.s2 in ["DATABASE", "LOG"]:
    if s.tran > 0: raise err(3021, "Cannot perform a backup or restore operation within a transaction.")
    if not st.aOption("RECOVERY") and st.sets.len > 0: raise err(3013, "RESTORE sans FROM ne convient qu'à WITH RECOVERY.")
    s.ouvrirSeule(st); return
  let d = s.cheminSauve(st)
  if fileExists(d) and estBak(d): s.restaurerBak(st, d); return
  let strict = not (st.aOption("NO_CHECKSUM") or st.aOption("CONTINUE_AFTER_ERROR"))
  enParquet:
    let e = lireEntete(d, strict)
    case st.s2
    of "DATABASE", "LOG": discard
    of "HEADERONLY", "LABELONLY":
      let r = mkRel("BackupName n?;BackupDescription n?;BackupType t;DatabaseName;BackupSize B;BackupStartDate;BackupFinishDate;CompatibilityLevel i;SoftwareVendor;SoftwareVersion;Format;Objects i;FirstLSN;LastLSN;DatabaseBackupLSN;RecoveryModel;BackupSetGUID g?;DifferentialBaseGUID g?;IsCopyOnly b;BackupTypeDescription;FirstTransaction n?;LastTransaction n?")
      proc sn(x: string): Value = (if x == "": Null else: sv(x))
      r.rows.add @[sn(e.nom), sn(e.desc), iv(if e.genre == "L": 2 elif e.genre == "I": 5 else: 1), sv(e.base), iv(e.taille), sv(e.debut), sv(e.fin), iv(e.compat), sv("sonaliwan"), sv(e.version), sv("Parquet"), iv(e.fiches.len - 1),
        sv(lsnTexte(e.lsn1)), sv(lsnTexte(e.lsn)), sv(lsnTexte(e.lsn1)), sv(["SIMPLE", "FULL", "BULK-LOGGED"][clamp(e.modele, 0, 2)]), (if e.guid.len == 36: binv(guidPq(e.guid)) else: Null), (if e.guidBase.len == 36: binv(guidPq(e.guidBase)) else: Null), bv(e.copie),
        sv(if e.genre == "L": "Transaction Log" elif e.genre == "I": "Database Differential" else: "Database"), (if e.genre == "L" and e.instant1 > 0: sv(isoLocal(e.instant1)) else: Null), (if e.genre == "L" and e.instant > 0: sv(isoLocal(e.instant)) else: Null)]
      s.sendRel(r); return
    of "FILELISTONLY":
      let r = mkRel("LogicalName;PhysicalName n?;Type;Rows B?;Size B?;Present b?")
      for i, f in e.fiches:
        let v = f.fichier == ""
        r.rows.add @[sv(f.nom.strip(chars = {'.'}, trailing = false)), (if v: Null else: sv(f.fichier)), sv(e.genres[i]), (if v: Null else: iv(f.lignes)), (if v: Null else: iv(f.taille)), (if v: Null else: bv(fileExists(d / f.fichier)))]
      s.sendRel(r); return
    of "VERIFYONLY":
      var n = 0'i64
      for f in e.fiches:
        if f.fichier == "": continue
        let p = controler(d, f, strict)
        for g in 0 ..< p.nbGroupes:
          for c in 0 ..< p.cols.len: (discard p.lireColonne(g, c))
          s.ceQuiSuit
        n += p.lignes
      s.sink.info(3262, 1, 0, "The backup set on file 1 is valid (" & $n & " rows).", st.line, "")
      s.sink.done(-1, 0); return
    else: raise err(3013, "RESTORE " & st.s2 & " n'est pas pris en charge.")
    if s.tran > 0: raise err(3021, "Cannot perform a backup or restore operation within a transaction.")
    if st.aOption("STANDBY"): raise err(3013, "STANDBY n'est pas pris en charge : une base en cours de restauration ne se lit pas. Employez NORECOVERY.")
    let ouverte = not st.aOption("NORECOVERY")
    if st.s2 == "LOG": s.restaurerJournal(st, d, e, ouverte); return
    if e.genre == "L": raise err(3143, "The data set on device '" & d & "' is a log backup set: use RESTORE LOG.")
    let differentielle = e.genre == "I"
    if not ouverte and e.positions == "": raise err(3013, "Cette sauvegarde date d'une version antérieure à la 1.19 : elle ne peut être suivie d'aucun journal. Restaurez-la sans NORECOVERY.")
    var socle: Db
    var suite: Suite
    let nom = s.nomBase(st)
    if nom == "" or nom.len > 128: raise err(911, "Database '" & nom & "' does not exist. Make sure that the name is entered correctly.")
    proc place() =
      ## peut-on créer ou remplacer la base ? vérifié avant de lire, puis juste avant de publier
      let v = findDb(nom)
      if differentielle:
        discard s.baseEnCours(nom, "log or differential backup")
        if v != socle and socle != nil: raise err(3136, "La base '" & nom & "' a changé pendant la restauration. Recommencez.")
        return
      if v == nil: return
      if v.id <= 4: raise err(3154, "The backup set holds a backup of a user database: '" & nom & "' is a system database and cannot be replaced. Restore it under another name.")
      if not st.aOption("REPLACE") and v.restaure == "": raise err(3159, "The database '" & nom & "' already exists. Use WITH REPLACE to overwrite it, or restore under another name.")
      if s.db == v: raise err(3102, "RESTORE cannot process database '" & nom & "' because it is in use by this session. It is recommended that the master database be used when performing this operation.")
      arreter()
      var qui = 0
      for x in sessions: (if x.db == v: qui = x.id)
      repartir()
      if qui > 0: raise err(3101, "Exclusive access could not be obtained because the database is in use (session " & $qui & ").")
    place()
    if differentielle:
      let v = findDb(nom)
      suite = v.lireSuite
      if suite.guid != e.guidBase or suite.lsn != suite.lsnBase:
        raise err(3136, "This differential backup cannot be restored because the database has not been restored to the correct earlier state. Elle s'applique juste après sa sauvegarde complète, avant tout journal.")
      socle = v
    let pct = (if st.aOption("STATS"): (try: max(1, parseInt(s.optionSauve(st, "STATS"))) except ValueError: 10) else: 0)
    exclusif:
      atomicInc srv.activeTx               # les pages déjà écrites ne sont encore citées nulle part : pas de point de contrôle
    var enCours = true
    try:
      # tout est vérifié avant de charger la première ligne
      var ps = newSeq[PqLu](e.fiches.len)
      var total, fait = 0'i64
      for i, f in e.fiches: (if f.fichier != "": (ps[i] = controler(d, f, strict); total += ps[i].lignes))
      var q = Rd(s: e.enreg[^1], i: 1)
      let b = Db(name: nom, id: newId())
      discard q.rS; discard q.rI
      b.created = nowTicks(); discard q.rI
      b.compat = q.rI.int; b.schemas = q.rL
      let versions = srv.versions
      q.rFlags b
      b.chaine = ""; b.lsnLog = 0; b.lsnBase = 0; b.guidBase = ""; b.restaure = ""
      srv.versions = versions                # ne vaudra qu'une fois la base publiée
      let places = (if e.positions != "" and (differentielle or not ouverte): lirePositions(d, e.positions) else: initTable[string, Place]())
      var changes: Table[string, HashSet[int]]
      if differentielle:
        let pc = addr changes
        lireAnnexe(d, Groupes, e.groupes, proc(ls: seq[Lot], i: int) = pc[].mgetOrPut(ls[0].strs[i][], initHashSet[int]()).incl ls[1].ints[i].int)
      if mode == mExclusif and s.enInstr <= 1: (besoins = default(Besoins); descendre())      # les tables chargées ne sont encore à personne
      var vu = 0
      var colls, ids: Table[int, int]
      for i in 0 ..< e.fiches.len - 1:
        var r = Rd(s: e.enreg[i], i: 1)
        let (_, o) = r.rObj
        let vieux = o.id
        o.id = (if differentielle and vieux in suite.ids: suite.ids[vieux] else: newId())
        ids[vieux] = o.id
        if o.k == oXsd: (colls[vieux] = o.id; poserCollection(o.id, o.pf))
        for p in b.secu.perms.mitems: (if p.cls == 'O' and p.maj == vieux: p.maj = -o.id)      # les droits suivent l'objet ; négatif : déjà converti
        if o.tbl != nil:
          let t = o.tbl
          let tv = t.id
          t.id = (if differentielle and -tv in suite.ids: suite.ids[-tv] else: newId()); t.db = b
          ids[-tv] = t.id
          t.initData
          if differentielle and o.k == oTable and not t.schemaOnly:
            s.chargerDiff(t, socle, ps[i], places.getOrDefault(e.fiches[i].nom), changes.getOrDefault(e.fiches[i].nom), proc(n: int) = (fait += n; s.avancer(pct, vu, fait, total, st)))
            for x in t.ixs: (if ouverte and not x.disabled and t.onTree(x): (t.build(x); s.ceQuiSuit))
          elif e.fiches[i].fichier != "":
            s.chargerTable(t, ps[i], s.degre(ps[i].lignes.int), proc(n: int) = (fait += n; s.avancer(pct, vu, fait, total, st)))
            if not ouverte: s.etendre(t, places.getOrDefault(e.fiches[i].nom))
            for x in t.ixs: (if ouverte and not x.disabled and t.onTree(x): (t.build(x); s.ceQuiSuit))
        b.objs[okey(o.schema, o.name)] = o
      for o in b.objs.values: (if o.k == oLuc: (let i = o.pf.find('\1'); o.pf = $ids.getOrDefault(parseInt(o.pf[0 ..< i])) & o.pf[i .. ^1]))
      if colls.len > 0:                # les colonnes xml(collection) suivent leur collection
        for o in b.objs.values: (if o.tbl != nil: (for c in o.tbl.cols: (if c.typ.id == tXml and c.typ.scale in colls: c.typ.scale = colls[c.typ.scale])))
      if not ouverte:
        b.restaure = Suite(chaine: e.chaine, guid: (if differentielle: e.guidBase else: e.guid), lsn: e.lsn, lsnBase: (if differentielle: 0'i64 else: e.lsn), instant: 0, ids: ids).ecrire
      # publication
      if mode == mPartage: monter()
      atomicDec srv.activeTx; enCours = false
      s.attendreCalme
      place()
      let v = findDb(nom)
      let k = lc(nom)
      if v != nil: srv.dbs.del k
      srv.dbs[k] = b
      srv.versions = false
      for i in countdown(b.secu.perms.high, 0):
        if b.secu.perms[i].cls == 'O': (if b.secu.perms[i].maj < 0: b.secu.perms[i].maj = -b.secu.perms[i].maj else: b.secu.perms.delete i)
      atomicInc srv.verSecu
      for x in srv.dbs.values: (if x.rcsi or x.snap: srv.versions = true)
      try: checkpoint()
      except SqlErr as x:
        srv.dbs.del k
        majGarde()
        if v != nil: srv.dbs[k] = v
        raise x
      let ms = max(1, int((getMonoTime() - t0).inMilliseconds))
      noterHisto("R", e.guid, nom, e.genre, $nowTicks(), s.ident.login, $ord(st.aOption("REPLACE")), $ord(ouverte), "")
      s.sink.info(3014, 1, 0, "RESTORE DATABASE successfully processed " & $total & " rows in " & formatFloat(ms / 1000, ffDecimal, 3) & " seconds.", st.line, "")
    finally: (if enCours: atomicDec srv.activeTx)
  s.sink.done(-1, 0)

# ---------------------------------------------------------------- recompactage
proc compacter(s: Sess, st: Stmt, court = false) =
  ## DBCC SHRINKDATABASE, SHRINKFILE, sp_atlas_compacter
  if s.tran > 0: raise err(8920, "Cannot perform a DBCC SHRINK operation inside a user transaction. Terminate the transaction and reissue the statement.")
  if pool.main == nil: raise err(5201, "DBCC SHRINKDATABASE: la base est en mémoire seule, il n'y a pas de fichier à recompacter.")
  let t0 = getMonoTime()
  exclusif:
    s.attendreCalme
    var b: Bilan
    if court:
      checkpoint(); b.avant = pool.main.n; b.libres = pool.main.freePages
      pool.main.raccourcir; sync(pool.main.f, srv.cfg.fsync); b.apres = pool.main.n
    else: b = recompacter(proc() =
      if attendent(): (s.dormir(0); s.attendreCalme)
      s.check)
    let r = mkRel("DbId i;FileId i;CurrentSize B;MinimumSize B;UsedPages B;EstimatedPages B;AvantMo f;ApresMo f;LignesMortes B;IndexRefaits i;MorceauxDeplaces B;Tours i;Ms B")
    let used = pool.main.n - pool.main.freePages
    r.rows.add @[iv(s.db.id), iv(1), iv(b.apres), iv(2), iv(used), iv(used), fv(round(b.avant * PageSize / 1048576, 2)), fv(round(b.apres * PageSize / 1048576, 2)),
      iv(b.mortes), iv(b.index), iv(b.morceaux), iv(b.tours), iv((getMonoTime() - t0).inMilliseconds)]
    s.sendRel(r)
  if st != nil: s.sink.info(2528, 1, 0, "DBCC execution completed. If DBCC printed error messages, contact your system administrator.", st.line, "")
