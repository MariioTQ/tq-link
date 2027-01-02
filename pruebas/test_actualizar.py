"""Actualizar con un botón: qué instaladores se aceptan, cuándo se niega y qué se cuenta mientras tanto.
El instalador de mentira solo escribe lo que diría el de verdad; el de verdad, con systemd, se prueba en de_verdad.py."""
import base64
import contextlib
import hashlib
import http.server
import json
import os
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock

from test_tq_link import HERE, tq

ROOT = os.path.join(HERE, '..')
K = 'a' * 40


def prime(bits=1024):
    while True:
        n = secrets.randbits(bits) | 3 << bits - 2 | 1
        if all(n % p for p in (3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37, 41, 43, 47)) and all(pow(a, n - 1, n) == 1 for a in (2, 3, 5)) and (n - 1) % 65537:
            return n


P, Q = prime(), prime()
N, D = P * Q, pow(65537, -1, (P - 1) * (Q - 1))


def sign(body, n=N, d=D):
    """Lo mismo que herramientas/FirmarBox.java de la app, con una llave que solo existe durante la prueba."""
    want = b'\x00\x01' + b'\xff' * 202 + b'\x00' + bytes.fromhex('3031300d060960864801650304020105000420') + hashlib.sha256(b'tq-link install.sh\n' + body).digest()
    return body + b'# TQ-FIRMA: ' + base64.b64encode(pow(int.from_bytes(want, 'big'), d, n).to_bytes(256, 'big')) + b'\n'


def installer(version, work):
    return sign(("#!/bin/sh\n: <<'FIN'\nVERSION = '%s'\nFIN\n%s\n" % (version, work)).encode())


# El proceso que es root, con sus carpetas de mentira.
HELPER = '''
import importlib.util, sys
spec = importlib.util.spec_from_file_location('tq_link', sys.argv[1])
tq = importlib.util.module_from_spec(spec); spec.loader.exec_module(tq)
tq.SIGNER = int(sys.argv[2])
sys.exit(tq.renew(sys.argv[3], sys.argv[4], sys.argv[5]))
'''


class Signature(unittest.TestCase):
    def test_this_installer_is_signed(self):
        """Si falla: armaste install.sh y faltó firmarlo (ver armar.py). Sin firma, el botón no lo pone."""
        with open(os.path.join(ROOT, 'install.sh'), 'rb') as f:
            script = f.read()
        self.assertEqual(tq.official(script), tq.VERSION)
        middle = len(script) // 2
        for bad in (b'', script[:-1000], script[:middle] + script[middle + 1:], script[:middle] + bytes([script[middle] ^ 1]) + script[middle + 1:],
                    script.rpartition(b'\n# TQ-FIRMA:')[0] + b'\n', script + b'rm -rf /\n', script.replace(b'# TQ-FIRMA: ', b'# TQ-FIRMA: A', 1),
                    script.replace(b'\n# TQ-FIRMA:', b'\nrm -rf /\n# TQ-FIRMA:')):
            self.assertRaises(ValueError, tq.official, bad)

    def test_another_key_is_not_enough(self):
        self.assertRaises(ValueError, tq.official, installer('9.9.9', 'echo hola'))
        with unittest.mock.patch.object(tq, 'SIGNER', N):
            self.assertEqual(tq.official(installer('9.9.9', 'echo hola')), '9.9.9')
            self.assertRaises(ValueError, tq.official, sign(b'#!/bin/sh\necho sin version\n'))


class Button(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir)
        self.run_, self.saved = os.path.join(self.dir, 'run'), os.path.join(self.dir, 'lib')
        os.makedirs(self.run_)
        os.makedirs(self.saved)
        self.save('1.14.0', installer(tq.VERSION, 'echo "regresa a $1"'))
        door = os.path.join(self.run_, 'entrada')
        for name, value in (('DOOR', door), ('NEWS', os.path.join(self.run_, 'estado.json')), ('SAVED', self.saved)):
            patch = unittest.mock.patch.object(tq.Update, name, value)
            patch.start()
            self.addCleanup(patch.stop)
        patch = unittest.mock.patch.object(tq, 'SIGNER', N)
        patch.start()
        self.addCleanup(patch.stop)
        self.door = socket.socket(socket.AF_UNIX)
        self.door.bind(door)
        self.door.listen(4)
        self.addCleanup(self.door.close)
        self.helpers, self.files, self.live, self.told = [], {}, False, 0
        threading.Thread(target=self.systemd, daemon=True).start()
        self.update = tq.Update(self.tell, self.fetch, lambda: self.live)

    def save(self, version, script):
        with open(os.path.join(self.saved, 'bin'), 'w') as f:
            f.write("#!/usr/bin/python3\nVERSION = '%s'\n" % version)
        with open(os.path.join(self.saved, 'instalador'), 'wb') as f:
            f.write(script)

    def systemd(self):
        """Abre un proceso por cada conexión, como tq-actualizar.socket."""
        with contextlib.suppress(OSError):
            while True:
                conn = self.door.accept()[0]
                self.helpers.append(subprocess.Popen([sys.executable, '-B', '-c', HELPER, os.path.join(ROOT, 'tq-link.py'), str(N), self.run_, self.saved, '/bin/sh'],
                                                     stdin=conn, stdout=subprocess.PIPE, stderr=subprocess.STDOUT))
                conn.close()

    def tell(self):
        self.told += 1

    def fetch(self, url, step):
        step(40)
        found = self.files.get(url)
        if isinstance(found, Exception):
            raise found
        return found

    def serve(self, version, work, k=K):
        self.files[tq.OFFICIAL % k] = installer(version, work)

    def wait(self, *states):
        seen = []
        for _ in range(400):
            self.update.look()
            now = self.update.news()
            if now and now['e'] not in seen:
                seen.append(now['e'])
            if now and now['e'] in states:
                for h in self.helpers:
                    h.wait(10)
                    h.stdout.close()
                return now, seen
            time.sleep(0.02)
        self.fail('se quedó en %s' % now)

    def test_updates(self):
        self.assertEqual(self.update.about(), {'renueva': {'antes': '1.14.0'}})
        self.serve('1.99.0', 'sleep 0.4; echo "TQ Link 1.99.0 está listo."')
        ok, text = self.update.ask({'v': '1.99.0', 'k': K})
        self.assertEqual((ok, text), (True, 'Bajando la 1.99.0'))
        now, seen = self.wait('bien', 'mal')
        self.assertEqual((now['e'], now['v'], now['t'], now['r']), ('bien', '1.99.0', '', False))
        self.assertIn('pone', seen)
        self.assertGreaterEqual(self.told, 2)
        self.assertEqual(sorted(os.listdir(self.run_)), ['entrada', 'estado.json'])      # no deja el instalador tirado

    def test_says_why_the_installer_gave_up(self):
        for work, e, t in (('echo "TQ Link no arrancó."; echo "Listo: quedó la TQ Link 1.15.0 que ya tenías, con tus mismos ajustes. La nueva no se instaló."; exit 1', 'mal',
                            'La nueva no abrió bien: quedó la TQ Link 1.15.0 que ya tenías, con tus mismos ajustes.'),
                           ('echo "OJO: el recuadro no quedó disponible."; echo "está listo"', 'bien', 'OJO: el recuadro no quedó disponible.'),
                           ('exit 3', 'mal', 'El instalador se cerró sin decir por qué')):
            self.serve('1.99.0', work)
            self.assertTrue(self.update.ask({'v': '1.99.0', 'k': K})[0])
            now, _ = self.wait('bien', 'mal')
            self.assertEqual((now['e'], now['t']), (e, t))

    def test_goes_back_without_internet(self):
        ok, text = self.update.ask({'v': '1.14.0', 'r': True})
        self.assertEqual((ok, text), (True, 'Regresando a la 1.14.0'))
        now, _ = self.wait('bien', 'mal')
        self.assertEqual((now['e'], now['v'], now['r']), ('bien', '1.14.0', True))
        self.assertFalse(self.update.ask({'v': '1.13.0', 'r': True})[0])                 # esa ya no está guardada
        self.assertIn('ya no tiene guardada', self.update.news()['t'])
        os.remove(os.path.join(self.saved, 'instalador'))
        self.assertTrue(self.update.ask({'v': '1.14.0', 'r': True})[0])
        now, _ = self.wait('mal')
        self.assertIn('forma manual', now['t'])
        self.save(tq.VERSION, b'')                                                       # la guardada es esta misma: no hay a dónde regresar
        self.assertEqual(self.update.about()['renueva'].get('antes'), None)

    def test_refuses(self):
        self.serve('1.99.0', 'echo "no debería correr" > %s' % os.path.join(self.dir, 'corrio'))
        for d, text in (({'v': '1.99.0'}, 'No entendí'), ({'v': '../../etc', 'k': K}, 'No entendí'), ({'v': '1.99.0', 'k': 'main'}, 'No entendí'), ({}, 'No entendí'),
                        ({'v': tq.VERSION, 'k': K}, 'ya tiene la'), ({'v': '1.2.0', 'k': K}, 'más nueva')):
            ok, said = self.update.ask(d)
            self.assertFalse(ok)
            self.assertIn(text, said)
            self.assertEqual((self.update.news()['e'], self.update.news()['t']), ('mal', said))          # también se le dice al teléfono
        self.live = True
        self.assertEqual(self.update.ask({'v': '1.99.0', 'k': K}), (False, tq.LIVE))
        self.live = False
        for found, text in ((b'<html>otra cosa</html>', 'no es un instalador original'), (installer('1.98.0', ':'), 'no es un instalador original'),
                            (OSError('sin red'), 'internet'), (KeyError('x'), 'No se cambió nada'),
                            (tq.urllib.error.HTTPError('u', 404, 'no', {}, None), '404')):
            self.files[tq.OFFICIAL % K] = found
            self.assertTrue(self.update.ask({'v': '1.99.0', 'k': K})[0])
            now, seen = self.wait('mal')
            self.assertIn(text, now['t'])
            self.assertNotIn('pone', seen)
        self.assertEqual(self.helpers, [])
        # Empezó el directo mientras se bajaba.
        self.serve('1.99.0', ':')
        fetch = self.update.fetch
        self.update.fetch = lambda url, step: (fetch(url, step), setattr(self, 'live', True))[0]
        self.assertTrue(self.update.ask({'v': '1.99.0', 'k': K})[0])
        self.assertEqual(self.wait('mal')[0]['t'], tq.LIVE)
        self.assertFalse(os.path.exists(os.path.join(self.dir, 'corrio')))

    def test_the_root_side_trusts_nobody(self):
        mark = os.path.join(self.dir, 'corrio')
        evil = ("#!/bin/sh\ntouch %s\n: <<'FIN'\nVERSION = '1.99.0'\nFIN\n" % mark).encode()
        good = installer('1.99.0', 'touch ' + mark)
        for head, script in (({'v': '1.99.0', 'r': False}, evil), ({'v': '1.99.0', 'r': False}, sign(evil, d=D - 2)), ({'v': '1.98.0', 'r': False}, good),
                             ({'v': '1.99.0'}, good), ([], good), ({'v': '1.99.0', 'r': False}, good[:-2])):
            self.assertIn('No se cambió nada', self.update.give(head, script), (head, script[:40]))
        self.save('1.14.0', evil)
        self.assertIn('No se cambió nada', self.update.give({'v': '1.14.0', 'r': True}, b''))
        self.assertFalse(os.path.exists(mark))
        self.assertIsNone(self.update.news())

    def test_one_at_a_time_and_never_forever(self):
        gate = threading.Event()
        self.serve('1.99.0', ':')
        fetch = self.update.fetch
        self.update.fetch = lambda url, step: (gate.wait(10), fetch(url, step))[1]
        self.assertTrue(self.update.ask({'v': '1.99.0', 'k': K})[0])
        self.assertEqual(self.update.ask({'v': '1.99.0', 'k': K}), (True, 'Tu BELABOX ya se está actualizando'))
        gate.set()
        self.wait('bien')
        self.assertEqual(len(self.helpers), 1)
        # La instalación se quedó a la mitad (se cerró de golpe): no se dice para siempre que va en camino.
        self.update.mine = None
        for age, e in ((5, 'pone'), (tq.Update.LONG + 5, 'mal')):
            with open(tq.Update.NEWS, 'w') as f:
                json.dump({'e': 'pone', 'v': '1.99.0', 'r': False, 't': '', 'at': time.monotonic() - age}, f)
            self.assertEqual(self.update.news()['e'], e)
        for bad in ('', '{', '[]', '{"e": "bien"}', '{"e":"otra","v":1,"r":1,"t":"","at":1}'):
            with open(tq.Update.NEWS, 'w') as f:
                f.write(bad)
            self.assertIsNone(self.update.news())

    def test_without_the_button(self):
        os.remove(tq.Update.DOOR)
        self.assertEqual(self.update.about(), {})
        ok, text = self.update.ask({'v': '1.99.0', 'k': K})
        self.assertFalse(ok)
        self.assertIn('todavía no tiene el botón', text)


class Download(unittest.TestCase):
    def setUp(self):
        test = self
        self.turns, self.body = [], secrets.token_bytes(200000)

        class Page(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                turn = test.turns.pop(0) if test.turns else 'bien'
                if isinstance(turn, int):
                    return self.send_error(turn)
                self.send_response(200)
                self.send_header('Content-Length', str(len(test.body)))
                self.end_headers()
                self.wfile.write(test.body if turn == 'bien' else test.body[:90000])

            def log_message(self, *a):
                pass
        web = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Page)
        threading.Thread(target=web.serve_forever, daemon=True).start()
        self.addCleanup(web.server_close)
        self.addCleanup(web.shutdown)
        self.url = 'http://127.0.0.1:%d/install.sh' % web.server_address[1]

    def test_complete_or_nothing(self):
        for turns, good in (([], True), (['corte', 500], True), (['corte'] * 3, False), ([500] * 3, False), ([404], False)):
            self.turns, steps = list(turns), []
            if good:
                self.assertEqual(tq.fetch(self.url, steps.append, rest=0), self.body)
                self.assertEqual(steps[-1], 99)
            else:
                self.assertRaises(OSError, tq.fetch, self.url, steps.append, rest=0)
            self.assertEqual(self.turns, [])


if __name__ == '__main__':
    unittest.main()
