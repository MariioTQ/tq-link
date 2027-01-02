"""Pruebas de la entrada de varias cámaras. El reloj se simula para probar horas enteras en un momento."""
import collections
import asyncio
import ctypes
import hashlib
import importlib.util
import json
import os
import random
import struct
import sys
import tempfile
import time
import types
import unittest
import unittest.mock

try:
    import fcntl
except ImportError:
    sys.modules['fcntl'] = types.ModuleType('fcntl')
HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location('tq_link_video', os.path.join(HERE, '..', 'tq-link.py'))
tq = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tq)
T = 'k7m2p-'
REAL = tq.ms, lambda *a: None
A, B, DRON = T + 'daaaaaa', T + 'dbbbbbb', T + 'dron'
# Encabezado H.264 real de 1920 × 1080 (con recorte de 1088) y su audio AAC de 48 kHz en estéreo.
SPS = bytes.fromhex('6764002aacd940780227e5c05a808080a0000003002000000781e30632c0')
AVC = b'\x17\0\0\0\0' + b'\x01\x64\x00\x2a\xff\xe1' + struct.pack('!H', len(SPS)) + SPS + b'\x01\x00\x04\x68\xeb\xec\xb2'
AAC = b'\xaf\x00\x11\x90'


class Pipe:
    """Un transporte de mentiras."""
    def __init__(self):
        self.sent, self.closed = bytearray(), False

    def write(self, data):
        self.sent += data

    def get_extra_info(self, name):
        return None

    def get_write_buffer_size(self):
        return 0

    def close(self):
        self.closed = True
    abort = close


def shot(body, kind=9):
    """Cuándo se grabó lo que trae ese cuadro o ese pedacito de voz: una hora, o dos si viene con recuadro. El silencio no trae."""
    if kind == 8:
        return struct.unpack('!d', body[6:14]) if len(body) == 14 else ()
    if body[9] < 100:
        return struct.unpack('!d', body[10:18])
    return [t for t in struct.unpack('!dd', body[10:26]) if t >= 0]


class FakeMixer:
    """Hace lo que el mezclador de verdad: abre cada cámara en un ratito y regresa 30 cuadros por segundo, D ms después."""
    D = 250

    def __init__(self, rig, fps=30, late=40, asked=None, bad=(), boot=50):
        self.rig, self.fps, self.late, self.asked, self.bad, self.transport = rig, fps, late, asked, bad, Pipe()
        self.on, self.stuck, self.gens, self.fed, self.laid = True, False, {}, {}, None
        self.n = self.sent = 0
        self.taken = {}                         # cuándo se grabó lo último de cada cámara
        self.drawn = {'main': (0, -1), 'inset': (0, -1)}         # lo que está dibujado en cada lugar: su generación y esa hora
        self.baking = collections.deque(maxlen=3)       # lo que dibuja sale codificado un poco después
        self.ready, self.said, self.mute = [], None, False
        self.cover = self.covered = None
        self.began = self.told = rig.now
        self.boot, self.awake, self.early = rig.now + boot, False, 0       # cuánto tarda en cargar, y lo que le mandaron antes

    def send(self, kind, slot, at, body):
        self.early += not self.awake and kind != b'J'
        if kind == b'C':
            self.gens[slot], self.fed[slot] = [int(at), float('inf')], None
            self.taken.pop(slot, None)          # sigue dibujada la de antes, hasta que abra la nueva
        elif kind == b'X':
            self.gens.pop(slot, None)
            self.fed.pop(slot, None)
        elif kind in (b'V', b'G'):
            if self.fed[slot] is None:
                assert body[0] >> 4 == 1, 'cada cámara empieza en un cuadro completo'
                self.gens[slot][1] = self.rig.now + 60
            self.fed[slot] = at
            self.taken[slot] = struct.unpack('!d', body[10:18])[0]
        elif kind == b'T':
            self.cover = bool(slot)             # el relevo de la salida directa: lo confirma en su siguiente vuelta
        else:
            m = json.loads(body)
            if 'lienzo' in m:
                self.cover = m.get('tapado', False) if m.get('virtual') else None
                self.size, self.D, self.way = m['lienzo'], m['latencia'], m['modo']
            else:
                self.laid = m

    def close(self):
        self.on = False

    def step(self):
        now, inset = self.rig.now, self.rig.s.inset
        if not self.on or self.stuck or now < self.boot:
            return
        if not self.awake:
            self.awake, self.began, self.told = True, now, now
            inset.hear(b'J', 0, json.dumps({'listo': True, 'virtual': inset.virtual}).encode())
        if self.cover != self.covered:
            self.covered = self.cover
            inset.hear(b'J', 0, json.dumps({'tapado': self.cover}).encode())
        ready = [g for g, t in self.gens.values() if t <= now]
        if ready != self.ready:
            self.ready = ready
            inset.hear(b'J', 0, json.dumps({'listos': ready}).encode())
        while self.on and self.laid and self.began + self.D + self.n * 1000 / self.fps <= now:
            if self.n == 0:
                inset.hear(b'C', 0, AVC[5:])
            key = self.n % 30 == 0
            for place in ('main', 'inset'):
                slot = self.laid[place]
                if slot in self.gens and self.gens[slot][1] <= now and slot in self.taken:     # si no, sigue lo que ya estaba dibujado
                    self.drawn[place] = self.gens[slot][0], self.taken[slot]
            self.baking.append((self.drawn['main'], self.drawn['inset'] if self.laid['inset'] >= 0 else (0, -1)))
            (big, main), (small, over) = self.baking[0]
            if (big, small) != self.said and not self.mute:
                self.said = big, small
                inset.hear(b'J', 0, json.dumps({'grande': big, 'pintado': small}).encode())
            if inset.virtual:
                inset.hear(b'P', now, struct.pack('!II', big, small))
            else:
                inset.hear(b'V' if key else b'v', self.began + self.n * 1000 / self.fps, struct.pack('!IB', self.n, 100 + self.laid['main'] * 10 + self.laid['inset'] + 1)
                           + struct.pack('!dd', main, over))
            self.n += 1
        if self.on and now - self.told >= 1000:
            m = {'listos': [g for g, t in self.gens.values() if t <= now], 'atraso': self.late, 'fps': self.n - self.sent}
            if self.asked:
                m['pide'] = self.asked
            if self.way in self.bad:
                m['error'] = 'el chip no entrega la imagen en grande'
            self.told, self.sent = now, self.n
            inset.hear(b'J', 0, json.dumps(m).encode())


def blob(dice, n):
    return bytes(dice.getrandbits(8) for _ in range(n))


class Rig:
    """Un estudio con reloj de mentiras: cam() conecta una cámara y run() deja pasar el tiempo."""
    def __init__(self, **order):
        self.now, self.cams, self.out, self.closed = 1e6, {}, [], 0
        tq.ms = lambda: self.now
        tq.log = lambda *a: None
        self.s = tq.Studio()
        self.s.order({'token': 'k7m2p', **order})
        self.mixers, self.kind = [], {}    # los mezcladores que se han abierto, y cómo sale el siguiente

    def cam(self, key, audio=True, gop=30, speed=1.0, lag=0, avc=AVC, mbps=0):
        link = tq.Incoming(self.s)
        link.connection_made(Pipe())
        self.s.publish(link, key)
        c = self.cams[key] = types.SimpleNamespace(link=link, t0=self.now, n=0, a=0, audio=audio, gop=gop, speed=speed, lag=lag, mbps=mbps, on=True, held=False, wait=[], id=len(self.cams))
        self.put(c, 9, 0, avc)
        if audio:
            self.put(c, 8, 0, AAC)
        return c

    def put(self, c, kind, ts, body):
        c.wait.append((kind, ts, body))
        if not c.held:
            for kind, ts, body in c.wait:
                c.link.heard = self.now
                c.link.take(kind, ts, body)
            c.wait.clear()

    def step(self):
        self.now += 10
        self.s.flow()
        for c in self.cams.values():
            if not c.on:
                continue
            t = (self.now - c.t0) * c.speed - c.lag
            while c.n * 100 / 3 <= t:
                key = c.n % c.gop == 0
                self.put(c, 9, int(c.n * 100 / 3), (b'\x17' if key else b'\x27') + b'\1\0\0\0' + struct.pack('!IBd', c.n, c.id, self.now) + bytes((3 if key else 1) * int(c.mbps * 1e6 / 240 / (1 + 2 / c.gop)) if c.mbps else 9000 if key else 400))
                c.n += 1
            while c.audio and c.a * 64 / 3 <= t:
                self.put(c, 8, int(c.a * 64 / 3), b'\xaf\x01' + struct.pack('!Id', c.a, self.now))
                c.a += 1
        if int(self.now) % 100 == 0:
            if self.s.tick():
                self.belabox()
            if self.s.inset.tick(self.now):
                self.mixers.append(FakeMixer(self, **self.kind))
                self.s.inset.start(self.mixers[-1])
        if self.mixers:
            self.mixers[-1].step()

    def belabox(self):
        """Contesta como el servidor de BELABOX: acepta la señal."""
        rig = self

        class Out(tq.Outgoing):
            def send(self, kind, ts, body):
                rig.out.append((rig.now, kind, ts, body))
        o = Out(self.s.begin, self.s.lost)
        o.transport, o.on, o.wrong = Pipe(), True, None

        def close():
            self.closed += 1
            o.on = False
            self.s.lost(o)
        o.transport.close = o.transport.abort = close
        self.s.out = o
        self.s.begin(o)

    def run(self, seconds):
        start = len(self.out)
        for _ in range(int(seconds * 100)):
            self.step()
        return self.out[start:]

    def air(self):
        return self.s.report()['aire']


class Wire(unittest.TestCase):
    def test_amf(self):
        v = ['publish', 3.0, None, True, {'app': 'ñ', 'n': {'a': 1.0}}]
        self.assertEqual(tq.unamf(tq.amf(*v)), v)
        for i in range(len(tq.amf(*v))):
            tq.unamf(tq.amf(*v)[:i])            # cortado donde sea, no truena
        self.assertEqual(tq.unamf(b'\x03' + b'\0\1a\x03' * 5000), [])

    def test_chunks_in_any_piece(self):
        """El mismo flujo, con trozos de 128 y 4096, entregado a pedazos al azar."""
        dice = random.Random(7)
        for size in (128, 4096):
            messages = [(9, 0, bytes(5)), (8, 5, b'x' * 300), (9, 33, blob(dice, 150000)), (8, 40, b''), (9, 0xFFFFFF + 9, blob(dice, size * 5)), (20, 0xFFFFFF + 10, b'z')]
            data = tq.packet(2, 1, 0, struct.pack('!I', size), size=128)
            data += b''.join(tq.packet({8: 4, 9: 6}.get(k, 3), k, 1, b, ts, size) for k, ts, b in messages)
            for most in (1, 7, 1000, 60000, len(data)):
                if most == 1:
                    piece, want = data[:40000], None
                else:
                    piece, want = data, messages
                c, got, i = tq.Chunks(), [], 0
                while i < len(piece):
                    n = dice.randint(1, most)
                    got += c.feed(piece[i:i + n])
                    i += n
                self.assertEqual(got, messages[:2] if want is None else want)

    def test_chunks_interleaved_and_relative(self):
        """Audio metido a la mitad de un cuadro y horas relativas (fmt 1, 2 y 3), como mandan las cámaras."""
        v, c = bytes(range(256)) * 2, tq.Chunks()
        head = lambda fmt, ch, ts, *rest: bytes([fmt << 6 | ch]) + ts.to_bytes(3, 'big') + b''.join(rest)
        data = head(0, 6, 100, (512).to_bytes(3, 'big'), b'\x09', b'\1\0\0\0') + v[:128]
        data += head(0, 4, 90, (3).to_bytes(3, 'big'), b'\x08', b'\1\0\0\0') + b'abc'
        for i in (128, 256, 384):
            data += b'\xc6' + v[i:i + 128]
        data += head(1, 6, 33, (2).to_bytes(3, 'big'), b'\x09') + b'k1' + head(2, 6, 34) + b'k2' + b'\xc6k3'
        self.assertEqual(c.feed(data), [(8, 90, b'abc'), (9, 100, v), (9, 133, b'k1'), (9, 167, b'k2'), (9, 201, b'k3')])

    def test_long_streams(self):
        """Pasadas 4 h 39 min la hora va aparte: unos equipos la repiten en cada trozo y otros no."""
        body, ts = b'\x01' * 300, 0x1000000
        one = b'\x06\xff\xff\xff' + (300).to_bytes(3, 'big') + b'\x09\1\0\0\0' + struct.pack('!I', ts)
        repeat = one + body[:128] + b'\xc6' + struct.pack('!I', ts) + body[128:256] + b'\xc6' + struct.pack('!I', ts) + body[256:]
        plain = one + body[:128] + b'\xc6' + body[128:256] + b'\xc6' + body[256:]
        for data in (repeat, plain):
            self.assertEqual(tq.Chunks().feed(data), [(9, ts, body)])

    def test_garbage(self):
        dice = random.Random(3)
        for _ in range(300):
            link = tq.Incoming(tq.Studio())
            link.connection_made(Pipe())
            link.data_received(b'\x03' + bytes(1536) if dice.random() < 0.8 else blob(dice, 1600))
            link.data_received(bytes(1536) + blob(dice, dice.randint(1, 400)))   # nunca lanza un error hacia afuera
        self.assertRaises(ValueError, tq.Chunks().feed, b'\x06\0\0\0\xff\xff\xff\x09\1\0\0\0')

    def test_picture(self):
        self.assertEqual(tq.picture(AVC[5:]), (1920, 1080))

    def test_quiet(self):
        self.assertEqual(tq.quiet(AAC)[1], 1024 / 48)
        self.assertAlmostEqual(tq.quiet(b'\xaf\0\x12\x08')[1], 1024 / 44.1)      # 44.1 kHz mono
        self.assertIsNone(tq.quiet(b'\xaf\0\x2b\x92\x08\0'))                     # HE-AAC


class Air(unittest.TestCase):
    def check(self, rig, start=0, gap=1700):
        """Lo que recibió BELABOX: la hora nunca retrocede y ni la imagen ni el audio dejan de avanzar."""
        for kind in (8, 9):
            at = [(now, ts) for now, k, ts, _ in rig.out[start:] if k == kind]
            self.assertTrue(all(a[1] <= b[1] for a, b in zip(at, at[1:])))
            self.assertLessEqual(max(b[0] - a[0] for a, b in zip(at, at[1:])), gap)
        # Si falta un pedazo o cambia la cámara, sigue en un cuadro completo: si no, se vería con manchas.
        frames = [(b[9], struct.unpack('!I', b[5:9])[0], b[0] == 0x17) for _, k, _, b in rig.out[start:] if k == 9 and b[1] == 1 and len(b) > 300]
        for a, b in zip(frames, frames[1:]):
            self.assertTrue(b[2] or b[:2] == (a[0], a[1] + 1), (a, b))

    def test_first_packet_after_eleven_seconds_and_clock_restart(self):
        camera = tq.Camera(A, 'dji')
        now = camera.turn + 11000
        self.assertEqual(camera.clock(35000, now), now)
        camera.clock(35100, now + 500)
        self.assertEqual(camera.worst[-1], 400)
        self.assertEqual(camera.clock(0, now + 600), now + 600)
        self.assertEqual(max(camera.worst), 0)

    def test_two_cameras(self):
        rig = Rig(aire=A)
        rig.cam(A), rig.cam(B)
        rig.run(3)
        self.assertEqual(rig.air(), A)
        start = len(rig.out)
        rig.s.order({'aire': B})
        rig.run(1.2)
        self.assertEqual(rig.air(), B)
        self.check(rig, start, gap=60)             # no se espera ni un cuadro al cambiar
        frames = [(b[9], struct.unpack('!I', b[5:9])[0], b[0] == 0x17) for _, k, _, b in rig.out[start:] if k == 9 and b[1] == 1]
        first = next(i for i, f in enumerate(frames) if f[0] == 1)
        self.assertTrue(frames[first][2])          # la nueva entra con una imagen completa
        self.assertTrue(all(f[0] == 0 for f in frames[:first]) and all(f[0] == 1 for f in frames[first:]))
        for part in (frames[:first], frames[first:]):
            self.assertEqual([f[1] for f in part], list(range(part[0][1], part[0][1] + len(part))))   # y no se pierde ninguna
        self.assertEqual(rig.closed, 0)

    def test_turned_off_is_not_the_chosen_one(self):
        rig = Rig(aire=B)
        rig.cam(A), rig.cam(B)
        rig.run(2)
        rig.s.order({'apagadas': [B]})
        self.assertEqual(rig.s.report()['elegida'], A)   # el teléfono no debe leer que «vuelve» la que apagaste
        rig.run(2)
        self.assertEqual((rig.air(), rig.s.report()['elegida']), (A, A))

    def test_long_cut(self):
        rig = Rig()
        c = rig.cam(A)
        rig.run(5)
        c.held = True                              # el WiFi se atora: nada llega, pero nada se cierra
        rig.run(3)
        self.assertEqual(rig.s.report()['salida'], 'fija')
        rig.run(3)
        c.held = False                             # y de golpe llegan los 6 segundos atrasados
        rig.run(1.5)
        self.assertEqual((rig.air(), rig.closed), (A, 0))
        rig.run(5)
        self.check(rig)
        now, _, ts, _ = rig.out[-1]
        self.assertLess(now - rig.s.epoch - ts, 100)   # el corte no dejó retraso

    def test_late_camera_is_not_locked_out(self):
        """Después del corte, la cámara se queda 3 s atrasada para siempre. Tiene que volver a verse."""
        rig = Rig()
        c = rig.cam(A)
        rig.run(5)
        c.on = False
        rig.run(4)
        c.on, c.t0 = True, c.t0 + 4000
        rig.run(4)
        self.assertEqual(rig.air(), A)
        self.assertTrue(rig.s.report()['entradas'][0]['oye'])
        self.assertGreater(sum(b[:2] == b'\xaf\x01' and len(b) == 14 for _, _, _, b in rig.run(2)), 80)   # audio de verdad, no silencio
        self.check(rig)

    def test_same_camera_again(self):
        """Se cayó su WiFi sin colgar. Vuelve con la misma llave y entra a la primera."""
        rig = Rig()
        old = rig.cam(A)
        rig.run(5)
        old.on = False
        rig.run(4)
        rig.cam(A)
        self.assertTrue(old.link.transport.closed)
        rig.run(1.5)
        self.assertEqual((rig.air(), rig.closed), (A, 0))
        rig.s.leave(old.link)                      # el cierre de la vieja llega tarde: no afecta a la nueva
        rig.run(1)
        self.assertEqual(rig.air(), A)
        self.check(rig)

    def test_spare(self):
        rig = Rig(aire=A)
        a = rig.cam(A)
        rig.cam(B)
        rig.run(4)
        a.on = False
        rig.s.leave(a.link)
        rig.run(1.2)
        self.assertEqual(rig.air(), B)
        self.assertEqual(rig.s.chosen, A)          # sigue siendo tu elegida
        rig.cam(A)
        rig.run(3)
        self.assertEqual(rig.air(), B)             # se espera a que venga pareja
        rig.run(5)
        self.assertEqual(rig.air(), A)
        self.check(rig)

    def test_no_spare(self):
        rig = Rig(aire=A, respaldo=False)
        a = rig.cam(A)
        rig.cam(B)
        rig.run(4)
        a.on = False
        rig.s.leave(a.link)
        rig.run(5)
        self.assertEqual((rig.air(), rig.s.report()['salida']), (None, 'fija'))
        rig.s.order({'aire': B})
        rig.run(1.5)
        self.assertEqual(rig.air(), B)

    def test_turned_off_by_you(self):
        rig = Rig(aire=A)
        rig.cam(A), rig.cam(B)
        rig.run(4)
        rig.s.order({'apagadas': [A]})
        rig.run(1.2)
        self.assertEqual((rig.air(), rig.s.chosen), (B, B))
        rig.s.order({'apagadas': []})
        rig.run(8)
        self.assertEqual(rig.air(), B)             # volver a prenderla no la pone al aire sola

    def test_nobody(self):
        rig = Rig()
        a = rig.cam(A)
        rig.run(4)
        a.on = False
        rig.s.leave(a.link)
        rig.run(19)
        self.assertEqual(rig.closed, 0)
        rig.run(3)
        self.assertEqual((rig.closed, rig.s.report()['salida']), (1, 'espera'))   # para que en OBS entre la pantalla de espera
        n = len(rig.out)
        rig.cam(A)
        rig.run(2)
        self.assertEqual(rig.air(), A)
        self.check(rig, n)

    def test_drone(self):
        """El dron no trae audio: sale con silencio. Con otra cámara prendida, se sigue oyendo tu voz."""
        rig = Rig()
        rig.cam(DRON, audio=False)
        rig.run(4)
        self.assertEqual(rig.air(), DRON)
        self.check(rig)
        a = rig.cam(A)
        rig.run(3)
        self.assertEqual(rig.air(), DRON)
        self.assertEqual([e['oye'] for e in rig.s.report()['entradas']], [False, True])
        a.on = False
        rig.s.leave(a.link)
        rig.run(3)
        self.check(rig)

    def test_fixed_voice(self):
        rig = Rig(aire=A, voz=B)
        rig.cam(A)
        b = rig.cam(B)
        rig.run(3)
        self.assertIs(rig.s.talks(rig.now), rig.s.cameras[B])
        b.on = False
        rig.run(3)
        self.assertIs(rig.s.talks(rig.now), rig.s.cameras[A])   # mejor la otra que quedarte sin voz
        self.check(rig)

    def heard(self, rig, start=0):
        """[(cuándo salió, su hora, qué pedazo o None si es silencio)] de la voz que recibió BELABOX."""
        return [(now, ts, struct.unpack('!I', b[2:6])[0] if len(b) == 14 else None) for now, k, ts, b in rig.out[start:] if k == 8 and b[1] == 1]

    def test_voice_has_no_clicks_with_uneven_wifi(self):
        """El retraso del WiFi va y viene entre 5 y 200 ms, con un reloj que no va igual: ni un pedazo perdido ni encimado."""
        for wait in (0, 1500):
            dice, rig = random.Random(3), Rig(buferes={A: wait})
            link = tq.Incoming(rig.s)
            link.connection_made(Pipe())
            rig.s.publish(link, A)
            link.take(9, 0, AVC), link.take(8, 0, AAC)
            t0, free, n, a, line = rig.now, 0, 0, 0, collections.deque()
            while a < 46.875 * 240:
                kind, ts = (9, n * 1001 / 30) if n * 1001 / 30 <= a * 64 / 3 else (8, a * 64 / 3)
                free = max(free, ts * 1.00005 + 5 + 120 * (int(ts // 20000) % 2) + dice.expovariate(1 / 15))
                body = (b'\x17' if n % 30 == 0 else b'\x27') + b'\1\0\0\0' + struct.pack('!IBd', n, 0, 0) + bytes(400) if kind == 9 else b'\xaf\1' + struct.pack('!Id', a, 0)
                line.append((free, kind, int(ts), body))
                n, a = n + (kind == 9), a + (kind == 8)
            while line:
                rig.step()
                while line and line[0][0] <= rig.now - t0:
                    link.take(*line.popleft()[1:])
            got = [x for x in self.heard(rig) if x[0] - t0 > wait + 5000]
            self.assertGreater(len(got), 10000)
            self.assertLessEqual({b[2] - a[2] for a, b in zip(got, got[1:])}, {0, 1})                 # nada perdido
            self.assertLessEqual(sum(b[2] == a[2] for a, b in zip(got, got[1:])), 4)                    # casi nada repetido
            self.assertLessEqual({round(b[1] - a[1]) for a, b in zip(got, got[1:])}, {20, 21, 22, 23})  # una hora tras otra

    def test_old_voice_is_skipped_after_a_long_stall(self):
        """Un tirón más largo que el búfer: lo atorado llega de golpe. La voz vuelve al día, junto con su imagen, y no con dos segundos de atraso."""
        rig = Rig(aire=A, voz=B, buferes={A: 2000, B: 2000}, tipos={A: 'dji', B: 'dji'}, registrada=True)
        rig.cam(A), rig.cam(B)
        rig.run(6)
        rig.cams[B].held = True
        rig.run(6)
        rig.cams[B].held = False
        start = len(rig.out)
        rig.run(8)
        self.assertIs(rig.s.talks(rig.now), rig.s.cameras[B])
        for now, ts, n in self.heard(rig, start):
            if n is not None:
                self.assertLess(abs(now - 1e6 - n * 64 / 3 - 2000), 80, n)
        self.check(rig)

    def test_silence_comes_in_before_the_picture_waits(self):
        """Se calla la del micrófono y la del aire sigue: BELABOX no saca imagen sin sonido, así que el silencio entra enseguida."""
        rig = Rig(aire=A, voz=B, buferes={A: 1000, B: 1000}, tipos={A: 'dji', B: 'dji'}, registrada=True)
        rig.cam(A), rig.cam(B)
        rig.run(5)
        rig.cams[B].on = False
        start = len(rig.out)
        rig.run(4)
        got = self.heard(rig, start)
        self.assertLess(max(b[0] - a[0] for a, b in zip(got, got[1:])), 450)
        self.assertIn(None, [n for _, _, n in got])
        self.assertLess(max(b[1] - a[1] for a, b in zip(got, got[1:])), 45)         # sin huecos en la hora
        self.assertIs(rig.s.talks(rig.now), rig.s.cameras[A])
        self.assertEqual(rig.s.report()['sonido']['cortes'], 1)

    def test_what_is_wrong_with_its_sound(self):
        rig = Rig(aire=A, tipos={A: 'dji', B: 'rtmp', DRON: 'fly'}, registrada=True)
        a, b, c = rig.cam(A), rig.cam(B), rig.cam(DRON, audio=False)
        said = lambda: {e['k']: e['sonido'] for e in rig.s.report()['entradas']}
        rig.run(4)
        self.assertEqual(said(), {A: None, B: None, DRON: None})                      # recién conectada no se juzga
        b.audio = False
        for _ in range(100):
            rig.run(.1)
            b.link.take(8, int(rig.now - b.t0), b'\x2f\xff\xfb\x90\x64' + bytes(300))        # MP3
        self.assertEqual(said(), {A: None, B: 'formato', DRON: 'no'})
        a.audio = False
        for i in range(600):
            rig.run(.02)
            a.link.take(8, int(rig.now - a.t0), tq.quiet(AAC)[0])
        self.assertEqual((said()[A], rig.s.report()['sonido']['cortes']), ('mudo', 0))
        a.audio, a.a = True, int((rig.now - a.t0) * 3 / 64)
        rig.run(1)
        self.assertIsNone(said()[A])

    def test_blank_sound(self):
        self.assertTrue(tq.blank(tq.quiet(AAC)[0][2:]))
        self.assertTrue(tq.blank(bytes.fromhex('21004990021900') + bytes(300)))       # el mismo, relleno hasta su tamaño de siempre
        self.assertTrue(tq.blank(bytes.fromhex('2100000000') + bytes(300)))
        self.assertFalse(tq.blank(bytes.fromhex('214ff4800d') + bytes(300)))
        self.assertTrue(tq.blank(bytes.fromhex('011c0000') + bytes(300)))             # un solo canal
        self.assertFalse(tq.blank(bytes.fromhex('011c7e00') + bytes(300)))
        # Algunos codificadores ponen su nombre al principio, de vez en cuando: corto, o largo con su propia cuenta
        name = bytes.fromhex('de02004c61766336302e33312e313032')
        self.assertTrue(tq.blank(name + bytes.fromhex('00422008c11838')))
        self.assertFalse(tq.blank(name + bytes.fromhex('0042551f') + bytes(300)))
        for n in range(20):
            tq.blank(bytes([0xde] * n))                                                  # aunque venga roto, no truena

    LOUD, MUTE = bytes.fromhex('211a8fffffffb40131618f68585a3816') + bytes(300), bytes.fromhex('210049900219002380')

    def speak(self, rig, c, raw, seconds):
        """La cámara c manda siempre ese mismo pedazo de sonido."""
        c.audio, n = False, int((rig.now - c.t0) * 3 / 64) + 1
        for _ in range(int(seconds * 100)):
            rig.step()
            while raw and n * 64 / 3 <= rig.now - c.t0:
                rig.put(c, 8, int(n * 64 / 3), b'\xaf\x01' + raw)
                n += 1

    def test_what_its_microphone_did(self):
        """Los silencios del micrófono y los huecos de la cámara se cuentan aparte de lo que hace el WiFi."""
        rig, said = Rig(aire=A, tipos={A: 'dji'}, registrada=True), []
        tq.log = lambda *a: said.append(' '.join(map(str, a)))
        a = rig.cam(A)
        mic = lambda: rig.s.report()['entradas'][0]['mic']
        self.speak(rig, a, self.LOUD, 10)
        strong = mic()[0]
        self.assertEqual((strong > 100, mic()[1:]), (True, [0, 0, 0, 0]))
        self.assertTrue([x for x in said if 'manda 1080p a 30.0' in x and 'imagen completa cada 1' in x and 'pedazos de 21.3 ms' in x], said)
        self.speak(rig, a, self.MUTE, 5)
        self.assertEqual(mic()[0], 0)
        self.speak(rig, a, self.LOUD, 3)
        self.assertEqual((mic()[1], mic()[3]), (1, 0))
        self.assertAlmostEqual(mic()[2], 5000, delta=60)
        self.assertIn('daaaaaa: su sonido volvió. Estuvo 5 s en silencio total', said)
        self.speak(rig, a, None, 4)
        self.assertIsNone(mic()[0])
        self.speak(rig, a, self.LOUD, 3)
        self.assertEqual((mic()[1], mic()[3]), (1, 1))
        self.assertAlmostEqual(mic()[4], 4000, delta=60)
        self.assertIn('daaaaaa: su sonido volvió. Mandó imagen sin sonido 4 s', said)
        a.held = True                      # dos segundos sin WiFi: ni silencio ni hueco suyo
        self.speak(rig, a, self.LOUD, 2)
        a.held = False
        self.speak(rig, a, self.LOUD, 3)
        self.assertEqual((mic()[1], mic()[3]), (1, 1))
        rig.run(1)

    def test_another_voice_when_one_goes_mute(self):
        """Solo si lo pediste: a lo mejor callaste tu micrófono a propósito."""
        for order, swaps in (({}, False), ({'mudo': True}, True), ({'mudo': True, 'voz': A}, True), ({'mudo': True, 'voz': A, 'solo': True}, False)):
            rig = Rig(aire=A, tipos={A: 'dji', B: 'dji', DRON: 'fly'}, registrada=True, **order)
            c, a, b = rig.cam(DRON), rig.cam(A), rig.cam(B)
            heard = lambda: [e['k'] for e in rig.s.report()['entradas'] if e['oye']]
            b.audio = c.audio = False

            def speak(raw, seconds):
                a.audio, n = False, int((rig.now - a.t0) * 3 / 64) + 1
                for _ in range(int(seconds * 100)):
                    rig.step()
                    while n * 64 / 3 <= rig.now - a.t0:
                        rig.put(a, 8, int(n * 64 / 3), b'\xaf\x01' + raw)
                        for x in (b, c):
                            rig.put(x, 8, int(n * 64 / 3), b'\xaf\x01' + self.LOUD)
                        n += 1
            speak(self.LOUD, 5)
            self.assertEqual(heard(), [A])
            speak(self.MUTE, 2.5)
            self.assertEqual(heard(), [A], 'un silencio corto no la cambia')
            speak(self.MUTE, 2)
            self.assertEqual(heard(), [B] if swaps else [A], order)
            wait = rig.s.cameras[A].wait / 1000
            self.assertEqual(rig.s.report()['entradas'][0 if rig.s.report()['entradas'][0]['k'] == A else 1]['sonido'], 'mudo' if order.get('mudo') else None)
            for _ in range(4):             # falla a ratos: no va y viene, ni deja huecos
                speak(self.LOUD, .5)
                speak(self.MUTE, .5)
            self.assertEqual(heard(), [B] if swaps else [A], order)
            speak(self.LOUD, 1.5 + wait)
            self.assertEqual(heard(), [B] if swaps else [A], 'que suene un rato seguido')
            speak(self.LOUD, 1)
            self.assertEqual(heard(), [A], 'vuelve')

    def test_loudness_without_decoding(self):
        """Pedazos de verdad, de dos codificadores, con el mismo sonido a volumen normal y 40 dB más bajo."""
        for raw, gain in (('211a8fffffffb40131618f68585a3816', 152), ('211a8fffffffffc101618cb41be14ab5', 128),
                          ('211b8fb3618370001276a65215828510', 147), ('211b8fffffffff800f362a941a870705', 121)):
            self.assertEqual(tq.loud(bytes.fromhex(raw) + bytes(300)), gain)
        self.assertEqual(tq.loud(self.MUTE), 0)
        self.assertEqual(tq.loud(bytes.fromhex('204c') + bytes(300)), 0x4c)               # dos canales, cada uno por su lado
        dice = random.Random(2)
        for _ in range(3000):
            tq.loud(blob(dice, dice.randrange(80)))

    def test_clock_drift(self):
        """Cinco horas con un reloj que adelanta y otro que atrasa 200 ms por hora: nunca se junta retraso."""
        dice = random.Random(1)
        for speed in (1 + 55e-6, 1 - 55e-6):
            rig = Rig()
            c, late = tq.Camera(A, 'dji'), []
            for i in range(5 * 3600 * 4):
                sent = i * 250
                rig.now = 1e6 + sent / speed + 20 + dice.random() * 60   # tarda entre 20 y 80 ms en llegar
                late.append(rig.now - c.clock(sent, rig.now))
            self.assertGreaterEqual(min(late), 0)
            self.assertLess(max(late[200:]), 180)

    def test_clock_that_starts_over(self):
        """La cámara regresa su hora a cero a media conexión."""
        rig = Rig()
        c = rig.cam(A)
        rig.run(5)
        c.t0, c.n, c.a = rig.now, 0, 0
        rig.run(4)
        self.assertEqual(rig.air(), A)
        self.check(rig)

    def test_slow_but_progressing_dji_stays_connected(self):
        rig = Rig(aire=A)
        camera = rig.cam(A)
        rig.run(3)
        camera.on = False
        for n in range(200):
            # Sólo 5 fps durante 40 s, pero llegan cuadros completos.
            header = b'\x17' if n % 10 == 0 else b'\x27'
            rig.put(camera, 9, int(rig.now - camera.t0), header + b'\1\0\0\0' + bytes(50))
            rig.run(0.2)
        self.assertFalse(camera.link.transport.closed)
        self.assertEqual(rig.s.report()['entradas'][0]['cortes'], 0)

    def test_reconnect_grace_and_last_disconnect(self):
        rig = Rig(aire=A)
        camera = rig.cam(A)
        rig.run(3)
        rig.s.leave(camera.link)
        camera.on = False
        rig.run(1)
        def report():
            return rig.s.report()['entradas'][0]
        self.assertEqual((report()['corte'], report()['cortes'], report()['iniciando']), ('desconexion', 1, False))
        camera = rig.cam(A)
        camera.on = False
        rig.run(3)
        self.assertTrue(report()['iniciando'])
        camera.on = True
        rig.run(2)
        self.assertTrue(report()['ok'])
        self.assertFalse(report()['iniciando'])
        self.assertEqual(report()['cortes'], 1)

    def test_weak_dji_is_reconnected_but_not_the_drone(self):
        rig = Rig()
        for key in (A, DRON):
            rig.cam(key)
        rig.run(3)
        for c in rig.cams.values():
            c.on = False
        for _ in range(25):                        # 2 cuadros por segundo
            for c in rig.cams.values():
                rig.put(c, 9, int(rig.now - c.t0), b'\x27\1\0\0\0' + bytes(50))
            rig.run(0.5)
        self.assertEqual([rig.cams[k].link.transport.closed for k in (A, DRON)], [False, False])
        for _ in range(16):
            for c in rig.cams.values():
                rig.put(c, 9, int(rig.now - c.t0), b'\x27\1\0\0\0' + bytes(50))
            rig.run(0.5)
        self.assertEqual([rig.cams[k].link.transport.closed for k in (A, DRON)], [True, False])

    def test_h265_is_not_sent(self):
        rig = Rig()
        link = tq.Incoming(rig.s)
        link.connection_made(Pipe())
        rig.s.publish(link, A)
        for body in (b'\x90hvc1' + bytes(20), b'\x1c\0\0\0\0' + bytes(20)):
            link.take(9, 0, body)
        self.assertEqual(rig.s.report()['entradas'][0]['mal'], 'h265')
        self.assertFalse(rig.s.tick())

    def test_strangers(self):
        s = tq.Studio()
        self.assertFalse(s.known('k7m2p-dron'))    # todavía no se sabe la llave
        s.order({'token': 'k7m2p'})
        self.assertTrue(s.known('k7m2p-dron'))
        for key in ('', 'k7m2p', 'k7m2p-', 'dron', 'xk7m2p-dron', 'k7m2p-a/b', 'k7m2p-' + 'a' * 60):
            self.assertFalse(s.known(key), key)
        links = []
        for _ in range(12):
            links.append(tq.Incoming(s))
            links[-1].connection_made(Pipe())
        s.publish(links[0], A)
        extra = tq.Incoming(s)
        extra.connection_made(Pipe())
        self.assertEqual([x.transport.closed for x in links[:3]], [False, True, False])   # cede la que no manda video


class Buffer(unittest.TestCase):
    """El búfer de cada cámara: absorbe los tropiezos del WiFi y empareja a unas con otras."""
    check = Air.check

    def delay(self, rig):
        """Cuánto tarda en salir lo que ve la cámara del aire."""
        frames = [(now, struct.unpack('!I', b[5:9])[0], b[9]) for now, k, _, b in rig.out if k == 9 and b[1] == 1 and len(b) > 300]
        now, n, id = frames[-1]
        return now - next(c for c in rig.cams.values() if c.id == id).t0 - n * 100 / 3

    def test_stalls_do_not_show(self):
        for wait, seen in ((0, True), (2000, False)):
            rig = Rig(buferes={A: wait})
            c = rig.cam(A)
            rig.run(6)
            start = len(rig.out)
            for _ in range(5):                     # el WiFi se atora 1.4 s, llega todo de golpe, y otra vez
                c.held = True
                rig.run(1.4)
                c.held = False
                rig.run(2)
            at = [now for now, k, _, _ in rig.out[start:] if k == 9]
            self.assertEqual(max(b - a for a, b in zip(at, at[1:])) > 60, seen)
            self.assertLess(abs(self.delay(rig) - wait), 40)
            n = [struct.unpack('!I', b[5:9])[0] for _, k, _, b in rig.out[start:] if k == 9 and b[1] == 1]
            self.assertEqual(n, list(range(n[0], n[0] + len(n))))   # sin perder ni un cuadro
            self.check(rig, start)

    def test_voice_and_picture_stay_together(self):
        rig = Rig(buferes={A: 1500})
        rig.cam(A)
        for m, wait in (({}, 1500), ({'buferes': {A: 300}}, 300), ({'buferes': {A: 2500}}, 2500)):
            rig.s.order(m)
            rig.run(8)
            _, _, ts, b = next(x for x in reversed(rig.out) if x[1] == 9 and len(x[3]) > 300)
            _, _, heard, a = next(x for x in reversed(rig.out) if x[1] == 8 and len(x[3]) == 14)
            self.assertLess(abs((ts - struct.unpack('!I', b[5:9])[0] * 100 / 3) - (heard - struct.unpack('!I', a[2:6])[0] * 64 / 3)), 46)   # lo que no se nota en los labios
            self.assertLess(abs(self.delay(rig) - wait), 40)

    def test_rtmp_burst_grouped_by_track(self):
        # La Pocket y la Action pueden entregar primero una pista completa.
        # Todo llegó dentro de la espera: ninguna pista debe detener a la otra.
        for first in (8, 9):
            for seconds in (.7, 3.2, 3.9):
                with self.subTest(first=first, seconds=seconds):
                    r = Rig(aire=A, buferes={A: 4000})
                    a = r.cam(A)
                    r.run(8)
                    camera = r.s.cameras[A]
                    base = camera.base
                    start = len(r.out)
                    a.held = True
                    r.run(seconds)
                    a.wait.sort(key=lambda x: x[0] != first)
                    a.held = False
                    r.run(8)
                    self.assertIs(camera.base, base)
                    self.check(r, start, gap=50)
                    self.assertLess(abs(self.delay(r) - 4000), 40)
                    self.assertEqual(r.s.report()['entradas'][0]['pausaBuferMs'], 0)
                    for track, offset in ((8, 2), (9, 5)):
                        numbers = [struct.unpack_from('!I', b, offset)[0] for _, k, _, b in r.out[start:] if k == track and b[1] == 1]
                        self.assertEqual(numbers, list(range(numbers[0], numbers[-1] + 1)))

    def test_same_frames_on_both_sides_of_a_pause(self):
        for case in ('held', 'missing', 'new buffer', 'reconnect'):
            r = Rig(aire=A, buferes={A: 1000})
            a = r.cam(A)
            r.run(6)
            notes = []
            tq.log = lambda text, *args: notes.append(text)
            if case == 'new buffer':
                r.s.order({'buferes': {A: 3000}})
            else:
                a.on = case == 'held'
                a.held = case == 'held'
                r.run(2)
                if case == 'missing':
                    a.n += 60
                    a.a += 94
                if case == 'reconnect':
                    a = r.cam(A)
                a.held, a.on = False, True
            r.run(5)
            pauses = [s for s in notes if 'pausa tras el búfer' in s]
            if case in ('new buffer', 'reconnect'):
                self.assertEqual(pauses, [])
            else:
                self.assertEqual(len(pauses), 1)
                elapsed = '33 ms en el reloj RTMP y 2030' if case == 'held' else '2033 ms en el reloj RTMP y 2040'
                self.assertIn('pasaron ' + elapsed + ' ms al recibirlos', pauses[0])

    def test_earlier_track_reschedules_alarm_but_stays_in_its_session(self):
        r = Rig(buferes={A: 4000})
        a = r.cam(A)
        alarms = []
        r.s.alarm = alarms.append
        r.put(a, 9, 0, b'\x17\1\0\0\0key')
        r.now += 3000
        r.put(a, 8, 3000, b'\xaf\1abc')
        r.now += 1010
        r.s.flow()
        r.put(a, 9, 1000, b'\x27\1\0\0\0video')
        self.assertEqual(alarms[-1], a.t0 + 5000)
        camera = r.s.cameras[A]
        r.cam(A)
        self.assertEqual([kind for _, kind, _, _ in camera.line], [9, 8, 0, 9, 8])
        self.assertEqual(camera.queued, sum(len(b) for _, _, b, _ in camera.line))

    def test_changed_while_on_air(self):
        rig = Rig(aire=A, buferes={A: 500, B: 0})
        rig.cam(A), rig.cam(B)
        rig.run(5)
        for wait in (3000, 5000, 1000, 0, 250):
            rig.s.order({'buferes': {A: wait, B: 0}})
            for _ in range(80):
                rig.run(0.1)
                self.assertIn(rig.air(), (A, None))   # moverle no mete a la de respaldo
            self.assertEqual(rig.air(), A)
            self.assertLess(abs(self.delay(rig) - wait), 40)
        self.assertEqual(rig.closed, 0)
        self.check(rig)

    def test_what_was_waiting_still_comes_out(self):
        """Se corta de verdad: primero sale lo que estaba en la fila y luego entra la otra, sin que se congele."""
        rig = Rig(aire=A, buferes={A: 2000})
        a = rig.cam(A)
        rig.cam(B)
        rig.run(6)
        start = len(rig.out)
        a.on = False
        rig.s.leave(a.link)
        rig.run(1.5)
        self.assertEqual(rig.air(), A)
        rig.run(2)
        self.assertEqual(rig.air(), B)
        self.check(rig, start, gap=1100)           # solo lo que tarda en llegar un cuadro completo de la otra
        self.assertFalse(rig.s.cameras[A].line)

    def test_junk_does_not_stop_it(self):
        """Paquetes vacíos o dañados en la fila, y una cámara que brinca de hora: sigue saliendo."""
        rig = Rig(aire=A, buferes={A: 1000})
        a = rig.cam(A)
        rig.run(4)
        for wait in (3000, 100, 1000):
            c = rig.s.cameras[A]
            for kind, body in ((9, b'\x27'), (8, b'\xaf'), (9, b'\x27\2'), (9, b'\x57\0'), (8, b'\xaf\0')):
                a.link.take(kind, 0, body)
            rig.run(c.wait / 1000 - 0.3 if c.wait > 300 else 0)   # ya casi le toca a lo dañado
            a.t0 -= 5e6                            # su reloj brinca más de una hora
            a.n, a.a = a.n + 150000, a.a + 234375
            rig.s.order({'buferes': {A: wait}})
            rig.run(9)
            self.assertEqual(rig.air(), A)
            self.assertLess(len(rig.s.cameras[A].line), 400)
            self.assertLess(rig.now - rig.out[-1][0], 100)

    def test_late_one_does_not_pile_up(self):
        """Una cámara que de pronto llega más tarde y a jalones entra con ese retraso, no con uno que va creciendo."""
        rig = Rig(aire=A, buferes={A: 0, B: 500})
        rig.cam(A)
        b = rig.cam(B)
        rig.run(4)
        b.lag, b.held = 1500, True
        rig.s.order({'aire': B})
        for _ in range(20):
            b.held = True
            rig.run(0.7)
            b.held = False
            rig.run(0.05)
        self.assertEqual(rig.air(), B)
        b.held = False
        rig.run(3)
        self.assertLess(self.delay(rig), 3000)
        self.check(rig)

    def test_two_with_different_ones(self):
        rig = Rig(aire=A, buferes={A: 200, DRON: 1800})
        rig.cam(A), rig.cam(DRON, audio=False)
        rig.run(5)
        for key, wait in ((DRON, 1800), (A, 200), (DRON, 1800)):
            rig.s.order({'aire': key})
            rig.run(4)
            self.assertEqual(rig.air(), key)
            self.assertLess(abs(self.delay(rig) - wait), 40)
        self.check(rig)


class AirWithBuffer(Air):
    """Todo lo de arriba, con medio segundo de búfer en cada cámara."""
    def setUp(self):
        start = tq.Studio.__init__

        def init(s, *a):
            start(s, *a)
            s.waits = {key: 500 for key in (A, B, DRON)}
        tq.Studio.__init__ = init
        self.addCleanup(setattr, tq.Studio, '__init__', start)


class Paces(unittest.TestCase):
    """Los cuadros ya preparados esperan su hora dentro del mezclador."""
    STEP = 1000 / 30

    def show(self, frames, most, seconds=20):
        """frames: (hora del cuadro, a qué hora quedó listo). Regresa qué cuadro salió en cada tic."""
        eye, shown, frames = tq.Eye(0), [], collections.deque(frames)
        for n in range(int(seconds * 30)):
            now = n * self.STEP
            while frames and frames[0][1] <= now:
                at, came = frames.popleft()
                x = tq.Ready(at, 'chica', None, None, eye)
                eye.plan(came - at - 65 + 6, most)
                eye.row.append(x)
            x = eye.take('chica', now - 65, self.STEP)
            shown.append(x.at if x else None)
        return shown

    def test_only_slow_output_limits_the_inset(self):
        mix = tq.Mixer(None)
        good = dict(fps=30, sale=30, pide=30, achica=55)
        for _ in range(5):
            mix.budget(good)
        self.assertFalse(mix.protect)
        mix.budget(dict(good, sale=22))
        self.assertFalse(mix.protect)
        mix.budget(dict(good, sale=23))
        self.assertTrue(mix.protect)
        for _ in range(4):
            mix.budget(good)
        self.assertFalse(mix.protect)

    def test_swap_does_not_inherit_small_picture_delay(self):
        mix = tq.Mixer(None)
        mix.size = 1920, 1080
        mix.arrange(dict(tq.Inset.START, main=0, inset=1))
        eye = mix.eyes[1]
        eye.plan(350, 350)
        eye.rest = 99999
        eye.row.append(tq.Ready(0, mix.shape, None, None, eye))
        mix.arrange(dict(tq.Inset.START, main=1, inset=0))
        self.assertEqual((eye.rest, eye.slack, len(eye.row), len(eye.over)), (0, 0, 0, 0))

    def test_swap_keeps_both_pictures_without_waiting_for_a_lost_camera(self):
        m = tq.Mixer(None)
        m.size, m.wait, m.again = (1920, 1080), 65, True
        old, new = m.eyes[:2]
        old.gen, new.gen = 1, 2
        m.arrange(dict(tq.Inset.START, main=0, inset=1))
        m.clean = tq.Ready(966, 'grande', None, None, old)
        m.arrange(dict(tq.Inset.START, main=1, inset=0))
        big = tq.Ready(1000, 'grande', None, None, new)
        small = tq.Ready(1033, m.shape, None, None, old)
        # La primera pequeña ya está hecha, pero le tocaría salir un cuadro después.
        new.row.append(big)
        old.row.append(small)
        self.assertEqual(m.pair(new, old, 1000, m.swap + .07), (big, small))
        # Sigue llegando, pero todavía se está achicando. Se retiene el par anterior un solo tic.
        old.latest = small
        new.row.append(big)
        self.assertEqual(m.pair(new, old, 1000, m.swap + .07), (None, None))
        self.assertEqual(m.pair(new, old, 1033, m.swap + .103), (big, None))
        # Si se perdió, la grande sale ya.
        m.waited, old.latest = False, None
        new.row.append(big)
        self.assertEqual(m.pair(new, old, 1000, m.swap + .07), (big, None))

    def test_every_frame_once(self):
        """30 por segundo entran, 30 salen: aunque su hora caiga justo entre dos tics y venga redondeada."""
        for phase in (0, 8, 16.6, 25, 33):
            shown = self.show([(round(n * self.STEP + phase), n * self.STEP + phase + 12 + n % 3 * 9) for n in range(600)], 350)[30:-30]
            self.assertGreaterEqual(len([x for x in shown if x is not None]), len(shown) - 2, phase)
            good = [x for x in shown if x is not None]
            self.assertLess(max(b - a for a, b in zip(good, good[1:])), 40, phase)

    def test_bunches_come_out_even(self):
        """El WiFi los entrega de cinco en cinco. Antes solo salía el último de cada montón."""
        frames = [(n * self.STEP, (n // 5 * 5 + 5) * self.STEP) for n in range(600)]
        shown = self.show(frames, 350)[60:-30]
        self.assertGreater(len([x for x in shown if x is not None]), 0.97 * len(shown))
        self.assertEqual(sorted(x for x in shown if x is not None), [x for x in shown if x is not None])

    def test_the_wait_has_a_limit(self):
        eye = tq.Eye(0)
        eye.plan(4000, 350)
        self.assertEqual(eye.slack, 350)
        for _ in range(400):
            eye.plan(-20, 66)
        self.assertEqual(eye.slack, 0)

    def test_the_old_shape_is_dropped(self):
        eye = tq.Eye(0)
        for at, shape in ((0, 'chica'), (33, 'chica'), (66, 'grande')):
            eye.row.append(tq.Ready(at, shape, None, None, eye))
        self.assertEqual((eye.take('grande', 70, self.STEP).at, len(eye.row)), (66, 0))

    def test_a_faster_camera(self):
        shown = [x for x in self.show([(n * 1000 / 60, n * 1000 / 60 + 15) for n in range(1200)], 350) if x is not None][60:-30]
        self.assertLess(max(b - a for a, b in zip(shown, shown[1:])), 70)
        self.assertGreater(len(shown), 480)


class Running(unittest.TestCase):
    def test_time_goes_on_after_a_restart(self):
        with tempfile.TemporaryDirectory() as folder, unittest.mock.patch.dict(os.environ, STATE_DIRECTORY=folder):
            file, boot = os.path.join(folder, 'reloj'), tq.this_boot()

            def saved(clock):
                clock.writer.join(5)
                self.assertFalse(clock.writer.is_alive())
                with open(file) as f:
                    return f.read()

            def restart(now):
                # Cada instancia simula un proceso distinto. Espera su escritura
                # antes de abrir otro o de preparar el siguiente archivo de prueba.
                clock = tq.Clock()
                epoch = clock.resume(now)
                saved(clock)
                return epoch
            a = tq.Clock()
            self.assertEqual(a.resume(5000), 5000)
            self.assertEqual(saved(a), '%s 5000 5000' % boot)
            for now in range(5100, 64900, 100):
                a.keep(5000, now)
            self.assertEqual(saved(a), '%s 5000 5000' % boot)               # la tarjeta de memoria se gasta: una vez por minuto
            a.keep(5000, 65000)
            self.assertEqual(saved(a), '%s 5000 65000' % boot)
            self.assertEqual(a.resume(65300), 5000)                         # BELABOX se volvió a conectar
            self.assertEqual(restart(120000), 5000)                        # se volvió a abrir el programa
            self.assertEqual(restart(121000 + tq.Clock.LONG), 721000)      # ya es otro directo
            for text in ('%s 5000 130000' % boot, 'otra 5000 65000', 'basura', '', '%s nan nan' % boot, '%s 1 2 3' % boot, '5000 65000'):
                with open(file, 'w') as f:
                    f.write(text)
                self.assertEqual(restart(120000), 120000)                   # la Box se reinició, o no se entiende
        gone = tq.Clock()
        gone.path = os.path.join(folder, 'reloj')                           # ya no hay dónde guardar: no estorba
        self.assertEqual(gone.resume(7), 7)
        gone.writer.join(5)
        self.assertEqual(tq.Clock().resume(7), 7)


class Covered(unittest.TestCase):
    """Tapar el directo: negro y silencio sin cortar la señal."""
    BLACK = [b for c in (tq.Cover(1080), tq.Cover(720)) for b in (c.avc, *c.frames)]

    def seen(self, out):
        return [b in self.BLACK for _, k, _, b in out if k == 9]

    def silent(self, out):
        return all(b[2:] == tq.quiet(AAC)[0][2:] for _, k, _, b in out if k == 8 and b[1] == 1)

    def old(self, out, asked):
        """Cuánto antes de pedirlo se grabó la imagen más vieja que se enseñó. Lo que tapabas nunca se debe ver."""
        return max([asked - taken for _, k, _, b in out if k in (8, 9) and b[1] == 1 and b not in self.BLACK for taken in shot(b, k)], default=0)

    def even(self, out, most=140):
        for kind in (8, 9):
            at = [ts for _, k, ts, b in out if k == kind and b[1] == 1]
            self.assertFalse([b - a for a, b in zip(at, at[1:]) if not 0 < b - a <= most])

    def test_frames(self):
        # Hechos a mano: se guardó su huella cuando ffmpeg y openh264 los leyeron igual que Cover.raw. Si cambian, hay que volver a verlo.
        whole = hashlib.sha256(b''.join((tq.Cover(1080).avc, *tq.Cover(1080).frames, tq.Cover(720).avc, *tq.Cover(720).frames))).hexdigest()
        self.assertEqual(whole[:16], 'f7097f8076c35078')
        for n in (0, 5):
            raw = tq.Cover.raw(n)
            self.assertEqual((len(raw), set(raw[1920 * 1080:]), min(raw), max(raw[:1920 * 1080]) <= 28), (tq.FRAME, {128}, 16, True))
        for height, size in ((1080, (1920, 1080)), (720, (1280, 720)), (480, (1920, 1080))):
            c = tq.Cover(height)
            self.assertEqual((tq.picture(c.avc[5:]), (c.width, c.height)), (size, size))
            two = c.next(), c.next()
            self.assertEqual([(b[:2], b[9] & 31) for b in two], [(b'\x17\1', 5)] * 2)
            self.assertNotEqual(*two)               # dos iguales seguidos parecerían uno

    def test_at_once_and_back(self):
        r = Rig(aire=A, tipos={A: 'dji', B: 'dji'}, registrada=True)
        r.cam(A), r.cam(B)
        r.run(5)
        since = len(r.out)
        r.s.order({'tapado': True})
        self.assertEqual((r.s.report()['tapado'], r.s.report()['negro']), (True, True))
        self.assertEqual(self.seen(r.out[since:]), [True, True])      # su encabezado y su cuadro, en ese momento
        r.run(4)
        self.assertTrue(all(self.seen(r.out[since:])) and self.silent(r.out[since:]))
        r.s.order({'aire': B})                      # se prepara la otra sin que se vea
        r.run(2)
        self.assertEqual((r.air(), r.s.report()['salida']), (B, 'va'))
        self.assertTrue(all(self.seen(r.out[since:])) and self.silent(r.out[since:]))
        back = len(r.out)
        r.s.order({'tapado': False})
        r.run(2.5)
        new = [b for _, k, _, b in r.out[back:] if k == 9 and b not in self.BLACK]
        self.assertEqual((new[0][1], new[1][0], new[1][9]), (0, 0x17, 1))        # encabezado, cuadro completo y ya es la otra
        self.assertFalse(self.silent(r.out[back:]))
        r.run(4)
        self.even(r.out[since - 5:])
        self.assertEqual(r.closed, 0)

    def test_without_cameras(self):
        """Tapado se puede cambiar la batería de la única cámara sin que se caiga el directo."""
        r = Rig(aire=A, tipos={A: 'dji'}, registrada=True)
        c = r.cam(A)
        r.run(5)
        r.s.order({'tapado': True})
        since = len(r.out)
        c.on = False
        r.s.leave(c.link)
        r.s.order({'apagadas': [A]})
        r.run(90)
        self.assertEqual((r.closed, r.s.report()['negro']), (0, True))
        self.assertGreater(len(self.seen(r.out[since:])), 2600)
        self.assertTrue(all(self.seen(r.out[since:])) and self.silent(r.out[since:]))
        r.s.order({'apagadas': []})
        r.cam(A)
        r.run(3)
        self.assertTrue(all(self.seen(r.out[since:])))
        r.s.order({'tapado': False})
        r.run(2)
        self.assertEqual((r.closed, self.seen(r.out)[-1], r.air()), (0, False, A))
        self.even(r.out[since:])

    def test_uncovered_with_nobody(self):
        """Sin cámaras al destapar: 20 s en negro, nunca la última imagen vieja, y luego tu pantalla de espera."""
        r = Rig(aire=A, tipos={A: 'dji'}, registrada=True)
        c = r.cam(A)
        r.run(5)
        r.s.order({'tapado': True})
        c.on = False
        r.s.leave(c.link)
        r.run(60)
        since = len(r.out)
        r.s.order({'tapado': False})
        r.run(15)
        self.assertEqual(r.closed, 0)
        r.run(10)
        self.assertEqual(r.closed, 1)
        self.assertTrue(all(self.seen(r.out[since:])))

    def test_starts_covered(self):
        """Si el programa se reinicia o BELABOX vuelve a conectarse, lo primero que sale ya va tapado."""
        r = Rig(aire=A, tipos={A: 'dji'}, registrada=True, tapado=True)
        r.cam(A)
        r.run(4)
        r.s.out.transport.close()
        r.run(4)
        self.assertEqual(sum(k == 18 for _, k, ts, _ in r.out), 2)
        times = [ts for _, k, ts, _ in r.out if k == 9]
        self.assertEqual(times, sorted(times))          # la hora sigue de corrido: si regresa a cero, la voz queda corrida
        self.assertTrue(all(self.seen(r.out)) and self.silent(r.out))

    def test_never_an_image_from_before(self):
        """Al destapar solo sale lo que se grabó después de pedirlo: ni lo del búfer, ni la última imagen de una cámara que se cortó."""
        for inset in (False, True):
            for wait in (0, 1500):
                with self.subTest(recuadro=inset, bufer=wait):
                    r = Rig(aire=A, tipos={A: 'dji', B: 'dji'}, registrada=True, buferes={A: wait, B: wait}, recuadro={'on': inset, 'k': B})
                    cams = [r.cam(k, gop=60) for k in (A, B)]
                    r.run(8)
                    r.s.order({'tapado': True})
                    r.run(3.3)
                    back, asked = len(r.out), r.now
                    r.s.order({'tapado': False})
                    self.assertTrue(r.s.report()['destapa'])
                    r.run(6)
                    self.assertEqual((self.seen(r.out)[-1], r.s.report()['destapa'], r.s.report()['tapado']), (False, False, False))
                    self.assertLessEqual(self.old(r.out[back:], asked), 0)
                    first = next(t for t, k, _, b in r.out[back:] if k == 9 and b not in self.BLACK)
                    self.assertLess(first - asked, wait + 2100)        # lo que tarda el búfer y el próximo cuadro completo
                    # Se cortan las dos estando tapado, pides destapar y vuelven
                    r.s.order({'tapado': True})
                    r.run(1)
                    for c in cams:
                        c.on = False
                    r.run(4)
                    back, asked = len(r.out), r.now
                    r.s.order({'tapado': False})
                    r.run(5)
                    self.assertTrue(all(self.seen(r.out[back:])))
                    self.assertTrue(r.s.report()['negro'])
                    for c in cams:
                        r.s.leave(c.link)
                    for k in (A, B):
                        r.cam(k, gop=60)
                    r.run(12)
                    self.assertEqual((r.closed, self.seen(r.out)[-1], r.s.report()['tapado']), (0, False, False))
                    self.assertLessEqual(self.old(r.out[back:], asked), 0)

    def test_the_mixer_repeats_what_it_had(self):
        """El mezclador sigue dando su última imagen hasta que le llega un cuadro completo nuevo: esa no se enseña, se pida cuando se pida."""
        r = Insets('smooth').on()
        for part in range(8):
            r.s.order({'tapado': True})
            r.run(1.9)
            back, asked = len(r.out), r.now
            r.s.order({'tapado': False})
            r.run(4.3 + part / 4)
            self.assertFalse(self.seen(r.out)[-1])
            self.assertLessEqual(self.old(r.out[back:], asked), 0)
        self.assertEqual((r.closed, len(r.mixers)), (0, 1))

    def test_belabox_comes_back_while_uncovering(self):
        """Sin señal no hay qué destapar, pero al volver tampoco entra con lo que venía en el búfer."""
        r = Rig(aire=A, tipos={A: 'dji'}, registrada=True, buferes={A: 7000})
        r.cam(A)
        r.run(10)
        r.s.order({'tapado': True})
        r.run(1)
        answer, r.belabox = r.belabox, lambda: None
        r.s.out.transport.close()
        back, asked, closed = len(r.out), r.now, r.closed
        r.s.order({'tapado': False})
        r.run(5.5)
        self.assertEqual((r.s.report()['tapado'], r.s.cameras[A].old), (False, True))
        r.belabox = answer
        r.run(6)
        self.assertEqual((r.closed, self.seen(r.out)[-1]), (closed, False))
        self.assertLessEqual(self.old(r.out[back:], asked), 0)

    def test_nobody_comes_back(self):
        """Con el recuadro puesto y sin cámaras: 20 s en negro y tu pantalla de espera, nunca lo último que se vio."""
        r = Insets('smooth').on()
        r.s.order({'tapado': True})
        r.run(2)
        for c in r.cams.values():
            c.on = False
        r.run(4)
        back = len(r.out)
        r.s.order({'tapado': False})
        r.run(19)
        self.assertEqual(r.closed, 0)
        r.run(4)
        self.assertEqual((r.closed, r.s.report()['tapado']), (1, False))
        self.assertTrue(all(self.seen(r.out[back:])))

    def test_changed_your_mind(self):
        r = Rig(aire=A, tipos={A: 'dji'}, registrada=True, buferes={A: 1000})
        r.cam(A)
        r.run(5)
        r.s.order({'tapado': True})
        since = len(r.out)
        r.run(2)
        r.s.order({'tapado': False})
        r.run(.3)
        r.s.order({'tapado': True})
        r.run(10)
        self.assertEqual((r.s.report()['destapa'], r.s.report()['negro'], all(self.seen(r.out[since:]))), (False, True, True))

    def test_remembered_until_the_box_is_turned_off(self):
        with tempfile.TemporaryDirectory() as folder:
            video = tq.Video(folder)
            self.assertIs(video.setup()['tapado'], False)
            for wrong in ('si', 1, None):
                video.ask('x', {'tapado': wrong})
                self.assertIs(tq.Video(folder).setup()['tapado'], False)
            video.ask('x', {'tapado': True})
            self.assertIs(tq.Video(folder).setup()['tapado'], True)              # se reinició el programa
            with unittest.mock.patch.object(tq, 'this_boot', lambda: 'otra vez'):
                self.assertIs(tq.Video(folder).setup()['tapado'], False)         # se apagó y se prendió la Belabox
            video.ask('x', {'tapado': False})
            self.assertIs(tq.Video(folder).setup()['tapado'], False)

    def test_with_the_inset(self):
        r = Insets('smooth').on()
        since = len(r.out)
        r.s.order({'tapado': True})
        r.run(3)
        r.mixers[-1].on = False
        r.s.inset.fail('se cerró')                  # truena el mezclador estando tapado
        r.run(8)
        self.assertTrue(all(self.seen(r.out[since:])) and self.silent(r.out[since:]))
        self.assertEqual(Insets.state(r), 'va')
        r.s.order({'recuadro': {'on': False}})
        r.run(2)
        r.s.order({'recuadro': {'on': True}})
        r.run(4)
        self.assertTrue(all(self.seen(r.out[since:])))
        back = len(r.out)
        r.s.order({'tapado': False})
        r.run(4.5)
        new = [b for _, k, _, b in r.out[back:] if k == 9 and b not in self.BLACK]
        self.assertEqual((new[0][1], new[1][0]), (0, 0x17))
        self.assertEqual(Insets.who(r), (A, B))
        self.even(r.out[since - 5:], 1100)          # el mezclador entra en su próximo cuadro completo
        self.assertEqual(r.closed, 0)


class Insets(unittest.TestCase):
    """El recuadro, con un mezclador de mentiras."""
    def on(self, cams=(A, B), k=B, **kw):
        r = Rig(aire=A, tipos={x: 'fly' if x == DRON else 'dji' for x in (A, B, DRON)}, registrada=True, **kw)
        for c in cams:
            r.cam(c, gop=60, audio=c != DRON)
        r.run(3)
        self.assertEqual((r.air(), r.mixers), (A, []))    # apagado no abre nada
        r.s.order({'recuadro': {'on': True, 'k': k}})
        r.run(4)
        self.assertEqual(self.state(r), 'va')
        self.assertEqual(self.who(r), (A, k))
        return r

    state = staticmethod(lambda r: r.s.report()['recuadro']['estado'])

    @staticmethod
    def who(r):
        """(la grande, la chica) del último cuadro que salió."""
        last = next(b for _, k, _, b in reversed(r.out) if k == 9 and b[1] == 1)[9:10][0]
        slots = {x.i: key for key, x in r.s.inset.slots.items()}
        if last < 100:
            return next(k for k, c in r.cams.items() if c.id == last), None
        return slots[(last - 100) // 10], slots.get((last - 100) % 10 - 1)

    def smooth(self, r, since=0, most=140, still=900, hush=60):
        """Lo que recibe BELABOX nunca se corta ni se regresa, y al cambiar de origen siempre empieza en un cuadro completo."""
        self.assertEqual(r.closed, 0)
        # Los primeros 3 s son el arranque: la cámara todavía va a su primer cuadro completo.
        out = [x for x in r.out[since:] if x[0] > 1e6 + 3000]
        v = [(t, ts, b) for t, k, ts, b in out if k == 9 and b[1] == 1]
        self.assertFalse([(a[0], b[1] - a[1]) for a, b in zip(v, v[1:]) if not 0 < b[1] - a[1] <= most])
        self.assertFalse([b[0] - a[0] for a, b in zip(v, v[1:]) if b[0] - a[0] > still])
        mixed = [b[9] >= 100 for _, _, b in v]
        self.assertFalse([i for i in range(1, len(v)) if mixed[i] != mixed[i - 1] and v[i][2][0] != 0x17])
        a = [ts for _, k, ts, b in out if k == 8 and b[1] == 1]
        self.assertLess(max(y - x for x, y in zip(a, a[1:])), hush)

    def test_settling_the_buffer_does_not_take_it_away(self):
        """Cada vez que el búfer automático devolvía espera, el recuadro se daba por descompuesto: se quitaba y tardaba hasta un minuto en volver."""
        for key in (A, B):
            with self.subTest(key=key[-3:]):
                r = self.on(autos=[A, B], buferes={A: 500, B: 500})
                c = r.cams[key]
                c.held = True                   # un tropiezo de su WiFi: el búfer crece
                r.run(1.2)
                c.held = False
                r.run(40)
                camera = r.s.cameras[key]
                self.assertGreater(camera.extra, 0)
                while camera.extra:
                    # Lleva rato tranquila y lo devuelve, justo cuando un cuadro completo cae en lo que se salta.
                    while not any(kind == 9 and body[0] == 0x17 and body[1] == 1 and 60 < at - r.now < 90 for at, kind, body, _ in camera.line):
                        r.step()
                    camera.busy, before = r.now - r.s.CALM - 1, camera.extra
                    r.s.relax(camera, r.now)
                    self.assertLess(camera.extra, before)
                    r.s.inset.tick(r.now)
                    r.run(20)
                    self.assertEqual((len(r.mixers), self.state(r), self.who(r)), (1, 'va', (A, B)))

    def test_still_notices_an_inset_that_never_comes_back(self):
        r = self.on()
        r.run(20)
        since = len(r.mixers)
        with unittest.mock.patch.object(type(r.s.inset), 'painted', lambda self: False):
            r.run(11)
            self.assertEqual(len(r.mixers), since)
            r.run(6)
            self.assertGreater(len(r.mixers), since)

    def test_waits_while_the_mixer_loads(self):
        """Recién prendida la Box el mezclador tarda en cargar: no se le manda nada, no cuenta como falla y entra en cuanto avisa."""
        for boot in (8000, 20000):
            r = Rig(aire=A, tipos={A: 'dji', B: 'dji'}, registrada=True, recuadro={'on': True, 'k': B})
            r.kind = {'boot': boot}
            for key in (A, B):
                r.cam(key, gop=60)
            r.run(boot / 1000)
            self.assertEqual((self.who(r), self.state(r)), ((A, None), 'prepara'))
            r.run(6)
            self.assertEqual((self.who(r), self.state(r)), ((A, B), 'va'))
            self.assertEqual((len(r.mixers), r.mixers[0].early, r.mixers[0].way, r.closed), (1, 0, 'copia', 0))
        r = Rig(aire=A, tipos={A: 'dji', B: 'dji'}, registrada=True, recuadro={'on': True, 'k': B})
        r.kind = {'boot': 10 ** 9}
        for key in (A, B):
            r.cam(key)
        r.run(tq.Inset.BOOT / 1000 * 2 + 6)
        self.assertEqual((self.who(r), r.s.inset.wrong, r.mixers[0].early, r.closed), ((A, None), 'no arrancó', 0, 0))

    def test_swap_is_confirmed_by_the_encoded_image_not_the_order(self):
        r = self.on()
        i = r.s.inset
        a, b = i.slots[A].gen, i.slots[B].gen
        r.mixers[0].mute = True                     # aquí las confirmaciones las da la prueba
        i.news({'grande': a, 'pintado': b}, r.now)
        r.s.order({'aire': B})
        self.assertEqual((self.who(r), r.air()), ((A, B), A))
        self.assertNotEqual(self.state(r), 'va')
        r.run(.12)  # sigue enviando cuadros pero el mezclador aún confirma la generación vieja
        self.assertEqual(r.air(), A)
        i.news({'grande': b, 'pintado': a}, r.now)
        self.assertEqual(r.air(), A)  # falta el cuadro, el aviso solo no basta
        r.run(.05)
        self.assertEqual((r.air(), self.state(r)), (B, 'va'))

    def test_backup_stays_after_a_pause_between_health_checks(self):
        # Misma conexión y mismo reloj. Dejan de llegar 50 imágenes, sin
        # ráfaga que las reponga. El hueco sale cuatro segundos después.
        for manual in (True, False):
            r = Rig(aire=A, buferes={A: 4000, B: 2000}, recuadro={'on': True, 'k': B})
            c = r.cam(A)
            r.cam(B)
            r.run(12)
            self.assertEqual(self.state(r), 'va')
            c.on = False
            r.run(1.67)
            c.n += 50
            c.a += 78
            c.on = True
            r.run(1)
            a = next(e for e in r.s.report()['entradas'] if e['k'] == A)
            self.assertGreater(a['pausaEntradaMs'], 1600)
            self.assertEqual((a['cortes'], a['tarde'], a['pausaBuferMs']), (0, 0, 0))
            r.run(3.2)
            self.assertEqual(r.air(), B)
            a = next(e for e in r.s.report()['entradas'] if e['k'] == A)
            self.assertGreater(a['pausaBuferMs'], 1600)
            if manual:
                r.s.order({'aire': A})
                r.run(.2)
            else:
                r.run(4)
                self.assertEqual(r.air(), B)
                r.run(2)
            self.assertEqual((r.air(), r.closed), (A, 0))

    def test_stall_can_be_absorbed_by_buffer(self):
        r = self.on(buferes={A: 2000, B: 2000})
        r.cams[B].held = True
        r.run(.8)
        r.cams[B].held = False
        r.run(3)
        b = next(e for e in r.s.report()['entradas'] if e['k'] == B)
        self.assertGreaterEqual(b['pausaEntradaMs'], 800)
        self.assertEqual((b['pausaBuferMs'], b['cortes']), (0, 0))
        r.run(8)
        self.assertEqual(next(e for e in r.s.report()['entradas'] if e['k'] == B)['pausaEntradaMs'], 0)

    def test_only_encoded_images_count_and_a_hidden_inset_does_not_freeze(self):
        m = tq.Mixer(None)
        for at in range(0, 1601, 40):
            m.progress((1, 0), (2, at), at)
        self.assertEqual((m.fresh, m.small), (1, 41))
        self.assertEqual((m.big_gaps.peak(1600), m.small_gaps.peak(1600)), (1600, 0))
        m.progress((2, 1600), None, 1640)
        m.progress((2, 3000), (1, 3000), 3000)
        self.assertEqual((m.big_gaps.peak(3000), m.small_gaps.peak(3000)), (1640, 0))
        m.progress((2, 3500), (1, 3000), 3500)
        self.assertEqual(m.small_gaps.peak(3500), 500)
        m.progress((2, 3600), (1, 3600), 3600)
        self.assertEqual(m.small_gaps.peak(3700), 600)

    def bench(self):
        """Un mezclador con decodificadores de mentira, para ver cuándo los abre y qué les da."""
        m, opened = tq.Mixer(None), []
        m.size, m.kind, m.base, m.chip, m.main, m.inset = (1920, 1080), 'NV12', tq.ms(), False, 0, 1
        m.said = []
        m.note = m.said.append
        m.gst = types.SimpleNamespace(buffer=bytes, stamp=lambda b, pts, dts: (pts / 1e6, b))

        class Deco:
            on = True

            def __init__(self):
                self.got, self.wrong = [], None
                opened.append(self)

            def caps(self, text):
                pass

            def trouble(self):
                return self.wrong

            def push(self, x):
                if self.wrong:
                    raise RuntimeError(self.wrong)
                self.got.append(x)

            def close(self):
                self.on = False
        m.decoder, m.watch = lambda *a: Deco(), lambda *a: None
        return m, opened

    def test_virtual_replaces_main_decoder_without_closing_output(self):
        m, opened = self.bench()
        m.program, eye = object(), m.eyes[m.main]
        with unittest.mock.patch.object(tq, 'picture', lambda c: (1920, 1080)):
            m.open(eye, 1, b'uno')
            eye.line.wrong = 'atascado'
            self.assertIsNone(m.check_decoder(eye, eye.line, 1))
            kind, request, _ = eye.inbox.get_nowait()
            self.assertEqual(kind, b'R')
            m.repair_if_needed(eye, request)
            self.assertTrue(eye.blind)
            self.assertEqual((len(opened), opened[0].on, eye.gen), (2, False, 1))

    def test_reconnection_keeps_the_decoder(self):
        """Se va la cámara y vuelve igual: mismo decodificador, y lo de antes de irse ya no cuenta."""
        m, opened = self.bench()
        eye, key, plain = m.eyes[1], b'\x17\1\0\0\0x', b'\x27\1\0\0\0x'
        with unittest.mock.patch.object(tq, 'picture', lambda c: (1920, 1080)):
            m.open(eye, 1, b'uno')
            for n in range(3):
                m.feed(eye, m.base + 33 * n, plain if n else key)
            m.clear(eye)
            self.assertEqual((eye.gen, opened[0].on), (0, True))
            m.open(eye, 2, b'uno')
            self.assertEqual((len(opened), eye.gen, eye.floor), (1, 2, 66))
            m.feed(eye, m.base + 20, key)                      # aunque su reloj haya vuelto a empezar, sus horas siguen subiendo
            hours = [x[0] for x in opened[0].got]
            self.assertEqual((hours, hours[-1] > eye.floor), (sorted(set(hours)), True))
            m.open(eye, 3, b'dos')                              # otra resolución: ahí sí, uno nuevo
            self.assertEqual((len(opened), opened[0].on, eye.floor), (2, False, float('-inf')))

    def test_only_the_small_one_changes_its_decoder(self):
        m, opened = self.bench()
        eye, key, plain = m.eyes[1], b'\x17\1\0\0\0x', b'\x27\1\0\0\0x'
        with unittest.mock.patch.object(tq, 'picture', lambda c: (1920, 1080)):
            for e in m.eyes[:2]:
                m.open(e, 1 + e.i, b'uno')
            m.mend(eye, 'decodificador detenido')
            self.assertEqual((len(opened), opened[1].on, eye.gen, eye.ready), (3, False, 2, 0))
            for body in (plain, plain, key, plain):             # el nuevo empieza en un cuadro completo
                m.feed(eye, tq.ms(), body)
            self.assertEqual((len(opened[2].got), eye.pending), (2, 2))
            m.mend(eye, 'otra vez')
            with self.assertRaises(RuntimeError):               # ya van tres en un minuto: que decida Studio
                m.mend(eye, 'y otra')
            with self.assertRaises(RuntimeError):               # el de la grande no se espera: sigue la cámara directa
                m.mend(m.eyes[0], 'x')
            eye.mended[0] = eye.mended[1] = tq.ms() - 61000
            m.mend(eye, 'mucho después')
            self.assertEqual(len(opened), 5)

    def test_pending_repair_is_not_for_the_next_camera_or_decoder(self):
        m, opened = self.bench()
        eye = m.eyes[1]
        m.open(eye, 1, AVC[5:])
        for old in ('se reconectó', 'push ya lo reparó', 'se retiró'):
            line = eye.line
            line.wrong = 'error del chip'
            self.assertIsNone(m.check_decoder(eye, line, eye.gen))
            self.assertIsNone(m.check_decoder(eye, line, eye.gen))
            kind, request, _ = eye.inbox.get_nowait()
            self.assertEqual((kind, eye.inbox.empty(), eye.queued), (b'R', True, 0))
            if old == 'se reconectó':
                m.open(eye, 2, AVC[5:])
            elif old == 'push ya lo reparó':
                m.mend(eye, 'falló push')
            else:
                m.reset(eye)
            total = len(opened)
            m.main = eye.i     # una reparación vieja aquí antes tumbaba toda la mezcla
            m.repair_if_needed(eye, request)
            self.assertEqual((len(opened), eye.repair, line.on), (total, None, False))
            m.main = 0

    def test_low_rate_decoder_can_recover_without_interrupting_the_main_camera(self):
        m, opened = self.bench()
        eye = m.eyes[1]
        m.open(eye, 2, AVC[5:])
        eye.since = tq.ms() - 3200
        self.assertIsNone(m.check_decoder(eye, eye.line, 2))  # no recibió video
        self.assertTrue(eye.inbox.empty())
        eye.pending = 16      # a cinco por segundo
        self.assertIsNone(m.check_decoder(eye, eye.line, 2))
        eye.pending = 0       # ya salen imágenes, antes de atender la petición
        m.repair_if_needed(eye, eye.inbox.get_nowait()[1])
        self.assertEqual((len(opened), eye.repair), (1, None))
        eye.pending = 16
        self.assertIsNone(m.check_decoder(eye, eye.line, 2))
        m.repair_if_needed(eye, eye.inbox.get_nowait()[1])
        self.assertEqual((len(opened), eye.blind, eye.gen), (2, True, 2))
        eye.line.wrong = 'error'
        for _ in range(eye.inbox.maxsize):
            eye.inbox.put_nowait(None)
        self.assertEqual(m.check_decoder(eye, eye.line, 2), 'error')
        self.assertIsNone(eye.repair)

    def test_shrinks_the_way_that_takes_less(self):
        """La memoria del chip no se puede imitar aquí, pero sí que una manera cueste más que la otra."""
        class Picture:
            def __init__(self, gst=None, kind='NV12', w=1920, h=1080):
                self.kind, self.w, self.h, self.size, self.fd = kind, w, h, 16, None

            def at(self, base):
                return self
        for slow_straight in (True, False):
            m, done = tq.Mixer(None), []
            m.note, m.gst = lambda text: None, types.SimpleNamespace(c=ctypes)

            def convert(a, b, crop=False):
                done.append((a.w, b.w))
                time.sleep(0.004 if (a is source and b.w < 1920) == slow_straight else 0.0005)
            m.convert, source, kit = convert, Picture(), {}
            with unittest.mock.patch.object(tq, 'Image', Picture):
                for _ in range(2 * m.TRIES):
                    m.bring(kit, source, Picture(w=576, h=324))
                best = 'copia' if slow_straight else 'derecho'
                self.assertEqual(kit['way']['best'], best)
                done.clear()
                m.bring(kit, source, Picture(w=576, h=324))
                self.assertEqual(done, [(1920, 1920), (1920, 576)] if slow_straight else [(1920, 576)])
                m.bring(kit, source, Picture(w=768, h=432))     # otro tamaño se vuelve a medir
                self.assertIsNone(kit['way']['best'])
                m.bring(kit, source, Picture(w=576, h=324))
                self.assertEqual(kit['way']['best'], best)
                for width in range(576, 800, 10):
                    m.bring(kit, source, Picture(w=width, h=324))
                self.assertLessEqual(len(kit['ways']), 8)
                self.assertTrue(all('room' not in v for v in kit['ways'].values()))

    def test_the_chip_shrinks_only_while_its_picture_is_right(self):
        """El achicador del chip es opcional: se compara contra el procesador, y a la primera duda se deja."""
        class Picture:
            def __init__(self, kind='NV12', w=1280, h=720):
                self.kind, self.w, self.h, self.fd, self.raw = kind, w, h, 5, bytearray(80)

        def bench(resize, far=0):
            m, by = tq.Mixer(None), []
            m.said, m.gst = [], types.SimpleNamespace(c=ctypes)
            m.note = m.said.append
            m.convert = lambda a, b, crop=False: by.append('procesador')
            m.sheet = lambda kind, w, h: (Picture(kind, w, h), None)
            m.rga = types.SimpleNamespace(fails=0, fits=lambda a, b, places: places[1] == (0, 0, b.w, b.h),
                                          resize=lambda a, b, places: (by.append('chip'), resize(by)))
            source, target, kit = Picture(), Picture(w=576, h=324), {}
            copy = unittest.mock.patch.object(tq, 'Image', side_effect=RuntimeError('sin copia'))
            with copy, unittest.mock.patch.object(tq, 'unlike', lambda *a: (far, True)):
                for _ in range(40):
                    before = len(by)
                    m.bring(kit, source, target)
                    self.assertIn(by[-1], ('procesador', 'chip'))       # siempre queda hecho por alguien
                    self.assertGreater(len(by), before)
            return m, kit, by
        m, kit, by = bench(lambda by: None)
        self.assertEqual((kit['way']['best'], by[-5:], by.count('chip') > 20), ('chip', ['chip'] * 5, True))
        self.assertIn('con el chip', m.said[-1])
        m, kit, by = bench(lambda by: None, far=40)                     # colores cambiados o renglones corridos
        self.assertEqual((m.rga, by.count('chip'), by[-1]), (None, 1, 'procesador'))
        self.assertIn('no coincide', ' '.join(m.said))

        def tired(by):
            if by.count('chip') > 20:
                raise RuntimeError('código -3')
        m, kit, by = bench(tired)                                       # deja de servir a medio directo
        self.assertEqual((by.count('chip'), by[-1], kit['way']['best']), (21, 'procesador', 'derecho'))
        self.assertNotIn('chip', kit['way']['took'])

    def test_compares_pictures_by_zones(self):
        def picture(light, blue=90, red=160, shift=0):
            rows = [bytes((light + 40 * ((x + shift) // 32 % 2)) for x in range(128)) + bytes(16) for y in range(128)]
            data = ctypes.create_string_buffer(b''.join(rows) + (bytes((blue, red)) * 64 + bytes(16)) * 64)
            at = ctypes.addressof(data)
            return types.SimpleNamespace(w=128, h=128, data=[at, at + 144 * 128], strides=[144, 144], room=data)
        for other, near in ((picture(60), True), (picture(64), True), (picture(60, 160, 90), False), (picture(60, shift=32), False), (picture(110), False)):
            far, varied = tq.unlike(ctypes, other, picture(60))
            self.assertEqual((far <= 16, varied), (near, True), far)

    def test_fills_the_inset_without_a_black_line(self):
        shape = lambda w, h: types.SimpleNamespace(w=w, h=h)
        self.assertEqual(tq.Mixer.fit(shape(1920, 1080), shape(610, 342), False)[1], (0, 0, 610, 342))
        self.assertEqual(tq.Mixer.fit(shape(1440, 1080), shape(1920, 1080), False)[1], (240, 0, 1440, 1080))
        self.assertEqual(tq.Mixer.fit(shape(1920, 1080), shape(324, 324), True)[0], (420, 0, 1080, 1080))

    def test_does_not_open_a_camera_with_a_strange_size(self):
        m, opened = self.bench()
        with unittest.mock.patch.object(tq, 'picture', lambda c: (1921, 1080)):
            m.open(m.eyes[0], 1, b'algo')
        self.assertEqual((opened, m.eyes[0].line), ([], None))
        self.assertIn('fuera de lo normal', m.said[-1])

    def test_failed_optional_copy_still_converts_this_frame(self):
        m, _ = self.bench()
        source = types.SimpleNamespace(kind='NV12', w=1280, h=720)
        target = types.SimpleNamespace(kind='NV12', w=1920, h=1080)
        m.convert, kit = unittest.mock.Mock(), {}
        with unittest.mock.patch.object(tq, 'Image', side_effect=RuntimeError('sin copia')) as copy:
            for _ in range(4):
                m.bring(kit, source, target)
            self.assertEqual((copy.call_count, m.convert.call_count, kit['way']['best']), (1, 4, 'derecho'))

    def test_what_the_mixer_notes_is_not_news(self):
        r, said = self.on(), []
        before = dict(r.s.inset.state)
        with unittest.mock.patch.object(tq, 'log', said.append):
            r.s.inset.news({'suceso': 'entrada 1, sigue con el mismo decodificador'}, r.now)
        self.assertEqual((said, r.s.inset.state), (['Mezclador: entrada 1, sigue con el mismo decodificador'], before))

    def test_mixer_sample_is_not_renewed_by_switch_notifications(self):
        r = self.on()
        i = r.s.inset
        i.news(dict(fps=30, atraso=35, pausaGrandeMs=1680, pausaChicaMs=0), r.now)
        i.news(dict(grande=i.slots[A].gen, pintado=i.slots[B].gen), r.now + 300)
        m = r.s.report()['recuadro']
        self.assertEqual((m['muestraPip'], m['pausaGrandeMs'], m['pausaChicaMs']), (r.now, 1680, 0))

    def test_repeating_previous_view_falls_back_to_new_direct_source(self):
        r = self.on()
        i = r.s.inset
        r.mixers[0].mute = True
        i.news({'grande': i.slots[A].gen, 'pintado': i.slots[B].gen}, r.now)
        r.s.order({'aire': B})
        r.run(1.8)
        self.assertEqual((r.air(), self.who(r), r.closed), (B, (B, None), 0))
        self.assertEqual(i.wrong, 'imagen principal detenida')
        self.assertIsNone(r.s.report()['recuadro']['fps'])
        r.run(8)
        self.assertEqual((self.who(r), self.state(r)), ((B, A), 'va'))

    def test_on_swap_and_off(self):
        r = self.on()
        for key, small in ((B, A), (A, B)):
            r.s.order({'aire': key})                       # tocar la chica: se intercambian, sin esperar un cuadro completo
            r.run(0.15)
            self.assertEqual(r.air(), key)
            r.run(0.5)
            self.assertEqual((self.who(r), r.s.report()['recuadro']['k']), ((key, small), small))
        r.s.order({'recuadro': {'tam': 50, 'esq': 'bi'}})
        r.run(1)
        self.assertEqual((r.mixers[0].laid['tam'], r.mixers[0].laid['esq'], len(r.mixers)), (50, 'bi', 1))
        r.s.order({'recuadro': {'on': False}})
        r.run(0.1)
        self.assertEqual((self.who(r), self.state(r), r.mixers[0].on), ((A, None), 'apagado', False))
        r.run(3)
        self.smooth(r)

    def test_the_small_one_drops_and_returns(self):
        r = self.on()
        r.cams[B].on = False
        r.run(3)
        self.assertEqual((self.who(r), self.state(r)), ((A, None), 'espera'))
        r.cams[B].on = True
        r.run(4)
        self.assertEqual((self.who(r), len(r.mixers)), ((A, B), 1))
        r.cams[B].on = False
        r.run(13)
        self.assertEqual((self.who(r), r.mixers[0].on), ((A, None), False))    # mucho rato sin ella: descansa el mezclador
        self.assertFalse(r.s.inset.live)
        r.cams[B].on = True
        r.run(6)
        self.assertEqual((self.who(r), len(r.mixers)), ((A, B), 2))
        self.smooth(r)

    def test_the_big_one_drops(self):
        r = self.on()
        r.cams[A].on = False
        r.run(3)
        self.assertEqual((self.who(r), r.air()), ((B, None), B))
        r.cams[A].on = True
        r.run(9)
        self.assertEqual((self.who(r), r.s.report()['recuadro']['k']), ((A, B), B))
        self.smooth(r, hush=300)    # la que se cortó también llevaba la voz: igual que sin recuadro
        # Sin respaldo, la chica no se pasa a la grande por su cuenta, y a los 20 s sale tu pantalla de espera.
        r = self.on(respaldo=False)
        r.cams[A].on = False
        r.run(10)
        self.assertEqual((self.who(r), r.s.report()['salida'], r.closed), ((A, B), 'fija', 0))
        r.run(12)
        self.assertEqual((r.closed, r.mixers[-1].on), (1, False))

    def test_turning_off_the_big_one(self):
        r = self.on((A, B, DRON))
        r.s.order({'apagadas': [A]})
        r.run(0.5)
        self.assertEqual((self.who(r), r.air()), ((B, None), B))
        r.s.order({'apagadas': []})
        r.cam(A, gop=60)
        r.run(5)
        self.assertEqual(self.who(r), (B, A))              # vuelve en el lugar de la que ahora va en grande
        self.smooth(r)
        r = self.on(respaldo=False)
        r.s.order({'apagadas': [A]})
        r.run(0.5)
        self.assertEqual((r.closed, r.air()), (1, None))   # sin respaldo no entra nadie que no pediste

    def test_a_third_one_goes_big(self):
        r = self.on((A, B, DRON))
        r.s.order({'aire': DRON})
        r.run(0.4)
        self.assertEqual(self.who(r), (DRON, B))
        r.s.order({'recuadro': {'k': A}, 'aire': B})
        r.run(0.4)
        self.assertEqual(self.who(r), (B, A))
        self.smooth(r)

    def test_only_decodes_the_visible_pair_between_switches(self):
        r = self.on((A, B, DRON))
        for main in (A, DRON, A):
            r.s.order({'aire': main})
            r.run(0.6)
            self.assertEqual(self.who(r), (main, B))
            self.assertEqual(set(r.s.inset.slots), {main, B})
            self.assertEqual(len(r.mixers[0].gens), 2)
        self.smooth(r)

    def test_never_claims_a_missing_picture_is_visible(self):
        r = Rig(aire=A, registrada=True, tipos={A: 'dji', B: 'dji'}, recuadro={'on': True, 'k': B})
        r.cam(A), r.cam(B)
        r.run(0.5)
        r.s.inset.news({'pintado': 0}, r.now)
        r.run(11)
        self.assertEqual((self.state(r), self.who(r)), ('prepara', (A, None)))
        r.run(2)
        self.assertFalse(r.mixers[0].on)
        self.assertIn('sin imagen secundaria', r.s.inset.tries['copia'])
        r.run(5)
        self.assertEqual((self.state(r), self.who(r)), ('va', (A, B)))
        self.smooth(r)

    def test_old_failures_do_not_cost_a_minute(self):
        """Con más de un minuto trabajando bien, la siguiente falla espera dos segundos, no el minuto de la tercera seguida."""
        def gone(work):
            r, out = self.on(), []
            for _ in range(4):
                r.run(work)
                self.assertEqual(self.who(r), (A, B))
                r.s.inset.fail('se detuvo')
                since = r.now
                while self.who(r) != (A, B) and r.now - since < 90000:
                    r.run(0.5)
                out.append(round((r.now - since) / 1000))
            return out
        self.assertLess(max(gone(65)), 8)
        self.assertGreater(gone(5)[-1], 55)       # si no aguanta ni un rato, se deja en paz un minuto

    def test_low_input_is_not_a_broken_mixer(self):
        r = Rig(aire=A, registrada=True, tipos={A: 'dji', B: 'dji'}, recuadro={'on': True, 'k': B})
        r.kind = {'fps': 7, 'asked': 6}
        r.cam(A), r.cam(B)
        r.run(20)
        self.assertEqual((self.state(r), self.who(r), len(r.mixers)), ('prepara', (A, None), 1))
        self.assertTrue(r.s.report()['recuadro']['pocaEntrada'])
        m = r.mixers[0]
        m.began, m.n, m.sent, m.fps, m.asked = r.now - m.D, 0, 0, 30, 30
        r.run(5)
        self.assertFalse(r.s.report()['recuadro']['pocaEntrada'])
        self.assertEqual((self.state(r), self.who(r)), ('va', (A, B)))

    def test_counts_output_and_tolerates_bursts(self):
        r = self.on()
        inset = r.s.inset
        for sent in (6, 54, 6, 54, 6, 54):
            inset.news({'fps': 30, 'pide': 30, 'sale': sent, 'atraso': 20}, r.now)
            self.assertTrue(inset.live)
        for _ in range(3):
            inset.news({'fps': 30, 'pide': 30, 'sale': 6, 'atraso': 20}, r.now)
        self.assertFalse(inset.live)
        self.assertEqual(r.s.report()['recuadro']['mal'], 'no alcanza')
        self.assertEqual(self.who(r), (A, None))

    def test_same_camera_reconnects_with_new_decoder_generation(self):
        r = self.on()
        inset = r.s.inset
        old = inset.slots[B].gen
        r.mixers[0].mute = True
        inset.news({'pintado': old}, r.now)
        self.assertTrue(inset.painted())
        r.cam(B)
        r.run(0.4)
        self.assertGreater(inset.slots[B].gen, old)
        self.assertFalse(inset.painted())
        inset.news({'pintado': inset.slots[B].gen}, r.now)
        self.assertEqual(self.state(r), 'va')

    def test_steady_output_cannot_hide_a_frozen_camera(self):
        for big in (True, False):
            r = self.on()
            inset = r.s.inset
            for _ in range(3):
                inset.news({'pide': 30, 'fps': 30, 'sale': 30, 'atraso': 20, 'junta': 1,
                            'nuevos': 0 if big else 30, 'pequena': 15 if big else 0, 'leidos': [30, 30, 0],
                            'llega': [0, 0, 0], 'calor': None}, r.now)
            self.assertFalse(inset.live)
            self.assertEqual(self.who(r), (A, None))
            self.assertEqual(inset.wrong, 'imagen principal detenida' if big else 'sin imagen secundaria')
            r.run(7)
            self.assertEqual((self.state(r), r.mixers[-1].size), ('va', [1280, 720]))
            self.assertTrue(r.s.report()['recuadro']['intentos'])

    def test_mix_does_not_start_on_repeats(self):
        r = Rig(aire=A, registrada=True, tipos={A: 'dji', B: 'dji'}, recuadro={'on': True, 'k': B})
        r.cam(A), r.cam(B)
        r.run(0.5)
        r.s.inset.motion.append((0, 15))
        r.run(4)
        self.assertEqual(self.who(r), (A, None))
        r.s.inset.motion.append((29, 15))
        r.run(3)
        self.assertEqual(self.who(r), (A, B))

    def test_the_mixer_fails(self):
        for how in ('gone', 'stuck', 'slow', 'error'):
            r = self.on()
            m, start = r.mixers[-1], len(r.out)
            if how == 'gone':
                r.s.inset.fail('se cerró')
            elif how == 'stuck':
                m.stuck = True
            elif how == 'slow':
                m.began, m.n, m.sent, m.fps = r.now - m.D, 0, 0, 12
            else:
                r.s.inset.hear(b'J', 0, b'{"error": "algo"}')
            r.run({'gone': 0.1, 'error': 0.1, 'stuck': 1.4, 'slow': 2.5}[how])
            self.assertEqual((self.who(r), r.s.inset.live, m.on), ((A, None), False, False), how)
            self.assertEqual(self.state(r), 'falla')
            self.assertTrue(r.s.report()['recuadro']['mal'])
            self.assertIn('copia', r.s.report()['recuadro']['prueba'])
            r.run(8)
            self.assertEqual((self.who(r), self.state(r), len(r.mixers)), ((A, B), 'va', 2), how)   # se vuelve a armar solo
            self.assertEqual(r.mixers[-1].way, 'chip' if how == 'slow' else 'copia')    # y si no alcanzó, de la otra manera
            self.smooth(r, start)

    def test_one_that_never_works_is_left_alone(self):
        r = Rig(aire=A, tipos={A: 'dji', B: 'dji'}, registrada=True, recuadro={'on': True, 'k': B})
        r.kind = {'fps': 10}
        for c in (A, B):
            r.cam(c)
        r.run(300)
        self.assertLess(len(r.mixers), 16)
        self.assertEqual((self.who(r), self.state(r), r.s.report()['recuadro']['mal']), ((A, None), 'falla', 'no alcanza'))
        self.smooth(r)
        self.assertEqual([m.way for m in r.mixers], (['copia', 'chip'] * 9)[:len(r.mixers)])
        both = r.s.report()['recuadro']['prueba'].split('\n')
        self.assertEqual([(x.split(' · ')[0], '10 de 30 cuadros' in x, 'no alcanza' in x) for x in both], [('copia', True, True), ('chip', True, True)])
        r.kind = {}
        r.s.order({'recuadro': {'on': False}})             # apagar y prender: vuelve a probar completo
        r.run(1)
        r.s.order({'recuadro': {'on': True}})
        r.run(5)
        self.assertEqual((self.who(r), self.state(r), r.mixers[-1].way), ((A, B), 'va', 'copia'))

    def test_the_other_way_works(self):
        """El chip no puede de una manera: se prueba la otra sin decir que falló, y esa es la que se queda."""
        r = Rig(aire=A, tipos={A: 'dji', B: 'dji'}, registrada=True, recuadro={'on': True, 'k': B})
        r.kind = {'bad': ('copia',)}
        for c in (A, B):
            r.cam(c)
        seen = set()
        for _ in range(12):
            r.run(1)
            seen.add(self.state(r))
        self.assertEqual((self.who(r), [m.way for m in r.mixers], 'falla' in seen), ((A, B), ['copia', 'chip'], False))
        for on in (False, True):
            r.s.order({'recuadro': {'on': on}})
            r.run(5)
        self.assertEqual((self.who(r), r.mixers[-1].way), ((A, B), 'chip'))
        self.smooth(r, most=300)     # al apagarlo sigue la directa desde su último cuadro completo

    def test_a_camera_at_25(self):
        r = Rig(aire=A, tipos={A: 'dji', B: 'dji'}, registrada=True, recuadro={'on': True, 'k': B})
        r.kind = {'fps': 25, 'asked': 25}
        for c in (A, B):
            r.cam(c)
        r.run(60)
        self.assertEqual((self.who(r), self.state(r), len(r.mixers)), ((A, B), 'va', 1))
        self.smooth(r)

    def test_always_late(self):
        r = Rig(aire=A, tipos={A: 'dji', B: 'dji'}, registrada=True, recuadro={'on': True, 'k': B})
        r.kind = {'late': 2000}
        for c in (A, B):
            r.cam(c)
        r.run(60)
        self.assertEqual((self.who(r), self.state(r), r.s.report()['recuadro']['mal']), ((A, None), 'falla', 'no alcanza'))
        self.smooth(r)

    def test_the_wifi_stumbles(self):
        """Se atora o llega siempre tarde: eso no es una falla de la Belabox, y el recuadro no se quita por eso."""
        for who in (A, B):
            r = self.on()
            seen = set()
            for _ in range(8):
                r.cams[who].held = True
                r.run(1.1)
                seen.add(self.state(r))
                r.cams[who].held = False
                r.run(1)
                seen.add(self.state(r))
            self.assertEqual((seen, len(r.mixers), self.who(r)), ({'va'}, 1, (A, B)), who)
            self.assertGreater(next(e['tarde'] for e in r.s.report()['entradas'] if e['k'] == who), 1000)
            self.smooth(r, most=1400)

    def test_one_that_is_always_late(self):
        """Se queda con tres segundos de atraso: se acomoda sola, en vez de quedar fija o dar por mala a la Belabox."""
        for who in (A, B):
            r = self.on()
            r.cams[who].lag = 3000
            r.run(12)
            self.assertEqual((self.state(r), self.who(r), len(r.mixers), r.s.inset.fails), ('va', (A, B), 1, 0), who)
            self.assertLess(r.now - r.s.cameras[who].gop[-1][0], 100)       # sus cuadros ya entran a la hora de ahora
            self.assertGreater(r.s.cameras[who].tardy(), 2900)              # y la app se entera de que viene atrasada
            r.cams[who].lag = 0                                             # se compone
            r.run(14)
            self.assertEqual((self.state(r), self.who(r), len(r.mixers), r.s.cameras[who].tardy() < 50), ('va', (A, B), 1, True), who)

    def test_a_slow_decoder_is_fine(self):
        r = Rig(aire=A, tipos={A: 'dji', B: 'dji'}, registrada=True, recuadro={'on': True, 'k': B})
        r.kind = {'late': 320}
        for c in (A, B):
            r.cam(c)
        r.run(20)
        self.assertEqual((self.who(r), len(r.mixers), r.s.inset.fails), ((A, B), 1, 0))
        self.smooth(r)

    def test_hours(self):
        """Una hora con cortes y cambios al azar: nunca se cierra la salida ni se queda en la imagen equivocada."""
        dice, r = random.Random(5), self.on((A, B, DRON))
        for _ in range(300):
            what = dice.randrange(7)
            if what < 3:
                r.s.order({'aire': dice.choice((A, B, DRON))})
            elif what == 3:
                key = dice.choice((A, B, DRON))
                r.cams[key].on = False
                r.run(dice.uniform(0.2, 4))
                r.cams[key].on = True
            elif what == 4:
                r.s.order({'recuadro': {'on': dice.random() < 0.7}})
            elif what == 5 and r.s.inset.link:
                r.s.inset.fail('de prueba')
            else:
                r.s.order({'recuadro': {'tam': dice.randint(15, 100), 'k': dice.choice((A, B, DRON))}})
            r.run(dice.uniform(1, 12))
        r.s.order({'aire': A, 'recuadro': {'on': True, 'k': B}})
        r.run(75)
        self.assertEqual((self.who(r), r.closed), ((A, B), 0))
        self.smooth(r, most=5000, still=5000, hush=300)    # con el recuadro apagado, una cámara que se corta tarda en relevarse

    def test_place_and_shape(self):
        # Las mismas cuentas de TQ Live (PlanoPip): 30 % arriba a la derecha.
        look = {**tq.Inset.START, 'forma': 'original'}
        self.assertEqual(tq.place(look), (67.5, 40 / 9, 30, 30))
        x, y, w, h = tq.place({**look, 'forma': 'circulo', 'esq': 'bi', 'tam': 40})
        self.assertAlmostEqual(x + (40 - 22.5) / 2, 2.5)
        self.assertAlmostEqual(y, 100 - 40 - 40 / 9)
        self.assertEqual(tq.place({**look, 'esq': None, 'x': 500, 'y': 1000})[:2], (35, 70))
        for shape in ('original', 'cuadrado', 'circulo'):
            for rounded in (False, True):
                for w, h in ((576, 324), (324, 324)):
                    small = tq.outline(shape, rounded, 0, w, h), tq.frame_of(shape, rounded, w, h)
                    self.assertEqual((len(small[0]), len(small[0][0]), len(small[1])), (h, w, 4 * w * h))
                rows = tq.outline(shape, rounded)
                self.assertEqual((len(rows), {len(x) for x in rows}, rows[270][480]), (540, {960}, 255))
                self.assertEqual(rows, rows[::-1])
                self.assertEqual(rows[0][0], 255 if shape == 'original' and not rounded else 0)
                ring = tq.frame_of(shape, rounded)
                self.assertEqual((len(ring), ring[4 * (270 * 960 + 480)], ring[4 * (2 * 960 + 480)]), (4 * 960 * 540, 0, 255))

    def test_what_the_phone_says(self):
        with tempfile.TemporaryDirectory() as folder:
            video = tq.Video(folder)
            key = video.saved['token'] + '-d0a1b2c'
            video.ask('x', {'recuadro': {'on': True, 'k': key, 'tam': 7, 'esq': None, 'x': 120, 'y': 5000, 'forma': 'estrella', 'borde': 'si', 'otra': 1}})
            again = tq.Video(folder).setup()['recuadro']
            self.assertEqual(again, {**tq.Inset.START, 'on': True, 'k': key, 'tam': 15, 'esq': None, 'x': 120})
            video.ask('x', {'recuadro': {'k': 'otra-llave'}})
            self.assertIsNone(tq.Video(folder).setup()['recuadro']['k'])

    def test_un_mezclador_trabado_deja_de_avisar(self):
        """Si se queda con el candado tomado, systemd deja de oírlo y lo cierra. Trabajando normal, avisa siempre."""
        m, said, path = tq.Mixer(None), [], tempfile.mkdtemp() + '/aviso'

        class Fin(Exception):
            pass
        naps = iter(range(3))

        def nap(_):
            if next(naps, None) is None:
                raise Fin
        with tq.socket.socket(tq.socket.AF_UNIX, tq.socket.SOCK_DGRAM) as s, \
                unittest.mock.patch.dict(os.environ, NOTIFY_SOCKET=path, WATCHDOG_USEC='20000000', WATCHDOG_PID=str(os.getpid())):
            s.bind(path)
            s.settimeout(.2)
            with unittest.mock.patch.object(tq.time, 'sleep', nap), self.assertRaises(Fin):
                m.alive()
            for _ in range(5):
                said.append(s.recv(64))
            self.assertEqual(said, [b'WATCHDOG_USEC=5000000'] + [b'WATCHDOG=1'] * 4)
            with m.turn:
                t = tq.threading.Thread(target=m.alive, daemon=True)
                t.start()
                self.assertEqual(s.recv(64), b'WATCHDOG_USEC=5000000')
                with self.assertRaises(OSError):
                    s.recv(64)
            self.assertEqual(s.recv(64), b'WATCHDOG=1')


class Telling(unittest.TestCase):
    def test_supervisor_never_recycles_a_frozen_report(self):
        with tempfile.TemporaryDirectory() as folder:
            r = Rig(aire=A)
            r.cam(A)
            r.run(3)
            v = tq.Video(folder)
            v.hear(r.s.report())
            self.assertEqual(v.message()['aire'], A)
            r.now += 6500
            m = v.message()
            self.assertEqual((m['salida'], m['puerto'], m['entradas'], m['sinInformeMs']), ('averia', 1937, [], 6500))
            self.assertNotIn('aire', m)
            self.assertIn('llave', m)
            self.assertFalse(v.broken)
            told = []
            v.told = lambda: told.append(v.message())
            r.run(1)
            v.hear(r.s.report())
            self.assertEqual(len(told), 1)
            self.assertEqual(told[0]['aire'], A)
            self.assertNotIn('sinInformeMs', told[0])

    def test_remembers_to_keep_the_wifi_awake(self):
        with tempfile.TemporaryDirectory() as folder:
            r = Rig(aire=A)
            r.run(1)
            v = tq.Video(folder)
            v.hear(r.s.report())
            self.assertIs(v.message()['despierto'], False)
            for wrong in ('si', 1, None):
                v.ask('tel', {'despierto': wrong})
            self.assertFalse(v.awake())
            v.ask('tel', {'despierto': True})
            self.assertTrue(tq.Video(folder).awake())       # sigue al reiniciar la Box
            self.assertIs(v.message()['despierto'], True)
            v.ask('tel', {'despierto': False})
            self.assertFalse(tq.Video(folder).awake())
            r.s.order({'despierto': True})                  # al proceso de video no le dice nada

    def test_remembers_the_country(self):
        with tempfile.TemporaryDirectory() as folder:
            r = Rig(aire=A)
            r.run(1)
            v = tq.Video(folder)
            v.hear(r.s.report())
            self.assertNotIn('pais', v.message())
            for wrong in ('mx', 'MEX', 'M', 5, None, 'M1'):
                v.ask('tel', {'pais': wrong})
            self.assertIsNone(v.country())
            v.ask('tel', {'pais': 'MX'})
            self.assertEqual((tq.Video(folder).country(), v.message()['pais']), ('MX', 'MX'))

    def test_says_how_strong_a_camera_arrives(self):
        r = Rig(aire=A)
        r.cam(A)
        r.run(1)
        entry = lambda: next(e for e in r.s.report()['entradas'] if e['k'] == A)
        self.assertNotIn('dbm', entry())                # por el hotspot de otro aparato no se sabe
        c = r.s.cameras[A]
        c.link.transport.get_extra_info = {'peername': ('10.42.0.21', 5000), 'sockname': ('10.42.0.1', 1937)}.get
        r.s.detours.signal = {'10.42.0.21': ('ap0', 'aa', -71)}
        self.assertEqual(entry()['dbm'], -71)
        r.s.detours.signal = {'10.42.0.21': ('ap0', 'aa', None)}
        self.assertNotIn('dbm', entry())

    def test_says_it_when_the_picture_changes(self):
        with tempfile.TemporaryDirectory() as folder:
            video, told = tq.Video(folder), []
            video.told = lambda: told.append(video.state['aire'])
            now = {'aire': None, 'elegida': None, 'voz': None, 'respaldo': True, 'salida': 'espera', 'rechazo': False, 'entradas': [],
                   'recuadro': {'k': None, 'estado': 'apagado'}}
            for change in ({}, {}, {'aire': 'a', 'salida': 'va'}, {'aire': 'a', 'salida': 'va'}, {'aire': 'b', 'salida': 'va'},
                           {'aire': 'b', 'salida': 'va', 'orden': True}, {'salida': 'fija'}):
                video.hear({**now, **change})
            self.assertEqual(told, [None, 'a', 'b', 'b', None])


class Receiver(unittest.TestCase):
    """El receptor de los micrófonos, por USB en la Belabox."""
    LOUD, MUTE = Air.LOUD, Air.MUTE

    def rig(self, waits=None, **order):
        waits = waits or {}
        rig = Rig(**{'aire': A, 'voz': 'usb', 'tipos': {A: 'dji', B: 'dji'}, 'registrada': True, 'buferes': waits, 'ajuste': 600, **order})
        rig.s.ear.found, rig.usb = (1, 0, '1-1/5', 'DJI MIC 3 RX'), [0]
        return rig

    def talk(self, rig, seconds, raw=None, every=lambda: None):
        """El receptor manda; lo que sale al aire se regresa como [(ahora, cuándo se grabó)]."""
        ear, c, start = rig.s.ear, rig.s.ear.camera, len(rig.out)
        if not c.link:
            c.link = tq.Wire(ear)
            rig.s.take(c, 8, 0, b'\xaf\0' + tq.LISTENS)
            rig.usb = [rig.now]
        for _ in range(int(seconds * 100)):
            rig.step()
            while rig.usb[0] <= rig.now:
                ear.heard = rig.now
                # Se distingue de la voz de una cámara: mide 15 y no 14.
                rig.s.take(c, 8, int(rig.usb[0]), b'\xaf\x01' + (raw or struct.pack('!Id', 0x211a8fff, rig.now) + b'U'))
                rig.usb[0] += 64 / 3
            every()
        return [(now, struct.unpack('!d', body[6:14])[0]) for now, kind, _, body in rig.out[start:] if kind == 8 and len(body) == 15 and body[-1:] == b'U']

    def test_goes_with_the_lips(self):
        rig = self.rig({A: 2000, B: 2000})
        rig.cam(A), rig.cam(B)
        out = self.talk(rig, 8)
        self.assertGreater(len(out), 200)
        for now, taken in out[-50:]:
            self.assertAlmostEqual(now - taken, 2600, delta=40)          # el búfer de la imagen más tu ajuste
        r = rig.s.report()
        self.assertEqual((r['usb']['estado'], r['usb']['oye'], r['usb']['espera'], r['usb']['n']), ('va', True, 2600, 'DJI MIC 3 RX'))
        self.assertFalse(any(e['oye'] for e in r['entradas']))
        rig.s.order({'aire': B})
        out = self.talk(rig, 4)
        jumps = [b[1] - a[1] for a, b in zip(out, out[1:])]
        self.assertLess(max(jumps), 45, 'cambiar de cámara no toca la voz')
        self.assertEqual(rig.air(), B)

    def test_keeps_the_longest_buffer(self):
        rig = self.rig({A: 2000, B: 4000})
        rig.cam(A), rig.cam(B)
        self.talk(rig, 8)
        for key in (B, A, B):
            rig.s.order({'aire': key})
            out = self.talk(rig, 3)
            self.assertLess(max(b[1] - a[1] for a, b in zip(out, out[1:])), 45)
            self.assertEqual(rig.s.report()['usb']['espera'], 4600)

    def test_a_camera_that_drops_does_not_touch_it(self):
        rig = self.rig({A: 1000})
        a = rig.cam(A)
        self.talk(rig, 6)
        a.on = False
        a.link.connection_lost(None)
        out = self.talk(rig, 8)
        self.assertGreater(len(out), 8 * 46)
        self.assertLess(max(b[1] - a[1] for a, b in zip(out, out[1:])), 45)
        self.assertEqual(rig.closed, 0)

    def test_the_fine_adjustment_applies_at_once(self):
        rig = self.rig({A: 1000})
        rig.cam(A)
        self.talk(rig, 5)
        for much in (900, 300, 0, 3000):
            rig.s.order({'ajuste': much})
            out = self.talk(rig, 6)
            self.assertAlmostEqual(out[-1][0] - out[-1][1], 1000 + much, delta=40)

    def ears(self, rig, p, tail):
        """Lo que recibiría BELABOX en la salida directa: cuánto tarda cada pedazo de voz."""
        s, heard, due = rig.s, [], [rig.now]
        s.inset.virtual = 'memoria'

        def belabox():
            s.out = tq.Local(s)
            s.begin(s.out)
        rig.belabox = belabox
        p.owner, p.frames, p.muted = types.SimpleNamespace(covered=False, delay=65), collections.deque(maxlen=64), False
        p.last, p.missed, p.slips, p.holes = None, 2, 0, 0

        def listen():
            link = s.inset.link
            if link and not hasattr(link, 'before'):
                link.before = link.send
                link.send = lambda kind, slot, at, body: p.receive(at, body, bool(slot)) if kind == b'A' else link.before(kind, slot, at, body)
            while due[0] <= rig.now:
                got = p.pick(due[0] - p.owner.delay)
                if got and len(got[2]) == 7 + tail:
                    heard.append((due[0], due[0] - struct.unpack('!d', got[2][11:19])[0] - 65))
                due[0] += 64 / 3
        return heard, listen

    def test_the_microphone_of_a_camera_obeys_too(self):
        """Mario, 31 dic: «le subo y le bajo y sigue igual». El ajuste solo movía el receptor; ahora mueve el micrófono que esté sonando."""
        for voice in (None, A):
            rig, p = self.rig({A: 1000, B: 1000}, voz=voice), tq.Program.__new__(tq.Program)
            heard, listen = self.ears(rig, p, 12)
            rig.s.ear.found = None
            rig.cam(A), rig.cam(B)

            def run(seconds):
                for _ in range(int(seconds * 100)):
                    rig.step()
                    listen()
            run(6)
            for much in (50, 100, 50, 0, -50, -500, -900, -1500, 0, 500, 2000, -3000, 0):
                rig.s.order({'labios': {A: much}})
                at = rig.now
                run(5)
                c, want = rig.s.cameras[A], max(1000, 60 - much)          # si su búfer no alcanza, se atrasa la imagen
                self.assertEqual((c.wait, rig.s.cameras[B].wait, c.lip), (want, want, much))
                self.assertAlmostEqual(heard[-1][1], want + much, delta=25, msg=str((voice, much)))
                late = [t for t, _ in heard if t > at + 3500]
                self.assertLess(max(b - a for a, b in zip(late, late[1:])), 45, 'después de acomodarse, sin huecos')
            self.assertIs(rig.s.talker, rig.s.cameras[A])

    def test_the_picture_does_not_care_about_the_voice(self):
        rig = self.rig({A: 2000}, voz=None)
        rig.s.ear.found = None
        rig.cam(A)
        rig.run(5)
        for much in (700, -700, 40, 0):
            rig.s.order({'labios': {A: much}})
            out = rig.run(5)
            seen = [struct.unpack('!I', b[5:9])[0] for _, k, _, b in out if k == 9 and b[1] == 1]
            self.assertEqual(seen, list(range(seen[0], seen[0] + len(seen))), 'ni un cuadro perdido ni en desorden')
            said = [(now, struct.unpack('!Id', b[2:14])) for now, k, _, b in out if k == 8 and len(b) == 14]
            self.assertAlmostEqual(said[-1][0] - said[-1][1][1], 2000 + much, delta=30)
            order = [n for _, (n, _) in said]
            self.assertEqual(order, sorted(set(order)), 'la voz tampoco se repite ni se desordena')
        # Se corta y vuelve: sigue con su ajuste
        rig.s.order({'labios': {A: 400}})
        rig.run(3)
        rig.cams[A].link.connection_lost(None)
        rig.cam(A)
        out = rig.run(8)
        said = [(now, struct.unpack('!Id', b[2:14])[1]) for now, k, _, b in out if k == 8 and len(b) == 14]
        self.assertAlmostEqual(said[-1][0] - said[-1][1], 2400, delta=30)

    def test_every_little_tap_is_heard_in_the_direct_output(self):
        """Mario, 31 dic: «si lo muevo no veo que se aplique». En la salida directa, 50 ms se perdían en las tolerancias de la voz."""
        rig = self.rig({A: 2000}, ajuste=500)
        s, p, heard, due = rig.s, tq.Program.__new__(tq.Program), [], [rig.now]
        s.inset.virtual = 'memoria'

        def belabox():
            s.out = tq.Local(s)
            s.begin(s.out)
        rig.belabox = belabox
        p.owner, p.frames, p.muted = types.SimpleNamespace(covered=False, delay=65), collections.deque(maxlen=64), False
        p.last, p.missed, p.slips, p.holes = None, 2, 0, 0

        def listen():
            link = s.inset.link
            if link and not hasattr(link, 'before'):
                link.before = link.send
                link.send = lambda kind, slot, at, body: p.receive(at, body, bool(slot)) if kind == b'A' else link.before(kind, slot, at, body)
            while due[0] <= rig.now:
                got = p.pick(due[0] - p.owner.delay)
                if got and got[2][-1:] == b'U':
                    heard.append(due[0] - struct.unpack('!d', got[2][-9:-1])[0])
                due[0] += 64 / 3
        rig.cam(A)
        self.talk(rig, 8, every=listen)
        for much in (550, 600, 650, 600, 550, 500, 450, 1000, 950, 0, -50, -500, -450, 300):
            s.order({'ajuste': much})
            self.talk(rig, 4, every=listen)
            self.assertAlmostEqual(heard[-1], 2000 + much + p.owner.delay, delta=25, msg=str(much))
        self.assertLessEqual(p.holes, 14)

    def test_the_voice_can_go_ahead_of_the_picture(self):
        """Mario, 31 dic: «se ve primero la imagen y el audio después, aún así le bajé al máximo»."""
        rig = self.rig({A: 1000})
        rig.cam(A)
        self.talk(rig, 5)
        for much, waits in ((-300, 700), (-900, 100), (-3000, 60), (200, 1200), (0, 1000)):
            rig.s.order({'ajuste': much})
            start = rig.now
            out = self.talk(rig, 6)
            self.assertAlmostEqual(out[-1][0] - out[-1][1], waits, delta=40)
            self.assertEqual(rig.s.report()['usb']['tope'], -3000)
            self.assertEqual(rig.s.cameras[A].wait, 3060 if much == -3000 else 1000)     # la imagen solo se atrasa si su búfer no alcanza
            shown = [now for now, kind, _, _ in rig.out if kind == 9 and now > start]
            if much > -3000:
                self.assertLess(max(b - a for a, b in zip(shown, shown[1:])), 100 if waits != 1200 else 1100)
            said = [now for now, _ in out[100:]]
            self.assertLess(max(b - a for a, b in zip(said, said[1:])), 60, 'sin huecos')

    def test_unplugged_someone_else_is_heard(self):
        for order, other in (({}, True), ({'solo': True}, False)):
            rig = self.rig({A: 1000}, **order)
            rig.cam(A)
            self.talk(rig, 5)
            rig.s.ear.camera.link = rig.s.ear.found = None
            start = rig.now
            rows = [(now, len(body)) for now, kind, _, body in rig.run(6) if kind == 8]
            last = max(now for now, size in rows if size == 15)
            self.assertAlmostEqual(last - start, 1600, delta=60, msg='se oye hasta lo último que se grabó')
            camera = [now for now, size in rows if size == 14 and now > last]
            self.assertEqual(bool(camera), other)
            if other:
                self.assertLess(camera[0] - last, 1200)
            r = rig.s.report()
            self.assertEqual((r['usb']['estado'], r['usb']['oye'], r['usb']['n']), ('no', False, None))
            rig.s.ear.found = (2, 0, '1-1/6', 'DJI MIC 3 RX')         # lo volviste a conectar
            self.assertGreater(len(self.talk(rig, 5)), 100)
            self.assertTrue(rig.s.report()['usb']['oye'])
            self.assertEqual(rig.closed, 0)

    def test_mute(self):
        for order, other in (({}, False), ({'mudo': True}, True)):
            rig = self.rig({A: 0}, **order)
            rig.cam(A)
            self.talk(rig, 5, self.LOUD)
            self.talk(rig, 6, self.MUTE)
            r = rig.s.report()
            self.assertEqual((r['usb']['estado'], r['usb']['oye'], r['entradas'][0]['oye']), ('mudo', not other, other))
            self.talk(rig, 6, self.LOUD)
            r = rig.s.report()
            self.assertEqual((r['usb']['estado'], r['usb']['oye']), ('va', True))
            self.assertEqual(r['usb']['mic'][1], 1)

    def test_covered_nothing_is_heard(self):
        rig = self.rig({A: 1000})
        rig.cam(A)
        self.talk(rig, 5)
        rig.s.order({'tapado': True})
        self.assertEqual(self.talk(rig, 4), [])
        start = rig.now
        rig.s.order({'tapado': False})
        out = self.talk(rig, 6)
        self.assertGreater(len(out), 50)
        self.assertGreaterEqual(min(taken for _, taken in out), start - 30, 'nada de lo que dijiste tapado')

    def test_only_if_chosen(self):
        rig = self.rig(voz=None)
        rig.cam(A)
        rig.run(3)
        r = rig.s.report()['usb']
        self.assertEqual((r['estado'], r['oye'], r['mic']), ('listo', False, None))
        self.assertFalse(rig.s.ear.wanted())

    def test_measures_how_late_the_picture_is(self):
        rnd = random.Random(5)
        for late, noise in ((0, 0), (-800, 6), (640, 0), (1240, 6), (2500, 6)):
            at, speech = 0, []
            while at < 24000:                 # palabras y pausas
                size, level = rnd.randint(80, 500), rnd.choice((90, 140, 150, 160))
                speech.append((at, level))
                at += size

            def level(t):
                return next((v for s, v in reversed(speech) if s <= t), 90)
            mine = [(1e6 + i * 64 / 3, level(i * 64 / 3) + rnd.uniform(-1, 1) * noise) for i in range(1100)]
            other = [(1e6 + i * 64 / 3, .7 * level(i * 64 / 3 - late) + 30 + rnd.uniform(-1, 1) * noise) for i in range(1100)]
            self.assertAlmostEqual(tq.lag(mine, other), late, delta=45)
        other = [(t, rnd.uniform(90, 160)) for t, _ in other]
        self.assertIsNone(tq.lag(mine, other), 'no oyen lo mismo: no se inventa')
        self.assertIsNone(tq.lag([(t, 90) for t, _ in mine], other))
        self.assertIsNone(tq.lag([], []))
        self.assertIsNone(tq.lag(mine[:100], other[:100]))

    def test_finds_only_microphones(self):
        with tempfile.TemporaryDirectory() as root:
            def plug(card, port, vendor, product, kinds, capture=True):
                home = os.path.join(root, 'devices', 'usb1', port)
                for i, kind in enumerate(kinds):
                    os.makedirs(os.path.join(home, '%s:1.%d' % (port, i)))
                    with open(os.path.join(home, '%s:1.%d' % (port, i), 'bInterfaceClass'), 'w') as f:
                        f.write(kind + '\n')
                for name, text in (('idVendor', vendor), ('product', product), ('devnum', str(card + 3))):
                    with open(os.path.join(home, name), 'w') as f:
                        f.write(text + '\n')
                place = os.path.join(home, port + ':1.0', 'sound', 'card%d' % card)
                os.makedirs(place)
                os.symlink('../../../' + port + ':1.0', os.path.join(place, 'device'))
                os.symlink(place, os.path.join(root, 'class', 'card%d' % card))
                os.makedirs(os.path.join(root, 'class', 'pcmC%dD0%s' % (card, 'c' if capture else 'p')))
            os.makedirs(os.path.join(root, 'class', 'pcmC0D0c'))
            os.makedirs(os.path.join(root, 'class', 'card0'))                     # el sonido de la propia placa
            look = lambda: tq.microphones(os.path.join(root, 'class'))
            self.assertEqual(look(), [])
            plug(1, '1-1', '0d8c', 'USB Audio', ('01', '01'))
            plug(2, '1-2', '2ca3', 'Osmo Pocket 3', ('0e', '01'))                # cámara por USB
            plug(3, '1-3', '1234', 'Bocina', ('01',), capture=False)
            self.assertEqual(look(), [(1, 0, '1-1/4', 'USB Audio')])
            plug(4, '1-4', '2ca3', 'DJI MIC 3\x07 "RX"', ('01', '01', '03'))
            self.assertEqual(look(), [(4, 0, '1-4/7', 'DJI MIC 3   RX'), (1, 0, '1-1/4', 'USB Audio')])
            self.assertEqual(tq.microphones(os.path.join(root, 'nada')), [])

    def test_one_side_is_heard_on_both(self):
        import array
        pcm = lambda *v: array.array('h', v).tobytes()
        self.assertEqual(tq.both(pcm(5, 0, 6, 0)), pcm(5, 5, 6, 6))
        self.assertEqual(tq.both(pcm(0, 5, 0, 6)), pcm(5, 5, 6, 6))
        self.assertEqual(tq.both(pcm(1, 5, 0, 6)), pcm(1, 5, 0, 6))
        self.assertEqual(tq.both(pcm(0, 0, 0, 0)), pcm(0, 0, 0, 0))

    def test_the_process_that_listens(self):
        """Con un proceso de mentiras: arranca, habla, se cae, se pasma, dice por qué no puede. Nada de eso sale de ahí."""
        tq.ms, tq.log = REAL
        self.addCleanup(lambda: setattr(tq, 'ms', REAL[0]))
        talk = "import sys,struct,time\no=sys.stdout.buffer\nfor i in range(%d):\n o.write(struct.pack('>cdH',b'A',time.monotonic()*1000,3)+b'abc');o.flush();time.sleep(.02)\n%s"
        why = "import sys,struct\nb=b'%s'\nsys.stdout.buffer.write(struct.pack('>cdH',b'E',0,len(b))+b)"

        async def go():
            s = tq.Studio()
            s.order({'token': 'k7m2p', 'voz': 'usb', 'ajuste': 0})
            s.ear.camera.blank = tq.ms() - 60000             # estaba mudo cuando lo desconectaste
            real, codes, opened = asyncio.create_subprocess_exec, [], []

            async def fake(*a, **k):
                opened.append(a[-1])
                return await real(sys.executable, '-c', codes.pop(0) if codes else talk % (3000, ''), **k)
            codes += [why % 'ocupado codigo -16', talk % (10, ''), 'import time;time.sleep(60)', why % 'fuera codigo -19', 'raise SystemExit(3)']
            card = [[(1, 0, 'x', 'Rx')]]
            seen = []
            with unittest.mock.patch.object(tq.asyncio, 'create_subprocess_exec', fake), unittest.mock.patch.object(tq.Ear, 'PATIENCE', .5):
                task = asyncio.ensure_future(s.ear.run(lambda: card[0], .1))
                until = time.time() + 15
                while time.time() < until and len(opened) < 6:
                    seen.append(s.ear.condition(tq.ms()))
                    await asyncio.sleep(.02)
                await asyncio.sleep(.5)
                self.assertEqual(s.ear.condition(tq.ms()), 'va')
                self.assertGreater(s.ear.camera.blank or float('inf'), tq.ms() - 5000)
                self.assertEqual(opened, ['plughw:1,0'] * 6)
                self.assertLessEqual({'ocupado', 'va', 'falla'}, set(seen))
                s.order({'voz': None})                       # ya no lo quieres: se suelta
                await asyncio.sleep(.6)
                self.assertIsNotNone(s.ear.child.returncode)
                self.assertEqual((s.ear.condition(tq.ms()), len(opened)), ('listo', 6))
                task.cancel()
        asyncio.run(go())

    def test_remembers_it(self):
        with tempfile.TemporaryDirectory() as folder:
            v = tq.Video(folder)
            self.assertEqual(v.setup()['ajuste'], 500)
            v.ask('tel', {'voz': 'usb', 'ajuste': 720})
            v = tq.Video(folder)
            self.assertEqual((v.setup()['voz'], v.setup()['ajuste']), ('usb', 720))
            for wrong, kept in ((-5, -5), (-99999, -3000), (99999, 3000), ('5', 3000), (True, 3000), (None, 3000)):
                v.ask('tel', {'ajuste': wrong})
                self.assertEqual(v.setup()['ajuste'], kept)
            v.ask('tel', {'aire': 'usb'})
            self.assertIsNone(v.setup()['aire'], 'no es una cámara')
            s = tq.Studio()
            s.order(v.setup())
            self.assertEqual(s.voice, 'usb')


class Whole(unittest.TestCase):
    def test_process(self):
        """El proceso de verdad: el programa principal lo abre, una cámara se conecta por la red y el teléfono ordena."""
        async def body(folder):
            tq.ms, tq.log = real
            video = tq.Video(folder)
            token = video.saved['token']
            told = []
            video.told = lambda: told.append(video.message())
            run = asyncio.ensure_future(video.run())
            self.assertIsNone(video.message())     # mientras abre no se manda a nadie a otro lado

            async def until(ok, seconds=8):
                for _ in range(int(seconds * 20)):
                    if ok():
                        return True
                    await asyncio.sleep(0.05)
            self.assertTrue(await until(lambda: video.state))
            m = video.message()
            self.assertEqual((m['puerto'], m['ruta'], m['llave'], m['kbps']), (1937, 'live/%s-cam' % token, token, 0))
            key = token + '-d0a1b2c'
            video.ask('tql-uno', {'lista': [{'k': key, 'n': 'Pocket\n3', 't': 'dji', 'on': True, 'b': 700, 'ba': True}, {'k': 'otra-cosa', 't': 'dji'}, {'k': token + '-dron', 'n': 'Mini 4 Pro', 't': 'fly', 'b': 99999}]})
            self.assertEqual(video.setup()['buferes'], {key: 700, token + '-dron': 0})
            self.assertEqual(video.setup()['autos'], [key])
            self.assertTrue(await until(lambda: told))
            ready, gone = asyncio.Event(), asyncio.Event()

            async def send(name):
                _, out = await asyncio.get_running_loop().create_connection(lambda: tq.Outgoing(lambda o: ready.set(), lambda o: gone.set(), 'live', name), '127.0.0.1', 1937)
                return out
            await send('xxxxx-dron')
            await asyncio.wait_for(gone.wait(), 3)   # con otra llave no entra
            self.assertFalse(ready.is_set())
            out = await send(key)
            await asyncio.wait_for(ready.wait(), 3)
            out.send(9, 0, AVC)
            out.send(8, 0, AAC)
            for i in range(60):
                out.send(9, i * 33, (b'\x17' if i % 30 == 0 else b'\x27') + b'\1\0\0\0' + bytes(4000))
                await asyncio.sleep(0.033)
            self.assertTrue(await until(lambda: video.state['entradas'] and video.state['entradas'][0]['fps'] > 5))
            e = video.message()['entradas'][0]
            self.assertEqual((e['k'], e['n'], e['t'], e['con'], e['ancho'], e['alto']), (key, 'Pocket 3', 'dji', True, 1920, 1080))
            video.ask('tql-uno', {'aire': key, 'voz': None, 'respaldo': False})
            video.ask('tql-uno', {'aire': 'cualquiera'})
            again = tq.Video(folder)
            self.assertEqual((again.saved['token'], again.saved['respaldo'], len(again.saved['lista'])), (token, False, 2))
            out.close()
            run.cancel()
            await asyncio.gather(run, return_exceptions=True)
            await asyncio.sleep(0.05)
        real = REAL
        with tempfile.TemporaryDirectory() as folder:
            asyncio.run(body(folder))


class Survives(unittest.TestCase):
    """Lo que no es video no corta el video."""
    def test_small_failures(self):
        """Memoria llena, un teléfono que truena y órdenes sin sentido: el proceso de video sigue siendo el mismo."""
        said = []

        async def body(folder):
            tq.ms, tq.log = REAL[0], lambda *a: said.append(' '.join(map(str, a)))
            video, heard = tq.Video(folder), []

            def full():
                raise OSError(28, 'No queda espacio en el dispositivo')

            def told():
                heard.append(1)
                raise TypeError('de prueba')
            video.save, video.told = full, told
            run = asyncio.ensure_future(video.run())
            for _ in range(160):
                await asyncio.sleep(0.05)
                if video.state:
                    break
            key = video.saved['token'] + '-d0a1b2c'
            video.ask('tql-uno', {'lista': [{'k': key, 'n': 'Pocket 3', 't': 'dji'}], 'aire': key, 'recuadro': {'k': key}})
            for bad in (b'basura\n', b'[]\n', b'{"aire": 5}\n', b'{"recuadro": 7}\n', b'{"buferes": 3}\n', b'{"tipos": null}\n'):
                video.input.write(bad)
            await asyncio.sleep(1.5)
            self.assertEqual(video.state['elegida'], key)
            self.assertGreater(len(heard), 1)
            self.assertFalse(video.broken)
            self.assertFalse([x for x in said if 'se cerró' in x], said)
            self.assertTrue([x for x in said if 'No se pudieron guardar' in x])
            run.cancel()
            await asyncio.gather(run, return_exceptions=True)
            await asyncio.sleep(0.05)
        with tempfile.TemporaryDirectory() as folder:
            asyncio.run(body(folder))


    def test_comes_back_at_once(self):
        """Se cae y se abre: un segundo sin cámaras cada vez, no quince, aunque se caiga seguido. Solo espera si se cae nada más abrir."""
        self.assertEqual([tq.Video.rest(n) for n in range(1, 8)], [1, 1, 1, 2, 4, 5, 5])
        waits, opened = [], []

        async def body(folder):
            tq.ms, tq.log = REAL[0], lambda *a: None
            video, sleep, create = tq.Video(folder), asyncio.sleep, asyncio.create_subprocess_exec
            video.WORKED = .3

            async def fast(seconds):
                if seconds >= 1:
                    waits.append(seconds)
                await sleep(min(seconds, .01))

            async def spawn(*a, **k):
                p = await create(sys.executable, '-c', 'import sys; sys.stdin.read()', **k)
                opened.append(1)
                asyncio.get_running_loop().call_later(.4 if len(opened) < 7 else 0, p.kill)
                return p
            with unittest.mock.patch.object(tq.asyncio, 'sleep', fast), unittest.mock.patch.object(tq.asyncio, 'create_subprocess_exec', spawn):
                run = asyncio.ensure_future(video.run())
                for _ in range(200):
                    await sleep(.05)
                    if len(waits) >= 12:
                        break
                run.cancel()
                await asyncio.gather(run, return_exceptions=True)
        with tempfile.TemporaryDirectory() as folder:
            asyncio.run(body(folder))
        self.assertEqual(waits[:6], [1] * 6)       # alcanzó a trabajar cada vez
        self.assertEqual(waits[6:12], [1, 1, 2, 4, 5, 5])


class Resume(unittest.TestCase):
    """Con la imagen quieta no se espera al próximo cuadro completo de la cámara: aquí manda uno cada ocho segundos."""
    def longest(self, r, since):
        """Lo más que estuvo la imagen sin un cuadro distinto. De paso revisa que nunca se vea con manchas."""
        Air.check(self, r, since, gap=3500)
        fresh, seen = [], None
        for t, k, _, b in r.out[since:]:
            if k == 9 and b[1] == 1 and b[5:10] != seen:
                fresh.append(t)
                seen = b[5:10]
        return max(b - a for a, b in zip(fresh, fresh[1:]))

    def rig(self, **order):
        r = Rig(**{'aire': A, 'tipos': {A: 'dji', B: 'dji'}, 'registrada': True, **order})
        for key in (A, B):
            r.cam(key, gop=240)
        r.run(3)
        return r, len(r.out)

    def test_orders_before_the_first_output(self):
        """Cualquier ajuste antes de que BELABOX acepte la señal: el programa no se cae."""
        r = Rig(aire=A, tipos={A: 'dji', B: 'dji'}, registrada=True, buferes={A: 3000, B: 3000})
        r.belabox = lambda: None
        for key in (A, B):
            r.cam(key, gop=240)
        r.run(6)
        for order in ({'buferes': {A: 0, B: 5000}}, {'aire': B}, {'recuadro': {'on': True, 'k': A}}, {'voz': A, 'solo': True}, {'apagadas': [B]}, {'apagadas': []}, {'buferes': {A: 500}}):
            r.s.order(order)
            r.run(1)

    def test_reconnects_with_a_full_buffer(self):
        """Lo guardado de la conexión anterior sigue saliendo mientras entra la nueva, aunque haya que recorrerle la hora."""
        r, _ = self.rig(buferes={A: 3000})
        r.run(3)
        r.cam(A, gop=240)
        self.assertIsNone(r.s.cameras[A].offset)
        r.s.cameras[A].push(500)
        r.run(6)
        self.assertEqual((r.air(), r.closed), (A, 0))

    def test_one_that_breaks_does_not_stop_the_rest(self):
        r, since = self.rig(buferes={A: 500, B: 500})
        real, bad = r.s.play, r.s.cameras[B]

        def play(camera, *a):
            if camera is bad and r.now > 1e6 + 5000:
                raise TypeError('de prueba')
            real(camera, *a)
        r.s.play = play
        r.run(4)
        self.assertEqual((r.air(), bad.link, len(bad.line)), (A, None, 0))
        self.assertLess(self.longest(r, since), 700)

    def test_after_a_stumble(self):
        r, since = self.rig(aire=A)
        r.cams[B].on = False
        r.s.leave(r.cams[B].link)
        r.cams[A].held = True
        r.run(3)
        r.cams[A].held = False
        r.run(1)
        self.assertEqual(r.air(), A)
        self.assertLess(self.longest(r, since), 3100)

    def test_the_other_one_enters_at_once(self):
        r, since = self.rig()
        r.cams[A].held = True
        r.run(2)
        self.assertEqual(r.air(), B)
        self.assertLess(self.longest(r, since), 1700)

    def test_a_shorter_buffer(self):
        for before, after in ((3000, 0), (500, 300)):
            r, since = self.rig(buferes={A: before})
            r.run(3)
            since = len(r.out)
            r.s.order({'buferes': {A: after}})
            r.run(2)
            self.assertLess(self.longest(r, since), 120)
            self.assertLess(r.now - r.s.epoch - r.s.shown, after + 100)

    def test_your_choice_enters_at_once(self):
        for wait in (0, 500):
            r, since = self.rig(buferes={A: wait, B: wait})
            r.run(1)
            r.s.order({'aire': B})
            r.run(0.3)
            self.assertEqual(r.air(), B)
            self.assertLess(self.longest(r, since), 200)


class Auto(unittest.TestCase):
    """Búfer automático: crece cuando el video llega tarde y regresa solo."""
    def stumble(self, r, seconds=0.8):
        r.cams[A].held = True
        r.run(seconds)
        r.cams[A].held = False
        r.run(3)

    def rig(self, auto=True, wait=300):
        r = Rig(aire=A, tipos={A: 'dji'}, registrada=True, buferes={A: wait}, autos=[A] if auto else [])
        r.cam(A)
        r.run(5)
        return r, r.s.cameras[A]

    def lost(self, r, since):
        """Cuadros que no salieron, o que salieron cuando ya se había visto la imagen quieta."""
        seen = [struct.unpack('!I', b[5:9])[0] for _, k, _, b in r.out[since:] if k == 9 and b[1] == 1 and len(b) > 300]
        return sum(b - a - 1 for a, b in zip(seen, seen[1:]) if b > a)

    def test_grows_only_when_asked(self):
        r, camera = self.rig(auto=False)
        self.stumble(r)
        self.assertEqual((camera.wait, camera.extra), (300, 0))
        r, camera = self.rig()
        self.assertEqual(camera.extra, 0)
        self.stumble(r)
        self.assertTrue(500 <= camera.wait + camera.extra - 300 <= 900, camera.extra)
        self.assertEqual(r.s.report()['entradas'][0]['espera'], round(camera.wait + camera.extra))
        # El siguiente tirón igual ya no se nota.
        since, grown = len(r.out), camera.extra
        self.stumble(r)
        out = [(t, ts) for t, k, ts, b in r.out[since:] if k == 9 and b[1] == 1]
        self.assertLess(max(b[0] - a[0] for a, b in zip(out, out[1:])), 100)
        self.assertLess(max(b[1] - a[1] for a, b in zip(out, out[1:])), 50)
        self.assertEqual((camera.extra, self.lost(r, since), r.closed), (grown, 0, 0))

    def test_late_burst_stays_visible_and_the_last_step_returns(self):
        for base in (0, 100, 300):
            r, c = self.rig(wait=base)
            self.assertEqual(c.extra, 0)  # 10 ms de variación normal a 30 fps
            self.stumble(r, .83)
            self.assertGreater(c.extra, 0)
            self.assertGreater(c.tardy(), 750 - base)  # crecer después no borra el retraso
            r.run(12)
            self.assertEqual(c.tardy(), 0)
            for _ in range(5):
                r.now += tq.Studio.CALM + 1
                r.s.relax(c, r.now)
            self.assertEqual((c.extra, c.wait), (0, base))

    def test_new_keyframe_has_the_full_effective_wait(self):
        r, c = self.rig(wait=500)
        c.since, c.extra, c.video, c.keyframe = r.now - 15000, 1800, 0, r.now - 2200
        self.assertTrue(c.starting(r.now))
        self.assertFalse(c.starting(r.now + 2000))

    def test_never_past_the_limit(self):
        for wait in (300, 4500, 5000):
            r, camera = self.rig(wait=wait)
            for _ in range(5):
                self.stumble(r, 6)
            self.assertLessEqual(camera.extra, tq.Studio.EXTRA)
            self.assertLessEqual(camera.wait + camera.extra, tq.Studio.WAIT)
            self.assertEqual(r.closed, 0)

    def test_comes_back_by_itself(self):
        r, camera = self.rig()
        self.stumble(r)
        grown = camera.extra
        r.run(120)
        self.assertEqual(camera.extra, grown)
        since = len(r.out)
        r.run(900)
        self.assertEqual((camera.extra, r.closed), (0, 0))
        out = [ts for _, k, ts, b in r.out[since:] if k == 9 and b[1] == 1]
        self.assertGreaterEqual(min(b - a for a, b in zip(out, out[1:])), 0)
        self.assertLess(max(b - a for a, b in zip(out, out[1:])), 100)

    def test_turning_it_off_leaves_what_you_chose(self):
        r, camera = self.rig()
        self.stumble(r)
        r.s.order({'autos': []})
        r.run(3)
        self.assertEqual((camera.wait, camera.extra), (300, 0))
        r.s.order({'buferes': {A: 1000}, 'autos': [A]})
        self.stumble(r)
        self.assertEqual((camera.wait, r.closed), (1000, 0))


class Recovery(unittest.TestCase):
    def test_ack_on_incomplete_message_and_scan_protection(self):
        r = Rig()
        link = r.cam(A).link
        link.transport.get_extra_info = lambda name: ('10.0.0.1', 1935) if name == 'sockname' else None
        link.step, link.chunks.size = 2, 4096
        data = tq.packet(6, 9, 1, b'\x17\x01' + bytes(150000))
        for n in (311, 4108):
            link.data_received(data[link.got:n])
            r.s.health(r.now)
            r.s.health(r.now)
        link.data_received(data[4108:])
        messages = tq.Chunks().feed(bytes(link.transport.sent))
        self.assertEqual([(k, struct.unpack('!I', body)[0]) for k, _, body in messages],
                         [(3, 311), (3, 4108), (3, len(data))])
        r.now += 5306
        self.assertEqual(r.s.busy(), {'10.0.0.1'})
        link.connection_lost(None)
        self.assertFalse(r.s.busy())

    def test_initial_half_second_in_one_read_keeps_its_rhythm(self):
        for wait in (0, 2000):
            with self.subTest(wait=wait):
                r = Rig(aire=A, buferes={A: wait})
                r.s.inset.virtual = 'memoria'
                a = r.cam(A)
                feed, frames = r.s.inset.feed, []

                def video(c, at, body, key, kind=b'V'):
                    if kind == b'V':  # el mezclador también pide su cuadro de arranque
                        frames.append(r.now)
                    feed(c, at, body, key, kind)

                r.s.inset.feed = video
                a.held = True
                r.run(.50)
                a.held = False
                r.run(8)
                self.assertGreater(len(frames), 170)
                self.assertGreaterEqual(min(y - x for x, y in zip(frames, frames[1:])), 10)
                self.assertGreater(frames[14] - frames[0], 340)
                self.assertEqual(r.s.cameras[A].skipped, 0)
                self.assertAlmostEqual(r.now - a.t0 - (len(frames) - 1) * 100 / 3, wait, delta=55)

    def test_late_bursts_rejoin_at_a_keyframe_without_flooding_the_mixer(self):
        for stall in (1.5, 2.884, 5.306, 10):
            with self.subTest(stall=stall):
                r = Rig(aire=A, buferes={A: 2000})
                r.s.inset.virtual = 'memoria'
                a = r.cam(A)
                r.run(9)
                cam = r.s.cameras[A]
                feed, frames, sounds, sound = r.s.inset.feed, [], [], r.s.sound

                def video(c, at, body, key):
                    frames.append((r.now, int.from_bytes(body[5:9], 'big'), key))
                    feed(c, at, body, key)

                def audio(c, at, body, own):
                    sounds.append((r.now, own[0]))
                    sound(c, at, body, own)

                r.s.inset.feed, r.s.sound = video, audio
                r.run(1)
                a.held = True
                r.run(stall)
                a.held = False
                r.run(7)
                self.assertEqual((r.air(), r.closed, len(r.mixers)), (A, 0, 1))
                self.assertEqual(cam.queued, sum(len(body) for _, _, body, _ in cam.line))
                self.assertEqual(cam.wait + cam.extra, 2000)
                self.assertEqual(cam.skipped > 0, stall > 2)
                self.assertEqual(cam.skipped, frames[-1][1] - frames[0][1] + 1 - len(frames))
                for (start, i, _), (end, j, key) in zip(frames, frames[1:]):
                    self.assertGreater(j, i)
                    self.assertTrue(j == i + 1 or key)
                    self.assertGreater(end, start)
                    if stall < 2:
                        self.assertLessEqual(end - start, 50)
                self.assertLessEqual(max(collections.Counter(t for t, _ in sounds).values()), 2)
                self.assertTrue(all(y > x for (_, x), (_, y) in zip(sounds, sounds[1:])))
                self.assertAlmostEqual(frames[-1][1] * 100 / 3, r.now - a.t0 - 2000, delta=50)
                self.assertAlmostEqual(sounds[-1][1], r.now - a.t0 - 2000, delta=50)

    def test_never_crosses_missing_key_header_clock_or_reconnection(self):
        for barrier in ('future', 'header', 'session', 'clock', 'delta'):
            with self.subTest(barrier=barrier):
                c = tq.Camera(A, 'dji')
                c.enqueue(0, 9, b'\x27', (0, c.base, 0))
                if barrier == 'header':
                    c.enqueue(5, 9, AVC, None)
                if barrier == 'session':
                    c.reconnect()
                if barrier == 'clock':
                    c.base = [10]
                c.enqueue(500, 9, b'\x27' if barrier == 'delta' else b'\x17', (500, c.base, 500))
                c.recover(499 if barrier == 'future' else 600)
                self.assertEqual((c.skipped, c.line[0][0]), (0, 0))

    def test_late_audio_before_the_new_key_is_not_replayed(self):
        r = Rig(aire=A)
        r.s.inset.virtual = 'memoria'
        a = r.cam(A)
        r.run(5)
        a.held = True
        r.run(3.41)
        a.held = False
        r.run(.1)
        c = r.s.cameras[A]
        self.assertGreater(c.skipped, 0)
        before = list(c.line)
        r.put(a, 8, c.resume[0] - 10, b'\xaf\x01abc')
        self.assertEqual(list(c.line), before)


class Stability(unittest.TestCase):
    def test_backup_uses_buffered_motion_before_the_freeze(self):
        for pip in (False, True):
            r = Rig(aire=A, buferes={A: 2000, B: 4000}, recuadro={'on': pip, 'k': B})
            r.s.inset.virtual = 'memoria'
            a, b = r.cam(A), r.cam(B)
            r.run(9)
            self.assertEqual(r.air(), A)
            # Las dos callan a la vez. El recuadro aún tiene casi dos segundos
            # de imágenes cuando la principal agota su reserva.
            a.held = b.held = True
            r.run(2.5)
            self.assertEqual(r.air(), A)
            r.run(.5)
            self.assertEqual(r.air(), B)
            r.run(.25)
            a.held = b.held = False
            r.run(4.5)
            self.assertEqual(r.air(), B)
            r.run(2)
            self.assertEqual((r.air(), r.closed, len(r.mixers)), (A, 0, 1))

    def test_early_backup_respects_manual_settings_and_checks_the_other_camera(self):
        for case in ('both', 'disabled', 'longer', 'short', 'one frame'):
            r = Rig(aire=A, respaldo=case != 'disabled')
            r.s.inset.virtual = 'memoria'
            a, b = r.cam(A), r.cam(B)
            r.run(6)
            if case == 'longer':
                r.s.order({'buferes': {A: 2000}})
            else:
                a.held = True
                b.held = case in ('both', 'one frame')
            r.run(.45)
            if case == 'short':
                a.held = False
            if case == 'one frame':
                b.held = False
                r.run(.05)
                b.held = True
            for _ in range(9):
                r.run(.1)
                self.assertEqual(r.air(), A, case)

    def test_slow_backup_still_works_after_the_normal_deadline(self):
        r = Rig(aire=A)
        r.s.inset.virtual = 'memoria'
        a, b = r.cam(A), r.cam(B, audio=False)
        r.run(5)
        a.held, b.on = True, False
        for i in range(10):     # cuatro cuadros por segundo
            body = b'\x17\1\0\0\0' + struct.pack('!IBd', b.n + i, b.id, r.now)
            r.put(b, 9, 5000 + 250 * i, body)
            r.run(.25)
            if i < 5:
                self.assertEqual(r.air(), A)
        self.assertEqual(r.air(), B)

    def test_counters_survive_switching_off_and_reconnecting(self):
        r = Rig(aire=A, tipos={A: 'dji', B: 'dji'})
        a = r.cam(A)
        r.cam(B)
        r.run(3)
        def entry():
            return next(e for e in r.s.report()['entradas'] if e['k'] == A)
        self.assertEqual(entry()['cortes'], 0)
        r.s.order({'apagadas': [A]})
        r.s.leave(a.link)
        self.assertNotIn(A, r.s.cameras)
        self.assertEqual((entry()['cortes'], entry()['ok'], entry()['con']), (1, False, False))
        r.s.order({'apagadas': []})
        a = r.cam(A)
        r.run(1)
        self.assertEqual((entry()['cortes'], entry()['ok']), (1, True))
        a.on = False
        r.s.leave(a.link)
        r.run(62)
        self.assertNotIn(A, r.s.cameras)
        self.assertEqual(entry()['cortes'], 2)
        r.s.order({'tipos': {B: 'dji'}})
        self.assertNotIn(A, r.s.past)
        self.assertEqual([e['k'] for e in r.s.report()['entradas']], [B])

    def test_third_camera_does_not_consume_manual_choice(self):
        r = Rig(aire=A)
        r.cam(A)
        r.cam(B)
        r.cam(DRON, audio=False)
        r.run(1.4)
        r.s.order({'aire': DRON})
        r.run(1)
        self.assertEqual(r.air(), DRON)
        self.assertFalse(r.s.picked)
        self.assertEqual(r.closed, 0)

    def test_close_only_source_and_block_republication(self):
        for key in (A, DRON):
            r = Rig(aire=key, buferes={key: 1000}, tipos={key: 'fly' if key == DRON else 'dji'})
            c = r.cam(key)
            r.run(4)
            self.assertEqual(r.air(), key)
            r.s.order({'apagadas': [key]})
            self.assertTrue(c.link.transport.closed)
            self.assertIsNone(c.link.camera)
            self.assertFalse(r.s.known(key))
            self.assertFalse(r.s.known(T + 'otra'))
            self.assertEqual(r.run(30), [])
            self.assertIsNone(r.air())
            r.s.order({'apagadas': []})
            self.assertTrue(r.s.known(key))
            r.s.order({'tipos': {}})
            self.assertFalse(r.s.known(key))

    def test_spare_disabled_stays_off_after_twenty_seconds(self):
        r = Rig(aire=A, respaldo=False)
        a = r.cam(A)
        r.cam(B)
        r.run(5)
        a.on = False
        r.s.leave(a.link)
        r.run(21)
        self.assertEqual((r.closed, r.air()), (1, None))
        self.assertFalse(r.run(45))
        r.s.order({'aire': B})
        r.run(2)
        self.assertEqual(r.air(), B)

    def three(self, order=(A, B, DRON), first=(DRON, B, A), **kw):
        """La lista del teléfono va en un orden y las cámaras se conectan en otro."""
        r = Rig(aire=A, tipos={k: 'fly' if k == DRON else 'dji' for k in order}, registrada=True, **kw)
        for k in first:
            r.cam(k, audio=k != DRON)
        r.run(4)
        self.assertEqual(r.air(), A)
        return r

    def test_the_next_one_follows_the_phone_list(self):
        for order, off, expected in (((A, B, DRON), [A], B), ((A, DRON, B), [A], DRON), ((B, DRON, A), [A], B), ((A, B, DRON), [A, B], DRON)):
            r = self.three(order)
            r.s.order({'apagadas': off})
            r.run(2)
            self.assertEqual((r.air(), r.s.chosen, r.closed), (expected, expected, 0))
        r = self.three()                       # si se corta sola, la de respaldo es la misma que anuncia la app
        r.cams[A].on = False
        r.s.leave(r.cams[A].link)
        r.run(4)
        self.assertEqual((r.air(), r.s.chosen), (B, A))

    def test_the_phone_says_which_one_comes_in(self):
        r = self.three()
        r.s.order({'apagadas': [A], 'aire': DRON})
        r.run(2)
        self.assertEqual((r.air(), r.s.chosen, r.closed), (DRON, DRON, 0))

    def test_turning_off_with_spare_disabled_brings_nobody(self):
        r = self.three(respaldo=False)
        r.s.order({'apagadas': [A]})
        self.assertEqual(r.closed, 1)          # tu pantalla de espera entra de una vez, no la última imagen
        self.assertFalse(r.run(30))
        self.assertIsNone(r.air())
        self.assertFalse(any(e['oye'] for e in r.s.report()['entradas']))
        kept = r.s.report()['elegida']
        again = tq.Studio()                    # y tampoco entra otra si se reinicia el proceso de video
        again.order({'token': T[:-1], 'registrada': True, 'tipos': {A: 'dji', B: 'dji'}, 'apagadas': [A], 'aire': kept, 'respaldo': False})
        self.assertEqual(again.chosen, A)
        r.s.order({'aire': B})
        r.run(2)
        self.assertEqual(r.air(), B)

    def test_fixed_microphone_that_fails(self):
        heard = lambda r: [e['k'] for e in r.s.report()['entradas'] if e['oye']]
        for only, expected in ((False, [A]), (True, [])):
            r = self.three(voz=B, solo=only)
            self.assertEqual(heard(r), [B])
            r.cams[B].audio = False            # sigue mandando video, ya no sonido
            start = len(r.out)
            r.run(4)
            self.assertEqual((heard(r), r.air(), r.s.report()['solo']), (expected, A, only))
            self.assertGreater(sum(k == 8 for _, k, _, _ in r.out[start:]), 100)   # nunca se queda sin pista de sonido
            r.cams[B].audio = True
            r.run(2)
            self.assertEqual((heard(r), r.closed), ([B], 0))   # y regresa solo al que elegiste
            r.s.order({'apagadas': [B]})
            r.run(2)
            self.assertEqual(heard(r), expected)

    def test_with_nobody_else_on_the_next_to_arrive_goes_on_air(self):
        r = Rig(aire=A, respaldo=False, tipos={A: 'dji', B: 'dji'}, registrada=True, apagadas=[B])
        r.cam(A)
        r.run(4)
        r.s.order({'apagadas': [A, B]})
        self.assertEqual((r.closed, r.s.chosen), (1, None))
        r.s.order({'apagadas': [A]})
        r.cam(B)
        r.run(4)
        self.assertEqual(r.air(), B)

    def test_asking_for_one_that_is_gone_does_not_cut_the_good_one(self):
        for before in (True, False):           # se fue antes de que la pidieras, o justo después
            r = self.three(respaldo=False)
            start = len(r.out)
            if not before:
                r.s.order({'aire': B})
            r.cams[B].on = False
            r.s.leave(r.cams[B].link)
            if before:
                r.run(2)
                r.s.order({'aire': B})
            r.run(15)
            r.s.leave(r.cams[A].link)          # y la buena se reconecta mientras tanto: tiene que volver a verse
            r.cam(A)
            r.run(30)
            self.assertEqual((r.air(), r.closed), (A, 0))
            Air.check(self, r, start, gap=1200)
            r.cam(B)
            r.run(3)
            self.assertEqual(r.air(), B)

    def test_reconnect_preserves_queue_and_starts_at_keyframe(self):
        r = Rig(aire=A, buferes={A: 5000})
        a = r.cam(A)
        r.run(9)
        q = r.s.cameras[A]
        self.assertGreater(q.queued, 0)
        old = q.queued
        r.s.leave(a.link)
        r.cam(A)
        self.assertGreaterEqual(q.queued, old)
        start = len(r.out)
        r.run(8)
        self.assertEqual(r.closed, 0)
        Air.check(self, r, start, gap=100)
        self.assertEqual(q.queued, sum(len(b) for _, _, b, _ in q.line))

    def test_max_pending_and_abort(self):
        c = tq.Chunks()
        c.MOST = 256
        part = tq.packet(6, 9, 1, bytes(200), size=128)[:140]
        c.feed(part)
        self.assertEqual(c.pending, 200)
        with self.assertRaises(ValueError):
            c.feed(tq.packet(7, 9, 1, bytes(100)))
        c = tq.Chunks()
        c.feed(part + tq.packet(2, 2, 0, struct.pack('!I', 6)))
        self.assertEqual(c.pending, 0)

    def test_queue_limit_only_affects_one_camera(self):
        r = Rig(buferes={A: 2000})
        a = r.cam(A)
        b = r.cam(B)
        r.s.QUEUE_LIMIT = 10000
        r.run(2)
        self.assertTrue(a.link.transport.closed)
        self.assertFalse(b.link.transport.closed)
        self.assertEqual(r.air(), B)

    def test_enhanced_avc(self):
        r = Rig()
        l = tq.Incoming(r.s)
        l.connection_made(Pipe())
        r.s.publish(l, A)
        l.take(9, 0, b'\x90avc1' + AVC[5:])
        l.take(9, 0, b'\x93avc1data')
        self.assertEqual(l.camera.avc, AVC)
        self.assertEqual(l.camera.still, b'\x17\1\0\0\0data')
        l.take(9, 1, b'\x91avc1\0\0\2test')
        self.assertEqual(l.camera.still, b'\x17\1\0\0\2test')
        self.assertTrue(l.camera.alive(r.now))

    def test_drops_video_without_any_picture(self):
        r = Rig(aire=A)
        a = r.cam(A).link
        r.run(3)
        arrived, sent = a.camera.received, len(r.out)
        for body in (b'\x17\1\0\0\0', b'\x27\1\0\0\0\0\0\0'):
            r.s.take(a.camera, 9, 99999, body)
        self.assertEqual((a.camera.received, len(r.out)), (arrived, sent))      # ni cuenta como imagen ni llega a BELABOX
        r.run(2)
        self.assertEqual((r.air(), r.closed), (A, 0))

    def test_failed_listener_never_offers_1935(self):
        with tempfile.TemporaryDirectory() as folder:
            server = tq.Server(folder)
            server.video = tq.Video(folder)
            server.cameras = {'redes': [], 'puerto': 1935, 'ruta': 'publish/live'}
            server.video.broken = True
            m = server.about_cameras()
            self.assertEqual((m['puerto'], m['salida']), (1937, 'averia'))
            self.assertTrue(m['llave'])
            self.assertIsNone(server.report()['entradaVideo'])

    def test_watchdog_restarts_silent_process(self):
        from unittest.mock import patch
        async def check(folder):
            v = tq.Video(folder)
            v.HEARTBEAT = .03
            stopped = asyncio.Event()
            class Child:
                returncode = None
                stdin = Pipe()
                stdout = asyncio.StreamReader()
                def kill(self):
                    self.returncode = -9
                    stopped.set()
                async def wait(self):
                    return self.returncode
            children = []
            async def spawn(*args, **kwargs):
                children.append(Child())
                return children[-1]
            with patch.object(asyncio, 'create_subprocess_exec', spawn):
                t = asyncio.create_task(v.run())
                try:
                    await asyncio.wait_for(stopped.wait(), 1)
                    self.assertEqual(v.message()['salida'], 'averia')
                    await asyncio.sleep(1.1)
                    self.assertGreaterEqual(len(children), 2)
                finally:
                    t.cancel()
                    await asyncio.gather(t, return_exceptions=True)
        with tempfile.TemporaryDirectory() as folder:
            asyncio.run(check(folder))

    def test_watchdog_does_not_confuse_logs_or_stale_data_with_a_report(self):
        async def check(folder):
            v = tq.Video(folder)
            v.HEARTBEAT = .06
            stopped = asyncio.Event()
            child = types.SimpleNamespace(returncode=None, stdin=Pipe(), stdout=asyncio.StreamReader(),
                                          kill=stopped.set, wait=unittest.mock.AsyncMock())
            notes = []
            v.heard = notes.append
            old = dict(tq.Studio().report(), muestra=int(tq.ms()) - 10000)
            async def chatter():
                while True:
                    child.stdout.feed_data(b'{"suceso":"hola"}\n' + json.dumps(old).encode() + b'\n{}\n')
                    await asyncio.sleep(.005)
            with unittest.mock.patch.object(asyncio, 'create_subprocess_exec', return_value=child):
                tasks = [asyncio.create_task(v.run()), asyncio.create_task(chatter())]
                try:
                    await asyncio.wait_for(stopped.wait(), 0.6)
                    self.assertTrue(notes)
                    self.assertIsNone(v.state)
                    self.assertEqual(v.message()['puerto'], 1937)
                finally:
                    for task in tasks:
                        task.cancel()
                    await asyncio.gather(*tasks, return_exceptions=True)
        with tempfile.TemporaryDirectory() as folder:
            asyncio.run(check(folder))


if __name__ == '__main__':
    unittest.main()
