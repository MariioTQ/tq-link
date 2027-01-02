"""Un directo de muchas horas, en un momento: cámaras, recuadro, receptor, cámaras por cable, tapar y cortes de WiFi, con reloj simulado.
Mide lo que crece (memoria), lo que se atrasa (la voz contra la imagen) y cuánto procesador pide cada minuto de directo.

    python3 -B pruebas/horas.py                 todas las combinaciones, una hora de cada una
    python3 -B pruebas/horas.py 6               seis horas de cada una
    TQ_VIEJO=otra/carpeta python3 -B …          lo mismo con otra versión, para comparar"""
import gc
import os
import random
import struct
import sys
import time

HERE = os.environ.get('TQ_VIEJO') or os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from test_video import A, B, DRON, Rig, T, tq                      # noqa: E402

USB, USB2, HDMI = T + 'cable-usb', T + 'cable-usb2', T + 'cable-hdmi'
KINDS = {A: 'dji', B: 'dji', DRON: 'rtmp', USB: 'usb', USB2: 'usb2', HDMI: 'hdmi'}
CASES = (('una cámara', [A], False, False), ('dos cámaras', [A, B], False, False), ('tres cámaras', [A, B, DRON], False, False),
         ('dos y recuadro', [A, B], True, False), ('tres y recuadro', [A, B, DRON], True, False),
         ('tres, dos por USB, HDMI, recuadro y receptor', [A, B, DRON, USB, USB2, HDMI], True, True))


# Lo que manda cada una de verdad, en Mbps. Por USB una DJI manda unos 40: el registro de Mario del 2 de enero de 2027.
RATES = {A: 6, B: 6, DRON: 6, USB: 42, USB2: 42, HDMI: 10}


class Long:
    def __init__(self, keys, inset, receiver, buffer=500, rates=None):
        self.keys, self.dice = keys, random.Random(7)
        self.rig = r = Rig(aire=A, tipos={k: KINDS[k] for k in keys}, registrada=True, buferes={k: buffer for k in keys}, autos=[k for k in keys if k in (A, B)],
                           iguales=[k for k in keys if k in (USB, USB2, HDMI)], voz='usb' if receiver else None, ajuste=500, recuadro={'on': inset, 'k': B})
        for k in keys:
            r.cam(k, speed=1 + self.dice.choice((-3e-5, 2e-5, 5e-5)), mbps=(rates or {}).get(k, 0))      # los relojes de verdad nunca van iguales
        if receiver:
            ear = r.s.ear
            ear.found = (1, 0, 'x', 'DJI MIC')
            ear.camera.link = tq.Wire(ear)
            ear.camera.since = r.now
            r.s.take(ear.camera, 8, 0, b'\xaf\0' + tq.LISTENS)
            n, plain, began = [0], r.step, r.now

            def step():
                plain()
                while n[0] * 64 / 3 <= (r.now - began) * 1.00004:
                    ear.heard = r.now
                    r.s.take(ear.camera, 8, int(n[0] * 64 / 3), b'\xaf\x01' + struct.pack('!Id', n[0], r.now))
                    n[0] += 1
            r.step = step

    def trouble(self):
        """Cada rato, algo de lo que pasa en la calle."""
        r, d = self.rig, self.dice
        what, key = d.random(), d.choice(self.keys)
        c = r.cams[key]
        if what < .5:
            c.held = True
            r.run(d.uniform(.2, 1.5))
            c.held = False
        elif what < .7:
            c.on = False
            r.s.leave(c.link)
            r.run(d.uniform(1, 12))
            r.cam(key)
        elif what < .8:
            r.s.order({'tapado': True})
            r.run(d.uniform(2, 20))
            r.s.order({'tapado': False})
        elif what < .9:
            r.s.order({'aire': key})
        else:
            r.s.report()
        r.s.order({'aire': A})

    def voice(self):
        """Cuánto se separa la voz de la imagen en los últimos segundos, en ms. El búfer de cada una ya se descuenta."""
        r, s = self.rig, self.rig.s
        r.out.clear()
        r.run(6)
        last = lambda kind, at, size: [(ts, now - struct.unpack('!d', b[at:at + 8])[0]) for now, k, ts, b in r.out if k == kind and b[1] == 1 and len(b) >= size]
        video = [x for x in last(9, 10, 18)]
        audio = [x for x in last(8, 6, 14)]
        if not video or not audio:
            return None
        here = lambda rows: rows[-1][0] - (r.now - s.epoch)
        return here(audio) - here(video)


def room():
    """Memoria del programa, en MB."""
    with open('/proc/self/statm') as f:
        return int(f.read().split()[1]) * os.sysconf('SC_PAGE_SIZE') / 1e6


def run(name, keys, inset, receiver, hours):
    work = Long(keys, inset, receiver)
    r, s = work.rig, work.rig.s
    r.run(30)
    first = work.voice()
    sizes, spent = [], 0.0
    parts = max(6, int(hours * 6))
    for part in range(parts):
        began = time.process_time()
        for _ in range(3):
            r.run(hours * 3600 / parts / 3 - 12)
            r.out.clear()
            work.trouble()
            r.out.clear()
        spent += time.process_time() - began
        r.mixers[:] = r.mixers[-1:]
        gc.collect()
        sizes.append(room())
    r.run(90)
    last = work.voice()
    half = len(sizes) // 2
    grown = sum(sizes[half:]) / (len(sizes) - half) - sum(sizes[1:half + 1]) / half
    print('%-46s %g h · memoria %5.1f → %5.1f MB (crece %+.2f) · voz %s → %s ms · salida cortada %d veces · %.1f s de procesador por hora' % (
        name, hours, sizes[1], sizes[-1], grown, *(None if x is None else round(x) for x in (first, last)), r.closed, spent / hours), flush=True)
    return grown < 3 and (first is None or last is None or abs(last - first) < 60)


if __name__ == '__main__':
    hours = float(sys.argv[1]) if len(sys.argv) > 1 else 1
    only = sys.argv[2:]
    good = [run(*case, hours) for i, case in enumerate(CASES) if not only or str(i) in only]
    sys.exit(not all(good))
