"""Pruebas de las cámaras por cable (USB y HDMI). La de punta a punta usa GStreamer de verdad, con una cámara de mentiras."""
import asyncio
import json
import math
import os
import random
import socket
import subprocess
import sys
import tempfile
import time
import types
import unittest
import unittest.mock

import test_video
from test_video import A, REAL, Rig, T, tq

USB, HDMI = T + 'cable-usb', T + 'cable-hdmi'
KINDS = {A: 'dji', USB: 'usb', HDMI: 'hdmi'}


def board(root):
    """Una /sys de mentiras. Regresa con qué conectarle cosas."""
    def put(path, text=''):
        path = os.path.join(root, path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, 'w') as f:
            f.write(text + '\n')

    def usb(port, vendor, product, kinds, card=None, driver='uvcvideo'):
        home = 'bus/usb/devices/' + port
        put(home + '/idVendor', vendor)
        put(home + '/product', product)
        for i, kind in enumerate(kinds):
            part = '%s/%s:1.%d' % (home, port, i)
            put(part + '/bInterfaceClass', kind)
            os.makedirs(os.path.join(root, 'drivers', driver), exist_ok=True)
            os.symlink(os.path.join(root, 'drivers', driver), os.path.join(root, part, 'driver'))
        if card is not None:
            os.makedirs(os.path.join(root, 'class/sound/pcmC%dD0c' % card))
            os.makedirs(os.path.join(root, 'class/sound/card%d' % card))
            os.symlink(os.path.join(root, home, port + ':1.0'), os.path.join(root, 'class/sound/card%d/device' % card))
    return put, usb


class Plugs(unittest.TestCase):
    def test_what_is_plugged(self):
        with tempfile.TemporaryDirectory() as root:
            put, usb = board(root)
            look = lambda: {k: v[:2] for k, v in tq.plugged(root).items()}
            self.assertEqual(look(), {'usb': ('no', None), 'hdmi': ('no', None)})
            usb('1-1', '2ca3', 'DJI MIC 3 RX', ('01', '01', '03'), 1)          # un micrófono no es una cámara
            usb('1-2', '0bda', 'Adaptador WiFi', ('ff',))
            self.assertEqual(look()['usb'], ('no', None))
            usb('1-3', '2ca3', 'Osmo Action 4', ('08',))                       # conectada, pero para copiar archivos
            self.assertEqual(look()['usb'], ('modo', 'Osmo Action 4'))
            usb('1-4', '2ca3', 'OsmoPocket3', ('0e', '0e', '01'), 5)
            self.assertEqual(tq.plugged(root)['usb'], ('listo', 'OsmoPocket3', '1-4'))
            put('class/video4linux/video0/name', 'stream_hdmirx')
            self.assertEqual(look()['hdmi'], ('listo', 'Cámara HDMI'))
            os.makedirs(os.path.join(root, 'class/sound/pcmC2D0c'))
            put('class/sound/card2/id', 'rockchiphdmiin')
            sound = os.path.join(root, 'class/sound')
            self.assertEqual(tq.its_sound('usb', '1-4', sound), 'plughw:5,0')
            self.assertEqual(tq.its_sound('hdmi', 'video0', sound), 'plughw:2,0')
            self.assertIsNone(tq.its_sound('usb', '1-3', sound))
            self.assertFalse(tq.held('1-4', root))
            usb('1-5', '1234', 'Capturadora', ('0e',), driver='usbfs')
            self.assertTrue(tq.held('1-5', root))
            self.assertEqual(look()['usb'][0], 'dos')                          # no se sabría cuál abrir


class Pair(unittest.TestCase):
    """Con reloj simulado: que la de cable vaya a la par de la inalámbrica."""
    def setUp(self):
        self.addCleanup(lambda: (setattr(tq, 'ms', REAL[0]), setattr(tq, 'log', REAL[1])))

    def rig(self, equal=True, wifi=1000, **more):
        rig = Rig(tipos=KINDS, registrada=True, apagadas=[HDMI], buferes={A: wifi, USB: 200, HDMI: 200}, iguales=[USB] if equal else [], aire=A, **more)
        return rig, rig.s.cables[0]

    def test_waits_as_much_as_the_other(self):
        rig, cable = self.rig()
        rig.cam(A), rig.cam(USB)
        rig.run(4)
        usb = rig.s.cameras[USB]
        self.assertEqual((usb.kind, usb.wait), ('usb', 1500))
        cable.lags[A] = 840                                                    # lo que se midió comparando los micrófonos
        rig.run(1)
        self.assertEqual(usb.wait, 1840)
        row = next(x for x in rig.s.report()['cables'] if x['f'] == 'usb')
        self.assertEqual((row['estado'], row['con'], row['medido'], row['espera']), ('va', A, 840, 1840))
        rig.s.order({'buferes': {A: 2000, USB: 200, HDMI: 200}})               # le subiste el búfer a la inalámbrica: la sigue
        rig.run(1)
        self.assertEqual(usb.wait, 2840)
        rig.cams[A].on = False                                                 # se fue: nada de brincos
        rig.cams[A].link.connection_lost(None)
        rig.run(3)
        self.assertEqual(usb.wait, 2840)

    def test_never_past_the_limit(self):
        rig, _ = self.rig(wifi=5000)
        rig.cam(A), rig.cam(USB)
        rig.run(8)
        self.assertEqual(rig.s.cameras[USB].wait, tq.Studio.WAIT)

    def test_by_hand_and_alone(self):
        rig, cable = self.rig(equal=False)
        rig.cam(A), rig.cam(USB)
        rig.run(4)
        self.assertEqual(rig.s.cameras[USB].wait, 200)
        rig.s.order({'buferes': {A: 1000, USB: 700}, 'iguales': []})
        rig.run(1)
        self.assertEqual(rig.s.cameras[USB].wait, 700)
        rig.s.order({'buferes': {A: 1000, USB: 700}, 'iguales': [USB]})
        rig.run(1)
        self.assertEqual(rig.s.cameras[USB].wait, 1500)
        rig, _ = self.rig()
        rig.cam(USB)
        rig.run(4)
        self.assertEqual(rig.s.cameras[USB].wait, 200)                         # sola no espera a nadie

    def test_goes_on_air_and_covers_for_the_other(self):
        rig, _ = self.rig()
        rig.cam(A), rig.cam(USB)
        rig.run(4)
        self.assertEqual(rig.s.report()['aire'], A)
        rig.s.order({'aire': USB})
        rig.run(2)
        self.assertEqual(rig.s.report()['aire'], USB)
        rig.cams[USB].on = False                                               # se zafó el cable: entra la inalámbrica
        rig.cams[USB].link.connection_lost(None)
        rig.run(6)
        self.assertEqual(rig.s.report()['aire'], A)

    def test_measures_with_both_microphones(self):
        rig, cable = self.rig()
        rnd = random.Random(4)
        voice = [80 + rnd.randint(-40, 40) for _ in range(150)]
        level = lambda t: voice[int(t // 160) % 150] + rnd.randint(-2, 2)
        mine = [(i * 21.3, level(i * 21.3)) for i in range(1100)]
        theirs = [(i * 21.3 + 760, level(i * 21.3)) for i in range(1100)]
        cable.measure(mine, theirs, A)
        self.assertEqual(cable.lags, {})                                       # una sola vez no basta
        cable.measure(mine, theirs, A)
        self.assertAlmostEqual(cable.lags[A], 760, delta=45)
        cable.measure(mine[:50], theirs, A)
        self.assertAlmostEqual(cable.lags[A], 760, delta=45)

    def test_receiver_does_not_wait_twice(self):
        rig, cable = self.rig(voz='usb', ajuste=600)
        rig.cam(A), rig.cam(USB)
        rig.run(4)
        self.assertEqual(rig.s.ear.camera.wait, 1600)                          # y no 1500 + 600


class Orders(unittest.TestCase):
    """Lo que se pide desde Kick Feed."""
    def server(self, root):
        v = tq.Video(root)
        v.told = v.heard = lambda *a: None
        token, sent = v.saved['token'], []
        v.tell = sent.append
        s = types.SimpleNamespace(video=v, seen={}, cameras=None)
        s.marks = lambda: tq.Server.marks(s)
        s.stage = lambda: tq.Server.stage(s)
        s.direct = lambda **d: tq.Server.direct(s, d['c'], d)
        studio = tq.Studio()

        def report(**found):
            studio.order(v.setup())
            for c in studio.cables:
                c.found = found.get(c.source, ('no', None, None))
            v.state = json.loads(json.dumps(studio.report()))
        s.fresh = report
        return s, v, sent, token

    def test_switch_and_buffer(self):
        with tempfile.TemporaryDirectory() as root:
            s, v, sent, token = self.server(root)
            v.ask('tel', {'lista': [{'k': token + '-daaaaaa', 'n': 'Action 4', 't': 'dji'}]})
            s.fresh()
            self.assertEqual(s.direct(c='cab', f='usb', on=True), (False, 'No hay ninguna cámara conectada por USB'))
            s.fresh(usb=('modo', 'Osmo', None))
            self.assertIn('Webcam', s.direct(c='cab', f='usb', on=True)[1])
            s.fresh(usb=('listo', 'OsmoPocket3', '1-4'))
            self.assertTrue(s.direct(c='cab', f='usb', on=True)[0])
            self.assertIn(token + '-cable-usb', sent[-1]['iguales'])
            s.fresh(usb=('listo', 'OsmoPocket3', '1-4'))
            x = s.stage()
            row = x['cb'][0]
            self.assertEqual((row['f'], row['n'], row['on'], row['ig'], row['b']), ('usb', 'OsmoPocket3', True, True, 200))
            self.assertIn((row['i'], 'OsmoPocket3', 'usb'), [(c['i'], c['n'], c['t']) for c in x['c']])
            self.assertNotIn(token, json.dumps(x))                             # hacia fuera nunca salen las llaves
            self.assertTrue(s.direct(c='cab', f='usb', b=900)[0])
            self.assertEqual((sent[-1]['buferes'][token + '-cable-usb'], sent[-1]['iguales']), (900, []))
            s.direct(c='cab', f='usb', b=99999)
            self.assertEqual(sent[-1]['buferes'][token + '-cable-usb'], 5000)
            for bad in ({'f': 'usb'}, {'f': 'usb', 'b': 'x'}, {'f': 'otro', 'on': True}, {'f': 'usb', 'on': 1}):
                self.assertFalse(s.direct(c='cab', **bad)[0], bad)
            # La lista que manda el teléfono no la borra, ni él puede inventar una.
            v.ask('tel', {'lista': [{'k': token + '-cable-hdmi', 't': 'hdmi'}, {'k': token + '-dbbbbbb', 't': 'dji'}]})
            self.assertEqual(sorted(v.saved['lista']), sorted([token + '-cable-usb', token + '-dbbbbbb']))
            self.assertTrue(s.direct(c='cab', f='usb', on=False)[0])
            self.assertIn(token + '-cable-usb', sent[-1]['apagadas'])
            self.assertEqual(tq.Video(root).setup()['tipos'][token + '-cable-usb'], 'usb')      # se acuerda

    def test_cable_first_does_not_lock_phones_out(self):
        with tempfile.TemporaryDirectory() as root:
            s, v, _, token = self.server(root)
            v.cable('hdmi', {'on': True})
            self.assertFalse(v.setup()['registrada'])


@unittest.skipUnless(sys.platform == 'linux', 'necesita Linux')
class Whole(unittest.TestCase):
    """El ayudante de verdad, abierto como lo abre systemd: uno por conexión, con la conexión en su entrada."""
    def setUp(self):
        try:
            g = tq.Gst()
        except (OSError, AttributeError):
            self.skipTest('falta GStreamer')
        if not all(map(g.has, ('videotestsrc', 'x264enc', 'h264parse'))):
            self.skipTest('faltan piezas de GStreamer')

    def test_from_the_camera_to_the_studio(self):
        asyncio.run(asyncio.wait_for(self.trip(), 50))

    async def trip(self):
        with tempfile.TemporaryDirectory() as root, unittest.mock.patch.object(tq, 'ms', REAL[0]), unittest.mock.patch.object(tq, 'log', lambda *a: None):
            path, kids = os.path.join(root, 'entrada'), []
            door = socket.socket(socket.AF_UNIX)
            door.bind(path)
            door.listen(4)
            door.setblocking(False)
            loop = asyncio.get_running_loop()

            async def systemd():
                while True:
                    sock, _ = await loop.sock_accept(door)
                    kids.append(subprocess.Popen([sys.executable, '-I', '-B', os.path.join(test_video.HERE, '..', 'tq-link.py'), 'cable'],
                                                 stdin=sock, env={**os.environ, 'TQ_PC': '1'}))
                    sock.close()
            s = tq.Studio()
            s.order({'token': 'k7m2p', 'tipos': KINDS, 'registrada': True, 'apagadas': [HDMI], 'buferes': {USB: 200}, 'iguales': [USB]})
            cable = s.cables[0]

            async def until(what, seconds=15):
                end = time.monotonic() + seconds
                while not what():
                    self.assertLess(time.monotonic(), end, (cable.fault, cable.why))
                    s.flow()
                    s.tick()
                    await asyncio.sleep(0.01)
            with unittest.mock.patch.dict(os.environ, {'TQ_CABLE': path}):
                jobs = [asyncio.ensure_future(systemd()), asyncio.ensure_future(cable.run(lambda: {'usb': ('listo', 'Prueba', '1-1')}, 0.2))]
                try:
                    alive = lambda: USB in s.cameras and s.cameras[USB].alive(tq.ms())
                    await until(alive)
                    await until(lambda: s.cameras[USB].fps > 25)
                    c = s.cameras[USB]
                    self.assertEqual((c.width, c.height, c.wrong), (640, 360, None))
                    self.assertLess(c.clock(tq.ms(), tq.ms()) - tq.ms(), 1)
                    self.assertTrue(-300 < c.base[0] < 300, c.base)             # trae la hora en que se grabó, no la de llegada
                    self.assertEqual(cable.condition(), 'va')
                    kids[0].kill()                                              # truena: vuelve sola
                    await until(lambda: len(kids) > 1 and alive() and c.fps > 25 and cable.condition() == 'va')
                    s.order({'apagadas': [HDMI, USB]})                          # la apagas: se suelta de verdad
                    await until(lambda: kids[-1].poll() is not None, 5)
                    self.assertEqual((cable.condition(), len(kids)), ('listo', 2))
                finally:
                    for j in jobs:
                        j.cancel()
                    for k in kids:
                        if k.poll() is None:
                            k.kill()
                        k.wait()
                    door.close()


if __name__ == '__main__':
    unittest.main()
