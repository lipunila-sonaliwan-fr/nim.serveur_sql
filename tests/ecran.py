# SPDX-License-Identifier: AGPL-3.0-only
# © 2026 Jean-Marc QUÉRÉ, sonaliwan.fr
"""Pilote la console dans un émulateur de terminal (pyte)."""
import os,pty,select,time,pyte,struct,fcntl,termios,signal
ICI=os.path.dirname(os.path.abspath(__file__))
class C:
    def __init__(s,*a,w=150,h=44,bin=None,env={}):
        s.scr=pyte.Screen(w,h);s.st=pyte.ByteStream(s.scr);s.w=w;s.h=h
        s.pid,s.fd=pty.fork()
        if s.pid==0:
            os.environ.update(TERM='xterm-256color',COLORTERM='truecolor',SQLNIM_MDP='Test-1234',**env)
            b=bin or os.path.join(ICI,'../bin/console');b=[b] if isinstance(b,str) else b
            time.sleep(.2);os.execvp(b[0],b+list(a))
        fcntl.ioctl(s.fd,termios.TIOCSWINSZ,struct.pack('HHHH',h,w,0,0))
    def lire(s,t=.3):
        fin=time.time()+t
        while time.time()<fin:
            if select.select([s.fd],[],[],.03)[0]:
                try:b=os.read(s.fd,65536)
                except OSError:return
                s.st.feed(b.replace(b'\x1b[?2026h',b'').replace(b'\x1b[?2026l',b''))
    def tape(s,t,w=.25): os.write(s.fd,t.encode());s.lire(w)
    def ecran(s): return '\n'.join(l.rstrip() for l in s.scr.display)
    def attend(s,x,t=8):
        fin=time.time()+t
        while time.time()<fin:
            if x in s.ecran(): return True
            s.lire(.1)
        return False
F=dict(F1='\x1bOP',F3='\x1bOR',F5='\x1b[15~',F6='\x1b[17~',F7='\x1b[18~',F8='\x1b[19~',F9='\x1b[20~',F10='\x1b[21~',F11='\x1b[23~',F12='\x1b[24~',sF5='\x1b[15;2~',sF9='\x1b[20;2~',sF11='\x1b[23;2~',aF5='\x1b[15;3~',HAUT='\x1b[A',BAS='\x1b[B',DROITE='\x1b[C',GAUCHE='\x1b[D',ENTREE='\r',ECHAP='\x1b',FIN='\x1b[F',cFIN='\x1b[1;5F',cDEB='\x1b[1;5H')
def image(c,f):
    from PIL import Image,ImageDraw,ImageFont
    fo=ImageFont.truetype('/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf',15);W,H=9,19
    im=Image.new('RGB',(c.w*W,c.h*H));d=ImageDraw.Draw(im)
    h=lambda x,k:'#'+(x if len(x)==6 and x!='default' else k)
    for y in range(c.h):
        for x in range(c.w):
            q=c.scr.buffer[y][x];d.rectangle([x*W,y*H,x*W+W,y*H+H],fill=h(q.bg,'15181d'))
        for x in range(c.w):
            q=c.scr.buffer[y][x]
            if q.data.strip():d.text((x*W,y*H+1),q.data,font=fo,fill=h(q.fg,'d3d8df'))
    if not c.scr.cursor.hidden:
        x,y=c.scr.cursor.x,c.scr.cursor.y;d.rectangle([x*W,y*H,x*W+1,y*H+H],fill='#ffffff')
    im.save(f)
