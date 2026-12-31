"""Directos simulados con todo lo que puede salir mal, al azar: cortes, atorones, relojes que brincan, datos corruptos, mezcladores que
truenan y órdenes del teléfono en cualquier momento. Cada número es una sesión distinta y siempre sale igual.

    python3 -B pruebas/test_caos.py 200        doscientas sesiones, desde la 1
    python3 -B pruebas/test_caos.py 1 35       solo la 35, para ver qué falló"""
import os
import random
import struct
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_video as base                                          # noqa: E402
from test_video import A, AAC, AVC, B, DRON, Rig, tq               # noqa: E402

KEYS = A, B, DRON
OTHER = AVC[:-4] + b'\x68\xeb\xec\xb3'                             # el mismo tamaño con otro encabezado
JUNK = (b'\x17', b'\x17\0', b'\x27\1\0\0', b'\x1c\0' + bytes(9), b'\x90hvc1' + bytes(9), b'\x90avc1' + bytes(9), b'\xaf', b'\xaf\0',
        b'\xaf\0\x12\x08', b'\xaf\1', b'\x2f\1\1\1', OTHER)
BLACK = [b for c in map(tq.Cover, (720, 1080)) for b in (c.avc, *c.frames)]
SILENCE = [tq.quiet(c)[0][2:] for c in (AAC, b'\xaf\0\x12\x08')]
STILL, HUSH = 3000, 4000        # lo más que se acepta sin imagen nueva, o sin voz, habiendo una cámara sana


class Session:
    def __init__(self, seed):
        d = self.dice = random.Random(seed)
        self.rig = r = Rig(aire=d.choice((A, None)), tipos={A: 'dji', B: 'dji', DRON: 'fly'}, registrada=True, respaldo=d.random() < 0.8,
                           voz=d.choice((None, A, B)), solo=d.random() < 0.3, recuadro={'on': d.random() < 0.7, 'k': d.choice(KEYS)},
                           buferes={k: d.choice((0, 0, 300, 500, 1500)) for k in KEYS}, autos=[k for k in KEYS if d.random() < 0.5])
        self.log, self.still, self.hush, self.worst, self.covers, self.asked = [], 0, 0, [0, 0], [], []
        plain = r.step

        def step():
            plain()
            if int(r.now) % 100 == 0:
                self.watch()
        r.step = step
        for key in KEYS:
            if d.random() < 0.85:
                self.connect(key)

    def note(self, *words):
        self.log.append('%.1f %s' % ((self.rig.now - 1e6) / 1000, ' '.join(map(str, words))))

    def connect(self, key):
        d = self.dice
        self.rig.cam(key, audio=key != DRON or d.random() < 0.3, gop=d.choice((30, 30, 60, 120)), speed=d.choice((1, 1, 1.0003, 0.9997)),
                     lag=d.choice((0, 0, 40, 400)), avc=d.choice((AVC, AVC, OTHER)))

    def cut(self, key):
        c = self.rig.cams.get(key)
        if c and c.link.camera:
            c.on = False
            self.rig.s.leave(c.link)

    def watch(self):
        """Cada décima de segundo: si hay una cámara sana, tiene que verse algo nuevo y oírse una voz."""
        r, s, now = self.rig, self.rig.s, self.rig.now
        well = [k for k, c in r.cams.items() if c.on and not c.held and c.link.camera and k not in s.off and s.cameras.get(k)
                and s.cameras[k].good and now - s.cameras[k].good > 1000 and s.cameras[k].alive(now)
                and not s.cameras[k].old]             # recién destapado, todavía no manda un cuadro completo nuevo
        on = s.out and s.out.on
        if s.hidden:                                # tapado: negro parejo aunque no haya cámaras
            self.still = self.hush = 0
            assert not on or now - max(at for at, kind, _, b in r.out[-60:] if kind == 9) <= 200, 'tapado y sin imagen'
            return
        if on and any(c.hold > now - 200 for c in s.cameras.values()):
            self.still = self.hush = 0              # un búfer más grande detiene la imagen ese tanto: es lo que se pidió
            return
        should = well and (s.spare or s.chosen in well or not s.chosen)
        self.still = self.still + 100 if should and (not on or now - s.real > 400) else 0
        heard = [k for k in well if s.cameras[k].aac and now - s.cameras[k].sound < 200 and s.cameras[k].taken >= s.clean]
        should = s.voice in heard or not (s.voice and s.only) and any(s.cameras[k].kind != 'fly' for k in heard) and \
            (s.spare or s.air and s.air.key in heard and s.air.kind != 'fly')
        self.hush = self.hush + 100 if should and on and now - s.spoke > 400 else 0
        self.worst = [max(a, b) for a, b in zip(self.worst, (self.still, self.hush))]
        assert self.still <= STILL, '%d ms sin imagen nueva con %s sana' % (self.still, well)
        assert self.hush <= HUSH, '%d ms sin voz con %s sana' % (self.hush, heard)

    def event(self):
        r, d = self.rig, self.dice
        s, q, key = r.s, d.random(), d.choice(KEYS)
        c = r.cams.get(key)
        r.kind = {'fps': d.choice((30, 30, 30, 30, 20)), 'late': d.choice((40, 40, 320, 1500)), 'bad': d.choice(((), (), (), ('copia',), ('copia', 'chip'))),
                  'boot': d.choice((50, 50, 1500, 9000))}
        order = None
        if q < 0.08:
            order = {'aire': key}
        elif q < 0.14:      # una escena de la app: la grande, el recuadro y la voz en una sola orden
            order = {'aire': key, 'voz': d.choice((None, None, *KEYS)), 'recuadro': {'on': d.random() < 0.7, 'k': d.choice([k for k in KEYS if k != key]),
                     'tam': d.randint(15, 60), 'esq': d.choice(('ai', 'ad', 'bi', 'bd')), 'forma': d.choice(('original', 'cuadrado', 'circulo'))}}
        elif q < 0.20:
            order = {'recuadro': {'k': key}}
        elif q < 0.27:
            order = {'recuadro': {'on': d.random() < 0.8}}
        elif q < 0.32:
            order = {'apagadas': [k for k in KEYS if d.random() < 0.2]}
        elif q < 0.36:
            order = {'tapado': len(self.covers) % 2 == 0}
        elif q < 0.38:
            order = {'buferes': {k: d.choice((0, 0, 300, 500, 1500, 3000)) for k in KEYS}, 'autos': [k for k in KEYS if d.random() < 0.5]}
        elif q < 0.40:
            order = {'voz': d.choice((None, *KEYS)), 'solo': d.random() < 0.3}
        elif q < 0.43:
            order = {'respaldo': d.random() < 0.7}
        elif q < 0.46:
            order = {'recuadro': {'tam': d.randint(15, 100), 'esq': d.choice((None, 'ai', 'bd'))}}
        elif q < 0.58:
            self.note('se corta', key)
            self.cut(key)
            r.run(d.uniform(0.1, 25))
            if key not in s.off:
                self.note('vuelve', key)
                self.connect(key)
        elif q < 0.62 and c and c.on:
            self.note('se conecta otra vez sin colgar', key)
            self.connect(key)
        elif q < 0.76 and c:
            wait = d.choice((0.2, 0.5, 1, 2, 4, 9))
            self.note('se atora', key, wait)
            c.held = True
            r.run(wait)
            c.held = False
        elif q < 0.80 and c:
            jump = d.uniform(-400, 2500)
            self.note('brinca su reloj', key, round(jump))
            c.t0 -= jump
        elif q < 0.84 and r.mixers and r.mixers[-1].on:
            self.note('se atora el mezclador')
            r.mixers[-1].stuck = True
        elif q < 0.88 and s.inset.link:
            self.note('truena el mezclador')
            r.mixers[-1].on = False
            s.inset.fail('se cerró')
        elif q < 0.90 and s.out:
            self.note('BELABOX cierra')
            s.out.transport.close()
        elif q < 0.94:
            self.note('se atoran todas')
            for x in r.cams.values():
                x.held = True
            r.run(d.choice((0.5, 1, 3, 8)))
            for x in r.cams.values():
                x.held = False
        elif c and c.on:
            self.note('manda basura', key)
            for _ in range(d.randint(1, 30)):
                body = d.choice((*JUNK, AVC[:d.randrange(1, len(AVC))], base.blob(d, d.randrange(1, 40))))
                if not c.link.camera:
                    break
                try:
                    c.link.take(d.choice((8, 9, 9, 18)), d.choice((c.n * 33, 0, 2 ** 31, d.randrange(10 ** 7))), body)
                except (ValueError, IndexError, KeyError, TypeError, struct.error):
                    self.cut(key)          # lo mismo que hace la conexión de verdad
                    break
            if c.link.camera:
                self.connect(key)
        if d.random() < 0.15:
            order = {**(order or {}), 'labios': {k: d.choice((-3000, -500, 50, 400, 2000)) for k in KEYS if d.random() < 0.5}}
        if order:
            self.note(order)
            if 'tapado' in order:
                self.covers.append(len(r.out))
                if not order['tapado']:
                    self.asked.append(r.now)
            s.order(order)
        r.run(d.choice((0.1, 0.3, 1, 3, 10)))

    def settle(self):
        """Todo prendido y sano. En minuto y medio tiene que quedar perfecto."""
        r = self.rig
        self.note('calma')
        r.kind = {}
        r.s.order({'apagadas': [], 'respaldo': True, 'aire': A, 'voz': None, 'labios': {}, 'solo': False, 'buferes': {k: 500 for k in KEYS},
                   'autos': [k for k in KEYS if self.dice.random() < 0.5], 'recuadro': {'on': True, 'k': B}})
        if len(self.covers) % 2:
            self.covers.append(len(r.out))
            self.asked.append(r.now)
            r.s.order({'tapado': False})
        for key in (A, B):
            self.connect(key)
        if r.mixers:
            r.mixers[-1].stuck = False
        r.run(100)
        since, closed = len(r.out), r.closed
        r.run(20)
        out = r.out[since:]
        seen, state = base.Insets.who(r), r.s.report()['recuadro']
        assert seen == (A, B) and state['estado'] == 'va', 'al final se ve %s, %s' % (seen, state)
        assert r.closed == closed, 'se cerró en calma'
        for kind, least, most in ((9, 590, 50), (8, 900, 45)):
            at = [ts for _, k, ts, b in out if k == kind and b[1] == 1]
            jump = max(b - a for a, b in zip(at, at[1:]))
            assert len(at) >= least and jump <= most, 'disparejo en calma (%d): %d, brinco de %d ms' % (kind, len(at), jump)

    def clocks(self):
        """En cada conexión con BELABOX la hora nunca retrocede ni se adelanta."""
        last, began = {}, 0
        for now, kind, ts, _ in self.rig.out:
            if kind == 18 and ts == 0:
                last, began = {}, now
            if kind in (8, 9):
                assert ts >= last.get(kind, 0) - 0.01, 'la hora retrocede de %d a %d' % (last[kind], ts)
                assert ts - (now - began) < 1500, 'hora %d ms adelantada' % (ts - (now - began))
                last[kind] = ts

    def privacy(self):
        """Tapado no sale ni un cuadro ni un sonido de las cámaras. Y lo primero después de cada encabezado es un cuadro completo."""
        fresh = False
        for i, (now, kind, _, b) in enumerate(self.rig.out):
            hidden, black = sum(n <= i for n in self.covers) % 2, b in BLACK
            if kind == 9:
                assert black or not hidden, 'se vio una cámara estando tapado, en %.1f' % ((now - 1e6) / 1000)
                assert not fresh or b[1] == 0 or b[0] >> 4 == 1, 'entró a media secuencia'
                fresh = b[1] == 0
            elif kind == 8 and hidden and b[1] == 1:
                assert b[2:] in SILENCE, 'se oyó una cámara estando tapado, en %.1f' % ((now - 1e6) / 1000)
            if kind in (8, 9) and b[1] == 1 and not black:
                asked = max((t for n, t in zip(self.covers[1::2], self.asked) if n <= i), default=0)
                old = asked - min(base.shot(b, kind), default=asked)
                assert old <= 0, 'salió algo (%d) de %d ms antes de destapar, en %.1f' % (kind, old, (now - 1e6) / 1000)

    def play(self, events=60):
        for _ in range(events):
            self.event()
        self.settle()
        self.clocks()
        self.privacy()


class Chaos(unittest.TestCase):
    def test_sessions(self):
        for seed in range(1, 13):
            session = Session(seed)
            try:
                session.play()
            except Exception as e:
                self.fail('sesión %d: %s: %s\n%s' % (seed, type(e).__name__, e, '\n'.join(session.log[-12:])))


if __name__ == '__main__':
    many, first = (list(map(int, sys.argv[1:])) + [100, 1][len(sys.argv) - 1:])[:2]
    wrong, worst = 0, [0, 0]
    for seed in range(first, first + many):
        session = Session(seed)
        try:
            session.play()
        except Exception as e:
            wrong += 1
            print('\nsesión %d: %s: %s' % (seed, type(e).__name__, e), *session.log[-12:], sep='\n  ')
            if many == 1:
                raise
        worst = [max(a, b) for a, b in zip(worst, session.worst)]
    print('%d sesiones, %d con fallas. Lo más sin imagen nueva: %.1f s. Lo más sin voz: %.1f s.' % (many, wrong, worst[0] / 1000, worst[1] / 1000))
    sys.exit(bool(wrong))
