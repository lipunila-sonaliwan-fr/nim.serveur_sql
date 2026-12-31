# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Canal réseau, en clair ou chiffré par TLS, commun au serveur et à la console.
##
## Le chiffrement est confié à OpenSSL, chargé seulement quand on en a besoin : écrire soi-même un protocole
## cryptographique serait une imprudence. OpenSSL ne touche jamais au réseau : il lit et écrit dans deux tampons en
## mémoire. C'est nécessaire, car TDS 7 fait voyager la poignée de main TLS **à l'intérieur** de ses propres paquets.
import std/[net, nativesockets, dynlib, os, strutils, locks]
when defined(windows): import std/winlean else: import std/posix

type
  P = pointer
  TlsErr* = object of CatchableError
  Contexte* = ref object        ## réglages TLS communs à toutes les connexions
    ctx: P
    autosigne*: bool
  Canal* = ref object
    annulation*: bool                ## client : demande d'annulation partie, accusé de réception attendu
    sock*: Socket
    ssl: P
    entree, sortie: P           ## tampons d'OpenSSL : octets chiffrés reçus, octets chiffrés à envoyer
    verrou: Lock                ## un objet SSL ne sert qu'à un fil à la fois ; jamais tenu pendant une attente du réseau
    clair: string               ## octets déchiffrés, pas encore lus
    pos: int
    chiffre*: string            ## « TLSv1.2 ECDHE-RSA-AES256-GCM-SHA384 » ; vide : en clair

# ---------------------------------------------------------------- OpenSSL
var
  lib, cry: LibHandle
  dossierSsl*: string           ## où chercher OpenSSL d'abord ; vide : emplacements habituels
const DossierOs* = (when defined(windows): "winOS" elif defined(macosx): "macOS" else: "linOS")
var origineSsl*: string       ## dossier d'où vient OpenSSL ; vide : trouvé par le système
proc dossiersSsl(): seq[string] =
  ## où chercher, dans l'ordre : dossier_openssl, puis linOS, macOS ou winOS près du programme, puis le système
  let app = getAppDir()
  if dossierSsl != "": result.add [dossierSsl / DossierOs, dossierSsl]
  result.add [app / DossierOs, app.parentDir / DossierOs, app]
  when defined(macosx): result.add ["/opt/homebrew/opt/openssl@3/lib", "/usr/local/opt/openssl@3/lib", "/opt/local/lib", "/opt/homebrew/lib", "/usr/local/lib"]
proc nomsSsl(nom: string): seq[string] =
  when defined(windows):
    const arch = (when hostCPU == "arm64": "-arm64" else: "-x64")
    @["lib" & nom & "-3" & arch & ".dll", "lib" & nom & "-1_1" & arch & ".dll"]
  elif defined(macosx): @["lib" & nom & ".3.dylib", "lib" & nom & ".1.1.dylib"]
  else: @["lib" & nom & ".so.3", "lib" & nom & ".so.1.1"]
proc tlsPresent*(): bool =
  ## Charge OpenSSL à la première demande. libcrypto et libssl viennent toujours du même dossier et de la même version :
  ## deux moitiés dépareillées se chargeraient parfois, puis échoueraient au hasard.
  if lib != nil: return true
  proc paire(c, l: string): bool =
    cry = loadLib(c)
    if cry == nil: return false
    lib = loadLib(l)
    if lib == nil: (unloadLib(cry); cry = nil)
    lib != nil
  let (cs, ls) = (nomsSsl("crypto"), nomsSsl("ssl"))
  for d in dossiersSsl():
    for i in 0 ..< cs.len:
      if fileExists(d / cs[i]) and fileExists(d / ls[i]) and paire(d / cs[i], d / ls[i]): (origineSsl = d; return true)
  # sous macOS, le libssl du système interrompt le programme qui le charge : on ne le demande jamais par son nom
  when not defined(macosx):
    for i in 0 ..< cs.len: (if paire(cs[i], ls[i]): return true)
proc f(nom: string): P =
  result = lib.symAddr(nom.cstring)
  if result == nil: result = cry.symAddr(nom.cstring)
  if result == nil: raise newException(TlsErr, "fonction absente d'OpenSSL : " & nom)
template C(nom: static string, sig: untyped): untyped =
  ## fonction C d'OpenSSL ; son adresse n'est cherchée qu'une fois
  block:
    type T = sig
    var a {.global.}: P
    if a == nil: a = f(nom)
    cast[T](a)
type
  Pp = proc(a: P): P {.cdecl, gcsafe, raises: [].}
  Pi = proc(a: P): cint {.cdecl, gcsafe, raises: [].}
  Pv = proc(a: P) {.cdecl, gcsafe, raises: [].}
  P0 = proc(): P {.cdecl, gcsafe, raises: [].}
  Ppi = proc(a, b: P): cint {.cdecl, gcsafe, raises: [].}
  Io = proc(a, b: P, n: cint): cint {.cdecl, gcsafe, raises: [].}
  Fic = proc(a: P, b: cstring, n: cint): cint {.cdecl, gcsafe, raises: [].}
  Ctl = proc(a: P, cmd: cint, n: clong, p: P): clong {.cdecl, gcsafe, raises: [].}
  Txt = proc(a: P): cstring {.cdecl, gcsafe, raises: [].}
proc raison(): string =
  ## dernière erreur d'OpenSSL, en clair ; vide la pile d'erreurs du fil
  type T = proc(): culong {.cdecl, gcsafe, raises: [].}
  type U = proc(e: culong, b: P, n: csize_t) {.cdecl, gcsafe, raises: [].}
  while true:
    let e = C("ERR_get_error", T)()
    if e == 0: break
    var b: array[256, char]
    C("ERR_error_string_n", U)(e, addr b[0], 256)
    if result == "": result = $cast[cstring](addr b[0])
  let p = result.rsplit(':', 1)
  if p.len == 2 and p[1] != "": result = p[1]
proc echec(quoi: string) {.noreturn.} = (let r = raison(); raise newException(TlsErr, quoi & (if r == "": "" else: " : " & r)))
proc viderBio(b: P): string =
  var t: array[16384, char]
  while true:
    let n = C("BIO_read", Io)(b, addr t[0], t.len.cint)
    if n <= 0: break
    let k = result.len
    result.setLen k + n
    copyMem(addr result[k], addr t[0], n)

# ---------------------------------------------------------------- certificat
proc creerCertificat(ctx: P, nom, fc, fk: string) =
  ## certificat auto-signé RSA 2048, valable dix ans ; écrit dans fc et fk s'ils sont donnés
  type
    Nid = proc(a: cint, b: P): P {.cdecl, gcsafe, raises: [].}
    Opt = proc(a: P, b, c: cstring): cint {.cdecl, gcsafe, raises: [].}
    Long = proc(a: P, b: clong): cint {.cdecl, gcsafe, raises: [].}
    LongP = proc(a: P, b: clong): P {.cdecl, gcsafe, raises: [].}
    Entree = proc(a: P, b: cstring, t: cint, s: cstring, l, loc, set: cint): cint {.cdecl, gcsafe, raises: [].}
    Conf = proc(a, b: P, n: cint, v: cstring): P {.cdecl, gcsafe, raises: [].}
    Sig = proc(a, b, c: P): cint {.cdecl, gcsafe, raises: [].}
    Pem = proc(b, k, e, s: P, n: cint, cb, u: P): cint {.cdecl, gcsafe, raises: [].}
  let g = C("EVP_PKEY_CTX_new_id", Nid)(6, nil)
  var k: P
  if g == nil or C("EVP_PKEY_keygen_init", Pi)(g) <= 0 or C("EVP_PKEY_CTX_ctrl_str", Opt)(g, "rsa_keygen_bits", "2048") <= 0 or
    C("EVP_PKEY_keygen", Ppi)(g, addr k) <= 0: echec("clé RSA impossible à créer")
  C("EVP_PKEY_CTX_free", Pv)(g)
  let x = C("X509_new", P0)()
  discard C("X509_set_version", Long)(x, 2)
  var h: array[8, byte]
  type Al = proc(b: P, n: cint): cint {.cdecl, gcsafe, raises: [].}
  if C("RAND_bytes", Al)(addr h[0], 4) != 1: echec("générateur aléatoire")
  discard C("ASN1_INTEGER_set", Long)(C("X509_get_serialNumber", Pp)(x), clong(1 + (h[0].int or h[1].int shl 8 or h[2].int shl 16 or (h[3].int and 63) shl 24)))
  discard C("X509_gmtime_adj", LongP)(C("X509_getm_notBefore", Pp)(x), -86400)
  discard C("X509_gmtime_adj", LongP)(C("X509_getm_notAfter", Pp)(x), clong(3650 * 86400))
  discard C("X509_set_pubkey", Ppi)(x, k)
  let n = C("X509_get_subject_name", Pp)(x)
  let cn = (if nom.len > 60: nom[0 .. 59] else: nom)
  discard C("X509_NAME_add_entry_by_txt", Entree)(n, "CN", 0x1001, cn.cstring, -1, -1, 0)
  discard C("X509_NAME_add_entry_by_txt", Entree)(n, "O", 0x1001, "sonaliwan SQL Server (auto-signe)", -1, -1, 0)
  discard C("X509_set_issuer_name", Ppi)(x, n)
  var alt = "DNS:localhost,IP:127.0.0.1,IP:0:0:0:0:0:0:0:1"
  if nom.allCharsInSet(Letters + Digits + {'-', '.'}) and nom != "" and nom.toLowerAscii != "localhost": alt.add ",DNS:" & nom
  for (id, v) in [(85.cint, alt), (87.cint, "critical,CA:FALSE"), (126.cint, "serverAuth")]:
    let e = C("X509V3_EXT_conf_nid", Conf)(nil, nil, id, v.cstring)
    if e == nil: echec("extension de certificat")
    type Aj = proc(a, b: P, c: cint): cint {.cdecl, gcsafe, raises: [].}
    discard C("X509_add_ext", Aj)(x, e, -1)
    C("X509_EXTENSION_free", Pv)(e)
  if C("X509_sign", Sig)(x, k, C("EVP_sha256", P0)()) <= 0: echec("signature du certificat")
  if fc != "":
    proc ecrire(nom: string, prive: bool, remplir: proc(b: P): cint) =
      let b = C("BIO_new", Pp)(C("BIO_s_mem", P0)())
      if remplir(b) != 1: echec("écriture du certificat")
      # la clé n'est lisible que par le propriétaire, dès la création du fichier
      let f = open(nom, fmWrite)
      try:
        if prive: setFilePermissions(nom, {fpUserRead, fpUserWrite})
        f.write viderBio(b)
      finally: f.close
      C("BIO_free_all", Pv)(b)
    ecrire(fk, true, proc(b: P): cint = C("PEM_write_bio_PrivateKey", Pem)(b, k, nil, nil, 0, nil, nil))
    ecrire(fc, false, proc(b: P): cint = C("PEM_write_bio_X509", Ppi)(b, x))
  if C("SSL_CTX_use_certificate", Ppi)(ctx, x) != 1 or C("SSL_CTX_use_PrivateKey", Ppi)(ctx, k) != 1: echec("certificat refusé")
  C("X509_free", Pv)(x)
  C("EVP_PKEY_free", Pv)(k)

proc choixAlpn(ssl: P, o: ptr P, ol: ptr uint8, i: ptr UncheckedArray[char], n: cuint, arg: P): cint {.cdecl.} =
  ## mode strict : le client annonce « tds/8.0 »
  var k = 0
  while k < n.int:
    let l = i[k].ord
    if l == 7 and k + 8 <= n.int and equalMem(addr i[k + 1], "tds/8.0".cstring, 7):
      o[] = addr i[k + 1]; ol[] = 7
      return 0
    k += l + 1
  2                             # protocole inconnu : poignée de main refusée
proc contexte(serveur: bool): Contexte =
  if not tlsPresent(): raise newException(TlsErr, "OpenSSL 3 ou 1.1 introuvable : placez " & nomsSsl("crypto")[0] & " et " & nomsSsl("ssl")[0] & " dans le dossier " & DossierOs)
  result = Contexte(ctx: C("SSL_CTX_new", Pp)((if serveur: C("TLS_server_method", P0)() else: C("TLS_client_method", P0)())))
  if result.ctx == nil: echec("contexte TLS")
  discard C("SSL_CTX_ctrl", Ctl)(result.ctx, 123, 0x0303, nil)            # TLS 1.2 au moins
  type Op = proc(a: P, o: uint64): uint64 {.cdecl, gcsafe, raises: [].}
  discard C("SSL_CTX_set_options", Op)(result.ctx, (1'u64 shl 30) or (1'u64 shl 17))      # ni renégociation, ni compression
proc contexteServeur*(nom, cert, cle, dossier: string): Contexte =
  ## cert et cle : fichiers PEM. Vides : certificat auto-signé, gardé dans dossier (en mémoire si dossier est vide)
  result = contexte(true)
  var (fc, fk) = (cert, cle)
  result.autosigne = fc == ""
  if fc == "" and dossier != "": (fc = dossier / "certificat.pem"; fk = dossier / "cle.pem")
  if result.autosigne and (dossier == "" or not (fileExists(fc) and fileExists(fk))): creerCertificat(result.ctx, nom, fc, fk)
  else:
    if fk == "": fk = fc        # clé et certificat dans le même fichier
    type Ch = proc(a: P, b: cstring): cint {.cdecl, gcsafe, raises: [].}
    if C("SSL_CTX_use_certificate_chain_file", Ch)(result.ctx, fc.cstring) != 1: echec("certificat illisible, " & fc)
    if C("SSL_CTX_use_PrivateKey_file", Fic)(result.ctx, fk.cstring, 1) != 1: echec("clé privée illisible, " & fk)
    if C("SSL_CTX_check_private_key", Pi)(result.ctx) != 1: echec("la clé privée ne correspond pas au certificat")
  C("SSL_CTX_set_alpn_select_cb", proc(a, b, c: P) {.cdecl, gcsafe, raises: [].})(result.ctx, cast[P](choixAlpn), nil)
proc contexteClient*(verifie: bool): Contexte =
  ## verifie : le certificat doit porter le nom du serveur et être signé par une autorité connue du système
  result = contexte(false)
  if verifie:
    discard C("SSL_CTX_set_default_verify_paths", Pi)(result.ctx)
    when defined(windows):
      # magasin de certificats de Windows : OpenSSL 3.2 au moins
      type Ma = proc(a: P, u: cstring): cint {.cdecl, gcsafe, raises: [].}
      if lib.symAddr("SSL_CTX_load_verify_store") != nil: (discard C("SSL_CTX_load_verify_store", Ma)(result.ctx, "org.openssl.winstore://"); discard raison())
    C("SSL_CTX_set_verify", proc(a: P, m: cint, cb: P) {.cdecl, gcsafe, raises: [].})(result.ctx, 1, nil)

# ---------------------------------------------------------------- canal
proc nouveauCanal*(s: Socket): Canal =
  result = Canal(sock: s)
  initLock(result.verrou)
proc brut(c: Canal, p: P, n: int): int =
  ## ce qui est arrivé du réseau, au moins un octet ; attend s'il le faut. Socket.recv, elle, attendrait n octets
  while true:
    result = nativesockets.recv(c.sock.getFd, p, n.cint, 0.cint)
    when defined(posix): (if result < 0 and errno == EINTR: continue)
    break
  if result <= 0: raise newException(IOError, "connexion fermée")
proc envoyerBrut(c: Canal, s: string) =
  ## Socket.send n'est pas employé : quand le client a coupé, il avale l'erreur et recommence sans fin
  var i = 0
  while i < s.len:
    let n = nativesockets.send(c.sock.getFd, unsafeAddr s[i], (s.len - i).cint, (when defined(linux): MSG_NOSIGNAL.cint else: 0.cint))
    if n > 0: i += n
    else:
      when defined(posix): (if n < 0 and errno == EINTR: continue)
      raise newException(OSError, "connexion fermée par le client")
template sousVerrou(c: Canal, body: untyped) =
  acquire(c.verrou)
  try: body
  finally: release(c.verrou)
proc nourrir(c: Canal, p: P, n: int) =
  ## octets chiffrés reçus -> octets clairs
  var t: array[16384, char]
  var ferme = false
  var pb = ""
  c.sousVerrou:
    if n > 0: discard C("BIO_write", Io)(c.entree, p, n.cint)
    while true:
      let k = C("SSL_read", Io)(c.ssl, addr t[0], t.len.cint)
      if k <= 0:
        case C("SSL_get_error", proc(a: P, r: cint): cint {.cdecl, gcsafe, raises: [].})(c.ssl, k)
        of 2, 3: discard              # il manque la suite d'un enregistrement
        of 6: ferme = true
        else: (ferme = true; pb = raison())
        break
      let d = c.clair.len
      c.clair.setLen d + k
      copyMem(addr c.clair[d], addr t[0], k)
  if ferme and c.pos >= c.clair.len: raise newException(IOError, "canal TLS fermé" & (if pb == "": "" else: " : " & pb))
proc recevoir*(c: Canal, n: int): string =
  ## n octets, ni plus ni moins
  result = newString(n)
  var k = 0
  while k < n:
    if c.pos < c.clair.len:
      let m = min(n - k, c.clair.len - c.pos)
      copyMem(addr result[k], addr c.clair[c.pos], m)
      k += m; c.pos += m
      if c.pos == c.clair.len: (c.clair.setLen 0; c.pos = 0)
    elif c.ssl == nil: k += c.brut(addr result[k], n - k)
    else:
      var t: array[16384, char]
      c.nourrir(addr t[0], c.brut(addr t[0], t.len))
proc envoyer*(c: Canal, s: string) =
  if c.ssl == nil: (c.envoyerBrut s; return)
  var i = 0
  while i < s.len:
    let k = min(65536, s.len - i)
    # l'envoi reste sous verrou : les enregistrements TLS sont numérotés et doivent partir dans l'ordre
    c.sousVerrou:
      if C("SSL_write", Io)(c.ssl, unsafeAddr s[i], k.cint) != k.cint: echec("écriture TLS")
      c.envoyerBrut viderBio(c.sortie)
    i += k
proc pret*(fd: SocketHandle, ms: int): int =
  ## 1 : il y a de quoi lire ; 0 : rien au bout de ms ; -1 : connexion fermée. Sans la limite de 1024 connexions qu'a select sous Unix
  if fd == osInvalidSocket: return -1
  when defined(windows):
    var fds = @[fd]
    selectRead(fds, ms).int
  else:
    var p = TPollfd(fd: fd.cint, events: POLLIN)
    let r = posix.poll(addr p, Tnfds(1), ms.cint)
    if r > 0 and (p.revents and POLLNVAL) != 0: -1 else: max(0, r.int)
proc apercu*(c: Canal): int =
  ## premier octet déjà arrivé, sans le consommer et sans attendre ; -1 : rien, -2 : connexion fermée
  if c.pos < c.clair.len: return c.clair[c.pos].ord
  let k = pret(c.sock.getFd, 0)
  if k == 0: return -1
  if k < 0: return -2
  if c.ssl == nil:
    var b: array[8, char]
    let g = (when defined(windows): recv(c.sock.getFd, addr b[0], 8, MSG_PEEK.cint) else: posix.recv(c.sock.getFd, addr b[0], 8, MSG_PEEK.cint))
    if g < 0:                          # quelque chose à lire et lecture impossible : le client a coupé brutalement
      when defined(posix): (if errno in [EINTR, EAGAIN]: return -1)
      return -2
    return (if g == 0: -2 else: b[0].ord)
  try:
    var t: array[16384, char]
    c.nourrir(addr t[0], c.brut(addr t[0], t.len))
  except IOError, OSError: return -2
  if c.pos < c.clair.len: c.clair[c.pos].ord else: -1
proc premierOctet*(c: Canal): int =
  ## premier octet de la connexion, non consommé ; attend qu'il arrive
  if c.pos >= c.clair.len: (var t: array[1, char]; discard c.brut(addr t[0], 1); c.clair = $t[0]; c.pos = 0)
  c.clair[c.pos].ord

proc poignee(c: Canal, x: Contexte, serveur, dansTds, strict: bool, hote = "") =
  ## négociation TLS. dansTds : chaque envoi est logé dans un paquet TDS de type 0x12, comme le veut TDS 7
  c.ssl = C("SSL_new", Pp)(x.ctx)
  if c.ssl == nil: echec("session TLS")
  c.entree = C("BIO_new", Pp)(C("BIO_s_mem", P0)())
  c.sortie = C("BIO_new", Pp)(C("BIO_s_mem", P0)())
  C("SSL_set_bio", proc(a, b, c: P) {.cdecl, gcsafe, raises: [].})(c.ssl, c.entree, c.sortie)
  # TLS 1.3 envoie des messages après la poignée de main, que TDS 7 ne saurait pas où loger
  if dansTds: discard C("SSL_ctrl", Ctl)(c.ssl, 124, 0x0303, nil)
  if not serveur:
    if strict:
      var a = "\x07tds/8.0"
      discard C("SSL_set_alpn_protos", Io)(c.ssl, addr a[0], 8)
    if hote != "":
      discard C("SSL_ctrl", Ctl)(c.ssl, 55, 0, hote.cstring)                 # nom demandé (SNI)
      if isIpAddress(hote):
        type Ip = proc(a: P, b: cstring): cint {.cdecl, gcsafe, raises: [].}
        discard C("X509_VERIFY_PARAM_set1_ip_asc", Ip)(C("SSL_get0_param", Pp)(c.ssl), hote.cstring)
      else:
        type Ho = proc(a: P, b: cstring): cint {.cdecl, gcsafe, raises: [].}
        discard C("SSL_set1_host", Ho)(c.ssl, hote.cstring)
  # l'octet lu d'avance appartient à la poignée de main
  if c.pos < c.clair.len:
    discard C("BIO_write", Io)(c.entree, addr c.clair[c.pos], cint(c.clair.len - c.pos))
    c.clair.setLen 0; c.pos = 0
  var brute = ""
  proc lireN(n: int): string =
    result = newString(n)
    var k = 0
    while k < n: k += c.brut(addr result[k], n - k)
  while true:
    let r = (if serveur: C("SSL_accept", Pi)(c.ssl) else: C("SSL_connect", Pi)(c.ssl))
    let e = (if r == 1: 0 else: C("SSL_get_error", proc(a: P, r: cint): cint {.cdecl, gcsafe, raises: [].})(c.ssl, r).int)
    let o = viderBio(c.sortie)
    if dansTds:
      var i = 0
      while i < o.len:
        let k = min(4088, o.len - i)
        let fin = i + k == o.len
        brute.add "\x12" & chr(ord(fin)) & chr((k + 8) shr 8) & chr((k + 8) and 255) & "\0\0\0\0" & o[i ..< i + k]
        i += k
    else: brute = o
    c.envoyerBrut brute
    brute = ""
    if r == 1: break
    if e notin [2, 3]:
      var m = raison()
      let v = C("SSL_get_verify_result", proc(a: P): clong {.cdecl, gcsafe, raises: [].})(c.ssl)
      if not serveur and v != 0: m = "certificat refusé, " & $C("X509_verify_cert_error_string", proc(a: clong): cstring {.cdecl, gcsafe, raises: [].})(v)
      raise newException(TlsErr, "négociation TLS impossible" & (if m == "": "" else: " : " & m))
    if dansTds:
      let h = lireN(8)
      let l = (h[2].ord shl 8) or h[3].ord
      if h[0].ord notin [0x12, 0x04] or l <= 8: raise newException(TlsErr, "négociation TLS attendue")
      var b = lireN(l - 8)
      discard C("BIO_write", Io)(c.entree, addr b[0], b.len.cint)
    else:
      var t: array[16384, char]
      let n = c.brut(addr t[0], t.len)
      discard C("BIO_write", Io)(c.entree, addr t[0], n.cint)
  c.chiffre = $C("SSL_get_version", Txt)(c.ssl) & " " & $C("SSL_CIPHER_get_name", Txt)(C("SSL_get_current_cipher", Pp)(c.ssl))
  c.nourrir(nil, 0)             # ce qui a suivi la poignée de main dans le même envoi
proc accepterTls*(c: Canal, x: Contexte, dansTds: bool) = c.poignee(x, true, dansTds, not dansTds)
proc demanderTls*(c: Canal, x: Contexte, hote: string, dansTds: bool) = c.poignee(x, false, dansTds, not dansTds, hote)
proc memeCertificat*(c: Canal, fichier: string): bool =
  ## le certificat présenté est-il exactement celui du fichier PEM ?
  type Rd = proc(b, x, cb, u: P): P {.cdecl, gcsafe, raises: [].}
  let b = C("BIO_new", Pp)(C("BIO_s_mem", P0)())
  var t = readFile(fichier)
  if t != "": discard C("BIO_write", Io)(b, addr t[0], t.len.cint)
  let x = C("PEM_read_bio_X509", Rd)(b, nil, nil, nil)
  C("BIO_free_all", Pv)(b)
  if x == nil: echec("certificat illisible, " & fichier)
  let y = (if cry.symAddr("OSSL_LIB_CTX_new") != nil: C("SSL_get1_peer_certificate", Pp)(c.ssl) else: C("SSL_get_peer_certificate", Pp)(c.ssl))
  result = y != nil and C("X509_cmp", Ppi)(x, y) == 0
  if y != nil: C("X509_free", Pv)(y)
  C("X509_free", Pv)(x)
proc quitterTls*(c: Canal) =
  ## retour au clair (TDS : seule l'identification était chiffrée), ou fin de la connexion
  c.sousVerrou:
    if c.ssl != nil: C("SSL_free", Pv)(c.ssl)
    c.ssl = nil; c.entree = nil; c.sortie = nil
  c.chiffre = ""
proc fermer*(c: Canal) =
  if c.ssl != nil:
    try:
      c.sousVerrou: (discard C("SSL_shutdown", Pi)(c.ssl); c.envoyerBrut viderBio(c.sortie))
    except CatchableError: discard
    c.quitterTls
  c.sock.close
