#!/bin/sh
# Instala TQ Link en BELABOX. Todo va dentro de este archivo: no descarga nada.
#   sudo sh install.sh          instala o actualiza
#   sudo sh install.sh quitar   lo retira y deja BELABOX como estaba
set -eu
bin=/usr/local/bin/tq-link
unit=/etc/systemd/system/tq-link.service
mdns=/etc/avahi/services/tq-link.service

[ "$(id -u)" = 0 ] || { echo "Falta sudo. Usa: sudo sh install.sh"; exit 1; }

if [ "${1:-}" = quitar ]; then
  systemctl disable --now tq-link 2>/dev/null || true
  rm -f "$bin" "$unit" "$mdns"
  rm -rf /var/lib/private/tq-link /var/lib/tq-link
  systemctl daemon-reload
  echo "TQ Link se quitó."
  exit 0
fi
[ $# = 0 ] || { echo "Opción desconocida: $1"; exit 1; }

# Se revisa todo antes de tocar algo.
python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))' || { echo "Falta Python 3.8 o posterior."; exit 1; }
for x in /usr/bin/ip /usr/sbin/avahi-daemon; do
  [ -x "$x" ] || { echo "Falta $x. ¿Es una BELABOX?"; exit 1; }
done
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/bin" <<'FIN_DEL_PROGRAMA'
#!/usr/bin/python3
"""TQ Link para BELABOX: suma los datos móviles de otros teléfonos a tu transmisión SRTLA.

Cada teléfono con la app TQ Link aparece en BELABOX como una red más. Lo que srtla_send manda por ella se entrega
al teléfono, que lo saca por su SIM, y al revés. No modifica nada de BELABOX y solo usa lo que ya trae instalado.

Modo AUTO: el teléfono encuentra la Box por mDNS (_tqlink._tcp) y acuerda con ella una clave propia, sin QR.
Solo se aceptan teléfonos nuevos durante los primeros minutos de encendida. Los ya vinculados entran siempre."""
import argparse
import asyncio
import base64
import collections
import fcntl
import hashlib
import hmac
import json
import os
import re
import secrets
import socket
import struct
import subprocess
import sys
import time
import unicodedata
import urllib.error
import urllib.request
import xml.etree.ElementTree

VERSION = '1.4.4'
PORT = 7778
NET, TABLE, LIMIT = '10.203.78.', 7790, 8
TUNSETIFF, IFF_TUN, IFF_NO_PI = 0x400454CA, 1, 0x1000
# Registro de srtla. Solo eso enseña el destino: por estas direcciones también pasan los sondeos de BELABOX.
REGISTER = (b'\x92\x00', b'\x92\x01')
# Un corte breve del WiFi no quita la red: BELABOX no tiene que volver a armar la suma.
GRACE = 15
KICKFEED = 'https://kick-feed-mariotq.vercel.app/api/tql'
ABLY = ('https://rest.ably.io', 'https://main.realtime.ably.net')
DATA = '/var/lib/tq-link'
# Grupo 14 (RFC 3526). El acuerdo de clave usa Diffie-Hellman, así que la clave nunca viaja por el WiFi.
PRIME = int('FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD'
            'EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED'
            'EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F'
            '83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B'
            'E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510'
            '15728E5A8AACAA68FFFFFFFFFFFFFFFF', 16)


def log(*text):
    print(*text, file=sys.stderr, flush=True)


# ---------- Paquetes ----------

def checksum(data):
    total = sum(struct.unpack('!%dH' % (len(data) // 2), data))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return ~total & 0xFFFF


def unpack(packet):
    """Paquete IP → (puerto de origen, (destino, puerto), datos). None si no es UDP completo por IPv4."""
    if len(packet) < 28 or packet[0] >> 4 != 4 or packet[9] != 17 or struct.unpack_from('!H', packet, 6)[0] & 0x3FFF:
        return None
    head = (packet[0] & 15) * 4
    if head < 20 or len(packet) < head + 8:
        return None
    source, port, size = struct.unpack_from('!HHH', packet, head)
    if size < 8 or head + size > len(packet):
        return None
    return source, (socket.inet_ntoa(packet[16:20]), port), packet[head + 8:head + size]


def pack(source, target, data):
    head = struct.pack('!BBHHHBBH4s4s', 0x45, 0, 28 + len(data), 0, 0x4000, 64, 17, 0,
                       socket.inet_aton(source[0]), socket.inet_aton(target[0]))
    head = head[:10] + struct.pack('!H', checksum(head)) + head[12:]
    # En IPv4 la suma de UDP puede ir en cero. srtla y SRT revisan sus propios datos.
    return head + struct.pack('!HHHH', source[1], target[1], 8 + len(data), 0) + data


def label(slot, name):
    """mob01-Galaxy. Empieza como las redes de Moblink para que su servicio tampoco la vuelva a compartir.
    El cero evita chocar con ellas: Moblink numera mob1, mob2…"""
    plain = unicodedata.normalize('NFKD', name).encode('ascii', 'ignore').decode()
    return ('mob0%d-%s' % (slot, re.sub(r'[^A-Za-z0-9]+', '', plain) or 'TQLink'))[:15]


def ip(*args, must=True):
    r = subprocess.run(['/usr/bin/ip', *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       universal_newlines=True, timeout=5)
    if must and r.returncode:
        raise RuntimeError('ip %s: %s' % (' '.join(args), r.stderr.strip()))


class Tun:
    """Una interfaz de red propia, con su tabla de rutas."""
    def __init__(self, slot, name):
        self.dev, self.ip, self.table = label(slot, name), NET + str(slot), str(TABLE + slot)
        self.fd = os.open('/dev/net/tun', os.O_RDWR | os.O_NONBLOCK | os.O_CLOEXEC)
        try:
            fcntl.ioctl(self.fd, TUNSETIFF, struct.pack('16sH22x', self.dev.encode(), IFF_TUN | IFF_NO_PI))
            self.unroute()
            ip('addr', 'add', self.ip + '/32', 'dev', self.dev)
            ip('link', 'set', self.dev, 'up')
            ip('route', 'add', 'default', 'dev', self.dev, 'src', self.ip, 'table', self.table)
            ip('rule', 'add', 'from', self.ip, 'lookup', self.table)
        except BaseException:
            self.close()
            raise

    def unroute(self):
        ip('rule', 'del', 'lookup', self.table, must=False)
        ip('route', 'flush', 'table', self.table, must=False)

    def read(self):
        return os.read(self.fd, 65535)

    def write(self, data):
        os.write(self.fd, data)

    def close(self):
        self.unroute()
        os.close(self.fd)


class Path:
    """Lleva los paquetes entre la interfaz y el túnel del teléfono."""
    def __init__(self, tun):
        self.loop, self.tun = asyncio.get_running_loop(), tun
        self.target = self.source = self.phone = None
        self.sent = self.heard = float('-inf')
        self.up = self.down = self.before = 0
        self.rate = 0.0
        self.loop.add_reader(tun.fd, self.out)

    def measure(self):
        """Mbps que BELABOX manda por aquí. Se llama una vez por segundo."""
        self.rate += (self.up - self.before - self.rate) / 3
        self.before = self.up

    def dest(self):
        """A dónde transmite BELABOX ahora mismo. None si no está transmitiendo."""
        return self.target if time.monotonic() - self.sent < 10 else None

    def out(self):
        for _ in range(64):
            try:
                found = unpack(self.tun.read())
            except OSError:
                return
            if not found:
                continue
            source, target, data = found
            if data[:2] in REGISTER and target != self.target:
                self.target = target
                self.drop()
            if target != self.target:
                continue
            self.source, self.sent = source, time.monotonic()
            if self.phone:
                try:
                    self.phone.send(data)
                    self.up += len(data)
                except OSError:
                    pass

    def back(self):
        for _ in range(64):
            try:
                data = self.phone.recv(65535)
            except OSError:
                return
            self.heard = time.monotonic()
            self.down += len(data)
            if self.source:
                try:
                    self.tun.write(pack(self.target, (self.tun.ip, self.source), data))
                except OSError:
                    pass

    def drop(self):
        if self.phone:
            self.loop.remove_reader(self.phone)
            self.phone.close()
            self.phone = None

    def aim(self, own, peer):
        """Sale por la misma dirección con la que el teléfono habla: no acepta video de ninguna otra."""
        self.drop()
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.setblocking(False)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 1 << 20)
        s.bind((own, 0))
        s.connect(peer)
        self.phone, self.heard = s, time.monotonic()
        self.loop.add_reader(s, self.back)

    def close(self):
        self.drop()
        self.loop.remove_reader(self.tun.fd)
        self.tun.close()


# ---------- Claves ----------

def b64(data):
    return base64.b64encode(data).decode()


def answer(key, salt, challenge):
    """La misma identificación de Moblink."""
    first = b64(hashlib.sha256((key + salt).encode()).digest())
    return b64(hashlib.sha256((first + challenge).encode()).digest())


def agree(secret, other, challenge, id):
    if not 1 < other < PRIME - 1:
        raise ValueError('clave pública no válida')
    shared = '%0512x' % pow(other, secret, PRIME)
    data = '|'.join(['TQL-AUTO', challenge, id, shared]).encode()
    return base64.urlsafe_b64encode(hashlib.sha256(data).digest()[:24]).decode()


def proof(key, challenge):
    return b64(hmac.new(key.encode(), ('TQL-AUTO|' + challenge).encode(), hashlib.sha256).digest())


class Envelope:
    """Tras identificarse, cada orden va firmada y numerada en los dos sentidos."""
    def __init__(self, key, challenge, nonce, main=True):
        self.key, self.session = key.encode(), 'TQL1|%s|%s|' % (challenge, nonce)
        self.me, self.other = ('principal', 'auxiliar') if main else ('auxiliar', 'principal')
        self.tx = self.rx = 0

    def sign(self, who, n, body):
        return b64(hmac.new(self.key, ('%s%s|%d|%s' % (self.session, who, n, body)).encode(), hashlib.sha256).digest())

    def wrap(self, message):
        body = json.dumps(message, ensure_ascii=False, separators=(',', ':'))
        self.tx += 1
        return {'n': self.tx, 'tq': body, 'firma': self.sign(self.me, self.tx, body)}

    def read(self, m):
        n, body = m.get('n'), m.get('tq')
        if n != self.rx + 1 or not isinstance(body, str) or len(body) > 4096 or \
                not hmac.compare_digest(self.sign(self.other, n, body).encode(), str(m.get('firma')).encode()):
            raise ValueError('firma no válida')
        self.rx = n
        return json.loads(body)


class Book:
    """Teléfonos vinculados, cada uno con su clave."""
    def __init__(self, folder):
        self.file = os.path.join(folder, 'telefonos.json')
        try:
            with open(self.file, encoding='utf-8') as f:
                self.phones = json.load(f)
        except FileNotFoundError:
            self.phones = {}

    def key(self, id):
        return self.phones.get(id, {}).get('clave')

    def add(self, id, name, key):
        self.phones.pop(id, None)
        self.phones[id] = {'nombre': name, 'clave': key}
        for old in list(self.phones)[:-32]:
            del self.phones[old]
        temp = self.file + '.tmp'
        with open(os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), 'w', encoding='utf-8') as f:
            json.dump(self.phones, f, ensure_ascii=False, indent=2)
            f.flush()
            os.fsync(f.fileno())
        os.replace(temp, self.file)


# ---------- Conexión de control ----------

class Socket:
    """Lo necesario de WebSocket (RFC 6455) para hablar con la app."""
    def __init__(self, reader, writer):
        self.reader, self.writer = reader, writer

    async def open(self):
        head = (await self.reader.readuntil(b'\r\n\r\n')).decode('latin-1').split('\r\n')
        fields = {k.strip().lower(): v.strip() for k, _, v in (x.partition(':') for x in head[1:])}
        key = fields.get('sec-websocket-key')
        # Un navegador siempre dice de qué página viene. La app no: así ninguna web puede hablarle a la Box.
        if not head[0].startswith('GET ') or not key or 'origin' in fields:
            self.writer.write(b'HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n')
            raise ValueError('no es la app')
        accept = b64(hashlib.sha1((key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest())
        self.writer.write(('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
                           'Sec-WebSocket-Accept: %s\r\n\r\n' % accept).encode())

    def frame(self, code, data=b''):
        size = len(data)
        head = bytes([0x80 | code, size]) if size < 126 else struct.pack('!BBH', 0x80 | code, 126, size)
        self.writer.write(head + data)

    def send(self, message):
        self.frame(1, json.dumps(message, ensure_ascii=False, separators=(',', ':')).encode())

    async def receive(self):
        """Siguiente mensaje. None al cerrar."""
        while True:
            a, b = await self.reader.readexactly(2)
            size = b & 127
            if size == 126:
                size = struct.unpack('!H', await self.reader.readexactly(2))[0]
            if not a & 0x80 or not b & 0x80 or size > 12288:
                raise ValueError('trama no válida')
            mask = await self.reader.readexactly(4)
            data = await self.reader.readexactly(size)
            data = bytes(x ^ mask[i & 3] for i, x in enumerate(data))
            code = a & 15
            if code == 1:
                return json.loads(data)
            if code == 8:
                self.frame(8, data[:2])
                return None
            if code == 9:
                self.frame(10, data)


class Phone:
    def __init__(self, server, ws, own, peer, id, name, control, solo=False):
        self.server, self.ws, self.own, self.peer = server, ws, own, peer
        self.solo = solo   # solo maneja las cámaras: no presta sus datos, así que no tiene red en la Box
        self.id, self.name, self.control = id, name, control
        self.seq, self.asked, self.info = 0, {}, {}
        self.goal = self.tunnel = None
        self.next = self.status = self.cameras = float('-inf')
        self.controls = False   # ya mandó su lista de cámaras: es una app que maneja varias
        self.wants = False   # tiene una cámara DJI prendida y necesita saber si llega su video

    def send(self, message):
        self.ws.send(self.control.wrap(message))

    def ask(self, op, data):
        self.seq += 1
        self.asked = {k: v for k, v in self.asked.items() if v != op}
        self.asked[self.seq] = op
        self.send({'request': {'id': self.seq, 'data': {op: data}}})

    def stop(self):
        if self.goal:
            self.send({'stopTunnel': {}})
        self.goal = self.tunnel = None
        self.asked = {k: v for k, v in self.asked.items() if v != 'startTunnel'}
        self.next = float('-inf')

    def update(self, path):
        now = time.monotonic()
        if now - self.status > 15:
            self.status = now
            self.ask('status', {})
        if now - self.cameras >= (1.5 if self.wants else 15):
            self.tell_cameras()
        if self.solo:
            return
        dest = path.dest()
        if dest != self.goal and self.goal:
            path.drop()
            self.stop()
        if not dest:
            return
        if self.tunnel and now - path.heard < 12:
            return
        if self.tunnel:
            # El teléfono dejó de contestar por ahí: se pide otro túnel.
            path.drop()
            self.stop()
        if now >= self.next:
            self.goal, self.next = dest, now + 8
            self.ask('startTunnel', {'address': dest[0], 'port': dest[1]})

    def tell_cameras(self):
        m = self.server.about_cameras()
        if m:
            self.cameras = time.monotonic()
            self.ask('cameras', m)

    def answer(self, message, path):
        if self.server.video and isinstance(message.get('camaras'), dict):
            self.controls = True
            return self.server.video.ask(self.id, message['camaras'])
        r = message.get('response') or {}
        op = self.asked.pop(r.get('id'), None)
        data = (r.get('data') or {}).get(op) if 'ok' in (r.get('result') or {}) else None
        if op == 'status' and isinstance(data, dict):
            self.info = data
        elif op == 'cameras':
            # Una app anterior no conoce esta orden y no contesta nada: se queda en False.
            self.wants = isinstance(data, dict) and data.get('on') is True
        elif op == 'startTunnel' and self.goal and isinstance(data, dict):
            port = data.get('port')
            if isinstance(port, int) and 0 < port < 65536 and path.dest() == self.goal:
                self.tunnel = port
                path.aim(self.own, (self.peer, port))
                log('%s ya suma sus datos móviles' % self.name)


class Server:
    def __init__(self, folder, window=600, tun=Tun, status=None):
        self.book, self.make, self.status, self.folder = Book(folder), tun, status, folder
        self.phones, self.paths, self.gone, self.open = {}, {}, {}, 0
        self.seen = {}   # los de esta encendida, aunque ya no estén: id → {nombre, info, datos}
        self.cameras = None   # lo que se le cuenta a la app para prender las DJI (ver Cameras)
        self.video = None     # el proceso que recibe las cámaras (ver Video)
        self.until = float('inf') if window < 0 else time.monotonic() + window
        self.name = socket.gethostname()[:30]

    def auto(self):
        return time.monotonic() < self.until

    def about_cameras(self):
        extra = self.video.message() if self.video else {}
        # Con la entrada propia abierta, no saber a qué WiFi está conectada la Box no impide decir qué cámaras llegan.
        base = {'redes': []} if self.cameras is None and extra else self.cameras
        return None if base is None or extra is None else {**base, **extra, 'version': VERSION}

    def tell_cameras(self):
        for phone in self.phones.values():
            if phone.controls:
                phone.tell_cameras()

    async def serve(self, reader, writer):
        phone = None
        if self.open >= 16:
            return writer.close()
        self.open += 1
        ws = Socket(reader, writer)
        try:
            phone = await asyncio.wait_for(self.enter(ws, writer), 10)
            while True:
                # La app manda un latido cada pocos segundos. Sin nada en 25 s, el teléfono ya no está.
                m = await asyncio.wait_for(ws.receive(), 25)
                if m is None:
                    break
                if self.phones.get(phone.id) is not phone:
                    break
                phone.answer(phone.control.read(m), self.paths.get(phone.id))
        except (asyncio.TimeoutError, asyncio.IncompleteReadError, asyncio.LimitOverrunError, ValueError, KeyError,
                TypeError, AttributeError, OSError):
            pass
        finally:
            self.open -= 1
            writer.close()
            if phone and self.phones.get(phone.id) is phone:
                del self.phones[phone.id]
                if not phone.solo:
                    self.paths[phone.id].drop()
                    self.gone[phone.id] = time.monotonic()
                log('%s se desconectó' % phone.name)

    async def enter(self, ws, writer):
        await ws.open()
        challenge, salt = b64(secrets.token_bytes(40)), b64(secrets.token_bytes(32))
        hello = {'apiVersion': '1.0', 'authentication': {'challenge': challenge, 'salt': salt}}
        secret, key, pending = secrets.randbits(256) | 1 << 255, None, None
        hello['tqAuto'] = {'nombre': self.name, 'abierto': self.auto(), 'solo': True}
        if self.auto():
            hello['tqAuto']['pub'] = '%x' % pow(2, secret, PRIME)
        ws.send({'hello': hello})
        m = await ws.receive()
        if 'tqPair' in m:
            id, name = self.who(m['tqPair'])
            if not self.auto():
                ws.send({'tqPaired': {'cerrado': {}}})
                raise ValueError('fuera de tiempo')
            pending = key = agree(secret, int(m['tqPair']['pub'], 16), challenge, id)
            ws.send({'tqPaired': {'ok': {}, 'firma': proof(key, challenge)}})
            m = await ws.receive()
        i = m['identify']
        id, name = self.who(i, id if pending else None)
        key = pending or self.book.key(id)
        nonce = i.get('tqLink')
        if not key or not re.fullmatch('[A-Za-z0-9_-]{32}', str(nonce)) or \
                not hmac.compare_digest(str(i.get('authentication')).encode(), answer(key, salt, challenge).encode()):
            ws.send({'identified': {'result': {'wrongPassword': {}}}})
            raise ValueError('clave incorrecta')
        if pending:
            self.book.add(id, name, key)
            log('%s vinculado en AUTO' % name)
        control = Envelope(key, challenge, nonce)
        own, peer = writer.get_extra_info('sockname')[0], writer.get_extra_info('peername')[0]
        phone = Phone(self, ws, own, peer, id, name, control, i.get('tqSolo') is True)
        old = self.phones.get(id)
        if phone.solo:
            if id in self.paths:   # dejó de prestar sus datos: su red se quita como si se hubiera ido
                self.paths[id].drop()
                self.gone.setdefault(id, time.monotonic())
            return self.welcome(phone, old, 'para manejar las cámaras')
        if id not in self.paths:
            used = {p.slot for p in self.paths.values()}
            free = [n for n in range(1, LIMIT + 1) if n not in used]
            if not free:
                raise ValueError('ya hay %d teléfonos' % LIMIT)
            try:
                path = Path(self.make(free[0], name))
            except (OSError, RuntimeError) as e:
                log('No se pudo crear la red de %s: %s' % (name, e))
                raise ValueError('sin red')
            path.slot = free[0]
            self.paths[id] = path
        self.paths[id].drop()
        self.gone.pop(id, None)
        phone.info = self.seen.get(id, {}).get('info', {})
        self.seen[id] = {'nombre': name, 'info': phone.info, 'datos': self.seen.get(id, {}).get('datos', 0)}
        return self.welcome(phone, old, 'como %s' % self.paths[id].tun.dev)

    def welcome(self, phone, old, how):
        self.phones[phone.id] = phone
        if old:
            old.ws.writer.close()
        phone.send({'identified': {'result': {'ok': {}}}})
        log('%s conectado %s' % (phone.name, how))
        return phone

    @staticmethod
    def who(m, expected=None):
        id = m['id']
        if not re.fullmatch(r'tql-[A-Za-z0-9-]{8,64}', id) or expected not in (None, id):
            raise ValueError('identificación no válida')
        return id, re.sub(r'[\x00-\x1f]', ' ', str(m.get('name') or 'Teléfono')).strip()[:30] or 'Teléfono'

    def tick(self):
        now = time.monotonic()
        for id, phone in self.phones.items():
            phone.update(self.paths.get(id))
            if not phone.solo:
                self.seen[id]['info'] = phone.info
        for path in self.paths.values():
            path.measure()
        for id in [k for k, t in self.gone.items() if now - t > GRACE]:
            del self.gone[id]
            path = self.paths.pop(id)
            self.seen[id]['datos'] += path.up + path.down
            path.close()

    def report(self):
        """Para otros programas de la Box, como el puente con Kick Feed. Sin claves ni direcciones."""
        now, phones = time.monotonic(), []
        for id, seen in self.seen.items():
            path, info, phone = self.paths.get(id), seen['info'], self.phones.get(id)
            phones.append({'red': path.tun.dev if path else None, 'nombre': seen['nombre'],
                           'conectado': bool(phone and not phone.solo),
                           'sumando': bool(path and path.phone and path.dest() and now - path.heard < 5),
                           'mbps': round(path.rate * 8 / 1e6, 1) if path else 0,
                           'datos': seen['datos'] + (path.up + path.down if path else 0),
                           'bateria': info.get('batteryPercentage'), 'temperatura': info.get('tempDeci'),
                           'compania': str(info.get('tqOp') or '')[:20] or None, 'senal': info.get('tqSg'), 'tipo': info.get('tqGen')})
        return {'version': VERSION, 'auto': self.auto(), 'telefonos': phones,
                'pid': os.getpid(), 'entradaVideo': Studio.PORT if self.video and self.video.state else None,
                'transmitiendo': any(p.dest() for p in self.paths.values())}

    def carried(self):
        """Lo que se manda a los teléfonos por cada dirección de la Box: {dirección: bytes por segundo}."""
        out = {}
        for id, phone in self.phones.items():
            if not phone.solo:
                out[phone.own] = out.get(phone.own, 0) + self.paths[id].rate
        return out

    async def clock(self):
        while True:
            self.tick()
            if self.status:
                temp = self.status + '.tmp'
                with open(temp, 'w', encoding='utf-8') as f:
                    json.dump(self.report(), f, ensure_ascii=False)
                os.replace(temp, self.status)
            await asyncio.sleep(1)

    def close(self):
        for path in self.paths.values():
            path.close()
        self.paths.clear()
        self.phones.clear()


# ---------- Las demás redes de BELABOX ----------

def routes():
    r = subprocess.run(['/usr/bin/ip', '-4', '-j', 'route', 'show', 'table', 'all'], stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5)
    return json.loads(r.stdout or b'[]')


class Nets:
    """WiFi, cable, módems USB y Moblink, con lo que manda cada una. Solo lee: es la misma cuenta que hace BELABOX."""
    def __init__(self, routes=routes, sys='/sys/class/net', proc='/proc'):
        self.routes, self.sys, self.proc = routes, sys, proc
        self.next, self.before, self.list, self.live = float('-inf'), {}, [], False

    def streaming(self):
        for pid in os.listdir(self.proc):
            if pid.isdigit():
                try:
                    with open(os.path.join(self.proc, pid, 'comm')) as f:
                        if f.read().strip() == 'srtla_send':
                            return True
                except OSError:
                    pass
        return False

    def kind(self, dev):
        found = re.match(r'mob\d+-(.+)', dev)
        if found:
            return 'moblink', found.group(1)
        folder = os.path.join(self.sys, dev)
        if dev.startswith('wl') or os.path.exists(os.path.join(folder, 'wireless')):
            return 'wifi', 'WiFi'
        if dev.startswith('ww'):
            return 'datos', 'Módem'
        if '/usb' in os.path.realpath(folder).replace(os.sep, '/'):
            return 'datos', 'USB'
        return 'ethernet', 'Cable'

    def read(self, now, carried=None):
        if now < self.next:
            return self.list
        self.live = self.streaming()
        self.next = now + (4 if self.live else 15)
        table = self.routes()
        # Solo las que salen a internet: el WiFi que la Box crea para tus cámaras no cuenta.
        devs = sorted({r['dev'] for r in table if r.get('dst') == 'default' and r.get('dev')})
        own = {r['dst']: r['dev'] for r in table if r.get('type') == 'local' and r.get('dev')}
        carried = carried or {}
        found, before = [], {}
        for dev in devs:
            if dev == 'lo' or re.match(r'mob0\d-|docker|l4tbr', dev):
                continue   # mob0N son los teléfonos de TQ Link: van aparte, con su batería
            try:
                with open(os.path.join(self.sys, dev, 'statistics', 'tx_bytes')) as f:
                    sent = int(f.read())
            except (OSError, ValueError):
                continue
            before[dev] = now, sent
            rate = 0
            if dev in self.before and sent >= self.before[dev][1]:
                rate = (sent - self.before[dev][1]) / (now - self.before[dev][0])
                # Lo que va hacia los teléfonos ya se cuenta en cada teléfono.
                rate -= sum(v for ip, v in carried.items() if own.get(ip) == dev)
            type, name = self.kind(dev)
            mbps = round(max(0, rate) * 8 / 1e6, 1)
            found.append({'n': name, 'ti': type, 'u': self.live and mbps >= 0.1, 'm': mbps if self.live else 0})
        order = ('wifi', 'ethernet', 'datos', 'moblink')
        found.sort(key=lambda x: order.index(x['ti']))
        for name in {x['n'] for x in found}:
            same = [x for x in found if x['n'] == name]
            for i, x in enumerate(same if len(same) > 1 else [], 1):
                x['n'] = '%s %d' % (name, i)
        self.before, self.list = before, found[:12]
        return self.list


# ---------- Cámaras DJI ----------

def nmcli(*args):
    r = subprocess.run(['nmcli', *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                       universal_newlines=True, timeout=8, env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'LC_ALL': 'C.UTF-8'})
    return r.stdout.splitlines()


def stats():
    with urllib.request.urlopen('http://127.0.0.1:1936/', timeout=2) as r:
        return r.read(1 << 20)


class Cameras:
    """A qué WiFi debe entrar una DJI para llegar a BELABOX y si ya está llegando su video. Solo lee: el teléfono
    prende la cámara por Bluetooth y ella manda el video directo aquí, al RTMP que BELABOX ya trae.
    La clave del WiFi no se lee ni se manda: se escribe una vez en la app."""
    APP, NAME, PORT = 'publish', 'live', 1935

    def __init__(self, nmcli=nmcli, stats=stats):
        self.nmcli, self.stats = nmcli, stats
        self.next, self.nets, self.before = float('-inf'), [], None

    def wifis(self):
        found = []
        for line in self.nmcli('-t', '-e', 'no', '-f', 'DEVICE,TYPE,STATE,CON-UUID', 'device'):
            dev, type, state, uuid = (line.split(':') + [''] * 4)[:4]
            if type != 'wifi' or not state.startswith('connected') or not uuid:
                continue
            info = self.nmcli('-e', 'no', '-g', '802-11-wireless.ssid,802-11-wireless.mode', 'connection', 'show', uuid)
            address = self.nmcli('-e', 'no', '-g', 'IP4.ADDRESS', 'device', 'show', dev)
            ip = address[0].split(' ')[0].split('/')[0] if address else ''
            if info and info[0] and ip:
                found.append({'ssid': info[0], 'ip': ip, 'propio': len(info) > 1 and info[1] == 'ap'})
        # Primero el WiFi que crea la Box: ahí las cámaras no dependen de otro aparato.
        return sorted(found, key=lambda n: not n['propio'])[:4]

    def video(self, now):
        """{kbps, ancho, alto, fps} de lo que llega. kbps en 0 si no llega nada."""
        total, out = None, {'kbps': 0}
        for app in xml.etree.ElementTree.fromstring(self.stats()).iter('application'):
            if app.findtext('name') != self.APP:
                continue
            for s in app.iter('stream'):
                if s.findtext('name') == self.NAME:
                    total = int(s.findtext('bytes_in') or 0)
                    v = s.find('meta/video')
                    if v is not None:
                        out.update({k: int(float(v.findtext(x) or 0)) for k, x in (('ancho', 'width'), ('alto', 'height'), ('fps', 'frame_rate'))})
        if total is not None and self.before and total > self.before[1] and now > self.before[0]:
            out['kbps'] = round((total - self.before[1]) * 8 / 1000 / (now - self.before[0]))
        self.before = None if total is None else (now, total)
        return out

    def read(self, now, video=True):
        if now >= self.next:
            self.next = now + 15
            self.nets = self.wifis()
        if not video:
            return {'redes': self.nets}
        return {'redes': self.nets, 'puerto': self.PORT, 'ruta': '%s/%s' % (self.APP, self.NAME), **self.video(now)}


# ---------- Varias cámaras y el dron ----------
#
# Las cámaras ya no mandan directo al RTMP de BELABOX: entran aquí, cada una con su llave, y de aquí sale un solo
# video hacia BELABOX. Así puede haber varias prendidas y se elige cuál va al aire sin que BELABOX note el cambio.
# Corre en un proceso aparte para no quitarle tiempo a los teléfonos que suman sus datos.

def amf(*values):
    """Valores → AMF0, lo justo para los comandos de RTMP."""
    out = bytearray()

    def text(s):
        s = s.encode()
        out.extend(struct.pack('!H', len(s)) + s)

    def put(v):
        if v is None:
            out.append(5)
        elif isinstance(v, bool):
            out.extend((1, v))
        elif isinstance(v, (int, float)):
            out.extend(b'\0' + struct.pack('!d', v))
        elif isinstance(v, str):
            out.append(2)
            text(v)
        else:
            out.append(3)
            for k, x in v.items():
                text(k)
                put(x)
            out.extend(b'\0\0\x09')
    for v in values:
        put(v)
    return bytes(out)


def unamf(data):
    """AMF0 → lista. Si algo no se entiende, la lista llega hasta ahí."""
    data, pos, out = bytes(data), 0, []

    def take(n):
        nonlocal pos
        if n > len(data) - pos:
            raise ValueError('AMF incompleto')
        pos += n
        return data[pos - n:pos]

    def text(size='!H'):
        return take(struct.unpack(size, take(struct.calcsize(size)))[0]).decode('utf-8', 'replace')

    def fields(level):
        found = {}
        while True:
            name = text()
            if not name and data[pos:pos + 1] == b'\x09':
                take(1)
                return found
            found[name] = value(level + 1)

    def value(level=0):
        kind = take(1)[0]
        if level > 16:
            raise ValueError('AMF muy hondo')
        if kind == 0:
            return struct.unpack('!d', take(8))[0]
        if kind == 1:
            return take(1) != b'\0'
        if kind == 2:
            return text()
        if kind == 3:
            return fields(level)
        if kind in (5, 6):
            return None
        if kind == 8:
            take(4)
            return fields(level)
        if kind == 10:
            return [value(level + 1) for _ in range(min(struct.unpack('!I', take(4))[0], 4096))]
        if kind == 12:
            return text('!I')
        raise ValueError('AMF0 tipo %d' % kind)
    while pos < len(data) and len(out) < 64:
        try:
            out.append(value())
        except ValueError:
            break
    return out


def packet(channel, kind, stream, body, ts=0, size=4096):
    """Un mensaje RTMP ya partido en trozos."""
    ts = int(ts) & 0xFFFFFFFF
    late = struct.pack('!I', ts) if ts >= 0xFFFFFF else b''
    head = bytes([channel]) + min(ts, 0xFFFFFF).to_bytes(3, 'big') + len(body).to_bytes(3, 'big') + bytes([kind]) + struct.pack('<I', stream) + late
    if len(body) <= size:
        return head + body
    out = bytearray(head + body[:size])
    for i in range(size, len(body), size):
        out += bytes([0xC0 | channel]) + late + body[i:i + size]
    return bytes(out)


class Chunks:
    """Arma los mensajes de una conexión RTMP a partir de sus trozos."""
    MOST = 8 << 20

    class Stream:
        __slots__ = ('ts', 'delta', 'size', 'kind', 'long', 'body')

        def __init__(self):
            self.ts = self.delta = self.size = self.kind = 0
            self.long, self.body = False, None

    def __init__(self):
        self.buf, self.size, self.streams = bytearray(), 128, {}
        self.pending = 0  # suma de los mensajes en curso, incluso entre canales distintos

    def feed(self, data):
        """Los mensajes que ya quedaron completos: [(tipo, hora en ms, datos)]."""
        buf, pos, found = self.buf, 0, []
        buf += data
        end = len(buf)
        while pos < end:
            p, fmt, channel = pos + 1, buf[pos] >> 6, buf[pos] & 63
            if channel < 2:
                n = channel + 1
                if end - p < n:
                    break
                channel = 64 + buf[p] + (buf[p + 1] << 8 if n == 2 else 0)
                p += n
            s = self.streams.get(channel)
            if s is None:
                # Con fmt 1 también viene completo (tamaño y tipo): así manda librtmp sus avisos de control.
                if fmt > 1 or len(self.streams) >= 64:
                    raise ValueError('trozo sin principio')
                s = self.streams[channel] = self.Stream()
            if s.body is not None and fmt != 3:
                raise ValueError('mensaje a medias')
            if end - p < (11, 7, 3, 0)[fmt]:
                break
            ts, delta, size, kind, long = s.ts, s.delta, s.size, s.kind, s.long
            if fmt < 3:
                delta = int.from_bytes(buf[p:p + 3], 'big')
                if fmt < 2:
                    size, kind = int.from_bytes(buf[p + 3:p + 6], 'big'), buf[p + 6]
                p += (11, 7, 3)[fmt]
                long = delta == 0xFFFFFF
                if long:
                    if end - p < 4:
                        break
                    delta = int.from_bytes(buf[p:p + 4], 'big')
                    p += 4
                ts = delta if fmt == 0 else ts + delta
            else:
                if long:
                    # Pasadas 4 h 39 min unos equipos repiten la hora en cada trozo y otros no: se lee si de verdad viene.
                    if end - p < 4:
                        break
                    if s.body is None or int.from_bytes(buf[p:p + 4], 'big') == delta:
                        p += 4
                if s.body is None:
                    ts += delta
            if (s.body is None and size > self.MOST - self.pending) or (kind != 9 and size > 1 << 20):
                raise ValueError('mensaje enorme')
            missing = size - len(s.body or b'')
            n = min(missing, self.size)
            if end - p < n:
                break
            if s.body is None:
                self.pending += size
                s.body = bytearray()
            s.ts, s.delta, s.size, s.kind, s.long = ts, delta, size, kind, long
            s.body += buf[p:p + n]
            pos, missing = p + n, missing - n
            # Un cuadro grande son cientos de trozos seguidos: se juntan de un jalón en lugar de uno por uno.
            step = self.size + 1
            many = min(missing // self.size, (end - pos) // step)
            if many > 2 and not long and channel < 64:
                run = buf[pos:pos + many * step]
                if run[::step] == bytes([0xC0 | channel]) * many:
                    del run[::step]
                    s.body += run
                    pos, missing = pos + many * step, missing - len(run)
            if missing:
                continue
            body, s.body = bytes(s.body), None
            self.pending -= size
            if kind == 1 and size == 4:
                self.size = max(1, int.from_bytes(body, 'big') & 0x7FFFFFFF)
            elif kind == 2 and size == 4:
                other = self.streams.get(int.from_bytes(body, 'big'))
                if other and other.body is not None:
                    self.pending -= other.size
                    other.body = None
            else:
                found.append((kind, ts, body))
        del buf[:pos]
        return found


def picture(config):
    """Ancho y alto de la imagen, según el encabezado H.264 (AVCDecoderConfigurationRecord)."""
    size = struct.unpack_from('!H', config, 6)[0]
    data = re.sub(b'\0\0\x03', b'\0\0', bytes(config[8:8 + size]))
    bits, pos = ''.join('{:08b}'.format(x) for x in data[1:]), 0

    def u(n):
        nonlocal pos
        pos += n
        return int(bits[pos - n:pos] or '0', 2)

    def ue():
        zeros = bits.index('1', pos) - pos
        u(zeros)
        return u(zeros + 1) - 1
    profile, chroma = u(8), 1
    u(16)
    ue()
    if profile in (100, 110, 122, 244, 44, 83, 86, 118, 128):
        chroma = ue()
        if chroma == 3:
            u(1)
        ue(), ue(), u(1)
        if u(1):
            for i in range(8 if chroma != 3 else 12):
                if u(1):
                    last = after = 8
                    for _ in range(16 if i < 6 else 64):
                        if after:
                            k = ue()
                            after = (last + ((k + 1) // 2 if k & 1 else -(k // 2)) + 256) % 256
                        last = after or last
    ue()
    order = ue()
    if order == 0:
        ue()
    elif order == 1:
        u(1), ue(), ue()
        for _ in range(ue()):
            ue()
    ue(), u(1)
    width, height, frames = (ue() + 1) * 16, (ue() + 1) * 16, u(1)
    height *= 2 - frames
    if not frames:
        u(1)
    u(1)
    if u(1):
        left, right, top, bottom = ue(), ue(), ue(), ue()
        width -= (left + right) * (1 if chroma in (0, 3) else 2)
        height -= (top + bottom) * (2 if chroma == 1 else 1) * (2 - frames)
    return width, height


RATES = (96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350)
# Audio AAC de 48 kHz en estéreo para cuando nadie manda sonido. Sin audio, BELABOX no saca nada.
QUIET = b'\xaf\x00\x11\x90'


def quiet(config):
    """(cuadro en silencio, cuánto dura en ms) para ese encabezado de audio, o None si es de otro tipo."""
    kind, rate, channels = config[2] >> 3, (config[2] & 7) << 1 | config[3] >> 7, config[3] >> 3 & 15
    if kind != 2 or rate >= len(RATES) or channels not in (1, 2):
        return None
    frame = b'\x00\xc8\x00\x80\x23\x80' if channels == 1 else b'\x21\x00\x49\x90\x02\x19\x00\x23\x80'
    return b'\xaf\x01' + frame, 1024000 / RATES[rate]


def ms():
    return time.monotonic() * 1000


class Camera:
    """Lo que llega con una llave: una DJI, el dron, OBS…"""
    def __init__(self, key, kind):
        self.key, self.kind, self.link = key, kind, None
        self.wait = 0                # su búfer, en milisegundos
        self.line = collections.deque()   # lo que ya llegó y espera su hora: (hora, tipo, contenido)
        self.start()

    def start(self):
        """Conexión nueva: su reloj y su imagen empiezan de cero."""
        self.since = self.turn = ms()
        self.avc = self.aac = self.still = self.wrong = self.offset = self.lag = None
        self.width = self.height = self.late = self.slow = 0
        self.last, self.least = float('-inf'), float('inf')
        self.video = self.sound = self.hold = float('-inf')
        self.line.clear()
        self.queued = 0
        self.good = None             # desde cuándo llega bien, sin interrupciones
        self.count = [0, 0]          # cuadros y bytes de este segundo
        self.fps = self.kbps = 0.0

    def reconnect(self):
        if not self.line:
            self.start()
            return
        # Lo ya recibido aún pertenece a la conexión anterior. No mezclar sus
        # encabezados con los de la nueva ni vaciar varios segundos de video.
        if self.line[-1][1] != 0:
            self.line.append((self.line[-1][0], 0, b''))
        self.offset = self.lag = self.good = None
        self.last, self.least = float('-inf'), float('inf')
        self.since = self.turn = ms()
        self.late = self.slow = 0

    def clock(self, ts, now):
        """Hora de la cámara → hora de aquí. El cuadro que menos tardó en llegar dice cuál es la diferencia."""
        if self.offset is None or ts < self.last - 1000:
            self.offset, self.least = now - ts, float('inf')
        self.last = max(ts, self.last) if ts >= self.last - 1000 else ts
        late = now - ts - self.offset
        if late < 0:
            self.offset += late
            late = 0
        self.least = min(self.least, late)
        if now - self.turn > 10000:
            # Ningún reloj es perfecto: en horas de transmisión se separan. Se corrige de a poquito.
            if 40 < self.least < 1e9:
                self.offset += 20
            self.turn, self.least = now, float('inf')
        return ts + self.offset

    def push(self, much):
        """Recorre su hora, también la de lo que ya está en la fila."""
        self.offset += much
        self.move(much)

    def move(self, much):
        self.line = collections.deque((at + much, kind, body) for at, kind, body in self.line)

    def there(self):
        """Sigue conectada, o se acaba de ir y todavía queda algo suyo en la fila."""
        return bool(self.link or self.line)

    def alive(self, now):
        return bool(self.there() and self.still and not self.wrong and now - max(self.video, self.hold) < 1500)

    def second(self, now, passed):
        frames, size = self.count
        self.count = [0, 0]
        self.fps += (frames / passed - self.fps) / 2
        self.kbps += (size * 8 / 1000 / passed - self.kbps) / 2
        if not self.alive(now):
            self.good = None
        elif self.good is None:
            self.good = now


class Incoming(asyncio.Protocol):
    """La conexión de una cámara. Contesta igual que TQ Live, que ya se probó con las DJI y el dron."""
    def __init__(self, studio):
        self.studio, self.chunks, self.hand, self.step = studio, Chunks(), bytearray(), 0
        self.got = self.told = 0
        self.window, self.app, self.camera, self.heard = 2500000, '', None, ms()

    def connection_made(self, transport):
        self.transport = transport
        s = transport.get_extra_info('socket')
        if s is not None:
            s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.studio.enter(self)

    def connection_lost(self, error):
        self.studio.leave(self)

    def data_received(self, data):
        self.heard = ms()
        self.got += len(data)
        try:
            if self.step < 2:
                data = self.shake(data)
            if data:
                for message in self.chunks.feed(data):
                    self.take(*message)
            if self.got - self.told >= self.window // 2:
                self.told = self.got
                self.control(3, struct.pack('!I', self.got & 0xFFFFFFFF))
        except (ValueError, IndexError, KeyError, TypeError, struct.error):
            self.transport.abort()

    def shake(self, data):
        self.hand += data
        if self.step == 0 and len(self.hand) >= 1537:
            if self.hand[0] != 3:
                raise ValueError('no es RTMP')
            self.transport.write(b'\x03' + bytes(1536) + self.hand[1:1537])
            del self.hand[:1537]
            self.step = 1
        if self.step == 1 and len(self.hand) >= 1536:
            self.step = 2
            rest, self.hand = bytes(self.hand[1536:]), None
            return rest
        return b''

    def control(self, kind, body):
        self.transport.write(packet(2, kind, 0, body))

    def reply(self, channel, stream, *values):
        self.transport.write(packet(channel, 20, stream, amf(*values)))

    def take(self, kind, ts, body):
        if kind in (8, 9):
            if self.camera and self.camera.link is self and body:
                self.studio.take(self.camera, kind, ts, body)
        elif kind == 4 and body[:2] == b'\0\x06':
            self.control(4, b'\0\x07' + body[2:6])
        elif kind in (5, 6) and len(body) >= 4:
            n = struct.unpack_from('!I', body)[0]
            if n:
                self.window = max(128, n if kind == 5 else min(n, self.window))
        elif kind == 20 or kind == 17 and body:
            self.command(unamf(body if kind == 20 else body[1:]))

    def command(self, v):
        v += [None] * (4 - len(v))
        name, n = v[0], v[1] or 0
        if name == 'connect':
            self.app = str(v[2].get('app') or '') if isinstance(v[2], dict) else ''
            self.control(5, struct.pack('!I', 2500000))
            self.control(6, struct.pack('!IB', 2500000, 2))
            self.control(1, struct.pack('!I', 4096))
            self.reply(3, 0, '_result', n, {'fmsVer': 'FMS/3,0,1,123', 'capabilities': 31}, {
                'level': 'status', 'code': 'NetConnection.Connect.Success', 'description': 'Conectado a TQ Link', 'objectEncoding': 0})
        elif name == 'createStream':
            self.reply(3, 0, '_result', n, None, 1)
        elif name in ('releaseStream', 'FCPublish'):
            self.reply(3, 0, '_result', n, None, None)
        elif name == 'publish':
            # Si pegaron la dirección completa en «Servidor», la llave viene en la aplicación («live/llave»).
            for text in (v[3], self.app):
                key = str(text or '').split('?')[0].strip().rstrip('/').split('/')[-1]
                if self.studio.known(key):
                    break
            else:
                self.studio.refused = ms()
                self.reply(5, 1, 'onStatus', 0, None, {'level': 'error', 'code': 'NetStream.Publish.BadName', 'description': 'Llave desconocida'})
                return self.transport.close()
            self.control(4, struct.pack('!HI', 0, 1))
            self.reply(5, 1, 'onStatus', 0, None, {'level': 'status', 'code': 'NetStream.Publish.Start', 'description': 'Publicación iniciada'})
            self.studio.publish(self, key)
        elif name in ('deleteStream', 'FCUnpublish', 'closeStream'):
            self.studio.silent(self)


class Outgoing(asyncio.Protocol):
    """Publica en el RTMP que BELABOX ya trae, como si fuera una sola cámara."""
    SIZE = 65536

    def __init__(self, ready, lost, app='publish', name='live'):
        self.ready, self.lost, self.app, self.name = ready, lost, app, name
        self.chunks, self.hand, self.on, self.wrong, self.since = Chunks(), bytearray(), False, 'sin', ms()

    def connection_made(self, transport):
        self.transport = transport
        transport.write(b'\x03' + bytes(1536))

    def connection_lost(self, error):
        self.on = False
        self.lost(self)

    def data_received(self, data):
        try:
            if self.hand is not None:
                self.hand += data
                if len(self.hand) < 3073:
                    return
                self.transport.write(bytes(self.hand[1:1537]) + packet(2, 1, 0, struct.pack('!I', self.SIZE)))
                self.call('connect', 1, {'app': self.app, 'type': 'nonprivate', 'flashVer': 'FMLE/3.0', 'tcUrl': 'rtmp://127.0.0.1:1935/' + self.app})
                data, self.hand = self.hand[3073:], None
            for kind, _, body in self.chunks.feed(data):
                if kind == 4 and body[:2] == b'\0\x06':   # sin esta respuesta el servidor cuelga al minuto y medio
                    self.transport.write(packet(2, 4, 0, b'\0\x07' + body[2:6]))
                elif kind == 20:
                    self.command(unamf(body))
        except (ValueError, IndexError, KeyError, TypeError, struct.error):
            self.transport.abort()

    def call(self, *values, stream=0):
        self.transport.write(packet(3 if not stream else 4, 20, stream, amf(*values), size=self.SIZE))

    def command(self, v):
        if v[0] == '_result' and v[1] == 1:
            self.call('createStream', 2, None)
        elif v[0] == '_result' and v[1] == 2:
            self.stream = int(v[3])
            self.call('publish', 3, None, self.name, 'live', stream=self.stream)
        elif v[0] == 'onStatus':
            if v[3].get('code') == 'NetStream.Publish.Start':
                self.on, self.wrong = True, None
                self.ready(self)
            elif v[3].get('level') == 'error':
                self.wrong = 'ocupado'   # alguien más ya manda directo al RTMP de BELABOX
                self.transport.close()
        elif v[0] == '_error':
            self.transport.close()

    def close(self):
        """A propósito: no es una falla."""
        self.on, self.wrong = False, None
        self.transport.close()

    def send(self, kind, ts, body):
        self.transport.write(packet({8: 6, 9: 7}.get(kind, 5), kind, self.stream, body, ts, self.SIZE))


class Studio:
    """Recibe a todas y saca una sola señal continua.
    · Cambia de cámara justo en un cuadro completo, así que no se ve ningún brinco.
    · Si la del aire se corta, deja fija su última imagen y, si hay otra, la pone. BELABOX no llega a notarlo.
    · Si después de HOLD segundos no volvió ninguna, suelta la señal para que en OBS entre tu pantalla de espera."""
    # Dejar espacio para ambos procesos, RTMP y la salida bajo MemoryMax=256M.
    QUEUE_LIMIT, TOTAL_LIMIT, FRAME_LIMIT = 20 << 20, 64 << 20, 2048
    PORT, HOLD, FREEZE, MUTE, BACK, WAIT = 1937, 20000, 1500, 1000, 5000, 5000

    def __init__(self, out=('127.0.0.1', 1935)):
        self.target, self.links, self.cameras = out, [], {}
        self.token, self.kinds, self.off, self.waits = None, {}, set(), {}
        self.alarm = lambda at: None      # pide que se llame a flow() a esa hora
        self.registered = False
        self.chosen = self.voice = None
        self.spare = True
        self.only = False                 # con un micrófono fijo: si falla, silencio en vez de otro
        self.refused = self.measured = float('-inf')
        self.out = self.air = self.talker = None
        self.wrong, self.again, self.picked = None, float('-inf'), False

    # --- Entradas ---

    def known(self, key):
        return bool(self.token and key not in self.off and re.fullmatch(self.token + '-[A-Za-z0-9-]{1,30}', key)
                    and (not self.registered or key in self.kinds or key == self.token + '-cam'))

    def kind(self, key):
        tail = key.split('-', 1)[-1]
        return self.kinds.get(key) or ('dji' if re.fullmatch('cam|d[0-9a-f]{6}', tail) else 'fly' if tail.startswith('dron') else 'rtmp')

    def enter(self, link):
        # Con el cupo lleno cede su lugar la más vieja que no manda video. La que manda, nunca.
        if len(self.links) >= 12:
            old = next((x for x in self.links if not x.camera), None)
            (old or link).transport.abort()
        self.links.append(link)

    def leave(self, link):
        if link in self.links:
            self.links.remove(link)
        self.silent(link)

    def silent(self, link):
        """Dejó de mandar."""
        camera, link.camera = link.camera, None
        if camera and camera.link is link:
            camera.link = None
            log('%s dejó de mandar video' % camera.key.split('-', 1)[-1])

    def publish(self, link, key):
        camera = self.cameras.get(key) or self.cameras.setdefault(key, Camera(key, self.kind(key)))
        if camera.link is link:
            return
        if link.camera:
            self.silent(link)
        # La misma llave otra vez: la cámara se reconectó y la conexión anterior se quedó colgada. Vale la nueva.
        old, still = camera.link, camera.still
        camera.reconnect()
        camera.kind, camera.link, link.camera, camera.wait = self.kind(key), link, camera, self.waits.get(key, 0)
        if old:
            old.camera = None
            old.transport.abort()
        if self.air is camera and not camera.line:
            self.cut = True
            self.frozen = still or self.frozen
        log('%s ya manda video' % key.split('-', 1)[-1])

    # --- La fila de cada cámara ---

    def take(self, camera, kind, ts, body):
        """Lo que llega espera el búfer de su cámara y sale a la hora que le toca: así un tropiezo del WiFi no se nota."""
        if camera.key in self.off or not body:
            return
        # RTMP mejorado avc1 -> AVC clásico, que entiende el receptor local de BELABOX.
        if kind == 9 and body[0] & 0x80 and body[1:5] == b'avc1':
            frame, tag = bytes([(body[0] & 0x70) | 7]), body[0] & 15
            if tag == 0:
                body = frame + bytes(4) + body[5:]
            elif tag == 1 and len(body) > 8:
                body = frame + b'\x01' + body[5:]
            elif tag == 3:
                body = frame + b'\x01' + bytes(3) + body[5:]
            else:
                return
        if (kind == 8 or body[1:2] == b'\0') and len(body) > 256 << 10:
            raise ValueError('audio o encabezado demasiado grande')
        now = ms()
        camera.count[1] += len(body)
        # Los encabezados no traen buena hora: van detrás de lo último que llegó.
        timed = len(body) > 5 and body[0] & 0x8F == 7 and body[1] == 1 if kind == 9 else len(body) > 2 and body[0] >> 4 == 10 and body[1] != 0
        if timed:
            at = camera.clock(ts, now) + camera.wait
        else:
            at = camera.line[-1][0] if camera.line else now
        if not camera.line and at - now < 1:
            return self.play(camera, kind, at, body)
        if (len(camera.line) >= self.FRAME_LIMIT or camera.queued + len(body) > self.QUEUE_LIMIT
                or sum(c.queued for c in self.cameras.values()) + len(body) > self.TOTAL_LIMIT):
            log('Búfer lleno: se reconecta solo la entrada afectada')
            if camera.link:
                link = camera.link
                self.silent(link)
                link.transport.abort()
            return
        camera.queued += len(body)
        camera.line.append((at, kind, body))
        if len(camera.line) == 1:
            self.alarm(at)

    def play(self, camera, kind, at, body):
        if kind == 0:   # aquí termina la parte guardada de la conexión anterior
            camera.avc = camera.aac = camera.still = camera.wrong = None
            camera.video = camera.sound = float('-inf')
            if self.air is camera:
                self.cut = True
            return
        (self.sound if kind == 8 else self.video)(camera, at, body)

    def flow(self):
        """Saca de cada fila lo que ya le toca. Regresa a qué hora sale lo siguiente."""
        now, following = ms(), float('inf')
        for camera in list(self.cameras.values()):
            while camera.line and camera.line[0][0] - now < 1:
                self.play(camera, *self.next(camera))
            if camera.line:
                following = min(following, camera.line[0][0])
        return following

    @staticmethod
    def next(camera):
        at, kind, body = camera.line.popleft()
        camera.queued -= len(body)
        return kind, at, body

    def stretch(self, camera, wait):
        """Le cambia el búfer sin desconectarla. Más largo: se detiene ese tanto. Más corto: se salta ese tanto."""
        much, camera.wait, now = wait - camera.wait, wait, ms()
        if not much or not camera.there():
            return
        camera.move(much)
        if much > 0:
            camera.hold = now + much      # no se cayó: la de respaldo no tiene por qué entrar
        else:
            for _ in range(len(camera.line)):
                if camera.line[0][0] > now:
                    break
                kind, at, body = self.next(camera)
                if kind == 0 or body[1:2] == b'\0':
                    self.play(camera, kind, at, body)
                elif kind == 9 and camera is self.air:
                    self.cut = True       # falta un pedazo: sigue en el próximo cuadro completo
        if camera.line:
            self.alarm(camera.line[0][0])

    def video(self, camera, at, body):
        now = ms()
        if body[0] & 0x80 or body[0] & 15 != 7:
            camera.wrong = 'h265' if body[0] & 15 == 12 or body[1:5] == b'hvc1' else 'formato'
            return
        if len(body) < 6 or body[1] > 1:
            return
        if body[1] == 0:
            if camera.avc != body:
                camera.still = None
                if self.air is camera:
                    self.cut = True
            camera.avc, camera.wrong = body, None
            try:
                camera.width, camera.height = picture(body[5:])
            except (ValueError, IndexError, struct.error):
                camera.width = camera.height = 0
            return
        if not camera.avc:
            return
        key = body[0] >> 4 == 1
        camera.video = now
        camera.count[0] += 1
        if key:
            camera.still = body
        if not (self.out and self.out.on):
            return
        if camera is self.air and not self.cut:
            return self.show(camera, at, body)
        if not key or camera is not self.want(now):
            return
        # Entra (o regresa) en un cuadro completo y siempre después de lo último que salió. Lo que se quedó atorado en
        # el WiFi llega de golpe y ya es viejo: se salta hasta alcanzar el presente en lugar de arrastrar el retraso.
        if at - self.epoch < self.shown - 250:
            late = now - at
            if camera.lag is None or late < camera.lag - 200:
                camera.lag = late
                return
            camera.push(self.shown + 1 - (at - self.epoch))   # no es un atorón: así de atrasada viene siempre
            at = self.epoch + self.shown + 1
        camera.lag = None
        if self.air is not camera:
            log('Al aire: %s' % camera.key.split('-', 1)[-1])
        # Con tres fuentes el cuadro clave de otra cámara puede llegar primero.
        # Solo se cumple la orden cuando ya sale la imagen que pidió el teléfono.
        if camera.key == self.chosen:
            self.picked = False
        self.air, self.cut = camera, False
        self.show(camera, at, body)

    def metadata(self, camera, at):
        self.dimensions = camera.width, camera.height
        self.out.send(18, at, amf('@setDataFrame', 'onMetaData', {
            'width': camera.width, 'height': camera.height, 'framerate': 30, 'videocodecid': 7, 'audiocodecid': 10}))

    def show(self, camera, at, body):
        if camera.avc != self.header:
            if self.dimensions != (camera.width, camera.height):
                self.metadata(camera, max(self.shown, 0))
            self.header = camera.avc
            self.out.send(9, max(self.shown, 0), camera.avc)
        self.shown = max(at - self.epoch, self.shown + 1)
        self.real, self.frozen = ms(), camera.still
        self.out.send(9, self.shown, body)

    def sound(self, camera, at, body):
        if body[0] >> 4 != 10 or len(body) < 3:
            return
        now = ms()
        if body[1] == 0:
            camera.aac = body if len(body) > 3 else None
            return
        if not camera.aac:
            return
        camera.sound = now
        if not (self.out and self.out.on) or camera is not self.talks(now):
            return
        at -= self.epoch
        if at <= self.heard:
            camera.late += 1
            if camera.late < 100:
                return
            camera.push(self.heard + 1 - at)
            at = self.heard + 1
        camera.late = 0
        self.talker = camera
        self.tone(camera.aac)
        self.heard, self.spoke = at, now
        self.out.send(8, at, body)

    def tone(self, config):
        if config != self.voiced:
            self.voiced = config
            self.out.send(8, max(self.heard, 0), config)

    # --- Quién va al aire ---

    def usable(self, now):
        return [c for c in self.cameras.values() if c.alive(now) and c.key not in self.off]

    def following(self, ready, key):
        """La que sigue de esa en la lista del teléfono: la misma que anuncia la app, sin importar cuál se conectó primero."""
        order = list(self.kinds)
        here = order.index(key) if key in order else -1
        return min(ready, key=lambda c: (order.index(c.key) - here - 1) % len(order) if c.key in order else len(order), default=None)

    def want(self, now):
        """La que debe verse: la que elegiste, o la de respaldo mientras vuelve."""
        ready = self.usable(now)
        mine = self.cameras.get(self.chosen)
        if mine in ready:
            # Después de un corte se espera a que venga pareja, para no andar brincando entre las dos.
            if self.air in (None, mine) or self.air not in ready or self.picked or (mine.good and now - mine.good > self.BACK):
                return mine
            return self.air
        if not ready:
            return None
        if self.picked and self.air in ready:
            return self.air               # pediste una que ya no llega: la que va bien no se corta por eso
        if self.chosen and not self.spare:
            return None
        best = self.air if self.air in ready else self.following(ready, self.chosen)
        if not self.chosen:
            self.chosen = best.key
        return best

    def talks(self, now):
        """De quién se oye: la que fijaste; si no, la del aire. El dron no trae tu voz, así que se queda la que ya hablaba."""
        def can(c):
            return c and c.there() and c.aac and now - max(c.sound, c.hold) < 1500 and c.key not in self.off
        fixed = self.cameras.get(self.voice)
        if can(fixed):
            return fixed
        if self.voice and self.only:
            return None
        if not self.spare and self.chosen and not (self.air and self.air.alive(now)):
            return None  # una cámara de respaldo deshabilitada tampoco presta su voz
        if can(self.air) and self.air.kind != 'fly':
            return self.air
        if can(self.talker) and self.talker.kind != 'fly':
            return self.talker
        return next((c for c in self.cameras.values() if c.kind != 'fly' and can(c)), None)

    # --- Salida ---

    def begin(self, out):
        """BELABOX aceptó la señal: van los encabezados y la última imagen completa."""
        now = ms()
        camera = self.want(now)
        if not camera or not camera.still:
            return out.close()
        if camera.key == self.chosen:
            self.picked = False
        self.epoch, self.shown, self.heard = now, 0.0, 0.0
        self.air, self.cut, self.frozen, self.real, self.spoke = camera, True, camera.still, now, now
        self.header, self.voiced, self.wrong = camera.avc, None, None
        self.metadata(camera, 0)
        out.send(9, 0, camera.avc)
        talker = self.talks(now)
        self.tone(talker.aac if talker else QUIET)
        out.send(9, 0, camera.still)
        log('BELABOX ya recibe el video: %s' % camera.key.split('-', 1)[-1])

    def lost(self, out):
        if self.out is out:
            self.out, self.air = None, None
            self.wrong, self.again = out.wrong, ms() + (2000 if out.wrong else 300)

    async def open(self):
        try:
            _, self.out = await asyncio.wait_for(asyncio.get_running_loop().create_connection(lambda: Outgoing(self.begin, self.lost), *self.target), 3)
        except (OSError, asyncio.TimeoutError):
            self.wrong, self.again = 'sin', ms() + 2000

    def tick(self):
        """Diez veces por segundo: sostiene la imagen y el audio, y revisa a las cámaras."""
        now = ms()
        self.health(now)
        if not self.out:
            return now >= self.again and self.want(now) is not None
        if not self.out.on:
            if now - self.out.since > 6000:
                self.out.transport.abort()
            return False
        if self.out.transport.get_write_buffer_size() > 8 << 20:
            self.out.transport.abort()   # BELABOX dejó de leer: se empieza de nuevo
            return False
        quiet_for = now - self.real
        if quiet_for > (2500 if self.air and self.air.key in self.off and not self.usable(now) else self.HOLD):
            log('Sin cámaras: se suelta la señal')
            self.out.close()
            return False
        here = now - self.epoch
        if self.frozen and quiet_for > self.FREEZE and here - self.shown > 200:
            self.cut = True
            self.shown = here
            self.out.send(9, here, self.frozen)
        if now - self.spoke > self.MUTE:
            made = quiet(self.voiced)
            if not made:
                self.tone(QUIET)
                made = quiet(QUIET)
            while self.heard + made[1] < here - 100:
                self.heard += made[1]
                self.out.send(8, self.heard, made[0])
        return False

    def health(self, now):
        for link in list(self.links):
            c = link.camera
            if now - link.heard > (60000 if c and c.kind != 'dji' else 15000):
                link.transport.abort()   # al dron y a OBS hay que reiniciarlos a mano: se les espera más
        if now - self.measured < 1000:
            return
        passed, self.measured = min((now - self.measured) / 1000, 60), now
        for c in list(self.cameras.values()):
            if not c.there():
                # Para estadísticas basta con las medidas. La salida conserva
                # por separado la única imagen necesaria durante un corte.
                c.still = c.avc = c.aac = None
                if now - c.video >= 60000:
                    del self.cameras[c.key]
                    continue
            c.second(now, passed)
            if c.kind != 'dji' or not c.link or now - c.since < 8000:
                c.slow = 0
                continue
            # Solo la voz: no se corta un micrófono que sigue sonando.
            talking = c is self.talker and c is not self.air and now - c.sound < 1500
            c.slow = c.slow + 1 if c.fps < 10 and not talking else 0
            if c.slow >= (10 if c.still else 37):
                log('%s llegaba entrecortada (%d cuadros por segundo): que se conecte de nuevo' % (c.key.split('-', 1)[-1], c.fps))
                c.link.transport.abort()

    # --- Con el programa principal ---

    def order(self, m):
        if 'token' in m:
            self.token = m['token']
        if 'tipos' in m:
            self.kinds = m['tipos']
            self.registered = m.get('registrada', True)
        if 'apagadas' in m:
            self.off = set(m['apagadas'])
        if 'apagadas' in m or 'tipos' in m:
            for key, c in list(self.cameras.items()):
                if self.known(key):
                    continue
                # Apagar corta también lo que quedó en el búfer y cualquier
                # último cuadro que se pudiera volver a emitir en una pausa.
                if c.link:
                    link = c.link
                    self.silent(link)
                    link.transport.abort()
                c.start()
                del self.cameras[key]
                if self.talker is c:
                    self.talker = None
                if self.air is c:
                    self.air = self.frozen = None
                    self.cut = True
        if 'buferes' in m:
            self.waits = m['buferes']
            for c in self.cameras.values():
                self.stretch(c, self.waits.get(c.key, 0))
        if 'respaldo' in m:
            self.spare = bool(m['respaldo'])
        if 'voz' in m:
            self.voice = m['voz']
        if 'solo' in m:
            self.only = bool(m['solo'])
        if 'aire' in m:
            self.chosen = m['aire'] if m['aire'] and ('token' in m or self.known(m['aire'])) else None
            self.picked = bool(self.chosen and (not self.air or self.air.key != self.chosen))
        if self.chosen and not self.known(self.chosen):
            # Apagaste la elegida. Con respaldo entra la que sigue. Sin él no entra ninguna hasta que tú digas,
            # salvo que no hubiera otra prendida: entonces va la próxima que prendas.
            if self.spare or not any(k not in self.off and k != self.chosen for k in self.kinds):
                best = self.following(self.usable(ms()), self.chosen)
                self.chosen = best.key if best else None
            self.picked = False
        if 'apagadas' in m and self.out and self.out.on and not self.air and not self.want(ms()):
            self.out.close()              # no queda nada que mostrar: tu pantalla de espera entra ya, no la última imagen
        if self.voice and self.registered and self.voice not in self.kinds:
            self.voice = None
        if m.get('soltar') in self.cameras and self.cameras[m['soltar']].link:
            self.cameras[m['soltar']].link.transport.abort()

    def showing(self, now):
        """(la cámara que se ve, cómo va la señal)."""
        if not (self.out and self.out.on):
            return None, self.wrong or 'espera'
        return (self.air.key, 'va') if self.air and now - self.real < self.FREEZE else (None, 'fija')

    def report(self):
        now = ms()
        talker = self.talks(now)
        shown, how = self.showing(now)
        return {'aire': shown, 'elegida': self.chosen, 'voz': self.voice, 'solo': self.only, 'respaldo': self.spare,
                'salida': how, 'rechazo': now - self.refused < 15000, 'bufer': True,
                'entradas': [{'k': c.key, 't': c.kind, 'con': bool(c.link), 'ok': c.alive(now), 'kbps': round(c.kbps) if c.link else 0,
                              'ancho': c.width, 'alto': c.height, 'fps': round(c.fps) if c.link else 0, 'audio': now - c.sound < 1500,
                              'oye': c is talker, 'mal': c.wrong} for c in self.cameras.values() if c.link or now - c.video < 60000][:8]}


async def studio(port=Studio.PORT):
    """El proceso de video: recibe órdenes por su entrada y cuenta cómo va por su salida, un renglón JSON a la vez."""
    loop, s = asyncio.get_running_loop(), Studio()
    orders = asyncio.StreamReader()
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(orders), sys.stdin)
    s.order(json.loads(await orders.readline()))
    bell = [None, float('inf')]

    def alarm(at):
        if at < bell[1]:
            if bell[0]:
                bell[0].cancel()
            bell[:] = loop.call_later(max(at - ms(), 0) / 1000, ring), at

    def ring():
        bell[:] = None, float('inf')
        alarm(s.flow())
    s.alarm = alarm
    listener = await loop.create_server(lambda: Incoming(s), '0.0.0.0', port)

    async def tick():
        said, seen = float('-inf'), None
        while True:
            if s.tick():
                await s.open()
            now = s.showing(ms())
            if ms() - said > 1000 or now != seen:
                said, seen = ms(), now
                print(json.dumps(s.report()), flush=True)
            await asyncio.sleep(0.1)
    ticking = asyncio.ensure_future(tick())
    ticking.add_done_callback(lambda _: orders.feed_eof())
    while True:
        line = await orders.readline()
        if not line:
            break   # se cerró el programa principal (o falló el reloj): systemd o él lo vuelven a abrir
        s.order(json.loads(line))
        print(json.dumps({**s.report(), 'orden': True}), flush=True)
    listener.close()
    if ticking.done():
        ticking.result()


class Video:
    """El proceso de video visto desde el programa principal, y lo que decidiste desde el teléfono sobre tus cámaras."""
    def __init__(self, folder):
        self.file = os.path.join(folder, 'camaras.json')
        try:
            with open(self.file, encoding='utf-8') as f:
                self.saved = json.load(f)
        except (OSError, ValueError):
            self.saved = {}
        if not re.fullmatch('[a-z2-9]{5}', str(self.saved.get('token'))):
            # Sin este principio en la llave no entra nadie: así otro equipo de tu WiFi no puede meterse a tu directo.
            self.saved = {'token': ''.join(secrets.choice('abcdefghjkmnpqrstuvwxyz23456789') for _ in range(5)), 'lista': {}}
            self.save()
        self.state = self.input = None
        self.broken, self.told = False, lambda: None

    def save(self):
        temp = self.file + '.tmp'
        with open(os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), 'w', encoding='utf-8') as f:
            json.dump(self.saved, f, ensure_ascii=False)
        os.replace(temp, self.file)

    def setup(self):
        cards = self.saved['lista']
        return {'token': self.saved['token'], 'registrada': self.saved.get('registrada', bool(cards)),
                'tipos': {k: c['t'] for k, c in cards.items()},
                'apagadas': [k for k, c in cards.items() if not c['on']], 'buferes': {k: c.get('b', 0) for k, c in cards.items()},
                'aire': self.saved.get('aire'), 'voz': self.saved.get('voz'),
                'solo': self.saved.get('solo', False), 'respaldo': self.saved.get('respaldo', True)}

    def tell(self, m):
        if self.input:
            self.input.write(json.dumps(m).encode() + b'\n')

    def mine(self, key):
        return key if isinstance(key, str) and re.fullmatch(self.saved['token'] + '-[A-Za-z0-9-]{1,30}', key) else None

    def ask(self, phone, m):
        """Lo que manda el teléfono: su lista de cámaras o un cambio (cuál va al aire, de cuál se oye, el respaldo)."""
        order = {}
        if isinstance(m.get('lista'), list):
            cards = {k: c for k, c in self.saved['lista'].items() if c.get('de') != phone}
            for c in m['lista'][:12]:
                key, wait = self.mine(c.get('k')), c.get('b')
                if key and c.get('t') in ('dji', 'fly', 'rtmp'):
                    cards[key] = {'n': re.sub(r'[\x00-\x1f]', ' ', str(c.get('n') or 'Cámara')).strip()[:30], 't': c['t'],
                                  'on': c.get('on') is not False, 'b': wait if type(wait) is int and 0 <= wait <= Studio.WAIT else 0, 'de': phone}
            self.saved['registrada'] = True
            self.saved['lista'] = dict(list(cards.items())[-24:])
            order = {k: v for k, v in self.setup().items() if k in ('tipos', 'apagadas', 'buferes', 'registrada')}
        for name in ('aire', 'voz'):
            if name in m:
                self.saved[name] = order[name] = self.mine(m[name])
        for name in ('respaldo', 'solo'):
            if isinstance(m.get(name), bool):
                self.saved[name] = order[name] = m[name]
        if self.mine(m.get('soltar')):
            order['soltar'] = m['soltar']
        if order:
            self.save()
            self.tell(order)

    def hear(self, state):
        if state['elegida'] != self.saved.get('aire'):
            self.saved['aire'] = state['elegida']
            self.save()
        before, self.state = self.state or {}, state
        # El teléfono acaba de pedir algo, o cambió lo que se ve: se le dice luego luego.
        if state.pop('orden', False) or any(state[k] != before.get(k) for k in ('aire', 'salida')):
            self.told()

    def message(self):
        """Lo que se le agrega a la orden «cameras». Mientras arranca, espera. Si falla, avisa sin cambiar de puerto."""
        if not self.state:
            if not self.broken:
                return None
            # Un fallo del receptor no convierte esta Box en una de una sola cámara.
            return {'llave': self.saved['token'], 'puerto': Studio.PORT, 'ruta': 'live/' + self.saved['token'] + '-cam',
                    'entradas': [], 'salida': 'averia', 'bufer': True}
        old = self.saved['token'] + '-cam'   # la llave para una app anterior, que solo maneja una cámara
        mine = next((e for e in self.state['entradas'] if e['k'] == old), {})
        names = self.saved['lista']
        return {**self.state, 'llave': self.saved['token'], 'puerto': Studio.PORT, 'ruta': 'live/' + old,
                **{k: mine.get(k, 0) for k in ('kbps', 'ancho', 'alto', 'fps')},
                'entradas': [{**e, 'n': names.get(e['k'], {}).get('n')} for e in self.state['entradas']]}

    HEARTBEAT = 8  # el hijo habla cada segundo, incluso sin cámaras

    async def run(self):
        fails = 0
        while True:
            began, p = time.monotonic(), None
            try:
                p = await asyncio.create_subprocess_exec(sys.executable, '-I', '-B', os.path.abspath(__file__), 'video',
                                                         stdin=subprocess.PIPE, stdout=subprocess.PIPE)
                self.input = p.stdin
                self.tell(self.setup())
                while True:
                    line = await asyncio.wait_for(p.stdout.readline(), self.HEARTBEAT)
                    if not line:
                        break
                    self.hear(json.loads(line))
                    self.broken = False
            except asyncio.TimeoutError:
                log('Video: el receptor dejó de responder, reiniciando')
            except (OSError, ValueError, KeyError) as e:
                log('Video: %s' % e)
            finally:
                self.input = self.state = None
                if p:
                    if p.returncode is None:
                        try:
                            p.kill()
                        except ProcessLookupError:
                            pass
                    await p.wait()
            fails = 1 if time.monotonic() - began > 60 else fails + 1
            self.broken = True
            self.told()
            log('El proceso de video se cerró. Se vuelve a abrir.')
            await asyncio.sleep(1 if fails < 4 else 15)


async def watch(server, cameras):
    loop, wrong = asyncio.get_running_loop(), None
    while True:
        try:
            # Con la entrada propia ya no hace falta preguntarle al servidor de BELABOX cuánto le llega.
            server.cameras = await loop.run_in_executor(None, cameras.read, time.monotonic(), server.video is None)
            wrong = None
        except (OSError, ValueError, subprocess.SubprocessError, xml.etree.ElementTree.ParseError) as e:
            server.cameras = {'redes': cameras.nets} if server.video and server.video.state else None   # sin datos, la app se guía solo por el Bluetooth
            if wrong != type(e):
                wrong = type(e)
                log('Cámaras: %s' % type(e).__name__)
        await asyncio.sleep(1.5 if any(p.wants for p in server.phones.values()) else 5)


# ---------- Kick Feed ----------

def post(url, message, auth=None, timeout=5):
    """(código, respuesta). Código 0 si no hubo conexión."""
    head = {'Content-Type': 'application/json', 'User-Agent': 'tq-link/' + VERSION}
    if auth:
        head['Authorization'] = 'Bearer ' + b64(auth.encode())
    try:
        with urllib.request.urlopen(urllib.request.Request(url, json.dumps(message).encode(), head), timeout=timeout) as r:
            return r.status, json.loads(r.read(65536) or b'null')
    except urllib.error.HTTPError as e:
        e.close()
        return e.code, None
    except (OSError, ValueError):
        return 0, None


def summary(report, nets=(), live=False):
    """Lo mismo que el reporte, con nombres cortos: es lo que sale a internet."""
    return {'v': report['version'], 'live': report['transmitiendo'] or live, 'r': list(nets), 'p': [
        {'n': t['nombre'], 'on': t['conectado'], 's': t['sumando'], 'm': t['mbps'], 'd': t['datos'] // 1000000,
         'b': t['bateria'], 't': t['temperatura'], 'op': t['compania'], 'sg': t['senal'], 'ty': t['tipo']}
        for t in report['telefonos'][-8:]]}


class KickFeed:
    """Manda el estado de las redes a Kick Feed. Su token solo sirve para eso."""
    def __init__(self, file, send=post):
        self.file, self.post = file, send
        self.stamp = self.key = self.token = self.channel = None
        self.expires = self.last = self.wait = float('-inf')
        self.shape, self.fails = None, 0

    def load(self):
        try:
            stamp = os.stat(self.file).st_mtime_ns
        except OSError:
            stamp = None
        if stamp != self.stamp:
            self.stamp, self.token, self.shape, self.fails, self.wait = stamp, None, None, 0, float('-inf')
            self.key = None
            if stamp is not None:
                with open(self.file, encoding='utf-8') as f:
                    self.key = f.read().strip() or None
        return self.key

    @staticmethod
    def pace(message):
        """Segundos entre avisos: pocos mientras transmites, casi ninguno si no hay nada conectado."""
        return 5 if message['live'] else 60 if message['r'] or any(p['on'] for p in message['p']) else 1800

    def step(self, message, now):
        """Un intento. Corre fuera del hilo que mueve el video."""
        if not self.load() or now < self.wait:
            return
        shape = [message['live']] + [(p['n'], p['on'], p['s']) for p in message['p']] + [(r['n'], r['u']) for r in message['r']]
        if now - self.last < (3 if shape != self.shape else self.pace(message)):
            return
        if not self.token or now > self.expires:
            code, r = self.post(KICKFEED, {'bx': self.key, 'a': 'rt', 'v': VERSION})
            if code == 403:
                log('Kick Feed no reconoce este token. Cópialo de nuevo.')
                self.key = None   # no se insiste hasta que lo cambien
                return
            if code != 200 or not r:
                return self.fail(now)
            self.token, self.channel = r['token'], r['c']
            self.expires = now + max(60, (r['exp'] - r['now']) / 1000 - 120)
        for host in ABLY:
            code, _ = self.post('%s/channels/%s/messages' % (host, self.channel), {'name': 'st', 'data': json.dumps(message, ensure_ascii=False)}, self.token)
            if 200 <= code < 300:
                self.last, self.shape, self.fails = now, shape, 0
                return
            if code in (401, 403):
                self.token = None
            if 400 <= code < 500:
                break
        self.fail(now)

    def fail(self, now):
        self.fails += 1
        self.wait = now + min(120, 3 * 2 ** min(self.fails, 6))


async def tell(server, feed):
    loop, nets = asyncio.get_running_loop(), Nets()

    def beat(report, carried, now):
        if not feed.load():
            return
        try:
            nets.read(now, carried)
        except (OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError) as e:
            nets.next = now + 15
            log('Redes: %s' % type(e).__name__)
        feed.step(summary(report, nets.list, nets.live), now)
    while True:
        try:
            await loop.run_in_executor(None, beat, server.report(), server.carried(), time.monotonic())
        except (OSError, KeyError, TypeError, ValueError) as e:
            log('Kick Feed: %s' % type(e).__name__)
            feed.fail(time.monotonic())
        await asyncio.sleep(1)


def link(token, folder, send=post):
    """tq-link kickfeed <token>"""
    file = os.path.join(folder, 'kickfeed')
    if token == 'quitar':
        if os.path.exists(file):
            os.remove(file)
        print('Kick Feed ya no recibe los datos de tu BELABOX.')
        return 0
    if not re.fullmatch('[A-Za-z0-9_-]{20,64}', token or ''):
        print('Copia el comando completo desde Kick Feed.')
        return 1
    code, _ = send(KICKFEED, {'bx': token, 'a': 'rt', 'v': VERSION}, timeout=15)
    if code == 403:
        print('Kick Feed no reconoce ese token. Cópialo otra vez.')
        return 1
    owner = os.stat(folder)
    temp = file + '.tmp'
    with open(os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), 'w', encoding='utf-8') as f:
        f.write(token)
    if hasattr(os, 'chown'):
        os.chown(temp, owner.st_uid, owner.st_gid)   # el servicio no corre como root
    os.replace(temp, file)
    print('Listo: Kick Feed ya puede ver tus redes.' if code == 200 else 'Guardado. Se conectará cuando haya internet.')
    return 0


async def main(a):
    server = Server(os.environ.get('STATE_DIRECTORY', DATA), a.auto * 60,
                    status=os.path.join(os.environ.get('RUNTIME_DIRECTORY', '/run/tq-link'), 'estado.json'))
    stop = asyncio.Event()
    import signal
    for s in (signal.SIGTERM, signal.SIGINT):
        asyncio.get_running_loop().add_signal_handler(s, stop.set)
    listener = await asyncio.start_server(server.serve, '0.0.0.0', a.puerto, limit=16384)
    log('TQ Link %s en el puerto %d' % (VERSION, a.puerto))
    clock = asyncio.ensure_future(server.clock())
    clock.add_done_callback(lambda _: stop.set())
    server.video = Video(server.folder)
    server.video.told = server.tell_cameras
    video = asyncio.ensure_future(server.video.run())
    cameras = asyncio.ensure_future(watch(server, Cameras()))
    feed = asyncio.ensure_future(tell(server, KickFeed(os.path.join(server.folder, 'kickfeed'))))
    try:
        await stop.wait()
    finally:
        listener.close()
        server.close()
        if clock.done():
            clock.result()
        clock.cancel()
        feed.cancel()
        cameras.cancel()
        video.cancel()


if __name__ == '__main__':
    p = argparse.ArgumentParser(description='TQ Link para BELABOX')
    p.add_argument('orden', nargs='?', choices=['kickfeed', 'video'], help='kickfeed <token>: ver tus redes en Kick Feed; kickfeed quitar: dejar de mandarlos; video: lo usa el propio servicio')
    p.add_argument('token', nargs='?')
    p.add_argument('--puerto', type=int, default=PORT)
    p.add_argument('--auto', type=float, default=10, help='minutos en que acepta teléfonos nuevos; -1 siempre, 0 nunca')
    p.add_argument('--version', action='version', version=VERSION)
    args = p.parse_args()
    if args.orden == 'video':
        sys.exit(asyncio.run(studio()))
    if args.orden:
        try:
            sys.exit(link(args.token, DATA))
        except PermissionError:
            sys.exit('Falta sudo. Usa: sudo tq-link kickfeed <token>')
        except FileNotFoundError:
            sys.exit('TQ Link no está instalado como servicio.')
    asyncio.run(main(args))
FIN_DEL_PROGRAMA
cat > "$tmp/unit" <<'FIN_DEL_SERVICIO'
[Unit]
Description=TQ Link
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
ExecStartPre=-+/sbin/modprobe tun
ExecStart=/usr/bin/python3 -I -B /usr/local/bin/tq-link --auto 10
Restart=always
RestartSec=3
# Un usuario propio con un solo permiso: crear redes y sus rutas.
DynamicUser=yes
StateDirectory=tq-link
StateDirectoryMode=0700
RuntimeDirectory=tq-link
AmbientCapabilities=CAP_NET_ADMIN
CapabilityBoundingSet=CAP_NET_ADMIN
DevicePolicy=closed
DeviceAllow=/dev/net/tun rw
ProtectHome=yes
MemoryMax=256M
Nice=-5

[Install]
WantedBy=multi-user.target
FIN_DEL_SERVICIO
cat > "$tmp/mdns" <<'FIN_DEL_ANUNCIO'
<?xml version="1.0" standalone='no'?>
<!DOCTYPE service-group SYSTEM "avahi-service.dtd">
<service-group>
  <name replace-wildcards="yes">TQ Link %h</name>
  <service>
    <type>_tqlink._tcp</type>
    <port>7778</port>
  </service>
</service-group>
FIN_DEL_ANUNCIO
python3 -I -B "$tmp/bin" --version > /dev/null

# No pisar una versión más reciente con un instalador guardado en el teléfono.
if [ -f "$bin" ]; then
  python3 -I -B -c '
import re, sys
def version(path):
    with open(path, encoding="utf-8") as f:
        for line in f:
            if line.startswith("VERSION = "):
                return tuple(map(int, re.findall(r"[0-9]+", line)))
    return ()
if version(sys.argv[1]) > version(sys.argv[2]):
    sys.exit("Ya tienes una versión más reciente. No se cambió nada.")
' "$bin" "$tmp/bin"
fi
install -m 755 "$tmp/bin" "$bin"
install -m 644 "$tmp/unit" "$unit"
install -D -m 644 "$tmp/mdns" "$mdns"
systemctl daemon-reload
systemctl enable tq-link 2>/dev/null
systemctl restart tq-link
sleep 4
if systemctl is-active --quiet tq-link; then
  # Un puerto ocupado por otro programa también acepta conexiones TCP.
  # El hijo informa al servicio únicamente después de abrir su propio receptor.
  video_listo() {
    pid=$(systemctl show -p MainPID --value tq-link) || return 1
    python3 -I -B -c '
import json, os, socket, sys, time
path = "/run/tq-link/estado.json"
with open(path) as file:
    state = json.load(file)
if (state.get("pid") != int(sys.argv[1]) or state.get("entradaVideo") != 1937
        or time.time() - os.stat(path).st_mtime > 4):
    sys.exit(1)
socket.create_connection(("127.0.0.1", 1937), 2).close()
' "$pid" 2>/dev/null
  }
  n=0
  until video_listo; do
    if [ "$n" -ge 8 ]; then
      echo "OJO: TQ Link no confirmó la entrada de varias cámaras en el puerto 1937."
      journalctl -u tq-link -n 15 --no-pager -o cat
      exit 1
    fi
    n=$((n + 1))
    sleep 1
  done
  echo "TQ Link $("$bin" --version) está listo. Ya recibe varias cámaras a la vez."
  echo "En los próximos 10 minutos abre TQ Link en tu teléfono y toca Buscar mi BELABOX."
else
  echo "TQ Link no arrancó. Esto dice:"
  journalctl -u tq-link -n 15 --no-pager -o cat
  exit 1
fi
