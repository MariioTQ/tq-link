"""Pruebas de que la Belabox vuelve sola: cortes de luz a media escritura, ajustes dañados y piezas que tardan."""
import contextlib
import http.server
import importlib.util
import json
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import unittest.mock

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location('tq_link_recupera', os.path.join(HERE, '..', 'tq-link.py'))
tq = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tq)
T = 'k7m2p'
CAMS = {'token': T, 'registrada': True, 'aire': T + '-daaaaaa', 'voz': 'usb', 'ajuste': 420, 'labios': {T + '-daaaaaa': 90},
        'recuadro': {'on': True, 'k': T + '-dbbbbbb', 'tam': 40, 'esq': 'bi'},
        'lista': {T + '-daaaaaa': {'n': 'Nano', 't': 'dji', 'on': True, 'b': 900, 'a': True, 'de': 'aa'},
                  T + '-dbbbbbb': {'n': 'Action', 't': 'dji', 'on': False, 'b': 0, 'a': False, 'de': 'aa'}}}
DAMAGED = (b'', b'\0' * 400, b'{"token": "k7m2p", "lis', b'[]', b'null', b'7', b'{}', b'\xff\xfe\x00raro', b'[' * 100000)


class Settings(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        quiet = contextlib.redirect_stderr(open(os.devnull, 'w'))
        quiet.__enter__()
        self.addCleanup(quiet.__exit__, None, None, None)
        self.addCleanup(quiet._new_target.close)

    def at(self, name):
        return os.path.join(self.dir.name, name)

    def put(self, name, data):
        with open(self.at(name), 'wb') as f:
            f.write(data if isinstance(data, bytes) else json.dumps(data).encode())

    def read(self, name):
        with open(self.at(name), encoding='utf-8') as f:
            return json.load(f)

    def test_damaged_cameras_come_back_from_their_copy(self):
        for bad in DAMAGED:
            with self.subTest(bad=bad[:30]):
                for name in os.listdir(self.dir.name):
                    os.remove(self.at(name))
                self.put('camaras.json', CAMS)
                before = tq.Video(self.dir.name).setup()
                self.assertEqual(before['token'], T)
                self.put('camaras.json', bad)
                self.assertEqual(tq.Video(self.dir.name).setup(), before)         # nada se perdió
                self.assertEqual(self.read('camaras.json')['token'], T)           # y el original quedó arreglado
                with open(self.at('camaras.json.malo'), 'rb') as f:
                    self.assertEqual(f.read(), bad)                                # el dañado se aparta, no se borra

    def test_with_both_damaged_it_still_opens(self):
        for bad in DAMAGED:
            with self.subTest(bad=bad[:30]):
                self.put('camaras.json', bad)
                self.put('camaras.json.bak', bad)
                v = tq.Video(self.dir.name)
                self.assertRegex(v.setup()['token'], '^[a-z2-9]{5}$')
                self.assertEqual(tq.Video(self.dir.name).setup()['token'], v.setup()['token'])    # la llave nueva se queda

    def test_one_odd_value_does_not_take_the_rest(self):
        odd = {**CAMS, 'ajuste': 'mucho', 'labios': [1], 'recuadro': {'on': 'x', 'k': 9, 'tam': 'grande', 'esq': 'bi'}, 'aire': 5,
               'lista': {**CAMS['lista'], T + '-dcccccc': 'rota', T + '-ddddddd': {'n': 'sin tipo'}, T + '-deeeeee': {'t': 'dji', 'b': 'x'}}}
        self.put('camaras.json', odd)
        s = tq.Video(self.dir.name).setup()
        self.assertEqual(set(s['tipos']), {T + '-daaaaaa', T + '-dbbbbbb', T + '-deeeeee'})
        self.assertEqual((s['buferes'][T + '-daaaaaa'], s['buferes'][T + '-deeeeee'], s['apagadas']), (900, 0, [T + '-dbbbbbb']))
        self.assertEqual((s['ajuste'], s['labios'], s['aire']), (tq.Ear.START, {}, None))
        self.assertEqual(s['recuadro'], {**tq.Inset.START, 'esq': 'bi'})
        # El proceso de video tampoco truena con eso.
        studio = tq.Studio()
        studio.order(s)
        json.dumps(studio.report())

    def test_settings_from_the_previous_version_stay_the_same(self):
        """Lo que ya tenía guardado la 1.13.0 se lee igual y de una vez queda con su copia."""
        self.put('camaras.json', CAMS)
        v = tq.Video(self.dir.name)
        self.assertEqual(v.saved, CAMS)
        self.assertEqual(self.read('camaras.json'), CAMS)
        self.assertEqual(self.read('camaras.json.bak'), CAMS)
        self.put('telefonos.json', {'aa': {'nombre': 'POCO', 'clave': 'ab' * 32}})
        self.assertEqual(tq.Book(self.dir.name).phones, {'aa': {'nombre': 'POCO', 'clave': 'ab' * 32}})
        self.assertEqual(self.read('telefonos.json.bak'), {'aa': {'nombre': 'POCO', 'clave': 'ab' * 32}})

    def test_damaged_phones_do_not_stop_the_service(self):
        for bad in DAMAGED:
            with self.subTest(bad=bad[:30]):
                for name in os.listdir(self.dir.name):
                    os.remove(self.at(name))
                book = tq.Book(self.dir.name)
                book.add('aa', 'POCO', 'ab' * 32)
                saved = dict(book.phones)
                self.put('telefonos.json', bad)
                again = tq.Book(self.dir.name)
                # Un archivo vacío pero sano ({}) quiere decir que no hay teléfonos: eso no es un daño.
                self.assertEqual(again.phones, {} if bad == b'{}' else saved)
                again.add('bb', 'Otro', 'cd' * 32)
                self.assertIn('bb', tq.Book(self.dir.name).phones)
        self.put('telefonos.json', {'aa': {'nombre': 'POCO', 'clave': 'ab' * 32}, 'bb': None, 'cc': {'nombre': 'x'}})
        self.assertEqual(list(tq.Book(self.dir.name).phones), ['aa'])

    def test_a_full_card_keeps_going(self):
        v = tq.Video(self.dir.name)
        with unittest.mock.patch.object(tq.os, 'replace', side_effect=OSError(28, 'sin espacio')):
            v.ask('aa', {'respaldo': False})
        self.assertFalse(v.setup()['respaldo'])

    def test_a_forgotten_phone_is_also_gone_from_the_copy(self):
        book = tq.Book(self.dir.name)
        book.add('aa', 'POCO', 'ab' * 32)
        book.forget('aa')
        self.assertEqual(self.read('telefonos.json.bak'), {})


class Link(unittest.TestCase):
    """Kick Feed → Belabox: que responda ya, y que vuelva en cuanto vuelve el internet."""
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        quiet = contextlib.redirect_stderr(open(os.devnull, 'w'))
        quiet.__enter__()
        self.addCleanup(quiet._new_target.close)
        self.addCleanup(quiet.__exit__, None, None, None)
        with open(os.path.join(self.dir.name, 'kickfeed'), 'w') as f:
            f.write('a' * 36)
        self.sent, self.slow, self.code = [], threading.Event(), 200
        self.slow.set()

        def send(url, message, auth=None, timeout=5):
            if message.get('name') == 'st':
                self.slow.wait(20)                       # contar cómo va la Box tarda, con mala señal
            self.sent.append(message)
            return self.code, {'ok': True, 'token': 'T', 'exp': (time.monotonic() + 3600) * 1000, 'now': time.monotonic() * 1000, 'c': 'tqlb', 'o': 'tqlk'} if url == tq.KICKFEED else {}
        self.feed = tq.KickFeed(os.path.join(self.dir.name, 'kickfeed'), send)

    def order(self, n, **d):
        return ['event: message', 'data: ' + json.dumps({'name': 'cmd', 'data': json.dumps(dict(d, id='%012x' % n, at=time.monotonic() * 1000))}), '']

    def acks(self):
        return [json.loads(m['data']) for m in self.sent if m.get('name') == 'ack']

    def until(self, what, seconds=5):
        end = time.monotonic() + seconds
        while not what() and time.monotonic() < end:
            time.sleep(0.01)
        self.assertTrue(what())

    def test_an_order_does_not_wait_for_the_report(self):
        self.assertTrue(self.feed.permit(time.monotonic()))
        self.slow.clear()
        report = threading.Thread(target=self.feed.step, args=({'live': True, 'r': [], 'p': []}, time.monotonic()), daemon=True)
        report.start()
        time.sleep(0.1)
        orders = tq.Orders(self.feed, lambda d: (True, 'Tapando'), lambda url: iter(self.order(1, c='tapa', on=True)))
        began = time.monotonic()
        orders.turn()
        self.assertLess(time.monotonic() - began, 1)
        self.assertEqual(self.acks(), [{'id': '%012x' % 1, 'ok': True, 't': 'Tapando'}])
        self.slow.set()
        report.join(5)
        self.assertTrue(self.feed.hurry)                                           # y en cuanto termina se cuenta cómo quedó

    def test_hiding_does_not_queue_behind_a_phone(self):
        wait, done = threading.Event(), []

        def act(d):
            if d['c'] == 'cam':
                wait.wait(20)
            done.append(d['c'])
            return True, 'Listo'
        orders = tq.Orders(self.feed, act, lambda url: iter(self.order(1, c='cam', on=True) + self.order(1, c='cam', on=True) + self.order(2, c='tapa', on=True)))
        orders.turn()
        self.assertEqual((done, [a['id'] for a in self.acks()]), (['tapa'], ['%012x' % 2]))
        wait.set()
        self.until(lambda: len(self.acks()) == 2)
        self.assertEqual(done, ['tapa', 'cam'])                                    # la repetida no se hizo dos veces

    def test_always_answers(self):
        def act(d):
            raise TimeoutError
        orders = tq.Orders(self.feed, act, lambda url: iter(self.order(1, c='tapa', on=True) + self.order(2, c='tapa', on=True)))
        self.assertEqual(orders.turn(), 1)
        self.assertEqual([(a['ok'], 'no pudo' in a['t']) for a in self.acks()], [(False, True)] * 2)

    def test_says_if_it_hears(self):
        heard = []
        orders = tq.Orders(self.feed, lambda d: heard.append(self.feed.hears) or (True, ''), lambda url: iter(self.order(1, c='vin', on=True)))
        orders.turn()
        self.assertEqual((heard, self.feed.hears), ([True], False))

    def test_comes_back_with_the_internet(self):
        def stream(url):
            raise urllib.error.URLError('sin internet')
        orders, there = tq.Orders(self.feed, None, stream), [False]
        exits = tq.Exits(routes=lambda: [], sign=lambda: 1)
        exits.there = lambda: there[0]
        back = tq.Return(self.feed, orders, exits)
        self.code = 0
        for _ in range(8):
            self.feed.fail(1000)
            orders.turn()
        self.feed.cut = True
        self.assertGreater(self.feed.wait, 1100)
        back.step(1000)
        self.assertFalse(orders.wake.is_set())
        there[0] = True
        back.step(1002)                                                            # todavía no toca volver a probar
        self.assertFalse(orders.wake.is_set())
        back.step(1006)
        self.assertTrue(orders.wake.is_set())
        self.assertLess(self.feed.wait, 1006)
        # Si fue el servidor quien dijo que no, no se le insiste.
        orders.wake.clear()
        self.feed.cut = orders.cut = False
        self.feed.fails = 3
        back.step(1060)
        self.assertFalse(orders.wake.is_set())

    def test_uses_another_internet_if_one_fails(self):
        table = lambda *devs: [{'dst': 'default', 'dev': d} for d in devs] + [{'type': 'local', 'dst': '127.0.0.%d' % (i + 1), 'dev': d} for i, d in enumerate(devs)]
        now = [1, table('wlan0', 'usb0', 'mob01-Poco')]
        e = tq.Exits(routes=lambda: now[1], sign=lambda: now[0])
        self.assertFalse(e.look())                                                 # la primera vez no es un cambio
        self.assertEqual(e.ways, [None])                                           # una dirección 127 no es de ningún internet
        now[:] = 2, [{**r, 'dst': r['dst'].replace('127.0.0', '10.9.8')} for r in now[1]]
        self.assertTrue(e.look())
        self.assertEqual(e.ways, [None, ('usb0', '10.9.8.2'), ('wlan0', '10.9.8.1')])
        now[1] = []
        self.assertFalse(e.look())                                                 # sin cambios ni siquiera se pregunta
        with socket.socket() as free:
            free.bind(('127.0.0.1', 0))
            port = free.getsockname()[1]
        e.ways = [None, ('lo', '127.0.0.1')]
        for expected in (1, 0, 1):
            with self.assertRaises(OSError):
                e.connect(('127.0.0.1', port), 1)
            self.assertEqual(e.at, expected)
        with socket.create_server(('127.0.0.1', 0)) as door:
            e.connect(('localhost', door.getsockname()[1]), 2).close()
            self.assertEqual(e.at, 1)                                              # se queda con el que sí
            with unittest.mock.patch.object(tq.socket, 'getaddrinfo', side_effect=OSError('sin nombres')):
                e.connect(('localhost', door.getsockname()[1]), 2).close()         # ya sabía la dirección
                with self.assertRaises(OSError):
                    e.connect(('otro', 1), 1)

    @unittest.skipUnless(shutil.which('openssl'), 'necesita openssl')
    def test_lets_go_of_a_dead_connection(self):
        """Conexión segura de verdad que se queda abierta y callada: al cambiar el internet se suelta ya."""
        cert, key = os.path.join(self.dir.name, 'c'), os.path.join(self.dir.name, 'k')
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost',
                        '-keyout', key, '-out', cert], check=True, stderr=subprocess.DEVNULL)
        over = threading.Event()

        class Quiet(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'event: hola\n\n')
                self.wfile.flush()
                over.wait(20)

            def log_message(self, *a):
                pass
        web = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Quiet)
        self.addCleanup(web.server_close)
        server = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server.load_cert_chain(cert, key)
        web.socket = server.wrap_socket(web.socket, server_side=True)
        threading.Thread(target=web.serve_forever, daemon=True).start()
        self.addCleanup(web.shutdown)
        self.addCleanup(over.set)
        url = 'https://localhost:%d/sse' % web.server_port
        with unittest.mock.patch.dict(os.environ, {'no_proxy': '*'}):
            self.assertEqual(tq.post(url, {}), (0, None))                          # un certificado que no se conoce no pasa
            trusted = ssl.create_default_context(cafile=cert)
            with unittest.mock.patch.object(tq.Secured, 'safe', staticmethod(lambda: trusted)):
                lines = tq.stream(url)
                self.assertEqual(next(lines), 'event: hola')
                threading.Timer(0.3, tq.exits.drop).start()
                began = time.monotonic()
                with contextlib.suppress(OSError, ValueError):
                    list(lines)
                self.assertLess(time.monotonic() - began, 3)


if __name__ == '__main__':
    unittest.main()
