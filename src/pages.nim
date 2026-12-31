# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Pages de 8 Ko sur disque, cache à budget, segments de colonnes compressés, B+tree.
##
## Copie sur écriture : une page référencée par le dernier point de contrôle n'est jamais réécrite.
## Les modifications partent dans des pages libres ; le point de contrôle publie un nouveau
## catalogue en changeant l'en-tête (deux exemplaires alternés). Une coupure laisse donc toujours
## un état complet, auquel le journal ajoute les transactions validées depuis.
import std/[tables, algorithm, os, strutils, bitops, locks]
from std/unicode import nil
import valeurs, coeurs
when defined(posix): import std/posix
when defined(windows): import std/winlean

const
  PageSize* = 8192
  SegBits* = 12
  SegRows* = 1 shl SegBits        ## lignes par segment de colonne
  Groupe = 128 * PageSize         ## taille visée d'une écriture groupée

type
  Loc* = object
    off*: int64                   ## octet dans le fichier ; 0 = jamais écrit
    len*: int32
  PageFile* = ref object
    groupe*: int                  ## taille visée d'une écriture groupée ; 0 : Groupe
    f*: File
    path*: string
    n*: int                       ## pages du fichier
    used*: seq[uint64]            ## une page = un bit
    hint: int
    suivi*: bool                  ## fichier de données : compte les morceaux des pages neuves
    neuves: Table[int32, int32]   ## page écrite depuis le dernier point de contrôle -> morceaux encore utiles
    reads*, writes*, ios*: int
  TempSpace* = ref object         ## espace temporaire d'une session : fichier, quota, compteurs
    id*: int
    path*: string
    pf*: PageFile                 ## ouvert au premier débordement
    limit*: int                   ## octets ; 0 = sans limite
    user*, work*: int             ## octets occupés (mémoire et disque) : tables temporaires, tris et jointures
    peak*: int
    dead*: bool
  Reg = object                    ## inscription au cache ; se retire seule à la destruction
    idx: int32                    ## rang + 1
    temp, wrk: bool
    bytes, charge: int
    loc: Loc
    sp: TempSpace                 ## propriétaire ; nil pour une page du fichier de données
  PagedObj* {.inheritable.} = object
    reg: Reg
    loaded*, dirty*, hot*, pinned*: bool
    pins*: int                    ## conteneurs de lignes qui l'épinglent
  Paged* = ref PagedObj
  Pool* = object
    items: seq[ptr PagedObj]
    used*, limit*: int            ## octets ; limit 0 = sans limite
    hand: int
    evicted*, spilled*: int
    seuil: int                    ## annulation sur disque plein : pas de nouvel essai avant cette occupation
    main*: PageFile
    tempDir*: string
    shared*: TempSpace            ## objets volatils communs : ##tables, vues indexées, tables SCHEMA_ONLY
    tReads*, tWrites*: int        ## pages lues et écrites dans les espaces temporaires
  Paquet* = object                ## entiers serrés : lo + p[i] × dv, sur w octets chacun (0 : tous égaux à lo)
    lo*: int64
    dv*: uint64
    w*: int8
    p*: seq[uint8]
  ColK* = enum kInt, kFlt, kDict, kVal
  Seg* = ref object of PagedObj
    k*: ColK
    n*: int
    nul*: seq[uint8]              ## vide si serre et sans NULL
    serre*: bool                  ## tel qu'il vient du disque : entiers et rangs dans paq ; une modification l'ouvre
    paq*: Paquet                  ## kInt, kVal dense : les valeurs ; kDict : les rangs dans dict
    ints*: seq[int64]
    flts*: seq[float]
    codes*: seq[int32]
    txt*: string                  ## kDict serré, textes presque tous différents : bout à bout, au lieu de dict
    pos*: seq[uint32]             ## où commence chacun ; et la fin du dernier
    dict*: seq[ref string]
    dmap*: Table[string, int32]
    vals*: seq[Value]             ## kVal : valeurs, tant que dense est faux
    dense*: bool                  ## kVal : décimaux d'une même échelle (ech), gardés comme des entiers dans ints
    ech*: int
    main0*: bool
  ColData* = ref object
    k*: ColK
    ch*: seq[Seg]
    len*: int
    bin*, dt*, bit*, main*, pin*, shared*: bool
    coll*: int16                  ## collation des textes lus
  Bits* = object                  ## lignes vivantes, un bit par ligne
    w*: seq[uint64]
    len*: int
    locs*: seq[Loc]               ## une page = 65 536 lignes
    dirty*: seq[bool]
  Node* = ref object of PagedObj
    p*: string
    main1*: bool
  Tree* = ref object
    nodes*: seq[Node]
    free*: seq[int32]
    root*: int32
    height*, count*: int
    main*, shared*: bool

var
  pool*: Pool
  espace* {.threadvar.}: TempSpace     ## espace temporaire de la session en cours
  souple* {.threadvar.}: bool   ## annulation en cours : disque plein, on dépasse le budget plutôt que d'échouer
  lus* {.threadvar.}: int       ## pages lues sur disque par ce fil
template pret*(g: untyped): bool = atomicLoadN(addr g.loaded, ATOMIC_ACQUIRE)     ## contenu en mémoire, entièrement écrit
template chaud*(g: untyped) = (if not g.hot: g.hot = true)      ## sans écrire pour rien : la ligne de cache est partagée
template enPool(body: untyped) =
  acquire(vPool)
  try: body
  finally: release(vPool)

# ---------------------------------------------------------------- fichier
proc openPages*(path: string, fresh: bool): PageFile =
  result = PageFile(path: path)
  result.f = open(path, (if fresh or not fileExists(path): fmReadWrite else: fmReadWriteExisting), 0)
  result.n = max(2, int(getFileSize(result.f) div PageSize))
  result.hint = 2
  result.used = newSeq[uint64](result.n div 64 + 1)
  result.used[0] = 3                # en-têtes
proc syncSeul*(f: File) =
    ## ce que le système a reçu passe sur le disque
    when defined(posix): (if fsync(getFileHandle(f)) != 0: raise err(823, "The operating system returned an error while flushing the data file.", 24))
    elif defined(windows): (if flushFileBuffers(winlean.get_osfhandle(cint(getFileHandle(f)))) == 0: raise err(823, "The operating system returned an error while flushing the data file.", 24))
proc sync*(f: File, really: bool) =
  flushFile(f)
  if really: syncSeul(f)
proc isUsed(p: PageFile, i: int): bool {.inline.} = i shr 6 < p.used.len and (p.used[i shr 6] and (1'u64 shl (i and 63))) != 0
proc mark*(p: PageFile, first, n: int) =
  while p.used.len * 64 < first + n: p.used.add 0
  for i in first ..< first + n: p.used[i shr 6] = p.used[i shr 6] or (1'u64 shl (i and 63))
proc unmark(p: PageFile, first, n: int) =
  for i in first ..< first + n: p.used[i shr 6] = p.used[i shr 6] and not (1'u64 shl (i and 63))
  p.hint = min(p.hint, first)
proc freed*(p: PageFile) = (p.hint = 2; p.neuves.clear)
proc compte(p: PageFile, l: Loc) =
  for g in int(l.off div PageSize) .. int((l.off + l.len + 3) div PageSize): inc p.neuves.mgetOrPut(g.int32, 0)
proc oublie(p: PageFile, l: Loc) =
  ## morceau remplacé ou abandonné. Une page que le dernier point de contrôle référence n'est pas touchée.
  for g in int(l.off div PageSize) .. int((l.off + l.len + 3) div PageSize):
    var vide = false
    p.neuves.withValue(g.int32, n):
      dec n[]
      vide = n[] <= 0
    if vide: (p.neuves.del g.int32; p.unmark(g, 1))
proc alloc*(p: PageFile, n: int): int =
  ## première suite de n pages libres ; agrandit le fichier au besoin
  var i = p.hint
  var run = 0
  if n == 1:
    while i < p.n and (i and 63) == 0 and p.used[i shr 6] == high(uint64): i += 64
  while i < p.n:
    if (i and 63) == 0 and i shr 6 < p.used.len and p.used[i shr 6] == high(uint64): (run = 0; i += 64; continue)
    if p.isUsed(i): run = 0
    else:
      inc run
      if run == n:
        result = i - n + 1
        p.mark(result, n)
        if n <= 2 or result == p.hint: p.hint = i + 1
        return
    inc i
  result = p.n - run                # prolonge la dernière suite libre
  p.n = result + n
  p.mark(result, n)
  p.hint = p.n
func sum32(p: pointer, n: int): uint32 =
  var h = 0x9E3779B97F4A7C15'u64 xor uint64(n)
  let a = cast[ptr UncheckedArray[byte]](p)
  var i = 0
  while i + 8 <= n:
    var x: uint64
    copyMem(addr x, addr a[i], 8)
    h = (h xor x) * 0xff51afd7ed558ccd'u64
    h = h xor (h shr 32)
    i += 8
  while i < n: (h = (h xor a[i].uint64) * 0x100000001b3'u64; inc i)
  uint32(h xor (h shr 29))
when defined(panne):
  import std/strutils as su
  var restant = parseInt(getEnv("PANNE", "0"))
  proc panne*(p: PageFile, off: int64, s: string) =
    ## essais : arrêt brutal à la n-ième écriture, laissée à moitié faite
    if restant > 0:
      dec restant
      if restant == 0:
        p.f.setFilePos(off); discard p.f.writeBuffer(unsafeAddr s[0], s.len div 2); flushFile(p.f)
        exitnow(9)
proc writeAt*(p: PageFile, off: int64, s: string) =
  when defined(panne): (if not p.path.contains("tempdb"): p.panne(off, s))
  try:
    acquire(vFic)
    try:
      p.f.setFilePos(off)
      if p.f.writeBuffer(unsafeAddr s[0], s.len) != s.len: raise newException(IOError, "écriture incomplète")
    finally: release(vFic)
  except IOError: raise err(1105, "Could not allocate space or write to the data file '" & p.path & "': " & getCurrentExceptionMsg() & ".", 17)
  p.writes += (s.len + PageSize - 1) div PageSize; inc p.ios
proc readAt*(p: PageFile, l: Loc): string =
  ## lit les pages qui couvrent le morceau et vérifie sa somme de contrôle
  let first = l.off div PageSize
  let last = (l.off + l.len + 3) div PageSize
  var ok = false
  result = newString(l.len.int + 4)
  when defined(posix):
    # lecture positionnée : plusieurs fils lisent le même fichier en même temps
    var k = 0
    while k < result.len:
      let g = pread(getFileHandle(p.f), addr result[k], result.len - k, Off(l.off + k))
      if g < 0 and errno == EINTR: continue
      if g <= 0: break
      k += g
    ok = k == result.len
  else:
    acquire(vFic)
    try:
      p.f.setFilePos(l.off)
      ok = p.f.readBuffer(addr result[0], result.len) == result.len
    except IOError: discard
    finally: release(vFic)
  let np = int(last - first + 1)
  atomicInc p.reads, np; atomicInc p.ios; lus += np
  if ok:
    var h: uint32
    copyMem(addr h, addr result[l.len], 4)
    ok = h == sum32(addr result[0], l.len)
  if not ok: raise err(824, "SQL Server detected a logical consistency-based I/O error: incorrect checksum. It occurred during a read of page (1:" & $first & ") in file '" & p.path & "'.", 24)
  result.setLen l.len
proc putPieces*(p: PageFile, ps: openArray[string], seuls = false): seq[Loc] =
  ## range les morceaux à la suite, par écritures groupées ; chacun commence sur 8 octets.
  ## seuls : jamais deux morceaux dans la même page (fichiers temporaires, où chaque morceau est libéré séparément)
  result = newSeq[Loc](ps.len)
  var i = 0
  while i < ps.len:
    var buf = ""
    let a = i
    while i < ps.len and (i == a or buf.len + ps[i].len + 12 <= (if p.groupe > 0: p.groupe else: Groupe)):
      if seuls or ps[i].len + 4 > PageSize div 2 or buf.len mod PageSize + ps[i].len + 4 > PageSize: (while buf.len mod PageSize != 0: buf.setLen ((buf.len + PageSize - 1) div PageSize) * PageSize)
      while buf.len mod 8 != 0: buf.add '\0'
      result[i] = Loc(off: buf.len.int64, len: ps[i].len.int32)
      buf.add ps[i]
      var h = sum32((if ps[i].len > 0: unsafeAddr ps[i][0] else: nil), ps[i].len)
      let o = buf.len
      buf.setLen o + 4
      copyMem(addr buf[o], addr h, 4)
      inc i
    let np = (buf.len + PageSize - 1) div PageSize
    buf.setLen np * PageSize
    let pg = p.alloc(np)
    try: p.writeAt(pg.int64 * PageSize, buf)
    except SqlErr as e: (p.unmark(pg, np); raise e)
    for k in a ..< i:
      result[k].off += pg.int64 * PageSize
      if p.suivi: p.compte(result[k])
proc derniere*(p: PageFile): int =
  ## dernière page occupée
  result = p.n - 1
  while result > 1 and not p.isUsed(result): dec result
proc raccourcir*(p: PageFile) =
  ## rend au système les pages libres de la fin
  let n = p.derniere + 1
  if n >= p.n: return
  when defined(windows):
    p.f.setFilePos(n * PageSize)
    if setEndOfFile(winlean.get_osfhandle(cint(getFileHandle(p.f)))) == 0: return
  else: (if ftruncate(getFileHandle(p.f), Off(n * PageSize)) != 0: return)
  p.n = n
  p.hint = min(p.hint, n)
proc markLoc*(p: PageFile, l: Loc) =
  if l.off > 0: (let a = int(l.off div PageSize); p.mark(a, int((l.off + l.len + 3) div PageSize) - a + 1))

# ---------------------------------------------------------------- cache
proc utilise(): int {.inline.} = atomicLoadN(addr pool.used, ATOMIC_RELAXED)
proc leave(r: var Reg) =
  ## vPool est tenu
  if r.idx > 0:
    let i = r.idx - 1
    let last = pool.items.pop
    if i < pool.items.len: (pool.items[i] = last; last.reg.idx = i + 1)
    atomicDec pool.used, r.bytes
    r.idx = 0; r.bytes = 0
proc dropPages(r: Reg) =
  ## vPool est tenu
  if r.temp and r.loc.off > 0 and r.sp != nil and not r.sp.dead and r.sp.pf != nil:
    let a = int(r.loc.off div PageSize)
    r.sp.pf.unmark(a, int((r.loc.off + r.loc.len + 3) div PageSize) - a + 1)
  elif not r.temp and r.loc.off > 0 and pool.main != nil: pool.main.oublie(r.loc)
proc `=destroy`(r: Reg) =
  if r.idx > 0 or r.loc.off > 0:
    enPool:
      if r.idx > 0: leave(cast[ptr Reg](unsafeAddr r)[])
      if r.loc.off > 0: r.dropPages
  if r.sp != nil:
    if r.charge != 0: (if r.wrk: atomicDec r.sp.work, r.charge else: atomicDec r.sp.user, r.charge)
    `=destroy`(r.sp)
proc `=copy`(a: var Reg, b: Reg) {.error.}
proc loc*(p: Paged): Loc {.inline.} = p.reg.loc
proc inMain*(p: Paged): bool {.inline.} = p.reg.loc.off > 0 and not p.reg.temp
proc setLoc*(p: Paged, l: Loc, temp = false) =
  if p.reg.loc.off > 0:
    enPool: p.reg.dropPages
  p.reg.loc = l; p.reg.temp = temp
proc owner*(p: Paged, work = false, shared = false) {.inline.} =
  ## rattache l'objet à l'espace temporaire de la session en cours
  p.reg.sp = (if shared: pool.shared else: espace); p.reg.wrk = work
proc charge(p: Paged) =
  let sp {.cursor.} = p.reg.sp
  if sp == nil: return
  let d = p.reg.bytes - p.reg.charge
  if d > 0:
    p.reg.charge += d
    if p.reg.wrk: atomicInc sp.work, d else: atomicInc sp.user, d
    let v = atomicLoadN(addr sp.work, ATOMIC_RELAXED) + atomicLoadN(addr sp.user, ATOMIC_RELAXED)
    if v > atomicLoadN(addr sp.peak, ATOMIC_RELAXED): atomicStoreN(addr sp.peak, v, ATOMIC_RELAXED)
proc account*(p: Paged, bytes: int) {.inline.} =
  atomicInc pool.used, bytes - p.reg.bytes
  p.reg.bytes = bytes
  if p.reg.sp != nil: p.charge
proc grow*(p: Paged, d: int) {.inline.} =
  atomicInc pool.used, d; p.reg.bytes += d
  if p.reg.sp != nil: p.charge
method encode*(p: Paged): string {.base.} = discard
method unload*(p: Paged) {.base.} = discard
method isMain*(p: Paged): bool {.base.} = false
proc newSpace*(id: int, limit = 0): TempSpace =
  TempSpace(id: id, limit: limit, path: (if pool.tempDir == "": "" else: pool.tempDir / ("session-" & $id & ".sdb")))
proc file(sp: TempSpace): PageFile =
  if sp.pf == nil: sp.pf = openPages(sp.path, true)
  sp.pf
proc close*(sp: TempSpace) =
  ## fin de session : le fichier disparaît, quoi qu'il reste dedans
  if sp == nil or sp.dead: return
  sp.dead = true
  if sp.pf != nil:
    sp.pf.f.close
    try: removeFile(sp.path) except OSError: discard
    sp.pf = nil
var rendu: int64                  ## mémoire du processus après la dernière restitution
when defined(linux):
  proc malloc_trim(garde: csize_t): cint {.importc, header: "<malloc.h>".}
  proc residente(): int64 =
    ## octets que le processus occupe vraiment
    try: (let f = open("/proc/self/statm"); result = parseBiggestInt(f.readLine.split(' ')[1]) * 4096; f.close)
    except IOError, ValueError, OSError: discard
  proc rendreAuSysteme() = discard malloc_trim(0)
elif defined(windows):
  type Compteurs = object         ## PROCESS_MEMORY_COUNTERS
    cb, defauts: uint32
    pointe, presente: csize_t
    autres: array[4, csize_t]
    engagee, pointeEngagee: csize_t
  proc processus(): pointer {.importc: "GetCurrentProcess", stdcall, dynlib: "kernel32".}
  proc compter(h: pointer, c: ptr Compteurs, n: uint32): int32 {.importc: "K32GetProcessMemoryInfo", stdcall, dynlib: "kernel32".}
  proc heapmin(): cint {.importc: "_heapmin", header: "<malloc.h>".}
  proc residente(): int64 =
    ## mémoire engagée par le processus : Windows peut en avoir retiré une part de la mémoire vive, elle compte quand même
    var c: Compteurs
    c.cb = sizeof(c).uint32
    if compter(processus(), addr c, c.cb) != 0: result = max(c.engagee, c.presente).int64
  proc rendreAuSysteme() = discard heapmin()
elif defined(macosx):
  {.emit: """/*INCLUDESECTION*/
#include <mach/mach.h>
#include <malloc/malloc.h>
""".}
  proc residente(): int64 =
    ## l'empreinte que montre le Moniteur d'activité
    {.emit: """
    task_vm_info_data_t v;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&v, &n) == KERN_SUCCESS) `result` = (NI64)v.phys_footprint;
    """.}
  proc rendreAuSysteme() = {.emit: "malloc_zone_pressure_relief(NULL, 0);".}
else:
  proc residente(): int64 = 0
  proc rendreAuSysteme() = discard
var ecart: int                    ## octets occupés sans être inscrits au cache : arrondis et trous de l'allocateur, catalogue, travail en cours
const EcartMin = 256 shl 20       ## sous cette limite de cache, inutile d'être si précis
proc permis(): int {.inline.} = pool.limit - atomicLoadN(addr ecart, ATOMIC_RELAXED)
proc fixerLimite*(n: int) =
  pool.limit = n
  ecart = (if n >= EcartMin: n div 16 else: 0)
proc mesurer() =
  ## la limite vaut pour tout ce que le serveur occupe : le cache se fait plus petit de ce qu'il ne compte pas. Au-delà d'un quart, il
  ## évincerait tout sans rien y gagner
  if pool.limit < EcartMin: return
  var r = residente()
  if r == 0: return
  if r - utilise() > max(pool.limit div 12, 200_000_000) and r > rendu + pool.limit div 40:
    # l'allocateur garde pour lui ce qui a été libéré par petits morceaux : le rendre au système
    rendreAuSysteme()
    r = residente()
    rendu = r
  elif r < rendu: rendu = r
  atomicStoreN(addr ecart, max(0, min(int(r) - utilise(), pool.limit div 4)), ATOMIC_RELAXED)
proc restituer*() =
  ## après un gros travail
  if pool.limit >= EcartMin: mesurer()
  else:
    let r = residente()
    if r - utilise() > 500_000_000 and r > rendu + 200_000_000: (rendreAuSysteme(); rendu = residente())
    elif r < rendu: rendu = r
proc evictSeul(need: int) =
  ## le monde est arrêté
  if pool.limit <= 0 or utilise() + need <= permis(): return
  mesurer()
  if utilise() + need <= permis(): return
  if souple and utilise() + need < pool.seuil: return
  let goal = max(0, permis() - need - pool.limit div 16)
  if pool.tempDir == "" and pool.main == nil: return      # mémoire seule
  var vict: seq[Paged]
  var bytes = 0
  var seen = 0
  let n = pool.items.len
  while utilise() - bytes > goal and seen < 2 * n:
    if pool.hand >= pool.items.len: pool.hand = 0
    let q {.cursor.} = cast[Paged](pool.items[pool.hand])
    inc pool.hand; inc seen
    if q.pinned or q.pins > 0 or not q.loaded: continue
    if q.hot: (q.hot = false; continue)
    if q.reg.bytes == 0: continue
    if (q.reg.sp == nil or q.reg.sp.dead or q.reg.sp.path == "") and not (q.isMain and pool.main != nil): continue     # nulle part où l'écrire
    vict.add q; bytes += q.reg.bytes; q.pinned = true
  var rate: SqlErr
  try:
    var spaces: seq[TempSpace]
    for q in vict: (if q.reg.sp != nil and q.reg.sp notin spaces: spaces.add q.reg.sp)
    for k in -1 ..< spaces.len:            # d'abord le fichier de données, puis chaque espace temporaire
      var ps: seq[string]
      var qs: seq[Paged]
      proc flush() =
        if ps.len == 0: return
        if k < 0:
          let ls = pool.main.putPieces(ps)
          for i, q in qs: (q.setLoc(ls[i]); q.dirty = false)
        else:
          let f = spaces[k].file
          let w0 = f.writes
          let ls = f.putPieces(ps, seuls = true)
          atomicInc pool.tWrites, f.writes - w0
          for i, q in qs: (q.setLoc(ls[i], true); q.dirty = false)
        pool.spilled += ps.len
        ps = @[]; qs = @[]
      var sz = 0
      for q in vict:
        let m = q.isMain and pool.main != nil
        if (q.dirty or q.reg.loc.off == 0) and (if k < 0: m else: not m and q.reg.sp == spaces[k]):
          ps.add q.encode; qs.add q; sz += ps[^1].len
          if sz > Groupe: (flush(); sz = 0)
      flush()
  except SqlErr as e: rate = e
  for q in vict:
    q.pinned = false
    if q.dirty or q.reg.loc.off == 0: continue       # n'a pas pu être écrite
    q.unload; q.loaded = false
    enPool: q.reg.leave
    inc pool.evicted
  if rate != nil:
    if not souple: raise rate
    pool.seuil = utilise() + need + 4_000_000
proc evict*(need: int) =
  ## horloge : une page touchée depuis le dernier passage a droit à un tour de plus.
  ## Point sûr : l'appelant ne tient aucune adresse dans une page non épinglée.
  souffler()
  if pool.limit <= 0 or utilise() + need <= permis(): return
  arreter()
  try: (evictSeul(need); mesurer())
  finally: repartir()
proc dropClean*() =
  ## vide le cache (DBCC DROPCLEANBUFFERS) : la prochaine lecture viendra du disque
  let l = pool.limit
  pool.limit = 1
  for i in 0 ..< pool.items.len: pool.items[i].hot = false
  evict(0)
  pool.limit = l
proc cached*(): int = pool.items.len
proc freePages*(p: PageFile): int = (for w in p.used: result -= countSetBits(w)); result += p.n
proc inscrire*(p: Paged, bytes: int) =
  ## inscrit au cache un contenu entièrement écrit, sans évincer
  let c0 = p.reg.charge
  if p.reg.idx == 0:
    enPool:
      pool.items.add cast[ptr PagedObj](p)
      p.reg.idx = pool.items.len.int32
  p.account(bytes)
  p.hot = true
  atomicStoreN(addr p.loaded, true, ATOMIC_RELEASE)
  let sp {.cursor.} = p.reg.sp
  if sp != nil and sp.limit > 0 and p.reg.charge > c0 and sp.work + sp.user > sp.limit:
    raise err(1105, "Could not allocate space for object 'temporary storage' in database 'tempdb' because the limit of the session (" & $(sp.limit div 1048576) & " MB) is reached.", 17, 2)
proc enter*(p: Paged, bytes: int) =
  evict(bytes)
  p.inscrire(bytes)
template charger*(p: Paged, taille: int, body: untyped) =
  ## p a été évincée : body la relit. La place est faite avant, car on ne peut pas évincer en tenant le verrou de page.
  evict(max(taille, 4 * p.reg.loc.len.int))
  let v = verrouPage(cast[pointer](p))
  acquire(v[])
  try:
    if not pret(p): body
  finally: release(v[])
proc fetch*(p: Paged): string =
  if not p.reg.temp: return pool.main.readAt(p.reg.loc)
  let f = p.reg.sp.pf
  let r0 = f.reads
  result = f.readAt(p.reg.loc)
  atomicInc pool.tReads, f.reads - r0

# ---------------------------------------------------------------- petites écritures
proc wI*(s: var string, x: int64) =
  var u = cast[uint64]((x shl 1) xor (x shr 63))
  if u < 128: (s.add chr(int(u)); return)
  while u >= 128: s.add chr(int(u and 127) or 128); u = u shr 7
  s.add chr(int(u))
proc wS*(s: var string, x: string) = s.wI x.len; s.add x
proc wV*(s: var string, v: Value) =
  let marque = v.aux > 1 and v.kind != vDto and (v.kind != vStr or (v.aux and 0x7000) != 0)       # valeur de sql_variant
  s.add chr(ord(v.kind) or (if v.kind == vInt and v.aux == 1: 16 else: 0) or (if marque: 32 else: 0))
  if marque: s.wI v.aux
  case v.kind
  of vNull: discard
  of vInt, vDT: s.wI v.i
  of vDto: s.wI v.i; s.wI v.aux
  of vFloat: (var b = newString(8); copyMem(addr b[0], unsafeAddr v.f, 8); s.add b)
  of vDec: s.wS $v.d
  of vStr, vBin: s.wS v.s[]
type Rd* = object
  s*: string
  i*: int
proc rI*(r: var Rd): int64 =
  var u = 0'u64
  var sh = 0
  while true:
    let b = r.s[r.i].uint64; inc r.i
    u = u or ((b and 127) shl sh); sh += 7
    if b < 128: break
  cast[int64](u shr 1) xor -cast[int64](u and 1)
proc rS*(r: var Rd): string = (let n = r.rI.int; result = r.s[r.i ..< r.i + n]; r.i += n)
proc rV*(r: var Rd): Value =
  let b = r.s[r.i].ord; inc r.i
  let aux = (if (b and 32) != 0: r.rI.int16 else: 0'i16)
  result = case Kind(b and 15)
    of vNull: Null
    of vInt: (if (b and 16) != 0: bv(r.rI != 0) else: iv(r.rI))
    of vDT: dtv(r.rI)
    of vDto: (let i = r.rI; Value(kind: vDto, i: i, aux: r.rI.int16))
    of vFloat: (var f: float; copyMem(addr f, addr r.s[r.i], 8); r.i += 8; fv(f))
    of vDec: dv(parseDec(r.rS))
    of vStr: sv(r.rS)
    of vBin: binv(r.rS)
  if aux != 0: result.aux = aux
proc packInts(s: var string, v: seq[int64], nul: seq[uint8]) =
  ## écart au minimum, sur 0, 1, 2, 4 ou 8 octets
  var lo = high(int64)
  var hi = low(int64)
  for i, x in v: (if nul[i] == 0: (lo = min(lo, x); hi = max(hi, x)))
  if lo > hi: (lo = 0; hi = 0)
  var d = cast[uint64](hi) - cast[uint64](lo)
  # dates : multiples d'un jour ou d'une seconde
  var dv = 1'u64
  if d > 4294967295'u64:
    for q in [864_000_000_000'u64, 10_000_000'u64]:
      var ok = true
      for i, x in v: (if nul[i] == 0 and (cast[uint64](x) - cast[uint64](lo)) mod q != 0: (ok = false; break))
      if ok: (dv = q; d = d div q; break)
  let w = if d == 0: 0 elif d < 256: 1 elif d < 65536: 2 elif d < 4294967296'u64: 4 else: 8
  s.wI lo; s.add chr(w or (if dv == 1: 0 elif dv == 10_000_000: 16 else: 32))
  if w == 0: return
  let o = s.len
  s.setLen o + w * v.len
  for i, x in v:
    var u = if nul[i] == 0: (cast[uint64](x) - cast[uint64](lo)) div dv else: 0'u64
    copyMem(addr s[o + i * w], addr u, w)       # petit-boutiste
proc lirePaquet(r: var Rd, n: int): Paquet =
  ## les entiers restent serrés en mémoire comme sur disque ; ils se déplient à la lecture
  result.lo = r.rI
  let b = r.s[r.i].ord; inc r.i
  result.w = int8(b and 15)
  result.dv = (if (b and 16) != 0: 10_000_000'u64 elif (b and 32) != 0: 864_000_000_000'u64 else: 1'u64)
  let k = result.w.int * n
  if k > 0:
    result.p = newSeqUninit[uint8](k)
    copyMem(addr result.p[0], addr r.s[r.i], k)
    r.i += k
proc un*(q: Paquet, i: int): int64 {.inline.} =
  ## l'entier de rang i
  template mot(t: typedesc): int64 = (block:
    var u {.noinit.}: t
    copyMem(addr u, unsafeAddr q.p[i * sizeof(t)], sizeof(t))
    cast[int64](cast[uint64](q.lo) + uint64(u) * q.dv))
  case q.w
  of 0: q.lo
  of 1: mot(uint8)
  of 2: mot(uint16)
  of 4: mot(uint32)
  else: mot(uint64)
proc deplier*[T](q: Paquet, a, n: int, but: ptr UncheckedArray[T]) =
  ## les entiers a ..< a + n
  {.push checks: off.}
  let (lo, dv) = (cast[uint64](q.lo), q.dv)
  template each(t: typedesc) =
    let p = cast[ptr UncheckedArray[t]](unsafeAddr q.p[a * sizeof(t)])
    if dv == 1: (for i in 0 ..< n: but[i] = cast[T](lo + uint64(p[i])))
    else: (for i in 0 ..< n: but[i] = cast[T](lo + uint64(p[i]) * dv))
  if n > 0:
    case q.w
    of 0: (for i in 0 ..< n: but[i] = cast[T](lo))
    of 1: each(uint8)
    of 2: each(uint16)
    of 4: each(uint32)
    else: each(uint64)
  {.pop.}
proc choisir*[T](q: Paquet, sel: ptr UncheckedArray[int32], n: int, but: ptr UncheckedArray[T]) =
  ## les entiers dont sel donne les rangs
  {.push checks: off.}
  let (lo, dv) = (cast[uint64](q.lo), q.dv)
  template each(t: typedesc) =
    let p = cast[ptr UncheckedArray[t]](unsafeAddr q.p[0])
    if dv == 1: (for i in 0 ..< n: but[i] = cast[T](lo + uint64(p[sel[i]])))
    else: (for i in 0 ..< n: but[i] = cast[T](lo + uint64(p[sel[i]]) * dv))
  if n > 0:
    case q.w
    of 0: (for i in 0 ..< n: but[i] = cast[T](lo))
    of 1: each(uint8)
    of 2: each(uint16)
    of 4: each(uint32)
    else: each(uint64)
  {.pop.}
proc deplies(q: Paquet, n: int): seq[int64] =
  result = newSeqUninit[int64](n)
  if n > 0: q.deplier(0, n, cast[ptr UncheckedArray[int64]](addr result[0]))
proc serrer(xs: seq[int64], nul: seq[uint8]): Paquet =
  var s: string
  s.packInts(xs, nul)
  var r = Rd(s: s, i: 0)
  result = r.lirePaquet(xs.len)

# ---------------------------------------------------------------- segments de colonne
proc cost(v: Value): int {.inline.} = 17 + (if v.kind in {vStr, vBin}: v.s[].len + 40 elif v.kind == vDec: 48 else: 0)
proc nbTextes*(g: Seg): int {.inline.} = (if g.pos.len > 0: g.pos.len - 1 else: g.dict.len)
proc texte*(g: Seg, k: int): ref string {.inline.} =
  if g.pos.len == 0: return g.dict[k]
  let (a, b) = (g.pos[k].int, g.pos[k + 1].int)
  new result
  result[] = newStringUninit(b - a)
  if b > a: copyMem(addr result[][0], unsafeAddr g.txt[a], b - a)
proc size(g: Seg): int =
  result = g.nul.len + g.paq.p.len + g.ints.len * 8 + g.flts.len * 8 + g.codes.len * 4 + g.txt.len + g.pos.len * 4 + 200
  for s in g.dict: result += s[].len + 40
  for v in g.vals: result += v.cost
method isMain*(g: Seg): bool = g.main0
method encode*(g: Seg): string =
  result.add chr(ord(g.k))
  result.wI g.n
  var any = false
  if g.serre:
    # les tableaux ouverts, le temps d'écrire
    let o = Seg(k: g.k, n: g.n, nul: g.nul, dict: g.dict, flts: g.flts, dense: g.dense, ech: g.ech)
    o.nul.setLen g.n
    if g.pos.len > 0: (o.dict = @[]; for k in 0 ..< g.nbTextes: o.dict.add g.texte(k))
    if g.k == kDict: (o.codes = newSeqUninit[int32](g.n); (if g.n > 0: g.paq.deplier(0, g.n, cast[ptr UncheckedArray[int32]](addr o.codes[0])))) elif g.k == kInt or g.dense: o.ints = g.paq.deplies(g.n)
    elif g.k == kVal: o.vals = g.vals
    return o.encode
  for x in g.nul: (if x != 0: (any = true; break))
  result.add (if any: '\1' else: '\0')
  if any:
    let o = result.len
    result.setLen o + (g.n + 7) div 8
    for i, x in g.nul: (if x != 0: result[o + i div 8] = chr(result[o + i div 8].ord or (1 shl (i and 7))))
  case g.k
  of kInt: result.packInts(g.ints, g.nul)
  of kFlt:
    let o = result.len
    result.setLen o + 8 * g.n
    if g.n > 0: copyMem(addr result[o], addr g.flts[0], 8 * g.n)
  of kDict:
    # seules les chaînes encore employées sont écrites
    var map = newSeq[int32](g.dict.len)
    var ds: seq[int32]
    var cs = newSeq[int64](g.n)
    for i in 0 ..< g.n:
      if g.nul[i] == 0:
        let c = g.codes[i]
        if map[c] == 0: (ds.add c; map[c] = ds.len.int32)
        cs[i] = map[c] - 1
    result.wI ds.len
    for c in ds: result.wI g.dict[c][].len
    for c in ds: result.add g.dict[c][]
    result.packInts(cs, g.nul)
  of kVal:
    # décimaux de même échelle tenant sur 63 bits : rangés comme des entiers
    if g.dense:
      result.add '\1'
      result.wI g.ech
      result.packInts(g.ints, g.nul)
      return
    var sc = -1
    var ok = true
    for i, v in g.vals:
      if g.nul[i] != 0: continue
      if v.kind != vDec or v.d.hi != 0 or v.d.lo > uint64(high(int64)) or (sc >= 0 and v.d.scale != sc): (ok = false; break)
      sc = v.d.scale
    result.add (if ok: '\1' else: '\0')
    if ok:
      var xs = newSeq[int64](g.n)
      for i, v in g.vals: (if g.nul[i] == 0: xs[i] = (if v.d.neg: -int64(v.d.lo) else: int64(v.d.lo)))
      result.wI max(sc, 0)
      result.packInts(xs, g.nul)
    else: (for i, v in g.vals: (if g.nul[i] == 0: result.wV v))
proc decode(g: Seg, bin: bool, s: sink string) =
  var r = Rd(s: s, i: 1)
  g.n = r.rI.int
  let any = r.s[r.i] == '\1'; inc r.i
  g.serre = true
  if any:
    g.nul = newSeqOfCap[uint8](g.n); g.nul.setLen g.n
    for i in 0 ..< g.n: g.nul[i] = uint8((r.s[r.i + i div 8].ord shr (i and 7)) and 1)
    r.i += (g.n + 7) div 8
  case g.k
  of kInt: g.paq = r.lirePaquet(g.n)
  of kFlt: (g.flts = newSeq[float](g.n); (if g.n > 0: copyMem(addr g.flts[0], addr r.s[r.i], 8 * g.n)))
  of kDict:
    var ls = newSeq[int](r.rI.int)
    for x in ls.mitems: x = r.rI.int
    # presque tous différents : une seule zone de texte, au lieu d'une allocation chacun
    if ls.len > 16 and ls.len > g.n div 2:
      var t = 0
      g.pos = newSeqUninit[uint32](ls.len + 1)
      for i, x in ls: (g.pos[i] = t.uint32; t += x)
      g.pos[^1] = t.uint32
      g.txt = r.s[r.i ..< r.i + t]; r.i += t
      ls.setLen 0
    g.dict = newSeqOfCap[ref string](ls.len)
    for x in ls:
      var q: ref string
      new q
      q[] = r.s[r.i ..< r.i + x]; r.i += x
      g.dict.add q
    g.paq = r.lirePaquet(g.n)
  of kVal:
    let ok = r.s[r.i] == '\1'; inc r.i
    if ok:
      g.ech = r.rI.int
      g.paq = r.lirePaquet(g.n)
      g.dense = true
    else:
      g.vals = newSeq[Value](g.n)
      for i in 0 ..< g.n: (if not any or g.nul[i] == 0: g.vals[i] = r.rV)
method unload*(g: Seg) =
  g.nul = @[]; g.ints = @[]; g.flts = @[]; g.codes = @[]; g.dict = @[]; g.txt = ""; g.pos = @[]; g.vals = @[]; g.dense = false; g.serre = false; g.paq = Paquet()
  g.dmap = initTable[string, int32]()
proc bring(g: Seg, bin: bool) =
  charger(g, 4096):
    let s = g.fetch
    g.decode(bin, s)
    g.inscrire(g.size)
proc decimal*(x: int64, ech: int): Value {.inline.} = dv(Dec(neg: x < 0, lo: (if x < 0: 0'u64 - cast[uint64](x) else: cast[uint64](x)), scale: ech))
proc get*(c: ColData, i: int): Value {.inline.} =
  let g {.cursor.} = c.ch[i shr SegBits]
  if not pret(g): g.bring(c.bin)
  chaud(g)
  let j = i and (SegRows - 1)
  if g.nul.len > 0 and g.nul[j] != 0: return Null
  template entier(): int64 = (if g.serre: g.paq.un(j) else: g.ints[j])
  template rang(): int = (if g.serre: g.paq.un(j).int else: g.codes[j].int)
  case c.k
  of kInt:
    if c.dt: Value(kind: vDT, i: entier()) elif c.bit: Value(kind: vInt, i: entier(), aux: 1) else: Value(kind: vInt, i: entier())
  of kFlt: Value(kind: vFloat, f: g.flts[j])
  of kDict: (if c.bin: Value(kind: vBin, s: g.texte(rang())) else: Value(kind: vStr, aux: c.coll, s: g.texte(rang())))
  of kVal: (if g.dense: decimal(entier(), g.ech) else: g.vals[j])
proc serrer(g: Seg) =
  ## segment plein : entiers sur aussi peu d'octets que possible ; des décimaux de même échelle deviennent des entiers
  if g.serre or not g.loaded: return
  if g.k == kInt:
    g.paq = serrer(g.ints, g.nul); g.ints = @[]; g.serre = true
    g.account(g.size)
    return
  if g.k == kDict:
    var xs = newSeqUninit[int64](g.n)
    for i in 0 ..< g.n: xs[i] = g.codes[i]
    g.paq = serrer(xs, g.nul); g.codes = @[]; g.serre = true
    if g.dict.len > 16 and g.dict.len > g.n div 2:
      var t = 0
      g.pos = newSeqUninit[uint32](g.dict.len + 1)
      for i, x in g.dict: (g.pos[i] = t.uint32; t += x[].len)
      g.pos[^1] = t.uint32
      g.txt = newStringOfCap(t)
      for x in g.dict: g.txt.add x[]
      g.dict = @[]
    g.account(g.size)
    return
  if g.k != kVal or g.dense: return
  var sc = -1
  for i, v in g.vals:
    if g.nul[i] != 0: continue
    if v.kind != vDec or v.d.hi != 0 or v.d.lo > uint64(high(int64)) or sc >= 0 and v.d.scale != sc: return
    sc = v.d.scale
  var xs = newSeq[int64](g.n)
  for i, v in g.vals: (if g.nul[i] == 0: xs[i] = (if v.d.neg: -int64(v.d.lo) else: int64(v.d.lo)))
  g.paq = serrer(xs, g.nul); g.vals = @[]; g.ech = max(sc, 0); g.dense = true; g.serre = true
  g.account(g.size)
proc ouvrir(g: Seg) =
  ## avant une modification : une case par valeur
  if not g.serre: return
  g.nul.setLen g.n
  case g.k
  of kInt: g.ints = g.paq.deplies(g.n)
  of kDict:
    g.codes = newSeq[int32](g.n)
    if g.n > 0: g.paq.deplier(0, g.n, cast[ptr UncheckedArray[int32]](addr g.codes[0]))
    if g.pos.len > 0:
      g.dict = newSeqOfCap[ref string](g.nbTextes + 1)
      for k in 0 ..< g.nbTextes: g.dict.add g.texte(k)
      g.txt = ""; g.pos = @[]
  of kVal:
    if g.dense:
      g.vals = newSeq[Value](g.n)
      for i in 0 ..< g.n: (if g.nul[i] == 0: g.vals[i] = decimal(g.paq.un(i), g.ech))
      g.dense = false
  of kFlt: discard
  g.paq = Paquet(); g.serre = false
  g.account(g.size)
proc epingler*(c: ColData, sg: int) =
  ## charge le segment sg et l'empêche de quitter la mémoire, jusqu'à liberer
  let g {.cursor.} = c.ch[sg]
  atomicInc g.pins
  if not pret(g): (try: g.bring(c.bin) except SqlErr as e: (atomicDec g.pins; raise e))
  chaud(g)
proc liberer*(c: ColData, sg: int) = atomicDec c.ch[sg].pins
proc code(g: Seg, v: Value): int32 =
  if g.dmap.len == 0 and g.dict.len > 0: (for i, s in g.dict: g.dmap[s[]] = i.int32)
  let k = g.dmap.getOrDefault(v.s[], -1)
  if k >= 0: return k
  result = g.dict.len.int32
  g.dict.add v.s
  g.dmap[v.s[]] = result
  g.grow(2 * v.s[].len + 80)
proc add*(c: ColData, v: Value) =
  if (c.len and (SegRows - 1)) == 0:
    if c.ch.len > 0: (c.ch[^1].dmap = initTable[string, int32](); c.ch[^1].serrer)
    let g = Seg(k: c.k, main0: c.main, pinned: c.pin)
    if not c.main: g.owner(shared = c.shared)
    g.enter(200)
    c.ch.add g
  let g {.cursor.} = c.ch[^1]
  if not g.loaded: g.bring(c.bin)
  g.ouvrir
  g.hot = true; g.dirty = true
  let nul = v.kind == vNull
  g.nul.add uint8(nul)
  case c.k
  of kInt: (g.ints.add (if nul: 0'i64 else: v.i); g.grow 9)
  of kFlt: (g.flts.add (if nul: 0.0 else: v.f); g.grow 9)
  of kDict: (g.codes.add (if nul: 0'i32 else: g.code(v)); g.grow 5)
  of kVal: (g.vals.add v; g.grow v.cost)
  inc g.n; inc c.len
proc put*(c: ColData, i: int, v: Value) =
  let g {.cursor.} = c.ch[i shr SegBits]
  if not g.loaded: g.bring(c.bin)
  g.ouvrir
  g.hot = true; g.dirty = true
  let j = i and (SegRows - 1)
  g.nul[j] = uint8(v.kind == vNull)
  if v.kind == vNull: return
  case c.k
  of kInt: g.ints[j] = v.i
  of kFlt: g.flts[j] = v.f
  of kDict: g.codes[j] = g.code(v)
  of kVal: g.vals[j] = v
proc bytes*(c: ColData): int64 = (for g in c.ch: result += (if g.loaded: g.reg.bytes else: 0))
proc diskBytes*(c: ColData): int64 = (for g in c.ch: result += g.loc.len)

# ---------------------------------------------------------------- lignes vivantes
proc `[]`*(b: Bits, i: int): bool {.inline.} = (b.w[i shr 6] and (1'u64 shl (i and 63))) != 0
proc touch(b: var Bits, i: int) {.inline.} =
  let p = i shr 16
  while b.dirty.len <= p: b.dirty.add true; b.locs.add Loc()
  b.dirty[p] = true
proc `[]=`*(b: var Bits, i: int, v: bool) =
  let m = 1'u64 shl (i and 63)
  if v: b.w[i shr 6] = b.w[i shr 6] or m else: b.w[i shr 6] = b.w[i shr 6] and not m
  b.touch i
proc add*(b: var Bits, v: bool) =
  if (b.len and 63) == 0: b.w.add 0
  inc b.len
  b[b.len - 1] = v
proc pageOf*(b: Bits, p: int): string =
  let a = p * 1024
  let n = min(1024, b.w.len - a)
  result = newString(n * 8)
  copyMem(addr result[0], unsafeAddr b.w[a], n * 8)
proc loadPage*(b: var Bits, p: int, s: string) = (if s.len > 0: copyMem(addr b.w[p * 1024], unsafeAddr s[0], s.len))

# ---------------------------------------------------------------- B+tree
# Nœud : [0] feuille, [1] nombre, [3] début des cellules, [5] premier enfant, [9] octets perdus, [16…] table des cellules.
# Cellule : longueur (2), clé, et pour un nœud interne l'enfant (4). Les clés se comparent octet par octet.
const Hdr = 16
proc g16(p: string, i: int): int {.inline.} = p[i].ord or (p[i+1].ord shl 8)
proc s16(p: var string, i, v: int) {.inline.} = (p[i] = chr(v and 255); p[i+1] = chr((v shr 8) and 255))
proc g32(p: string, i: int): int32 {.inline.} = copyMem(addr result, unsafeAddr p[i], 4)
proc s32(p: var string, i: int, v: int32) {.inline.} = (var x = v; copyMem(addr p[i], addr x, 4))
method isMain*(n: Node): bool = n.main1
method encode*(n: Node): string = n.p
method unload*(n: Node) = n.p = ""
proc cnt(p: string): int {.inline.} = g16(p, 1)
proc leaf(p: string): bool {.inline.} = p[0] == '\1'
proc cellAt(p: string, i: int): int {.inline.} = g16(p, Hdr + 2 * i)
proc keyAt(p: string, i: int): string =
  let c = p.cellAt(i)
  let n = g16(p, c)
  result = newString(n)
  if n > 0: copyMem(addr result[0], unsafeAddr p[c + 2], n)
proc childAt(p: string, i: int): int32 =
  ## i = -1 : premier enfant
  if i < 0: g32(p, 5) else: (let c = p.cellAt(i); g32(p, c + 2 + g16(p, c)))
proc cmpCell(p: string, i: int, k: string): int =
  let c = p.cellAt(i)
  let n = g16(p, c)
  let m = min(n, k.len)
  if m > 0: result = cmpMem(unsafeAddr p[c + 2], unsafeAddr k[0], m)
  if result == 0: result = n - k.len
proc lower(p: string, k: string): int =
  ## premier rang dont la clé est >= k
  var a = 0
  var b = p.cnt
  while a < b:
    let m = (a + b) div 2
    if p.cmpCell(m, k) < 0: a = m + 1 else: b = m
  a
proc node(t: Tree, i: int32): Node =
  result = t.nodes[i]
  if not pret(result):
    let n = result
    charger(n, PageSize + 120):
      n.p = n.fetch
      n.inscrire(PageSize + 120)
  chaud(result)
proc charger*(t: Tree, i: int32) = discard t.node(i)
proc blank(leaf: bool): string =
  result = newString(PageSize)
  result[0] = (if leaf: '\1' else: '\0')
  result.s16(3, PageSize)
proc newNode(t: Tree, leaf: bool): int32 =
  let n = Node(p: blank(leaf), main1: t.main)
  if not t.main: n.owner(shared = t.shared)
  n.enter(PageSize + 120)
  n.dirty = true
  if t.free.len > 0: (result = t.free.pop; t.nodes[result] = n)
  else: (result = t.nodes.len.int32; t.nodes.add n)
proc newTree*(main: bool, shared = false): Tree =
  result = Tree(main: main, shared: shared, height: 1)
  result.root = result.newNode(true)
proc need(k: string, leaf: bool): int = k.len + 2 + (if leaf: 0 else: 4)
proc room(p: string): int = g16(p, 3) - Hdr - 2 * p.cnt
proc compact(p: var string) =
  var q = blank(p.leaf)
  q.s32(5, p.g32(5))
  var e = PageSize
  let n = p.cnt
  for i in 0 ..< n:
    let c = p.cellAt(i)
    let l = 2 + g16(p, c) + (if p.leaf: 0 else: 4)
    e -= l
    copyMem(addr q[e], addr p[c], l)
    q.s16(Hdr + 2 * i, e)
  q.s16(1, n); q.s16(3, e)
  p = q
proc put(p: var string, i: int, k: string, child: int32) =
  ## la place a été vérifiée
  let lf = p.leaf
  let l = need(k, lf)
  if p.room < l + 2: p.compact
  let n = p.cnt
  let e = g16(p, 3) - l
  p.s16(e, k.len)
  if k.len > 0: copyMem(addr p[e + 2], unsafeAddr k[0], k.len)
  if not lf: p.s32(e + 2 + k.len, child)
  if i < n: moveMem(addr p[Hdr + 2 * i + 2], addr p[Hdr + 2 * i], 2 * (n - i))
  p.s16(Hdr + 2 * i, e)
  p.s16(1, n + 1); p.s16(3, e)
proc drop(p: var string, i: int) =
  let c = p.cellAt(i)
  p.s16(9, g16(p, 9) + 2 + g16(p, c) + (if p.leaf: 0 else: 4))
  let n = p.cnt
  if i < n - 1: moveMem(addr p[Hdr + 2 * i], addr p[Hdr + 2 * i + 2], 2 * (n - 1 - i))
  p.s16(1, n - 1)
proc fits(p: string, k: string): bool = p.room + g16(p, 9) >= need(k, p.leaf) + 2
proc sepOf(a, b: string): string =
  ## plus courte clé s telle que a < s <= b
  var i = 0
  while i < a.len and i < b.len and a[i] == b[i]: inc i
  b[0 .. min(i, b.len - 1)]
type Path = array[24, tuple[id: int32, at: int]]
proc descend(t: Tree, k: string, path: var Path): int =
  ## renvoie la profondeur de la feuille ; `at` = rang de l'enfant suivi
  var id = t.root
  while true:
    let n = t.node(id)
    path[result].id = id
    if n.p.leaf: return
    var j = n.p.lower(k)
    if j < n.p.cnt and n.p.cmpCell(j, k) == 0: discard else: dec j
    path[result].at = j
    id = n.p.childAt(j)
    inc result
proc insertAt(t: Tree, path: Path, d: int, k: string, child: int32) =
  let n = t.node(path[d].id)
  let i = n.p.lower(k)
  n.dirty = true
  if n.p.fits(k): (n.p.put(i, k, child); return)
  # partage : à la fin pour les clés croissantes (feuilles pleines), sinon au milieu des octets
  n.pinned = true                        # l'allocation ci-dessous ne doit pas l'évincer
  defer: n.pinned = false
  let lf = n.p.leaf
  let m = n.p.cnt
  let nid = t.newNode(lf)
  let r = t.nodes[nid]
  var sep: string
  if i == m and lf:
    r.p.put(0, k, 0)
    sep = sepOf(n.p.keyAt(m - 1), k)
  else:
    var ks: seq[tuple[k: string, c: int32]]
    for j in 0 ..< m: ks.add (n.p.keyAt(j), (if lf: 0'i32 else: n.p.childAt(j)))
    ks.insert((k, child), i)
    var tot = 0
    for x in ks: tot += need(x.k, lf) + 2
    var h = 0
    var acc = 0
    while h < ks.len - 1 and (acc < tot div 2 or h == 0): (acc += need(ks[h].k, lf) + 2; inc h)
    let c0 = n.p.g32(5)
    n.p = blank(lf); n.p.s32(5, c0)
    for j in 0 ..< h: n.p.put(j, ks[j].k, ks[j].c)
    if lf:
      for j in h ..< ks.len: r.p.put(j - h, ks[j].k, 0)
      sep = sepOf(ks[h-1].k, ks[h].k)
    else:
      sep = ks[h].k
      r.p.s32(5, ks[h].c)
      for j in h + 1 ..< ks.len: r.p.put(j - h - 1, ks[j].k, ks[j].c)
  if d == 0:
    let nr = t.newNode(false)
    let q = t.nodes[nr]
    q.p.s32(5, t.root)
    q.p.put(0, sep, nid)
    t.root = nr; inc t.height
  else: t.insertAt(path, d - 1, sep, nid)
proc insert*(t: Tree, k: string) =
  var path: Path
  let d = t.descend(k, path)
  t.insertAt(path, d, k, 0)
  inc t.count
proc delete*(t: Tree, k: string) =
  var path: Path
  var d = t.descend(k, path)
  let n = t.node(path[d].id)
  let i = n.p.lower(k)
  if i >= n.p.cnt or n.p.cmpCell(i, k) != 0: return
  n.p.drop(i); n.dirty = true; dec t.count
  # feuille vide : retirée de son parent, en remontant au besoin
  var empty = n.p.cnt == 0
  while empty and d > 0:
    t.nodes[path[d].id] = Node(); t.free.add path[d].id
    dec d
    let q = t.node(path[d].id)
    q.dirty = true
    let j = path[d].at
    if j >= 0: q.p.drop(j)
    elif q.p.cnt > 0: (q.p.s32(5, q.p.childAt(0)); q.p.drop(0))
    else: continue                       # plus aucun enfant : ce nœud disparaît aussi
    empty = false
  if d == 0 and empty and not t.node(t.root).p.leaf:
    t.nodes[t.root] = Node(); t.free.add t.root
    t.root = t.newNode(true); t.height = 1
  while (let r = t.node(t.root); not r.p.leaf and r.p.cnt == 0):
    let c = r.p.childAt(-1)
    t.nodes[t.root] = Node(); t.free.add t.root
    t.root = c; dec t.height
proc ridOf(p: string, i: int): int32 =
  let c = p.cellAt(i)
  let e = c + 2 + g16(p, c)
  int32((p[e-4].ord shl 24) or (p[e-3].ord shl 16) or (p[e-2].ord shl 8) or p[e-1].ord)
iterator scan*(t: Tree, lo, hi: string): int32 =
  ## lignes dont la clé est >= lo et commence par hi ou lui est inférieure ("" = sans borne)
  # chaque feuille est copiée avant d'être rendue : l'arbre peut changer entre deux lignes
  var cur = lo
  var rs: seq[int32]
  while true:
    var id = t.root
    var ub = ""
    var fin = true
    while true:
      let n = t.node(id)
      if n.p.leaf: break
      var j = n.p.lower(cur)
      if j < n.p.cnt and n.p.cmpCell(j, cur) == 0: inc j
      if j < n.p.cnt: (ub = n.p.keyAt(j); fin = false)
      id = n.p.childAt(j - 1)
    let n = t.node(id)
    rs.setLen 0
    for i in n.p.lower(cur) ..< n.p.cnt:
      if hi.len > 0:
        let c = n.p.cellAt(i)
        let l = g16(n.p, c)
        let m = min(l, hi.len)
        let x = cmpMem(unsafeAddr n.p[c + 2], unsafeAddr hi[0], m)
        if x > 0: (fin = true; break)
      rs.add n.p.ridOf(i)
    for r in rs: yield r
    if fin: break
    cur = ub
proc scanRev*(t: Tree, lo, hi: string, mx: int): seq[int32] =
  ## comme scan, de la plus grande clé à la plus petite ; au plus mx lignes
  var o: seq[int32]
  proc apres(p: string, i: int): bool =       # clé au-delà de la borne haute ?
    if hi.len == 0: return false
    let c = p.cellAt(i)
    let l = g16(p, c)
    let m = min(l, hi.len)
    m > 0 and cmpMem(unsafeAddr p[c + 2], unsafeAddr hi[0], m) > 0
  proc go(id: int32): bool =
    let n = t.node(id)
    if n.p.leaf:
      let a = n.p.lower(lo)
      for i in countdown(n.p.cnt - 1, a):
        if n.p.apres(i): continue
        o.add n.p.ridOf(i)
        if o.len >= mx: return false
      return a == 0                           # une clé plus petite que lo est dans cette page : terminé
    var f: seq[int32]
    for j in countdown(n.p.cnt - 1, -1): (if j < 0 or not n.p.apres(j): f.add n.p.childAt(j))
    for x in f: (if not go(x): return false)
    true
  discard go(t.root)
  o
proc bulk*(main: bool, ks: var seq[string], shared = false): Tree =
  ## construction par tri : feuilles remplies à 95 %
  ks.sort
  result = newTree(main, shared)
  result.count = ks.len
  if ks.len == 0: return
  const Fill = PageSize div 20
  var up: seq[tuple[k: string, id: int32]]
  var id = result.root
  up.add ("", id)
  for i in 0 ..< ks.len:
    var n {.cursor.} = result.node(id)
    if n.p.room < need(ks[i], true) + 2 + Fill and n.p.cnt > 1:
      id = result.newNode(true)
      up.add (sepOf(ks[i-1], ks[i]), id)
      n = result.nodes[id]
    n.p.put(n.p.cnt, ks[i], 0)
  while up.len > 1:
    var nx: seq[tuple[k: string, id: int32]]
    id = result.newNode(false)
    result.nodes[id].p.s32(5, up[0].id)
    nx.add (up[0].k, id)
    for i in 1 ..< up.len:
      var n {.cursor.} = result.node(id)
      if n.p.room < need(up[i].k, false) + 2 + Fill and n.p.cnt > 1:
        id = result.newNode(false)
        n = result.nodes[id]
        n.p.s32(5, up[i].id)
        nx.add (up[i].k, id)
      else: n.p.put(n.p.cnt, up[i].k, up[i].id)
    up = nx
    inc result.height
  result.root = up[0].id
proc remplissage*(t: Tree): float =
  ## part utile des pages de l'index
  var (u, n) = (0, 0)
  for i in 0 ..< t.nodes.len:
    if i.int32 in t.free: continue
    let p = t.node(i.int32).p
    u += PageSize - p.room - g16(p, 9); inc n
  if n <= 1: 1.0 else: u / (n * PageSize)
proc check*(t: Tree): string =
  ## contrôle de cohérence (DBCC CHECKDB) : ordre, bornes, nombre d'entrées
  var n = 0
  var last = ""
  var msg = ""
  proc go(id: int32, lo, hi: string, d: int) =
    let p = t.node(id).p
    if p.leaf:
      if d != t.height: msg = "profondeur inégale"
      for i in 0 ..< p.cnt:
        let k = p.keyAt(i)
        if n > 0 and k <= last: msg = "clés en désordre"
        if k < lo or (hi != "" and k >= hi): msg = "clé hors bornes"
        last = k; inc n
    else:
      for i in -1 ..< p.cnt: go(p.childAt(i), (if i < 0: lo else: p.keyAt(i)), (if i + 1 < p.cnt: p.keyAt(i + 1) else: hi), d + 1)
  go(t.root, "", "", 1)
  if msg == "" and n != t.count: msg = $n & " entrées au lieu de " & $t.count
  msg

# ---------------------------------------------------------------- clés binaires ordonnées comme `compare`
const rangs = block:
  ## ponctuation < chiffres < lettres, un octet par caractère ASCII
  var r: array[128, uint8]
  var k = 2'u8
  for pass in 0 .. 2:
    for c in 0 .. 127:
      let ch = chr(c)
      let cl = if ch in Letters: 2 elif ch in Digits: 1 else: 0
      if cl == pass: (r[c] = k; inc k)
  r
proc be(s: var string, u: uint64) = (for i in countdown(7, 0): s.add chr(int((u shr (8 * i)) and 255)))
proc kBase(s: var string, b: int) =
  if b < 128: s.add chr(rangs[b]) else: (s.add chr(0x90 or (b shr 16)); s.add chr((b shr 8) and 255); s.add chr(b and 255))
proc kStr(s: var string, x: string, coll: int16) =
  if (coll and CollTri) != 0:
    let u = x.strip(leading = false, chars = {' '})
    if (coll and CollBin) != 0:
      for c in u: (s.add c; (if c == '\0': s.add '\xFF'))
      s.add "\0\0"
      return
    let f = fold(x)
    var two, three = ""
    for (b, c) in foldPairs(f):
      s.kBase b
      if b == c: two.add '\2' else: (two.add chr(0x90 or (c shr 16)); two.add chr((c shr 8) and 255); two.add chr(c and 255))
    s.add '\1'
    if (coll and CollAI) == 0: (while two.len > 0 and two[^1] == '\2': two.setLen two.len - 1); s.add two; s.add '\1'
    if (coll and CollCS) != 0:
      for r in unicode.runes(u): three.add (if int32(unicode.toLower(r)) != int32(r): '\3' else: '\2')
      while three.len > 0 and three[^1] == '\2': three.setLen three.len - 1
      s.add three; s.add '\1'
    return
  let f = fold(x)
  var asc = true
  for c in f: (if c.ord > 127: (asc = false; break))
  if asc:
    for c in f: s.add chr(rangs[c.ord])
    s.add "\1\1"
    return
  var two = ""
  for (b, c) in foldPairs(f):
    if b < 128: s.add chr(rangs[b]) else: (s.add chr(0x90 or (b shr 16)); s.add chr((b shr 8) and 255); s.add chr(b and 255))
    if b == c: two.add '\2' else: (two.add chr(0x90 or (c shr 16)); two.add chr((c shr 8) and 255); two.add chr(c and 255))
  while two.len > 0 and two[^1] == '\2': two.setLen two.len - 1
  s.add '\1'; s.add two; s.add '\1'
proc kDec(s: var string, d: Dec, scale: int, up: bool): bool =
  ## valeur à l'échelle de la colonne ; faux si elle a dû être arrondie (vers le bas, ou le haut si up)
  let q = rescale(d, scale, trunc = true)
  result = cmpDec(q, d) == 0
  var x = q
  if not result:
    let one = Dec(lo: 1, scale: scale)
    if up and not d.neg: x = addDec(q, one)
    elif not up and d.neg: x = addDec(q, one, sub = true)
  if x.neg and not x.isZero:
    s.add '\0'; s.be not x.hi; s.be not x.lo
  else:
    s.add '\1'; s.be x.hi; s.be x.lo
proc encKey*(s: var string, t: SqlType, k: ColK, v: Value, desc: bool, side = 0): bool =
  ## ajoute la clé d'une composante. side : 0 égalité, -1 borne basse, 1 borne haute.
  ## Faux si la valeur n'est pas représentable dans le type de la colonne (aucune égalité possible).
  result = true
  let o = s.len
  if v.isNull: s.add '\0'
  else:
    s.add '\1'
    case k
    of kInt:
      var x: int64
      case v.kind
      of vInt, vDT, vDto: x = v.i
      of vFloat:
        if v.f >= 9.2e18: x = high(int64)
        elif v.f <= -9.2e18: x = low(int64)
        else: (x = int64(v.f); (if float(x) > v.f: dec x); (if float(x) != v.f and side > 0: inc x))
        result = float(x) == v.f
      of vDec:
        let q = rescale(v.d, 0, trunc = true)
        x = (if q.hi != 0 or q.lo > uint64(high(int64)): (if q.neg: low(int64) else: high(int64)) else: q.toInt)
        let c = cmpDec(decOf(x), v.d)
        result = c == 0
        if c > 0 and side <= 0 and x > low(int64): dec x
        elif c < 0 and side > 0 and x < high(int64): inc x
      else: return false
      s.be cast[uint64](x) xor (1'u64 shl 63)
    of kFlt:
      var f = case v.kind
        of vFloat: v.f
        of vInt: v.i.float
        of vDec: v.d.toFloat
        else: return false
      if f == 0: f = 0.0
      var u = cast[uint64](f)
      s.be (if (u shr 63) != 0: not u else: u or (1'u64 shl 63))
    of kDict:
      if v.kind == vStr: s.kStr(v.s[], t.coll)
      elif v.kind == vBin:
        for c in v.s[]: (s.add c; (if c == '\0': s.add '\xFF'))
        s.add "\0\0"
      else: return false
    of kVal:
      if t.id in Decs:
        case v.kind
        of vDec: result = s.kDec(v.d, t.scale, side > 0)
        of vInt: result = s.kDec(decOf(v.i), t.scale, false)
        of vFloat: result = false; (try: discard s.kDec(convertTo(v, ty(tFloat), ty(tDec, 0, 38, min(t.scale + 4, 38))).d, t.scale, side > 0) except SqlErr: return false)
        else: return false
      elif v.kind in {vDT, vDto, vInt}: s.be cast[uint64](v.i) xor (1'u64 shl 63)
      else:
        s.add chr(ord(v.kind)); result = false
  if desc: (for i in o ..< s.len: s[i] = chr(255 - s[i].ord))
proc prefKey*(s: var string, x: string, desc: bool, coll = 0'i16) =
  ## début commun aux clés des textes qui commencent par x (les accents sont départagés plus loin dans la clé)
  let o = s.len
  s.add '\1'
  if (coll and CollBin) != 0: (for c in x: (s.add c; (if c == '\0': s.add '\xFF')))
  else: (for (b, c) in foldPairs(fold(x)): s.kBase b)
  if desc: (for i in o ..< s.len: s[i] = chr(255 - s[i].ord))
proc addRid*(s: var string, r: int) = (for i in countdown(3, 0): s.add chr((r shr (8 * i)) and 255))
proc succ*(s: string): string =
  ## plus petite clé supérieure à toutes celles qui commencent par s
  result = s
  while result.len > 0 and result[^1] == '\xFF': result.setLen result.len - 1
  if result.len > 0: result[^1] = chr(result[^1].ord + 1)
