# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Fils d'exécution à grande pile. createThread de Nim n'en donne que 2 Mo : une requête de 1 600 conditions les épuisait,
## et une pile épuisée arrête tout le serveur. La mémoire n'est occupée qu'à mesure des besoins.
import arret
const Pile* = 32 shl 20
type Tache = ref object
  f: proc() {.gcsafe.}
proc executer(p: pointer) {.inline.} =
  let t = cast[Tache](p)
  proteger()
  try: t.f()
  except Exception as e: noterFaute("exception perdue dans un fil : " & $e.name & ", " & e.msg)
  t.f = nil
  GC_unref t
  delier()
# Une fermeture créée dans une boucle partage ses variables d'un tour à l'autre : l'appelant passe par une procédure.
when defined(windows):
  proc CreateThread(sec: pointer, pile: csize_t, f: proc(p: pointer): int32 {.stdcall.}, p: pointer, options: int32, id: ptr int32): int {.stdcall, dynlib: "kernel32", importc.}
  proc CloseHandle(h: int): int32 {.stdcall, dynlib: "kernel32", importc.}
  proc entree(p: pointer): int32 {.stdcall.} = executer(p)
  proc lancer*(f: proc() {.gcsafe.}): bool =
    let t = Tache(f: f)
    GC_ref t
    let h = CreateThread(nil, Pile.csize_t, entree, cast[pointer](t), 0x10000, nil)      # 0x10000 : taille réservée, pas engagée
    if h == 0: (GC_unref t; return false)
    discard CloseHandle(h)
    true
else:
  import std/posix
  proc entree(p: pointer): pointer {.noconv.} = executer(p)
  proc lancer*(f: proc() {.gcsafe.}): bool =
    ## exécute f dans un fil détaché ; faux si le système refuse
    let t = Tache(f: f)
    GC_ref t
    var a {.noinit.}: Pthread_attr            # sur macOS, ces types ne se mettent pas à zéro par affectation
    var id {.noinit.}: Pthread
    discard pthread_attr_init(addr a)
    discard pthread_attr_setstacksize(addr a, Pile)
    discard pthread_attr_setdetachstate(addr a, PTHREAD_CREATE_DETACHED)
    result = pthread_create(addr id, addr a, entree, cast[pointer](t)) == 0
    discard pthread_attr_destroy(addr a)
    if not result: GC_unref t
