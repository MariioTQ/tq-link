"""Pruebas del programa de la Box. Con TQ_APP (orden que arranca el teléfono de prueba) también usa la app real.
La interfaz de red se simula: crearla de verdad necesita Linux con permisos."""
import asyncio
import importlib.util
import json
import os
import shlex
import socket
import struct
import subprocess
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
spec = importlib.util.spec_from_file_location('tq_link', os.path.join(HERE, '..', 'tq-link.py'))
tq = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tq)
DEST = ('203.0.113.12', 5000)
REG = b'\x92\x00' + bytes(256)


class FakeTun:
    """Un par de sockets en lugar de /dev/net/tun."""
    def __init__(self, slot, name):
        self.dev, self.ip = tq.label(slot, name), tq.NET + str(slot)
        self.fd, self.bela = [socket.socket(socket.AF_INET, socket.SOCK_DGRAM) for _ in 'ab']
        for s in (self.fd, self.bela):
            s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 21)
            s.bind(('127.0.0.1', 0))
            s.setblocking(False)
        self.fd.connect(self.bela.getsockname())
        self.bela.connect(self.fd.getsockname())
        self.closed = False

    def read(self):
        return self.fd.recv(65535)

    def write(self, data):
        self.fd.send(data)

    def close(self):
        self.closed = True
        self.fd.close()
        self.bela.close()


class Packets(unittest.TestCase):
    def test_pack(self):
        p = tq.pack(('10.203.78.1', 4000), DEST, b'hola')
        self.assertEqual(tq.checksum(p[:20]), 0)
        self.assertEqual(tq.unpack(p), (4000, DEST, b'hola'))

    def test_garbage(self):
        good = tq.pack(('10.203.78.1', 4000), DEST, b'hola')
        fragment = good[:6] + struct.pack('!H', 0x2000) + good[8:]
        for p in (b'', good[:27], good[:-1], b'\x60' + good[1:], b'\x41' + good[1:], fragment, good[:9] + b'\x06' + good[10:]):
            self.assertIsNone(tq.unpack(p))

    def test_label(self):
        import re
        for name in ('Galaxy S24 Ultra', 'Teléfono de Mario', '📱', ''):
            label = tq.label(8, name)
            self.assertLessEqual(len(label), 15)
            self.assertRegex(label, r'^mob\d+-[A-Za-z0-9]+$')   # el filtro del servicio de Moblink
        self.assertEqual(tq.label(1, 'Galaxy S24'), 'mob01-GalaxyS24')

    def test_agree(self):
        a, b = 1 << 255 | 12345, 1 << 255 | 999
        pa, pb = pow(2, a, tq.PRIME), pow(2, b, tq.PRIME)
        key = tq.agree(a, pb, 'reto', 'tql-uno')
        self.assertEqual(key, tq.agree(b, pa, 'reto', 'tql-uno'))
        self.assertNotEqual(key, tq.agree(b, pa, 'otro', 'tql-uno'))
        self.assertEqual(len(key), 32)
        for bad in (0, 1, tq.PRIME - 1, tq.PRIME, -5):
            self.assertRaises(ValueError, tq.agree, a, bad, 'reto', 'tql-uno')

    def test_envelope(self):
        box, phone = tq.Envelope('k', 'r', 'n'), tq.Envelope('k', 'r', 'n', main=False)
        first = box.wrap({'a': 'ñ'})
        self.assertEqual(phone.read(first), {'a': 'ñ'})
        self.assertRaises(ValueError, phone.read, first)              # repetido
        self.assertRaises(ValueError, box.read, box.wrap({'a': 1}))   # rebotado
        changed = box.wrap({'a': 1})
        changed['tq'] = '{"a":2}'
        self.assertRaises(ValueError, phone.read, changed)


class Feed(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.file = os.path.join(self.dir.name, 'kickfeed')
        self.sent, self.codes = [], {}

    def send(self, url, message, auth=None, timeout=5):
        self.sent.append((url, message, auth))
        code = self.codes.get('ably' if 'ably' in url else 'kf', 200)
        ok = {'ok': True, 'token': 'T', 'exp': 3600000, 'now': 0, 'c': 'tqlb'} if url == tq.KICKFEED else {}
        return code, ok if code == 200 else None

    def message(self, live=True, on=True, s=True):
        return {'v': '1', 'live': live, 'r': [], 'p': [{'n': 'uno', 'on': on, 's': s}]}

    def published(self):
        return [json.loads(m['data']) for u, m, _ in self.sent if u != tq.KICKFEED]

    def linked(self):
        self.assertEqual(tq.link('a' * 36, self.dir.name, self.send), 0)
        self.sent.clear()
        return tq.KickFeed(self.file, self.send)

    def test_sends_nothing_until_linked(self):
        feed = tq.KickFeed(self.file, self.send)
        feed.step(self.message(), 100)
        self.assertEqual(self.sent, [])
        self.linked()
        feed.step(self.message(), 101)   # sin reiniciar el servicio
        self.assertEqual(self.sent[1][0], 'https://rest.ably.io/channels/tqlb/messages')
        self.assertEqual((self.sent[1][1]['name'], self.sent[1][2]), ('st', 'T'))
        tq.link('quitar', self.dir.name)
        self.sent.clear()
        feed.step(self.message(), 200)
        self.assertEqual(self.sent, [])

    def test_pace(self):
        feed = self.linked()

        def count(make, start, seconds):
            self.sent.clear()
            for i in range(seconds):
                feed.step(make(i), start + i)
            return len(self.published())
        self.assertEqual(count(lambda i: self.message(), 0, 60), 12)
        self.assertIn(count(lambda i: self.message(live=False, s=False), 100, 600), (10, 11))
        self.assertLessEqual(count(lambda i: self.message(live=False, on=False, s=False), 800, 1500), 1)
        self.assertLessEqual(count(lambda i: self.message(s=i % 2 == 0), 3000, 60), 20)   # si parpadea, no se dispara

    def test_wrong_token_is_not_retried(self):
        feed = self.linked()
        self.codes['kf'] = 403
        for i in range(500):
            feed.step(self.message(), i)
        self.assertEqual(len(self.sent), 1)
        self.assertEqual(tq.link('b' * 36, self.dir.name, self.send), 1)   # y no se guarda uno malo

    def test_offline_backs_off_and_returns(self):
        feed = self.linked()
        self.codes['ably'] = 0
        for i in range(600):
            feed.step(self.message(), i)
        self.assertLess(len(self.sent), 25)
        self.codes.clear()
        for i in range(600, 725):
            feed.step(self.message(), i)
        self.assertEqual(feed.fails, 0)

    def test_expired_permit_is_renewed(self):
        feed = self.linked()
        for i in range(0, 7200, 5):
            feed.step(self.message(), i)
        self.assertIn(sum(u == tq.KICKFEED for u, _, _ in self.sent), (2, 3))

    def test_bad_text(self):
        for bad in (None, '', 'corto', 'a b' * 20, 'x/y' * 12):
            self.assertEqual(tq.link(bad, self.dir.name, self.send), 1)
        self.assertEqual(self.sent, [])


class Panel(unittest.TestCase):
    """Lo que llega de Kick Feed → TQ Link, sin red: [lines] hace de Ably."""
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.file, self.sent, self.did = os.path.join(self.dir.name, 'kickfeed'), [], []
        with open(self.file, 'w') as f:
            f.write('a' * 36)
        self.server = 5_000_000.0   # la hora de Kick Feed no se parece a la de la Box
        self.orders_channel = 'tqlk'

        def send(url, message, auth=None, timeout=5):
            self.sent.append((url, message))
            return 200, {'ok': True, 'token': 'T', 'exp': (self.server + 3600) * 1000, 'now': self.server * 1000, 'c': 'tqlb',
                         'o': self.orders_channel} if url == tq.KICKFEED else {}
        self.feed = tq.KickFeed(self.file, send)

    def order(self, id='0' * 12, at=0, name='cmd', **d):
        return ['id: x', 'event: message', 'data: ' + json.dumps({'name': name, 'data': json.dumps(dict(d, id=id, at=(self.server + at) * 1000))}), '']

    def hear(self, lines, act=None):
        self.urls = []

        def stream(url):
            self.urls.append(url)
            yield from lines
        self.orders = tq.Orders(self.feed, act or (lambda d: self.did.append(d) or (True, 'Listo')), stream)
        return self.orders.turn()

    def acks(self):
        return [json.loads(m['data']) for u, m in self.sent if m.get('name') == 'ack']

    def test_order(self):
        self.assertEqual(self.hear([':heartbeat', ''] + self.order(c='vin', on=True)), 1)
        self.assertEqual((self.did[0]['c'], self.did[0]['on']), ('vin', True))
        self.assertEqual(self.acks(), [{'id': '0' * 12, 'ok': True, 't': 'Listo'}])
        self.assertTrue(self.feed.hurry)   # y luego luego cuenta cómo quedó
        self.assertIn('channels=tqlk&accessToken=T', self.urls[0])

    def test_repeated_is_done_once_but_answered_twice(self):
        self.hear(self.order(c='tel') * 2)
        self.assertEqual((len(self.did), len(self.acks())), (1, 2))

    def test_ignored(self):
        self.hear(self.order(at=-90, c='tel') + self.order(at=90, c='tel') + self.order(id='../x', c='tel') + self.order(name='st', c='tel') +
                  ['data: {', '', 'data: []', '', 'data: {"name":"cmd","data":"5"}', ''])
        self.assertEqual((self.did, self.acks()), ([], []))

    def test_stops_obeying(self):
        def lines():
            yield from self.order(c='tel')
            tq.link('quitar', self.dir.name)
            yield from self.order(id='1' * 12, c='tel')
        self.hear(lines())
        self.assertEqual(len(self.did), 1)
        self.assertEqual(self.orders.turn(), 5)   # ya ni se conecta

    def test_waits(self):
        self.orders_channel = None
        self.assertEqual(self.hear([]), 300)   # un servidor de antes
        self.feed.orders = 'tqlk'
        self.assertEqual([self.orders.turn() for _ in range(8)], [2, 4, 8, 16, 32, 60, 60, 60])
        self.assertEqual({u.split('/sse')[0] for u in self.urls}, set(tq.LISTEN))
        self.assertGreater(self.hear(['event: error', 'data: {"code":40142}', '']), 1)
        self.assertIsNone(self.feed.token)     # permiso vencido: pide otro

    def test_real_connection(self):
        import http.server
        import threading
        body = ''.join(x + '\n' for x in self.order(c='vin', on=False)).encode()

        class Ably(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass
        with http.server.HTTPServer(('127.0.0.1', 0), Ably) as web:
            threading.Thread(target=web.handle_request, daemon=True).start()
            self.assertEqual(list(tq.stream('http://127.0.0.1:%d/sse' % web.server_port)), body.decode().split('\n')[:-1])

    def test_faster_while_you_watch(self):
        message = {'live': False, 'r': [], 'p': []}
        for watched, count in ((True, 30), (False, 1)):
            self.sent.clear()
            self.feed.last = float('-inf')
            for i in range(60):
                self.feed.step(message, i, watched)
            self.assertEqual(sum(m.get('name') == 'st' for _, m in self.sent), count)

    def test_video_on_air(self):
        """Con varias cámaras, a Kick Feed se le cuenta la que se ve."""
        s = tq.Server(self.dir.name, 0)
        self.assertIsNone(s.incoming())
        s.cameras = {'kbps': 6000, 'alto': 1080, 'fps': 30}
        self.assertEqual(s.incoming(), {'kbps': 6000, 'alto': 1080, 'fps': 30})
        s.video = type('V', (), {'state': {'aire': 'b', 'entradas': [{'k': 'a', 'kbps': 1, 'alto': 2, 'fps': 3}, {'k': 'b', 'kbps': 4000, 'alto': 720, 'fps': 30}]}})()
        self.assertEqual(s.incoming(), {'kbps': 4000, 'alto': 720, 'fps': 30})
        s.video.state['aire'] = None
        self.assertEqual(s.incoming(), {'kbps': 0, 'alto': 0, 'fps': 0})

    def test_stage(self):
        """Lo que se ve y se oye, contado y pedido desde Kick Feed, con el proceso de video de verdad."""
        s = tq.Server(self.dir.name, 0)
        self.assertIsNone(s.report()['escena'])
        v = s.video = tq.Video(self.dir.name)
        self.assertIsNone(s.report()['escena'])               # todavía arranca
        studio, sent, token = tq.Studio(), [], v.saved['token']
        studio.order(v.setup())
        me, keys = 'tql-panel-12345678', [token + '-d1a2b3', token + '-d4e5f6', token + '-dron']

        def tell(m):
            sent.append(m)
            studio.order(m)
            v.hear(studio.report())
        v.tell = tell
        v.hear(studio.report())
        s.seen[me] = {'nombre': 'Poco', 'datos': 0, 'info': {'tqCams': [{'i': 'aa11', 'n': 'Pocket 3', 'on': True}, {'i': 'bb22', 'n': 'Pocket 3', 'on': True}]}}
        v.ask(me, {'lista': [{'k': keys[0], 'n': 'Pocket 3', 't': 'dji'}, {'k': keys[1], 'n': 'Pocket 3', 't': 'dji'},
                             {'k': keys[2], 'n': 'Dron', 't': 'fly', 'on': False}]})

        def comes(*those):
            v.state['entradas'] = [{'k': k, 'ok': True, 'con': True, 'kbps': 6000, 'alto': 1080, 'fps': 30, 'mic': [80, 0, 0, 0, 0]} for k in those]
        go = lambda **d: run_now(s.order(d))
        x = s.report()['escena']
        a, b, dron = (c['i'] for c in x['c'])
        self.assertEqual([(c['n'], c['d'], c['p'], c['on'], c['v']) for c in x['c']],
                         [('Pocket 3', 'aa11', tq.tag(me), True, False), ('Pocket 3', 'bb22', tq.tag(me), True, False), ('Dron', None, tq.tag(me), False, False)])
        text = json.dumps(tq.summary(s.report()), allow_nan=False)
        for secret in (token, me, 'd1a2b3', 'dron'):          # ni la llave de las cámaras ni su dirección salen a internet
            self.assertNotIn(secret, text)
        # Al aire: solo la que está mandando
        self.assertEqual(go(c='aire', i=a), (False, 'Todavía no llega el video de Pocket 3'))
        self.assertEqual(go(c='aire', i=dron), (False, 'Dron está apagada'))
        self.assertFalse(go(c='aire', i='0' * 10)[0])
        comes(keys[0], keys[1])
        self.assertEqual((s.report()['escena']['c'][0]['mi'], go(c='aire', i=a)), (80, (True, 'Pocket 3 entra al aire')))
        self.assertEqual((studio.chosen, s.report()['escena']['e']), (keys[0], a))
        # Recuadro
        comes(keys[0])
        self.assertEqual(go(c='pip', on=True), (False, 'Prende otra cámara para ponerla en el recuadro'))
        comes(keys[0], keys[1])
        self.assertTrue(go(c='pip', on=True)[0])
        p = s.report()['escena']['pip']
        self.assertEqual((p['on'], p['i'], p['tam'], p['esq']), (True, b, 30, 'ad'))
        comes(keys[0], keys[1])
        self.assertFalse(go(c='pip', i=a)[0])                 # ya va en grande
        self.assertTrue(go(c='pip', x=200, y=900, tam=400, forma='circulo', borde=False)[0])
        p = s.report()['escena']['pip']
        self.assertEqual([p[k] for k in ('x', 'y', 'esq', 'forma', 'borde')], [200, 900, None, 'circulo', False])
        comes(keys[0], keys[1])
        self.assertTrue(go(c='aire', i=b)[0])                 # la chica pasa a grande: se intercambian
        self.assertEqual([s.report()['escena'][k] for k in ('e',)] + [s.report()['escena']['pip']['i']], [b, a])
        self.assertFalse(go(c='pip', tam='x')[0])
        # Voz, ajustes y tapa
        self.assertEqual(go(c='voz', i=a)[0:2], (True, 'Se oye siempre Pocket 3'))
        self.assertEqual(s.report()['escena']['vz'], a)
        self.assertFalse(go(c='voz', i='usb')[0])
        self.assertTrue(go(c='voz', i='')[0])
        self.assertEqual((s.report()['escena']['vz'], studio.voice), (None, None))
        self.assertTrue(go(c='aj', k='respaldo', on=False)[0])
        self.assertIs(s.report()['escena']['aj']['respaldo'], False)
        self.assertFalse(go(c='aj', k='token', on=True)[0])
        self.assertTrue(go(c='tapa', on=True)[0])
        self.assertIn(s.report()['escena']['tapa'], (1, 2))
        self.assertTrue(go(c='tapa', on=False)[0])
        # Si el proceso de video se queda callado no se inventa nada, y un dato raro no tumba el reporte
        v.state['muestra'] -= 5000
        self.assertEqual((s.report()['escena'], go(c='aire', i=a)[0]), ({'sal': 'averia', 'c': []}, False))
        v.state['muestra'] += 5000
        v.state['recuadro'] = 7
        self.assertIsNone(s.report()['escena'])

    def test_cams(self):
        self.assertIsNone(tq.cams(None))
        self.assertEqual(tq.cams([{'i': 'ab12', 'n': '<b>Pocket\n', 'on': 1, 's': 5, 'l': 'x', 'b': 300}, {'i': 'AA:BB:CC'}, 7]),
                         [{'i': 'ab12', 'n': 'b Pocket', 'on': False, 's': '', 'l': '', 'b': None}])


def run_now(work):
    return asyncio.new_event_loop().run_until_complete(work)


class Networks(unittest.TestCase):
    def test_all(self):
        with tempfile.TemporaryDirectory() as root:
            net, proc = os.path.join(root, 'net'), os.path.join(root, 'proc')

            def put(*path, text):
                file = os.path.join(root, *path)
                os.makedirs(os.path.dirname(file), exist_ok=True)
                with open(file, 'w') as f:
                    f.write(str(text))
            devs = ['enP3p49s0', 'enP4p65s0', 'wlan0', 'ap0', 'wwan0', 'mob1-Chamoy', 'mob01-Galaxy']

            def sent(**kw):
                for d in devs:
                    put('net', d, 'statistics', 'tx_bytes', text=kw.get(d[:4], 1000))
            sent()
            os.makedirs(os.path.join(net, 'wlan0', 'wireless'))
            put('proc', '1', 'comm', text='systemd')
            put('proc', 'net', text='')
            table = [{'dst': 'default', 'dev': d} for d in devs if d != 'ap0'] + [
                {'dst': 'default', 'dev': 'wlan0', 'table': '101'}, {'dst': 'default', 'dev': 'yanoexiste'}, {'type': 'unreachable', 'dst': 'default'},
                {'type': 'local', 'dst': '192.168.7.9', 'dev': 'wlan0', 'table': 'local'}, {'dst': '10.0.0.0/24', 'dev': 'ap0'}]
            nets = tq.Nets(lambda: table, net, proc)
            r = nets.read(100)
            self.assertFalse(nets.live)
            self.assertEqual([(x['ti'], x['n'], x['u'], x['m']) for x in r],
                             [('wifi', 'WiFi', False, 0), ('ethernet', 'Cable 1', False, 0), ('ethernet', 'Cable 2', False, 0),
                              ('datos', 'Módem', False, 0), ('moblink', 'Chamoy', False, 0)])
            put('proc', '77', 'comm', text='srtla_send\n')
            nets.read(116)
            self.assertTrue(nets.live)
            sent(wlan=1000 + 4 * 750000, mob1=1000 + 4 * 250000)   # por el WiFi: 6 Mbps, 4 de ellos hacia un teléfono de TQ Link
            self.assertIs(nets.read(118), nets.list)   # todavía no toca
            r = {x['n']: (x['u'], x['m']) for x in nets.read(120, {'192.168.7.9': 500000})}
            self.assertEqual((r['WiFi'], r['Chamoy'], r['Cable 1']), ((True, 2.0), (True, 2.0), (False, 0)))
            out = tq.summary({'version': '1', 'transmitiendo': False, 'telefonos': []}, nets.list, nets.live)
            self.assertTrue(out['live'])
            self.assertNotIn('192.168', json.dumps(out))
            self.assertEqual(tq.KickFeed.pace(out), 5)
            self.assertEqual(tq.KickFeed.pace(dict(out, live=False)), 60)
            sent(wlan=5)   # la interfaz se reinició: no sale una cifra absurda
            self.assertEqual(nets.read(130)[0]['m'], 0)


def rtmp(size=None, name='live', app='publish', video=True):
    stream = '' if size is None else ('<stream><name>%s</name><bytes_in>%d</bytes_in>%s</stream>' % (
        name, size, '<meta><video><width>1920</width><height>1080</height><frame_rate>30.00</frame_rate></video></meta>' if video else ''))
    return ('<?xml version="1.0"?><rtmp><server><application><name>%s</name><live>%s</live></application></server></rtmp>' % (app, stream)).encode()


class Cams(unittest.TestCase):
    def cards(self, *args):
        self.asked.append(args)
        if 'device' in args and 'show' not in args:
            return ['wlan0:wifi:connected:u-casa', 'wlan1:wifi:connected:u-box', 'wlan2:wifi:disconnected:', 'eth0:ethernet:connected:u-cable', 'lo:loopback:unmanaged:']
        return {'u-casa': ['Casa: 5G ñ', 'infrastructure'], 'u-box': ['BELABOX', 'ap'],
                'wlan0': ['192.168.1.114/24 | 192.168.1.9/24'], 'wlan1': ['10.42.0.1/24']}[args[-1]]

    def setUp(self):
        self.asked, self.xml = [], rtmp()
        self.cams = tq.Cameras(self.cards, lambda: self.xml, {'wlan0': 5, 'wlan1': 2.4}.get)

    def test_the_box_hotspot_goes_first(self):
        r = self.cams.read(100)
        self.assertEqual(r['redes'], [{'ssid': 'BELABOX', 'ip': '10.42.0.1', 'propio': True, 'ghz': 2.4},
                                      {'ssid': 'Casa: 5G ñ', 'ip': '192.168.1.114', 'propio': False, 'ghz': 5}])
        self.assertIsNone(tq.band('no-existe'))
        self.assertEqual(tq.air('no-existe'), {})
        self.assertEqual((r['puerto'], r['ruta'], r['kbps']), (1935, 'publish/live', 0))
        asked = len(self.asked)
        self.cams.read(110)
        self.assertEqual(len(self.asked), asked)       # no se pregunta por el WiFi a cada rato
        self.assertNotIn('secrets', str(self.asked))   # y la clave nunca se lee

    def test_reads_how_the_wifi_is(self):
        with tempfile.NamedTemporaryFile('w', suffix='.txt', delete=False) as f:
            f.write('Inter-| sta-|   Quality        |   Discarded packets\n face | tus | link level noise |  nwid\n'
                    ' wlan0: 0000   54.  -56.  -256        0      0\n  ap0: 0000    0.    0.  -256        0      0\n usb1: 0000   70.  197.  0   0\n rara: x\n')
        self.addCleanup(os.remove, f.name)
        real = tq.fcntl.ioctl
        self.addCleanup(setattr, tq.fcntl, 'ioctl', real)
        for disabled, saves in ((0, True), (1, False)):
            tq.fcntl.ioctl = lambda fd, code, data: data[:16] + struct.pack('=iBBH8x', 0, 0, disabled, 0)
            self.assertEqual([tq.air(x, f.name) for x in ('wlan0', 'ap0', 'usb1', 'rara')],
                             [{'dbm': -56, 'ahorro': saves}, {'ahorro': saves}, {'dbm': -59, 'ahorro': saves}, {'ahorro': saves}])

    def test_notices_a_new_address_right_away(self):
        here, seen = {'wlan0': '192.168.1.114'}, {'wlan0': ['192.168.1.114/24'], 'wlan1': ['10.42.0.1/24'], 'state': 'connected'}

        def cards(*args):
            self.asked.append(args)
            if 'device' in args and 'show' not in args:
                return ['wlan0:wifi:%s:u-casa' % seen['state']]
            return seen[args[-1]] if args[-1] in seen else ['casa', 'infrastructure']
        cams = tq.Cameras(cards, lambda: self.xml, lambda dev: 5, lambda dev: {}, places=lambda: dict(here))
        ips = lambda now: [n['ip'] for n in cams.read(now, False)['redes']]
        self.assertEqual(ips(0), ['192.168.1.114'])
        asked = len(self.asked)
        self.assertEqual((ips(2), ips(14), len(self.asked)), (['192.168.1.114'], ['192.168.1.114'], asked))
        here.clear()                                    # se apagó el hotspot
        seen['state'] = 'disconnected'
        self.assertEqual(ips(15), [])
        here['wlan0'], seen['state'] = '192.168.191.23', 'connecting (getting IP configuration)'
        self.assertEqual(ips(17), [])                   # ya tiene dirección, pero NetworkManager todavía no lo dice
        seen['state'], seen['wlan0'] = 'connected', ['192.168.191.23/24']
        self.assertEqual(ips(19), ['192.168.191.23'])
        # Si NetworkManager nunca la da por buena no se le pregunta a cada rato
        here['wlan0'], before = '192.168.191.99', len(self.asked)
        seen['state'] = 'disconnected'
        for now in range(20, 80):
            cams.read(now, False)
        self.assertLess(len(self.asked) - before, 12)
        self.assertIsInstance(tq.places(), dict)
        self.assertEqual(tq.places('/no/existe'), {})

    @unittest.mock.patch.object(tq.socket, 'if_nametoindex', lambda dev: {'wlan0': 2, 'wlan1': 3, 'terco': 4}[dev])
    def test_the_wifi_stays_awake_only_if_asked(self):
        saves, orders, want, diary = {'wlan0': True, 'wlan1': True}, [], [False], []

        def power(device, saving):
            orders.append((device, saving))
            if device != 'terco':
                saves[device] = saving
        cams = tq.Cameras(self.cards, lambda: self.xml, lambda dev: 5, lambda dev: {'ahorro': saves[dev]}, power, lambda: want[0])
        tq.log.heard = diary.append
        self.addCleanup(setattr, tq.log, 'heard', None)
        seen = lambda now: {n['propio']: n.get('ahorro') for n in cams.read(now, False)['redes']}
        self.assertEqual(seen(0), {True: None, False: True})    # el que crea la Box no se duerme: ella lo mantiene
        self.assertEqual(seen(20), {True: None, False: True})
        self.assertFalse(orders)                                # si no lo pides no se toca nada
        want[0] = True
        self.assertEqual(seen(21), {True: None, False: False})  # luego luego, y el WiFi que crea la Box ni se toca
        self.assertEqual(orders, [('wlan0', False)])
        seen(40)
        self.assertEqual(len(orders), 1)
        saves['wlan0'] = True                                   # se reconectó y el sistema se lo volvió a poner
        self.assertEqual(seen(60), {True: None, False: False})
        self.assertEqual((len(orders), len(diary)), (2, 1))
        want[0] = False
        self.assertEqual(seen(61), {True: None, False: True})   # queda como estaba
        self.assertEqual(orders[-1], ('wlan0', True))
        seen(80)
        self.assertEqual(len(orders), 3)
        # Si ya venía sin ahorro, prender y apagar la opción no debe activarlo.
        saves['wlan0'], want[0] = False, True
        cams = tq.Cameras(self.cards, lambda: self.xml, lambda dev: 5, lambda dev: {'ahorro': saves[dev]}, power, lambda: want[0])
        seen(0)
        self.assertEqual(len(orders), 3)
        want[0] = False
        self.assertEqual(seen(1), {True: None, False: False})
        self.assertEqual(len(orders), 3)
        # Una antena que no se deja: se dice la verdad y no se apunta como hecho
        saves['terco'], want[0] = True, True
        with tempfile.NamedTemporaryFile('w') as f:
            f.write('terco: 0000 54. -56. -256 0 0\n')
            f.flush()
            cams.asked = True
            self.assertEqual(cams.signals(f.name), [{'ghz': 5, 'ahorro': True}])
        self.assertEqual(len(diary), 1)
        # Lo que se le manda al sistema, y sin permiso no pasa nada
        real, sent = tq.fcntl.ioctl, []
        self.addCleanup(setattr, tq.fcntl, 'ioctl', real)
        tq.fcntl.ioctl = lambda fd, code, data: sent.append((code, len(data), data[:5], data[21]))
        tq.power('wlan0', False), tq.power('wlan0', True)
        self.assertEqual(sent, [(0x8B2C, 32, b'wlan0', 1), (0x8B2C, 32, b'wlan0', 0)])
        tq.fcntl.ioctl = real
        tq.power('no-existe', False)

    def test_restore_only_the_wifi_that_was_changed_even_after_a_restart(self):
        for change in ('same', 'new usb', 'reboot'):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as folder:
                saves = {'wlan0': True, 'wlan1': False}
                indices = {'wlan0': 2, 'wlan1': 3}
                want, boot = [True], ['boot1']
                def receiver():
                    return tq.Cameras(places=lambda: {'wlan0': '10.0.0.2', 'wlan1': '10.0.0.3'},
                                      nets=lambda: {d: ('prueba', False, 5) for d in saves}, band=lambda dev: 5,
                                      air=lambda dev: {'ahorro': saves[dev]}, power=saves.__setitem__, awake=lambda: want[0])
                with unittest.mock.patch.dict(os.environ, STATE_DIRECTORY=folder), \
                     unittest.mock.patch.object(tq, 'this_boot', lambda: boot[0]), \
                     unittest.mock.patch.object(tq.socket, 'if_nametoindex', indices.__getitem__):
                    receiver().read(0, False)
                    self.assertEqual(saves, {'wlan0': False, 'wlan1': False})
                    if change == 'new usb':
                        indices['wlan0'] = 4
                    if change == 'reboot':
                        boot[0] = 'boot2'
                    cams = receiver()
                    cams.read(1, False)
                    want[0] = False
                    cams.read(2, False)
                    self.assertEqual(saves, {'wlan0': change == 'same', 'wlan1': False})

    def test_asks_the_kernel_before_networkmanager(self):
        here = {'wlan0': '192.168.43.7', 'wlan1': '192.168.43.9', 'wlan2': '10.42.0.1', 'wlan3': '10.0.0.5'}
        nets = {'wlan0': ('POCO ñ', False, 5), 'wlan1': ('POCO ñ', False, None), 'wlan2': ('BELABOX', True, 2.4), 'wlan9': ('sin dirección', False, 5)}
        saves, diary = {'wlan0': True, 'wlan1': False, 'wlan2': True}, []
        tq.log.heard = diary.append
        self.addCleanup(setattr, tq.log, 'heard', None)
        cams = tq.Cameras(self.cards, band=lambda dev: 5, air=lambda dev: {'ahorro': saves[dev]}, places=lambda: here, nets=lambda: nets)
        found = cams.read(0, False)
        # Primero la que crea la Box. Con dos antenas en la misma red, la que no se duerme.
        self.assertEqual([(n['ssid'], n['ip'], n['propio']) for n in found['redes']],
                         [('BELABOX', '10.42.0.1', True), ('POCO ñ', '192.168.43.9', False), ('POCO ñ', '192.168.43.7', False)])
        self.assertEqual([n['ghz'] for n in found['redes']], [2.4, 5, 5])
        self.assertFalse(self.asked)                    # a NetworkManager ni se le pregunta
        self.assertEqual(len(diary), 3)
        cams.read(20, False)
        self.assertEqual(len(diary), 3)                 # qué antena es se anota una vez
        nets.clear()                                    # un controlador que no le contesta al kernel
        self.assertEqual([n['ip'] for n in cams.read(40, False)['redes']], ['10.42.0.1', '192.168.1.114'])
        self.assertEqual((tq.antenna('wlan0'), tq.antenna('wlx00c0cab1c2d3')), ('wlan0', 'wlx…d3'))
        self.assertIsNone(tq.maker('no-existe'))
        self.assertIsInstance(tq.nets(), dict)

    def test_tells_the_country_only_if_needed(self):
        for allowed, helps in (('si', True), ('pais', True), ('pais', False)):
            with self.subTest(allowed=allowed, helps=helps):
                can, place, told, diary = {'crea': True, 'cinco': allowed}, [None], [], []

                def settle(code):
                    told.append(code)
                    if helps:
                        can['cinco'] = 'si'
                    return helps
                with unittest.mock.patch.object(tq, 'log', lambda text, *_: diary.append(text)):
                    cams = tq.Cameras(self.cards, band=lambda dev: 5, air=lambda dev: {}, places=lambda: {'wlan0': '192.168.43.7'},
                                      nets=lambda: {'wlan0': ('POCO', False, 5)}, creates=lambda dev: dict(can), country=lambda: place[0],
                                      settle=settle, antennas=lambda: ['wlan0', 'wlan1'])
                    seen = lambda now: cams.read(now, False)['redes'][0]['cinco']
                    self.assertEqual((seen(0), told), (allowed, []))        # sin que lo pidas no se toca nada
                    place[0] = 'MX'
                    self.assertEqual(seen(1), 'si' if helps else 'pais')    # luego luego
                    for now in range(2, 90):
                        cams.read(now, False)
                    self.assertEqual(told, ['MX'] if allowed == 'pais' else [])     # una vez, aunque no sirva
                    self.assertEqual([x for x in diary if 'país' in x], ['Se le dijo al WiFi en qué país está: MX' + ('' if helps else '. No lo aceptó')] if told else [])

    def test_talks_to_the_kernel(self):
        def field(kind, data):
            return struct.pack('=HH', 4 + len(data), kind) + data + bytes(-len(data) % 4)

        def message(kind, turn, body, flags=0):
            return struct.pack('=IHHII', 16 + len(body), kind, flags, turn, 0) + body + bytes(-len(body) % 4)
        head = b'\1\1\0\0'
        group = field(1, field(1, b'config\0') + field(2, struct.pack('=I', 6))) + field(2, field(1, b'scan\0') + field(2, struct.pack('=I', 7)))
        test, sent = self, []

        class Fake:
            answers, options, closed = [], [], ()

            def __init__(self, *kind):
                test.assertEqual(kind, (tq.socket.AF_NETLINK, tq.socket.SOCK_RAW, 16))

            def send(self, data):
                sent.append(data)
                turn = struct.unpack_from('=I', data, 8)[0]
                if data[16] == 3:
                    self.answers = [message(28, turn, head + field(1, struct.pack('=H', 28)) + field(7, group))]
                elif data[16] == 1:
                    modes = field(2, b'') + (field(3, b'') if data[-4:] != b'\7\0\0\0' else b'')
                    channel = lambda n, mhz, *no: field(n, field(1, struct.pack('=I', mhz)) + b''.join(field(k, b'') for k in no))
                    five = channel(0, 5170, 2) + channel(1, 5180, *Fake.closed) + channel(2, 5745)
                    bands = field(0, field(1, channel(0, 2412))) + (field(1, field(1, five)) if data[-4:] != b'\x08\0\0\0' else b'')
                    self.answers = [message(28, turn, head + field(1, data[-4:]) + field(32 | 0x8000, modes) + field(22, bands))]
                elif data[16] == 17:
                    one = lambda n, *level: message(28, turn, head + field(3, data[-4:]) + field(6, bytes([2, 0, 0, 0, 0, n]))
                                                    + field(21, field(1, bytes(4)) + b''.join(field(7, struct.pack('=b', x)) for x in level)), 2)
                    self.answers = [one(9, -61) + one(10) + message(3, turn, bytes(4), 2)]
                elif data[16] == 5 and data[4:8] == struct.pack('=HH', 28, 1):
                    self.answers = [message(28, turn, head + field(3, data[-4:]) + field(1, struct.pack('=I', data[-4] + 4)))]
                elif data[16] == 5:
                    one = lambda n, name, mode, *ssid: message(28, turn, head + field(3, struct.pack('=I', n)) + field(4, name + b'\0') + (field(38, struct.pack('=I', 5180)) if mode == 3 else b'')
                                                               + field(5, struct.pack('=I', mode)) + b''.join(field(52, s) for s in ssid), 2)
                    self.answers = [one(2, b'wlan0', 2, 'Casa ñ'.encode()) + one(3, b'wlan1', 2) + one(4, b'ap0', 3, b'BELABOX'),
                                    one(5, b'wlan2', 2, b'\xff\xfe') + one(6, b'mon0', 6, b'x') + message(3, turn, bytes(4), 2)]
                else:
                    self.answers = [message(28, turn + 50, head), message(2, turn, struct.pack('=i', -95 if data[-4:] == b'\3\0\0\0' else 0) + data[:16])]

            def recv(self, size):
                return self.answers.pop(0)

            def setsockopt(self, *a):
                self.options.append(a)
            bind = settimeout = close = lambda self, *a: None
        with unittest.mock.patch.object(tq.socket, 'socket', Fake):
            with tq.Radio(b'scan') as r:
                self.assertEqual(r.family, 28)
                self.assertEqual(Fake.options, [(270, 1, struct.pack('=I', 7))])
                self.assertEqual(r.nets(), {'wlan0': ('Casa ñ', False, None), 'ap0': ('BELABOX', True, 5)})
                with unittest.mock.patch.object(tq.socket, 'if_nametoindex', {'wlan0': 2, 'wlan1': 3, 'wlan2': 4}.get):
                    self.assertEqual([r.creates(d) for d in ('wlan0', 'wlan1', 'wlan2')], [{'crea': True, 'cinco': 'si'}, {}, {'crea': True, 'cinco': 'no'}])
                    for Fake.closed in ((2,), (3,)):        # el primero que usaría NetworkManager está cerrado, aunque 5745 no
                        self.assertEqual(r.creates('wlan0')['cinco'], 'pais')
                    self.assertEqual(r.guests('wlan0'), {'020000000009': -61, '02000000000a': None})
                    with open(os.path.join(tempfile.mkdtemp(), 'arp'), 'w') as f:
                        f.write('IP address HW type Flags HW address Mask Device\n10.42.0.21 0x1 0x2 02:00:00:00:00:09 * ap0\n'
                                '10.42.0.22 0x1 0x2 02:00:00:00:00:09 * wlan0\n10.42.0.23 0x1 0x0 00:00:00:00:00:00 * ap0\n')
                    with unittest.mock.patch.object(tq.socket, 'if_nametoindex', {'ap0': 4}.get):
                        self.assertEqual(tq.guests(f.name), {'10.42.0.21': ('ap0', '020000000009', -61)})
                r.country('MX')
                self.assertEqual(sent[-1][4:8] + sent[-1][16:], struct.pack('=HHBBHHH4s', 28, 5, 27, 1, 0, 7, 33, b'MX'))
                r.stop(2)
                self.assertEqual(sent[-1][4:8] + sent[-1][16:], struct.pack('=HHBBHHHI', 28, 5, 114, 1, 0, 8, 3, 2))
                with self.assertRaises(OSError) as e:
                    r.stop(3)
                self.assertEqual(e.exception.errno, tq.errno.EOPNOTSUPP)
                r.s.answers = [message(28, 0, b'\x21\1\0\0' + field(3, struct.pack('=I', 2))) + message(28, 0, b'\x07\1\0\0'), b'roto',
                               message(28, 0, b'\x23\1\0\0' + field(3, struct.pack('=I', 2)))]
                r.s.answers.append(message(28, 0, b'\x30\1\0\0' + field(3, struct.pack('=I', 3)) + field(54, struct.pack('=H', 4)) + field(71, b'')))
                heard = r.heard()
                self.assertEqual([next(heard)[:2], next(heard)[:2]], [(33, 2), (35, 2)])
                what, index, more = next(heard)
                s = tq.Searches()
                s.name = {3: 'wlan1'}.get
                s.left(index, more), s.left(index, {54: b'\4\0'}), s.left(index, {}), s.left(9, more)
                self.assertEqual((what, s.news(0)), (48, ['wlan1 se salió de su WiFi: la sacó el aparato que da el WiFi (llevaba rato sin oírla, motivo 4)',
                                                          'wlan1 se salió de su WiFi: la soltó la Belabox: dejó de oír el WiFi (motivo 4)',
                                                          'wlan1 se salió de su WiFi: la soltó la Belabox (motivo 0)']))
            with self.assertRaises(KeyError):
                tq.Radio(b'otra')

    def test_watches_when_the_box_looks_for_other_networks(self):
        s, orders, links, clock = tq.Searches(), [], {'wlan0', 'wlan1'}, [1000]
        s.name = {2: 'wlan0', 3: 'wlan1', 4: 'wlan2'}.get
        s.linked = links.__contains__
        s.busy = lambda: ['192.168.43.7']
        here = {'wlan0': '192.168.43.7', 'wlan1': '192.168.43.9', 'wlan2': '10.0.0.5'}
        stop = types.SimpleNamespace(stop=orders.append)

        def hear(what, index, at, by=stop):
            clock[0] = at
            s.hear(what, index, by)
        with unittest.mock.patch.object(tq, 'ms', lambda: clock[0]), unittest.mock.patch.object(tq, 'places', lambda: here):
            hear(33, 2, 1000)
            hear(34, 2, 4200)
            self.assertEqual((s.total, orders), (1, []))                      # si no lo pides, solo se anota
            self.assertEqual(s.during(2000, 5000), [('wlan0', 3200)])
            self.assertEqual((s.during(4600, 9000), s.during(0, 900)), ([], []))
            self.assertEqual(s.news(5000), ['wlan0 salió a buscar otras redes 3.2 s'])
            hear(33, 4, 6000), hear(34, 4, 6500)                              # por esa antena no entra ninguna cámara
            hear(33, 9, 6000), hear(34, 3, 6500)                              # una que ya no está, y un final sin principio
            self.assertEqual((s.total, s.news(400000)), (1, []))
            s.avoid = True
            hear(33, 3, 401000), hear(35, 3, 401040)
            self.assertEqual((orders, s.news(401100)), ([3], ['wlan1 iba a buscar otras redes y se evitó']))
            hear(33, 3, 431000), hear(35, 3, 431040), hear(33, 3, 461000), hear(35, 3, 461040)
            self.assertEqual(s.news(462000), [])                              # sin llenar la bitácora
            self.assertEqual(s.news(702000), ['wlan1 iba a buscar otras redes y se evitó (2 veces)'])
            links.clear()                                                     # perdió su red: tiene que buscarla
            hear(33, 2, 710000), hear(34, 2, 713000)
            self.assertEqual(len(orders), 3)
            links.add('wlan0')

            def refuse(index):
                orders.append(index)
                raise OSError(tq.errno.EOPNOTSUPP, 'no')
            no = types.SimpleNamespace(stop=refuse)
            hear(33, 2, 800000, no), hear(34, 2, 803000, no), hear(33, 2, 900000, no)
            self.assertEqual(len(orders), 4)                                  # a la antena que no sabe no se le insiste
            self.assertEqual(s.news(1100000), ['wlan0 no sabe dejar de buscar otras redes', 'wlan0 salió a buscar otras redes 3.0 s'])
            self.assertEqual(s.during(901000, 902000), [('wlan0', 2000)])     # la que sigue en curso también cuenta
        self.assertFalse(tq.Searches.linked('no-existe'))
        self.assertIsNone(tq.Searches.name(999999))

    def test_says_why_the_video_stopped(self):
        searches = tq.Searches()
        s = tq.Stops(searches)
        s.add('d1', -60000, -58000)
        self.assertEqual(s.look(-50000, 1), 'Dejó de llegar video de d1 2.0 s')      # sin poder escuchar a la antena no se afirma nada
        searches.ready = True
        s.add('d1', 0, 900)                             # una pausa corta no se anota
        self.assertIsNone(s.look(5000, 2))
        s.add('d1', 10000, 13400), s.add('d2', 10100, 13000)
        self.assertIsNone(s.look(14000, 2))             # espera por si sigue
        self.assertEqual(s.look(16000, 2), 'Dejó a la vez de llegar video de d1 3.4 s y d2 2.9 s. La Belabox no registró búsquedas en ese lapso')
        self.assertIsNone(s.look(17000, 2))
        s.add('d1', 20000, 22000), s.add('d1', 24000, 25100)
        self.assertIsNone(s.look(29000, 2))             # tampoco llena la bitácora
        searches.done.append(('wlan0', 19900, 22100, False))
        self.assertEqual(s.look(32000, 2), 'Dejó de llegar video de d1 2.0 s, ahora llega video de al menos otra cámara (y otra vez). '
                                           'En ese momento buscaba otras redes: wlan0 (2.2 s)')
        s.add('d1', 60000, 62000)
        self.assertEqual(s.look(70000, 1), 'Dejó de llegar video de d1 2.0 s. La Belabox no registró búsquedas en ese lapso')

    def test_another_antenna_takes_over(self):
        A, B, CAM, DOOR = '192.168.43.7', '192.168.43.9', '192.168.43.21', '192.168.43.1'
        for case in ('deaf', 'gone', 'wrong way back', 'camera', 'hotspot', 'fine', 'not asked', 'lost answer', 'one antenna'):
            with self.subTest(case=case):
                d, clock, heard, moves, greets = tq.Detours(), [10000], [10000], [], []
                near = {'wlan0': A, 'wlan1': B}
                if case in ('gone', 'one antenna'):
                    near.pop('wlan0' if case == 'gone' else 'wlan1')
                back = 'wlan1' if case in ('gone', 'wrong way back') else 'wlan0'
                reach = {'camera': set(), 'hotspot': set(), 'fine': {'wlan0', 'wlan1'}, 'wrong way back': {'wlan0'}, 'one antenna': set()}.get(case, {'wlan1'})
                doors = set() if case in ('hotspot', 'one antenna') else set(near)
                asked = []

                def ask(up, peer, by):
                    asked.append(peer)
                    clock[0] += 350
                    return set(reach) | ({'wlan0'} if case == 'lost answer' and len(asked) == 2 else set()), doors & set(by)
                d.links = lambda: [('d1', A, CAM, heard[0])]
                d.around = lambda own, peer: (near, 'wlan0' if A in near.values() else None, back)
                d.ask, d.greet = ask, lambda *a: greets.append(a)
                d.move = lambda own, peer, device: (moves.append(device), d.over.update({(own, peer): (device, clock[0])}))
                d.allowed = case != 'not asked'
                with unittest.mock.patch.object(tq, 'ms', lambda: clock[0]), unittest.mock.patch.object(tq.Searches, 'linked', lambda dev: True), \
                     unittest.mock.patch.object(tq, 'gateways', lambda: dict.fromkeys(near, DOOR)):
                    clock[0] = 10300
                    d.turn()
                    self.assertEqual(asked, [])                         # un tropiezo no es una parada
                    clock[0] = 10500
                    d.turn()
                    first = len(asked)
                    d.turn()
                    self.assertEqual(len(asked), first)                 # no pregunta sin parar
                    told, said = list(d.news()), d.during(10000, clock[0])
                    self.assertEqual(moves, {'deaf': ['wlan1'], 'gone': ['wlan1'], 'wrong way back': ['wlan0']}.get(case, []))
                    self.assertEqual(said, {
                        'deaf': 'La antena wlan0 no alcanzaba a la cámara y wlan1 sí', 'not asked': 'La antena wlan0 no alcanzaba a la cámara y wlan1 sí',
                        'gone': 'La antena por la que entraba se quedó sin WiFi y wlan1 sí alcanzaba a la cámara',
                        'wrong way back': 'Se le contestaba por wlan1, que no la alcanzaba', 'camera': 'El hotspot contestaba y la cámara no',
                        'hotspot': 'La Belabox no alcanzaba ni al hotspot ni a la cámara', 'one antenna': 'La Belabox no alcanzaba ni al hotspot ni a la cámara',
                    }.get(case, 'La cámara sí contestaba'))
                    self.assertEqual(told, ['d1 sigue por la antena %s: %s dejó de alcanzarla' % (moves[0], 'la otra' if case == 'gone' else back)] if moves else [])
                    self.assertEqual((d.total, bool(greets)), (len(moves), case in ('fine', 'lost answer')))
                    if case == 'fine':
                        clock[0] = 14000                                # contestaba, pero tardó en volver a mandar
                        heard[0] = 14000
                        d.turn()
                        self.assertEqual(d.during(10000, 14000), 'La cámara sí contestaba. La cámara ya contestaba y tardó otros 3.1 s en mandar')
                        self.assertEqual(d.stuck, {})

    def test_a_camera_in_the_own_wifi(self):
        OWN, CAM = '10.42.0.1', '10.42.0.21'
        here = {'aa': -83}
        for case, text in (('far', 'La cámara no contestaba (su última señal: -83 dBm)'), ('left', 'La cámara se salió del WiFi de la Belabox (su última señal: -80 dBm)'),
                           ('unknown', 'La cámara no contestaba')):
            with self.subTest(case=case):
                d, clock = tq.Detours(), [10000]
                d.links = lambda: [('d1', OWN, CAM, 10000)]
                d.signal = {CAM: ('ap0', 'aa', -80)}
                d.staying = lambda device: {'far': here, 'left': {}, 'unknown': None}[case]
                d.around = lambda own, peer: ({'ap0': OWN}, 'ap0', 'ap0')
                d.ask = lambda up, peer, by: (set(), set())
                with unittest.mock.patch.object(tq, 'ms', lambda: clock[0]), unittest.mock.patch.object(tq.Searches, 'linked', lambda dev: True), \
                     unittest.mock.patch.object(tq, 'gateways', dict):
                    clock[0] = 10500
                    d.turn()
                    self.assertEqual(d.during(10000, 10500), text)

    def test_takeover_is_undone(self):
        A, B, CAM, OTHER = '192.168.43.7', '192.168.43.9', '192.168.43.21', '192.168.43.22'
        d, orders, links, clock = tq.Detours(), [], [('d1', A, CAM, 0), ('d2', A, OTHER, 0)], [0]
        d.links = lambda: [(n, o, p, clock[0]) for n, o, p, _ in links]
        d.around = lambda own, peer: ({'wlan1': B}, None, 'wlan1')
        d.touch = lambda *a: None
        with unittest.mock.patch.object(tq, 'ip', lambda *a, must=True: orders.append(' '.join(a)) or True), \
             unittest.mock.patch.object(tq.time, 'sleep', lambda s: None), unittest.mock.patch.object(tq, 'ms', lambda: clock[0]):
            d.move(A, CAM, 'wlan1'), d.move(A, OTHER, 'wlan1'), d.move(A, CAM, 'wlan1')
            self.assertEqual([x for x in orders if x.startswith('rule')], ['rule add from %s to %s lookup 7789 pref 90' % (A, p) for p in (CAM, OTHER)])
            self.assertIn('addr add %s/32 dev wlan1 noprefixroute' % A, orders)
            orders.clear()
            clock[0] = 100000
            d.turn()
            self.assertEqual((orders, len(d.over)), ([], 2))            # mientras las cámaras sigan ahí no se toca
            links.clear()
            clock[0] = 159000
            d.turn()
            self.assertEqual(orders, [])                                # pudo ser un corte: que regrese a la misma dirección
            clock[0] = 161000
            d.turn()
            self.assertEqual(orders, ['rule del from %s to %s lookup 7789' % (A, CAM), 'route del %s/32 table 7789' % CAM,
                                      'rule del from %s to %s lookup 7789' % (A, OTHER), 'route del %s/32 table 7789' % OTHER, 'addr del %s/32 dev wlan1' % A])
            self.assertEqual(d.over, {})

    def test_takeover_expires_per_camera_and_releases_only_its_alias(self):
        own, a, b = '192.168.43.7', '192.168.43.21', '192.168.43.22'
        d, orders = tq.Detours(), []
        d.around = lambda *_: ({}, 'wlan0', 'wlan0')
        d.greet = lambda *_: None
        d.links = lambda: [('d2', own, b, tq.ms())]
        with unittest.mock.patch.object(tq, 'ip', lambda *args, **kw: orders.append(' '.join(args)) or True), \
             unittest.mock.patch.object(tq, 'ms', return_value=100000):
            d.move(own, a, 'wlan1')
            d.move(own, b, 'wlan1')
            d.over[own, a] = 'wlan1', 0
            orders.clear()
            d.turn()
            self.assertEqual(set(d.over), {(own, b)})
            self.assertFalse(any(x.startswith('addr del') for x in orders))
            d.move(own, b, 'wlan0')
            d.undo((own, b))
            self.assertEqual([x for x in orders if x.startswith('addr del')], ['addr del %s/32 dev wlan1' % own])

    def test_failed_takeover_rolls_back_and_is_not_counted(self):
        own, peer = '192.168.43.7', '192.168.43.21'
        d, orders = tq.Detours(), []
        d.allowed = True
        d.links = lambda: [('d1', own, peer, 1000)]
        d.around = lambda *_: ({'wlan0': own, 'wlan1': '192.168.43.9'}, 'wlan0', 'wlan0')
        d.ask = lambda *_: ({'wlan1'}, set())

        def fail(*args, **kwargs):
            orders.append(args)
            if args[:2] == ('rule', 'add'):
                raise RuntimeError('falló la regla')
            return True

        with unittest.mock.patch.object(tq, 'ip', fail), unittest.mock.patch.object(tq, 'gateways', return_value={}), \
             unittest.mock.patch.object(tq.Searches, 'linked', return_value=True):
            with self.assertRaises(RuntimeError):
                d.solve(*d.links()[0])
            self.assertEqual((d.total, list(d.news()), d.over, d.added), (0, [], {}, set()))
            self.assertEqual([x[:2] for x in orders[-2:]], [('route', 'del'), ('addr', 'del')])

    def test_reconnect_keeps_the_new_route_and_existing_address(self):
        own, new, peer = '192.168.43.7', '192.168.43.8', '192.168.43.21'
        d, orders = tq.Detours(), []
        d.around = lambda *_: ({}, None, 'wlan0')
        d.greet = lambda *_: None
        d.show = lambda *_: ['4: wlan1 inet %s/32 scope global wlan1' % ip for ip in (own, new)]
        with unittest.mock.patch.object(tq, 'ip', lambda *args, **kw: orders.append(args) or args[0] != 'addr'):
            d.move(own, peer, 'wlan0')
            d.move(new, peer, 'wlan1')
            orders.clear()
            d.undo((own, peer))
            self.assertEqual(orders[-1][:5], ('route', 'replace', peer + '/32', 'dev', 'wlan1'))
            d.undo((new, peer))
            self.assertFalse(any(x[0] == 'addr' for x in orders))

    def test_reads_the_routes_of_the_system(self):
        d, orders = tq.Detours(), []
        answers = {'-o -4 addr show': ['1: lo    inet 127.0.0.1/8 scope host lo', '3: wlan0    inet 192.168.43.7/24 brd 192.168.43.255 scope global wlan0',
                                       '4: wlan1    inet 192.168.43.9/24 brd 192.168.43.255 scope global wlan1', '4: wlan1    inet 192.168.43.7/32 scope global noprefixroute wlan1',
                                       '5: usb0    inet 10.0.0.2/24 scope global usb0'],
                   'route get 192.168.43.21 from 192.168.43.7': ['192.168.43.21 from 192.168.43.7 dev wlan1 table 7789 uid 0', '    cache'],
                   'rule show table 7789': ['90:\tfrom 192.168.43.7 to 192.168.43.21 lookup 7789'],
                   'route show table 7789': ['192.168.43.21 dev wlan1 scope link']}
        d.show = lambda *a: answers.get(' '.join(a), [])
        self.assertEqual(d.around('192.168.43.7', '192.168.43.21'), ({'wlan0': '192.168.43.7', 'wlan1': '192.168.43.9'}, 'wlan0', 'wlan1'))
        self.assertEqual(d.around('172.16.0.1', '172.16.0.2'), ({}, None, None))
        with unittest.mock.patch.object(tq, 'ip', lambda *a, must=True: orders.append(' '.join(a))):
            d.sweep()               # si el proceso se cerró de golpe, lo suyo no se queda puesto
        self.assertEqual(orders, ['addr del 192.168.43.7/32 dev wlan1', 'rule del lookup 7789', 'route flush table 7789'])
        with tempfile.NamedTemporaryFile('w') as f:
            f.write('Iface\tDestination\tGateway\nwlan0\t00000000\t012BA8C0\t0003\nwlan0\t002BA8C0\t00000000\t0001\n')
            f.flush()
            self.assertEqual(tq.gateways(f.name), {'wlan0': '192.168.43.1'})
        self.assertEqual(tq.gateways('/no/existe'), {})

    def test_wifi_measurements_without_a_destination(self):
        def denied(*args):
            raise PermissionError()
        with tempfile.NamedTemporaryFile('w') as f:
            f.write('wlan0: 0000 54. -56. -256 0 0\n')
            f.flush()
            cams = tq.Cameras(denied, band=lambda dev: 5, air=lambda dev: {'dbm': -56})
            read = cams.signals
            cams.signals = lambda: read(f.name)
            self.assertEqual(cams.read(1, False), {'redes': [], 'radios': [{'ghz': 5, 'dbm': -56}]})
            cams.nmcli = self.cards
            self.assertFalse(cams.read(20, False)['radios'])
            self.assertEqual(len(cams.nets), 2)

    def test_video(self):
        def at(now, *a, **kw):
            self.xml = rtmp(*a, **kw)
            return self.cams.read(now)
        self.assertEqual(at(100, 1000)['kbps'], 0)
        r = at(102, 1000 + 1500000)
        self.assertEqual((r['kbps'], r['ancho'], r['alto'], r['fps']), (6000, 1920, 1080, 30))
        self.assertEqual(at(104, 1000 + 1500000)['kbps'], 0)   # conectada pero sin mandar nada
        self.assertEqual(at(106, 500)['kbps'], 0)              # se reconectó y la cuenta empieza de cero
        self.assertEqual(at(108, 250500, video=False)['kbps'], 1000)
        self.assertEqual(at(110)['kbps'], 0)
        self.assertEqual(at(112, 9000000)['kbps'], 0)
        at(114, 1, name='otra')
        self.assertEqual(at(116, 9000000, name='otra')['kbps'], 0)


class App:
    def __init__(self, port):
        self.p = subprocess.Popen(shlex.split(os.environ['TQ_APP']) + [str(port)], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, encoding='utf-8')

    async def __call__(self, order):
        def talk():
            self.p.stdin.write(order + '\n')
            self.p.stdin.flush()
            return self.p.stdout.readline().strip()
        return await asyncio.get_running_loop().run_in_executor(None, talk)


def run(test):
    async def body(self):
        with tempfile.TemporaryDirectory() as folder:
            server = tq.Server(folder, tun=FakeTun)
            listener = await asyncio.start_server(server.serve, '127.0.0.1', 0, limit=16384)
            clock = asyncio.ensure_future(server.clock())
            try:
                await test(self, server, listener.sockets[0].getsockname()[1], folder)
            finally:
                clock.cancel()
                listener.close()
                server.close()

    def wrapped(self):
        loop = asyncio.SelectorEventLoop()
        asyncio.set_event_loop(loop)
        try:
            loop.run_until_complete(body(self))
        finally:
            loop.close()
    return wrapped


async def collect(sock, count, seconds):
    got, end = [], time.monotonic() + seconds
    while len(got) < count and time.monotonic() < end:
        try:
            got.append(sock.recv(65535))
        except OSError:
            await asyncio.sleep(0.002)
    return got


class Live(unittest.TestCase):
    @run
    async def test_web_page_is_rejected(self, server, port, folder):
        for head in ('GET / HTTP/1.1\r\nSec-WebSocket-Key: a\r\nOrigin: http://x\r\n\r\n', 'GET / HTTP/1.1\r\n\r\n', 'POST / HTTP/1.1\r\n\r\n'):
            r, w = await asyncio.open_connection('127.0.0.1', port)
            w.write(head.encode())
            self.assertIn(b' 403 ', await r.read())
            w.close()
        self.assertEqual(server.open, 0)

    @run
    async def test_orders_from_kick_feed(self, server, port, folder):
        id, key = 'tql-panel-12345678', 'K' * 32
        server.book.add(id, 'Poco', key)

        async def join():
            r, w = await asyncio.open_connection('127.0.0.1', port)
            w.write(b'GET / HTTP/1.1\r\nSec-WebSocket-Key: a\r\n\r\n')
            await r.readuntil(b'\r\n\r\n')

            async def receive():
                size = (await r.readexactly(2))[1]
                if size == 126:
                    size = struct.unpack('!H', await r.readexactly(2))[0]
                return json.loads(await r.readexactly(size))

            def send(m):
                data = json.dumps(m).encode()
                w.write(struct.pack('!BBH', 0x81, 0x80 | 126, len(data)) + bytes(4) + data)
            hello = (await receive())['hello']['authentication']
            send({'identify': {'id': id, 'name': 'Poco', 'tqLink': 'n' * 32, 'authentication': tq.answer(key, hello['salt'], hello['challenge'])}})
            me = tq.Envelope(key, hello['challenge'], 'n' * 32, main=False)
            return w, me, receive, send, me.read(await receive())['identified']['result']
        w, me, receive, send, result = await join()
        self.assertIn('ok', result)
        asked, cam = [], {'i': 'ab12cd', 'n': 'Pocket 3', 'on': False, 's': 'Apagada', 'l': '', 'b': 80}
        knows = [True]

        async def app():
            while True:
                q = me.read(await receive()).get('request')
                if not q:
                    continue
                op, data = next(iter(q['data'].items()))
                asked.append(op)
                if op == 'camera' and knows[0]:
                    cam['on'] = data['on']
                    a = {'camera': {'ok': data['i'] == cam['i'], 't': 'Prendiendo Pocket 3'}}
                else:
                    a = {'status': {'batteryPercentage': 70, 'tqCams': [cam]}} if op == 'status' else {}
                send(me.wrap({'response': {'id': q['id'], 'data': a, 'result': {'ok' if a else 'unknownRequest': {}}}}))
        task = asyncio.ensure_future(app())
        await asyncio.sleep(1.3)
        now = lambda: tq.summary(server.report())
        p = now()['p'][0]
        self.assertEqual((p['i'], p['off'], p['cams'][0]['n']), (tq.tag(id), False, 'Pocket 3'))
        self.assertNotIn(id, json.dumps(now()))   # su identificación de verdad no sale
        json.dumps(now(), allow_nan=False)
        # Prender y apagar la cámara
        order = lambda **d: server.order(dict(d, p=tq.tag(id)))
        self.assertEqual(await order(c='cam', i='ab12cd', on=True), (True, 'Prendiendo Pocket 3'))
        await asyncio.sleep(1.2)
        self.assertTrue(now()['p'][0]['cams'][0]['on'])
        knows[0] = False
        ok, text = await order(c='cam', i='ab12cd', on=False)
        self.assertEqual((ok, 'Actualiza TQ Link en Poco' in text), (False, True))
        # Con el panel abierto se le pregunta más seguido
        asked.clear()
        await server.order({'c': 'mon', 's': 70})
        await asyncio.sleep(4.5)
        self.assertGreaterEqual(asked.count('status'), 2)
        await server.order({'c': 'mon', 's': 0})
        self.assertFalse(server.report()['viendo'])
        # Dejar de usar sus datos: se quita su red, pero sigue conectado
        tun = server.paths[id].tun
        self.assertTrue((await order(c='tel', on=False))[0])
        self.assertTrue(tun.closed)
        await asyncio.sleep(1.2)
        p = now()['p'][0]
        self.assertEqual((p['on'], p['off'], p['s'], server.paths), (True, True, False, {}))
        # Aunque se desconecte y regrese, sigue apagado
        task.cancel()
        w.close()
        await asyncio.sleep(.3)
        w, me, receive, send, result = await join()
        self.assertEqual(('ok' in result, server.paths), (True, {}))
        task = asyncio.ensure_future(app())
        self.assertTrue((await order(c='tel', on=True))[0])
        self.assertFalse(server.paths[id].tun.closed)
        # Vincular a otro, sin reiniciar la Box
        server.until = 0
        self.assertEqual(now()['vin'], 0)
        await server.order({'c': 'vin', 'on': True})
        self.assertTrue(server.auto() and 590 < now()['vin'] <= 600)
        await server.order({'c': 'vin', 'on': False})
        self.assertFalse(server.auto())
        # Olvidarlo
        self.assertTrue((await order(c='olv'))[0])
        self.assertEqual((now()['p'], server.paths, tq.Book(folder).phones), ([], {}, {}))
        task.cancel()
        w.close()
        await asyncio.sleep(1.2)
        # Órdenes que no se entienden
        self.assertFalse((await order(c='tel', on=False))[0])
        self.assertFalse((await server.order({'c': 'borrar'}))[0])

    @run
    async def test_cameras_order(self, server, port, folder):
        """Con un teléfono hecho aquí: recibe a qué WiFi mandar la cámara, y solo si la quiere se le avisa seguido."""
        server.book.add('tql-camara-1234', 'Poco', 'K' * 32)
        server.cameras = {'redes': [{'ssid': 'BELABOX', 'ip': '10.42.0.1', 'propio': True}], 'kbps': 0}
        r, w = await asyncio.open_connection('127.0.0.1', port)
        w.write(b'GET / HTTP/1.1\r\nSec-WebSocket-Key: a\r\n\r\n')
        await r.readuntil(b'\r\n\r\n')

        async def receive():
            size = (await r.readexactly(2))[1]
            if size == 126:
                size = struct.unpack('!H', await r.readexactly(2))[0]
            return json.loads(await r.readexactly(size))

        def send(m):
            data = json.dumps(m).encode()
            w.write(struct.pack('!BBH', 0x81, 0x80 | 126, len(data)) + bytes(4) + data)   # máscara en ceros
        hello = (await receive())['hello']['authentication']
        nonce = 'n' * 32
        send({'identify': {'id': 'tql-camara-1234', 'name': 'Poco', 'tqLink': nonce, 'authentication': tq.answer('K' * 32, hello['salt'], hello['challenge'])}})
        me = tq.Envelope('K' * 32, hello['challenge'], nonce, main=False)
        self.assertIn('ok', me.read(await receive())['identified']['result'])

        async def times(seconds, answer):
            n, end = 0, time.monotonic() + seconds
            while time.monotonic() < end:
                try:
                    q = me.read(await asyncio.wait_for(receive(), max(0.05, end - time.monotonic())))['request']
                except asyncio.TimeoutError:
                    break
                op, data = next(iter(q['data'].items()))
                if op != 'cameras':
                    continue
                n += 1
                self.assertEqual(data, {**server.cameras, 'version': tq.VERSION})
                send(me.wrap({'response': {'id': q['id'], **answer}}))
            return n
        old = {'data': {}, 'result': {'unknownRequest': {}}}
        self.assertEqual(await times(3.5, old), 1)      # una app anterior: no se le insiste
        phone = server.phones['tql-camara-1234']
        self.assertFalse(phone.wants)
        phone.cameras = float('-inf')
        self.assertGreaterEqual(await times(5, {'data': {'cameras': {'on': True}}, 'result': {'ok': {}}}), 3)
        self.assertTrue(phone.wants)
        # Una app que maneja varias cámaras manda su lista cuando quiere, y se le contesta en cuanto quedó.
        asked = []
        server.video = types.SimpleNamespace(state={}, message=lambda: {'llave': 'k7m2p', 'aire': 'k7m2p-dron'}, ask=lambda id, m: asked.append((id, m)))
        send(me.wrap({'camaras': {'aire': 'k7m2p-dron'}}))
        await asyncio.sleep(0.3)
        self.assertEqual(asked, [('tql-camara-1234', {'aire': 'k7m2p-dron'})])
        self.assertTrue(phone.controls)
        server.tell_cameras()
        while True:
            q = me.read(await asyncio.wait_for(receive(), 2))['request']['data']
            if 'llave' in q.get('cameras', {}):
                break
        self.assertEqual((q['cameras']['aire'], q['cameras']['redes'][0]['ip']), ('k7m2p-dron', '10.42.0.1'))
        # La bitácora viaja una sola vez, y completa aunque el teléfono llegue después.
        server.diary = tq.Diary(tempfile.gettempdir() + '/no-existe-' + tq.secrets.token_hex(4))
        for n in range(30):
            server.diary.add('suceso %d' % n)
        got = []
        for _ in range(3):
            server.tell_cameras()
            await asyncio.sleep(0.1)
        try:
            while len(got) < 30:
                got += me.read(await asyncio.wait_for(receive(), 2))['request']['data'].get('cameras', {}).get('sucesos', [])
        except asyncio.TimeoutError:
            pass
        self.assertEqual([x[2] for x in got], ['suceso %d' % n for n in range(30)])
        server.cameras = None                        # no se pudo leer el WiFi de la Box: lo demás se dice igual
        self.assertEqual((server.about_cameras()['llave'], server.about_cameras()['redes'], server.about_cameras()['version']), ('k7m2p', [], tq.VERSION))
        server.video.message = lambda: None          # el proceso de video todavía abre: mejor no decir nada
        self.assertIsNone(server.about_cameras())
        w.close()
        await asyncio.sleep(0.2)

    @run
    async def test_only_for_cameras(self, server, port, folder):
        """Un teléfono que no presta sus datos: habla de las cámaras, pero BELABOX no ve ninguna red suya."""
        id, key = 'tql-camara-1234', 'K' * 32
        server.book.add(id, 'Poco', key)
        server.cameras = {'redes': [{'ssid': 'BELABOX', 'ip': '10.42.0.1', 'propio': True}]}

        async def enter(solo):
            r, w = await asyncio.open_connection('127.0.0.1', port)
            w.write(b'GET / HTTP/1.1\r\nSec-WebSocket-Key: a\r\n\r\n')
            await r.readuntil(b'\r\n\r\n')

            async def receive():
                size = (await r.readexactly(2))[1]
                if size == 126:
                    size = struct.unpack('!H', await r.readexactly(2))[0]
                return json.loads(await r.readexactly(size))
            hello = (await receive())['hello']
            self.assertIs(hello['tqAuto']['solo'], True)   # así sabe la app que esta Box lo permite
            auth = hello['authentication']
            m = {'id': id, 'name': 'Poco', 'tqLink': 'n' * 32, 'authentication': tq.answer(key, auth['salt'], auth['challenge'])}
            data = json.dumps({'identify': {**m, **({'tqSolo': True} if solo else {})}}).encode()
            w.write(struct.pack('!BBH', 0x81, 0x80 | 126, len(data)) + bytes(4) + data)
            me = tq.Envelope(key, auth['challenge'], 'n' * 32, main=False)
            self.assertIn('ok', me.read(await receive())['identified']['result'])
            return w, lambda: receive_op(receive, me)

        async def receive_op(receive, me):
            return me.read(await asyncio.wait_for(receive(), 3))['request']['data']
        w1, op = await enter(True)
        self.assertEqual(server.paths, {})
        while 'cameras' not in await op():
            pass
        # En Kick Feed sale para prender sus cámaras, pero como uno que no suma. Y no se le puede crear una red que nadie usa.
        tel = lambda: [server.report()['telefonos'][0][k] for k in ('conectado', 'apagado', 'sumando', 'red')]
        self.assertEqual((tel(), server.carried()), ([True, True, False, None], {}))
        # Si además da el hotspot, no es uno «apagado»: la Box ya usa sus datos. Sin su dirección en lo que se cuenta.
        seen = lambda: [tq.summary(server.report())['p'][0][k] for k in ('sc', 'g')]
        self.assertEqual(seen(), [True, False])
        with unittest.mock.patch.object(tq, 'gateways', lambda: {'wlan0': server.phones[id].peer}):
            self.assertEqual(seen(), [True, True])
            self.assertNotIn(server.phones[id].peer, json.dumps(server.report()))
        ok, text = await server.order({'c': 'tel', 'on': True, 'p': tq.tag(id)})
        self.assertEqual((ok, 'solo maneja las cámaras' in text, server.paths), (False, True, {}))
        # Empieza a compartir: entra como siempre y saca a la otra conexión
        w2, _ = await enter(False)
        await asyncio.sleep(0.2)
        self.assertEqual((list(server.paths), server.phones[id].solo, server.gone), ([id], False, {}))
        self.assertEqual(tel()[:2], [True, False])
        # Deja de compartir y sigue con las cámaras: su red se quita sola
        w3, op = await enter(True)
        await asyncio.sleep(0.2)
        self.assertEqual(tel()[:3], [True, True, False])
        server.gone[id] -= tq.GRACE + 1
        await asyncio.sleep(1.3)
        self.assertEqual((server.paths, list(server.phones)), ({}, [id]))
        while 'cameras' not in await op():
            pass
        for w in (w1, w2, w3):
            w.close()
        await asyncio.sleep(0.2)
        self.assertEqual((server.phones, server.open), ({}, 0))

    @unittest.skipUnless(os.environ.get('TQ_APP'), 'necesita la app compilada')
    @run
    async def test_real_app(self, server, port, folder):
        app = App(port)
        try:
            # AUTO: se vincula sin QR
            self.assertEqual(await app('vincular uno-12345678'), 'listo %s true' % server.name)
            self.assertEqual(await app('intruso uno-12345678'), 'rechazado')
            self.assertEqual(await app('intruso otro-12345678'), 'rechazado')
            self.assertEqual(await app('conectar uno-12345678'), 'vinculado')
            path = server.paths['tql-uno-12345678']
            self.assertEqual(path.tun.dev, 'mob01-GalaxyS24')
            await asyncio.sleep(1.5)
            self.assertIsNone(path.phone)   # sin transmisión no hay túnel ni gasto
            # Un sondeo de BELABOX no se toma como destino
            path.tun.bela.send(tq.pack((path.tun.ip, 40000), ('1.1.1.1', 53), b'\x12\x34' + bytes(30)))
            await asyncio.sleep(1.2)
            self.assertIsNone(path.dest())

            async def register():
                for _ in range(12):
                    path.tun.bela.send(tq.pack((path.tun.ip, 40001), DEST, REG))
                    if await collect(path.tun.bela, 1, 1):
                        return True
            self.assertTrue(await register())
            self.assertEqual(await app('enviando uno-12345678'), 'true')
            await collect(path.tun.bela, 99, 0.5)
            # 10 Mbps durante 3 s, ida y vuelta
            sent, got, start = [], [], time.monotonic()
            for i in range(2850):
                data = struct.pack('!HI', 0, i) + bytes([i & 255]) * 1310
                sent.append(tq.pack((path.tun.ip, 40001), DEST, data))
                path.tun.bela.send(sent[-1])
                if i % 8 == 0:
                    got += await collect(path.tun.bela, 1 << 20, 0)
                    try:
                        while True:
                            got.append(path.tun.bela.recv(65535))
                    except OSError:
                        pass
                    await asyncio.sleep(max(0, start + i / 950 - time.monotonic()))
            # Medir la subida al terminar el envío. Un solo paquete perdido obliga a esperar
            # otros tres segundos sin tráfico, cuando el promedio ya ha bajado.
            report = server.report()['telefonos'][0]
            got += await collect(path.tun.bela, len(sent) - len(got), 3)
            back = {tq.unpack(p)[2] for p in got}
            missing = len(sent) - len(back & {tq.unpack(p)[2] for p in sent})
            print('10 Mbps ida y vuelta: %d enviados, %d perdidos, %.1f s' % (len(sent), missing, time.monotonic() - start))
            self.assertLess(missing, 15)
            self.assertEqual({tq.unpack(p)[:2] for p in got}, {(DEST[1], (path.tun.ip, 40001))})
            self.assertEqual((report['bateria'], report['compania'], report['tipo'], report['sumando']), (65, 'Telcel', '5G', True))
            self.assertTrue(4 < report['mbps'] < 12, report['mbps'])
            out = tq.summary(server.report())
            self.assertEqual({k: out['p'][0][k] for k in ('n', 'on', 's', 'b', 't', 'op', 'sg', 'ty')},
                             {'n': 'Galaxy S24 ñ', 'on': True, 's': True, 'b': 65, 't': 355, 'op': 'Telcel', 'sg': 3, 'ty': '5G'})
            self.assertTrue(out['live'])
            self.assertNotRegex(json.dumps(out), r'(\d+[.]){3}\d+')   # ninguna dirección sale a internet
            self.assertNotIn(server.book.key('tql-uno-12345678'), json.dumps(server.report()))
            # Se corta el WiFi un momento: vuelve a la misma red y sigue
            await app('soltar uno-12345678')
            await asyncio.sleep(2)
            self.assertFalse(path.tun.closed)
            server.until = 0   # ya pasaron los 10 minutos
            self.assertEqual(await app('conectar uno-12345678'), 'vinculado')
            self.assertIs(server.paths['tql-uno-12345678'], path)
            self.assertTrue(await register())
            # Fuera de tiempo no entra nadie nuevo
            self.assertEqual(await app('vincular dos-12345678'), 'cerrada')
            # Al dejar de transmitir se cierra el túnel, pero el teléfono sigue listo
            self.assertEqual(await app('parado uno-12345678'), 'true true')
            # La clave sobrevive a un reinicio
            self.assertEqual(tq.Book(folder).phones, server.book.phones)
            # Si no vuelve, se quita la red
            await app('soltar uno-12345678')
            await asyncio.sleep(tq.GRACE + 3)
            self.assertTrue(path.tun.closed)
            self.assertEqual(server.paths, {})
            last = server.report()['telefonos'][0]
            self.assertEqual((last['conectado'], last['mbps'], last['nombre']), (False, 0, 'Galaxy S24 ñ'))
            self.assertGreater(last['datos'], 7000000)   # no olvida lo que gastó
        finally:
            app.p.kill()
            app.p.communicate()



class Bitacora(unittest.TestCase):
    def test_the_report_always_fits(self):
        """La app corta la conexión con un informe de más de 4096 letras. Con la bitácora llena entraba y salía sin parar."""
        def letters(m):
            return len(json.dumps(m, ensure_ascii=False, separators=(',', ':')).encode('utf-16-le')) // 2

        def entry(n):
            return {'k': 'k7m2p-d%06d' % n, 't': 'dji', 'con': True, 'ok': True, 'kbps': 6123, 'ancho': 1920, 'alto': 1080, 'fps': 30, 'audio': True,
                    'iniciando': False, 'cortes': 12, 'corte': 'desconexion', 'sinVideoMs': 0, 'pausaEntradaMs': 310, 'pausaBuferMs': 120, 'oye': False,
                    'tarde': 310, 'espera': 1500, 'mal': None, 'n': 'Osmo Pocket 3 \U0001f3a5'}
        for cams in (1, 3, 14):
            with self.subTest(camaras=cams), tempfile.TemporaryDirectory() as folder:
                state = {'aire': 'k7m2p-d000003', 'elegida': 'k7m2p-d000003', 'voz': None, 'entradas': [entry(n) for n in range(cams)],
                         'recuadro': {'on': True, 'k': 'k7m2p-d000007', 'intentos': ['copia · ' + 'x' * 180] * 3, 'prueba': 'y' * 200},
                         'radios': [{'ghz': 5, 'dbm': -61, 'cal': 70}] * 3}
                diary = tq.Diary(folder)
                for n in range(150):
                    diary.add('%d \U0001f3a5 "Recuadro" ' % n + 'ñ' * (n * 7 % 190))
                server, sent = types.SimpleNamespace(diary=diary, about_cameras=lambda: state), []
                p = tq.Phone(server, types.SimpleNamespace(send=lambda m: sent.append(m)), '', '', 'uno', 'Poco', tq.Envelope('k', 'reto', 'nonce'))
                for _ in range(400):
                    p.tell_cameras()
                self.assertLessEqual(max(len(m['tq'].encode('utf-16-le')) // 2 for m in sent), 4096)
                self.assertLessEqual(max(map(letters, sent)), 8192)
                got = [json.loads(m['tq'])['request']['data']['cameras'] for m in sent]
                keys = {e['k'] for e in got[-1]['entradas']}
                self.assertTrue(keys >= {e['k'] for e in state['entradas']} & {state['aire'], state['recuadro']['k']})
                self.assertGreaterEqual(len(keys), min(cams, 8))
                if cams < 14:       # con tantas cámaras puede no quedar lugar para la bitácora
                    self.assertEqual([r[0] for m in got for r in m.get('sucesos', ())], list(range(1, 151)))       # completa, en orden y sin repetir
                self.assertEqual(len(state['entradas']), cams)         # el informe de verdad no se toca

    def test_survives_a_restart_and_hides_addresses(self):
        with tempfile.TemporaryDirectory() as folder:
            d = tq.Diary(folder)
            self.assertEqual(d.since(0), [])
            d.add("Video: OSError: ('192.168.43.7', 1937) de AA:BB:CC:DD:EE:FF\n otra cosa")
            for _ in range(5):
                d.add('Recuadro: no alcanza')           # lo mismo seguido no la llena
            self.assertEqual([x[2] for x in d.since(0)], ["Video: OSError: ('…', 1937) de … otra cosa", 'Recuadro: no alcanza'])
            self.assertLess(d.since(0)[0][1], 1000)
            d.save()
            again = tq.Diary(folder)                    # se cerró de golpe
            self.assertIn('no se despidió', again.since(2)[0][2])
            again.add(tq.Diary.BYE)
            again.save()
            again = tq.Diary(folder)                    # se cerró como se debe
            self.assertEqual((again.rows[-1][3], again.rows[-1][0]), (tq.Diary.BYE, 4))
            again.boot = 'otra'                         # la Box se apagó: de antes solo se sabe el orden
            self.assertEqual([x[1] for x in again.since(0)], [None] * 4)
            for n in range(400):
                again.add('suceso %d' % n)
            self.assertEqual((len(again.rows), len(again.since(0)), again.since(403)[0][2]), (150, 25, 'suceso 399'))
            for bad in ('[[1]]', '{"a": 2}', 'basura', '[[1, 2, "x", null]]', '[[1e500,"abc",15,"a"]]',
                        '[[1,"abc",12,"a"],[1,"abc",13,"b"]]', '[' * 2000):
                with open(again.file, 'w', encoding='utf-8') as f:
                    f.write(bad)
                self.assertEqual(len(tq.Diary(folder).rows), 0, bad)

    def test_hides_urls_and_stream_keys_even_from_the_previous_version(self):
        with tempfile.TemporaryDirectory() as folder:
            d = tq.Diary(folder)
            with open(d.file, 'w', encoding='utf-8') as f:
                json.dump([[1, 'abc', 42, 'rtmp://box:1937/live/k7m2p-da12345?firma=vieja']], f)
            d = tq.Diary(folder)
            d.add('Entrada k7m2p-cam https://servidor/beta/secreto')
            self.assertEqual([row[2] for row in d.since(0)][::2], ['…', 'Entrada … …'])

    def test_slow_storage_does_not_hold_back_systemd_or_queue_writes(self):
        async def body(folder):
            d = tq.Diary(folder)
            d.add('prueba')
            hold = tq.threading.Event()
            nap = asyncio.sleep
            async def short(_):
                await nap(.005)
            path = os.path.join(folder, 'aviso')
            with tq.socket.socket(tq.socket.AF_UNIX, tq.socket.SOCK_DGRAM) as s:
                s.bind(path)
                s.setblocking(False)
                with unittest.mock.patch.dict(os.environ, NOTIFY_SOCKET=path, WATCHDOG_USEC='60000000', WATCHDOG_PID=str(os.getpid())), \
                        unittest.mock.patch.object(asyncio, 'sleep', short), \
                        unittest.mock.patch.object(d, 'save', side_effect=lambda: hold.wait(2)) as saving:
                    task = asyncio.create_task(tq.pulse(d))
                    try:
                        for _ in range(5):
                            data = await asyncio.wait_for(asyncio.get_running_loop().sock_recv(s, 64), .5)
                            self.assertEqual(data, b'WATCHDOG=1')
                        self.assertEqual(saving.call_count, 1)
                    finally:
                        task.cancel()
                        hold.set()
                        await asyncio.gather(task, return_exceptions=True)
                d.add(tq.Diary.BYE)
                d.flush(finish=True)
                self.assertEqual(tq.Diary(folder).rows[-1][3], tq.Diary.BYE)
        with tempfile.TemporaryDirectory() as folder:
            asyncio.run(body(folder))

    def test_upload_reaches_the_phone_without_kick_feed(self):
        """Lo que sube a internet se mide aunque nunca hayas conectado Kick Feed."""
        class Nets:
            live, list, next, bad = True, [{'n': 'WiFi', 'ti': 'wifi', 'u': True, 'm': 3.1}, {'n': 'Moto de X', 'ti': 'moblink', 'u': True, 'm': 1.0}], 0, False

            def read(self, now, carried):
                if now < self.next:
                    return self.list
                if self.bad:
                    raise OSError('sin ip')

        async def body(folder):
            nets, server = Nets(), tq.Server(folder)
            server.cameras = {'redes': [], 'puerto': 1935, 'ruta': 'publish/live'}
            feed = types.SimpleNamespace(load=lambda: None, step=lambda *a: self.fail('sin Kick Feed'), fail=lambda now: None)
            with unittest.mock.patch.object(tq, 'Nets', lambda: nets), unittest.mock.patch.object(tq, 'log', lambda *a: None):
                task = asyncio.ensure_future(tq.tell(server, feed))
                await asyncio.sleep(0.3)
                self.assertEqual(server.about_cameras()['subida'], [('wifi', 3.1), ('moblink', 1.0)])
                server.upload = (time.monotonic() - 9, server.upload[1])
                self.assertNotIn('subida', server.about_cameras())
                nets.bad = True
                await asyncio.sleep(1.1)
                self.assertNotIn('subida', server.about_cameras())
                await asyncio.sleep(1.1)
                self.assertNotIn('subida', server.about_cameras())
                task.cancel()
        with tempfile.TemporaryDirectory() as folder:
            asyncio.run(body(folder))

    def test_a_full_card_is_not_a_problem(self):
        d = tq.Diary('/no/existe')
        d.add('algo')
        d.save()
        self.assertEqual(d.saved, 0)

    def test_tells_systemd_it_is_alive(self):
        async def body(folder):
            path = os.path.join(folder, 'aviso')
            with tq.socket.socket(tq.socket.AF_UNIX, tq.socket.SOCK_DGRAM) as s:
                s.bind(path)
                s.settimeout(2)
                with unittest.mock.patch.dict(os.environ, NOTIFY_SOCKET=path, WATCHDOG_USEC='60000000', WATCHDOG_PID=str(os.getpid())):
                    d = tq.Diary(folder)
                    d.add('algo')
                    task = asyncio.ensure_future(tq.pulse(d))
                    await asyncio.sleep(0.2)
                    task.cancel()
                self.assertEqual(s.recv(64), b'WATCHDOG=1')
                self.assertTrue(os.path.exists(d.file))
        with tempfile.TemporaryDirectory() as folder:
            asyncio.run(body(folder))


if __name__ == '__main__':
    unittest.main()
