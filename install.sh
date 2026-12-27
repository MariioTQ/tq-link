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
import threading
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree

VERSION = '1.4.0'
PORT = 7778
NET, TABLE, LIMIT = '10.203.78.', 7790, 8
TUNSETIFF, IFF_TUN, IFF_NO_PI = 0x400454CA, 1, 0x1000
# Registro de srtla. Solo eso enseña el destino: por estas direcciones también pasan los sondeos de BELABOX.
REGISTER = (b'\x92\x00', b'\x92\x01')
# Un corte breve del WiFi no quita la red: BELABOX no tiene que volver a armar la suma.
GRACE = 15
KICKFEED = 'https://kick-feed-mariotq.vercel.app/api/tql'
ABLY = ('https://rest.ably.io', 'https://main.realtime.ably.net')
LISTEN = ('https://realtime.ably.io', 'https://main.realtime.ably.net')
PAIRING = 600
DATA = '/var/lib/tq-link'
# Grupo 14 (RFC 3526). El acuerdo de clave usa Diffie-Hellman, así que la clave nunca viaja por el WiFi.
PRIME = int('FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD'
            'EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED'
            'EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F'
            '83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B'
            'E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510'
            '15728E5A8AACAA68FFFFFFFFFFFFFFFF', 16)


def log(*text):
    print(*text, flush=True)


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
        self.save()

    def forget(self, id):
        if self.phones.pop(id, None):
            self.save()

    def save(self):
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


def tag(id):
    """Con qué se nombra un teléfono fuera de la Box: no sirve para hacerse pasar por él."""
    return hashlib.sha256(('tq-link|' + id).encode()).hexdigest()[:10]


def line(text, size):
    return re.sub(r'[\x00-\x1f<>]', ' ', text).strip()[:size] if isinstance(text, str) else ''


def cams(found):
    """Las DJI que cuenta un teléfono. None = su app todavía no las cuenta."""
    if not isinstance(found, list):
        return None
    out = []
    for c in found[:6]:
        if isinstance(c, dict) and re.fullmatch('[a-f0-9]{4,20}', str(c.get('i'))):
            b = c.get('b')
            out.append({'i': c['i'], 'n': line(c.get('n'), 30) or 'Cámara DJI', 'on': c.get('on') is True, 's': line(c.get('s'), 40),
                        'l': c['l'] if c.get('l') in ('ok', 'voy', 'ojo', 'mal') else '', 'b': b if type(b) is int and 0 <= b <= 100 else None})
    return out


class Phone:
    def __init__(self, server, ws, own, peer, id, name, control):
        self.server, self.ws, self.own, self.peer = server, ws, own, peer
        self.id, self.name, self.control = id, name, control
        self.seq, self.asked, self.info = 0, {}, {}
        self.waiting = {}   # lo que se pidió desde Kick Feed y espera respuesta: número → futuro
        self.goal = self.tunnel = None
        self.next = self.status = self.cameras = float('-inf')
        self.wants = False   # tiene una cámara DJI prendida y necesita saber si llega su video

    def send(self, message):
        self.ws.send(self.control.wrap(message))

    def ask(self, op, data):
        self.seq += 1
        self.asked = {k: v for k, v in self.asked.items() if v != op}
        self.asked[self.seq] = op
        self.send({'request': {'id': self.seq, 'data': {op: data}}})
        return self.seq

    async def request(self, op, data, seconds=5):
        """Pide algo y espera la respuesta. None si no contestó o si su app todavía no conoce esa orden."""
        future = asyncio.get_running_loop().create_future()
        seq = self.ask(op, data)
        self.waiting[seq] = future
        try:
            return await asyncio.wait_for(future, seconds)
        finally:
            self.waiting.pop(seq, None)

    def stop(self):
        if self.goal:
            self.send({'stopTunnel': {}})
        self.goal = self.tunnel = None
        self.asked = {k: v for k, v in self.asked.items() if v != 'startTunnel'}
        self.next = float('-inf')

    def update(self, path):
        now = time.monotonic()
        if now - self.status >= (2 if self.server.watched() else 15):
            self.status = now
            self.ask('status', {})
        if self.server.cameras and now - self.cameras >= (1.5 if self.wants else 15):
            self.cameras = now
            self.ask('cameras', self.server.cameras)
        if not path:
            return   # apagado desde Kick Feed: sigue conectado, pero no suma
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

    def answer(self, message, path):
        r = message.get('response') or {}
        op = self.asked.pop(r.get('id'), None)
        data = (r.get('data') or {}).get(op) if 'ok' in (r.get('result') or {}) else None
        future = self.waiting.get(r.get('id'))
        if future and not future.done():
            future.set_result(data)
        if op == 'status' and isinstance(data, dict):
            self.info = data
            if self.id in self.server.seen:
                self.server.seen[self.id]['info'] = data
        elif op == 'cameras':
            # Una app anterior no conoce esta orden y no contesta nada: se queda en False.
            self.wants = isinstance(data, dict) and data.get('on') is True
        elif op == 'startTunnel' and self.goal and path and isinstance(data, dict):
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
        self.off = set()   # los que apagaste desde Kick Feed. Al reiniciar la Box vuelven a sumar todos
        self.eyes = float('-inf')   # hasta cuándo está abierto el panel de Kick Feed
        self.cameras = None   # lo que se le cuenta a la app para prender las DJI (ver Cameras)
        self.until = float('inf') if window < 0 else time.monotonic() + window
        self.name = socket.gethostname()[:30]

    def auto(self):
        return time.monotonic() < self.until

    def watched(self):
        return time.monotonic() < self.eyes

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
                if phone.id in self.paths:
                    self.paths[phone.id].drop()
                self.gone[phone.id] = time.monotonic()
                log('%s se desconectó' % phone.name)

    async def enter(self, ws, writer):
        await ws.open()
        challenge, salt = b64(secrets.token_bytes(40)), b64(secrets.token_bytes(32))
        hello = {'apiVersion': '1.0', 'authentication': {'challenge': challenge, 'salt': salt}}
        secret, key, pending = secrets.randbits(256) | 1 << 255, None, None
        hello['tqAuto'] = {'nombre': self.name, 'abierto': self.auto()}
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
        phone = Phone(self, ws, own, peer, id, name, control)
        old = self.phones.get(id)
        if id not in self.off:
            self.plug(id, name)
            self.paths[id].drop()
        self.gone.pop(id, None)
        self.phones[id] = phone
        phone.info = self.seen.get(id, {}).get('info', {})
        self.seen[id] = {'nombre': name, 'info': phone.info, 'datos': self.seen.get(id, {}).get('datos', 0)}
        if old:
            old.ws.writer.close()
        phone.send({'identified': {'result': {'ok': {}}}})
        log('%s conectado %s' % (name, 'como ' + self.paths[id].tun.dev if id in self.paths else 'sin sumar: lo apagaste desde Kick Feed'))
        return phone

    def plug(self, id, name):
        """Le crea su red a un teléfono, si no la tiene."""
        if id in self.paths:
            return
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

    def unplug(self, id):
        path = self.paths.pop(id, None)
        if path:
            self.seen[id]['datos'] += path.up + path.down
            path.close()

    # ---- Lo que se pide desde Kick Feed. Regresa (bien, texto) ----

    async def order(self, d):
        now, c, on = time.monotonic(), d.get('c'), d.get('on')
        if c == 'mon':
            s = d.get('s')
            self.eyes = now + max(0, min(180, s)) if isinstance(s, (int, float)) else now
            return True, ''
        if c == 'vin' and isinstance(on, bool):
            self.until = now + PAIRING if on else now
            log('Kick Feed %s los teléfonos nuevos' % ('deja entrar a' if on else 'ya no deja entrar a'))
            return True, 'Abre TQ Link en el teléfono y toca Buscar mi BELABOX' if on else 'Ya no entran teléfonos nuevos'
        id = next((x for x in self.seen if tag(x) == d.get('p')), None)
        if not id:
            return False, 'Ese teléfono ya no está en tu BELABOX'
        name, phone = self.seen[id]['nombre'], self.phones.get(id)
        if c == 'tel' and isinstance(on, bool):
            if on:
                self.off.discard(id)
                if phone:
                    try:
                        self.plug(id, name)
                    except ValueError as e:
                        self.off.add(id)
                        return False, 'No pude prender %s: %s' % (name, e)
            else:
                self.off.add(id)
                if phone:
                    phone.stop()
                self.unplug(id)
            log('Kick Feed %s %s' % ('prendió' if on else 'apagó', name))
            return True, '%s ya puede sumar' % name if on else '%s ya no suma' % name
        if c == 'olv':
            self.unplug(id)
            self.book.forget(id)
            self.off.discard(id)
            for d in (self.phones, self.gone, self.seen):
                d.pop(id, None)
            if phone:
                phone.ws.writer.close()
            log('Kick Feed olvidó %s' % name)
            return True, 'Tu BELABOX olvidó %s' % name
        if c == 'cam' and isinstance(on, bool):
            if not phone:
                return False, '%s está desconectado: él prende la cámara' % name
            try:
                r = await phone.request('camera', {'i': str(d.get('i') or '')[:20], 'on': on})
            except asyncio.TimeoutError:
                return False, '%s no contestó' % name
            phone.status = float('-inf')   # que cuente luego luego cómo quedó
            if not isinstance(r, dict):
                return False, 'Actualiza TQ Link en %s para prender sus cámaras desde aquí' % name
            return r.get('ok') is True, line(r.get('t'), 120) or ('Listo' if r.get('ok') is True else 'No se pudo')
        return False, 'Tu BELABOX no conoce esa orden: actualiza TQ Link'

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
        for path in self.paths.values():
            path.measure()
        for id in [k for k, t in self.gone.items() if now - t > GRACE]:
            del self.gone[id]
            self.unplug(id)

    def report(self):
        """Para otros programas de la Box, como el puente con Kick Feed. Sin claves ni direcciones."""
        now, phones = time.monotonic(), []
        for id, seen in self.seen.items():
            path, info = self.paths.get(id), seen['info']
            phones.append({'id': tag(id), 'apagado': id in self.off, 'camaras': cams(info.get('tqCams')), 'red': path.tun.dev if path else None, 'nombre': seen['nombre'], 'conectado': id in self.phones,
                           'sumando': bool(path and path.phone and path.dest() and now - path.heard < 5),
                           'mbps': round(path.rate * 8 / 1e6, 1) if path else 0,
                           'datos': seen['datos'] + (path.up + path.down if path else 0),
                           'bateria': info.get('batteryPercentage'), 'temperatura': info.get('tempDeci'),
                           'compania': str(info.get('tqOp') or '')[:20] or None, 'senal': info.get('tqSg'), 'tipo': info.get('tqGen')})
        return {'version': VERSION, 'auto': self.auto(), 'telefonos': phones, 'viendo': self.watched(),
                'vincular': round(min(86400, max(0, self.until - now))),
                'video': {k: self.cameras.get(k, 0) for k in ('kbps', 'alto', 'fps')} if self.cameras else None,
                'transmitiendo': any(p.dest() for p in self.paths.values())}

    def carried(self):
        """Lo que se manda a los teléfonos por cada dirección de la Box: {dirección: bytes por segundo}."""
        out = {}
        for id, phone in self.phones.items():
            if id in self.paths:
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

    def read(self, now):
        if now >= self.next:
            self.next = now + 15
            self.nets = self.wifis()
        return {'redes': self.nets, 'puerto': self.PORT, 'ruta': '%s/%s' % (self.APP, self.NAME), **self.video(now)}


async def watch(server, cameras):
    loop, wrong = asyncio.get_running_loop(), None
    while True:
        try:
            server.cameras = await loop.run_in_executor(None, cameras.read, time.monotonic())
            wrong = None
        except (OSError, ValueError, subprocess.SubprocessError, xml.etree.ElementTree.ParseError) as e:
            server.cameras = None   # sin datos, la app se guía solo por el Bluetooth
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
    video = report.get('video')
    return {'v': report['version'], 'ct': 1, 'live': report['transmitiendo'] or live, 'r': list(nets), 'vin': report.get('vincular', 0),
            'vi': {'k': video['kbps'], 'h': video['alto'], 'f': video['fps']} if video else None, 'p': [
        {'i': t.get('id'), 'off': t.get('apagado', False), 'cams': t.get('camaras'), 'n': t['nombre'], 'on': t['conectado'], 's': t['sumando'], 'm': t['mbps'], 'd': t['datos'] // 1000000,
         'b': t['bateria'], 't': t['temperatura'], 'op': t['compania'], 'sg': t['senal'], 'ty': t['tipo']}
        for t in report['telefonos'][-8:]]}


class KickFeed:
    """Manda el estado de las redes a Kick Feed y recibe lo que pides ahí. Su token solo sirve para eso."""
    def __init__(self, file, send=post):
        self.file, self.post = file, send
        self.stamp = self.key = self.token = self.channel = None
        self.expires = self.last = self.wait = float('-inf')
        self.shape, self.fails = None, 0
        self.orders, self.ahead, self.hurry = None, 0, False
        self.lock = threading.RLock()   # lo usan dos hilos: el que cuenta y el que escucha

    def load(self):
        with self.lock:
            return self.read()

    def read(self):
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

    def step(self, message, now, watched=False):
        """Un intento. Corre fuera del hilo que mueve el video. Con el panel de Kick Feed abierto se cuenta cada 2 s."""
        with self.lock:
            if not self.load() or now < self.wait:
                return
            shape = [message['live'], message.get('vin', 0) > 0] + [(r['n'], r['u']) for r in message['r']] + [
                (p['n'], p['on'], p['s'], p.get('off'), [(c['i'], c['on'], c['s']) for c in p.get('cams') or []]) for p in message['p']]
            if not self.hurry and now - self.last < min(2 if watched else 1800, 3 if shape != self.shape else self.pace(message)):
                return
            if not self.permit(now):
                return
            if self.publish('st', message):
                self.last, self.shape, self.fails, self.hurry = now, shape, 0, False
            else:
                self.fail(now)

    def permit(self, now):
        """Con el token de la Box se pide un permiso de 1 h para contar cómo va y para oír las órdenes."""
        with self.lock:
            if self.token and now <= self.expires:
                return True
            if not self.load() or now < self.wait:
                return False
            code, r = self.post(KICKFEED, {'bx': self.key, 'a': 'rt', 'v': VERSION})
            if code == 403:
                log('Kick Feed no reconoce este token. Cópialo de nuevo.')
                self.key = None   # no se insiste hasta que lo cambien
                return False
            if code != 200 or not r:
                self.fail(now)
                return False
            self.token, self.channel, self.orders = r['token'], r['c'], r.get('o')
            self.expires = now + max(60, (r['exp'] - r['now']) / 1000 - 120)
            self.ahead = r['now'] / 1000 - now   # la hora de Kick Feed: el reloj de la Box puede estar mal
            return True

    def publish(self, name, message):
        with self.lock:
            for host in ABLY:
                code, _ = self.post('%s/channels/%s/messages' % (host, self.channel), {'name': name, 'data': json.dumps(message, ensure_ascii=False)}, self.token)
                if 200 <= code < 300:
                    return True
                if code in (401, 403):
                    self.token = None
                if 400 <= code < 500:
                    break
            return False

    def fail(self, now):
        self.fails += 1
        self.wait = now + min(120, 3 * 2 ** min(self.fails, 6))


def stream(url):
    """Renglones que llegan por una conexión que se queda abierta. Ably dice «sigo aquí» cada 15 s."""
    request = urllib.request.Request(url, headers={'Accept': 'text/event-stream', 'User-Agent': 'tq-link/' + VERSION})
    with urllib.request.urlopen(request, timeout=35) as r:
        for text in r:
            yield text.decode('utf-8', 'replace').rstrip('\r\n')


class Orders:
    """Lo que pides en Kick Feed → TQ Link. Solo tu servidor de Kick Feed puede publicar en ese canal, con tu clave.
    Corre en su propio hilo: [act] hace la orden en el hilo del video y regresa (bien, texto)."""
    FRESH = 60

    def __init__(self, feed, act, stream=stream):
        self.feed, self.act, self.stream = feed, act, stream
        self.done, self.fails, self.host = {}, 0, 0

    def run(self):
        while True:
            time.sleep(self.turn())

    def turn(self):
        """Una conexión completa. Regresa cuántos segundos esperar para la siguiente."""
        try:
            if not self.feed.load():
                return 5
            if not self.feed.permit(time.monotonic()):
                return 10
            if not self.feed.orders:
                return 300   # tu servidor todavía no manda órdenes
            if self.listen():
                self.fails = 0
                return 1
        except urllib.error.HTTPError as e:
            e.close()
            if e.code in (401, 403):
                with self.feed.lock:
                    self.feed.token = None
        except Exception as e:   # nada de aquí puede tumbar la transmisión
            if not isinstance(e, (OSError, ValueError)):
                log('Órdenes: %s' % type(e).__name__)
        self.fails += 1
        self.host += 1
        return min(60, 2 ** min(self.fails, 6))

    def listen(self):
        token = self.feed.token
        url = '%s/sse?v=1.2&heartbeats=true&channels=%s&accessToken=%s' % (
            LISTEN[self.host % len(LISTEN)], urllib.parse.quote(self.feed.orders, safe=''), urllib.parse.quote(token, safe=''))
        kind, data, heard = '', [], False
        for text in self.stream(url):
            heard = True
            # Quitaste Kick Feed, cambiaste el token o el permiso está por vencer: se deja de obedecer.
            if not self.feed.load() or self.feed.token != token or time.monotonic() > self.feed.expires:
                return True
            if text.startswith('event:'):
                kind = text[6:].strip()
            elif text.startswith('data:'):
                data.append(text[5:].strip())
            elif not text:
                if kind == 'error':
                    with self.feed.lock:
                        self.feed.token = None
                    return False
                if data:
                    self.receive('\n'.join(data))
                kind, data = '', []
        return heard

    def receive(self, text):
        try:
            message = json.loads(text)
            d = message['data']
            d = json.loads(d) if isinstance(d, str) else d
            if message.get('name') != 'cmd' or not re.fullmatch('[a-f0-9]{12}', d['id']) or \
                    abs(d['at'] / 1000 - self.feed.ahead - time.monotonic()) > self.FRESH:
                return
        except (ValueError, KeyError, TypeError):
            return
        id = d['id']
        if id not in self.done:
            self.done[id] = self.act(d)
            for old in list(self.done)[:-40]:
                del self.done[old]
        # Kick Feed repite la orden si no le llegó la respuesta: no se hace dos veces, solo se le contesta otra vez.
        ok, answer = self.done[id]
        if d.get('c') != 'mon':
            self.feed.publish('ack', {'id': id, 'ok': ok, 't': answer})
        self.feed.hurry = True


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
        feed.step(summary(report, nets.list, nets.live), now, report['viendo'])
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
    cameras = asyncio.ensure_future(watch(server, Cameras()))
    kickfeed, loop = KickFeed(os.path.join(server.folder, 'kickfeed')), asyncio.get_running_loop()
    feed = asyncio.ensure_future(tell(server, kickfeed))
    orders = Orders(kickfeed, lambda d: asyncio.run_coroutine_threadsafe(server.order(d), loop).result(10))
    threading.Thread(target=orders.run, daemon=True).start()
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


if __name__ == '__main__':
    p = argparse.ArgumentParser(description='TQ Link para BELABOX')
    p.add_argument('orden', nargs='?', choices=['kickfeed'], help='kickfeed <token>: ver tus redes en Kick Feed; kickfeed quitar: dejar de mandarlos')
    p.add_argument('token', nargs='?')
    p.add_argument('--puerto', type=int, default=PORT)
    p.add_argument('--auto', type=float, default=10, help='minutos en que acepta teléfonos nuevos; -1 siempre, 0 nunca')
    p.add_argument('--version', action='version', version=VERSION)
    args = p.parse_args()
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
MemoryMax=128M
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

install -m 755 "$tmp/bin" "$bin"
install -m 644 "$tmp/unit" "$unit"
install -D -m 644 "$tmp/mdns" "$mdns"
systemctl daemon-reload
systemctl enable tq-link 2>/dev/null
systemctl restart tq-link
sleep 4
if systemctl is-active --quiet tq-link; then
  echo "TQ Link $("$bin" --version) está listo."
  echo "En los próximos 10 minutos abre TQ Link en tu teléfono y toca Buscar mi BELABOX."
else
  echo "TQ Link no arrancó. Esto dice:"
  journalctl -u tq-link -n 15 --no-pager -o cat
  exit 1
fi
