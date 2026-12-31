# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Lecture des sauvegardes complètes de SQL Server (.bak), sans SQL Server.
##
## Trois couches, du fichier vers les valeurs :
##  - l'enveloppe : le format de bande de Microsoft (MTF), des blocs de 512 octets qui annoncent des flux ; compressée, elle est
##    découpée en tranches de 64 Ko (« LZ77+Huffman », voir xpress.nim) ;
##  - les pages : le flux MQDA est une copie des pages de 8 Ko des fichiers de données ; chacune porte son numéro et sa somme de contrôle ;
##  - les lignes : les tables système, lues les premières, disent où est chaque colonne des autres.
## Ces structures ne sont pas publiées par Microsoft ; elles ont été vérifiées sur des sauvegardes réelles de SQL Server 2017 et 2022,
## et sur des fichiers de données de 2008 à 2012. Tout ce qui sort de ce qui est connu est refusé, jamais deviné.
import std/[tables, strutils, algorithm, sets]
import xpress
const
  TaillePage = 8192
  TrancheBak = 65536
  # numéros des collations, relevés sur SQL Server 2017 par le projet OrcaSql (GPL-3.0)
  CollsWin = "1=Arabic;3=Chinese_Taiwan_Stroke;4=Czech;5=Danish_Norwegian;7=Greek;8=Latin1_General;9=Traditional_Spanish;10=Finnish_Swedish;11=French;12=Hebrew;13=Hungarian;14=Icelandic;16=Japanese;17=Korean_Wansung;19=Polish;20=Romanian;21=Cyrillic_General;22=Croatian;23=Slovak;24=Albanian;25=Thai;26=Turkish;27=Ukrainian;28=Slovenian;29=Estonian;30=Latvian;31=Lithuanian;32=Vietnamese;36=Chinese_PRC;40=Modern_Spanish;41=German_PhoneBook;42=Hungarian_Technical;43=Japanese_Unicode;45=Georgian_Modern_Sort;46=Chinese_PRC_Stroke;47=Chinese_Taiwan_Bopomofo;304=Japanese_90;305=Chinese_PRC_90;306=Chinese_PRC_Stroke_90;307=Chinese_Taiwan_Bopomofo_90;308=Chinese_Taiwan_Stroke_90;309=Indic_General_90;311=Kazakh_90;312=Uzbek_Latin_90;313=Tatar_90;314=Macedonian_FYROM_90;315=Syriac_90;316=Divehi_90;318=Chinese_Hong_Kong_Stroke_90;320=Korean_90;513=Arabic_100;514=Dari_100;516=Czech_100;518=Yakut_100;519=Greek_100;520=Latin1_General_100;521=Traditional_Spanish_100;522=Finnish_Swedish_100;523=French_100;524=Hebrew_100;525=Hungarian_100;526=Icelandic_100;527=Corsican_100;530=Maori_100;531=Polish_100;532=Romanian_100;533=Cyrillic_General_100;534=Croatian_100;535=Slovak_100;536=Albanian_100;537=Thai_100;538=Turkish_100;539=Ukrainian_100;540=Slovenian_100;541=Estonian_100;542=Latvian_100;543=Lithuanian_100;544=Vietnamese_100;549=Uighur_100;550=Breton_100;552=Modern_Spanish_100;553=German_PhoneBook_100;554=Hungarian_Technical_100;557=Georgian_Modern_Sort_100;565=Indic_General_100;567=Kazakh_100;568=Uzbek_Latin_100;569=Tatar_100;570=Macedonian_FYROM_100;571=Syriac_100;572=Divehi_100;575=Mohawk_100;576=Korean_100;577=Chinese_Traditional_Stroke_Count_100;578=Chinese_Traditional_Bopomofo_100;579=Chinese_Simplified_Pinyin_100;580=Chinese_Simplified_Stroke_Order_100;581=Chinese_Traditional_Pinyin_100;582=Chinese_Traditional_Stroke_Order_100;583=Danish_Greenlandic_100;584=Japanese_XJIS_100;585=Japanese_Bushu_Kakusu_100;586=Norwegian_100;587=Romansh_100;588=Serbian_Latin_100;589=Serbian_Cyrillic_100;590=Bosnian_Latin_100;591=Bosnian_Cyrillic_100;592=Urdu_100;593=Persian_100;594=Mapudungan_100;595=Upper_Sorbian_100;596=Bashkir_100;597=Maltese_100;598=Sami_Norway_100;599=Sami_Sweden_Finland_100;600=Turkmen_100;601=Bengali_100;602=Assamese_100;603=Pashto_100;604=Tibetan_100;605=Welsh_100;606=Khmer_100;607=Lao_100;608=Frisian_100;609=Tamazight_100;610=Nepali_100;611=Azeri_Latin_100;612=Azeri_Cyrillic_100;840=Japanese_XJIS_140;841=Japanese_Bushu_Kakusu_140"
  CollsSql = "822136840=SQL_1xCompat_CP850_CI_AS;956362760=SQL_AltDiction_CP850_CI_AI;1023463432=SQL_AltDiction_CP850_CI_AS;922796040=SQL_AltDiction_CP850_CS_AS;939577352=SQL_AltDiction_Pref_CP850_CI_AS;2046869512=SQL_AltDiction2_CP1253_CS_AS;1543557142=SQL_Croatian_CP1250_CI_AS;1526775830=SQL_Croatian_CP1250_CS_AS;1409339396=SQL_Czech_CP1250_CI_AS;1392558084=SQL_Czech_CP1250_CS_AS;3070283781=SQL_Danish_Pref_CP1_CI_AS;3523264520=SQL_EBCDIC037_CP1_CS_AS;3674259497=SQL_EBCDIC1141_CP1_CS_AS;3540041769=SQL_EBCDIC273_CP1_CS_AS;3657482245=SQL_EBCDIC277_2_CP1_CS_AS;3556818949=SQL_EBCDIC277_CP1_CS_AS;3573596170=SQL_EBCDIC278_CP1_CS_AS;3590373384=SQL_EBCDIC280_CP1_CS_AS;3607150632=SQL_EBCDIC284_CP1_CS_AS;3623927816=SQL_EBCDIC285_CP1_CS_AS;3640705035=SQL_EBCDIC297_CP1_CS_AS;2617298973=SQL_Estonian_CP1257_CI_AS;2600517661=SQL_Estonian_CP1257_CS_AS;1442893837=SQL_Hungarian_CP1250_CI_AS;1426112525=SQL_Hungarian_CP1250_CS_AS;3120615438=SQL_Icelandic_Pref_CP1_CI_AS;906031112=SQL_Latin1_General_CP1_CI_AI;872468488=SQL_Latin1_General_CP1_CI_AS;855687176=SQL_Latin1_General_CP1_CS_AS;1375784968=SQL_Latin1_General_CP1250_CI_AS;1359003656=SQL_Latin1_General_CP1250_CS_AS;1778438152=SQL_Latin1_General_CP1251_CI_AS;1761656840=SQL_Latin1_General_CP1251_CS_AS;2080436232=SQL_Latin1_General_CP1253_CI_AI;1912655880=SQL_Latin1_General_CP1253_CI_AS;1895874568=SQL_Latin1_General_CP1253_CS_AS;2181091354=SQL_Latin1_General_CP1254_CI_AS;2164310042=SQL_Latin1_General_CP1254_CS_AS;2315309064=SQL_Latin1_General_CP1255_CI_AS;2298527752=SQL_Latin1_General_CP1255_CS_AS;2449526792=SQL_Latin1_General_CP1256_CI_AS;2432745480=SQL_Latin1_General_CP1256_CS_AS;2583744520=SQL_Latin1_General_CP1257_CI_AS;2566963208=SQL_Latin1_General_CP1257_CS_AS;503382024=SQL_Latin1_General_CP437_BIN;503318536=SQL_Latin1_General_CP437_BIN2;570486792=SQL_Latin1_General_CP437_CI_AI;536924168=SQL_Latin1_General_CP437_CI_AS;520142856=SQL_Latin1_General_CP437_CS_AS;671154184=SQL_Latin1_General_CP850_BIN;671090696=SQL_Latin1_General_CP850_BIN2;738258952=SQL_Latin1_General_CP850_CI_AI;704696328=SQL_Latin1_General_CP850_CI_AS;687915016=SQL_Latin1_General_CP850_CS_AS;889245704=SQL_Latin1_General_Pref_CP1_CI_AS;553701384=SQL_Latin1_General_Pref_CP437_CI_AS;721473544=SQL_Latin1_General_Pref_CP850_CI_AS;2650853406=SQL_Latvian_CP1257_CI_AS;2634072094=SQL_Latvian_CP1257_CS_AS;2684407839=SQL_Lithuanian_CP1257_CI_AS;2667626527=SQL_Lithuanian_CP1257_CS_AS;2013315080=SQL_MixDiction_CP1253_CS_AS;1476448275=SQL_Polish_CP1250_CI_AS;1459666963=SQL_Polish_CP1250_CS_AS;1510002708=SQL_Romanian_CP1250_CI_AS;1493221396=SQL_Romanian_CP1250_CS_AS;1006686218=SQL_Scandinavian_CP850_CI_AS;989904906=SQL_Scandinavian_CP850_CS_AS;973131786=SQL_Scandinavian_Pref_CP850_CI_AS;1577111575=SQL_Slovak_CP1250_CI_AS;1560330263=SQL_Slovak_CP1250_CS_AS;1610666012=SQL_Slovenian_CP1250_CI_AS;1593884700=SQL_Slovenian_CP1250_CS_AS;3087061002=SQL_SwedishPhone_Pref_CP1_CI_AS;3103838218=SQL_SwedishStd_Pref_CP1_CI_AS;1811992603=SQL_Ukrainian_CP1251_CI_AS;1795211291=SQL_Ukrainian_CP1251_CS_AS"
type
  BakErr* = object of CatchableError
  Tranche = object
    pos, flux: int64              ## place dans le fichier, place dans le flux déplié
    lon, taille: int32            ## octets compressés, octets dépliés
  Jeu* = object                   ## une sauvegarde du fichier
    debut, fin: int64             ## dans le flux
    nom*, desc*, auteur*: string
    quand*: string
    donnees: seq[tuple[pos, n: int64]]    ## flux MQDA : pages
    journal*: int64               ## octets de journal joints
  Bak* = ref object
    f: File
    chemin*: string
    taille*: int64
    comprime*: bool
    tranches: seq[Tranche]
    cache: seq[tuple[k: int, t: string]]
    tour: int
    jeux*: seq[Jeu]
    pages: Table[int64, int64]    ## fichier et numéro -> place dans le flux
    morceaux: int                 ## garde contre une grande valeur qui se répète sans fin
    tardives*: int                ## pages écrites après le point de contrôle de la sauvegarde
    lsns: seq[tuple[a, b, c: int64]]    ## numéro de journal de chaque page
    base*: string
    version*, versionCree*: int   ## version interne : 611 pour 2005, 957 pour 2022
    sansSomme*: bool              ## accepte une page dont la somme de contrôle est fausse
    sysAu: Table[int64, seq[tuple[id: int64, genre: int, iam: int64]]]        ## partition -> unités d'allocation
    sysRs: Table[int64, Part]
    parObjet: Table[(int32, int32), seq[int64]]
    sysCol: Table[int64, seq[ColPhys]]
    pfs: Table[int64, string]
  Part* = object
    id*: int64
    obj*, ind*: int32
    num*: int
    lignes*: int64
    compr*: int                   ## 0 aucune, 1 lignes, 2 pages, 3 et 4 colonnes
  ColPhys* = object
    ordre*, cid*: int
    xtype*, prec*, scale*, lon*: int
    off*: int                     ## place dans la partie fixe ; négatif : rang parmi les longueurs variables
    nulb*, bit*: int
    enleve*, unique*: bool
  Brut* = object                  ## une valeur telle qu'elle est rangée
    nul*, absent*: bool           ## absent : colonne ajoutée après l'écriture de la ligne
    b*: string
proc bak(m: string): ref BakErr = newException(BakErr, m)
template u8(s: string, i: int): int = s[i].ord
proc u16(s: string, i: int): int {.inline.} = s[i].ord or (s[i + 1].ord shl 8)
proc u32(s: string, i: int): int64 {.inline.} = s.u16(i).int64 or (s.u16(i + 2).int64 shl 16)
proc i32(s: string, i: int): int {.inline.} = cast[int32](uint32(s.u32(i))).int
proc i64(s: string, i: int): int64 {.inline.} = s.u32(i) or (s.u32(i + 4) shl 32)

# ---------------------------------------------------------------- enveloppe
proc lireFichier(k: Bak, pos: int64, n: int): string =
  if n < 0 or pos < 0 or pos + n > k.taille: raise bak("le fichier est tronqué")
  result = newString(n)
  k.f.setFilePos(pos)
  if n > 0 and k.f.readBuffer(addr result[0], n) != n: raise bak("le fichier est tronqué")
proc deplier(k: Bak, i: int): string =
  let t = k.tranches[i]
  let s = k.lireFichier(t.pos, t.lon)
  try: xpress(s.toOpenArray(0, s.high), result)
  except XprErr as e: raise bak(e.msg & ", à l'octet " & $t.pos)
proc tranche(k: Bak, i: int): lent string =
  for j in 0 ..< k.cache.len: (if k.cache[j].k == i: return k.cache[j].t)
  let s = k.deplier(i)
  if s.len != k.tranches[i].taille: raise bak("un bloc compressé n'a pas la taille attendue, à l'octet " & $k.tranches[i].pos)
  if k.cache.len < 64: (k.cache.add (i, s); return k.cache[^1].t)
  k.tour = (k.tour + 1) mod k.cache.len
  k.cache[k.tour] = (i, s)
  k.cache[k.tour].t
proc tailleFlux(k: Bak): int64 = (if k.comprime: (if k.tranches.len == 0: 0'i64 else: k.tranches[^1].flux + k.tranches[^1].taille) else: k.taille)
proc lire(k: Bak, pos: int64, n: int): string =
  ## n octets du flux déplié ; moins à la fin
  if not k.comprime: return k.lireFichier(pos, int(max(0'i64, min(n.int64, k.taille - pos))))
  var a = 0
  var b = k.tranches.high
  while a < b:
    let m = (a + b + 1) div 2
    if k.tranches[m].flux <= pos: a = m else: b = m - 1
  var p = pos
  while result.len < n and a <= k.tranches.high:
    let t = k.tranches[a]
    let o = int(p - t.flux)
    if o >= t.taille: (inc a; continue)
    let q = min(n - result.len, t.taille.int - o)
    result.add k.tranche(a)[o ..< o + q]
    p += q; inc a
proc decouper(k: Bak) =
  ## fichier compressé : où commence chaque tranche. Son en-tête fait 28 octets : 0x21, un drapeau, la longueur compressée
  var p = 0x1E0'i64
  var f = 0'i64
  while p + 28 < k.taille:
    var h = k.lireFichier(p, 28)
    if h[0] != '\x21':                       # fin d'une suite : la prochaine commence à un multiple de 512, après un bloc SFMB
      p = (p + 511) and not 511'i64
      while p + 28 < k.taille:
        h = k.lireFichier(p, 28)
        if h[0] == '\x21': break
        p += 512
      if p + 28 >= k.taille: break
    let n = h.u16(2)
    if n == 0 or p + 28 + n > k.taille: raise bak("compression inconnue, à l'octet " & $p)
    if h[1] == '\x80': k.tranches.add Tranche(pos: p + 28, flux: f, lon: n.int32, taille: TrancheBak)
    else:
      k.tranches.add Tranche(pos: p + 28, flux: f, lon: n.int32)
      let m = k.lireFichier(p + 28, min(4, n))
      if m == "\x28\xB5\x2F\xFD": raise bak("cette sauvegarde est compressée en ZSTD (SQL Server 2025), qui n'est pas pris en charge. Refaites-la WITH COMPRESSION (ALGORITHM = MS_XPRESS)")
      k.tranches[^1].taille = k.deplier(k.tranches.high).len.int32
    f += k.tranches[^1].taille
    p += 28 + n
proc utf16(s: string): string =
  var i = 0
  while i + 1 < s.len:
    var c = s.u16(i)
    i += 2
    if c in 0xD800 .. 0xDBFF and i + 1 < s.len: (c = 0x10000 + ((c - 0xD800) shl 10) + (s.u16(i) - 0xDC00); i += 2)
    if c < 0x80: result.add chr(c)
    elif c < 0x800: (result.add chr(0xC0 or (c shr 6)); result.add chr(0x80 or (c and 63)))
    elif c < 0x10000: (result.add chr(0xE0 or (c shr 12)); result.add chr(0x80 or ((c shr 6) and 63)); result.add chr(0x80 or (c and 63)))
    else: (result.add chr(0xF0 or (c shr 18)); result.add chr(0x80 or ((c shr 12) and 63)); result.add chr(0x80 or ((c shr 6) and 63)); result.add chr(0x80 or (c and 63)))
proc nettoye(s: string): string = s.strip(chars = {' ', '\0'})
proc parcourir(k: Bak) =
  ## les blocs de l'enveloppe, à la suite ; un bloc annonce des flux, le dernier (SPAD) complète jusqu'au bloc suivant
  var p = 0'i64
  let fin = k.tailleFlux
  let t = k.lire(0, 4)
  if t != "TAPE": raise bak("ce n'est pas une sauvegarde de SQL Server")
  while p + 52 <= fin:
    let h = k.lire(p, 512)
    if h.len < 52: break
    let g = h[0 .. 3]
    if g == "SFMB": (p += 512; continue)
    if g notin ["TAPE", "SSET", "VOLB", "MSCI", "MSDA", "MSTL", "MSLS", "ESET", "EOTM", "ESPB", "DIRB", "FILE", "CFIL", "MSMD"]:
      # rembourrage de fin de bande
      if k.jeux.len > 0 and (g == "\0\0\0\0" or not h[0].isUpperAscii): (p += 512; continue)
      raise bak("bloc inconnu dans l'enveloppe, à l'octet " & $p)
    var q = p + h.u16(8)
    if g == "SSET":
      var j = Jeu(debut: p)
      # textes : taille et place, dans le bloc
      proc texte(i: int): string =
        let (n, o) = (h.u16(i), h.u16(i + 2))
        if n > 0 and o + n <= h.len: utf16(h[o ..< o + n]).nettoye else: ""
      j.nom = texte(64); j.desc = texte(68); j.auteur = texte(76)
      # date de MTF : 14 bits d'année, 4 de mois, 5 de jour, 5 d'heure, 6 de minute, 6 de seconde, le bit fort d'abord
      let d = h[88 .. 92]
      var v = 0'i64
      for c in d: v = (v shl 8) or c.ord
      let (an, mo, jr, he, mi, se) = (v shr 26, (v shr 22) and 15, (v shr 17) and 31, (v shr 12) and 31, (v shr 6) and 63, v and 63)
      if an in 1990'i64 .. 9999'i64 and mo in 1'i64 .. 12'i64: j.quand = align($an, 4, '0') & "-" & align($mo, 2, '0') & "-" & align($jr, 2, '0') & "T" & align($he, 2, '0') & ":" & align($mi, 2, '0') & ":" & align($se, 2, '0')
      k.jeux.add j
    # flux
    var suite = -1'i64
    while q + 22 <= fin:
      let s = k.lire(q, 22)
      let id = s[0 .. 3]
      let n = s.i64(8)
      if n < 0 or n > fin or q + 22 + n > fin + 1024: raise bak("un flux de l'enveloppe dépasse la fin du fichier : il est tronqué")
      if k.jeux.len > 0:
        if id == "MQDA" and n > 2:
          if (n - 2) mod TaillePage != 0: raise bak("flux de données de taille inattendue")
          k.jeux[^1].donnees.add (q + 24, (n - 2) div TaillePage)
        elif id == "MQTL": k.jeux[^1].journal += n
      let x = (q + 22 + n + 3) and not 3'i64
      if id == "SPAD": (suite = q + 22 + n; break)
      if id notin ["RAID", "MQDA", "MQTL", "MQCI", "APAD", "OTCP", "TSMP", "STAN", "PNAM", "FNAM", "CSUM"]:
        # pas de SPAD : le bloc suivant est au prochain multiple de 512
        suite = q; break
      q = x
    if suite < 0: break
    let avant = p
    p = (suite + 511) and not 511'i64
    if p <= avant: raise bak("enveloppe illisible, à l'octet " & $avant)
    if k.jeux.len > 0: k.jeux[^1].fin = p

# ---------------------------------------------------------------- pages
proc cle(fichier: int, page: int64): int64 {.inline.} = (fichier.int64 shl 32) or page
proc somme(p: string): uint32 =
  ## somme de contrôle d'une page : seize secteurs, chacun décalé d'un bit de plus
  var mots {.noinit.}: array[2048, uint32]
  copyMem(addr mots[0], unsafeAddr p[0], TaillePage)
  mots[15] = 0                                   # la somme elle-même
  for i in 0 ..< 16:
    var x = 0'u32
    for j in 0 ..< 128: x = x xor mots[i * 128 + j]
    let n = 15 - i
    result = result xor (if n == 0: x else: (x shl n) or (x shr (32 - n)))
proc verifier(k: Bak, p: var string, qui: string) =
  let fl = p.u16(4)
  if (fl and 0x200) != 0:
    if p.somme != uint32(p.u32(60)) and not k.sansSomme: raise bak("la page " & qui & " est abîmée : sa somme de contrôle est fausse. WITH CONTINUE_AFTER_ERROR passe outre")
  elif (fl and 0x100) != 0:
    # page « déchirée » : les deux derniers bits de chaque secteur sont gardés dans l'en-tête
    let t = p.u32(60)
    for i in 1 ..< 16:
      let o = i * 512 + 511
      p[o] = chr((p[o].ord and 0xFC) or int((t shr (2 * i)) and 3))
proc page(k: Bak, c: int64): string =
  let o = k.pages.getOrDefault(c, -1)
  let qui = "(" & $(c shr 32) & ":" & $(c and 0xFFFFFFFF'i64) & ")"
  if o < 0: raise bak("la page " & qui & " manque dans la sauvegarde")
  result = k.lire(o, TaillePage)
  if result.len < TaillePage: raise bak("le fichier est tronqué")
  k.verifier(result, qui)
proc allouee(k: Bak, c: int64): bool =
  ## d'après la page PFS, qui décrit les 8 088 pages suivantes
  let f = c and not 0xFFFFFFFF'i64
  let n = c and 0xFFFFFFFF'i64
  let g = (if n < 8088: 1'i64 else: n div 8088 * 8088)
  let kp = f or g
  if kp notin k.pfs: k.pfs[kp] = (if kp in k.pages: k.page(kp) else: "")
  let p = k.pfs[kp]
  if p.len == 0: return true
  let i = 100 + int(if n < 8088: n else: n - g)
  i < p.len and (p[i].ord and 0x40) != 0
iterator pagesDe(k: Bak, iam: int64): int64 =
  ## les pages d'une unité d'allocation, dans l'ordre du fichier : cartes IAM, puis PFS
  var c = iam
  var vues: HashSet[int64]
  while (c and 0xFFFFFFFF'i64) != 0:
    let p = k.page(c)
    if p.u8(1) != 10: raise bak("carte d'allocation attendue")
    if vues.containsOrIncl(c): raise bak("les cartes d'allocation tournent en rond")
    # enregistrement 0 : page de départ, et huit pages isolées
    let e = p.u16(TaillePage - 2)
    let depart = cle(p.u16(e + 44), p.u32(e + 40))
    for i in 0 ..< 8:
      let x = cle(p.u16(e + 50 + 6 * i), p.u32(e + 46 + 6 * i))
      if (x and 0xFFFFFFFF'i64) != 0 and k.allouee(x): yield x
    let m = p.u16(TaillePage - 4) + 4
    for i in 0 ..< 7988:
      let b = p.u8(m + i)
      if b == 0: continue
      for j in 0 .. 7:
        if ((b shr j) and 1) != 0:
          for q in 0 .. 7:
            let x = depart + int64((i * 8 + j) * 8 + q)
            if x in k.pages and k.allouee(x): yield x
    c = cle(p.u16(20), p.u32(16))

# ---------------------------------------------------------------- lignes
type Ligne = object
  st: int
  fixe: string
  nc: int
  nul: string
  vars: seq[tuple[b: string, complexe: bool]]
proc ligne(p: string, a: int): Ligne =
  result.st = p.u8(a)
  let f = p.u16(a + 2)
  if a + f + 2 > TaillePage: raise bak("ligne illisible")
  result.fixe = p[a ..< a + f]
  var q = a + f
  if (result.st and 0x10) != 0:
    result.nc = p.u16(q); q += 2
    let n = (result.nc + 7) div 8
    result.nul = p[q ..< q + n]; q += n
  if (result.st and 0x20) != 0:
    let nv = p.u16(q); q += 2
    var d = q + 2 * nv
    for i in 0 ..< nv:
      let e = p.u16(q + 2 * i)
      let z = a + (e and 0x7FFF)
      if z < d or z > TaillePage: raise bak("ligne illisible")
      result.vars.add (p[d ..< z], (e and 0x8000) != 0)
      d = z
proc fragment(k: Bak, b: string, i: int, profondeur = 0): string =
  ## une valeur hors de la ligne : page, fichier, emplacement
  inc k.morceaux
  if profondeur > 12 or k.morceaux > k.pages.len * 50 + 1000: raise bak("une grande valeur est trop imbriquée")
  let c = cle(b.u16(i + 4), b.u32(i))
  let em = b.u16(i + 6)
  let p = k.page(c)
  if p.u8(1) notin [3, 4] or em >= p.u16(22): raise bak("une grande valeur est introuvable")
  let a = p.u16(TaillePage - 2 * (em + 1))
  let fin = a + p.u16(a + 2)
  if ((p.u8(a) shr 1) and 7) != 4 or fin > TaillePage: raise bak("une grande valeur est illisible")
  case p.u16(a + 12)
  of 0: p[a + 20 ..< a + 20 + p.u16(a + 14)]            # petite racine
  of 3: p[a + 14 ..< fin]                                # données
  of 2:                                                  # nœud
    var r = ""
    for j in 0 ..< p.u16(a + 16): r.add k.fragment(p, a + 20 + 16 * j + 8, profondeur + 1)
    r
  of 5:                                                  # grande racine
    var r = ""
    for j in 0 ..< p.u16(a + 16): r.add k.fragment(p, a + 24 + 12 * j + 4, profondeur + 1)
    r
  of 8: ""
  else: raise bak("grande valeur d'un genre inconnu (" & $p.u16(a + 12) & ")")
proc complexe(k: Bak, b: string): string =
  ## valeur annoncée « complexe » dans la ligne : l'adresse de son contenu
  k.morceaux = 0
  if b.len == 16: return k.fragment(b, 8)                # text, ntext, image
  if b.len < 12: raise bak("valeur d'un genre inconnu")
  case b.u8(0)
  of 2, 4:                                               # hors de la ligne ; racine dans la ligne
    var i = 12
    while i + 12 <= b.len: (result.add k.fragment(b, i + 4); i += 12)
  else: raise bak("valeur d'un genre inconnu (" & $b.u8(0) & ")")
const TailleFixe = {127: 8, 56: 4, 52: 2, 48: 1, 104: 1, 61: 8, 58: 4, 62: 8, 59: 4, 60: 8, 122: 4, 36: 16, 189: 8, 40: 3}.toTable
proc valeur(k: Bak, l: Ligne, c: ColPhys): Brut =
  if c.nulb > 0:
    if c.nulb > l.nc: return Brut(nul: true, absent: true)
    if ((l.nul.u8((c.nulb - 1) div 8) shr ((c.nulb - 1) mod 8)) and 1) != 0: return Brut(nul: true)
  if c.off >= 0:
    let n = TailleFixe.getOrDefault(c.xtype, c.lon)
    if c.off + n > l.fixe.len: return Brut(nul: true, absent: true)
    if c.xtype == 104: return Brut(b: $chr((l.fixe.u8(c.off) shr c.bit) and 1))
    return Brut(b: l.fixe[c.off ..< c.off + n])
  let i = -c.off - 1
  if i >= l.vars.len: return Brut()
  Brut(b: (if l.vars[i].complexe: k.complexe(l.vars[i].b) else: l.vars[i].b))
proc colPhys(ti: int64, off, nulb, bit, statut, ordre, cid: int): ColPhys =
  result = ColPhys(ordre: ordre, cid: cid, xtype: int(ti and 255), nulb: nulb and 0xFFFF, bit: bit and 255, enleve: (statut and 2) != 0, unique: (statut and 16) != 0)
  let o = off and 0xFFFF
  result.off = (if o >= 0x8000: o - 0x10000 else: o)
  case result.xtype
  of 106, 108:
    result.prec = int((ti shr 8) and 255); result.scale = int((ti shr 16) and 255)
    result.lon = (if result.prec <= 9: 5 elif result.prec <= 19: 9 elif result.prec <= 28: 13 else: 17)
  of 41, 42, 43:
    result.scale = int((ti shr 8) and 255)
    result.lon = (if result.scale <= 2: 3 elif result.scale <= 4: 4 else: 5) + (if result.xtype == 41: 0 elif result.xtype == 42: 3 else: 5)
  else: result.lon = int((ti shr 8) and 0xFFFF)
iterator emplacements(p: string): int =
  let n = p.u16(22)
  if n * 2 + 96 > TaillePage: raise bak("page illisible")
  for i in 0 ..< n:
    let a = p.u16(TaillePage - 2 * (i + 1))
    if a >= 96 and a < TaillePage: yield a
iterator lignesBrutes(k: Bak, iam: int64): Ligne =
  for c in k.pagesDe(iam):
    let p = k.page(c)
    if p.u8(1) != 1 or p.u8(3) != 0: continue
    for a in p.emplacements:
      let g = (p.u8(a) shr 1) and 7
      if g in [0, 1]: yield p.ligne(a)             # ni renvois, ni lignes mortes : une ligne déplacée est lue à sa nouvelle place
proc ouvrirPages(k: Bak, jeu: int) =
  k.lsns = @[]
  for (pos, n) in k.jeux[jeu].donnees:
    for i in 0 ..< n:
      let o = pos + i * TaillePage
      let h = k.lire(o, 50)
      if h.len < 50: raise bak("le fichier est tronqué")
      if h[0] == '\1' and h.u16(36) > 0: k.pages[cle(h.u16(36), h.u32(32))] = o
      if h[0] == '\1' and h.u16(36) > 0 and h.u8(1) in 1 .. 4 and (h.u16(36) != 1 or h.u32(32) != 9): k.lsns.add (h.u32(40), h.u32(44), h.u16(48).int64)
proc catalogue(k: Bak) =
  ## amorce : page de démarrage, puis unités d'allocation, partitions et colonnes physiques
  let bt = k.page(cle(1, 9))
  if bt.u8(1) != 13: raise bak("page de démarrage introuvable")
  k.version = bt.u16(100); k.versionCree = bt.u16(102)
  let calme = (bt.u32(444), bt.u32(448), bt.u16(452).int64)        # dernier point de contrôle
  k.tardives = 0
  for q in k.lsns: (if not (q < calme): inc k.tardives)
  k.lsns = @[]
  k.base = utf16(bt[148 ..< 148 + 256])
  let z = k.base.find("\u2020")
  if z >= 0: k.base.setLen z
  k.base = k.base.nettoye
  if k.version < 655: raise bak("cette base vient de SQL Server 2005 ou d'une version antérieure : elle n'est pas prise en charge. Restaurez-la d'abord sur un SQL Server 2008 à 2022")
  if k.version >= 990: raise bak("cette base vient d'une version de SQL Server plus récente que 2022 (" & $k.version & ") : son format n'est pas connu")
  # sysallocunits : objet 7 ; ses pages se reconnaissent à leur en-tête, la première IAM est dans sa propre ligne
  var iam = 0'i64
  for c, o in k.pages:
    let h = k.lire(o, 28)
    if h.u8(1) == 1 and h.u8(3) == 0 and h.u16(6) == 0 and h.u32(24) == 7:
      let p = k.page(c)
      for a in p.emplacements:
        let l = p.ligne(a)
        if l.fixe.len >= 45 and l.fixe.i64(4) == 458752: iam = cle(l.fixe.u16(43), l.fixe.u32(39))
      if iam != 0: break
  if iam == 0: raise bak("les tables système sont introuvables : la sauvegarde est peut-être chiffrée, partielle ou différentielle")
  for l in k.lignesBrutes(iam):
    let f = l.fixe
    if f.len < 45: continue
    k.sysAu.mgetOrPut(f.i64(13), @[]).add (f.i64(4), f.u8(12), cle(f.u16(43), f.u32(39)))
  proc iamDe(id: int64): int64 = (for (_, g, i) in k.sysAu.getOrDefault(id): (if g == 1: return i))
  for l in k.lignesBrutes(iamDe(327680)):
    let f = l.fixe
    if f.len < 40: continue
    let p = Part(id: f.i64(4), obj: f.i32(13).int32, ind: f.i32(17).int32, num: f.i32(21), lignes: f.i64(31), compr: f.u8(39))
    k.sysRs[p.id] = p
    k.parObjet.mgetOrPut((p.obj, p.ind), @[]).add p.id
  for l in k.lignesBrutes(iamDe(196608)):
    let f = l.fixe
    if f.len < 54: continue
    k.sysCol.mgetOrPut(f.i64(4), @[]).add colPhys(f.u32(28), int(f.u32(44) and 0xFFFF), int(f.u32(48) and 0xFFFF), f.u16(52), int(f.u32(40)), f.i32(12), f.i32(12))
  for v in k.sysCol.mvalues: v.sort(proc(a, b: ColPhys): int = cmp(a.ordre, b.ordre))
proc partitions*(k: Bak, obj: int): seq[Part] =
  ## les partitions des données elles-mêmes : index cluster, ou tas
  for i in [1'i32, 0'i32]:
    for id in k.parObjet.getOrDefault((obj.int32, i)): result.add k.sysRs[id]
    if result.len > 0: break
  result.sort(proc(a, b: Part): int = cmp(a.num, b.num))
proc colonnesPhys*(k: Bak, p: Part): seq[ColPhys] = k.sysCol.getOrDefault(p.id)
iterator lignesCompressees(k: Bak, p: string, cols: seq[ColPhys]): seq[Brut] =
  raise bak("compression de lignes ou de pages")

iterator lignes*(k: Bak, p: Part, cols: seq[ColPhys]): seq[Brut] =
  ## les lignes d'une partition, valeurs brutes dans l'ordre de cols
  if p.compr > 2: raise bak("index columnstore")
  for (_, g, iam) in k.sysAu.getOrDefault(p.id):
    if g != 1 or (iam and 0xFFFFFFFF'i64) == 0: continue
    if p.compr > 0:
      for c in k.pagesDe(iam):
        let q = k.page(c)
        if q.u8(1) != 1 or q.u8(3) != 0: continue
        for r in k.lignesCompressees(q, cols): yield r
    else:
      for l in k.lignesBrutes(iam):
        var r = newSeqOfCap[Brut](cols.len)
        for c in cols: r.add k.valeur(l, c)
        yield r
iterator systeme*(k: Bak, obj: int): seq[Brut] =
  ## une table système, colonnes dans leur ordre
  for p in k.partitions(obj):
    for r in k.lignes(p, k.colonnesPhys(p)): yield r
proc fermer*(k: Bak) = (if k.f != nil: (k.f.close; k.f = nil))
proc ouvrirBak*(chemin: string): Bak =
  result = Bak(chemin: chemin)
  if not open(result.f, chemin, fmRead): raise bak("le fichier ne s'ouvre pas")
  result.taille = result.f.getFileSize
  if result.taille < 4096: raise bak("ce n'est pas une sauvegarde de SQL Server")
  let m = result.lireFichier(0, 8)
  if m == "MSSQLBAK": (result.comprime = true; result.decouper)
  elif m[0 .. 3] != "TAPE": raise bak("ce n'est pas une sauvegarde de SQL Server")
  result.parcourir
  if result.jeux.len == 0: raise bak("aucune sauvegarde dans ce fichier")
proc estBak*(chemin: string): bool =
  var f: File
  if not open(f, chemin, fmRead): return
  defer: f.close
  var b = newString(8)
  f.readBuffer(addr b[0], 8) == 8 and (b == "MSSQLBAK" or b.startsWith("TAPE"))
proc choisir*(k: Bak, jeu: int) =
  ## prépare la lecture d'une des sauvegardes du fichier
  if jeu notin 0 .. k.jeux.high: raise bak("le fichier contient " & $k.jeux.len & " sauvegarde(s) : WITH FILE = " & $(jeu + 1) & " n'existe pas")
  if k.jeux[jeu].donnees.len == 0: raise bak("cette sauvegarde ne contient pas de données : c'est sans doute une sauvegarde du journal")
  k.pages.clear
  k.ouvrirPages(jeu)
  if cle(1, 9) notin k.pages: raise bak("la page de démarrage manque : ce n'est pas une sauvegarde complète")
  k.catalogue
proc nbPages*(k: Bak): int = k.pages.len
proc controlerPages*(k: Bak, entre: proc()) =
  ## relit chaque page et vérifie sa somme de contrôle
  var i = 0
  var l: seq[int64]
  for o in k.pages.values: l.add o
  l.sort
  for o in l:                                   # dans l'ordre du fichier : une tranche compressée ne se déplie qu'une fois
    var p = k.lire(o, TaillePage)
    k.verifier(p, "(" & $p.u16(36) & ":" & $p.u32(32) & ")")
    inc i
    if (i and 1023) == 0: entre()
var nomsWin, nomsSql: Table[int64, string]
for x in CollsWin.split(';'): (let v = x.split('='); nomsWin[parseBiggestInt(v[0])] = v[1])
for x in CollsSql.split(';'): (let v = x.split('='); nomsSql[parseBiggestInt(v[0])] = v[1])
proc nomCollation*(id: int64): string =
  ## numéro de collation, tel qu'il est rangé dans syscolpars -> son nom ; vide s'il est inconnu
  {.cast(gcsafe).}:
    let i = id and 0xFFFFFFFF'i64
    if i in nomsSql: return nomsSql[i]
    let u = i shr 20                               # au-delà : bits d'après 2017, dont UTF-8
    let b = nomsWin.getOrDefault((i and 255) or (((i shr 17) and 7) shl 8))
    if b == "": return
    if (i and 0x10000) != 0: return b & "_BIN"
    let bin2 = (i and 0x800) != 0
    let f = (i shr 12) and 15
    result = (if bin2: b & "_BIN2" else: b & (if (f and 1) != 0: "_CI" else: "_CS") & (if (f and 2) != 0: "_AI" else: "_AS") & (if (f and 4) != 0: "" else: "_KS") & (if (f and 8) != 0: "" else: "_WS") & (if (i and 0x100) != 0: "_SC" else: ""))
    if u != 0 or (i and 0x600) != 0: result.add "_UTF8"
proc texte16*(s: string): string = utf16(s)
