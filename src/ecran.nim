# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Terminal plein écran : cellules, rendu par différences, clavier et souris. Linux, macOS, Windows 10 ou plus.
import std/[unicode, strutils, os, terminal, base64]
when defined(windows): import std/winlean
else: import std/[posix, termios]

type
  Style* = object
    fg*, bg*: int32                 ## 0xRRGGBB
    bold*, under*: bool
  Cell = object
    r: Rune
    st: Style
    tail: bool                      ## seconde moitié d'un caractère large
  KeyK* = enum kNone, kChar, kEnter, kTab, kBack, kDel, kIns, kEsc, kUp, kDown, kLeft, kRight, kHome, kEnd, kPgUp, kPgDn, kF, kPaste, kMouse
  Key* = object
    k*: KeyK
    ch*: Rune
    ctrl*, alt*, shift*: bool
    f*: int                         ## numéro de touche de fonction
    text*: string                   ## collage
    x*, y*, btn*: int               ## btn 0 gauche, 64/65 molette, -1 relâché, 32 glissé
  Screen* = ref object
    w*, h*: int
    cur, old: seq[Cell]
    cx*, cy*: int                   ## curseur ; cx < 0 : caché
    full: bool                      ## couleurs 24 bits
    buf: string

proc width*(r: Rune): int =
  let c = r.int
  if c < 0x300: 1
  elif c in 0x300..0x36F or c in 0x200B..0x200F or c == 0xFE0F: 0
  elif c in 0x1100..0x115F or c in 0x2E80..0xA4CF or c in 0xAC00..0xD7A3 or c in 0xF900..0xFAFF or c in 0xFE30..0xFE6F or c in 0xFF00..0xFF60 or c in 0x1F300..0x1F64F or c in 0x1F900..0x1F9FF or c in 0x20000..0x3FFFD: 2
  else: 1

when defined(windows):
  type






    InRec {.importc: "INPUT_RECORD", header: "<windows.h>".} = object
      EventType: uint16
  proc GetConsoleMode(h: Handle, m: ptr int32): int32 {.importc, stdcall, header: "<windows.h>".}
  proc SetConsoleMode(h: Handle, m: int32): int32 {.importc, stdcall, header: "<windows.h>".}
  proc ReadConsoleInputW(h: Handle, r: ptr InRec, n: int32, got: ptr int32): int32 {.importc, stdcall, header: "<windows.h>".}
  proc SetConsoleOutputCP(n: int32): int32 {.importc, stdcall, header: "<windows.h>".}
  proc keyDown(r: ptr InRec): int32 = {.emit: "`result` = `r`->Event.KeyEvent.bKeyDown;".}
  proc keyChar(r: ptr InRec): uint16 = {.emit: "`result` = `r`->Event.KeyEvent.uChar.UnicodeChar;".}
  proc keyVk(r: ptr InRec): uint16 = {.emit: "`result` = `r`->Event.KeyEvent.wVirtualKeyCode;".}
  proc keyMods(r: ptr InRec): int32 = {.emit: "`result` = `r`->Event.KeyEvent.dwControlKeyState;".}
  proc vkSeq(vk, st: int): string =
    ## consoles sans entrée VT : même séquence que les autres terminaux
    let m = 1 + ord((st and 16) != 0) + 2 * ord((st and 3) != 0) + 4 * ord((st and 12) != 0)
    let q = ";" & $m
    case vk
    of 0x70 .. 0x7B: "\e[" & $([11, 12, 13, 14, 15, 17, 18, 19, 20, 21, 23, 24][vk - 0x70]) & q & "~"
    of 0x25 .. 0x28: "\e[1" & q & "DACB"[vk - 0x25]
    of 0x24: "\e[1" & q & "H"
    of 0x23: "\e[1" & q & "F"
    of 0x21: "\e[5" & q & "~"
    of 0x22: "\e[6" & q & "~"
    of 0x2D: "\e[2" & q & "~"
    of 0x2E: "\e[3" & q & "~"
    of 0x20: (if (st and 12) != 0: "\0" else: "")
    else: ""
  var modeIn, modeOut: int32
  var hi16: int
else:
  var saved: Termios
var pend: string
var active = false

proc start*(s: Screen) =
  when defined(windows):
    let (i, o) = (getStdHandle(STD_INPUT_HANDLE), getStdHandle(STD_OUTPUT_HANDLE))
    if GetConsoleMode(i, addr modeIn) == 0: quit "La console a besoin d'un vrai terminal (Windows Terminal, par exemple).", 2
    discard GetConsoleMode(o, addr modeOut)
    discard SetConsoleMode(i, 0x0200 or 0x0008 or 0x0080)       # séquences VT, taille de fenêtre, sans sélection rapide
    discard SetConsoleMode(o, modeOut or 0x0004 or 0x0008)
    discard SetConsoleOutputCP(65001)
  else:
    if isatty(0) == 0 or tcGetAttr(0, addr saved) != 0: quit "La console a besoin d'un vrai terminal. Pour un script : -Q \"requête\" ou -i fichier.sql.", 2
    var t = saved
    t.c_iflag = t.c_iflag and not Cflag(BRKINT or ICRNL or INPCK or ISTRIP or IXON)
    t.c_oflag = t.c_oflag and not Cflag(OPOST)
    t.c_lflag = t.c_lflag and not Cflag(ECHO or ICANON or IEXTEN or ISIG)
    t.c_cc[VMIN] = 0.char; t.c_cc[VTIME] = 0.char
    discard tcSetAttr(0, TCSAFLUSH, addr t)
  s.full = getEnv("COLORTERM").toLowerAscii in ["truecolor", "24bit"] or getEnv("WT_SESSION") != "" or defined(windows)
  active = true
  stdout.write "\e[?1049h\e[?2004h\e[?1002h\e[?1006h\e[2J"
  stdout.flushFile
proc stop*(s: Screen) =
  if not active: return
  active = false
  stdout.write "\e[0m\e[?1006l\e[?1002l\e[?2004l\e[?1049l\e[?25h"
  stdout.flushFile
  when defined(windows):
    discard SetConsoleMode(getStdHandle(STD_INPUT_HANDLE), modeIn)
    discard SetConsoleMode(getStdHandle(STD_OUTPUT_HANDLE), modeOut)
  else: discard tcSetAttr(0, TCSAFLUSH, addr saved)

proc resize*(s: Screen): bool =
  let (w, h) = (max(40, terminalWidth()), max(10, terminalHeight()))
  if w != s.w or h != s.h:
    s.w = w; s.h = h
    s.cur = newSeq[Cell](w * h); s.old = newSeq[Cell](w * h)
    for c in s.old.mitems: c.r = Rune(1)
    result = true
proc put*(s: Screen, x, y: int, t: string, st: Style, maxw = 10000): int {.discardable.} =
  ## écrit un texte, coupé à maxw colonnes ; renvoie la largeur occupée
  if y < 0 or y >= s.h: return
  for r0 in runes(t):
    var r = r0
    if r.int < 32 or r.int == 127: r = Rune(0xB7)
    let w = width(r)
    if w == 0: continue
    if result + w > maxw or x + result + w > s.w: break
    if x + result >= 0:
      s.cur[y * s.w + x + result] = Cell(r: r, st: st)
      if w == 2: s.cur[y * s.w + x + result + 1] = Cell(r: Rune(32), st: st, tail: true)
    result += w
proc fill*(s: Screen, x, y, w, h: int, st: Style, ch = " ") =
  let r = ch.runeAt(0)
  for j in max(0, y) ..< min(s.h, y + h): (for i in max(0, x) ..< min(s.w, x + w): s.cur[j * s.w + i] = Cell(r: r, st: st))
proc text*(s: Screen, x, y, w: int, t: string, st: Style, right = false) =
  ## remplit une zone d'une ligne
  s.fill(x, y, w, 1, st)
  if right:
    let n = min(w, (var k = 0; (for r in runes(t): k += width(r)); k))
    s.put(x + w - n, y, t, st, w)
  else: s.put(x, y, t, st, w)
proc cube(c: int32): int =
  ## couleur la plus proche parmi 256
  proc q(v: int): int = (if v < 48: 0 elif v < 115: 1 else: min(5, (v - 35) div 40))
  let (r, g, b) = (int(c shr 16) and 255, int(c shr 8) and 255, int(c) and 255)
  if abs(r - g) < 10 and abs(g - b) < 14 and r < 238 and r > 7: 232 + (r - 8) div 10
  else: 16 + 36 * q(r) + 6 * q(g) + q(b)
proc sgr(s: Screen, st: Style): string =
  result = "\e[0"
  if st.bold: result.add ";1"
  if st.under: result.add ";4"
  if s.full:
    for (k, c) in [("38", st.fg), ("48", st.bg)]: result.add ";" & k & ";2;" & $((c shr 16) and 255) & ";" & $((c shr 8) and 255) & ";" & $(c and 255)
  else: result.add ";38;5;" & $cube(st.fg) & ";48;5;" & $cube(st.bg)
  result.add "m"
proc show*(s: Screen) =
  ## n'envoie que les cellules modifiées
  var o = "\e[?2026h\e[?25l"
  var st: Style
  var known = false
  for y in 0 ..< s.h:
    var x = 0
    while x < s.w:
      let i = y * s.w + x
      if s.cur[i] == s.old[i]: (inc x; continue)
      o.add "\e[" & $(y + 1) & ";" & $(x + 1) & "H"
      while x < s.w and s.cur[y * s.w + x] != s.old[y * s.w + x]:
        let c = s.cur[y * s.w + x]
        if not c.tail:
          if not known or c.st != st: (st = c.st; known = true; o.add s.sgr(st))
          o.add $c.r
        s.old[y * s.w + x] = c
        inc x
  if s.cx >= 0: o.add "\e[" & $(s.cy + 1) & ";" & $(s.cx + 1) & "H\e[?25h"
  o.add "\e[?2026l"
  stdout.write o
  stdout.flushFile
proc toClipboard*(t: string) =
  ## presse-papiers du système par la séquence OSC 52, comprise par la plupart des terminaux
  if t.len < 100_000: (stdout.write "\e]52;c;" & encode(t) & "\a"; stdout.flushFile)

proc fillInput(ms: int): bool =
  when defined(windows):
    let h = getStdHandle(STD_INPUT_HANDLE)
    if waitForSingleObject(h, ms.int32) != 0: return false
    var rec: array[64, InRec]
    var n: int32
    if ReadConsoleInputW(h, addr rec[0], 64, addr n) == 0: return false
    for i in 0 ..< n:
      if rec[i].EventType == 1 and keyDown(addr rec[i]) != 0:
        let c = keyChar(addr rec[i]).int
        if c == 0: (pend.add vkSeq(keyVk(addr rec[i]).int, keyMods(addr rec[i]).int); continue)
        if c in 0xD800..0xDBFF: hi16 = c
        elif c in 0xDC00..0xDFFF: pend.add $Rune(0x10000 + ((hi16 - 0xD800) shl 10) + (c - 0xDC00))
        else: pend.add $Rune(c)
    true
  else:
    var p = TPollfd(fd: 0, events: POLLIN)
    if poll(addr p, 1, ms.cint) <= 0: return false
    var b: array[8192, char]
    let n = read(0, addr b[0], b.len)
    if n <= 0: return false
    for i in 0 ..< n: pend.add b[i]
    true
proc mods(k: var Key, m: int) = (k.shift = ((m - 1) and 1) != 0; k.alt = ((m - 1) and 2) != 0; k.ctrl = ((m - 1) and 4) != 0)
proc readKey*(ms: int): Key =
  ## touche suivante, ou kNone après ms millisecondes
  if pend.len == 0 and not fillInput(ms): return
  if pend.len == 0: return
  proc take(n: int) = pend = pend[min(n, pend.len) .. ^1]
  let c = pend[0]
  if c == '\e':
    if pend.len == 1: discard fillInput(25)
    if pend.len == 1: (take(1); return Key(k: kEsc))
    if pend[1] == '[' or pend[1] == 'O':
      var i = 2
      if pend[1] == '[' and pend.len > 2 and pend[2] == '<':
        while i < pend.len and pend[i] notin {'M', 'm'}: inc i
        if i >= pend.len: (take(pend.len); return)
        let p = pend[3 ..< i].split(';')
        let up = pend[i] == 'm'
        take(i + 1)
        if p.len == 3:
          try:
            let b = parseInt(p[0])
            return Key(k: kMouse, btn: (if up: -1 else: b and 0x63), x: parseInt(p[1]) - 1, y: parseInt(p[2]) - 1, shift: (b and 4) != 0, ctrl: (b and 16) != 0)
          except ValueError: discard
        return
      while i < pend.len and pend[i] notin {'A'..'Z', 'a'..'z', '~', '^', '$'}: inc i
      if i >= pend.len: (discard fillInput(25); (if i >= pend.len: (take(pend.len); return)))
      let a = pend[2 ..< i].split(';')
      let e = pend[i]
      let ss3 = pend[1] == 'O'
      take(i + 1)
      proc num(j: int, def: int): int = (try: (if j < a.len and a[j] != "": parseInt(a[j]) else: def) except ValueError: def)
      if e == '~' and num(0, 0) == 200:
        var t = ""
        while true:
          let z = pend.find("\e[201~")
          if z >= 0: (t = pend[0 ..< z]; take(z + 6); break)
          if not fillInput(300): (t = pend; pend = ""; break)
        return Key(k: kPaste, text: t.replace("\r\n", "\n").replace("\r", "\n"))
      result.mods num(1, 1)
      case e
      of 'A': result.k = kUp
      of 'B': result.k = kDown
      of 'C': result.k = kRight
      of 'D': result.k = kLeft
      of 'H': result.k = kHome
      of 'F': result.k = kEnd
      of 'Z': (result.k = kTab; result.shift = true)
      of 'P', 'Q', 'R', 'S': (if ss3 or a.len > 1 or e != 'R': (result.k = kF; result.f = ord(e) - ord('P') + 1))
      of 'M': (if ss3: result.k = kEnter)
      of '~':
        case num(0, 0)
        of 1, 7: result.k = kHome
        of 2: result.k = kIns
        of 3: result.k = kDel
        of 4, 8: result.k = kEnd
        of 5: result.k = kPgUp
        of 6: result.k = kPgDn
        of 11 .. 15: (result.k = kF; result.f = num(0, 0) - 10)
        of 17 .. 21: (result.k = kF; result.f = num(0, 0) - 11)
        of 23, 24: (result.k = kF; result.f = num(0, 0) - 12)
        of 25, 26, 28, 29, 31, 32, 33, 34:            # F13 à F20 : Maj+F1… sur certains terminaux
          result.k = kF; result.shift = true
          result.f = (case num(0, 0)
            of 25: 3
            of 26: 4
            of 28: 5
            of 29: 6
            of 31: 7
            of 32: 8
            of 33: 9
            else: 10)
        else: discard
      else: discard
      return
    take(1)                          # Alt+touche
    result = readKey(0)
    result.alt = true
    return
  case c
  of '\r', '\n': (take(1); Key(k: kEnter, ctrl: c == '\n'))
  of '\t': (take(1); Key(k: kTab))
  of '\x7F', '\b': (take(1); Key(k: kBack, ctrl: c == '\b'))
  of '\0': (take(1); Key(k: kChar, ch: Rune(32), ctrl: true))
  of '\x01' .. '\x07', '\x0B', '\x0C', '\x0E' .. '\x1A': (take(1); Key(k: kChar, ch: Rune(c.ord + 96), ctrl: true))
  of '\x1C' .. '\x1F': (take(1); Key(k: kChar, ch: Rune(c.ord + 64), ctrl: true))
  else:
    let n = pend.runeLenAt(0)
    if pend.len < n: discard fillInput(25)
    let r = pend.runeAt(0)
    take(n)
    Key(k: kChar, ch: r)
