"""Una Belabox de mentira que arranca con systemd de verdad, para probar lo que en test_instalador.py va simulado: instalar, actualizar con el
botón, una versión que no abre, regresar, quedarse sin luz a la mitad y quitar. No toca esta computadora: todo pasa en una copia que se borra.

    sudo python3 -B pruebas/de_verdad.py                     (Linux con systemd-nspawn y openssl)
    sudo TQ_ANTES=install.sh python3 -B pruebas/de_verdad.py  también desde una que ya se entregó, con botón o sin él

Las versiones de prueba van firmadas con una llave que se inventa aquí mismo, nunca con la buena. No hay cámaras, chip de video ni BELABOX:
lo que sale de aquí no dice nada de eso."""
import asyncio
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from test_actualizar import N, ROOT, sign, tq                      # noqa: E402

OLD = os.environ.get('TQ_ANTES')        # el install.sh de una versión que ya se entregó
NOW = tuple(map(int, tq.VERSION.split('.')))
NEXT = ['%d.%d.%d' % (NOW[0], NOW[1], NOW[2] + n) for n in range(5)]


def build(version, change=lambda s: s):
    with open(os.path.join(ROOT, 'install.sh'), encoding='utf-8') as f:
        s = f.read().rpartition('\n# TQ-FIRMA:')[0] + '\n'
    s = s.replace("VERSION = '%s'" % tq.VERSION, "VERSION = '%s'" % version, 1)
    s, n = re.subn(r"SIGNER = int\('.*?', 16\)", 'SIGNER = %d' % N, s, count=1, flags=re.S)
    assert n == 1
    return sign(change(s).encode())


class Box:
    def __init__(self, folder):
        self.dir, self.root = folder, os.path.join(folder, 'raiz')
        for d in ('up', 'wk', 'raiz', 'web'):
            os.makedirs(os.path.join(folder, d))
        subprocess.run(['mount', '-t', 'overlay', 'overlay', '-o', 'lowerdir=/,upperdir=%s/up,workdir=%s/wk' % (folder, folder), self.root], check=True)
        self.boss = self.web = None
        self.put('etc/hostname', 'belabox\n')
        self.put('etc/machine-id', '')
        self.put('usr/sbin/avahi-daemon', '#!/bin/sh\nexec sleep infinity\n', 0o755)
        link = os.path.join(self.root, 'etc/systemd/system/default.target')
        if os.path.lexists(link):
            os.remove(link)
        os.symlink('/usr/lib/systemd/system/multi-user.target', link)
        # La página de donde se baja, servida aquí mismo.
        web = os.path.join(folder, 'web')
        ssl = lambda *a: subprocess.run(['openssl', *a], check=True, cwd=web, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        ssl('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', 'llave', '-out', 'ca', '-days', '2', '-subj', '/CN=prueba',
            '-addext', 'subjectAltName=DNS:raw.githubusercontent.com', '-addext', 'basicConstraints=critical,CA:TRUE')
        with open(os.path.join(web, 'ca')) as f:
            self.put('etc/ssl/certs/ca-certificates.crt', f.read())
        self.put('etc/hosts', '127.0.0.1 localhost belabox raw.githubusercontent.com\n')
        self.start()

    def put(self, path, text, mode=0o644):
        path = os.path.join(self.root, path)
        if os.path.lexists(path):
            os.remove(path)
        with open(path, 'wb' if isinstance(text, bytes) else 'w') as f:
            f.write(text)
        os.chmod(path, mode)

    def start(self):
        self.boss = subprocess.Popen(['systemd-nspawn', '-q', '-D', self.root, '-M', 'belabox', '--register=no', '--keep-unit', '--private-network',
                                      '--capability=CAP_NET_ADMIN', '-b', '--console=pipe'], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        for _ in range(150):
            time.sleep(0.2)
            found = subprocess.run(['pgrep', '-P', str(self.boss.pid)], stdout=subprocess.PIPE).stdout.split()
            if found:
                self.pid = found[0].decode()
                if self('systemctl is-system-running')[1].strip() in ('running', 'degraded'):
                    break
        else:
            sys.exit('La Belabox de prueba no arrancó')
        code = ("import http.server, ssl, os; os.chdir(%r); s = http.server.ThreadingHTTPServer(('127.0.0.1', 443), http.server.SimpleHTTPRequestHandler); "
                "c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain('ca', 'llave'); s.socket = c.wrap_socket(s.socket, server_side=True); s.serve_forever()")
        self.web = subprocess.Popen(['nsenter', '-t', self.pid, '-n', sys.executable, '-c', code % os.path.join(self.dir, 'web')],
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def cut(self):
        """Se fue la luz."""
        self.web.kill()
        self.web.wait()
        subprocess.run(['kill', '-9', self.pid])
        self.boss.wait()

    def close(self):
        if self.boss.poll() is None:
            self.cut()
        subprocess.run(['umount', self.root])

    def __call__(self, order):
        r = subprocess.run(['nsenter', '-t', self.pid, '-a', '--', 'sh', '-c', order], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        return r.returncode, r.stdout.decode('utf-8', 'replace')

    def publish(self, n, script):
        """Deja una versión en la página. Regresa en qué commit."""
        k = '%040x' % n
        folder = os.path.join(self.dir, 'web/MariioTQ/tq-link', k)
        os.makedirs(folder)
        with open(os.path.join(folder, 'install.sh'), 'wb') as f:
            f.write(script)
        return k

    def phone(self, order=None, until=lambda m: True, seconds=60):
        """Un teléfono vinculado que pide algo y espera a ver lo que dice [until], aunque la Belabox se reinicie."""
        script = [sys.executable, '-B', os.path.abspath(__file__), 'telefono', json.dumps(order), str(seconds)]
        p = subprocess.Popen(['nsenter', '-t', self.pid, '-n', *script], stdout=subprocess.PIPE, encoding='utf-8')
        seen = []
        try:
            for text in p.stdout:
                m = json.loads(text)
                seen.append(m)
                if until(m):
                    return m, seen
        finally:
            p.kill()
            p.wait()
            p.stdout.close()
        raise AssertionError('no llegó lo esperado: %s\n%s' % (json.dumps(seen[-3:], ensure_ascii=False), self('journalctl -n 40 --no-pager -o cat')[1]))


async def telephone(order, seconds):
    """Entra como la app, con su clave, y cuenta lo que le dice la Belabox. Si se corta, vuelve a entrar."""
    end, key, id, asked = time.monotonic() + seconds, 'K' * 32, 'tql-telefono-1234', None
    while time.monotonic() < end:
        w = None
        try:
            r, w = await asyncio.open_connection('127.0.0.1', tq.PORT)
            w.write(b'GET / HTTP/1.1\r\nSec-WebSocket-Key: a\r\n\r\n')
            await r.readuntil(b'\r\n\r\n')

            async def receive():
                size = (await asyncio.wait_for(r.readexactly(2), 20))[1]
                if size == 126:
                    size = struct.unpack('!H', await r.readexactly(2))[0]
                return json.loads(await r.readexactly(size))

            def send(m):
                data = json.dumps(m).encode()
                w.write(struct.pack('!BBH', 0x81, 0x80 | 126, len(data)) + bytes(4) + data)
            hello = (await receive())['hello']['authentication']
            send({'identify': {'id': id, 'name': 'Poco', 'tqSolo': True, 'tqLink': 'n' * 32, 'authentication': tq.answer(key, hello['salt'], hello['challenge'])}})
            me = tq.Envelope(key, hello['challenge'], 'n' * 32, main=False)
            assert 'ok' in me.read(await receive())['identified']['result']
            while True:
                q = me.read(await receive()).get('request')
                if not q:
                    continue
                op, data = next(iter(q['data'].items()))
                send(me.wrap({'response': {'id': q['id'], 'data': {op: {'on': True}}, 'result': {'ok': {}}}}))
                if op == 'cameras':
                    m = {'version': data.get('version'), **data.get('renueva', {}), 'boton': 'renueva' in data}
                    if asked and m.get('va', {}).get('h', 0) > time.monotonic() - asked + 1:
                        m.pop('va')             # eso es de un pedido anterior
                    if order:
                        send(me.wrap({'camaras': {'renovar': order}}))
                        order, asked = None, time.monotonic()
                    else:
                        print(json.dumps(m), flush=True)
        except (OSError, asyncio.IncompleteReadError, asyncio.TimeoutError):
            await asyncio.sleep(0.3)
        finally:
            if w:
                w.close()


class Scene:
    """Cada escena tiene su propia Belabox: se corren todas al mismo tiempo."""
    def __init__(self, name):
        self.name, self.start = name, time.monotonic()
        self.dir = tempfile.mkdtemp(prefix='belabox-')
        self.box = Box(self.dir)
        self.box.put('root/uno.sh', build(NEXT[0]))
        if OLD:
            with open(OLD, 'rb') as f:
                self.box.put('root/antes.sh', f.read())

    def good(self, what, ok, extra=''):
        print('%-7s %5.1f s  %s %s' % (self.name, time.monotonic() - self.start, 'bien ' if ok else 'MAL  ', what), flush=True)
        if not ok:
            print(extra, '\n', self.box('journalctl -n 60 --no-pager -o cat; cat /run/tq-actualizar/estado.json')[1])
            raise SystemExit(1)

    def pair(self):
        """El teléfono ya estaba vinculado, y es de los ajustes que nunca se deben perder."""
        home = os.path.join(self.box.root, 'var/lib/private/tq-link')
        self.box('systemctl stop tq-link')
        tq.Book(home).add('tql-telefono-1234', 'Poco', 'K' * 32)
        self.box('chown -R --reference=/var/lib/private/tq-link/camaras.json /var/lib/private/tq-link; systemctl start tq-link')

    def token(self):
        return self.box('cat /var/lib/private/tq-link/camaras.json')[1]

    def press(self, version, k=None):
        m, seen = self.box.phone({'v': version, 'k': k} if k else {'v': version, 'r': True}, lambda m: m.get('va', {}).get('e') in ('bien', 'mal'))
        return m, [x['va']['e'] for x in seen if x.get('va')]

    def install(self):
        code, out = self.box('sh /root/uno.sh')
        self.good('se instala por SSH', code == 0 and 'OJO' not in out, out)
        self.pair()
        m, _ = self.box.phone()
        self.good('la app ve la versión y el botón', m['version'] == NEXT[0] and m['boton'], m)


def button(s):
    box, good, press = s.box, s.good, s.press
    s.install()
    before, k = s.token(), box.publish(1, build(NEXT[1]))
    box('cp /bin/sleep /usr/local/bin/belacoder; (setsid /usr/local/bin/belacoder 300 >/dev/null 2>&1 &)')
    m, _ = press(NEXT[1], k)
    good('transmitiendo se niega', m['va']['t'] == tq.LIVE and m['version'] == NEXT[0], m)
    box('pkill -x belacoder')
    m, steps = press(NEXT[1], k)
    good('el botón la actualiza (%s)' % ', '.join(dict.fromkeys(steps)), m['version'] == NEXT[1] and m['va']['e'] == 'bien' and m['antes'] == NEXT[0], m)
    good('conserva los ajustes y los teléfonos', s.token() == before)
    good('la ayudante se cerró y su entrada sigue', 'active' == box('systemctl is-active tq-actualizar.socket')[1].strip() and
         not box("systemctl list-units --no-legend 'tq-actualizar@*'")[1].strip(), box("systemctl list-units 'tq-actualizar*'")[1])
    time.sleep(1.5)
    good('queda apuntado en la bitácora', 'Actualizar a la %s: quedó' % NEXT[1] in box('journalctl -u tq-link --no-pager -o cat')[1])
    k = box.publish(3, build(NEXT[3]).replace(b'set -eu', b'set -eu ', 1))
    m, _ = press(NEXT[3], k)
    good('un instalador cambiado no se corre', m['version'] == NEXT[1] and 'original' in m['va']['t'], m)
    code, out = box("su -s /bin/sh nobody -c \"python3 -c \\\"import socket; s = socket.socket(socket.AF_UNIX); s.connect('/run/tq-actualizar/entrada'); "
                    "s.sendall(b'{}'); s.shutdown(1); print(s.recv(100))\\\"\"")
    good('a otro programa de la Box no le contesta', "b''" in out or 'ConnectionReset' in out, out)
    m, _ = press(NEXT[0])
    good('regresa con el botón, sin internet', m['version'] == NEXT[0] and m['va']['e'] == 'bien' and m['boton'] and s.token() == before, m)
    code, out = box('sh /root/uno.sh && sh /root/uno.sh quitar')
    left = box("find / -xdev -name '*tq-*' -not -path '/proc/*' -not -path '/home/*' -not -path '/root/*' -not -path '/tmp/*' -not -path '/var/log/*' 2>/dev/null")[1]
    good('se quita sin dejar rastro', code == 0 and not left.strip(), out + left)


def broken(s):
    """La versión nueva no abre."""
    s.install()
    before = s.token()
    k = s.box.publish(2, build(NEXT[2], lambda x: x.replace(
        "if __name__ == '__main__':\n", "if __name__ == '__main__' and '--auto' in sys.argv:\n    sys.exit('rota')\nif __name__ == '__main__':\n", 1)))
    m, _ = s.press(NEXT[2], k)
    s.good('una versión que no abre: vuelve sola la que tenías', m['version'] == NEXT[0] and m['va']['e'] == 'mal' and NEXT[0] in m['va']['t'], m)
    print('          ' + m['va']['t'])
    s.good('y el botón sigue', m['boton'] and s.token() == before)
    k = s.box.publish(4, build(NEXT[4]))
    m, _ = s.press(NEXT[4], k)
    s.good('la siguiente sí entra', m['version'] == NEXT[4] and m['va']['e'] == 'bien', m)


def dark(s):
    """Se va la luz a la mitad."""
    s.install()
    before, k = s.token(), s.box.publish(4, build(NEXT[4]))
    for wait in (0.15, 0.6, 1.5):
        s.box.phone({'v': NEXT[4], 'k': k}, lambda m: m.get('va', {}).get('e') in ('pone', 'bien'))
        time.sleep(wait)
        s.box.cut()
        s.box.start()
        m, _ = s.box.phone()
        s.good('sin luz %.2f s después de empezar: prende con la %s' % (wait, m['version']), m['version'] in (NEXT[0], NEXT[4]) and m['boton'] and s.token() == before, m)
        if m['version'] == NEXT[4]:
            m, _ = s.press(NEXT[0])
            s.good('y se puede regresar', m['version'] == NEXT[0], m)


def older(s):
    """Viene de una versión sin botón, y regresa a ella."""
    code, out = s.box('sh /root/antes.sh')
    s.good('se instala la de antes, sin botón', code == 0, out)
    s.pair()
    before = s.token()
    s.install()
    old = s.box.phone()[0]['antes']
    m, _ = s.box.phone({'v': old, 'r': True}, lambda m: m['version'] == old)
    time.sleep(7)
    s.good('regresa a la %s' % old, not m['boton'] and s.token() == before and not s.box("ls /etc/systemd/system | grep tq-actualizar")[1].strip() and
           s.box('systemctl is-active tq-link')[1].strip() == 'active', m)
    code, out = s.box('sh /root/uno.sh')
    s.good('y otra vez a la nueva', code == 0 and s.box.phone()[0]['boton'], out)


def published(s):
    """La que ya se entregó con botón se actualiza sola a esta, las dos tal cual salen, con la firma buena. Y se puede regresar."""
    box, good = s.box, s.good
    code, out = box('sh /root/antes.sh')
    good('se instala la entregada', code == 0, out)
    s.pair()
    before, old = s.token(), box.phone()[0]
    good('es la %s y trae el botón' % old['version'], old['boton'] and old['version'] != tq.VERSION, old)
    with open(os.path.join(ROOT, 'install.sh'), 'rb') as f:
        k = box.publish(1, f.read())
    m, steps = s.press(tq.VERSION, k)
    good('el botón la pasa a la %s (%s)' % (tq.VERSION, ', '.join(dict.fromkeys(steps))), (m['version'], m['va']['e'], m['antes']) == (tq.VERSION, 'bien', old['version']), m)
    good('conserva los ajustes y los teléfonos', s.token() == before)
    m, _ = s.press(old['version'])
    good('y regresa con el botón', (m['version'], m['va']['e'], m['boton']) == (old['version'], 'bien', True) and s.token() == before, m)


def signed():
    with open(OLD, 'rb') as f:
        return b'\n# TQ-FIRMA:' in f.read()


SCENES = {'botón': button, 'rota': broken, 'luz': dark, **({'entregada' if signed() else 'antes': published if signed() else older} if OLD else {})}


def main(name=None):
    if os.geteuid() or not shutil.which('systemd-nspawn'):
        sys.exit('Necesita root y systemd-nspawn (paquete systemd-container)')
    if not name:
        start = time.monotonic()
        jobs = [subprocess.Popen([sys.executable, '-B', os.path.abspath(__file__), x]) for x in SCENES]
        wrong = sum(p.wait() != 0 for p in jobs)
        sys.exit('%d escenas fallaron' % wrong if wrong else print('Todo bien en %.0f segundos.' % (time.monotonic() - start)))
    s = Scene(name)
    try:
        SCENES[name](s)
    finally:
        s.box.close()
        shutil.rmtree(s.dir, ignore_errors=True)


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == 'telefono':
        asyncio.run(telephone(json.loads(sys.argv[2]), float(sys.argv[3])))
    else:
        main(*sys.argv[1:])
