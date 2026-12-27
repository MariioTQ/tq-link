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
        self.cams = tq.Cameras(self.cards, lambda: self.xml)

    def test_the_box_hotspot_goes_first(self):
        r = self.cams.read(100)
        self.assertEqual(r['redes'], [{'ssid': 'BELABOX', 'ip': '10.42.0.1', 'propio': True},
                                      {'ssid': 'Casa: 5G ñ', 'ip': '192.168.1.114', 'propio': False}])
        self.assertEqual((r['puerto'], r['ruta'], r['kbps']), (1935, 'publish/live', 0))
        asked = len(self.asked)
        self.cams.read(110)
        self.assertEqual(len(self.asked), asked)       # no se pregunta por el WiFi a cada rato
        self.assertNotIn('secrets', str(self.asked))   # y la clave nunca se lee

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
        self.assertEqual((server.report()['telefonos'], server.carried()), ([], {}))
        # Empieza a compartir: entra como siempre y saca a la otra conexión
        w2, _ = await enter(False)
        await asyncio.sleep(0.2)
        self.assertEqual((list(server.paths), server.phones[id].solo, server.gone), ([id], False, {}))
        self.assertTrue(server.report()['telefonos'][0]['conectado'])
        # Deja de compartir y sigue con las cámaras: su red se quita sola
        w3, op = await enter(True)
        await asyncio.sleep(0.2)
        self.assertFalse(server.report()['telefonos'][0]['conectado'])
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
            got += await collect(path.tun.bela, len(sent) - len(got), 3)
            back = {tq.unpack(p)[2] for p in got}
            missing = len(sent) - len(back & {tq.unpack(p)[2] for p in sent})
            print('10 Mbps ida y vuelta: %d enviados, %d perdidos, %.1f s' % (len(sent), missing, time.monotonic() - start))
            self.assertLess(missing, 15)
            self.assertEqual({tq.unpack(p)[:2] for p in got}, {(DEST[1], (path.tun.ip, 40001))})
            report = server.report()['telefonos'][0]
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


if __name__ == '__main__':
    unittest.main()
