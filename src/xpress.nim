# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
## Décompression « LZ77+Huffman », décrite par Microsoft dans [MS-XCA] : celle des sauvegardes compressées de SQL Server.
type XprErr* = object of ValueError
template mal() = raise newException(XprErr, "bloc compressé illisible")
proc xpress*(src: openArray[char], but: var string, maxi = 1 shl 20) =
  ## décompresse un bloc entier ; chaque tranche de 64 Ko a sa table de codes
  but.setLen 0
  var p = 0
  let fin = src.len
  template u16(i: int): uint32 = (if i + 1 < fin: src[i].uint32 or (src[i + 1].uint32 shl 8) else: 0'u32)
  var tab = newSeq[uint16](32768)          # code sur 15 bits -> symbole (9 bits) et longueur (4 bits)
  while p + 260 <= fin:
    var lon: array[512, uint8]
    for i in 0 ..< 256:
      let b = src[p + i].uint8
      lon[2 * i] = b and 15; lon[2 * i + 1] = b shr 4
    p += 256
    var k = 0
    for l in 1 .. 15:
      for s in 0 ..< 512:
        if lon[s].int == l:
          let n = 1 shl (15 - l)
          if k + n > 32768: mal()
          let v = uint16(s or (l shl 9))
          for q in k ..< k + n: tab[q] = v
          k += n
    if k != 32768: mal()
    var bits = (u16(p) shl 16) or u16(p + 2)
    p += 4
    var reste = 16
    template avance(n: int) =
      if n > 0: bits = bits shl n
      reste -= n
      if reste < 0:
        bits = bits or (u16(p) shl (-reste))
        p += 2
        reste += 16
    let lim = but.len + 65536
    while but.len < lim:
      let v = tab[bits shr 17].int
      let s = v and 511
      avance(v shr 9)
      if s < 256: but.add chr(s)
      elif s == 256 and p >= fin: return
      else:
        var l = (s - 256) and 15
        let o = (s - 256) shr 4
        if l == 15:
          if p >= fin: mal()
          l = src[p].int; inc p
          if l == 255:
            l = u16(p).int; p += 2
            if l == 0: (l = int(u16(p) or (u16(p + 2) shl 16)); p += 4)
            if l < 15: mal()
            l -= 15
          l += 15
        l += 3
        var d = 1
        if o > 0:
          d = int(bits shr (32 - o)) or (1 shl o)
          avance(o)
        let a = but.len
        if d > a or a + l > maxi: mal()
        but.setLen a + l
        for i in 0 ..< l: but[a + i] = but[a - d + i]
