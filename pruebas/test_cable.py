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

USB, USB2, HDMI = T + 'cable-usb', T + 'cable-usb2', T + 'cable-hdmi'
KINDS = {A: 'dji', USB: 'usb', HDMI: 'hdmi'}


def board(root):
    """Una /sys de mentiras. Regresa con qué conectarle cosas."""
    def put(path, text=''):
        path = os.path.join(root, path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, 'w') as f:
            f.write(text + '\n')

    def usb(port, vendor, product, kinds, card=None, driver='uvcvideo', serial=''):
        home = 'bus/usb/devices/' + port
        put(home + '/idVendor', vendor)
        put(home + '/product', product)
        put(home + '/serial', serial)
        put(home + '/busnum', port.split('-')[0])
        put(home + '/devnum', port.split('-')[1])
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
            look = lambda: [x[:3] for x in tq.plugged(root)['usb']]
            self.assertEqual(tq.plugged(root), {'usb': [], 'hdmi': ('no', None, None)})
            usb('1-1', '2ca3', 'DJI MIC 3 RX', ('01', '01', '03'), 1)          # un micrófono no es una cámara
            usb('1-2', '0bda', 'Adaptador WiFi', ('ff',))
            self.assertEqual(look(), [])
            usb('1-3', '2ca3', 'Osmo Action 4', ('08',))                       # conectada, pero para copiar archivos
            self.assertEqual(look(), [('modo', 'Osmo Action 4', '1-3')])
            usb('1-4', '2ca3', 'OsmoPocket3', ('0e', '0e', '01'), 5)
            self.assertEqual(look(), [('listo', 'OsmoPocket3', '1-4'), ('modo', 'Osmo Action 4', '1-3')])
            put('class/video4linux/video0/name', 'stream_hdmirx')
            self.assertEqual(tq.plugged(root)['hdmi'][:2], ('listo', 'Cámara HDMI'))
            os.makedirs(os.path.join(root, 'class/sound/pcmC2D0c'))
            put('class/sound/card2/id', 'rockchiphdmiin')
            sound = os.path.join(root, 'class/sound')
            self.assertEqual(tq.its_sound('usb', '1-4', sound), 'plughw:5,0')
            self.assertEqual(tq.its_sound('usb2', '1-4', sound), 'plughw:5,0')
            self.assertEqual(tq.its_sound('hdmi', 'video0', sound), 'plughw:2,0')
            self.assertIsNone(tq.its_sound('usb', '1-3', sound))
            self.assertFalse(tq.held('1-4', root))
            usb('1-5', '1234', 'Capturadora', ('0e',), driver='usbfs')
            self.assertTrue(tq.held('1-5', root))
            self.assertEqual([x[2] for x in look()], ['1-4', '1-5', '1-3'])
            self.assertEqual(tq.spot('1-5', root), '/dev/bus/usb/001/005')
            self.assertIsNone(tq.spot('9-9', root))

    def test_leaves_the_rest_alone(self):
        """El adaptador WiFi, un módem y los micrófonos van por la misma placa: nunca se confunden con una cámara."""
        with tempfile.TemporaryDirectory() as root:
            put, usb = board(root)
            usb('5-1', '0e8d', 'Wireless_Device', ('e0', 'e0', 'ff'), driver='mt7921u')
            usb('5-2', '0e8d', 'MediaTek CD-ROM', ('08',), driver='usb-storage')        # así aparecen algunos antes de volverse WiFi
            usb('3-1.2', '2c7c', 'Modem 5G', ('ff', '02', '0a'), driver='cdc_ether')
            usb('1-1', '2ca3', 'DJI MIC MINI', ('01', '01', '03'), 1)
            self.assertEqual(tq.plugged(root)['usb'], [])
            for name, part, radio in (('wlan1', '5-1/5-1:1.0', True), ('usb0', '3-1.2/3-1.2:1.1', False), ('eth0', None, False)):
                put('class/net/%s/address' % name)
                if radio:
                    put('class/net/%s/phy80211/index' % name, '1')
                if part:
                    os.symlink(os.path.join(root, 'bus/usb/devices', part), os.path.join(root, 'class/net', name, 'device'))
            self.assertEqual(tq.aboard(root), {'5-1': 'wifi', '3-1.2': 'red'})
            usb('2-1', '2ca3', 'OsmoAction4', ('08', '02', '0a'), driver='cdc_ncm')     # una DJI sin «Webcam» se anuncia como red
            os.makedirs(os.path.join(root, 'class/net/usb1'))
            os.symlink(os.path.join(root, 'bus/usb/devices/2-1/2-1:1.1'), os.path.join(root, 'class/net/usb1/device'))
            self.assertEqual(tq.aboard(root), {'5-1': 'wifi', '3-1.2': 'red'})

    def test_two_never_get_mixed_up(self):
        r = tq.Reader(None)
        p3, a5, mic = '/dev/bus/usb/001/004', '/dev/bus/usb/003/002', '/dev/bus/usb/001/009'
        with unittest.mock.patch.object(tq, 'listed', lambda: [mic, a5, p3]):
            self.assertEqual([r.place([p3, a5]), r.place([a5, p3]), r.place([p3]), r.place([])], [1, 0, 0, 0])
        with unittest.mock.patch.object(tq, 'listed', lambda: [mic, a5]), self.assertRaises(ValueError):
            r.place([p3, a5])                                                  # la quitaron justo ahora
        with unittest.mock.patch.object(tq.os, 'readlink', lambda x: p3):
            self.assertEqual([r.astray([p3, a5]), r.astray([a5, p3]), r.astray([a5]), r.astray([])], [False, True, False, False])
        try:
            self.assertIsInstance(tq.listed(), list)                           # con la libusb de verdad
        except OSError:
            pass


def wired(*faces):
    """Los descriptores de una cámara con esas partes: (número, clase, para qué, [(salida, cómo manda)…])."""
    out = bytes([18, 1]) + bytes(16) + bytes([9, 2]) + bytes(7)
    for n, kind, sub, ways in faces:
        out += bytes([9, 4, n, 0, len(ways), kind, sub, 0, 0]) + b''.join(bytes([7, 5, x, how, 0, 2, 0]) for x, how in ways)
    return out


class LetGo(unittest.TestCase):
    """Una cámara que se abre y no manda nada, como la de Mario: hay que soltarla bien y decir la verdad."""
    BULK = wired((0, 14, 1, [(0x83, 3)]), (1, 14, 2, [(0x81, 2)]), (2, 1, 2, [(0x82, 1)]))

    def test_its_parts(self):
        self.assertEqual(tq.faces(self.BULK), {0: None, 1: [(0x81, True)]})                       # el sonido no se toca
        several = wired((0, 14, 1, []), (1, 14, 2, []), (1, 14, 2, [(0x81, 5)]), (1, 14, 2, [(0x81, 5)]), (3, 8, 6, [(0x84, 2)]))
        self.assertEqual(tq.faces(several), {0: None, 1: [(0x81, False), (0x81, False)]})
        for bad in (b'', b'\0' * 40, self.BULK[:30], os.urandom(400)):
            self.assertIsInstance(tq.faces(bad), dict)

    def test_only_what_this_opened(self):
        with tempfile.TemporaryDirectory() as root:
            put, usb = board(root)
            usb('1-4', '2ca3', 'OsmoAction4', ('0e', '0e', '01'))
            usb('5-1', '0e8d', 'Wireless_Device', ('ff',))
            with open(os.path.join(root, 'bus/usb/devices/1-4/descriptors'), 'wb') as f:
                f.write(self.BULK)
            mine, asked = os.path.join(root, 'fd'), []
            os.makedirs(mine)
            for n, where in ((3, 'socket:[1]'), (7, '/dev/bus/usb/005/001'), (9, '/dev/bus/usb/001/004')):
                os.symlink(where, os.path.join(mine, str(n)))
            tq.let_go('1-4', root, mine, lambda *a: asked.append(a))
            self.assertEqual({x[0] for x in asked}, {9})                         # ni el adaptador WiFi ni nada más
            self.assertEqual([x[1] & 0xffff for x in asked], [0x5515, 0x5504, 0x5510, 0x5510, 0x5512, 0x5512])
            self.assertEqual([x[2][:4] for x in asked], [bytes([x, 0, 0, 0]) for x in (0x81, 1, 0, 1, 0, 1)])
            self.assertEqual(asked[1][2], bytes([1, 0, 0, 0, 0, 0, 0, 0]))
            self.assertEqual(asked[4][2], bytes([0, 0, 0, 0, 0x17, 0x55]) + bytes(10))

            def gone(*_):
                raise OSError(19, 'ya no está')
            tq.let_go('1-4', root, mine, gone)
            asked.clear()
            os.remove(os.path.join(mine, '9'))
            tq.let_go('1-4', root, mine, lambda *a: asked.append(a))             # no la abrió este proceso
            tq.let_go('9-9', root, mine, lambda *a: asked.append(a))
            self.assertEqual(asked, [])

    def test_where_the_failure_is(self):
        r, count = tq.Reader(None), [500]
        r.device, got = '1-4', [False]
        r.line = types.SimpleNamespace(passed=lambda name: got[0])
        with unittest.mock.patch.object(tq, 'urbs', lambda device: count[0]):
            self.assertEqual(r.silence(100, {'mb': 480}), 'senal:callada se le pidió el video y no llegó imagen; USB a 480, 400 pedidos')
            self.assertTrue(r.silence(480, {'mb': 480}).startswith('senal:rechazo la Box no le pudo pedir el video; USB a 480, 20 pedidos'))
            self.assertEqual(r.silence(None, {}), 'senal:callada se le pidió el video y no llegó imagen')        # lo que no se pudo medir no se inventa
            got[0] = True
            self.assertTrue(r.silence(480, {}).startswith('senal:ilegible llega video'))
        with tempfile.TemporaryDirectory() as root:
            put, _ = board(root)
            put('bus/usb/devices/1-4/urbnum', '321')
            self.assertEqual([tq.urbs('1-4', root), tq.urbs('9-9', root)], [321, None])

    def test_hears_what_goes_through(self):
        """Con GStreamer de verdad: distingue entre que no llegue nada y que llegue algo que no se entiende."""
        try:
            g = tq.Gst()
        except (OSError, AttributeError) as e:
            self.skipTest(str(e))
        end = ' ! identity name=llega silent=false ! queue ! appsink name=sale sync=false'
        quiet, busy = tq.Line(g, 'appsrc name=entra' + end), tq.Line(g, 'videotestsrc is-live=true' + end)
        try:
            self.assertTrue(busy.pull(5))
            self.assertEqual([busy.passed('llega'), quiet.passed('llega'), quiet.passed('otra')], [True, False, False])
        finally:
            quiet._stop(), busy._stop()

    STUCK = """
import sys, time, types, socket
sys.path.insert(0, %r)
from test_video import tq
how, order = sys.argv[1], []
a, b = socket.socketpair()
class Stuck:
    def __init__(self, *x): pass
    def passed(self, name): return False
    def trouble(self): return None
    def pull(self, s): time.sleep(.05)
    def _stop(self): order.append('pide') or time.sleep(0 if how == 'suelta' else 60)
tq.Line, tq.Gst = Stuck, lambda: types.SimpleNamespace(has=lambda x: True)
tq.Reader.FIRST = .4
tq.plugged = lambda: {'usb': [('listo', 'OsmoAction4', '1-4', 'a4', {'mb': 480, 'h264': True, 'n': '4'})], 'hdmi': ('no', None, None)}
taken = time.monotonic() + (1 if how == 'tarda' else 99 if how == 'otro' else 0)
tq.held = lambda device: time.monotonic() < taken and how in ('tarda', 'otro')
if how == 'otro':
    real = time.monotonic
    tq.time = types.SimpleNamespace(monotonic=lambda: real() * 10, sleep=lambda s: time.sleep(s / 10))
counts = iter((100, 500))
tq.urbs = lambda device: next(counts)
tq.let_go = lambda device: order.append('suelta ' + device)
def bye(code):
    b.close(); print('|'.join(order), flush=True); real_exit(code)
real_exit, tq.os._exit = tq.os._exit, bye
def say(kind, at=0, body=b''): order.append('avisa ' + body.decode())
r = tq.Reader(b); r.say = say
a.sendall(b'usb 1-4' + bytes([10]))
if how == 'cuelga':
    tq.threading.Timer(.2, a.close).start()
r.run()
"""

    def stuck(self, how):
        began = time.monotonic()
        p = subprocess.run([sys.executable, '-B', '-c', self.STUCK % os.path.dirname(os.path.abspath(__file__)), how], capture_output=True, text=True, timeout=40,
                           env={**os.environ, 'HOME': self.home.name, 'TQ_PC': ''})
        self.assertEqual(p.returncode, 0, p.stderr[-800:])
        return p.stdout.strip().split('|'), time.monotonic() - began

    def setUp(self):
        self.home = tempfile.TemporaryDirectory()
        self.addCleanup(self.home.cleanup)

    def test_lets_go_before_it_says_so(self):
        quiet = 'avisa senal:callada se le pidió el video y no llegó imagen; USB a 480, 400 pedidos'
        got, took = self.stuck('atorada')                                        # su controlador nunca regresa
        self.assertEqual(got, ['pide', 'suelta 1-4', quiet])
        self.assertLess(took, 6)
        self.assertEqual(self.stuck('suelta')[0], ['pide', quiet])               # cerró bien: no hace falta más
        self.assertEqual(self.stuck('cuelga')[0], ['pide', 'suelta 1-4'])        # la apagaste mientras abría

    def test_waits_for_its_own_last_try(self):
        got, took = self.stuck('tarda')                                          # todavía la tenía el intento de antes
        self.assertIn('senal:callada', got[-1])
        self.assertGreater(took, 1)
        self.assertEqual(self.stuck('otro')[0], ['avisa ocupado'])               # de verdad es otro programa


class Answers(unittest.TestCase):
    """Lo que TQ Link entiende de lo que le contesta el proceso de la cámara."""
    def setUp(self):
        self.said = []
        self.addCleanup(lambda: setattr(tq, 'log', REAL[1]))
        tq.log = lambda *a: self.said.append(a[0])

    def go(self, serve, during=None):
        async def run(path):
            s = tq.Studio()
            s.order({'token': 'k7m2p', 'tipos': {USB: 'usb'}, 'apagadas': [], 'puestos': {}})
            cable = s.cables[0]
            cable.found = 'listo', 'OsmoAction4', '1-4', 'a4', {'n': '4'}
            server = await asyncio.start_unix_server(serve, path)
            try:
                await asyncio.gather(asyncio.wait_for(cable.listen(), 10), *([during(s, cable)] if during else []))
            finally:
                server.close()
            return s, cable
        with tempfile.TemporaryDirectory() as home:
            path = os.path.join(home, 'x')
            with unittest.mock.patch.dict(os.environ, {'TQ_CABLE': path}):
                return asyncio.run(run(path))

    @staticmethod
    async def answer(reader, writer, text=''):
        await reader.readline()
        writer.write(tq.FEED.pack(b'E', 0, len(text.encode())) + text.encode())
        await writer.drain()
        writer.close()

    def test_tells_why_apart(self):
        for text, want in (('senal:rechazo la Box no le pudo pedir el video', ('senal', 'rechazo', 'la Box no le pudo pedir el video')),
                           ('senal:callada x; USB a 480', ('senal', 'callada', 'x; USB a 480')), ('ocupado', ('ocupado', '', '')),
                           ('falla Internal: data stream error', ('falla', '', 'Internal: data stream error')), ('fuera', (None, '', ''))):
            _, cable = self.go(lambda r, w: self.answer(r, w, text))
            self.assertEqual((cable.fault, cable.clue, cable.why), want)
        _, cable = self.go(lambda r, w: self.answer(r, w, 'senal:callada no llegó imagen'))
        cable.tick(0)
        self.assertEqual(self.said[-1], 'Cámara USB: no manda imagen (no llegó imagen)')

    def test_turning_it_off_while_it_opens(self):
        """Antes ese intento seguía por su lado y el siguiente la encontraba ocupada."""
        left = []

        async def waits(reader, writer):
            await reader.readline()
            left.append(await reader.read(10))
            writer.close()

        async def off(s, cable):
            while not cable.writer:
                await asyncio.sleep(.01)
            await asyncio.sleep(.1)
            s.order({'apagadas': [USB]})
            self.assertEqual(cable.condition(), 'listo')
            s.order({'apagadas': []})                                            # y la prendes enseguida
        began = time.monotonic()
        _, cable = self.go(waits, off)
        self.assertLess(time.monotonic() - began, 3)                             # colgó al momento, no a los 15 segundos
        self.assertEqual((cable.fault, cable.condition(), cable.fails), (None, 'abre', 0))

    def test_forgets_the_last_failure_when_you_plug_it_again(self):
        s, seen, n = tq.Studio(), [], [0]
        s.order({'token': 'k7m2p', 'tipos': {USB: 'usb'}, 'apagadas': [], 'puestos': {}})
        cable = s.cables[0]
        rows = [('listo', 'OsmoAction4', '1-4', 'a4', {'n': '4'})] * 2 + [('no', None, None, None)] + [('modo', 'OsmoAction4', '1-4', 'a4', {'n': '5'})] \
            + [('listo', 'OsmoAction4', '1-4', 'a4', {'n': '6'})]

        async def listen():
            seen.append(cable.condition())
            cable.fault, cable.clue = 'senal', 'callada'

        async def rest(_):
            n[0] += 1
            if n[0] == len(rows):
                raise KeyboardInterrupt
        cable.listen = listen
        with unittest.mock.patch.object(tq.asyncio, 'sleep', rest), self.assertRaises(KeyboardInterrupt):
            asyncio.run(cable.run(lambda: {'usb': rows[n[0]]}))
        self.assertEqual(seen, ['abre', 'senal', 'abre'])                        # la nueva empieza limpia


class Places(unittest.TestCase):
    """Dos cámaras USB: cada una se queda en su lugar."""
    P3, A5 = ('listo', 'OsmoPocket3', '1-4', 'p3'), ('listo', 'Action 5', '1-2', 'a5')

    def studio(self, on=(), **owners):
        s = tq.Studio()
        s.order({'token': 'k7m2p', 'tipos': {USB: 'usb', USB2: 'usb2'}, 'apagadas': [k for k in (USB, USB2) if k not in on],
                 'puestos': {T + 'cable-' + k: v for k, v in owners.items()}})
        return s, lambda *usb: [x and x[1] for x in map(s.seats.look({'usb': list(usb), 'hdmi': ('no', None, None)}).get, ('usb', 'usb2'))]

    def test_first_come_and_they_stay(self):
        _, look = self.studio()
        self.assertEqual(look(self.P3), ['OsmoPocket3', None])
        self.assertEqual(look(self.A5, self.P3), ['OsmoPocket3', 'Action 5'])  # llegó otra a un puerto de antes: nadie se mueve
        self.assertEqual(look(self.A5), [None, 'Action 5'])
        self.assertEqual(look(self.A5, self.P3), ['OsmoPocket3', 'Action 5'])

    def test_a_new_one_never_starts_by_itself(self):
        _, look = self.studio(on=[USB], usb=['p3', '1-4'])                     # tenías prendida la Pocket
        self.assertEqual(look(self.A5), [None, 'Action 5'])                    # y conectas otra: sale aparte
        self.assertEqual(look(self.A5, ('listo', 'OsmoPocket3', '3-1', 'p3')), ['OsmoPocket3', 'Action 5'])     # vuelve por otro puerto

    def test_twins(self):
        one, two = ('listo', 'Action 5', '1-2', 'a5'), ('listo', 'Action 5', '1-4', 'a5')      # mismo modelo y sin número de serie propio
        s, _ = self.studio(on=[USB, USB2], usb=['a5', '1-4'], usb2=['a5', '1-2'])
        got = s.seats.look({'usb': [one, two], 'hdmi': ('no', None, None)})
        self.assertEqual((got['usb'][2], got['usb2'][2]), ('1-4', '1-2'))
        got = s.seats.look({'usb': [one], 'hdmi': ('no', None, None)})
        self.assertEqual((got['usb'][0], got['usb2'][2]), ('no', '1-2'))

    def test_asks_for_the_mode_again(self):
        _, look = self.studio(on=[USB2], usb2=['a5', '1-2'])
        s, _ = self.studio(on=[USB2], usb2=['a5', '1-2'])
        got = s.seats.look({'usb': [('modo', 'Osmo', '1-2', 'zz')], 'hdmi': ('no', None, None)})
        self.assertEqual((got['usb'][0], got['usb2'][0]), ('no', 'modo'))

    def test_looks_after_the_wifi(self):
        now = 1000.0
        self.addCleanup(lambda: (setattr(tq, 'ms', REAL[0]), setattr(tq, 'log', REAL[1])))
        tq.ms, tq.log = lambda: now, lambda *a: None
        s, _ = self.studio(on=[USB], usb=['p3', '1-4'])
        cable = s.cables[0]

        def look(**nets):
            cable.found = s.seats.look({'usb': [self.P3], 'hdmi': ('no', None, None)}, {k.replace('_', '-'): v for k, v in nets.items()})['usb']
            return cable.report()['junto'], s.report()['usbCaido']
        look5 = {'1-1': 'wifi'}
        cable.found = s.seats.look({'usb': [self.P3], 'hdmi': ('no', None, None)}, look5)['usb']
        self.assertEqual(cable.report()['junto'], 'wifi')                      # misma entrada
        s.seats.look({'usb': [self.P3], 'hdmi': ('no', None, None)}, {'5-1': 'wifi'})
        self.assertEqual((cable.report()['junto'], s.report()['usbCaido']), (None, None))        # lo cambiaste de entrada: no es una caída
        self.assertEqual(look(), (None, None))                                 # apenas se fue
        now += 4000
        self.assertEqual(look(), (None, 'wifi'))
        self.assertEqual(s.seats.look({'usb': [], 'hdmi': ('no', None, None)}, {'5-1': 'wifi'})['usb'][0], 'no')
        self.assertIsNone(s.report()['usbCaido'])                              # volvió
        look()
        now += 4000
        s.order({'apagadas': [USB, USB2]})                                     # sin cámara por USB no es asunto de ella
        self.assertEqual(look(), (None, None))

    def test_waits_for_the_list(self):
        s = tq.Studio()                                                        # todavía no sabe cuáles están prendidas
        self.assertEqual(s.seats.look({'usb': [self.P3], 'hdmi': ('no', None, None)})['usb'][0], 'no')


def spoken(*formats):
    """Los descriptores de una cámara que anuncia esos formatos, con el mismo acomodo que guarda Linux."""
    face = lambda n, kind, sub: bytes([9, 4, n, 0, 1, kind, sub, 0, 0])
    guid = b'\0\0\x10\0\x80\0\0\xaa\0\x38\x9b\x71'
    rows = {'h264': bytes([28, 0x24, 0x10, 1, 1]) + b'H264' + guid + bytes(7), 'h265': bytes([28, 0x24, 0x10, 1, 1]) + b'H265' + guid + bytes(7),
            'mjpeg': bytes([11, 0x24, 6, 1, 1]) + bytes(6), 'yuy2': bytes([27, 0x24, 4, 1, 1]) + b'YUY2' + guid + bytes(6), 'uvc15': bytes([52, 0x24, 0x13]) + bytes(49)}
    return (bytes([18, 1]) + bytes(16) + bytes([9, 2]) + bytes(7) + face(0, 0x0e, 1) + bytes([13, 0x24, 1]) + bytes(10)
            + face(1, 0x0e, 2) + b''.join(rows[x] for x in formats) + face(2, 1, 1) + bytes([9, 0x24, 6]) + bytes(6))


class Advice(unittest.TestCase):
    """Por qué no sirve una cámara USB: solo lo que se midió, nunca a ojo."""
    def setUp(self):
        self.now = 1000.0
        self.addCleanup(lambda: (setattr(tq, 'ms', REAL[0]), setattr(tq, 'log', REAL[1])))
        tq.ms, tq.log = lambda: self.now, lambda *a: None

    def studio(self):
        s = tq.Studio()
        s.order({'token': 'k7m2p', 'tipos': {USB: 'usb', USB2: 'usb2'}, 'apagadas': [], 'puestos': {USB: ['p3', '1-4']}})
        return s

    def see(self, s, *usb, power=None):
        self.now += 1000
        s.seats.saw({'usb': list(usb), 'hdmi': ('no', None, None)}, {}, [], power)
        for c in s.cables:
            c.found = s.seats.now[c.source]
        rows = {x['f']: x for x in s.report()['cables']}
        return rows['usb']['aviso'], rows['usb2']['aviso']

    @staticmethod
    def one(port='1-4', who='p3', n='4', mb=480, h264=True, state='listo'):
        return state, 'OsmoPocket3', port, who, {'mb': mb, 'h264': h264, 'n': n}

    def test_what_the_camera_says(self):
        self.assertEqual([tq.speaks(spoken(*x)) for x in (('mjpeg', 'h264'), ('h264',), ('mjpeg', 'yuy2'), ('mjpeg',), ('h265',), ('uvc15',), ())],
                         [True, True, False, False, False, True, None])
        for bad in (b'', b'\0' * 50, b'\x09', spoken('h264')[:40], os.urandom(500)):
            self.assertIn(tq.speaks(bad), (None, True, False))

    def test_reads_speed_format_and_power(self):
        with tempfile.TemporaryDirectory() as root:
            put, usb = board(root)
            usb('1-1.2', '046d', 'Webcam', ('0e', '0e'))
            self.assertEqual(tq.plugged(root)['usb'][0][4], {'mb': None, 'h264': None, 'n': '1.2'})      # lo que no se sabe no se inventa
            put('bus/usb/devices/1-1.2/speed', '12')
            with open(os.path.join(root, 'bus/usb/devices/1-1.2/descriptors'), 'wb') as f:
                f.write(spoken('mjpeg'))
            self.assertEqual(tq.plugged(root)['usb'][0][4], {'mb': 12, 'h264': False, 'n': '1.2'})
            put('bus/usb/devices/1-1:1.0/1-1-port2/over_current_count', '3')
            put('bus/usb/devices/5-0:1.0/usb5-port1/over_current_count', '1')
            self.assertEqual([tq.surges(x, root) for x in ('1-1.2', '5-1', '1-4')], [3, 1, None])

    def test_says_why(self):
        for wrong, text in (({}, None), ({'mb': 5000}, None), ({'mb': None, 'h264': None}, None), ({'mb': 12}, 'lenta'), ({'h264': False}, 'formato'), ({'mb': 12, 'h264': False}, 'lenta')):
            self.assertEqual(self.see(self.studio(), self.one(**wrong))[0], text)

    def test_loose_cable(self):
        s = self.studio()
        s.cables[0].shown = 'p3', self.now + 1e9                                 # está dando imagen
        for n in range(3):
            self.assertIsNone(self.see(s, self.one(n=str(n)))[0])
            self.see(s)
        self.assertEqual(self.see(s)[0], 'floja')                                # también mientras está desconectada
        self.assertEqual(self.see(s, self.one(n='9'))[0], 'floja')
        self.now += tq.Seats.WHILE
        self.assertIsNone(self.see(s, self.one(n='9'))[0])                       # ya se quedó quieta
        for n in range(4):
            got = self.see(s, self.one(n='2%d' % n))[0]                          # tan rápido que nunca se vio faltar
        self.assertEqual(got, 'floja')

    def test_does_not_blame_the_cable(self):
        """Le pasó a Mario: la cámara no mandaba imagen, la desconectó cuatro veces para probar y salió «Cable flojo»."""
        s = self.studio()
        cable = s.cables[0]
        for n in range(6):
            cable.fault = 'senal'
            self.assertIsNone(self.see(s, self.one(n=str(n)))[0])
            self.see(s)
        cable.shown = 'otra', self.now                                           # la que daba imagen era otra
        self.see(s, self.one(n='8'))
        self.assertIsNone(self.see(s)[0])
        cable.shown = 'p3', self.now - tq.Seats.RECENT - 5000                    # hace mucho que no daba
        self.see(s, self.one(n='9'))
        self.assertIsNone(self.see(s)[0])

    def test_when_the_box_could_not_ask(self):
        s = self.studio()
        cable = s.cables[0]
        cable.fault, cable.clue = 'senal', 'rechazo'
        self.assertEqual(self.see(s, self.one())[0], 'rechazo')
        cable.clue = 'callada'
        self.assertIsNone(self.see(s, self.one())[0])
        self.assertEqual(self.see(s, self.one(mb=12))[0], 'lenta')               # lo que ya se sabía se sigue diciendo

    def test_power(self):
        s = self.studio()
        self.assertIsNone(self.see(s, self.one(), power={'1-4': 7})[0])          # cortes de antes no cuentan
        self.assertEqual(self.see(s, power={'1-4': 8})[0], 'corriente')
        self.assertEqual(self.see(s, self.one(n='5'), power={'1-4': 8})[0], 'corriente')
        self.now += tq.Seats.WHILE
        self.assertIsNone(self.see(s, self.one(n='5'), power={'1-4': 8})[0])

    def test_twins_sharing_and_too_many(self):
        s = self.studio()
        self.assertEqual(self.see(s, self.one(), self.one('1-2')), ('gemela', 'gemela'))
        self.assertEqual(self.see(s, self.one(), self.one('1-2', 'a5')), (None, None))
        s.cables[1].fault = 'senal'
        self.assertEqual(self.see(s, self.one(), self.one('1-2', 'a5')), (None, 'juntas'))       # solo si no dio imagen
        self.assertEqual(self.see(s, self.one(), self.one('3-1', 'a5')), (None, None))
        self.assertEqual(s.report()['usbDeMas'], 0)
        self.see(s, self.one(), self.one('3-1', 'a5'), self.one('5-1', 'b6'))
        self.assertEqual(s.report()['usbDeMas'], 1)

    def test_a_stuck_port_does_not_stop_the_video(self):
        """El sistema se queda esperando a un USB enfermo: el video sigue a su paso y queda dicho."""
        tq.ms, held, freed = REAL[0], __import__('threading').Event(), []
        s, told = self.studio(), []

        def scan():
            freed.append(1)
            if len(freed) > 1:
                held.wait(20)
            return {'usb': [self.one()], 'hdmi': ('no', None, None)}, {}, [], {}

        async def go():
            loop, worst, before = asyncio.get_running_loop(), 0, time.monotonic()
            __import__('threading').Thread(target=s.seats.keep, args=(scan, lambda *a: loop.call_soon_threadsafe(s.seats.saw, *a), 0.05), daemon=True).start()
            for _ in range(60):
                await asyncio.sleep(0.02)
                worst, before = max(worst, time.monotonic() - before), time.monotonic()
                told.append(s.seats.news(tq.ms()))
            self.assertLess(worst, 0.4)
            self.assertEqual(s.seats.now['usb'][1], 'OsmoPocket3')               # se queda con lo último que supo
            told.append(s.seats.news(tq.ms() + 11000))
            told.append(s.seats.news(tq.ms() + 12000))
        try:
            asyncio.run(go())
        finally:
            held.set()
        self.assertEqual([x for x in told if x], ['Algo conectado por USB no contesta. Lo demás sigue igual'])

    def test_does_not_insist_forever(self):
        s, tries, at = self.studio(), [], [self.one()]
        cable = s.cables[0]

        async def listen():
            tries.append(self.now)
            cable.fault = 'senal'

        async def rest(seconds):
            self.now += seconds * 1000
            if self.now > 62000:
                raise KeyboardInterrupt
            if self.now > 45000:
                at[0] = self.one(n='77')                                         # la volviste a conectar
        cable.listen = listen
        with unittest.mock.patch.object(tq.asyncio, 'sleep', rest), self.assertRaises(KeyboardInterrupt):
            asyncio.run(cable.run(lambda: {'usb': at[0]}))
        calm = [x for x in tries if x < 45000]
        self.assertEqual([b - a for a, b in zip(calm, calm[1:])][:2], [1500, 1500])
        self.assertTrue(all(b - a >= tq.Cable.REST for a, b in zip(calm[2:], calm[3:])))
        again = [x for x in tries if x >= 45000]
        self.assertLessEqual(again[1] - again[0], 1500)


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

    def test_waits_with_what_a_real_camera_sends(self):
        """Por USB una DJI manda unos 40 Mbps, diez veces más que por WiFi. Yendo a la par de una con cuatro segundos de búfer, no cabía:
        se cortaba y volvía cada tres segundos."""
        rig, cable = self.rig(wifi=4000)
        rig.cam(A, mbps=4.5), rig.cam(USB, mbps=42)
        rig.run(20)
        usb = rig.s.cameras[USB]
        self.assertEqual((usb.breaks, usb.wait), (0, 4500))
        self.assertGreater(usb.queued, 20 << 20)
        self.assertEqual(rig.s.cameras[A].breaks, 0)

    def test_two_cables_do_not_push_the_wireless_out(self):
        rig = Rig(tipos={A: 'dji', USB: 'usb', USB2: 'usb2', HDMI: 'hdmi'}, registrada=True, buferes={A: 5000, USB: 200, USB2: 200, HDMI: 200}, iguales=[USB, USB2, HDMI], aire=A)
        rig.cam(A, mbps=20), rig.cam(USB, mbps=45), rig.cam(USB2, mbps=45, gop=60), rig.cam(HDMI, mbps=10)
        rig.run(20)
        self.assertGreater(sum(c.queued for c in rig.s.cameras.values()), 64 << 20)
        self.assertEqual({k: (c.breaks, c.wait, bool(c.link)) for k, c in rig.s.cameras.items()}, {k: (0, 5000, True) for k in (A, USB, USB2, HDMI)})

    def test_too_much_video_waits_less_instead_of_cutting(self):
        rig, cable = self.rig(wifi=4500)
        rig.cam(A), rig.cam(USB, mbps=150)
        rig.run(25)
        usb = rig.s.cameras[USB]
        self.assertEqual((usb.breaks, rig.s.cameras[A].breaks, cable.condition()), (0, 0, 'va'))
        self.assertTrue(1500 < usb.wait < 2700, usb.wait)                      # lo que cabe, sin achicarse de más
        self.assertLessEqual(usb.queued, tq.Studio.CABLE_LIMIT)
        wait = usb.wait
        rig.run(20)
        self.assertEqual((usb.breaks, usb.wait), (0, wait))                    # y ahí se queda: no sube y baja
        self.assertGreater(usb.fps, 25)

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

    def test_two_by_usb_and_one_wireless(self):
        rig = Rig(tipos={A: 'dji', USB: 'usb', USB2: 'usb2'}, registrada=True, apagadas=[], buferes={A: 1000, USB: 200, USB2: 200}, iguales=[USB, USB2], aire=A)
        rig.cam(A), rig.cam(USB), rig.cam(USB2)
        rig.run(4)
        self.assertEqual([rig.s.cameras[k].wait for k in (USB, USB2)], [1500, 1500])
        self.assertEqual([(x['f'], x['estado'], x['con']) for x in rig.s.report()['cables'][:2]], [('usb', 'va', A), ('usb2', 'va', A)])
        for k in (USB2, USB, A):
            rig.s.order({'aire': k})
            rig.run(2)
            self.assertEqual(rig.s.report()['aire'], k)
        rig.s.order({'aire': USB2})
        rig.run(2)
        rig.cams[USB2].on = False                                              # se zafa una: entra otra
        rig.cams[USB2].link.connection_lost(None)
        rig.run(6)
        self.assertIn(rig.s.report()['aire'], (A, USB))

    def test_receiver_does_not_wait_twice(self):
        rig, cable = self.rig(voz='usb', ajuste=600)
        rig.cam(A), rig.cam(USB)
        rig.run(4)
        self.assertEqual(rig.s.ear.camera.wait, 1600)                          # y no 1500 + 600

    def test_lips_always_obey(self):
        """Mario, 31 dic: «le sumo y no retrasa ni avanza». Con una por cable, la voz se quedaba pegada a la espera de esa cámara."""
        def heard(rig, much, name='ajuste'):
            rig.s.order({name: much})
            rig.run(2)
            return rig.s.ear.camera.wait
        rig, _ = self.rig(voz='usb', ajuste=600)                               # las dos: la de cable espera 1500
        rig.cam(A), rig.cam(USB)
        rig.run(4)
        self.assertEqual([heard(rig, x) for x in (700, 300, 0, 3000, 500)], [1700, 1300, 1000, 4000, 1500])
        self.assertFalse(rig.s.report()['usb']['cable'])
        for equal in (True, False):                                            # solo la de cable, con la inalámbrica prendida pero sin conectar
            rig, _ = self.rig(equal=equal, voz='usb', ajuste=600)
            rig.cam(USB)
            rig.run(8)
            self.assertEqual((rig.s.ear.camera.wait, rig.s.report()['usb']['ajuste']), (200, 0))
            self.assertEqual([heard(rig, x, 'ajusteCable') for x in (100, 250, 50, 0)], [300, 450, 250, 200])
            self.assertTrue(rig.s.report()['usb']['cable'])
        rig.cam(A)                                                             # llega la inalámbrica: vuelve el suyo
        rig.run(4)
        self.assertEqual((rig.s.ear.camera.wait, rig.s.report()['usb']['ajuste']), (1600, 600))

    def test_going_ahead_keeps_the_cable_beside_the_wireless(self):
        rig, cable = self.rig(wifi=500, voz='usb', ajuste=0)
        rig.cam(A), rig.cam(USB)
        rig.run(5)
        before = rig.s.cameras[USB].wait - rig.s.cameras[A].wait
        rig.s.order({'ajuste': -1500})
        rig.run(8)
        self.assertEqual((rig.s.cameras[A].wait, rig.s.cameras[USB].wait - rig.s.cameras[A].wait, rig.s.ear.camera.wait), (1560, before, 60))
        self.assertEqual(next(x for x in rig.s.report()['cables'] if x['f'] == 'usb')['espera'], 1000)
        rig.s.order({'ajuste': 0})
        rig.run(4)
        self.assertEqual((rig.s.cameras[A].wait, rig.s.cameras[USB].wait), (500, 1000))

    def test_lips_when_the_wireless_drops(self):
        rig, _ = self.rig(voz='usb', ajuste=500)
        rig.cam(A), rig.cam(USB)
        rig.run(4)
        self.assertEqual(rig.s.ear.camera.wait, 1500)
        rig.cams[A].on = False
        rig.cams[A].link.connection_lost(None)
        rig.run(10)
        self.assertEqual(rig.s.ear.camera.wait, 1500)                          # va igual que la de cable: sin brinco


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

    def test_from_the_phone_too(self):
        """Lo mismo que Kick Feed, desde TQ Link en el teléfono."""
        with tempfile.TemporaryDirectory() as root:
            s, v, sent, token = self.server(root)
            p3 = ('listo', 'OsmoPocket3', '1-4', 'p3p3p3', {'mb': 480, 'h264': False, 'n': '4'})
            s.fresh(usb=p3)
            row = lambda: next(x for x in v.message()['cables'] if x['f'] == 'usb')
            self.assertEqual((row()['n'], row()['estado'], row()['on'], row()['aviso']), ('OsmoPocket3', 'listo', False, 'formato'))
            v.ask('tel', {'cable': {'f': 'usb', 'on': True}})
            s.fresh(usb=p3)
            self.assertEqual((row()['on'], s.stage()['cb'][0]['on'], s.stage()['cb'][0]['av']), (True, True, 'formato'))
            self.assertEqual(sent[-1]['puestos'], {token + '-cable-usb': ['p3p3p3', '1-4']})
            v.ask('tel', {'cable': {'f': 'usb', 'b': 700}})
            self.assertEqual(sent[-1]['buferes'][token + '-cable-usb'], 700)
            v.ask('tel', {'cable': {'f': 'usb', 'on': False}})
            self.assertIn(token + '-cable-usb', sent[-1]['apagadas'])
            count = len(sent)
            for bad in ('usb', {'f': 'otro', 'on': True}, {'f': ['usb'], 'on': True}, {'on': True}, {'f': 'hdmi', 'on': True}, {'f': 'usb', 'on': 1}):
                v.ask('tel', {'cable': bad})
            self.assertEqual(len(sent), count)                                 # lo que no se entiende, o no está conectado, no cambia nada
            self.assertNotIn('p3p3p3', json.dumps(v.message()))

    def test_the_report_fits_with_everything_connected(self):
        """Tres por cable, varias inalámbricas y todo encendido: el informe al teléfono sigue cabiendo y no pierde las de cable."""
        with tempfile.TemporaryDirectory() as root:
            s, v, sent, token = self.server(root)
            v.ask('tel', {'lista': [{'k': '%s-d%06x' % (token, i), 'n': 'Cámara con nombre largo %d' % i, 't': 'dji'} for i in range(6)]})
            rows = {'usb': ('listo', 'Osmo Pocket 3 con nombre largo', '1-4', 'p3', {'h264': False}), 'usb2': ('listo', 'Osmo Action 5 con nombre largo', '3-1', 'a5', {'mb': 12}),
                    'hdmi': ('listo', 'Cámara HDMI', 'video0')}
            s.fresh(**rows)
            for f in rows:
                self.assertTrue(v.wire({'f': f, 'on': True})[0])
            s.fresh(**rows)
            phone = types.SimpleNamespace(ROOM=tq.Phone.ROOM, size=tq.Phone.size)
            m = tq.Phone.fit(phone, {'redes': [{'dispositivo': 'wlan0', 'ssid': 'x' * 32, 'ghz': 5, 'dbm': -50, 'ip': '192.168.100.100'}] * 4, **v.message(), 'version': tq.VERSION})
            self.assertLessEqual(tq.Phone.size(m), tq.Phone.ROOM)
            self.assertEqual([x['f'] for x in m['cables']], ['usb', 'usb2', 'hdmi'])

    def test_lips_from_kick_feed(self):
        with tempfile.TemporaryDirectory() as root:
            s, v, sent, token = self.server(root)
            v.ask('tel', {'lista': [{'k': token + '-daaaaaa', 'n': 'Action 4', 't': 'dji'}]})
            s.fresh()
            self.assertFalse(s.direct(c='lab', b=700)[0])                      # suena la de una cámara: ya va con sus labios
            v.ask(None, {'voz': 'usb'})
            s.fresh()
            self.assertTrue(s.direct(c='lab', b=700)[0])
            self.assertEqual((sent[-1], v.saved['ajuste']), ({'ajuste': 700}, 700))
            # Por donde de verdad entran las órdenes de Kick Feed, no solo por dentro.
            door = types.SimpleNamespace(direct=lambda c, d: tq.Server.direct(s, c, d), seen={})
            self.assertEqual(asyncio.run(tq.Server.order(door, {'c': 'lab', 'i': 'usb', 'b': 710})), (True, 'Listo'))
            self.assertEqual(v.saved['ajuste'], 710)
            v.ask(None, {'ajuste': 700})
            s.fresh()
            self.assertEqual((s.stage()['usb']['aj'], s.stage()['usb']['cb']), (700, False))
            v.state['usb']['cable'] = True                                     # solo cámaras por cable: se guarda aparte
            self.assertTrue(s.direct(c='lab', b=99999)[0])
            self.assertEqual((sent[-1], v.saved['ajuste']), ({'ajusteCable': 3000}, 700))
            s.fresh()
            v.state['usb']['cable'] = True
            self.assertTrue(s.direct(c='lab', b=-450)[0])
            self.assertEqual(sent[-1], {'ajusteCable': -450})
            self.assertFalse(s.direct(c='lab', b='x')[0])

    def test_lips_of_each_microphone(self):
        with tempfile.TemporaryDirectory() as root:
            s, v, sent, token = self.server(root)
            key = token + '-daaaaaa'
            v.ask('tel', {'lista': [{'k': key, 'n': 'Action 4', 't': 'dji', 'b': 1000}]})
            s.fresh()
            mark = s.stage()['c'][0]['i']
            self.assertEqual((s.stage()['c'][0]['lb'], s.stage()['c'][0]['mn']), (0, -3000))
            self.assertTrue(s.direct(c='lab', i=mark, b=-9999)[0])
            self.assertEqual((sent[-1], v.setup()['labios']), ({'labios': {key: -3000}}, {key: -3000}))
            s.fresh()
            self.assertEqual(s.stage()['c'][0]['lb'], -3000)
            self.assertFalse(s.direct(c='lab', i='abcdef', b=50)[0])
            self.assertTrue(s.direct(c='lab', i=mark, b=0)[0])
            self.assertEqual(tq.Video(root).setup()['labios'], {})
            for wrong in ([key], [key, True], ['x', 5], [key, '5'], 'x', [None, 5], [token + '-otra', 5]):
                v.ask('tel', {'labio': wrong})
            self.assertEqual(v.setup()['labios'], {})

    def test_two_by_usb(self):
        with tempfile.TemporaryDirectory() as root:
            s, v, sent, token = self.server(root)
            p3, a5 = ('listo', 'OsmoPocket3', '1-4', 'p3p3p3'), ('listo', 'Action 5', '1-2', 'a5a5a5')
            s.fresh(usb=p3, usb2=a5)
            self.assertEqual(s.direct(c='cab', f='usb2', on=True), (True, 'Prendiendo la cámara por USB 2'))
            self.assertEqual(sent[-1]['puestos'], {token + '-cable-usb2': ['a5a5a5', '1-2']})
            s.fresh(usb=p3, usb2=a5)
            self.assertTrue(s.direct(c='cab', f='usb', on=True)[0])
            s.fresh(usb=p3)                                                    # se zafó la segunda: se sabe cuál falta
            x = s.stage()
            self.assertEqual([(r['f'], r['n'], r['e'], r['on']) for r in x['cb'][:2]], [('usb', 'OsmoPocket3', 'abre', True), ('usb2', 'Action 5', 'no', True)])
            self.assertEqual(len({c['i'] for c in x['c']}), 2)
            for secret in (token, 'a5a5a5', '1-2'):
                self.assertNotIn(secret, json.dumps(x))
            self.assertEqual(tq.Video(root).setup()['puestos'][token + '-cable-usb'], ['p3p3p3', '1-4'])        # se acuerda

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
            s.order({'token': 'k7m2p', 'tipos': {**KINDS, USB2: 'usb2'}, 'registrada': True, 'apagadas': [HDMI], 'buferes': {USB: 200, USB2: 200}, 'iguales': [USB]})
            cable, other = s.cables[:2]
            pair = lambda: {'usb': ('listo', 'Prueba', '1-1'), 'usb2': ('listo', 'Otra', '1-2')}

            async def until(what, seconds=15):
                end = time.monotonic() + seconds
                while not what():
                    self.assertLess(time.monotonic(), end, (cable.fault, cable.why))
                    s.flow()
                    s.tick()
                    await asyncio.sleep(0.01)
            with unittest.mock.patch.dict(os.environ, {'TQ_CABLE': path}):
                jobs = [asyncio.ensure_future(systemd()), *(asyncio.ensure_future(x.run(pair, 0.2)) for x in (cable, other))]
                try:
                    alive = lambda: USB in s.cameras and s.cameras[USB].alive(tq.ms())
                    await until(alive)
                    await until(lambda: s.cameras[USB].fps > 25)
                    await until(lambda: USB2 in s.cameras and s.cameras[USB2].fps > 25)
                    c = s.cameras[USB]
                    self.assertEqual((c.width, c.height, c.wrong), (640, 360, None))
                    self.assertLess(c.clock(tq.ms(), tq.ms()) - tq.ms(), 1)
                    self.assertTrue(-300 < c.base[0] < 300, c.base)             # trae la hora en que se grabó, no la de llegada
                    self.assertEqual(cable.condition(), 'va')
                    kids[0].kill()                                              # truena una: vuelve sola, y la otra sigue
                    both = lambda: all(k in s.cameras and s.cameras[k].alive(tq.ms()) and s.cameras[k].fps > 25 for k in (USB, USB2))
                    await until(lambda: len(kids) > 2 and both() and {cable.condition(), other.condition()} == {'va'})
                    self.assertIsNone(kids[1].poll())
                    s.order({'apagadas': [HDMI, USB]})                          # apagas una: se suelta de verdad y la otra se queda
                    await until(lambda: cable.condition() == 'listo' and sum(k.poll() is None for k in kids) == 1, 5)
                    self.assertEqual((other.condition(), len(kids)), ('va', 3))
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
