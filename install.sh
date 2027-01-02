#!/bin/sh
# Instala TQ Link en BELABOX. Todo va dentro de este archivo: no descarga nada.
#   sudo sh install.sh          instala o actualiza
#   sudo sh install.sh virtual  prueba la salida directa en memoria
#   sudo sh install.sh v4l2     requiere la cámara virtual TQ Link en video42
#   sudo sh install.sh normal   deja la salida RTMP habitual
#   sudo sh install.sh regresar   vuelve a la versión que tenías antes de esta, con tus mismos ajustes
#   sudo sh install.sh quitar   lo retira y deja BELABOX como estaba
set -eu
bin=/usr/local/bin/tq-link
unit=/etc/systemd/system/tq-link.service
mdns=/etc/avahi/services/tq-link.service
inset=/etc/systemd/system/tq-recuadro.service
door=/etc/systemd/system/tq-recuadro.socket
saved=/usr/local/lib/tq-link   # la versión anterior completa, para poder regresar sin internet
mainconf=$unit.d/70-tq-virtual.conf
mixconf=$inset.d/70-tq-virtual.conf
cable=/etc/systemd/system/tq-cable@.service   # cámaras por USB o HDMI
plug=/etc/systemd/system/tq-cable.socket
shop=/etc/systemd/system/tq-actualizar@.service   # actualizar con un botón
bell=/etc/systemd/system/tq-actualizar.socket
keeper=/etc/systemd/system/tq-salida.service   # solo con la salida directa
profiles=/usr/share/belacoder/pipelines/custom
profile="$profiles/TQ Link directo 1080p30"
mode=
me=$([ -f "$0" ] && echo "$0" || echo install.sh)

[ "$(id -u)" = 0 ] || { echo "Falta sudo. Usa: sudo sh install.sh"; exit 1; }

retirar_perfil() {
  if [ -f "$keeper" ]; then
    systemctl disable --now tq-salida.service 2>/dev/null || true
    rm -f "$keeper"
    rm -rf /var/cache/tq-salida
  fi
  for item in "$mainconf" "$mixconf"; do
    if [ -f "$item" ] && grep -qx '# TQ Link virtual' "$item"; then rm -f "$item"; fi
  done
  if [ -f "$profile" ] && grep -qF 'socket-path=/run/tq-programa/audio ' "$profile"; then rm -f "$profile"; fi
}
[ $# -le 1 ] || { echo "Usa una sola opción."; exit 1; }
if [ -f "$mixconf" ] || [ -f "$mainconf" ] || [ "${1:-}" = virtual ] || [ "${1:-}" = v4l2 ]; then
  if pgrep -x belacoder >/dev/null 2>&1; then
    echo "Detén el directo en BELABOX antes de cambiar la salida."
    exit 1
  fi
fi
# Instalar reinicia la entrada de tus cámaras unos segundos. Si TQ Link ya no anda no hay nada que cortar: ahí sí se puede.
if [ "${1:-}" != quitar ] && [ -f "$bin" ] && pgrep -x belacoder >/dev/null 2>&1 && systemctl is-active --quiet tq-link; then
  echo "Estás transmitiendo y esto cortaría tus cámaras unos segundos. Detén el directo en BELABOX y vuelve a intentarlo."
  exit 1
fi
if [ "${1:-}" = quitar ]; then
  systemctl disable --now tq-link 2>/dev/null || true
  systemctl disable --now tq-recuadro.socket 2>/dev/null || true
  systemctl stop tq-recuadro.service 2>/dev/null || true
  systemctl disable --now tq-cable.socket 2>/dev/null || true
  systemctl disable --now tq-actualizar.socket 2>/dev/null || true
  retirar_perfil
  rm -f "$bin" "$unit" "$mdns" "$inset" "$door" "$cable" "$plug" "$shop" "$bell"
  rm -rf /var/lib/private/tq-link /var/lib/tq-link /var/cache/tq-recuadro /run/tq-recuadro /var/cache/tq-cable /run/tq-cable /run/tq-actualizar "$saved"
  systemctl daemon-reload
  echo "TQ Link se quitó."
  exit 0
fi
back=
if [ "${1:-}" = regresar ]; then
  back=1
  for x in bin unit mdns inset door; do
    [ -s "$saved/$x" ] || { echo "No hay una versión anterior guardada. No se cambió nada."; exit 1; }
  done
elif [ "${1:-}" = virtual ]; then
  mode=memoria
elif [ "${1:-}" = v4l2 ]; then
  mode=v4l2
elif [ "${1:-normal}" != normal ]; then
  echo "Opción desconocida: $1"
  exit 1
elif [ $# = 0 ] && [ -f "$mixconf" ]; then
  # Actualizar no cambia lo que ya estaba elegido.
  mode=$(sed -n 's/^Environment=TQ_VIRTUAL=\(memoria\|v4l2\)$/\1/p' "$mixconf" | head -n 1)
  [ -n "$mode" ] || { echo "No reconozco $mixconf. No se cambió nada."; exit 1; }
  echo "Se conserva la salida directa de prueba. Para quitarla: sudo sh $me normal"
fi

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
import array
import asyncio
import base64
import collections
import concurrent.futures
import contextlib
import errno
import faulthandler
import fcntl
import functools
import hashlib
import hmac
import http.client
import itertools
import json
import math
import mmap
import os
import queue
import random
import re
import secrets
import socket
import ssl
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

VERSION = '1.15.2'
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


def log(text, note=None):
    """Al registro de la Box, y a la bitácora que se le cuenta al teléfono. [note]: cómo decirlo ahí, sin el nombre de nadie."""
    print(text, file=sys.stderr, flush=True)
    if log.heard:
        try:
            log.heard(text if note is None else note)
        except (OSError, ValueError):
            pass


log.heard = None


def this_boot():
    """Cambia cada vez que se prende la Belabox."""
    try:
        with open('/proc/sys/kernel/random/boot_id', encoding='ascii') as f:
            return f.read(8)
    except (OSError, ValueError):
        return ''


def recall(file, good):
    """Lo que se guardó en un archivo de ajustes, revisado por [good]. Si se echó a perder (se fue la luz a media escritura, falló la
    tarjeta) se usa su copia. Nunca truena: con ajustes dañados la Belabox también tiene que abrir."""
    for path in (file, file + '.bak'):
        try:
            with open(path, encoding='utf-8') as f:
                found = good(json.load(f))
            if found is None:
                raise ValueError('incompleto')
        except FileNotFoundError:
            continue
        except (OSError, ValueError, TypeError, AttributeError, RecursionError) as e:
            log('No se pudo leer %s: %s' % (os.path.basename(path), type(e).__name__), 'Un archivo de ajustes estaba dañado')
            with contextlib.suppress(OSError):
                os.replace(path, path + '.malo')      # no se tira: a lo mejor se puede rescatar a mano
            continue
        if path != file:
            log('Se usó la copia de %s' % os.path.basename(file), 'Se recuperaron tus ajustes de su copia')
        if not (os.path.exists(file) and os.path.exists(file + '.bak')):
            with contextlib.suppress(OSError):
                store(file, found, sure=True)         # que siempre haya dos
        return found
    return None


def store(file, data, sure=False, **how):
    """Guarda los ajustes y su copia, cada uno completo o como estaba. [sure]: espera a que de verdad queden en la tarjeta."""
    for path in (file, file + '.bak'):
        temp = path + '.tmp'
        try:
            with open(os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), 'w', encoding='utf-8') as f:
                json.dump(data, f, ensure_ascii=False, **how)
                if sure:
                    f.flush()
                    os.fsync(f.fileno())
            os.replace(temp, path)
        except OSError:
            if path == file:
                raise


class Diary:
    """Lo último que pasó en la Box, aunque ningún teléfono estuviera viendo y aunque se haya reiniciado.
    Es lo que se comparte cuando algo falla: sin nombres de teléfonos, direcciones ni llaves."""
    MOST = 150
    BYE = 'TQ Link se cerró'
    HIDE = re.compile(r'(?i)\b(?:rtmps?|https?)://\S+|\b[a-z2-9]{5}-[a-z0-9-]{1,30}\b'
                      r'|\b\d{1,3}(?:\.\d{1,3}){3}\b|\b(?:[0-9a-f]{2}:){5}[0-9a-f]{2}\b')

    @classmethod
    def clean(cls, text):
        return cls.HIDE.sub('…', re.sub(r'[\x00-\x20]+', ' ', str(text))).strip()[:200]

    def __init__(self, folder):
        self.file, self.rows, self.saved, self.lock = os.path.join(folder, 'bitacora.json'), collections.deque(maxlen=self.MOST), 0, threading.Lock()
        self.writer = None
        self.boot = this_boot()
        try:
            with open(self.file, encoding='utf-8') as f:
                rows = json.loads(f.read(512 * 1024))
                if not isinstance(rows, list):
                    raise ValueError
                for n, boot, at, text in rows[-self.MOST:]:
                    if (type(n) is not int or type(at) is not int or not isinstance(boot, str) or not isinstance(text, str)
                            or n <= (self.rows[-1][0] if self.rows else 0) or n >= 2 ** 63 - 1 or not 0 <= at < 2 ** 63):
                        raise ValueError
                    self.rows.append([n, boot[:8], at, self.clean(text)])
        except (OSError, ValueError, TypeError, RecursionError):
            self.rows.clear()
        # Las horas son de esta encendida. De las anteriores solo queda el orden.
        self.saved = self.rows[-1][0] if self.rows else 0
        if self.rows and self.rows[-1][3] != self.BYE:
            self.add('La vez anterior no se despidió: se cerró de golpe o se quedó sin corriente')

    def add(self, text):
        text, now = self.clean(text), int(time.monotonic() * 1000)
        with self.lock:
            last = self.rows[-1] if self.rows else None
            if text and not (last and last[1] == self.boot and last[3] == text and now - last[2] < 10000):
                self.rows.append([last[0] + 1 if last else 1, self.boot, now, text])

    def since(self, n, most=25):
        """Lo que sigue después del renglón [n]: [[número, hace cuántos ms o null si fue en otra encendida, qué pasó]]."""
        now = int(time.monotonic() * 1000)
        with self.lock:
            return [[i, max(0, now - at) if boot == self.boot else None, text] for i, boot, at, text in self.rows if i > n][:most]

    def save(self):
        with self.lock:
            rows = list(self.rows)
        if rows and rows[-1][0] != self.saved:
            temp = self.file + '.tmp'
            try:
                with open(os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), 'w', encoding='utf-8') as f:
                    json.dump(rows, f, ensure_ascii=False)
                os.replace(temp, self.file)
                self.saved = rows[-1][0]
            except (OSError, ValueError):
                pass        # memoria llena o dañada: la bitácora no vale un corte

    def flush(self, finish=False):
        """Solo desde el bucle principal. Una sola escritura en curso, sin esperar a la tarjeta durante el directo."""
        if self.writer and self.writer.is_alive():
            if not finish:
                return
            self.writer.join(1)
            if self.writer.is_alive():
                return
        with self.lock:
            if not self.rows or self.rows[-1][0] == self.saved:
                return
        self.writer = threading.Thread(target=self.save, daemon=True)
        try:
            self.writer.start()
        except RuntimeError:   # sin hilos disponibles, se reintenta en el siguiente turno
            return
        if finish:
            self.writer.join(1)


def beat(text=b'WATCHDOG=1'):
    """Le dice a systemd que este programa sigue vivo. Uno pasmado no se cae solo: sin esto un rato (WatchdogSec), lo vuelve a abrir."""
    path = os.environ.get('NOTIFY_SOCKET', '')
    if path and os.environ.get('WATCHDOG_USEC') and os.environ.get('WATCHDOG_PID', str(os.getpid())) == str(os.getpid()):
        with contextlib.suppress(OSError), socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
            s.setblocking(False)
            s.sendto(text, '\0' + path[1:] if path[0] == '@' else path)


async def pulse(diary):
    turn = 0
    while True:
        beat()
        if turn % 3 == 0:       # la tarjeta de memoria puede tardar: aparte
            diary.flush()
        turn += 1
        await asyncio.sleep(5)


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
    return r.returncode == 0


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
        self.phones = recall(self.file, self.good) or {}

    @staticmethod
    def good(saved):
        """Los que se entienden. Un renglón dañado no se lleva a los demás."""
        phones = {id: {**p, 'nombre': str(p.get('nombre') or 'Teléfono')} for id, p in saved.items() if isinstance(p, dict) and isinstance(p.get('clave'), str) and p['clave']}
        return phones if phones or not saved else None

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
        store(self.file, self.phones, sure=True, indent=2)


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
    def __init__(self, server, ws, own, peer, id, name, control, solo=False):
        self.server, self.ws, self.own, self.peer = server, ws, own, peer
        self.solo = solo   # solo maneja las cámaras: no presta sus datos, así que no tiene red en la Box
        self.id, self.name, self.control = id, name, control
        self.seq, self.asked, self.info = 0, {}, {}
        self.waiting = {}   # lo que se pidió desde Kick Feed y espera respuesta: número → futuro
        self.goal = self.tunnel = None
        self.next = self.status = self.cameras = float('-inf')
        self.told = 0        # hasta qué renglón de la bitácora sabe
        self.controls = False   # ya mandó su lista de cámaras: es una app que maneja varias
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
        if now - self.cameras >= (1.5 if self.wants else 15):
            self.tell_cameras()
        if self.solo or not path:
            return   # sin red: solo maneja las cámaras, o lo apagaste desde Kick Feed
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

    ROOM = 4000     # la app corta la conexión si un informe pasa de 4096 letras

    @staticmethod
    def size(m):
        """Las letras que cuenta la app, con lo que se le pone alrededor."""
        return len(json.dumps(m, ensure_ascii=False, separators=(',', ':')).encode('utf-16-le', 'replace')) // 2 + 60

    def fit(self, m):
        """El informe de tus cámaras tiene que caber siempre. Si son muchas, se va primero lo que menos falta hace."""
        inset = m.get('recuadro') or {}
        if self.size(m) > self.ROOM - 400 and inset.get('intentos'):
            m = {**m, 'recuadro': {**inset, 'intentos': []}}
        if self.size(m) > self.ROOM - 400:
            m = {k: v for k, v in m.items() if k != 'radios'}
        if self.size(m) > self.ROOM - 400 and m.get('entradas'):
            m = {**m, 'entradas': [{k: v for k, v in e.items() if k != 'mic'} for e in m['entradas']]}
        first = [m.get('aire'), m.get('elegida'), inset.get('k'), m.get('voz')]
        while self.size(m) > self.ROOM and m.get('entradas'):
            spare = [i for i, e in enumerate(m['entradas']) if e['k'] not in first] or [len(m['entradas']) - 1]
            m = {**m, 'entradas': [e for i, e in enumerate(m['entradas']) if i != spare[-1]]}
        return m

    def tell_cameras(self):
        m = self.server.about_cameras()
        if m:
            self.cameras, m = time.monotonic(), self.fit(m)
            room, news = self.ROOM - self.size(m) - 13, []
            for row in self.server.diary.since(self.told) if self.server.diary else ():
                room -= self.size(row) - 59
                if room < 0:
                    break           # lo demás va en el siguiente informe
                news.append(row)
            if news:
                m, self.told = {**m, 'sucesos': news}, news[-1][0]
            self.ask('cameras', m)

    def answer(self, message, path):
        if self.server.video and isinstance(message.get('camaras'), dict):
            self.controls = True
            if isinstance(message['camaras'].get('renovar'), dict):
                self.server.update.ask(message['camaras']['renovar'])
                return self.server.update.look()
            return self.server.video.ask(self.id, message['camaras'])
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
                log('%s ya suma sus datos móviles' % self.name, 'Un teléfono ya suma sus datos móviles')


class Server:
    def __init__(self, folder, window=600, tun=Tun, status=None):
        self.book, self.make, self.status, self.folder = Book(folder), tun, status, folder
        self.phones, self.paths, self.gone, self.open = {}, {}, {}, 0
        self.seen = {}   # los de esta encendida, aunque ya no estén: id → {nombre, info, datos}
        self.off = set()   # los que apagaste desde Kick Feed. Al reiniciar la Box vuelven a sumar todos
        self.eyes = float('-inf')   # hasta cuándo está abierto el panel de Kick Feed
        self.cameras = None   # lo que se le cuenta a la app para prender las DJI (ver Cameras)
        self.diary = None     # lo que ha pasado (ver Diary)
        self.upload = None    # hora de lectura y lista de (tipo, Mbps) mientras transmites
        self.video = None     # el proceso que recibe las cámaras (ver Video)
        self.update = Update(self.tell_cameras)   # actualizar con un botón
        self.odd = None
        self.until = float('inf') if window < 0 else time.monotonic() + window
        self.name = socket.gethostname()[:30]

    def auto(self):
        return time.monotonic() < self.until

    def about_cameras(self):
        extra = self.video.message() if self.video else {}
        # Con la entrada propia abierta, no saber a qué WiFi está conectada la Box no impide decir qué cámaras llegan.
        base = {'redes': []} if self.cameras is None and extra else self.cameras
        if base is None or extra is None:
            return None
        info = {**base, **extra, 'version': VERSION, **self.update.about()}
        upload = self.upload     # Kick Feed puede tardar al publicar si se cae internet
        if upload and time.monotonic() - upload[0] < 8 and upload[1]:
            info['subida'] = upload[1]
        return info

    def tell_cameras(self):
        for phone in self.phones.values():
            if phone.controls:
                phone.tell_cameras()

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
                if not phone.solo:
                    if phone.id in self.paths:
                        self.paths[phone.id].drop()
                    self.gone[phone.id] = time.monotonic()
                log('%s se desconectó' % phone.name, 'Un teléfono se desconectó')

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
            log('%s vinculado en AUTO' % name, 'Un teléfono nuevo se vinculó')
        control = Envelope(key, challenge, nonce)
        own, peer = writer.get_extra_info('sockname')[0], writer.get_extra_info('peername')[0]
        phone = Phone(self, ws, own, peer, id, name, control, i.get('tqSolo') is True)
        old = self.phones.get(id)
        if phone.solo:
            if id in self.paths:   # dejó de prestar sus datos: su red se quita como si se hubiera ido
                self.paths[id].drop()
                self.gone.setdefault(id, time.monotonic())
        else:
            if id not in self.off:
                self.plug(id, name)
                self.paths[id].drop()
            self.gone.pop(id, None)
        phone.info = self.seen.get(id, {}).get('info', {})
        self.seen[id] = {'nombre': name, 'info': phone.info, 'datos': self.seen.get(id, {}).get('datos', 0)}
        self.phones[id] = phone
        if old:
            old.ws.writer.close()
        phone.send({'identified': {'result': {'ok': {}}}})
        log('%s conectado %s' % (name, 'para manejar las cámaras' if phone.solo else 'como ' + self.paths[id].tun.dev if id in self.paths
                                 else 'sin sumar: lo apagaste desde Kick Feed'),
            'Un teléfono se conectó' + (' para manejar las cámaras' if phone.solo else ''))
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
            log('No se pudo crear la red de %s: %s' % (name, e), 'No se pudo crear la red de un teléfono: %s' % type(e).__name__)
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
        if c == 'act':
            return self.update.ask(d)
        if c in ('aire', 'pip', 'voz', 'tapa', 'aj', 'cab', 'lab'):
            return self.direct(c, d)
        id = next((x for x in self.seen if tag(x) == d.get('p')), None)
        if not id:
            return False, 'Ese teléfono ya no está en tu BELABOX'
        name, phone = self.seen[id]['nombre'], self.phones.get(id)
        if c == 'tel' and isinstance(on, bool):
            if on:
                self.off.discard(id)
                if phone and phone.solo:
                    return False, '%s solo maneja las cámaras. Para que sume, prende la conexión en TQ Link, en ese teléfono' % name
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
            log('Kick Feed %s %s' % ('prendió' if on else 'apagó', name), 'Kick Feed %s un teléfono' % ('prendió' if on else 'apagó'))
            return True, '%s ya puede sumar' % name if on else '%s ya no suma' % name
        if c == 'olv':
            self.unplug(id)
            self.book.forget(id)
            self.off.discard(id)
            for d in (self.phones, self.gone, self.seen):
                d.pop(id, None)
            if phone:
                phone.ws.writer.close()
            log('Kick Feed olvidó %s' % name, 'Kick Feed olvidó un teléfono')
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

    # --- Lo que sale al aire: qué cámara, el recuadro, la voz y la tapa ---

    def marks(self):
        """{marca: llave}. Fuera de la Box cada cámara va con una marca: de ahí no se saca su llave ni su dirección."""
        return {tag('%s|%s' % (c.get('de'), k)): k for k, c in self.video.saved['lista'].items()} if self.video else {}

    def stage(self):
        """Lo que se ve y se oye, para Kick Feed. None = esta Box no recibe varias cámaras, o todavía arranca."""
        v = self.video
        if not v or not v.state and not v.broken:
            return None
        s = v.state
        if not s or 'recuadro' not in s or ms() - s.get('muestra', 0) > 3500:
            return {'sal': 'averia', 'c': []}
        marks = {k: m for m, k in self.marks().items()}
        # Los interruptores de las DJI son del teléfono que las prende: se busca cuál es cuál por su nombre y su orden.
        theirs = {}
        for id, seen in self.seen.items():
            for c in cams(seen['info'].get('tqCams')) or []:
                theirs.setdefault((id, c['n']), []).append(c['i'])
        found, out, lips = {e['k']: e for e in s['entradas']}, [], v.saved.get('labios', {})
        for k, c in v.saved['lista'].items():
            e, name = found.get(k, {}), line(c.get('n'), 30) or ('Cámara DJI' if c['t'] == 'dji' else 'Cámara')
            own = theirs.get((c.get('de'), name)) if c['t'] == 'dji' else None
            out.append({'i': marks[k], 'n': name, 't': c['t'], 'on': c['on'], 'p': None if c['t'] in Cable.NAMES else tag(str(c.get('de'))), 'd': own.pop(0) if own else None,
                        'v': e.get('ok', False), 'cn': bool(e.get('con') or e.get('iniciando')), 'k': e.get('kbps', 0), 'h': e.get('alto', 0), 'f': e.get('fps', 0),
                        's': e.get('sonido'), 'mi': (e.get('mic') or [None])[0], 'o': e.get('oye', False), 'b': e.get('espera'), 'l': e.get('tarde', 0),
                        'w': e.get('dbm'), 'x': e.get('mal'), 'lb': lips.get(k, 0), 'la': e.get('labio', 0),
                        'mn': -min(Ear.MOST, max(0, (e.get('espera') or 0) + s.get('libre', 0) - Ear.LEAST))})
        out.sort(key=lambda c: not c['on'])      # si son muchas, se quedan fuera las apagadas
        mine = lambda x: v.saved['lista'].get(x['k'], {})
        wired = [{'f': x['f'], 'n': line(x['n'] or (mine(x).get('n') if mine(x).get('quien') and mine(x).get('on') else None) or '', 30) or None, 'e': x['estado'], 'on': mine(x).get('on') is True, 'i': marks.get(x['k']),
                  'ig': x['igual'], 'b': x['espera'] if x['espera'] is not None else x['propio'], 'm': x['medido'], 'con': marks.get(x['con']), 'sv': bool(x['sinVoz']), 'wf': x.get('junto'), 'av': x.get('aviso')}
                 for x in s.get('cables', [])]
        inset, usb, wide = s['recuadro'], s.get('usb') or {}, s['aire']
        small = inset['k'] if inset['k'] != wide else s['elegida'] if s['elegida'] != wide else None
        return {'sal': s['salida'], 'a': marks.get(wide), 'e': marks.get(s['elegida']), 'c': out[:12], 'cb': wired, 'ur': s.get('usbCaido'), 'ux': s.get('usbDeMas') or 0,
                'vz': Ear.KEY if s['voz'] == Ear.KEY else marks.get(s['voz']), 'mudos': (s.get('sonido') or {}).get('sinMs'),
                'aj': {'respaldo': s['respaldo'], 'solo': s['solo'], 'mudo': s['mudo'], 'despierto': v.awake()},
                'tapa': 0 if not s['tapado'] else 3 if s['destapa'] else 2 if s['negro'] else 1,
                'usb': {'n': line(usb.get('n'), 30), 'e': usb.get('estado'), 'o': usb.get('oye', False), 'mi': (usb.get('mic') or [None])[0],
                        'aj': usb.get('ajuste'), 'm': usb.get('medido'), 'cb': bool(usb.get('cable')), 'mn': usb.get('tope'), 'w': usb.get('espera')}
                if usb.get('n') or s['voz'] == Ear.KEY else None,
                'pip': {**{x: inset[x] for x in ('on', 'estado', 'mal', *Inset.LOOK)}, 'i': marks.get(small), 'fps': inset.get('fps')},
                'w': [{'own': n.get('propio', False), 'ghz': n.get('ghz'), 'dbm': n.get('dbm')} for n in (self.cameras or {}).get('redes', [])]}

    def direct(self, c, d):
        v, on = self.video, d.get('on')
        s = v.state if v else None
        if not v:
            return False, 'Tu BELABOX no puede recibir varias cámaras'
        if not s or 'recuadro' not in s or ms() - s.get('muestra', 0) > 3500:
            return False, 'Tu BELABOX está volviendo a abrir su entrada de cámaras. Inténtalo en unos segundos'
        cards, marks, found = v.saved['lista'], self.marks(), {e['k']: e for e in s['entradas']}
        key = marks.get(d.get('i'))
        name = lambda k: line(cards.get(k, {}).get('n'), 30) or 'La cámara'
        comes = lambda k: k in cards and cards[k]['on'] and found.get(k, {}).get('ok', False)
        if c == 'tapa' and isinstance(on, bool):
            v.ask(None, {'tapado': on})
            log('Kick Feed %s el directo' % ('tapó' if on else 'destapó'))
            return True, 'Tapando el directo' if on else 'Destapando: tarda unos segundos'
        if c == 'aj' and isinstance(on, bool) and d.get('k') in ('respaldo', 'solo', 'mudo', 'despierto'):
            v.ask(None, {d['k']: on})
            return True, 'Listo'
        if c == 'cab' and d.get('f') in Cable.NAMES:
            return v.wire(d)
        if c == 'lab' and type(d.get('b')) is int:      # la voz con tus labios: la del receptor, o la del micrófono de una cámara
            if d.get('i') and d['i'] != Ear.KEY:
                if not key:
                    return False, 'Esa cámara ya no está en tu BELABOX'
                v.ask(None, {'labio': [key, d['b']]})
                return True, 'Listo'
            if s['voz'] != Ear.KEY:
                return False, 'Primero elige el receptor USB como micrófono'
            v.ask(None, {'ajuste': d['b']})
            return True, 'Listo'
        if c == 'voz':
            if d.get('i') and not key and d['i'] != Ear.KEY:
                return False, 'Esa cámara ya no está en tu BELABOX'
            if d.get('i') == Ear.KEY and not (s.get('usb') or {}).get('n'):
                return False, 'El receptor USB no está conectado a tu BELABOX'
            v.ask(None, {'voz': Ear.KEY if d.get('i') == Ear.KEY else key})
            return True, 'Se oye la cámara que está al aire' if not d.get('i') else 'Se oye siempre %s' % ('el receptor USB' if d['i'] == Ear.KEY else name(key))
        if c == 'aire':
            if not key:
                return False, 'Esa cámara ya no está en tu BELABOX'
            if not cards[key]['on']:
                return False, '%s está apagada' % name(key)
            if not comes(key):
                return False, 'Todavía no llega el video de %s' % name(key)
            v.ask(None, {'aire': key})
            log('Kick Feed puso otra cámara al aire')
            return True, '%s %s' % (name(key), 'queda lista, pero sigues tapado' if s['tapado'] else 'entra al aire')
        if c == 'pip':
            new, now, wide = Inset.check(d), s['recuadro'], s['aire'] or s['elegida']
            if ('x' in new or 'y' in new) and 'esq' not in new:
                new['esq'] = None      # la soltaste en otro lado: ya no va pegada a una esquina
            if d.get('i') and not key:
                return False, 'Esa cámara ya no está en tu BELABOX'
            if key and key == wide:
                return False, '%s va en grande: elige otra para el recuadro' % name(key)
            if key:
                new['k'] = key
            elif new.get('on') and not (now['k'] != wide and comes(now['k'])):
                # Al prenderlo: la que ya tenía, u otra que esté mandando.
                new['k'] = next((k for k in cards if k != wide and comes(k)), None)
                if not new['k']:
                    return False, 'Prende otra cámara para ponerla en el recuadro'
            if not new:
                return False, 'No entendí qué cambiar del recuadro'
            v.ask(None, {'recuadro': new})
            if 'on' in new or 'k' in new:
                return True, 'Sin recuadro' if new.get('on') is False else 'Recuadro con %s' % name(new.get('k') or now['k'])
            return True, 'Listo'
        return False, 'Tu BELABOX no conoce esa orden: actualiza TQ Link'

    @staticmethod
    def who(m, expected=None):
        id = m['id']
        if not re.fullmatch(r'tql-[A-Za-z0-9-]{8,64}', id) or expected not in (None, id):
            raise ValueError('identificación no válida')
        return id, re.sub(r'[\x00-\x1f]', ' ', str(m.get('name') or 'Teléfono')).strip()[:30] or 'Teléfono'

    def tick(self):
        now = time.monotonic()
        for id, phone in list(self.phones.items()):
            try:
                phone.update(self.paths.get(id))
            except Exception as e:      # lo de un teléfono no detiene a los demás: ese se conecta de nuevo
                log('%s: %s: %s' % (phone.name, type(e).__name__, e), 'Teléfono: %s' % type(e).__name__)
                phone.ws.writer.close()
            if id in self.seen:
                self.seen[id]['info'] = phone.info
        for path in self.paths.values():
            path.measure()
        self.update.look()
        for id in [k for k, t in self.gone.items() if now - t > GRACE]:
            del self.gone[id]
            self.unplug(id)

    def incoming(self):
        """El video que se ve ahora, para Kick Feed."""
        state = self.video.state if self.video else self.cameras
        if not state or ('muestra' in state and ms() - state['muestra'] > 3500):
            return None
        shown = next((e for e in state['entradas'] if e['k'] == state['aire']), {}) if 'entradas' in state else state
        return {k: shown.get(k, 0) for k in ('kbps', 'alto', 'fps')}

    def told(self):
        try:
            return self.stage()
        except (KeyError, TypeError, ValueError, AttributeError) as e:     # un dato raro de las cámaras no puede detener a los teléfonos
            if self.odd != type(e):
                self.odd = type(e)
                log('Escena: %s: %s' % (type(e).__name__, e), 'Escena: %s' % type(e).__name__)
            return None

    def report(self):
        """Para otros programas de la Box, como el puente con Kick Feed. Sin claves ni direcciones."""
        now, phones, doors = time.monotonic(), [], set(gateways().values())
        for id, seen in self.seen.items():
            path, info, phone = self.paths.get(id), seen['info'], self.phones.get(id)
            phones.append({'id': tag(id), 'camaras': cams(info.get('tqCams')), 'red': path.tun.dev if path else None, 'nombre': seen['nombre'],
                           # El que solo maneja las cámaras tampoco suma: para Kick Feed es uno apagado, con sus cámaras a la mano.
                           'conectado': bool(phone), 'apagado': id in self.off or bool(phone and phone.solo),
                           # El que da el hotspot ya es una red de la Box: que no sume aparte es lo normal, no una falla.
                           'soloCamaras': bool(phone and phone.solo), 'hotspot': bool(phone and phone.peer in doors),
                           'sumando': bool(path and path.phone and path.dest() and now - path.heard < 5),
                           'mbps': round(path.rate * 8 / 1e6, 1) if path else 0,
                           'datos': seen['datos'] + (path.up + path.down if path else 0),
                           'bateria': info.get('batteryPercentage'), 'temperatura': info.get('tempDeci'),
                           'compania': str(info.get('tqOp') or '')[:20] or None, 'senal': info.get('tqSg'), 'tipo': info.get('tqGen')})
        return {'version': VERSION, 'auto': self.auto(), 'telefonos': phones, 'viendo': self.watched(),
                'vincular': round(min(86400, max(0, self.until - now))), 'video': self.incoming(),
                'pid': os.getpid(), 'entradaVideo': Studio.PORT if self.video and self.video.state else None,
                'transmitiendo': any(p.dest() for p in self.paths.values()), 'escena': self.told(), **self.update.about()}

    def carried(self):
        """Lo que se manda a los teléfonos por cada dirección de la Box: {dirección: bytes por segundo}."""
        out = {}
        for id, phone in self.phones.items():
            if not phone.solo and id in self.paths:
                out[phone.own] = out.get(phone.own, 0) + self.paths[id].rate
        return out

    async def clock(self):
        fails = 0
        while True:
            try:
                self.tick()
                if self.status:
                    temp = self.status + '.tmp'
                    with open(temp, 'w', encoding='utf-8') as f:
                        json.dump(self.report(), f, ensure_ascii=False)
                    os.replace(temp, self.status)
                fails = 0
            except Exception as e:      # aquí se cuelga todo lo demás: solo se reinicia si de verdad no se compone
                fails += 1
                if fails == 1:
                    log('Reloj: %s: %s' % (type(e).__name__, e), 'Reloj: %s' % type(e).__name__)
                if fails > 30 and not isinstance(e, OSError):
                    raise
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


def places(root='/sys/class/net'):
    """{WiFi: su dirección} en este momento. Cuesta casi nada, así que se puede mirar a cada rato para notar que cambió."""
    found = {}
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            for name in os.listdir(root):
                if os.path.exists(os.path.join(root, name, 'wireless')) or os.path.exists(os.path.join(root, name, 'phy80211')):
                    try:
                        found[name] = socket.inet_ntoa(fcntl.ioctl(s.fileno(), 0x8915, struct.pack('16s16x', name.encode()[:15]))[20:24])      # SIOCGIFADDR
                    except OSError:
                        pass        # sin dirección por ahora
    except OSError:
        pass
    return found


def attrs(data):
    """Los campos de un mensaje del kernel: {tipo: contenido}."""
    found, at = {}, 0
    while at + 4 <= len(data):
        size, kind = struct.unpack_from('=HH', data, at)
        if size < 4:
            break
        found[kind & 0x3FFF] = data[at + 4:at + size]
        at += size + 3 & ~3
    return found


class Radio:
    """Las antenas WiFi de la Box, preguntándole directo al kernel (nl80211): en qué red está cada una y cuándo sale a buscar otras.
    NetworkManager no siempre le contesta a este servicio: corre con un usuario sin nombre, y si la Box no trae cómo ponérselo
    (libnss-systemd), D-Bus lo rechaza."""
    INTERFACES, GONE, SEARCHES, FOUND, CUT, LEFT, STOP = 5, 8, 33, 34, 35, 48, 114

    def __init__(self, *groups):
        self.turn, self.s = 0, socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, 16)     # NETLINK_GENERIC
        try:
            self.s.settimeout(2)
            self.s.bind((0, 0))
            info = attrs(self.ask(16, 3, b'\x0c\0\x02\0nl80211\0')[0][4:])                # CTRL_CMD_GETFAMILY
            self.family = struct.unpack('=H', info[1])[0]
            if groups:
                known = {g[1].rstrip(b'\0'): g[2][:4] for g in map(attrs, attrs(info[7]).values())}
                for group in groups:
                    self.s.setsockopt(270, 1, known[group])     # SOL_NETLINK, NETLINK_ADD_MEMBERSHIP
                self.s.settimeout(None)
        except Exception:
            self.s.close()
            raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.s.close()

    @staticmethod
    def parts(data):
        """(tipo, turno, si sigue otro, contenido) de cada mensaje que viene junto."""
        at = 0
        while at + 16 <= len(data):
            size, kind, flags, turn = struct.unpack_from('=IHHI', data, at)
            if size < 16:
                break
            yield kind, turn, flags & 2, data[at + 16:at + size]
            at += size + 3 & ~3

    def ask(self, family, order, body=b'', flags=1):
        self.turn += 1
        self.s.send(struct.pack('=IHHIIBBH', 20 + len(body), family, flags, self.turn, 0, order, 1, 0) + body)
        found = []
        while True:
            for kind, turn, more, data in self.parts(self.s.recv(65536)):
                if turn != self.turn:
                    continue
                if kind == 2:                       # NLMSG_ERROR: cero es que sí se pudo
                    code = -struct.unpack_from('=i', data)[0]
                    if code:
                        raise OSError(code, os.strerror(code))
                    return found
                if kind == 3:                       # NLMSG_DONE
                    return found
                found.append(data)
                if not more:
                    return found

    def nets(self):
        """{antena: (nombre de la red, si la crea la Box, en qué banda)} de las que están en una."""
        found = {}
        for data in self.ask(self.family, self.INTERFACES, flags=0x301):
            a = attrs(data[4:])
            mode = struct.unpack('=I', a.get(5, bytes(4)))[0]
            with contextlib.suppress(UnicodeDecodeError):
                if a.get(4) and a.get(52) and mode in (2, 3):       # conectada a una red, o creando la suya
                    mhz = struct.unpack('=I', a.get(38, bytes(4)))[0]
                    found[a[4].rstrip(b'\0').decode()] = a[52].decode(), mode == 3, 2.4 if 2000 < mhz < 3000 else 5 if 4900 < mhz < 7200 else None
        return found

    FIVE = 5180, 5200, 5220, 5745, 5765, 5785, 5805

    def creates(self, device):
        """Si esa antena puede crear su propio WiFi (el «Hotspot mode» del panel de BELABOX) y si puede ser de 5 GHz: 'si', 'no', o 'pais' si
        el sistema no lo deja. Sin saber en qué país está, Linux no deja estrenar un canal de 5 GHz. NetworkManager usa siempre el primero
        de [FIVE] que la antena conozca, así que se ve ese."""
        phy = attrs(self.ask(self.family, self.INTERFACES, struct.pack('=HHI', 8, 3, socket.if_nametoindex(device)))[0][4:])[1]
        info = attrs(self.ask(self.family, 1, b'\x08\0\x01\0' + phy[:4])[0][4:])
        if 3 not in attrs(info.get(32, b'')):
            return {}
        for group in attrs(info.get(22, b'')).values():
            for channel in map(attrs, attrs(attrs(group).get(1, b'')).values()):
                if struct.unpack('=I', channel.get(1, bytes(4)))[0] in self.FIVE:
                    return {'crea': True, 'cinco': 'pais' if channel.keys() & {2, 3} else 'si'}       # apagado, o solo se puede oír
        return {'crea': True, 'cinco': 'no'}

    def country(self, code):
        """En qué país está la Box, para saber qué canales puede usar. Dura hasta que se apague."""
        self.ask(self.family, 27, struct.pack('=HH4s', 7, 33, code.encode('ascii')), flags=5)

    def guests(self, device):
        """{dirección de la antena: con cuánta señal llega} de los aparatos que están en el WiFi que crea [device]."""
        found = {}
        for data in self.ask(self.family, 17, struct.pack('=HHI', 8, 3, socket.if_nametoindex(device)), flags=0x301):
            a = attrs(data[4:])
            level = attrs(a.get(21, b'')).get(7)
            found[a[6].hex()] = struct.unpack('=b', level[:1])[0] if level else None
        return found

    def stop(self, index):
        """Que deje la búsqueda y regrese a su red. No todas las antenas saben."""
        self.ask(self.family, self.STOP, struct.pack('=HHI', 8, 3, index), flags=5)

    def heard(self):
        """(qué pasó, en qué antena, lo demás que dice), conforme pasa."""
        while True:
            for kind, _, _, data in self.parts(self.s.recv(65536)):
                if kind == self.family and data[0] in (self.SEARCHES, self.FOUND, self.CUT, self.LEFT):
                    more = attrs(data[4:])
                    if more.get(3):
                        yield data[0], struct.unpack('=I', more[3])[0], more


def nets():
    try:
        with Radio() as r:
            return r.nets()
    except (OSError, KeyError, IndexError, struct.error):
        return {}


def creates(device):
    try:
        with Radio() as r:
            return r.creates(device)
    except (OSError, LookupError, struct.error):
        return {}


def country(code):
    try:
        with Radio() as r:
            r.country(code)
        return True
    except (OSError, LookupError, struct.error):
        return False


def antennas(root='/sys/class/net'):
    with contextlib.suppress(OSError):
        return [d for d in sorted(os.listdir(root)) if os.path.exists('%s/%s/phy80211' % (root, d))]
    return []


def guests(neighbours='/proc/net/arp'):
    """{dirección: (antena de la Box, la del aparato, con cuánta señal llega)} de los que están en el WiFi que crea la Box."""
    try:
        with Radio() as r:
            here = {(d, mac): level for d, net in r.nets().items() if net[1] for mac, level in r.guests(d).items()}
        with open(neighbours) as f:
            rows = [(w[0], (w[5], w[3].replace(':', ''))) for w in map(str.split, f.readlines()[1:]) if len(w) > 5] if here else []
        return {ip: (*who, here[who]) for ip, who in rows if who in here}
    except (OSError, LookupError, struct.error):
        return {}


def staying(device):
    """{antena del aparato: su señal} de los que siguen en el WiFi que crea [device], o None si no se pudo saber."""
    try:
        with Radio() as r:
            return r.guests(device)
    except (OSError, LookupError, struct.error):
        return None


def antenna(device):
    """Cómo decir una antena en la bitácora. Las de USB llevan su dirección en el nombre: esa no se cuenta."""
    return re.sub('(?i)^(wlx)[0-9a-f]{10}([0-9a-f]{2})$', r'\1…\2', device)


def maker(device):
    """El controlador de esa antena: de él depende cómo se porta."""
    return os.path.basename(os.path.realpath('/sys/class/net/%s/device/driver' % device)).replace('driver', '') or None


def band(device):
    """En qué banda está ese WiFi: 2.4 o 5 (GHz). None si el sistema no lo dice."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            r = fcntl.ioctl(s.fileno(), 0x8B05, struct.pack('16s16x', device.encode()[:15]))      # SIOCGIWFREQ
    except OSError:
        return None
    number, power = struct.unpack_from('ih', r, 16)
    ghz = number * 10.0 ** power / 1e9
    return 2.4 if 2 < ghz < 3 else 5 if 4.9 < ghz < 7.2 else None


def air(device, levels='/proc/net/wireless'):
    """Cómo está ese WiFi, solo para el diagnóstico: con cuánta señal llega y si ahorra energía, que entrega el video a brincos.
    Lo que el sistema no diga no se pone."""
    out = {}
    try:
        with open(levels) as f:
            for line in f:
                name, _, rest = line.partition(':')
                if name.strip() == device:
                    level = round(float(rest.split()[2]))
                    level -= 256 if level > 0 else 0
                    if -120 < level < -10:
                        out['dbm'] = level
    except (OSError, ValueError, IndexError):
        pass
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            r = fcntl.ioctl(s.fileno(), 0x8B2D, struct.pack('16s16x', device.encode()[:15]))      # SIOCGIWPOWER
        out['ahorro'] = not r[21]
    except OSError:
        pass
    return out


def power(device, saving):
    """Que ese WiFi ahorre energía o no. Dura hasta que se reconecte o se apague la Box: no cambia ningún archivo."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            fcntl.ioctl(s.fileno(), 0x8B2C, struct.pack('=16siBBH8x', device.encode()[:15], 0, 0, not saving, 0))      # SIOCSIWPOWER
    except OSError:
        pass


def stats():
    with urllib.request.urlopen('http://127.0.0.1:1936/', timeout=2) as r:
        return r.read(1 << 20)


class Cameras:
    """A qué WiFi debe entrar una DJI para llegar a BELABOX y si ya está llegando su video. Solo lee: el teléfono
    prende la cámara por Bluetooth y ella manda el video directo aquí, al RTMP que BELABOX ya trae.
    La clave del WiFi no se lee ni se manda: se escribe una vez en la app."""
    APP, NAME, PORT = 'publish', 'live', 1935

    def __init__(self, nmcli=nmcli, stats=stats, band=band, air=air, power=power, awake=lambda: False, places=lambda: {}, nets=lambda: {}, creates=lambda device: {},
                 country=lambda: None, settle=country, antennas=antennas):
        self.places, self.here, self.tries, self.read_nets, self.creates = places, {}, 0, nets, creates
        self.country, self.settle, self.antennas, self.settled, self.told = country, settle, antennas, None, None
        self.nmcli, self.stats, self.band, self.air, self.power, self.awake = nmcli, stats, band, air, power, awake
        self.next, self.nets, self.before = float('-inf'), [], None
        self.radios, self.woken, self.asked, self.met = [], {}, False, set()
        folder = os.environ.get('STATE_DIRECTORY')
        self.boot = this_boot()
        self.wakefile = folder and self.boot and os.path.join(folder, 'antenas.json')
        if self.wakefile:
            try:
                with open(self.wakefile, encoding='utf-8') as f:
                    saved = json.loads(f.read(4096))
                if isinstance(saved, dict) and isinstance(saved.get(self.boot), dict):
                    self.woken = {k: v for k, v in saved[self.boot].items() if type(v) is int and v > 0}
            except (OSError, ValueError, RecursionError):
                pass

    def remember_power(self):
        """Recordar solo lo que cambiamos en esta encendida, por si el servicio se reinicia."""
        if self.wakefile:
            try:
                with open(self.wakefile + '.tmp', 'w', encoding='utf-8') as f:
                    json.dump({self.boot: self.woken}, f)
                os.replace(self.wakefile + '.tmp', self.wakefile)
            except OSError:
                log('No se pudo guardar qué antenas cambiaron el ahorro de energía')

    def meet(self, device):
        """La primera vez que se ve, qué antena es."""
        if device not in self.met:
            self.met.add(device)
            log('WiFi %s: antena %s, %s GHz' % (antenna(device), maker(device) or 'sin identificar', self.band(device) or '?'))

    def look(self, device):
        """Cómo está ese WiFi. Si pediste que no ahorre energía, se le quita: el sistema se lo vuelve a poner cada que se reconecta."""
        seen = self.air(device)
        if device not in self.woken and not (self.asked and seen.get('ahorro')):
            return seen
        try:
            index = socket.if_nametoindex(device)
        except OSError:
            return seen   # sin identificarla no se puede restaurar con seguridad
        # Una USB nueva puede tener el mismo nombre que la que se quitó.
        if device in self.woken and self.woken[device] != index:
            del self.woken[device]
            self.remember_power()
        if self.asked and seen.get('ahorro'):
            self.power(device, False)
            seen = self.air(device)
            if seen.get('ahorro') is False and device not in self.woken:
                self.woken[device] = index
                self.remember_power()
                log('El WiFi de tu Belabox ya no ahorra energía')
        elif not self.asked and device in self.woken:
            if seen.get('ahorro') is False:
                self.power(device, True)
                seen = self.air(device)
            if seen.get('ahorro') is True:
                del self.woken[device]
                self.remember_power()
        return seen

    def signals(self, levels='/proc/net/wireless'):
        """Sin nombre o dirección en NetworkManager aún puede haber señal en el kernel.
        Solo para el registro. No añadir redes sin identificar a las opciones de conexión."""
        try:
            with open(levels) as f:
                devices = [line.partition(':')[0].strip() for line in f if ':' in line][:4]
            return [dict(ghz=self.band(dev), **self.look(dev)) for dev in devices]
        except (OSError, ValueError, OverflowError):
            return []

    def wifis(self):
        found, seen = [], self.read_nets()
        for dev, ip in sorted(self.places().items()):
            if dev in seen:
                ssid, own, ghz = seen[dev]
                self.meet(dev)
                found.append({'ssid': ssid, 'ip': ip, 'propio': own, 'ghz': ghz or self.band(dev), **({} if own else self.look(dev)),
                              **{k: v for k, v in self.creates(dev).items() if k == 'cinco' or not own}})
        # Primero el WiFi que crea la Box: ahí las cámaras no dependen de otro aparato. Con dos antenas en la misma red, la que no se duerme.
        return sorted(found, key=lambda n: (not n['propio'], n.get('ahorro') is True))[:4] or self.ask()

    def ask(self):
        """Lo mismo, preguntándole a NetworkManager: para antenas con un controlador viejo, que no contestan al kernel."""
        found = []
        for line in self.nmcli('-t', '-e', 'no', '-f', 'DEVICE,TYPE,STATE,CON-UUID', 'device'):
            dev, type, state, uuid = (line.split(':') + [''] * 4)[:4]
            if type != 'wifi' or not state.startswith('connected') or not uuid:
                continue
            info = self.nmcli('-e', 'no', '-g', '802-11-wireless.ssid,802-11-wireless.mode', 'connection', 'show', uuid)
            address = self.nmcli('-e', 'no', '-g', 'IP4.ADDRESS', 'device', 'show', dev)
            ip = address[0].split(' ')[0].split('/')[0] if address else ''
            if info and info[0] and ip:
                own = len(info) > 1 and info[1] == 'ap'
                found.append({'ssid': info[0], 'ip': ip, 'propio': own, 'ghz': self.band(dev), **({} if own else self.look(dev))})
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
        # Al reiniciarse el hotspot la dirección es otra: las cámaras no pueden esperar 15 s para saber a cuál mandar.
        here = self.places()
        if now >= self.next or here != self.here or self.awake() != self.asked or self.country() != self.told:
            self.tries = 0 if here != self.here else self.tries
            self.next, self.asked, self.here, self.told = now + 15, self.awake(), here, self.country()
            place = self.country()
            if place and place != self.settled and any(self.creates(d).get('cinco') == 'pais' for d in self.antennas()):
                self.settled = place
                log('Se le dijo al WiFi en qué país está: %s%s' % (place, '' if self.settle(place) else '. No lo aceptó'))
                self.next = now + 2     # el sistema tarda un momento en abrir los canales
            try:
                self.nets = self.wifis()
            except (OSError, subprocess.SubprocessError, ValueError, OverflowError):
                self.nets = []
            # NetworkManager tarda un momento en darla por conectada: se le vuelve a preguntar pronto, sin insistir para siempre.
            if set(here.values()) - {n['ip'] for n in self.nets} and self.tries < 5:
                self.next, self.tries = now + 2, self.tries + 1
            self.radios = [] if self.nets else self.signals()
        if not video:
            return {'redes': self.nets, 'radios': self.radios}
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


def loud(raw):
    """Qué tan fuerte suena un pedazo AAC-LC, sin decodificarlo: 0 si es silencio total, None si no se entiende. Es la escala con la que se
    guardó, unos 6 puntos por cada 10 dB: no dice decibeles, pero sí cuándo un micrófono se vino abajo."""
    if len(raw) <= 10:
        return 0
    size, bits, at = min(len(raw), 64) * 8, int.from_bytes(raw[:64], 'big'), 0

    def take(n):
        nonlocal at
        at += n
        return bits >> max(0, size - at) & (1 << n) - 1
    kind = take(3)
    while kind == 6 and at + 60 < size:           # relleno: algunos equipos ponen ahí su nombre de vez en cuando
        n = take(4)
        take(8 * (n if n < 15 else 14 + take(8)))
        kind = take(3)
    if kind > 1:                                  # 0 un canal, 1 los dos. De otro modo empieza distinto
        return None
    take(4)
    gain = None if kind else take(8)
    if kind and not take(1):                      # cada canal por su lado: se sabe del primero, y no que los dos callen
        return max(1, take(8))
    take(1)
    short = take(2) == 2                          # tipo de ventana, y hasta qué frecuencia llega
    take(1)
    top = take(4 if short else 6)
    if at + 8 > size:
        return None
    if top < (1 if short else 2):
        return 0
    if kind:
        groups = 8 - bin(take(7)).count('1') if short else 1
        if not short:
            take(1)
        if take(2) == 1:
            take(top * groups)
        if at + 8 > size:
            return None
        gain = take(8)
    return max(1, gain)


def blank(raw):
    """¿Ese pedazo es silencio total?"""
    return loud(raw) == 0


def ms():
    return time.monotonic() * 1000


class Pauses:
    """Mayor intervalo de al menos medio segundo sin una imagen nueva en los últimos 10 s.
    Se conserva al reanudarse el video, aunque ocurra entre dos informes del teléfono."""
    def __init__(self):
        self.last = None
        self.recent = collections.deque(maxlen=24)

    def advance(self, now, active=True):
        if self.last is not None and now - self.last >= 500:
            self.recent.append((now, now - self.last))
        self.last = now if active else None

    def peak(self, now):
        while self.recent and now - self.recent[0][0] >= 10000:
            self.recent.popleft()
        age = now - self.last if self.last is not None else 0
        return round(max(max((n for _, n in self.recent), default=0), age if age >= 500 else 0))


class Cover:
    """Con lo que se tapa el directo: imagen oscura ya comprimida, que sale en lugar de las cámaras. BELABOX la recibe como si fuera
    otra cámara, así que no hay corte. No es negro liso: con él casi no hay nada que mandar, la conexión se acostumbra a eso y al
    destapar se pierden pedazos de imagen por un par de segundos. Lleva un grano apenas visible que cambia en cada cuadro."""
    key, MANY, QP, STEP = 'tapa', 6, 40, 4      # con esa compresión, cada paso de gris mide 4 de 255

    def __init__(self, height):
        self.width, self.height = (1280, 720) if height == 720 else (1920, 1080)
        self.avc, self.frames = self.made(self.width, self.height)
        self.still, self.turn = self.frames[0], 0

    def next(self):
        self.turn = (self.turn + 1) % self.MANY
        return self.frames[self.turn]

    @classmethod
    @functools.lru_cache(None)
    def made(cls, width, height):
        """El encabezado y los cuadros, escritos bit por bit según la norma H.264. Se hacen una vez."""
        def ue(n):
            return format(n + 1, 'b').zfill(2 * (n + 1).bit_length() - 1)

        def nal(kind, bits):
            bits += '1'
            bits += '0' * (-len(bits) % 8)
            return bytes((kind,)) + re.sub(b'\0\0(?=[\0-\3])', b'\0\0\3', int(bits, 2).to_bytes(len(bits) // 8, 'big'))
        wide, tall = width // 16, (height + 15) // 16
        crop = ue(0) * 3 + ue((tall * 16 - height) // 2)
        # Medidas, recorte, color BT.709 y que nunca se reordenan cuadros.
        sps = nal(0x67, format(0x4D0028, '024b') + ue(0) + ue(0) + ue(2) + ue(1) + '0' + ue(wide - 1) + ue(tall - 1) + '11'
                  + ('1' + crop if height % 16 else '0') + '1' + '00' + '1' + '101' + '0' + '1' + '00000001' * 3 + '0' + '0' + '000'
                  + '1' + '1' + ue(0) * 2 + ue(10) * 2 + ue(0) + ue(1))
        pps = nal(0x68, ue(0) * 2 + '00' + ue(0) * 3 + '000' + '1' + '1' + '1' + '100')
        avc = (b'\x17\0\0\0\0\1' + sps[1:4] + b'\xff\xe1' + struct.pack('!H', len(sps)) + sps + b'\1' + struct.pack('!H', len(pps)) + pps)
        # Cada bloque de 16x16 sale del promedio de sus vecinos y sube o baja un paso, o se queda igual.
        block = '0010011'
        change = {0: block + '1', 1: block + '0101', -1: block + '0111'}
        first = block + '000101' + '0' * 15 + '1' + format(2 * 27 - 33, '012b') + '1'       # de gris a oscuro: 27 pasos
        frames = []
        for n in range(cls.MANY):
            bits = [ue(0) + ue(7) + ue(0) + '0000' + ue(n % 2) + '00' + ue(2 * (cls.QP - 26) - 1) + ue(1)]
            for (row, x), step in cls.walk(wide, tall, n):
                bits.append(first if step is None else change[step])
            body = nal(0x65, ''.join(bits))
            frames.append(b'\x17\1\0\0\0' + struct.pack('!I', len(body)) + body)
        return avc, tuple(frames)

    @classmethod
    def walk(cls, wide, tall, n, levels=None):
        """Bloque por bloque, cuánto cambia. Al azar, pero siempre igual, y sin salirse de lo oscuro. En [levels] deja los grises."""
        dice, above = random.Random(n), None
        for y in range(tall):
            line = []
            for x in range(wide):
                if above is None and not line:
                    line.append(20)
                    yield (y, x), None
                    continue
                near = (above[x] + line[-1] + 1) >> 1 if above and line else above[x] if above else line[-1]
                step = dice.choice((0, 1) if near < 20 else (-1, 0) if near > 24 else (-1, 0, 1))
                line.append(near + step * cls.STEP)
                yield (y, x), step
            above = line
            if levels is not None:
                levels.append(line)

    @classmethod
    def raw(cls, n):
        """El mismo cuadro sin comprimir, en NV12 de 1080p, para la salida directa."""
        levels = []
        collections.deque(cls.walk(120, 68, n, levels), 0)
        picture = b''.join(b''.join(bytes((v,)) * 16 for v in line) * 16 for line in levels)[:1920 * 1080]
        return picture + b'\x80' * (1920 * 1080 // 2)


class Habits:
    """Cómo manda cada cámara, medido con su propio reloj: así lo que hace el WiFi no se confunde con lo que hace ella o su micrófono."""
    def __init__(self):
        self.mutes = self.mute = 0       # veces que su micrófono se quedó en silencio total, y la más larga en ms
        self.holes = self.hole = 0       # veces que siguió mandando imagen sin mandar sonido, y la más larga
        self.fresh(None)

    def fresh(self, base):
        """Otra conexión, u otro reloj."""
        self.base, self.full, self.every, self.frames, self.first, self.latest = base, None, 0, 0, None, None
        self.heard, self.since, self.seen, self.bytes, self.begun = None, None, 0, 0, None
        self.gains, self.told = collections.deque(maxlen=94), False      # lo de los últimos dos segundos

    def video(self, ts, key):
        self.seen += 1
        self.frames += 1
        self.latest = ts
        if self.first is None:
            self.first = ts
        if key:
            if self.full is not None:
                self.every = max(self.every, ts - self.full)
            self.full = ts

    def sound(self, ts, raw):
        """Regresa qué anotar, o None."""
        said, gain = None, loud(raw)
        if self.begun is None:
            self.begun = ts
        gap = ts - self.heard if self.heard is not None else 0
        # Que de verdad falte solo el sonido: mientras tanto siguieron llegando imágenes.
        if gap > 100 and self.seen * 66 >= gap:
            self.holes, self.hole = self.holes + 1, max(self.hole, gap)
            if gap >= 3000:
                said = 'su sonido volvió. Mandó imagen sin sonido %.0f s' % (gap / 1000)
        self.heard, self.seen, self.bytes = ts, 0, self.bytes + len(raw)
        if gain is not None:
            self.gains.append(gain)
        if gain == 0:
            self.since = ts if self.since is None else self.since
        elif self.since is not None:
            quiet, self.since = ts - self.since, None
            if quiet >= 300:
                self.mutes, self.mute = self.mutes + 1, max(self.mute, quiet)
            if quiet >= 3000:
                said = 'su sonido volvió. Estuvo %.0f s en silencio total' % (quiet / 1000)
        return said

    def report(self, sounding):
        """Qué tan fuerte sonó lo más fuerte de los últimos dos segundos, y la cuenta de silencios y huecos con el más largo."""
        return [max(self.gains, default=None) if sounding else None, self.mutes, round(self.mute), self.holes, round(self.hole)]

    def portrait(self, camera):
        """Un renglón, una vez por conexión, para comparar dos cámaras."""
        if self.told or self.first is None or self.full is None or self.full - self.first < 8000:
            return None
        self.told = True
        text = 'manda %dp a %.2f cuadros, imagen completa cada %.1f s' % (camera.height, 1000 * (self.frames - 1) / max(1, self.latest - self.first), self.every / 1000)
        if self.heard and self.begun is not None and self.heard - self.begun > 1000 and camera.aac and quiet(camera.aac):
            text += ', sonido %d kbps en pedazos de %.1f ms' % (8 * self.bytes / (self.heard - self.begun), quiet(camera.aac)[1])
        return text


class Camera:
    """Lo que llega con una llave: una DJI, el dron, OBS…"""
    def __init__(self, key, kind):
        self.key, self.kind, self.link = key, kind, None
        self.breaks, self.reason = 0, None
        self.habits = Habits()
        self.wait = 0                # su búfer, en milisegundos
        self.lip = 0                 # cuánto más que su imagen espera su voz: negativo, sale antes
        self.quiet = float('-inf')   # hasta cuándo calla porque le acabas de sumar
        self.auto, self.extra = False, 0.0      # búfer automático: lo que ya creció solo, encima de lo que elegiste
        self.busy = float('-inf')    # la última vez que ese extra hizo falta
        self.line = collections.deque()   # lo que ya llegó y espera su hora: (hora, tipo, contenido, su propio reloj)
        self.start()

    def start(self):
        """Conexión nueva: su reloj y su imagen empiezan de cero."""
        self.since = self.turn = ms()
        self.avc = self.aac = self.still = self.wrong = self.offset = self.lag = None
        self.width = self.height = self.slow = 0
        self.odd = float('-inf')     # la última vez que mandó un sonido que no es AAC
        self.blank = None            # desde cuándo su sonido es silencio total
        self.woke = float('-inf')    # cuándo volvió a sonar después de estar mudo
        self.said = None             # lo último que se anotó de su sonido
        self.late = None             # si su voz llega vieja: desde cuándo no alcanza el presente y cuánto le falta
        self.last, self.least = {}, float('inf')
        self.floor, self.worst, self.half = None, [0] * 10, (float('-inf'), 0, float('inf'))
        self.missed = [0] * 10
        self.received = self.keyframe = float('-inf')    # antes de esperar el búfer
        self.arrivals, self.playback = Pauses(), Pauses()
        self.video = self.sound = self.hold = float('-inf')
        self.line.clear()
        self.queued = 0
        self.pace, self.skipped, self.resume = None, 0, None
        self.arriving = None
        self.catching = False
        self.good = None             # desde cuándo llega bien, sin interrupciones
        self.moving = None           # desde cuándo salen cuadros seguidos del búfer
        self.played, self.noted = None, float('-inf')
        self.count = [0, 0]          # cuadros y bytes de este segundo
        self.fps = self.kbps = 0.0
        self.gop = None              # todo desde su último cuadro completo: con eso entra sin esperar al siguiente
        self.base = [0]              # la hora de aquí a la que su reloj marcaba cero, sin sumarle búfer ni retrasos
        self.taken = float('-inf')   # cuándo se grabó lo último que salió de la fila
        self.old = False             # su último cuadro completo es de cuando el directo estaba tapado

    def reconnect(self):
        self.received = self.keyframe = float('-inf')
        if not self.line:
            self.start()
            return
        # Lo ya recibido aún pertenece a la conexión anterior. No mezclar sus
        # encabezados con los de la nueva ni vaciar varios segundos de video.
        if self.line[-1][1] != 0:
            self.line.append((self.line[-1][0], 0, b'', None))
        self.arrivals = Pauses()
        self.offset = self.lag = self.good = self.floor = None
        self.last, self.least = {}, float('inf')
        self.since = self.turn = ms()
        self.late, self.slow = None, 0

    def clock(self, ts, now, kind=9):
        """Hora de la cámara → hora de aquí. El cuadro que menos tardó en llegar dice cuál es la diferencia."""
        # Audio y video comparten la hora, pero tras un atasco pueden volver por tandas.
        # Solo un retroceso en la misma pista puede indicar que se reinició el reloj.
        if self.offset is None or ts < self.last.get(kind, ts) - 1000:
            self.last.clear()
            # El primer paquete puede tardar más de diez segundos. Un reloj nuevo
            # tampoco debe heredar las medidas de retraso de la sesión anterior.
            self.offset = self.floor = now - ts
            self.base = [self.floor]      # lo que ya está en la fila se queda con la del reloj anterior
            self.turn, self.least = now, float('inf')
            self.missed = [0] * 10
            self.worst, self.half = [0] * 10, (float('-inf'), 0, float('inf'))
        self.last[kind] = max(ts, self.last.get(kind, ts))
        late = now - ts - self.offset
        if late < 0:
            self.offset += late
            late = 0
        self.least = min(self.least, late)
        if now - self.turn > 10000:
            # Ningún reloj es perfecto: en horas de transmisión se separan. Se corrige de a poquito.
            if 40 < self.least < 1e9:
                self.offset += 20
            self.floor = min(self.floor + 20, self.offset)
            self.turn, self.least = now, float('inf')
        self.floor = self.base[0] = min(self.floor, self.offset)
        # Descontar la protección disponible al llegar, antes de que grow cambie el búfer.
        # Un aumento posterior no arregla un tirón que ya se vio.
        self.worst[-1] = max(self.worst[-1], now - ts - self.floor)
        self.missed[-1] = max(self.missed[-1], now - ts - self.floor - self.wait - self.extra)
        return ts + self.offset

    def enqueue(self, at, kind, body, own):
        """Intercalar por hora sin reordenar cuadros de una pista ni cruzar una reconexión."""
        line = self.line
        pos = len(line)
        if line and at < line[-1][0]:
            for due, track, _, stamp in reversed(line):
                if due <= at or track in (0, kind) or stamp and stamp[1] is not self.base:
                    break
                pos -= 1
        item = at, kind, body, own
        if pos == len(line):
            line.append(item)
        else:
            line.insert(pos, item)
        self.queued += len(body)
        return pos == 0

    def always(self, late, now):
        """Lo menos que se ha atrasado en el último medio segundo o más. Un tropiezo da cero; si ni el mejor cuadro llega a tiempo, así viene."""
        since, before, least = self.half
        if now - since > 500:
            since, before, least = now, least if now - since < 1000 else 0, float('inf')
        self.half = since, before, min(least, late)
        return min(before, self.half[2])

    def tardy(self):
        """Cuánto llegó tarde lo peor de los últimos diez segundos, sin contar lo que tapa su búfer."""
        return round(max(self.missed)) if self.link else 0

    def push(self, much):
        """Recorre su hora, también la de lo que ya está en la fila."""
        if self.offset is not None:       # recién reconectada todavía no se sabe: lo de la fila es de la conexión anterior
            self.offset += much
        self.move(much)

    def move(self, much):
        self.pace, self.catching = None, False
        self.line = collections.deque((at + much, *rest) for at, *rest in self.line)

    def tune(self, lip, now):
        """Le cambia la hora solo a la voz. Regresa lo que ya no alcanzó a salir. No reordena cuadros ni cruza una reconexión."""
        much, self.lip = lip - self.lip, lip
        if much > 0:
            self.quiet = now + much
        line, tracks, skipped = collections.deque(), ([], []), []

        def join():
            voice, rest = tracks
            i = j = 0
            while i < len(voice) or j < len(rest):
                if j == len(rest) or i < len(voice) and voice[i][0] < rest[j][0]:
                    line.append(voice[i])
                    i += 1
                else:
                    line.append(rest[j])
                    j += 1
            voice.clear(), rest.clear()
        for item in self.line:
            at, kind, body, own = item
            if kind == 0:
                join()
                line.append(item)
            elif kind != 8:
                tracks[1].append(item)
            elif own and at + much <= now:
                self.queued -= len(body)
                skipped.append(item)
            else:
                tracks[0].append((max(at + much, now), kind, body, own))
        join()
        self.line, self.pace = line, None
        return skipped

    def recover(self, now):
        """Hora de entrega al mezclador directo al volver de un atasco.
        El reloj RTMP original sigue midiendo el atraso y la reserva. Solo
        se adapta la entrega de las dos pistas, sin mover el video futuro."""
        at, track, _, own = self.line[0]
        if own is None:
            return at
        if now - at >= 500:
            # El decodificador tiene sitio para 180 cuadros. No enviarle varios
            # segundos de golpe si YA llegó otra imagen completa que ya toca.
            # Nunca saltar un encabezado, un cambio de reloj ni una reconexión.
            cut = 0
            for i, (due, kind, body, stamp) in enumerate(self.line):
                if due > now or not stamp or stamp[1] is not own[1]:
                    break
                if kind == 9 and body[0] >> 4 == 1 and due - at >= 300:
                    cut = i
            if cut:
                for _ in range(cut):
                    _, kind, body, _ = self.line.popleft()
                    self.queued -= len(body)
                    self.skipped += kind == 9
                at, track, _, own = self.line[0]
                self.resume, self.pace, self.played = own, None, None
        # Recuperar el resto un poco más rápido (hasta 1,18x). Si la red
        # vuelve lenta, reanudar con el primer cuadro disponible. Conservamos
        # el tiempo de captura original para destapar y para el diagnóstico.
        # Al arrancar o reconectar, los primeros cuadros pueden llegar juntos.
        # Mientras se estima el reloj de la cámara tienen la misma hora local.
        # Usar la distancia entre sus DTS para que también salgan espaciados.
        due, stamp = at, own[0] + (self.lip if track == 8 else 0)
        if self.pace and self.pace[2] is own[1]:
            prev, sent, _ = self.pace
            stamp = max(prev, stamp)
            # Un brinco del reloj RTMP no debe crear una espera artificial.
            if stamp - prev <= 250:
                due = max(at, sent + (stamp - prev) * .85)
        if due - now >= 1:
            return due
        if now - due > 60:
            due = now
        self.pace = stamp, due, own[1]
        self.catching = due - at > 60
        return due

    def there(self):
        """Sigue conectada, o se acaba de ir y todavía queda algo suyo en la fila."""
        return bool(self.link or self.line)

    def alive(self, now):
        return bool(self.there() and self.still and not self.wrong and now - max(self.video, self.hold) < 1500)

    def voice(self, now, patience=10000):
        """Qué tiene de malo su sonido, o None: «formato», «no» manda sonido, o «mudo»: llega, pero en silencio total."""
        if not self.alive(now) or now - self.since < self.wait + self.extra + 5000 or now < self.hold:
            return None
        if now - self.sound > 3000:
            return 'formato' if now - self.odd < 3000 else 'no'
        return 'mudo' if self.blank and now - self.blank > patience else None

    def starting(self, now):
        # El teléfono puede llevar varios segundos contando el corte anterior.
        # Proteger la conexión nueva mientras llega el primer cuadro completo.
        return bool(self.link and not self.alive(now) and
                    (now - self.since < 8000 or now - self.keyframe < self.wait + self.extra + 1500))

    def second(self, now, passed):
        frames, size = self.count
        self.count = [0, 0]
        self.worst = self.worst[1:] + [0]
        self.missed = self.missed[1:] + [0]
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
            if self.got - self.told >= min(self.window // 2, 128 << 10):
                self.ack()
        except (ValueError, IndexError, KeyError, TypeError, struct.error):
            self.reason = 'rtmp'
            self.transport.abort()

    def ack(self):
        """Confirmar también un cuadro a medias si el emisor espera antes de seguir."""
        if self.got != self.told and self.step == 2:
            self.told = self.got
            self.control(3, struct.pack('!I', self.got & 0xFFFFFFFF))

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


class Searches:
    """Mientras una antena sale a buscar otras redes deja de oír la suya, y el video de las cámaras se para segundos. El sistema lo hace solo
    cada tantos minutos, y más seguido con poca señal. Aquí se anota cuándo pasa y, si lo pediste, se evita mientras hay cámaras por ahí.
    Va en su propio hilo: si el kernel tarda en contestar, el video no espera."""
    def __init__(self):
        self.going, self.done = {}, collections.deque(maxlen=20)        # {antena: desde cuándo}, (antena, desde, hasta, si se evitó)
        self.busy = lambda: ()          # las direcciones de la Box por las que entra video ahora mismo
        self.avoid = self.ready = False     # si pediste evitarlo, y si de verdad está escuchando
        self.total = 0                  # cuántas hubo con cámaras en esa antena
        self.stubborn = set()           # las antenas que no saben dejarlo
        self.told, self.next = set(), float('-inf')
        self.fresh, self.lost = collections.deque(maxlen=50), collections.deque(maxlen=6)

    def listen(self):
        """Si no se puede, simplemente no se anota."""
        while True:
            try:
                with Radio(b'scan', b'mlme') as events, Radio() as orders:
                    self.ready = True
                    for what, index, more in events.heard():
                        if what == Radio.LEFT:
                            self.left(index, more)
                        else:
                            self.hear(what, index, orders)
            except (OSError, LookupError, StopIteration, struct.error):
                self.ready = False
                time.sleep(60)

    @staticmethod
    def name(index):
        with contextlib.suppress(OSError):
            return socket.if_indextoname(index)

    @staticmethod
    def linked(device):
        """Sigue conectada a su red. Si la perdió tiene que buscarla: eso nunca se evita."""
        try:
            with open('/sys/class/net/%s/carrier' % device) as f:
                return f.read().strip() == '1'
        except OSError:
            return False

    def feeds(self, device, here):
        """¿Entra video por esa antena? Con dos en la misma red puede entrar por cualquiera."""
        net = here.get(device, '').rpartition('.')[0]
        return bool(net and any(ip.rpartition('.')[0] == net for ip in self.busy()))

    def hear(self, what, index, orders):
        now, device = ms(), self.name(index)
        if not device:
            return
        if what != Radio.SEARCHES:
            began, spared = self.going.pop(device, (None, False))
            if began is not None:
                self.done.append((device, began, now, spared and what == Radio.CUT))
                self.fresh.append(self.done[-1])
            return
        if not self.linked(device) or not self.feeds(device, places()):
            return
        self.total += 1
        self.going[device] = now, False
        if self.avoid and device not in self.stubborn:
            try:
                orders.stop(index)
                self.going[device] = now, True
            except OSError as e:
                if e.errno == errno.EOPNOTSUPP:
                    self.stubborn.add(device)

    WHY = {2: 'la conexión ya no valía', 3: 'se salió', 4: 'llevaba rato sin oírla', 5: 'ya no cabe', 6: 'la desconoció', 7: 'la desconoció',
           8: 'se salió', 14: 'falló la clave', 15: 'falló la clave', 16: 'falló la clave'}

    def left(self, index, more):
        """Una antena se quedó sin su red. Quién la soltó dice dónde está la falla."""
        device = self.name(index)
        if device:
            code = struct.unpack('=H', more.get(54, bytes(2))[:2])[0]
            who = 'la sacó el aparato que da el WiFi' if 71 in more else 'la soltó la Belabox: dejó de oír el WiFi' if code == 4 else 'la soltó la Belabox'
            why = self.WHY.get(code) if 71 in more else None
            self.lost.append('%s se salió de su WiFi: %s (%s)' % (antenna(device), who, (why + ', ' if why else '') + 'motivo %d' % code))

    def during(self, begin, end):
        """Las que coinciden con ese rato: [(antena, cuánto duró)]."""
        spans = [(d, a, b) for d, a, b, _ in list(self.done)] + [(d, a, end) for d, (a, _) in list(self.going.items())]
        return [(antenna(d), b - a) for d, a, b in spans if a <= end and b >= begin - 300]

    def news(self, now):
        """Lo que hay que anotar ahora: la primera en cuanto pasa, y de ahí un resumen cada cinco minutos."""
        lines = ['%s no sabe dejar de buscar otras redes' % antenna(d) for d in sorted(self.stubborn - self.told)]
        self.told |= self.stubborn
        while self.lost:
            lines.append(self.lost.popleft())
        if self.fresh and now >= self.next:
            groups = {}
            while self.fresh:
                device, began, end, spared = self.fresh.popleft()
                groups.setdefault((device, spared), []).append(end - began)
            for (device, spared), spans in sorted(groups.items()):
                often = '' if len(spans) == 1 else ' (%d veces)' % len(spans)
                lines.append(antenna(device) + (' iba a buscar otras redes y se evitó' if spared else
                                              ' salió a buscar otras redes %.1f s' % (max(spans) / 1000)) + often)
            self.next = now + 300000
        return lines


def gateways(file='/proc/net/route'):
    """{antena: el aparato que le da el WiFi}: con el teléfono de hotspot, es el teléfono."""
    found = {}
    with contextlib.suppress(OSError, ValueError, IndexError):
        with open(file) as f:
            for line in f.readlines()[1:]:
                name, to, by = line.split()[:3]
                if to == '00000000' and by != to:
                    found.setdefault(name, socket.inet_ntoa(struct.pack('=I', int(by, 16))))
    return found


class Detours:
    """Se para el video de una cámara y hay que saber en qué tramo. Por cada antena de la Box que está en ese WiFi se le pregunta a la cámara
    y al aparato que da la red. Con eso se distingue si falló la antena, el hotspot o la cámara.
    Si la que falló es la antena y otra de la Box está en el mismo WiFi, esa toma su lugar: contesta desde ahora por la misma dirección.
    La cámara sigue mandando por la conexión que ya tenía, sin volver a prenderse. Solo se hace si lo pediste, y con el video ya parado.
    Va en su propio hilo: preguntar tarda, y el video de las demás no espera. No cambia ningún archivo; al reiniciar la Box no queda nada."""
    TABLE, LATE, AGAIN, KEEP = 7789, 400, 1000, 60000
    ROUND = .35             # segundos que se espera cada respuesta

    def __init__(self):
        self.links = lambda: ()     # [(cámara, dirección de la Box, la de la cámara, cuándo se oyó)] de las que mandan video
        self.allowed = False
        self.over = {}              # {(dirección de la Box, cámara): (antena que la atiende, última vez que hizo falta)}
        self.added = set()          # solo los /32 temporales que puso este proceso
        self.changing = threading.Lock()
        self.next, self.stuck = {}, {}      # {(dirección de la Box, cámara): (desde cuándo no manda, desde cuándo ya contesta)}
        self.found = collections.deque(maxlen=20)       # (desde, hasta, qué tramo falló)
        self.fresh = collections.deque(maxlen=20)       # para la bitácora
        self.total = 0
        self.guests, self.staying, self.signal, self.when = guests, staying, {}, 0      # {cámara: cómo llega} al WiFi que crea la Box, y cuándo se vio

    def run(self):
        self.sweep()
        while True:
            time.sleep(.2)
            try:
                self.turn()
                if ms() - self.when >= 3000:
                    self.when = ms()
                    here = {x[2] for x in self.links()}
                    self.signal = {k: v for k, v in {**self.signal, **self.guests()}.items() if k in here} if here else {}
            except Exception as e:      # sin esto las cámaras siguen como siempre
                log('Relevo de antenas: %s: %s' % (type(e).__name__, e), 'Relevo de antenas: %s' % type(e).__name__)
                time.sleep(5)

    def sweep(self):
        """Lo que haya quedado de antes, si este proceso se cerró de golpe."""
        with contextlib.suppress(OSError, subprocess.SubprocessError, ValueError):
            kept = [line.split() for line in self.show('rule', 'show', 'table', str(self.TABLE))]
            here = [line.split() for line in self.show('route', 'show', 'table', str(self.TABLE))]
            routes = {w[0].split('/')[0]: w[w.index('dev') + 1] for w in here if 'dev' in w}
            aliases = {(w[1], w[3]) for w in (row.split() for row in self.show('-o', '-4', 'addr', 'show'))
                       if len(w) > 3 and 'noprefixroute' in w}
            for w in kept:
                if 'from' in w and 'to' in w:
                    own = w[w.index('from') + 1].split('/')[0]
                    device = routes.get(w[w.index('to') + 1].split('/')[0])
                    if (device, own + '/32') not in aliases:
                        continue
                    ip('addr', 'del', own + '/32', 'dev', device, must=False)
            for _ in kept:
                ip('rule', 'del', 'lookup', str(self.TABLE), must=False)
            ip('route', 'flush', 'table', str(self.TABLE), must=False)

    @staticmethod
    def show(*args):
        r = subprocess.run(['/usr/bin/ip', *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           universal_newlines=True, timeout=5)
        return r.stdout.splitlines()

    def turn(self):
        now, links = ms(), list(self.links())
        for key, (device, used) in list(self.over.items()):
            if any(x[1:3] == key for x in links):
                self.over[key] = device, now
            elif now - used > self.KEEP:
                self.undo(key)
        for kept in (self.next, self.stuck):
            for key in [k for k in kept if not any(k == x[1:3] for x in links)]:
                del kept[key]
        # Con dos paradas a la vez, ninguna espera a que se resuelva la otra.
        going = [threading.Thread(target=self.watch, args=(now, *x), daemon=True) for x in links if x[1:3] in self.stuck or now - x[3] >= self.LATE]
        for one in going:
            one.start()
        for one in going:
            one.join()

    def watch(self, now, name, own, peer, heard):
        key = own, peer
        late, answered = self.stuck.get(key, (heard, None))
        if heard != late:
            del self.stuck[key]         # ya volvió a mandar
            if answered and heard - answered >= 1000:
                self.found.append((late, heard, 'La cámara ya contestaba y tardó otros %.1f s en mandar' % ((heard - answered) / 1000)))
        elif now - heard >= self.LATE and now >= self.next.get(key, 0):
            try:
                if self.solve(name, own, peer, heard):
                    answered = answered or ms()
            except (OSError, RuntimeError, subprocess.SubprocessError, LookupError, ValueError) as e:       # las cámaras siguen como siempre
                log('Relevo de antenas: %s: %s' % (type(e).__name__, e), 'Relevo de antenas: %s' % type(e).__name__)
            self.stuck[key], self.next[key] = (heard, answered), ms() + self.AGAIN

    def around(self, own, peer):
        """({conexión de la Box en la red de la cámara: su dirección}, la que tiene [own], por la que se le contesta)."""
        near, home, net = {}, None, peer.rpartition('.')[0]
        for line in self.show('-o', '-4', 'addr', 'show'):
            w = line.split()
            address, _, size = w[3].partition('/')
            if size != '32':
                home = w[1] if address == own else home
                if address.rpartition('.')[0] == net:
                    near.setdefault(w[1], address)
        out = next(iter(self.show('route', 'get', peer, 'from', own)), '').split()
        return near, home, out[out.index('dev') + 1] if 'dev' in out else None

    def solve(self, name, own, peer, heard):
        """Regresa si la cámara contesta por donde está entrando."""
        near, home, out = self.around(own, peer)
        mine = self.over.get((own, peer), (home,))[0]
        if not near:
            return False        # viene de otra red
        doors = {d: g for d, g in gateways().items() if d in near and g.rpartition('.')[0] == peer.rpartition('.')[0] and g != peer}
        up = {d: a for d, a in near.items() if Searches.linked(d)}
        cam, door = self.ask(up, peer, doors)
        if cam and mine in up and not {mine, out} <= cam:       # una respuesta se puede perder: se confirma antes de mover nada
            for old, new in zip((cam, door), self.ask(up, peer, doors)):
                old |= new
        if not any((own, peer, heard) == x[1:] for x in self.links()):
            return False        # mientras tanto volvió a llegar
        self.found.append((heard, ms(), (None if cam else self.gone(peer)) or self.verdict(mine, out, up, cam, door, doors)))
        if self.allowed and cam and len(near.keys() | {mine, out}) > 1:
            best = mine if mine in cam else sorted(cam)[0]
            if best != mine or out not in cam:
                self.move(own, peer, best)
                self.total += 1
                self.fresh.append('%s sigue por la antena %s: %s dejó de alcanzarla' % (
                    name, antenna(best), antenna(next((d for d in (mine, out) if d and d != best), 'la otra'))))
            else:
                self.greet(own, peer, best)
        return mine in cam and out in cam

    def gone(self, peer):
        """Una cámara en el WiFi que crea la Box no contesta: si sigue ahí, con cuánta señal, o si se salió."""
        device, mac, level = self.signal.get(peer, (None,) * 3)
        here = device and self.staying(device)
        if here is not None and device:
            text = 'La cámara no contestaba' if mac in here else 'La cámara se salió del WiFi de la Belabox'
            level = here.get(mac) or level
            return text + (' (su última señal: %d dBm)' % level if level else '')

    @staticmethod
    def verdict(mine, out, up, cam, door, doors):
        """Qué tramo falló, en palabras."""
        if mine in cam:
            return 'La cámara sí contestaba' if out in cam else 'Se le contestaba por %s, que no la alcanzaba' % antenna(out or 'otro lado')
        said = 'La antena %s ' % antenna(mine) if mine else 'La antena por la que entraba '
        if mine not in up:
            return said + 'se quedó sin WiFi' + (' y %s sí alcanzaba a la cámara' % antenna(sorted(cam)[0]) if cam else '')
        if cam:
            return said + 'no alcanzaba a la cámara y %s sí' % antenna(sorted(cam)[0])
        if door:
            return 'El hotspot contestaba y la cámara no' if mine in door else said + 'no alcanzaba el hotspot y %s sí' % antenna(sorted(door)[0])
        return 'La Belabox no alcanzaba ni al hotspot ni a la cámara' if doors else 'La cámara no contestaba'

    def ask(self, up, peer, doors):
        """(antenas por las que contesta la cámara, antenas por las que contesta quien da el WiFi). Se pregunta como el sistema busca a
        cualquier vecino de la red: contesta el aparato mismo, tenga o no algo que decir."""
        asked = [(d, peer) for d in up] + [(d, doors[d]) for d in up if d in doors]
        for device, to in asked:
            ip('neigh', 'change', to, 'dev', device, 'nud', 'probe', must=False)
            self.touch(up[device], device, to)
        got, end = set(), time.monotonic() + self.ROUND
        while time.monotonic() < end and len(got) < len(asked):
            time.sleep(.05)
            for to in {t for _, t in asked}:
                for line in self.show('neigh', 'show', 'to', to):
                    w = line.split()
                    if 'dev' in w and w[-1] == 'REACHABLE':
                        got.add((w[w.index('dev') + 1], to))
        return {d for d, to in asked if to == peer and (d, to) in got}, {d for d, to in asked if to != peer and (d, to) in got}

    @staticmethod
    def touch(own, device, to):
        """Un paquete que nadie espera, solo para que el sistema tenga que preguntar quién es [to]."""
        with contextlib.suppress(OSError), socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.setblocking(False)
            s.sendmsg([b''], [(socket.IPPROTO_IP, 8, struct.pack('=i4s4x', socket.if_nametoindex(device), socket.inet_aton(own)))], 0, (to, 9))    # IP_PKTINFO

    def move(self, own, peer, device):
        """Lo que la cámara le manda a [own] ahora entra y se contesta por [device]."""
        # Las comprobaciones de las dos cámaras corren en paralelo. Solo al
        # cambiar rutas se comparte estado, incluso la misma dirección temporal.
        with self.changing:
            before = self.over.get((own, peer))
            if self.around(own, peer)[1] != device:
                if ip('addr', 'add', own + '/32', 'dev', device, 'noprefixroute', must=False):
                    self.added.add((own, device))
                elif not any(own + '/32' in row.split() for row in self.show('-o', '-4', 'addr', 'show', 'dev', device)):
                    raise RuntimeError('No se pudo preparar la dirección temporal del relevo')
            try:
                ip('route', 'replace', peer + '/32', 'dev', device, 'table', str(self.TABLE))
                if not before:
                    try:
                        ip('rule', 'add', 'from', own, 'to', peer, 'lookup', str(self.TABLE), 'pref', '90')
                    except (OSError, RuntimeError, subprocess.SubprocessError):
                        self.restore(peer)
                        raise
                self.over[own, peer] = device, ms()
            finally:
                self.release(own, device)
            if before and before[0] != device:
                self.release(own, before[0])
        self.greet(own, peer, device)

    def greet(self, own, peer, device):
        """La cámara aprende por qué antena se llega a [own] cuando le preguntan desde ahí. Por WiFi esas preguntas se pierden: van tres."""
        for _ in range(3):
            ip('neigh', 'del', peer, 'dev', device, must=False)
            self.touch(own, device, peer)
            time.sleep(.1)

    def undo(self, key):
        own, peer = key
        device, _ = self.over.pop(key)
        ip('rule', 'del', 'from', own, 'to', peer, 'lookup', str(self.TABLE), must=False)
        self.restore(peer)
        self.release(own, device)

    def restore(self, peer):
        # Una cámara puede reconectar a otra dirección antes de que venza la anterior.
        other = max(((used, d) for k, (d, used) in self.over.items() if k[1] == peer), default=None)
        if other:
            ip('route', 'replace', peer + '/32', 'dev', other[1], 'table', str(self.TABLE), must=False)
        else:
            ip('route', 'del', peer + '/32', 'table', str(self.TABLE), must=False)

    def release(self, own, device):
        if (own, device) in self.added and not any(k[0] == own and d == device for k, (d, _) in self.over.items()):
            ip('addr', 'del', own + '/32', 'dev', device, must=False)
            self.added.discard((own, device))

    def during(self, begin, end):
        """Qué tramo falló en ese rato, y si la cámara tardó en reaccionar."""
        texts = [text for a, b, text in list(self.found) if a <= end and b >= begin]
        first = next((x for x in texts if not x.startswith('La cámara ')), None) or next((x for x in texts if 'se salió' in x), texts[0] if texts else None)
        last = next((x for x in texts if 'tardó' in x), None)
        return '. '.join(x for x in (first, last if last != first else None) if x)

    def news(self):
        while self.fresh:
            yield self.fresh.popleft()


class Stops:
    """Cada vez que deja de llegar video: a cuáles cámaras, cuánto y si en ese momento la Box andaba buscando redes. Con eso se sabe si
    falló una cámara, el hotspot o la antena de la Box."""
    LEAST, REST, EVERY = 1000, 2500, 15000

    def __init__(self, searches, where=lambda begin, end: None):
        self.searches, self.where, self.spans, self.next = searches, where, [], float('-inf')

    def add(self, name, begin, end):
        if end - begin >= self.LEAST:
            self.spans.append((begin, end, name))
            del self.spans[:-40]

    def look(self, now, others):
        """Lo que hay que anotar ahora, o None. [others]: cuántas cámaras están mandando."""
        if self.spans and now >= self.next and now - self.spans[-1][1] >= self.REST:
            groups = []
            for begin, end, name in sorted(self.spans):
                if groups and begin <= groups[-1][1]:
                    groups[-1][1] = max(groups[-1][1], end)
                else:
                    groups.append([begin, end, {}])
                names = groups[-1][2]
                names[name] = max(names.get(name, 0), end - begin)
            self.spans, self.next = [], now + self.EVERY
            begin, end, names = max(groups, key=lambda g: (len(g[2]), g[1] - g[0]))
            text = '%s de llegar video de %s' % ('Dejó a la vez' if len(names) > 1 else 'Dejó',
                                                 ' y '.join('%s %.1f s' % (n, much / 1000) for n, much in sorted(names.items())))
            if len(names) == 1 and others > 1:
                text += ', ahora llega video de al menos otra cámara'
            if len(groups) > 1:
                text += ' (y otra%s)' % (' vez' if len(groups) == 2 else 's %d veces' % (len(groups) - 1))
            found = self.searches.during(begin, end)
            if found:
                text += '. En ese momento buscaba otras redes: ' + ' y '.join('%s (%.1f s)' % (d, much / 1000) for d, much in found)
            elif self.searches.ready:
                text += '. La Belabox no registró búsquedas en ese lapso'
            where = self.where(begin, end)
            return text + ('. ' + where if where else '')


class Clock:
    """La hora del video que se le manda a BELABOX sigue de corrido aunque se corte la señal o se vuelva a abrir este programa.
    Si regresara a cero, su lector acomoda la imagen y la voz cada una por su lado, y la voz queda corrida en cada corte."""
    LONG, EVERY = 600000, 60000     # después de tanto rato sin señal ya es otro directo, y cada cuánto se apunta que sigue

    def __init__(self):
        folder = os.environ.get('STATE_DIRECTORY')
        self.path, self.boot, self.last = folder and os.path.join(folder, 'reloj'), this_boot(), None
        self.saved, self.writer = (None, float('-inf')), None
        try:
            with open(self.path or '', encoding='ascii') as f:
                boot, *last = f.read(100).split()
            if boot == self.boot and len(last) == 2:
                self.last = tuple(map(float, last))
        except (OSError, ValueError):
            pass

    def resume(self, now):
        last = self.last
        if not last or not last[0] <= last[1] <= now < last[1] + self.LONG:
            last = (now, now)
        self.keep(last[0], now)
        return last[0]

    def keep(self, epoch, now):
        self.last = epoch, now
        if self.path and (epoch != self.saved[0] or now - self.saved[1] >= self.EVERY) and not (self.writer and self.writer.is_alive()):
            self.saved = self.last
            # La tarjeta de memoria puede tardar: aparte, para que el video no la espere.
            self.writer = threading.Thread(target=self.save, args=('%s %r %r' % (self.boot, epoch, now),), daemon=True)
            with contextlib.suppress(RuntimeError):
                self.writer.start()

    def save(self, text):
        try:
            with open(self.path + '.tmp', 'w', encoding='ascii') as f:
                f.write(text)
            os.replace(self.path + '.tmp', self.path)
        except OSError:
            pass                    # sin esto todo sigue, solo que un reinicio vuelve a empezar en cero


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


# ---------- El recuadro ----------

def outline(shape, rounded, shrink=0, w=960, h=540):
    """Qué tanto se ve de cada punto del recuadro (0 a 255), renglón por renglón. `shrink`: el mismo contorno, más adentro."""
    side = w if shape == 'original' else h
    left, right, top, bottom = (w - side) / 2 + shrink, (w + side) / 2 - shrink, shrink, h - shrink
    r = max((h / 2 if shape == 'circulo' else 0.09 * h if rounded else 0) - shrink, 0)
    made, rows = {}, []
    for y in range(h):
        deep = max(top + r - (y + 0.5), (y + 0.5) - (bottom - r), 0)
        if y + 0.5 < top or y + 0.5 > bottom:
            deep = None
        if deep not in made:
            row = bytearray(w)
            if deep is not None:
                cut = r - max(r * r - deep * deep, 0) ** 0.5
                a, b = left + cut, right - cut
                first, last = math.ceil(a), math.floor(b)
                if last > first:
                    row[first:last] = b'\xff' * (last - first)
                    if first > a:
                        row[first - 1] = int(255 * (first - a))
                    if b > last:
                        row[last] = int(255 * (b - last))
            made[deep] = bytes(row)
        rows.append(made[deep])
    return rows


def frame_of(shape, rounded, w=960, h=540):
    """El borde blanco: el contorno menos el mismo contorno un poco más adentro."""
    made, out = {}, []
    for a, b in zip(outline(shape, rounded, 0, w, h), outline(shape, rounded, 0.016 * h, w, h)):
        if (a, b) not in made:
            row = bytearray(b'\0\xeb\x80\x80' * w)          # blanco, en el formato en que se mezcla (AYUV)
            row[::4] = bytes(x - y if x > y else 0 for x, y in zip(a, b))
            made[a, b] = bytes(row)
        out.append(made[a, b])
    return b''.join(out)


def place(conf):
    """(x, y, ancho, alto) en centésimas de la pantalla. Son las mismas cuentas que hace TQ Live, para que quede igual."""
    size = min(max(conf['tam'], 10), 100)
    wide = size if conf['forma'] == 'original' else size * 9 / 16
    corner = conf['esq']
    if corner:
        x = min(2.5, 100 - wide) if corner[1] == 'i' else max(100 - wide - 2.5, 0)
        y = min(40 / 9, 100 - size) if corner[0] == 'a' else max(100 - size - 40 / 9, 0)
    else:
        x, y = (100 - wide) * conf['x'] / 1000, (100 - size) * conf['y'] / 1000
    return x - (size - wide) / 2, y, size, size    # el cuadrado y el círculo son el centro de una imagen completa


class Gst:
    """Lo mínimo de GStreamer, la biblioteca de video que ya usa BELABOX, llamada directo: así no se instala nada."""
    def __init__(self):
        import ctypes as c
        P, S, I, U, U64, N = c.c_void_p, c.c_char_p, c.c_int, c.c_uint, c.c_uint64, c.c_size_t
        self.c, self.g, self.app, self.o, self.v = c, *(c.CDLL('lib%s-%s.so.0' % x) for x in (('gstreamer', '1.0'), ('gstapp', '1.0'), ('gobject', '2.0'), ('gstvideo', '1.0')))
        for lib, name, back, *args in (
                (self.g, 'gst_object_unref', None, P), (self.g, 'gst_init', None, P, P), (self.g, 'gst_element_factory_find', P, S), (self.g, 'gst_element_factory_make', P, S, S),
                (self.g, 'gst_parse_launch', P, S, P), (self.g, 'gst_bin_get_by_name', P, P, S), (self.g, 'gst_element_set_state', I, P, I),
                (self.g, 'gst_buffer_new_allocate', P, P, N, P), (self.g, 'gst_buffer_fill', N, P, N, S, N), (self.g, 'gst_buffer_get_size', N, P),
                (self.g, 'gst_buffer_extract', N, P, N, P, N), (self.g, 'gst_buffer_copy_region', P, P, I, N, N),
                (self.g, 'gst_buffer_n_memory', U, P), (self.g, 'gst_buffer_peek_memory', P, P, U),
                (self.g, 'gst_memory_map', I, P, P, I), (self.g, 'gst_memory_unmap', None, P, P),
                (self.g, 'gst_caps_from_string', P, S), (self.g, 'gst_caps_to_string', P, P), (self.g, 'gst_mini_object_unref', None, P),
                (self.g, 'gst_sample_get_buffer', P, P), (self.g, 'gst_sample_get_caps', P, P), (self.g, 'gst_sample_get_segment', P, P),
                (self.g, 'gst_segment_to_running_time', U64, P, I, U64), (self.g, 'gst_structure_from_string', P, S, P),
                (self.g, 'gst_element_get_bus', P, P), (self.g, 'gst_element_get_base_time', U64, P), (self.g, 'gst_bus_timed_pop_filtered', P, P, U64, I),
                (self.g, 'gst_message_parse_error', None, P, P, P), (self.g, 'g_free', None, P),
                (self.app, 'gst_app_src_set_caps', None, P, P), (self.app, 'gst_app_src_push_buffer', I, P, P),
                (self.app, 'gst_app_sink_try_pull_sample', P, P, U64), (self.o, 'g_object_class_find_property', P, P, S),
                (self.v, 'gst_video_format_from_string', I, S), (self.v, 'gst_video_info_set_format', I, P, I, U, U),
                (self.v, 'gst_video_info_from_caps', I, P, P), (self.v, 'gst_buffer_get_video_meta', P, P),
                (self.v, 'gst_video_resampler_method_get_type', N), (self.v, 'gst_video_converter_new', P, P, P, P),
                (self.v, 'gst_video_converter_frame', None, P, P, P), (self.v, 'gst_video_converter_free', None, P),
                (self.v, 'gst_video_blend', I, P, P, I, I, c.c_float)):
            f = getattr(lib, name)
            f.restype, f.argtypes = back, args
        self.g.gst_init(None, None)
        self.v.gst_video_resampler_method_get_type()
        self.kinds = {k: self.v.gst_video_format_from_string(k.encode()) for k in ('NV12', 'NV21', 'I420', 'AYUV')}
        self.makers = {}

    def has(self, name):
        factory = self.g.gst_element_factory_find(name.encode())
        if factory:
            self.g.gst_object_unref(factory)
        return bool(factory)

    def knobs(self, name, **values):
        """Los ajustes que esa pieza sí tiene, para no fallar con otra versión de ella."""
        if name not in self.makers:
            self.makers[name] = self.g.gst_element_factory_make(name.encode(), None)
        e = self.makers[name]
        kind = self.c.cast(e, self.c.POINTER(self.c.c_void_p))[0] if e else None
        return ' '.join([name] + ['%s=%s' % (k.replace('_', '-'), v) for k, v in values.items()
                                  if kind and self.o.g_object_class_find_property(kind, k.replace('_', '-').encode())])

    def failure(self, message=None, error=None):
        class Error(self.c.Structure):
            _fields_ = [('domain', self.c.c_uint32), ('code', self.c.c_int), ('text', self.c.c_char_p)]
        if message:
            error = self.c.c_void_p()
            self.g.gst_message_parse_error(message, self.c.byref(error), None)
        return self.c.cast(error, self.c.POINTER(Error)).contents.text.decode('utf-8', 'replace') if error else ''

    # Un GstBuffer es público y no cambia entre versiones: sus banderas van en el byte 16 y su hora en el 72.
    def stamp(self, b, at, order=None):
        self.c.c_uint64.from_address(b + 72).value = at
        self.c.c_uint64.from_address(b + 80).value = at if order is None else order
        return b

    def when(self, b):
        return self.c.c_uint64.from_address(b + 72).value

    def buffer(self, data):
        b = self.g.gst_buffer_new_allocate(None, len(data), None)
        self.g.gst_buffer_fill(b, 0, data, len(data))
        return b

    def read(self, b):
        data = self.c.create_string_buffer(self.g.gst_buffer_get_size(b))
        self.g.gst_buffer_extract(b, 0, data, len(data))
        return data.raw

    @contextlib.contextmanager
    def view(self, b, image, write=False):
        """Los puntos de un cuadro, directo en la memoria donde lo dejó el chip, sin copiarlo."""
        c, box = self.c, self.c.create_string_buffer(256)       # GstMapInfo
        memory = self.g.gst_buffer_peek_memory(b, 0) if self.g.gst_buffer_n_memory(b) == 1 else None
        if not memory or not self.g.gst_memory_map(memory, box, 3 if write else 1):
            raise RuntimeError('no se pudo abrir un cuadro')
        try:
            meta = self.v.gst_buffer_get_video_meta(b)
            if meta:        # GstVideoMeta: dónde empieza cada plano (byte 48) y cuánto mide cada renglón (80)
                image.offsets[:], image.strides[:] = (c.c_size_t * 4).from_address(meta + 48), (c.c_int * 4).from_address(meta + 80)
            yield image.at(c.c_void_p.from_buffer(box, 16).value)
        finally:
            self.g.gst_memory_unmap(memory, box)


class Image:
    """Una imagen en memoria, como la entiende GStreamer (GstVideoFrame, que es público y no cambia entre versiones)."""
    def __init__(self, gst, kind=None, w=0, h=0, caps=None):
        c, self.gst = gst.c, gst
        self.raw = c.create_string_buffer(2048)
        if not (gst.v.gst_video_info_from_caps(self.raw, caps) if caps else gst.v.gst_video_info_set_format(self.raw, gst.kinds[kind], w, h)):
            raise RuntimeError('imagen rara')
        self.w, self.h = c.c_int.from_buffer(self.raw, 16).value, c.c_int.from_buffer(self.raw, 20).value
        self.size = c.c_size_t.from_buffer(self.raw, 24).value
        self.offsets, self.strides = (c.c_size_t * 4).from_buffer(self.raw, 72), (c.c_int * 4).from_buffer(self.raw, 104)
        self.data = (c.c_void_p * 4).from_buffer(self.raw, 184)
        self.kind = next((k for k, v in gst.kinds.items() if v == c.c_int.from_address(c.c_void_p.from_buffer(self.raw).value).value), None)
        if (w and (w, h) != (self.w, self.h)) or not 0 < self.w <= self.strides[0]:
            raise RuntimeError('esta versión de GStreamer es distinta')
        self.fd = None

    def at(self, base):
        for i in range(4):
            self.data[i] = base + self.offsets[i]
        return self

    def part(self, x, y, w, h):
        """Un pedazo de la misma imagen (todo en pares)."""
        p = Image(self.gst, self.kind, w, h)
        p.strides[:] = self.strides
        p.data[0] = self.data[0] + y * self.strides[0] + x * (4 if self.kind == 'AYUV' else 1)
        if self.kind != 'AYUV':
            p.data[1] = self.data[1] + y // 2 * self.strides[1] + x
        return p


class Rga:
    """El achicador del chip, por la biblioteca que Rockchip ya dejó en la placa (librga). Le quita ese trabajo al procesador.
    Es opcional: solo se usa si se pidió con `sudo tq-link chip`. Si se queja o su imagen no coincide, se sigue con el procesador."""
    KINDS = {'NV12': 0xa00, 'NV21': 0xe00}      # los números de rga.h
    MARK = '/var/cache/tq-recuadro/chip'

    def __init__(self, gst, pc=None):
        c, self.pc, self.fails = gst.c, pc, 0

        class Buffer(c.Structure):      # rga_buffer_t: solo se pasa de una función a otra. Más grande que en cualquier versión
            _fields_ = [('raw', c.c_uint64 * 64)]

        class Rect(c.Structure):
            _fields_ = [(k, c.c_int) for k in ('x', 'y', 'w', 'h')]
        P, I = c.c_void_p, c.c_int
        self.c, self.g, self.rect, self.none = c, gst.g, Rect, Buffer()
        try:
            lib = c.CDLL(pc or 'librga.so.2')
            self.virtual, self.file, self.why, self.run = (getattr(lib, k) for k in ('wrapbuffer_virtualaddr_t', 'wrapbuffer_fd_t', 'imStrError_t', 'improcess'))
            lib = c.CDLL('libgstallocators-1.0.so.0')
            self.shared, self.number = lib.gst_is_dmabuf_memory, lib.gst_dmabuf_memory_get_fd
        except (OSError, AttributeError) as e:
            raise RuntimeError('no está completa la biblioteca (%s)' % str(e)[:80])
        for f, back, *args in ((self.virtual, Buffer, P, I, I, I, I, I), (self.file, Buffer, I, I, I, I, I, I), (self.why, c.c_char_p, I),
                               (self.run, I, Buffer, Buffer, Buffer, Rect, Rect, Rect, I), (self.shared, I, P), (self.number, I, P),
                               (self.g.gst_memory_get_sizes, c.c_size_t, P, P, P)):
            f.restype, f.argtypes = back, args

    def fd(self, b):
        """El número con que el chip conoce la memoria de un cuadro suyo."""
        if self.pc:
            return -1
        memory, offset = self.g.gst_buffer_peek_memory(b, 0), self.c.c_size_t()
        if self.g.gst_buffer_n_memory(b) != 1 or not self.shared(memory):
            return None
        self.g.gst_memory_get_sizes(memory, self.c.byref(offset), None)
        return None if offset.value else self.number(memory)

    def tidy(self, image):
        """¿Está acomodada como la necesita? Renglones de 16 en 16, el color justo después de la luz y todo en pares."""
        wide = image.strides[0]
        return (image.kind in self.KINDS and wide % 16 == 0 and image.strides[1] == wide and image.offsets[1] % (2 * wide) == 0
                and image.offsets[1] >= wide * image.h and image.offsets[0] == 0 and not (image.w % 2 or image.h % 2))

    def fits(self, source, target, places):
        a, b = places
        return bool(source.fd is not None and target.data[0] % 64 == 0
                    and source.kind == target.kind and self.tidy(source) and self.tidy(target)
                    and b == (0, 0, target.w, target.h)         # con bandas negras, que lo haga el procesador
                    and min(a[2], b[2]) >= 128 and min(a[3], b[3]) >= 64
                    and all(b[i] <= 6 * a[i] and a[i] <= 6 * b[i] for i in (2, 3)))

    def resize(self, source, target, places):
        shape = [(x.w, x.h, x.strides[0], x.offsets[1] // x.strides[0], self.KINDS[x.kind]) for x in (source, target)]
        code = self.run(self.file(source.fd, *shape[0]) if source.fd >= 0 else self.virtual(source.data[0], *shape[0]),
                        self.virtual(target.data[0], *shape[1]), self.none, self.rect(*places[0]), self.rect(*places[1]), self.rect(), 1 << 19)
        if code <= 0:
            raise RuntimeError('código %d, %s' % (code, (self.why(code) or b'').decode(errors='replace').strip()[:100]))


def unlike(c, a, b):
    """Qué tan distintas son dos imágenes del mismo tamaño, por zonas. Cada escalador deja el detalle a su manera, pero el tono de
    cada parte tiene que ser el mismo. También dice si la imagen tiene de dónde comparar."""
    far, seen = 0, []
    for plane, tall, step in ((0, a.h, 1), (1, a.h // 2, 2)):
        for zone in range(8):
            rows = range(tall * zone // 8, tall * (zone + 1) // 8, max(tall // 48, 1))
            both = [[c.string_at(x.data[plane] + y * x.strides[plane], a.w) for y in rows] for x in (a, b)]
            for part in range(8):
                left, right = (a.w * k // 16 * 2 for k in (part, part + 1))
                for first in range(step):
                    one, two = (sum(sum(row[left + first:right:step]) for row in x) / (len(rows) * (right - left) / step) for x in both)
                    far = max(far, abs(one - two))
                    if not plane:
                        seen.append(two)
    return far, max(seen) - min(seen) > 24


class Line:
    """Una fila de piezas de GStreamer: por un lado entra y por el otro sale."""
    def __init__(self, gst, text, caps=None, before_start=None):
        error, self.gst, self.on = gst.c.c_void_p(), gst, True
        self.line = gst.g.gst_parse_launch(text.encode(), gst.c.byref(error))
        if not self.line or error:
            raise RuntimeError(gst.failure(error=error) or 'no se pudo armar')
        self.source, self.sink = (gst.g.gst_bin_get_by_name(self.line, x) for x in (b'entra', b'sale'))
        self.bus = gst.g.gst_element_get_bus(self.line)
        if caps:
            self.caps(caps)
        if before_start:
            before_start(self.sink)
        if not gst.g.gst_element_set_state(self.line, 4):
            raise RuntimeError(self.trouble() or 'no arrancó')

    def caps(self, text):
        caps = self.gst.g.gst_caps_from_string(text.encode())
        self.gst.app.gst_app_src_set_caps(self.source, caps)
        self.gst.g.gst_mini_object_unref(caps)

    def push(self, b):
        if self.gst.app.gst_app_src_push_buffer(self.source, b) != 0 and self.on:
            raise RuntimeError(self.trouble() or 'no acepta cuadros')

    def pull(self, seconds):
        sample = self.gst.app.gst_app_sink_try_pull_sample(self.sink, int(seconds * 1e9))
        return Shot(self.gst, sample) if sample else None

    def trouble(self):
        m = self.gst.g.gst_bus_timed_pop_filtered(self.bus, 0, 2)
        return self.gst.failure(m) or 'error' if m else None

    def passed(self, name):
        """¿Ya pasó algún cuadro por esa pieza (un «identity»)?"""
        g, text = self.gst, self.gst.c.c_char_p()
        e = g.g.gst_bin_get_by_name(self.line, name.encode())
        if not e:
            return False
        g.o.g_object_get(g.c.c_void_p(e), b'last-message', g.c.byref(text), None)
        g.g.gst_object_unref(e)
        return (text.value or b'').startswith(b'chain')          # también anota los avisos, que no son video

    def rendered(self):
        """Solo para las salidas directas. Contar lo aceptado por el destino, no lo enviado a appsrc."""
        g = self.gst
        stats = g.base.gst_base_sink_get_stats(self.sink)
        count = g.c.c_uint64()
        if not stats:
            raise RuntimeError('sin estadísticas de salida')
        try:
            if not g.g.gst_structure_get_uint64(stats, b'rendered', g.c.byref(count)):
                raise RuntimeError('sin contador de salida')
            return count.value
        finally:
            g.g.gst_structure_free(stats)

    def close(self):
        """Aparte, porque una pieza atorada puede tardar en soltarse."""
        if not self.on:
            return
        self.on = False
        threading.Thread(target=self._stop, daemon=True).start()

    def _stop(self):
        self.gst.g.gst_element_set_state(self.line, 1)

    def __del__(self):
        # _stop, watch y pace conservan la referencia mientras usan estos objetos.
        if not self.on:
            for ptr in filter(None, (self.source, self.sink, self.bus, self.line)):
                self.gst.g.gst_object_unref(ptr)


class Shot:
    """Un cuadro que entregó una fila. Su memoria regresa al chip en cuanto nadie lo usa."""
    def __init__(self, gst, sample):
        self.gst, self.sample, self.buffer = gst, sample, gst.g.gst_sample_get_buffer(sample)
        self.at = gst.when(self.buffer) / 1e6

    def image(self):
        return Image(self.gst, caps=self.gst.g.gst_sample_get_caps(self.sample))

    def __del__(self):
        self.gst.g.gst_mini_object_unref(self.sample)


PIECE = struct.Struct('!cBdI')       # qué es, de qué lugar, a qué hora va (ms), cuánto mide


# ---------- Salida directa opcional ----------

PROGRAM = '/run/tq-programa'
CANVAS = 'video/x-raw,format=NV12,width=1920,height=1080,framerate=30/1,interlace-mode=progressive,colorimetry=bt709,pixel-aspect-ratio=1/1'
FRAME, SLOTS = 1920 * 1080 * 3 // 2, 6      # lo que mide un cuadro del lienzo y cuántos caben entre el mezclador y el relevo
PCM = 'audio/x-raw,format=S16LE,rate=48000,channels=2,layout=interleaved'


def direct_mode():
    # Solo lo decide el servicio local. Las órdenes de red nunca contienen rutas ni tuberías de GStreamer.
    mode = os.environ.get('TQ_VIRTUAL')
    return mode if mode in ('memoria', 'v4l2') else None


def direct_plugins(g, mode, chip=False):
    """Comprueba las dos mitades del enlace antes de cambiar el perfil de BELABOX.
    `chip`: también las piezas de Rockchip. Solo existen para quien puede abrir el chip, y el relevo no puede ni las usa."""
    decoder = next((x for x in ('avdec_aac', 'faad', 'fdkaacdec') if g.has(x)), None)
    names = ['appsrc', 'appsink', 'h264parse', 'aacparse', 'audioconvert', 'audioresample', 'shmsink', 'shmsrc',
             'queue', 'identity', 'volume', 'voaacenc', 'mpegtsmux', 'h265parse']
    if mode == 'v4l2':
        names += ['v4l2sink', 'v4l2src']
        if not os.path.exists('/dev/video42') or not os.path.isdir('/sys/devices/virtual/video4linux/video42'):
            raise RuntimeError('falta la cámara virtual /dev/video42')
        with open('/sys/devices/virtual/video4linux/video42/name', encoding='utf-8') as f:
            if f.read().strip() != 'TQ Link':
                raise RuntimeError('video42 no es la cámara virtual de TQ Link')
    if chip:
        names += ['mppvideodec', 'mpph265enc', 'textoverlay']
    missing = [n for n in names if not g.has(n)]
    if not decoder:
        missing.append('decodificador AAC')
    if missing:
        raise RuntimeError('faltan ' + ', '.join(missing))
    c = g.c
    g.base = c.CDLL('libgstbase-1.0.so.0')
    g.base.gst_base_sink_get_stats.argtypes = [c.c_void_p]
    g.base.gst_base_sink_get_stats.restype = c.c_void_p
    g.g.gst_structure_get_uint64.argtypes = [c.c_void_p, c.c_char_p, c.POINTER(c.c_uint64)]
    g.g.gst_structure_get_uint64.restype = c.c_int
    g.g.gst_structure_free.argtypes = [c.c_void_p]
    g.g.gst_structure_free.restype = None
    return decoder


def direct_profile(mode, folder=PROGRAM):
    """Perfil de entrada para belacoder. Los nombres de las piezas son parte de su interfaz."""
    def source(name):
        return 'shmsrc socket-path=%s/%s is-live=true do-timestamp=true' % (folder, name)
    video = source('video') + ' ! ' + CANVAS
    if mode == 'v4l2':
        video = ('v4l2src device=/dev/video42 ! ' + CANVAS + ' ! identity name=ptsfixup signal-handoffs=true'
                 ' ! identity drop-buffer-flags=GST_BUFFER_FLAG_DROPPABLE')
    # Liberar pronto los cuadros compartidos, incluso si el codificador se atrasa.
    return (video + ' ! identity name=v_delay signal-handoffs=true ! '
            'textoverlay name=overlay text="" valignment=top halignment=right font-desc="Monospace, 5" ! '
            'queue leaky=downstream max-size-buffers=2 ! mpph265enc name=venc_bps gop=60 zero-copy-pkt=0 qp-max=51 ! '
            'h265parse config-interval=-1 ! queue ! mux.\n' +
            source('audio') + ' ! ' + PCM + ' ! identity name=a_delay signal-handoffs=true ! volume volume=1.0 ! '
            'audioconvert ! voaacenc bitrate=128000 ! aacparse ! queue ! mux.\n'
            'mpegtsmux name=mux ! appsink name=appsink')


def cleanup_program(folder=PROGRAM, shm='/dev/shm'):
    """ExecStopPost. Si el mezclador muere, shmsink puede dejar su memoria reservada."""
    import stat
    try:
        with open(os.path.join(folder, 'pid'), encoding='ascii') as f:
            pid = int(f.read(16))
    except (OSError, ValueError):
        return
    if pid <= 0:
        return
    for name in os.listdir(shm):
        if re.fullmatch(r'shmpipe\.%5d\. *[0-9]+' % pid, name):
            path = os.path.join(shm, name)
            try:
                info = os.lstat(path)
                if stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid():
                    os.unlink(path)
            except FileNotFoundError:
                pass


def adts(config, raw):
    """Un cuadro AAC-LC de la DJI, con su frecuencia y número de canales, para aacparse."""
    n = len(raw) + 7
    if len(config) != 2 or not raw or n > 8191 or not quiet(b'\xaf\0' + config):
        return None
    rate = (config[0] & 7) * 2 + (config[1] >> 7)
    channels = (config[1] >> 3) & 15
    return bytes((255, 241, 64 | rate << 2, channels << 6 | n >> 11, n >> 3 & 255, (n & 7) << 5 | 31, 252)) + raw


class Program:
    """NV12 sin recomprimir y sonido PCM continuo. El codificador final pertenece a BELABOX.
    `owner` es el programa que la sostiene (Keeper)."""
    # Cuánto se puede atrasar o adelantar la voz de la imagen, en ms, antes de acomodarla. Menos de eso no se nota en los labios.
    LATE, EARLY, STALE = 60, 45, 150
    jump = None      # el pedazo desde el que tú cambiaste el ajuste: ese sí entra a su hora exacta, sin tolerancia

    def __init__(self, owner, mode):
        self.owner, self.frames = owner, collections.deque(maxlen=64)
        self.last, self.missed, self.slips, self.holes = None, 2, 0, 0      # lo último que sonó, turnos seguidos sin voz y la cuenta
        g = self.gst = owner.gst
        decoder = direct_plugins(g, mode)
        folder = PROGRAM
        with open(os.path.join(folder, 'pid'), 'w', encoding='ascii') as f:
            f.write(str(os.getpid()))
        self.muted = False
        self.readers = {'audio': set()}
        self.callbacks = []  # GObject conserva los punteros, Python debe conservar las funciones
        if mode == 'memoria':
            self.readers['video'] = set()

        def sink(name, capacity):
            return ('shmsink name=sale sync=false async=false wait-for-connection=false enable-last-sample=false '
                    'perms=384 socket-path=%s/%s shm-size=%d' % (folder, name, capacity))
        # El máximo protege frente a un consumidor lento. Sin lector, shmsink sigue aceptando cuadros.
        start = 'appsrc name=entra is-live=true format=time block=true max-bytes=%d ! '
        video = ('v4l2sink name=sale device=/dev/video42 io-mode=rw sync=false async=false enable-last-sample=false'
                 if mode == 'v4l2' else sink('video', 6 * FRAME + 65536))
        self.video = Line(g, start % (2 * FRAME) + video, CANVAS,
                          self.monitor('video') if mode == 'memoria' else None)
        self.audio = Line(g, start % 16384 + 'aacparse ! ' + decoder + ' ! audioconvert ! audioresample ! ' +
                          PCM + ' ! ' + sink('audio', 512 * 1024),
                          'audio/mpeg,mpegversion=4,stream-format=adts', self.monitor('audio'))
        self.video.rendered()
        self.audio.rendered()

    def monitor(self, name):
        """El destino local acepta imágenes aunque belacoder aún no las lea. Distinguir esos casos."""
        g, clients = self.gst, self.readers[name]
        c = g.c
        callback = c.CFUNCTYPE(None, c.c_void_p, c.c_int, c.c_void_p)
        connect = g.o.g_signal_connect_data
        connect.argtypes = [c.c_void_p, c.c_char_p, callback, c.c_void_p, c.c_void_p, c.c_int]
        connect.restype = c.c_ulong

        def watch(sink):
            for signal, update in ((b'client-connected', clients.add), (b'client-disconnected', clients.discard)):
                fn = callback(lambda _, fd, data, change=update: change(fd))
                self.callbacks.append(fn)
                if not connect(sink, signal, fn, None, None, 0):
                    raise RuntimeError('no se pudo comprobar el lector de ' + name)
        return watch

    def receive(self, at, body, fresh=False):
        if self.owner.covered:
            return
        if fresh:
            self.jump = at
        config, raw = body[:2], body[2:]
        data = adts(config, raw)
        if not data:
            if not self.muted:
                self.owner.note('audio incompatible con la salida directa, se mantiene silencio')
            self.muted = True
            return
        self.muted = False
        self.frames.append((at, config, data))

    def pick(self, target):
        """El pedazo de voz que toca, o None si no hay.
        Una vez que empieza a hablar, van uno tras otro aunque su hora baile. La hora la marca la imagen grande, y una cámara de
        29.97 cuadros la va corriendo 33 ms de ida y vuelta: perseguirla quitaba pedazos y metía silencios, que se oyen como tronidos.
        Solo si ya se alejó de más se salta o se repite uno, que es lo que menos se nota."""
        row = self.frames
        if self.owner.covered:
            row.clear()
            self.missed, self.jump = 2, None
            return None
        if self.jump is not None and row and row[0][0] >= self.jump:
            self.missed, self.jump = max(self.missed, 2), None
        if self.missed < 2 and row and -self.STALE <= row[0][0] - target < -self.LATE and len(row) > 1:
            row.popleft()
            self.slips += 1
        if self.missed > 1 or row and row[0][0] < target - self.LATE:
            while len(row) > 1 and row[1][0] <= target:
                row.popleft()
        if row and target - self.STALE <= row[0][0] <= target + (self.EARLY if self.missed < 2 else 0):
            self.missed, self.last = 0, row.popleft()
            return self.last
        if row and row[0][0] < target:
            row.popleft()
        self.missed += 1
        self.slips += self.missed == 1
        self.holes += self.missed == 2
        return self.last if self.missed == 1 else None

    def sound(self):
        """Un reloj propio para el audio. Respetar la espera de la imagen y cubrir los huecos con silencio."""
        due, config = ms(), QUIET[2:]
        began, total = due, 0
        while True:
            now = ms()
            if due > now:
                time.sleep((due - now) / 1000)
            due = max(due, ms() - 40)
            _, config, data = self.pick(due - self.owner.delay) or (0, config, None)
            silence, duration = quiet(b'\xaf\0' + config)
            b = self.gst.buffer(data or adts(config, silence[2:]))
            self.audio.push(self.gst.stamp(b, int((due - began) * 1e6)))
            total += 1
            due += duration
            if total % 50 == 0:
                error = self.audio.trouble()
                if error:
                    raise RuntimeError(error)


class Keeper:
    """El relevo de la salida directa, en su propio programa (tq-salida.service). BELABOX se conecta a este y no al mezclador.
    Si el mezclador truena, se atora o se vuelve a abrir, desde aquí siguen saliendo la última imagen y silencio, y el codificador
    no se entera: sin esto cada falla del mezclador le cerraba la entrada a BELABOX y cortaba el directo.
    Casi no hace nada, para que casi nada le pueda fallar: no toca el chip ni entiende de cámaras."""
    HOLD, GAP, STEP = 20000, 120, 1000 / 30       # cuánto sostiene sin mezclador y cuánto espera antes de repetir

    def __init__(self, gst, mode):
        self.gst, self.mode, self.delay = gst, mode, 65
        self.fresh, self.lock = queue.Queue(SLOTS * 2), threading.Lock()
        self.program = self.peer = self.last = self.stale = None
        self.dark, self.turn = [], 0            # con lo que se tapa
        self.sent, self.seen = collections.deque(), ms()
        self.covered = self.shaded = False      # tapado: lo que se pidió y lo que ya salió

    def note(self, text):
        print(text, file=sys.stderr, flush=True)
        self.say(b'N', text.encode())

    def say(self, kind, body=b'', slot=0, peer=None):
        with self.lock:
            if self.peer and peer in (None, self.peer):
                try:
                    # Sin esperar: un mezclador pasmado deja de leer y no debe detener la salida.
                    self.peer.sendmsg([PIECE.pack(kind, slot, 0, len(body)) + body], [], socket.MSG_DONTWAIT)
                except OSError:
                    pass            # ya se fue: su hilo lo nota al leer

    def guard(self, job, *args):
        try:
            job(*args)
        except BaseException as e:
            if not isinstance(e, RuntimeError):
                import traceback
                traceback.print_exc()
            self.note('Salida directa: %s' % (str(e)[:160] or type(e).__name__))
            os._exit(1)             # systemd lo abre limpio

    def serve(self, door):
        """Atiende a un mezclador a la vez. El que llega sustituye al anterior."""
        while True:
            peer, _ = door.accept()
            peer.settimeout(5)
            try:
                data, extra, _, _ = peer.recvmsg(PIECE.size, 256)
                fds = [fd for level, kind, raw in extra if (level, kind) == (socket.SOL_SOCKET, socket.SCM_RIGHTS)
                       for fd in struct.unpack('%di' % (len(raw) // 4), raw[:len(raw) // 4 * 4])]
                try:
                    if len(data) != PIECE.size or len(fds) != 1 or os.fstat(fds[0]).st_size != SLOTS * FRAME:
                        raise ValueError
                    room = mmap.mmap(fds[0], SLOTS * FRAME)
                finally:
                    for fd in fds:
                        os.close(fd)
            except (OSError, ValueError):
                peer.close()
                continue
            peer.settimeout(None)
            with self.lock:
                old, self.peer = self.peer, peer
            if old:
                with contextlib.suppress(OSError):
                    old.shutdown(socket.SHUT_RDWR)
            threading.Thread(target=self.guard, args=(self.listen, peer, room), daemon=True).start()

    def listen(self, peer, room):
        def hear(n):
            data = b''
            while len(data) < n:
                more = peer.recv(n - len(data))
                if not more:
                    raise ConnectionError
                data += more
            return data
        try:
            while True:
                kind, slot, at, n = PIECE.unpack(hear(PIECE.size))
                if n > 65536 or slot >= SLOTS:
                    raise ConnectionError
                body = hear(n)
                if peer is not self.peer:
                    return
                if kind == b'V':
                    self.delay = at
                    self.fresh.put((peer, slot, room))
                elif kind == b'A' and self.program:
                    self.program.receive(at, body, bool(slot))
                elif kind == b'T':
                    # Aquí y no en el mezclador: así sigue tapado aunque ese truene o se vuelva a abrir.
                    if self.covered and not slot:
                        self.seen, self.stale = ms(), self.last     # la que quedó de antes ya no se enseña
                    self.covered = bool(slot)
                elif kind == b'X':
                    print('Salida directa: terminó', file=sys.stderr, flush=True)
                    os._exit(0)         # ya no hay qué mostrar: que BELABOX lo sepa y entre tu pantalla de espera
        except OSError:
            pass
        finally:
            with self.lock:
                if self.peer is peer:
                    self.peer = None
            peer.close()

    def open(self):
        self.program = Program(self, self.mode)
        for job in (self.program.sound, self.confirm):
            threading.Thread(target=self.guard, args=(job,), daemon=True).start()
        print('Salida directa 1080p30 por ' + self.mode, file=sys.stderr, flush=True)

    def push(self, tag):
        """Entrega la última imagen. Se manda la misma memoria con otra hora: nunca se modifica después de salir."""
        g, picture = self.gst, self.last
        covered = self.covered or picture is self.stale
        if covered:
            self.turn = (self.turn + 1) % Cover.MANY
            if len(self.dark) < Cover.MANY:             # uno por cuadro, para no detener la salida
                self.turn = len(self.dark)
                self.dark.append(g.buffer(Cover.raw(self.turn)))
            picture = self.dark[self.turn]
        self.sent.append(tag)
        send = g.g.gst_buffer_copy_region(picture, 15, 0, 2 ** 64 - 1)
        self.program.video.push(g.stamp(send, int((ms() - self.began) * 1e6)))
        self.shaded = covered

    def confirm(self):
        """Cuenta los cuadros entregados al dispositivo o a memoria, incluso sin espectador."""
        p, done, audio, heard, previous, told, counted = self.program, 0, 0, ms(), None, (None, None, None), float('-inf')
        while True:
            reading, shaded = {k: bool(v) for k, v in p.readers.items()}, self.shaded
            if ms() - counted > 1000:
                counted, voice = ms(), (p.slips, p.holes)
            if (reading, self.peer, shaded, voice) != (previous, *told):
                if reading != previous:
                    print('Lectores locales. ' + ', '.join(k + (' conectado' if v else ' sin lector') for k, v in reading.items()),
                          file=sys.stderr, flush=True)
                previous, told = reading, (self.peer, shaded, voice)
                self.say(b'J', json.dumps({'lectores': reading, 'tapado': shaded, 'sonido': {'ajustes': voice[0], 'huecos': voice[1]}}).encode())
            count, sent = p.video.rendered(), p.audio.rendered()
            if sent != audio:
                audio, heard = sent, ms()
            elif ms() - heard > 3000:
                raise RuntimeError('audio de la salida directa detenido')
            while done < count and self.sent:
                tag = self.sent.popleft()
                done += 1
                if tag:
                    self.say(b'P', slot=tag[1], peer=tag[0])
            time.sleep(.008)

    def run(self, door):
        threading.Thread(target=self.guard, args=(self.serve, door), daemon=True).start()
        told, due, held = float('-inf'), None, 0
        while True:
            now = ms()
            if now - told > 2000:
                told = now
                beat()
            try:
                wait = 1000 if not self.last else self.GAP if due is None else due - now
                peer, slot, room = self.fresh.get(timeout=max(wait, 1) / 1000)
            except queue.Empty:
                if not self.last:
                    continue
                now = ms()
                if now - self.seen > self.HOLD and not self.covered:
                    self.note('Salida directa: %d s sin imágenes nuevas, se suelta la señal' % (self.HOLD / 1000))
                    os._exit(0)
                held += 1
                due = max(due or now, now - self.STEP) + self.STEP
                self.push(None)
            else:
                if peer is not self.peer:
                    continue        # de un mezclador que ya se fue
                if not self.program:
                    self.began = ms()
                    self.open()
                c, g = self.gst.c, self.gst.g
                b = g.gst_buffer_new_allocate(None, FRAME, None)
                g.gst_buffer_fill(b, 0, c.cast(c.addressof(c.c_char.from_buffer(room, slot * FRAME)), c.c_char_p), FRAME)
                old, self.last, self.seen = self.last, b, ms()
                if old:
                    g.gst_mini_object_unref(old)
                if held:
                    print('Salida directa: sostuvo %.1f s mientras volvía el mezclador' % (held * self.STEP / 1000), file=sys.stderr, flush=True)
                due, held = None, 0
                self.push((peer, slot))
            error = self.program.video.trouble()
            if error:
                raise RuntimeError(error)


def keeper():
    """Lo abre systemd solo cuando se eligió la salida directa."""
    mode = direct_mode()
    if not mode:
        sys.exit('La salida directa no está elegida')
    gst = Gst()
    direct_plugins(gst, mode)
    path = os.path.join(PROGRAM, 'entrada')
    with contextlib.suppress(FileNotFoundError):
        os.remove(path)
    door = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    door.bind(path)
    os.chmod(path, 0o600)
    door.listen(2)
    k = Keeper(gst, mode)
    k.guard(k.run, door)


class Relay:
    """Del lado del mezclador: le pasa cada cuadro al relevo por memoria compartida y espera su confirmación."""
    def __init__(self, mixer):
        self.mixer, self.lock, self.wrong = mixer, threading.Lock(), None
        self.free = queue.Queue()
        for i in range(SLOTS):
            self.free.put(i)
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(3)
        try:
            self.sock.connect(os.path.join(PROGRAM, 'entrada'))
        except OSError:
            raise RuntimeError('la salida directa no abre')
        self.sock.settimeout(None)
        fd = os.memfd_create('tq-salida')
        try:
            os.ftruncate(fd, SLOTS * FRAME)
            self.room = mmap.mmap(fd, SLOTS * FRAME)
            self.sock.sendmsg([PIECE.pack(b'H', 0, 0, 0)], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack('i', fd))])
        finally:
            os.close(fd)
        c = mixer.gst.c
        self.base = c.addressof(c.c_char.from_buffer(self.room))

    def say(self, kind, slot=0, at=0.0, body=b''):
        with self.lock:
            self.sock.sendall(PIECE.pack(kind, slot, at, len(body)) + body)

    def push(self, b):
        """Se queda con el cuadro, como Line.push. Si el relevo no ha soltado ninguno se salta este: el reloj de la mezcla no espera."""
        m, g = self.mixer, self.mixer.gst.g
        try:
            slot = self.free.get(timeout=.1)
            g.gst_buffer_extract(b, 0, self.base + slot * FRAME, FRAME)
        except queue.Empty:
            with m.turn:
                m.submitted.pop()
            return
        finally:
            g.gst_mini_object_unref(b)
        self.say(b'V', slot, m.wait + m.drift)

    def receive(self, at, body, fresh=False):
        self.say(b'A', int(fresh), at, body)

    def cover(self, on):
        self.say(b'T', int(on))

    def finish(self):
        self.say(b'X')

    def trouble(self):
        return self.wrong

    def confirm(self):
        """Solo cuenta lo que el relevo ya entregó."""
        m, reading = self.mixer, None

        def hear(n):
            data = b''
            while len(data) < n:
                more = self.sock.recv(n - len(data))
                if not more:
                    raise RuntimeError('se cerró la salida directa')
                data += more
            return data
        while True:
            kind, slot, _, n = PIECE.unpack(hear(PIECE.size))
            body = hear(n)
            if kind == b'J':
                m.say(b'J', body)
                before, reading = reading, json.loads(body)['lectores']
                if reading == before:
                    continue
                m.note('Lectores locales. ' + ', '.join(k + (' conectado' if v else ' sin lector') for k, v in reading.items()))
            elif kind == b'N':
                m.note(body.decode(errors='replace')[:160])
            elif kind == b'P':
                with m.turn:
                    at, big, small = m.submitted.popleft()
                    m.progress(big, small, ms())
                    m.written += 1
                self.free.put(slot)
                m.say(b'P', struct.pack('!II', big[0], small[0] if small else 0), m.base + at)


class Local:
    """En modo directo, Studio ya manda el video de cada cámara al mezclador. Aquí solo falta su voz."""
    def __init__(self, studio):
        self.studio, self.on, self.wrong = studio, True, None

    def send(self, kind, at, body):
        s = self.studio
        if kind == 8 and body[1] == 1 and s.voiced and s.inset.awake and s.inset.link:
            fresh, s.jump = s.jump, False
            s.inset.link.send(b'A', int(fresh), s.epoch + at, s.voiced[2:4] + body[2:])

    def close(self):
        self.on = False
        self.studio.lost(self)


def heat():
    """La parte más caliente de la Belabox, en °C."""
    top = 0
    for i in range(12):
        try:
            with open('/sys/class/thermal/thermal_zone%d/temp' % i) as f:
                top = max(top, int(f.read()) // 1000)
        except (OSError, ValueError):
            break
    return top or None


def fast_cores():
    """El procesador tiene núcleos rápidos y lentos. Esto trabaja en los rápidos."""
    try:
        speed = {}
        for i in os.sched_getaffinity(0):
            with open('/sys/devices/system/cpu/cpu%d/cpu_capacity' % i) as f:
                speed[i] = int(f.read())
        fast = {i for i, v in speed.items() if v > 0.8 * max(speed.values())}
        if 2 <= len(fast) < len(speed):
            os.sched_setaffinity(0, fast)
    except (OSError, ValueError):
        pass


class Ready:
    """Una imagen ya preparada en memoria propia: el cuadro grande limpio, o el chiquito con su forma y su borde."""
    def __init__(self, at, shape, image, room, eye, spare=None):
        self.at, self.shape, self.image, self.room, self.spare = at, shape, image, room, spare
        self.who, self.gen = eye.i, eye.gen

    def __del__(self):
        if self.spare is not None:
            self.spare.append((self.image, self.room))      # su memoria sirve para otra


class Eye:
    """El búfer de red ya lo hace Studio con video comprimido.
    El chip presta pocos cuadros: aquí solo se retiene el más reciente. Los demás se copian en cuanto salen y esperan su hora en `row`."""
    def __init__(self, i):
        self.i, self.inbox, self.queued = i, queue.Queue(180), 0
        self.line, self.gen, self.ready = None, 0, 0
        self.latest = None
        self.row, self.over, self.slack, self.rest = collections.deque(maxlen=14), collections.deque(maxlen=150), 0, 0
        self.last = self.late = self.decoded = 0
        self.config, self.top, self.floor = None, 0, float('-inf')      # con qué se abrió, lo último que se le pidió y desde dónde vale
        self.pending, self.since, self.born = 0, 0, 0
        self.blind, self.repair = False, None   # espera un cuadro completo, petición de reparación de esta sesión
        self.mended = collections.deque(maxlen=4)
        self.came = collections.deque(maxlen=200)

    def plan(self, late, most):
        """Cuánto más se le espera para que salga pareja, según lo peor de los últimos cinco segundos. Sube de golpe y baja de a poco."""
        self.over.append(late)
        goal = min(max(max(self.over), 0), most)
        self.slack = goal if goal > self.slack else max(goal, min(self.slack, most) - 2)

    def take(self, shape, target, step):
        """El cuadro que toca. Cada uno sale una vez y en orden; solo se salta alguno si ya se juntó más de un cuadro de atraso."""
        found, target = None, target - self.slack
        while self.row:
            x = self.row[0]
            if x.shape == shape:
                if x.at > (target - step if found else target + step / 2):
                    break
                found = x
            self.row.popleft()
        return found


class Mixer:
    """Una decodificación por cámara y un reloj independiente para la salida.
    Las imágenes originales son de sólo lectura. Cada una se copia al salir del chip (la grande) o se achica (la del recuadro),
    y espera su hora en memoria propia: así ninguna de las dos pierde cuadros aunque lleguen disparejos.
    J configura, C empieza una sesión, V y G llevan video, X retira una cámara y Z avisa que se terminó.
    Con RTMP, Studio puede volver a la cámara directa. En modo virtual se conserva el lector al reparar una entrada."""
    GLIDE, FADE = 0.24, 0.15
    PATIENCE = 185, 350         # lo más que se espera por un WiFi disparejo, en milisegundos: a la grande y a la chica
    STEP = 1000 / 30
    TRIES = 7                   # cuántas veces se mide cada manera de achicar

    def __init__(self, sock):
        self.sock, self.lock, self.turn = sock, threading.Lock(), threading.Condition()
        self.program = self.rga = None
        self.main, self.inset, self.look, self.trip, self.fade = -1, -1, None, None, 0
        self.eyes = [Eye(i) for i in range(Inset.SLOTS)]
        self.tools, self.clean, self.stamp, self.shape = {}, None, None, None
        self.spare, self.swap, self.waited = collections.deque(maxlen=5), float('-inf'), False
        self.drift = 0      # cuánto más vieja es la grande que se ve; con eso se marca su hora, para que la voz le quede
        self.late = self.made = self.fresh = self.asked = self.written = 0
        self.painted, self.sent = None, -1
        self.submitted = collections.deque(maxlen=90)
        self.big_frame = self.small_frame = None
        self.big_gaps, self.small_gaps = Pauses(), Pauses()
        self.small = self.incoming_small = 0
        self.protect = False
        self.slow = self.smooth = 0
        self.spent = {'junta': [], 'copia': [], 'achica': []}
        self.crew = concurrent.futures.ThreadPoolExecutor(4)

    def say(self, kind, body, at=0.0):
        with self.lock:
            self.sock.sendall(PIECE.pack(kind, 0, at, len(body)) + body)

    def hear(self, n):
        data = b''
        while len(data) < n:
            try:
                more = self.sock.recv(n - len(data))
            except ConnectionError:
                more = b''
            if not more:
                os._exit(0)          # se fue quien lo pidió. Sin despedirse: una pieza de video atorada no debe detener la salida
            data += more
        return data

    def build(self, m):
        self.chip, self.size, self.wait = m.get('modo') != 'copia', tuple(m['lienzo']), m['latencia']
        mode = direct_mode()
        if mode != m.get('virtual') or mode and self.size != (1920, 1080):
            raise RuntimeError('el servicio y el mezclador usan perfiles distintos')
        if not self.chip:
            os.environ['GST_MPP_NO_RGA'] = '1'      # que el codificador tampoco use la parte del chip que falló
        # Si el chip se queja, se guarda aquí para decir por qué. El archivo no deja rastro: se borra en cuanto queda abierto.
        path = '/tmp/tq-recuadro-%d' % os.getpid()
        os.environ.update(GST_DEBUG='1,mpp*:2', GST_DEBUG_NO_COLOR='1', GST_DEBUG_FILE=path)
        self.pc = os.environ.get('TQ_PC')        # para ensayar sin el chip de Rockchip
        g = self.gst = Gst()
        try:
            self.diary = open(path, 'r+', errors='replace')
            os.remove(path)
        except OSError:
            pass
        if mode:
            self.kind, self.base = 'NV12', ms()
            self.hire(m.get('rga'))
            self.out = self.program = Relay(self)
            self.program.cover(m.get('tapado', False))      # antes que cualquier imagen
            self.note('salida directa 1080p30 por ' + mode)
            return
        lost = [x for x in (() if self.pc else ('mppvideodec', 'mpph264enc')) + ('appsrc', 'appsink', 'h264parse') if not g.has(x)]
        if lost:
            # La lista de piezas se guarda. Si una vez se hizo mal, que la próxima se haga de nuevo.
            if os.path.exists(os.environ.get('GST_REGISTRY', '')):
                os.remove(os.environ['GST_REGISTRY'])
            raise RuntimeError('faltan ' + ', '.join(lost))
        self.kind = 'NV12'
        self.hire(m.get('rga'))
        canvas = Image(g, self.kind, *self.size)
        enco = 'videoconvert ! video/x-raw,format=I420 ! x264enc speed-preset=ultrafast tune=zerolatency key-int-max=30 bitrate=8000' if self.pc else \
            g.knobs('mpph264enc', bps=16000000 if self.size[1] > 720 else 9000000, gop=30, zero_copy_pkt=0, qp_max=40)
        self.base = ms()
        self.out = Line(g, 'appsrc name=entra is-live=true format=time block=true max-bytes=%d ! %s ! h264parse config-interval=0 ! '
                        'video/x-h264,stream-format=avc,alignment=au ! appsink name=sale sync=false async=false max-buffers=12 enable-last-sample=false' % (canvas.size * 3, enco),
                        'video/x-raw,format=%s,width=%d,height=%d,framerate=30/1,pixel-aspect-ratio=1/1,interlace-mode=progressive,colorimetry=bt709' % (self.kind, *self.size))

    def hire(self, want):
        """El achicador del chip, solo si se pidió en esta placa y en esta sesión no ha habido fallas."""
        if want and (want == 'prueba' or self.pc or os.path.exists(Rga.MARK)):
            path = os.environ.get('TQ_RGA') if self.pc else None
            if path or not self.pc:
                try:
                    self.rga = Rga(self.gst, path)
                except RuntimeError as e:
                    self.note('achicador del chip: ' + str(e))

    def excuse(self):
        """De qué se quejó el chip al último."""
        if not self.diary:
            return ''
        self.diary.seek(max(self.diary.seek(0, 2) - 6000, 0))
        said = [x.rstrip() for x in self.diary if ' GST_' not in x]
        print(*said[-12:], sep='\n', file=sys.stderr)
        found = [x for x in (re.search(r' (?:WARN|ERROR) +\S+ \S+?:\d+:(\w+:)(?:<[^>]*>)?(.*)', x) for x in said) if x]
        return (found[-1][1] + found[-1][2])[:120] if found else ''

    # --- Lo que entra ---

    def decoder(self, size=None, kind=None):
        if self.pc:
            deco = (self.gst.knobs('avdec_h264', max_threads=1) if self.gst.has('avdec_h264')
                    else 'openh264dec') + ('' if self.gst.has('avdec_h264') and not self.rga else ' ! videoconvert ! video/x-raw,format=NV12')
            if size:
                deco += ' ! videoscale ! videoconvert ! video/x-raw,format=%s,width=%d,height=%d,pixel-aspect-ratio=1/1,colorimetry=bt709' % (kind, *size)
        else:
            deco = self.gst.knobs('mppvideodec', **(dict(zip(('width', 'height'), size), format=kind) if size else {}))
        return Line(self.gst, 'appsrc name=entra is-live=true format=time block=true max-bytes=8388608 ! h264parse ! %s ! appsink name=sale sync=false async=false max-buffers=2 drop=true enable-last-sample=false' % deco,
                    'video/x-h264,stream-format=avc,alignment=au')

    def clear(self, eye, gen=0):
        """Lo pendiente ya no vale: la cámara se fue, o volvió con otra conexión. Su decodificador se queda abierto, porque cerrarlo y
        abrirlo a medio directo tarda y es lo más delicado del chip. Lo que todavía traiga adentro se reconoce por su hora y se tira."""
        with self.turn:
            eye.gen, eye.ready, eye.born = gen, 0, ms()
            eye.floor = eye.last = max(eye.last, eye.top)
            eye.latest, eye.slack, eye.rest = None, 0, 0
            eye.row.clear()
            eye.over.clear()
            eye.pending = eye.since = eye.late = eye.decoded = 0
            eye.blind, eye.repair = False, None
            eye.came.clear()
            if eye.i == self.inset:
                self.stamp = None
            self.turn.notify_all()

    def reset(self, eye, gen=0, line=None, config=None):
        with self.turn:
            self.clear(eye, gen)
            old, eye.line, eye.config = eye.line, line, config
            eye.last, eye.top, eye.floor = 0, 0, float('-inf')
        if old:
            old.close()

    def open(self, eye, gen, config, fresh=False):
        with self.turn:
            reuse = eye.line and eye.line.on and eye.config == config and not fresh and not eye.repair
            if fresh or eye.repair:
                self.rga = None         # algo del chip se atoró: ante la duda, el achicador lo hace el procesador
            if reuse:
                self.clear(eye, gen)    # la misma cámara, igual que antes: sigue desde su próximo cuadro completo
        if reuse:
            self.note('entrada %d, sigue con el mismo decodificador' % eye.i)
            return
        # Un salto o reconexión invalida también lo pendiente a la misma resolución.
        try:
            w, h = picture(config)
        except (ValueError, IndexError, struct.error):
            w, h = self.size
        if w % 2 or h % 2 or not (128 <= w <= 4096 and 128 <= h <= 4096):
            self.reset(eye, gen)        # un tamaño así puede trabar el chip completo: mejor sin esa cámara
            self.note('entrada %d, %dx%d: tamaño fuera de lo normal, no se abre' % (eye.i, w, h))
            return
        same = abs(w * self.size[1] - h * self.size[0]) < 0.02 * w * self.size[1]
        # En el modo de respaldo se pide una sola reducción al hardware.
        # Si no la admite o es video vertical, convert() lo adapta al lienzo.
        line = self.decoder(self.size, self.kind) if self.chip and same else self.decoder()
        line.caps('video/x-h264,stream-format=avc,alignment=au,codec_data=(buffer)' + config.hex())
        self.reset(eye, gen, line, config)
        threading.Thread(target=self.guard, args=(self.watch, eye, line), daemon=True).start()
        self.note('entrada %d, %dx%d para %s de %dx%d' % (eye.i, w, h, self.kind, *self.size))

    def mend(self, eye, why):
        """En RTMP la principal puede salir sin mezclar. En modo virtual reparar también su decodificador
        en el sitio, sin cerrar las conexiones que está leyendo belacoder."""
        while eye.mended and ms() - eye.mended[0] > 60000:
            eye.mended.popleft()
        with self.turn:
            if (eye.i == self.main and not self.program) or not eye.config or len(eye.mended) >= 2:
                raise RuntimeError(why)
        eye.mended.append(ms())
        self.note('entrada %d, %s: se cambia su decodificador' % (eye.i, why))
        self.open(eye, eye.gen, eye.config, True)
        eye.blind = True

    def check_decoder(self, eye, line, gen):
        """El vigilante no espera sitio en la cola. Solo el hilo de esta cámara cambia su decodificador."""
        error = line.trouble()
        with self.turn:
            if eye.line is not line or eye.gen != gen:
                return
            now = ms()
            if eye.repair:
                requested, why, since = eye.repair
                if since is not None and line.on and (not eye.pending or since != eye.since):
                    eye.repair = None
                    return
                if now - requested > 3000:
                    return why           # último recurso, Studio vuelve a la cámara directa
                if now - requested > 500 and line.on:
                    # appsrc puede estar detenido dentro de push. Pasarlo a NULL desbloquea
                    # al hilo que debe atender la petición, sin tocar el otro decodificador.
                    line.close()
                return
            # A 5 o 10 fps esperar 46 cuadros tardaba tanto que se saltaba la reparación local.
            if not error and (eye.pending < 12 or now - eye.since <= 3000):
                return
            why = error or 'decodificador detenido (%s)' % ('principal' if eye.i == self.main else 'secundaria')
            if eye.i == self.main and not self.program:
                return why
            request = (now, why, None if error else eye.since)
            try:
                eye.inbox.put_nowait((b'R', request, b''))
            except queue.Full:
                return why
            eye.repair = request

    def repair_if_needed(self, eye, request):
        with self.turn:
            # Una X, otra C o un fallo en push pudieron adelantarse a esta petición.
            if eye.repair is not request:
                return
            _, why, since = request
            if since is not None and eye.line.on and (not eye.pending or since != eye.since):
                eye.repair = None       # volvió a entregar imágenes por su cuenta
                return
        self.mend(eye, why)

    def feed(self, eye, at, body, old=False):
        if eye.blind and body[0] >> 4 != 1:
            return
        eye.blind = False
        at = max(at - self.base, 0)
        shift = (int.from_bytes(body[2:5], 'big') ^ 0x800000) - 0x800000
        with self.turn:
            now = ms() - self.base
            eye.last = max(at, eye.last + 1)
            pts = max(eye.last + shift, 0)
            eye.top = max(eye.top, pts)
            if not old:
                eye.late = max(eye.late, now - at)
                eye.came.append((pts, now))
            if not eye.pending:
                eye.since = ms()
            eye.pending += 1
        eye.line.push(self.gst.stamp(self.gst.buffer(body[5:]), int(pts * 1e6), int(eye.last * 1e6)))

    def serve(self, eye):
        """Cada cámara tiene su fila: abrir el decodificador de una no detiene a las demás."""
        while True:
            kind, at, body = eye.inbox.get()
            with self.turn:
                eye.queued -= len(body)
            if kind == b'X':
                if eye.repair:
                    self.reset(eye)      # no guardar un decodificador averiado para la próxima conexión
                else:
                    self.clear(eye)
            elif kind == b'C':
                self.open(eye, int(at), body)
            elif kind == b'R':
                self.repair_if_needed(eye, at)
            elif eye.line and eye.line.on:
                try:
                    self.feed(eye, at, body, kind == b'G')
                except RuntimeError as e:
                    self.mend(eye, str(e))

    def watch(self, eye, line):
        try:
            self.prepare(eye, line)
        finally:        # cada conexión estrena hilo: que no deje atrás sus herramientas
            for tool in self.tools.pop(threading.get_ident(), {}).values():
                self.gst.v.gst_video_converter_free(tool)

    def prepare(self, eye, line):
        """Prepara cada cuadro en cuanto sale del chip. Si no alcanza, la propia fila tira los viejos."""
        kit = {}
        while line.on:
            shot = line.pull(0.2)
            with self.turn:
                if eye.line is not line or not line.on:
                    return
                if shot and (not eye.gen or shot.at <= eye.floor):
                    del shot            # de antes de que se fuera
                    continue
                if shot:
                    eye.latest, eye.pending = shot, 0
                    eye.decoded += 1
                    if eye.i == self.main:
                        match = min(eye.came, key=lambda pair: abs(pair[0] - shot.at), default=None)
                        if match and abs(match[0] - shot.at) < 2:
                            self.late = max(self.late, ms() - self.base - match[1])
                # Con la cámara detenida, un cambio de lugar o de forma se prepara con su último cuadro.
                again, shape, gen = not shot, self.wants(eye), eye.gen
                shot = shot or eye.latest
                shown = self.clean if shape == 'grande' else self.stamp
                idle = again and (eye.row or shown and (shown.who, shown.gen, shown.shape) == (eye.i, eye.gen, shape))
                # El tiempo de achicar ya se gastó. Volver a esperar otro tanto
                # dejaba la pequeña en 7 u 8 fps aunque la salida siguiera a 30.
                skip = self.protect and shape != 'grande' and not again and shot and shot.at < eye.rest
                if not shape or idle or not shot or skip:
                    if shot and not again:
                        eye.ready = eye.gen
                        self.turn.notify_all()
                    del shot
                    continue
            began = time.perf_counter()
            made = self.plate(eye, shot, kit) if shape == 'grande' else self.shrink(eye, shot, shape, kit)
            spent = time.perf_counter() - began
            with self.turn:
                if eye.line is not line or not line.on:
                    return
                if eye.gen != gen or self.wants(eye) != shape or shot.at <= eye.floor:
                    # Se intercambiaron, o se reconectó, mientras se convertía. La fila ya corresponde a la otra toma.
                    del shot, made
                    continue
                now, made.gen = ms() - self.base, eye.gen
                made.at = min(shot.at, now + 100)       # con un reloj raro tampoco se queda esperando
                self.spent['copia' if shape == 'grande' else 'achica'].append(spent)
                if shape != 'grande':
                    # En protección se toma aproximadamente uno de cada dos a 30 fps.
                    # Se usa la hora de la imagen, no el final de la conversión.
                    eye.rest = shot.at + self.STEP * 1.5
                if not again and ms() - eye.born > 1500:        # al empezar llega junto lo que estaba guardado: eso no cuenta
                    eye.plan(now - made.at - self.wait + 6, self.PATIENCE[shape != 'grande'])
                eye.row.append(made)
                eye.ready = eye.gen
                self.turn.notify_all()
            del shot, made

    def wants(self, eye):
        """Qué hay que preparar de esta cámara: la grande, la chica con su forma, o nada."""
        return 'grande' if eye.i == self.main else self.shape if eye.i == self.inset else None

    # --- Quién va dónde ---

    def arrange(self, m):
        """Quién va en grande, quién en el recuadro y cómo se ve."""
        look, (x, y, w, h) = (m['forma'], m['redondo'], m['borde']), place(m)
        spot, now = (x + w / 2, y + h / 2), time.monotonic()
        # Se desliza si solo lo moviste. Si cambia de cámara o de forma, aparece en su lugar.
        same = m['inset'] == self.inset and look == self.look and self.trip
        if m['main'] != self.main and self.clean:
            self.swap, self.waited = now, False
        if m['inset'] != self.inset:
            self.stamp = None
        if not self.trip or spot != self.trip[1] or not same:
            self.trip = (self.here(now) if same else spot, spot, now)
        tall = max(round(h * self.size[1] / 200) * 2, 16)
        self.shape = (*look, max(round(w * self.size[0] / 200) * 2, 16) if look[0] == 'original' else tall, tall)
        # El retraso calculado para la pequeña no se hereda al hacerla grande.
        # Tampoco se usa una imagen preparada antes del último intercambio.
        for eye in self.eyes:
            if (eye.i == self.main) != (eye.i == m['main']) or (eye.i == self.inset) != (eye.i == m['inset']):
                eye.row.clear()
                eye.over.clear()
                eye.slack = eye.rest = 0
        self.main, self.inset, self.look = m['main'], m['inset'], look

    def here(self, now):
        a, b, began = self.trip
        t = min(max((now - began) / self.GLIDE, 0), 1)
        t = t * t * (3 - 2 * t)
        return tuple(p + (q - p) * t for p, q in zip(a, b))

    # --- El dibujo ---

    @staticmethod
    def fit(image, target, crop):
        """Qué parte de una va en qué parte de la otra: recortada hasta llenarla, o completa y con bandas negras si no tiene la misma forma."""
        if crop:
            wide = min(image.w, round(image.h * target.w / target.h / 2) * 2)
            return ((image.w - wide) // 4 * 2, 0, wide, image.h), (0, 0, target.w, target.h)
        scale = min(target.w / image.w, target.h / image.h)
        a, b = (round(v * scale / 2) * 2 for v in (image.w, image.h))
        if target.w - a <= 4 and target.h - b <= 4:
            a, b = target.w, target.h       # solo falta por el redondeo: llenarla, sin una rayita negra en la orilla
        return (0, 0, image.w, image.h), ((target.w - a) // 4 * 2, (target.h - b) // 4 * 2, a, b)

    @staticmethod
    def tint(image, target):
        for a, b in ((8, 12), (40, 56), (64, 72)):      # conservar también en las imágenes intermedias que se reutilizan
            target.raw[a:b] = image.raw[a:b]

    def convert(self, image, target, crop=False):
        """Copia una imagen en otra, del tamaño y con los colores de la otra. Con varios núcleos a la vez."""
        self.tint(image, target)
        key = (image.raw[:12], image.raw[40:56], image.raw[64:72], image.w, image.h, target.raw[:8], target.w, target.h, crop)
        mine = self.tools.setdefault(threading.get_ident(), {})        # cada hilo con los suyos: nadie suelta uno que otro está usando
        tool = mine.pop(key, None)
        if not tool:
            conf = 'GstVideoConverter, GstVideoConverter.threads=(uint)4, GstVideoConverter.resampler-method=(GstVideoResamplerMethod)linear'
            box = '%s-x=(int)%d', '%s-y=(int)%d', '%s-width=(int)%d', '%s-height=(int)%d'
            for text, v in zip(box, self.fit(image, target, crop)[not crop]):
                conf += ', GstVideoConverter.' + text % ('src' if crop else 'dest', v)
            tool = self.gst.v.gst_video_converter_new(image.raw, target.raw, self.gst.g.gst_structure_from_string(conf.encode(), None))
            if not tool:
                raise RuntimeError('no se pudo convertir la imagen')
            if len(mine) > 7:
                self.gst.v.gst_video_converter_free(mine.pop(next(iter(mine))))
        mine[key] = tool
        self.gst.v.gst_video_converter_frame(tool, image.raw, target.raw)

    def sheet(self, kind, w, h):
        """Una imagen en memoria propia, acomodada como la pide el chip: al principio de una página y con renglones de 64 en 64."""
        image, wide = Image(self.gst, kind, w, h), -(-w // 64) * 64
        if kind in Rga.KINDS:
            image.strides[0] = image.strides[1] = wide
            image.offsets[1] = wide * h
        room = mmap.mmap(-1, max(image.size, wide * (h + (h + 1) // 2)))
        return image.at(self.gst.c.addressof(self.gst.c.c_char.from_buffer(room))), room

    def prove(self, way, source, target, crop):
        """Antes de confiar en el chip, sus primeras imágenes se comparan con las del procesador."""
        probe, room = self.sheet(target.kind, target.w, target.h)
        self.convert(source, probe, crop)
        far, varied = unlike(self.gst.c, target, probe)
        if far > 16:
            self.rga = None
            raise RuntimeError('su imagen no coincide (%d)' % far)
        way['proof'] += 1 if varied else .1     # una imagen lisa casi no prueba nada

    def bring(self, kit, source, target, crop=False):
        """Achica (o agranda) un cuadro del chip. El chip los deja en memoria sin caché: copiarla de corrido es rápido, pero leerla
        salteado, como hace falta para achicar, le cuesta al procesador muchas veces más. Aquí se mide de cada manera, derecho,
        sobre una copia propia y, si se pidió, con el achicador del chip, y se queda la que convenga en esta placa."""
        key = source.kind, source.w, source.h, target.kind, target.w, target.h, crop
        way = kit.get('way')
        if not way or way['key'] != key:
            # Al intercambiar una toma de 720p con otra de 1080p vuelven a usarse los mismos dos tamaños.
            # Recordar solo las mediciones. Guardar una imagen de cada tamaño agotaría la memoria al arrastrar.
            ways = kit.setdefault('ways', {})
            way = ways.pop(key, None)
            if not way:
                way = {'key': key, 'took': {'derecho': []}, 'best': None, 'proof': 0}
                if key[:3] != key[3:6]:
                    way['took']['copia'] = []
                if self.rga and self.rga.fits(source, target, self.fit(source, target, crop)):
                    way['took']['chip'] = []
            if len(ways) >= 8:
                ways.pop(next(iter(ways)))
            ways[key] = kit['way'] = way
        took, rga = way['took'], self.rga
        if 'chip' in took and not rga:
            del took['chip']
            way['best'] = None
        use = way['best'] or min(took, key=lambda k: len(took[k]))
        began = time.perf_counter()
        spent = None
        if use == 'chip':
            try:
                rga.resize(source, target, self.fit(source, target, crop))
                spent = time.perf_counter() - began
                self.tint(source, target)
                if way['proof'] < 3:
                    self.prove(way, source, target, crop)
            except RuntimeError as e:
                # Este mismo cuadro se hace con el procesador: no se pierde ni se ve mal.
                self.note('achicador del chip: ' + str(e))
                rga.fails += 1
                if rga.fails >= 3:
                    self.rga = None
                del took['chip']
                way['best'], use, spent = None, 'derecho', None
                began = time.perf_counter()
        if use == 'copia':
            try:
                if kit.get('copied') != key[:3]:
                    copy = Image(self.gst, source.kind, source.w, source.h)
                    room = bytearray(copy.size)
                    copy.at(self.gst.c.addressof(self.gst.c.c_char.from_buffer(room)))
                    kit.update(copied=key[:3], room=room, copy=copy)
                self.convert(source, kit['copy'])
                self.convert(kit['copy'], target, crop)
            except (RuntimeError, MemoryError):
                # Probar la copia es opcional. Si falla, todavía se puede reducir directamente este mismo cuadro.
                del took['copia']
                use, way['best'] = 'derecho', None if 'chip' in took else 'derecho'
                self.note('copia intermedia no disponible, se sigue en directo')
        if use == 'derecho':
            self.convert(source, target, crop)
        if way['best'] is None:
            took[use].append(time.perf_counter() - began if spent is None else spent)
            if all(len(x) >= self.TRIES for x in took.values()):
                cost = {k: 1000 * sorted(x)[len(x) // 2] for k, x in took.items()}
                way['best'] = min(cost, key=cost.get)
                if cost.get('chip', 9e9) < 8:
                    way['best'] = 'chip'        # aunque el procesador empate, así queda libre para lo demás
                self.note('de %dx%d a %dx%d, %s' % (source.w, source.h, target.w, target.h, ', '.join(
                    '%s %.1f ms' % ({'copia': 'con copia', 'chip': 'con el chip'}.get(k, k), v) for k, v in cost.items())))
                if way['best'] != 'copia' and not any(w['best'] == 'copia' for w in kit['ways'].values()):
                    for field in ('copied', 'copy', 'room'):
                        kit.pop(field, None)

    def blend(self, below, above, x=0, y=0, clear=1.0):
        """Encima una sobre otra, respetando lo transparente. Por franjas, cada una en un núcleo."""
        step = max(-(-below.h // 8) * 2, 64)
        jobs = [self.crew.submit(self.gst.v.gst_video_blend, below.part(0, at, below.w, min(step, below.h - at)).raw, above.raw, x, y - at, clear)
                for at in range(0, below.h, step)]
        if not all([j.result() for j in jobs]):
            raise RuntimeError('no se pudo dibujar el recuadro')

    def plate(self, eye, shot, kit):
        """La grande, del tamaño de la salida y en memoria propia. El cuadro del chip se suelta enseguida."""
        try:
            image, room = self.spare.pop()
        except IndexError:
            image = Image(self.gst, self.kind, *self.size)
            room = mmap.mmap(-1, image.size)
            image.at(self.gst.c.addressof(self.gst.c.c_char.from_buffer(room)))
        source, rga = shot.image(), self.rga
        with self.gst.view(shot.buffer, source):
            source.fd = rga.fd(shot.buffer) if rga else None
            if source.kind in ('NV12', 'NV21', 'I420') and (rga or (source.w, source.h) != self.size):
                self.bring(kit, source, image)
            else:
                self.convert(source, image)
        return Ready(0, 'grande', image, room, eye, self.spare)

    def shrink(self, eye, shot, shape, kit):
        """El recuadro: chiquito, con su forma y su borde."""
        c, g, (form, rounded, border, w, h) = self.gst.c, self.gst, shape
        if kit.get('shape') != shape:
            ring = bytearray(frame_of(form, rounded, w, h)) if border else None
            kit.update(shape=shape, mask=b''.join(outline(form, rounded, 0, w, h)), ring=ring,
                       top=ring and Image(g, 'AYUV', w, h).at(c.addressof(c.c_char.from_buffer(ring))))
        room = bytearray(4 * w * h)
        small = Image(g, 'AYUV', w, h).at(c.addressof(c.c_char.from_buffer(room)))
        source = shot.image()
        # En 1080p al 30 % convertir y escalar juntos tardaba ~40 ms en la Box.
        # Reducir en el formato original permite usar el escalador de planos.
        # Solo se añade transparencia a los píxeles del tamaño final.
        key = source.kind, source.w, source.h, w, h, form
        if kit.get('scale') != key:
            kit.update(scale=key, mid=None, pixels=None)
            if source.kind in ('NV12', 'NV21', 'I420') and 2 * w * h <= source.w * source.h:
                kit['mid'], kit['pixels'] = self.sheet(source.kind, w, h)
        with g.view(shot.buffer, source):
            source.fd = self.rga.fd(shot.buffer) if self.rga else None
            if kit['mid'] is not None:
                try:
                    self.bring(kit, source, kit['mid'], crop=form != 'original')
                    self.convert(kit['mid'], small)
                except RuntimeError:
                    # Otra versión de GStreamer puede admitir solo la conversión directa.
                    kit['mid'] = kit['pixels'] = None
            if kit['mid'] is None:
                self.convert(source, small, crop=form != 'original')
        room[::4] = kit['mask']
        if border:
            self.blend(small, kit['top'])
        return Ready(0, shape, small, room, eye)

    def paint(self, canvas, stamp, spot, clear):
        """Dibuja el recuadro. Solo se tocan los puntos que ocupa."""
        small, (w, h) = stamp.image, self.size
        x, y = round((spot[0] * w / 100 - small.w / 2) / 2) * 2, round((spot[1] * h / 100 - small.h / 2) / 2) * 2
        a, b, c, d = max(x, 0), max(y, 0), min(x + small.w, w), min(y + small.h, h)
        if c - a < 2 or d - b < 2:
            return
        spot = canvas.part(a, b, c - a, d - b)
        self.blend(spot, small, x - a, y - b, clear)

    def pair(self, main, inset, target, clock):
        """En un intercambio la grande puede estar lista un tic antes que el recuadro."""
        big = main and main.take('grande', target if self.again else float('inf'), self.STEP)
        small = inset and inset.take(self.shape, target, self.STEP)
        if (big and inset and not small and not self.stamp and self.clean
                and (self.clean.who, self.clean.gen) == (inset.i, inset.gen)
                and clock - self.swap < (self.wait + 2 * self.STEP) / 1000):
            # Preferir la primera pequeña ya preparada, aunque le tocara en el siguiente tic.
            small = inset.take(self.shape, target + self.STEP, self.STEP)
            if not small and not self.waited and inset.latest and target - inset.latest.at < 2 * self.STEP:
                # Solo si sigue llegando la anterior, conservar el par un tic más. No frenar el respaldo.
                self.waited = True
                main.row.appendleft(big)
                return None, None
        return big, small

    def mix(self):
        """El reloj de salida no depende de los saltos del reloj de ninguna cámara.
        En cada tic sale el cuadro que le toca a cada una. Si una se detiene, se queda su último y la otra sigue."""
        g, due, previous = self.gst, None, None
        while True:
            with self.turn:
                while True:
                    now = ms() - self.base
                    if not self.again and not (self.main >= 0 and any(x.shape == 'grande' for x in self.eyes[self.main].row)):
                        self.turn.wait()
                    elif due is not None and now < due:
                        self.turn.wait((due - now) / 1000)
                    else:
                        break
                # Si nos atrasamos más de un periodo, saltar esos tics.
                if due is None or now - due >= self.STEP:
                    due = now
                target, due, clock = due - self.wait, due + self.STEP, time.monotonic()
                main, inset = (self.eyes[i] if i >= 0 else None for i in (self.main, self.inset))
                big, small = self.pair(main, inset, target, clock)
                if small:
                    if not self.stamp:
                        self.fade = float('-inf') if clock - self.swap < 0.5 else clock
                    self.stamp = small
                if big:
                    self.clean = big
                    # La hora de salida sigue a la de la cámara, de a poquito para que el ritmo no se note.
                    old = min(max(target - big.at, 0), self.PATIENCE[0] + self.STEP)
                    self.drift += min(max(old - self.drift, -4), 4) if self.again else old - self.drift
                at = self.sent = max(target - self.drift, self.sent + 1)
                clean, stamp = self.clean, self.stamp if inset else None
                hold = self.again and (not main or clean.who != main.i)
                spot = self.here(clock) if stamp else None
                clear = min(max((clock - self.fade) / self.FADE, 0), 1) if stamp else 0
                mark = previous if hold else (clean, stamp, spot, clear)
            began = time.perf_counter()
            if previous != mark:
                target = Image(g, self.kind, *self.size)
                canvas = g.g.gst_buffer_new_allocate(None, target.size, None)
                with g.view(canvas, target, True):
                    g.c.memmove(target.data[0], clean.image.data[0], target.size)
                    if stamp:
                        self.paint(target, stamp, spot, clear)
                if self.again:
                    g.g.gst_mini_object_unref(self.again)
                self.again, previous = canvas, mark
            clean, stamp, _, clear = mark
            # El cuadro saliente tiene sus propias marcas de tiempo. La memoria de
            # los píxeles se comparte en lectura, nunca se modifica tras enviarla.
            send = g.g.gst_buffer_copy_region(self.again, 15, 0, 2 ** 64 - 1)
            with self.turn:
                self.spent['junta'].append(time.perf_counter() - began)
                # Al reconectar, el primer cuadro clave puede caer en plena transición
                # de 150 ms. Confirmar la pequeña solo cuando ya se ve por completo.
                visible = (stamp.gen, stamp.at) if stamp and clear == 1 else None
                self.submitted.append((at, (clean.gen, clean.at), visible))
                self.made += 1
            big = small = clean = stamp = None
            self.out.push(g.stamp(send, int(at * 1e6)))

    # --- Lo que sale ---

    def progress(self, main, small, now):
        """Contar imágenes nuevas en los cuadros codificados, sin retener sus píxeles.
        Mover el recuadro o repetir la toma anterior no renueva su imagen."""
        if main != self.big_frame:
            self.big_frame = main
            self.fresh += 1
            self.big_gaps.advance(now)
        if small != self.small_frame:
            self.small_frame = small
            self.small += int(small is not None)
            self.small_gaps.advance(now, small is not None)

    def pull(self):
        """Saca lo ya mezclado."""
        g, config = self.gst, None
        while True:
            shot = self.out.pull(1)
            if not shot:
                continue
            caps = g.g.gst_caps_to_string(g.g.gst_sample_get_caps(shot.sample))
            found = re.search(rb'codec_data=\(buffer\)([0-9a-f]+)', g.c.string_at(caps))
            g.g.g_free(caps)
            if found and found[1] != config:
                config = found[1]
                self.say(b'C', bytes.fromhex(config.decode()))
            pts = g.g.gst_segment_to_running_time(g.g.gst_sample_get_segment(shot.sample), 3, g.when(shot.buffer)) / 1e6
            whole = not g.c.c_uint32.from_address(shot.buffer + 16).value & 8192
            with self.turn:
                # Algunos codificadores redondean las horas. Si descartan un
                # cuadro, sincronizar la confirmación con el que sí salió.
                if not self.submitted:
                    continue
                while len(self.submitted) > 1 and self.submitted[1][0] <= pts + 1 and pts <= self.submitted[-1][0] + 1:
                    self.submitted.popleft()
                at, big, small = self.submitted.popleft()
                self.progress(big, small, ms())
                main, generation = big[0], small[0] if small else 0
                # Confirmar el par que salió del codificador, incluso si se repitió el
                # cuadro anterior mientras se preparaba el primer cuadro de la nueva toma.
                changed = self.painted != (main, generation)
                self.painted = main, generation
                self.written += 1
            if changed:
                self.say(b'J', json.dumps({'grande': main, 'pintado': generation}).encode())
            self.say(b'V' if whole else b'v', g.read(shot.buffer), self.base + at)

    def budget(self, state):
        """Solo reducir la pequeña si el dibujo o el codificador no sostienen la salida.
        Dos segundos malos para entrar y cuatro buenos para probar a plena velocidad otra vez."""
        rate = min(state['fps'], state['sale'])
        self.slow = self.slow + 1 if rate < 26 and state['pide'] >= 24 else 0
        self.smooth = self.smooth + 1 if rate >= 28 else 0
        if self.slow >= 2:
            self.protect = True
        elif self.smooth >= 4:
            self.protect = False

    def pace(self):
        """Cada segundo cuenta cómo va."""
        told, before = time.monotonic(), None
        while True:
            with self.turn:
                self.turn.wait(0.05)
                eyes = [(e, e.line, e.gen) for e in self.eyes if e.line and e.gen]
            wrong = self.out.trouble()
            for eye, line, gen in eyes:
                wrong = wrong or self.check_decoder(eye, line, gen)
            with self.turn:
                ready = [0 if e.repair else e.ready for e in self.eyes]
            passed = time.monotonic() - told
            if not wrong and passed < 1 and ready == before:
                continue
            before, state = ready, {'listos': ready}
            if passed >= 1:
                state['rga'] = bool(self.rga)
                with self.turn:
                    spent = {k: round(1000 * sum(v) / len(v), 1) if v else 0 for k, v in self.spent.items()}
                    state.update(spent, fps=round(self.made / passed, 1), pide=round(self.asked / passed, 1),
                                 sale=round(self.written / passed, 1), atraso=round(self.late),
                                 nuevos=round(self.fresh / passed, 1), pequena=round(self.small / passed),
                                 leidos=[round(e.decoded / passed) for e in self.eyes],
                                 calor=heat(), llega=[round(e.late) for e in self.eyes])
                    state.update(entradaChica=round(self.incoming_small / passed, 1), protege=self.protect,
                                 pausaGrandeMs=self.big_gaps.peak(ms()), pausaChicaMs=self.small_gaps.peak(ms()),
                                 leidosChica=state['leidos'][self.inset] if self.inset >= 0 else None)
                    self.budget(state)
                    self.written = self.fresh = self.small = self.incoming_small = 0
                    for e in self.eyes:
                        e.late = e.decoded = 0
                    told, self.made, self.asked, self.late, self.spent = time.monotonic(), 0, 0, 0, {k: [] for k in self.spent}
                if self.diary and os.fstat(self.diary.fileno()).st_blocks > 4000:
                    os.ftruncate(self.diary.fileno(), 0)
            self.say(b'J', json.dumps({**state, **({'error': wrong[:200], 'nota': self.excuse()} if wrong else {})}).encode())
            if wrong:
                os._exit(1)

    def alive(self):
        """Si se traba completo no puede ni cerrarse, y nadie más podría abrir otro: que lo cierre systemd.
        Al abrir tiene los 20 s de su WatchdogSec, por si la placa está muy ocupada. Ya trabajando bastan 5."""
        beat(b'WATCHDOG_USEC=5000000')
        while True:
            with self.turn:
                pass
            beat()
            time.sleep(1)

    def run(self):
        kind, _, _, n = PIECE.unpack(self.hear(PIECE.size))
        fast_cores()
        self.again = self.diary = None
        threading.Thread(target=self.alive, daemon=True).start()
        self.guard(self.build, json.loads(self.hear(n)))
        self.say(b'J', json.dumps({'listo': True, 'virtual': direct_mode()}).encode())
        for job in (self.program.confirm if self.program else self.pull, self.pace, self.mix, *((self.serve, x) for x in self.eyes)):
            threading.Thread(target=self.guard, args=job if isinstance(job, tuple) else (job,), daemon=True).start()
        while True:
            kind, i, at, n = PIECE.unpack(self.hear(PIECE.size))
            body = self.hear(n)
            if kind == b'J':
                with self.turn:
                    self.arrange(json.loads(body))
                    self.turn.notify_all()
            elif kind == b'A' and self.program:
                self.program.receive(at, body, bool(i))
            elif kind == b'T' and self.program:
                self.program.cover(i)
            elif kind == b'Z':
                if self.program:
                    self.program.finish()
                os._exit(0)
            else:
                try:
                    eye = self.eyes[i]
                    with self.turn:
                        # Medir a la entrada, antes de esperar a que el chip acepte
                        # el cuadro. De lo contrario, un chip lento parece una cámara lenta.
                        if kind == b'V' and i == self.main:
                            self.asked += 1
                        elif kind == b'V' and i == self.inset:
                            self.incoming_small += 1
                        if eye.queued + n > 20 << 20:
                            raise queue.Full
                        eye.inbox.put_nowait((kind, at, body))
                        eye.queued += n
                except queue.Full:
                    self.say(b'J', b'{"error":"cola del decodificador llena"}')
                    return

    def note(self, text):
        """Al registro de aquí y, por medio de Studio, a la bitácora."""
        print(text, file=sys.stderr, flush=True)
        self.say(b'J', json.dumps({'suceso': text}).encode())

    def guard(self, job, *args):
        try:
            job(*args)
        except (BrokenPipeError, ConnectionError):
            os._exit(0)
        except BaseException as e:
            if not isinstance(e, RuntimeError):
                import traceback
                traceback.print_exc()
            try:
                self.say(b'J', json.dumps({'error': str(e)[:200] or type(e).__name__, 'nota': self.excuse()}).encode())
            finally:
                os._exit(1)


def mixer():
    """Lo abre systemd cuando alguien toca su puerta (tq-recuadro.socket), y se cierra solo cuando se va."""
    if os.environ.get('LISTEN_FDS'):
        door = socket.socket(fileno=3)
    else:
        path = os.environ['TQ_RECUADRO']
        if os.path.exists(path):
            os.remove(path)
        door = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        door.bind(path)
        door.listen(1)
    sock, _ = door.accept()
    sock.setblocking(True)
    # Solo el servicio de TQ Link puede pedirlo.
    who = struct.unpack('3i', sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]
    try:
        allowed = {0, os.stat('/run/tq-link').st_uid}
    except OSError:
        allowed = {0}
    if who not in allowed:
        sys.exit('No es TQ Link')
    Mixer(sock).run()


class Pipe(asyncio.Protocol):
    """La plática con el mezclador."""
    def __init__(self, inset):
        self.inset, self.data, self.on = inset, bytearray(), True

    def connection_made(self, transport):
        self.transport = transport
        transport.set_write_buffer_limits(high=16 << 20)

    def connection_lost(self, error):
        if self.on:
            self.inset.fail('se cerró')

    def data_received(self, data):
        self.data += data
        while self.on and len(self.data) >= PIECE.size:
            kind, _, at, n = PIECE.unpack_from(self.data)
            if n > 8 << 20:
                return self.inset.fail('mandó algo raro')
            if len(self.data) < PIECE.size + n:
                return
            body = bytes(self.data[PIECE.size:PIECE.size + n])
            del self.data[:PIECE.size + n]
            self.inset.hear(kind, at, body)

    def send(self, kind, slot, at, body):
        self.transport.write(PIECE.pack(kind, slot, at, len(body)) + body)

    def close(self, flush=False):
        self.on = False
        self.transport.close() if flush else self.transport.abort()


class Slot:
    def __init__(self, i):
        self.i, self.avc, self.gen, self.lost = i, None, -1, False


class Inset:
    """El recuadro: otra cámara en chiquito sobre la del aire.
    Las imágenes se juntan en otro proceso (Mixer). Lo que regresa entra a la salida como si fuera una cámara más, y solo cuando ya
    viene bien. Si el mezclador truena, se atora o no alcanza, en ese momento sigue la cámara directa: tu directo no depende de él."""
    SLOTS, GIVE_UP, GONE = 3, 10000, 2500
    BOOT = 45000        # la primera vez después de instalar o de prender la Box, cargar las piezas de video puede tardar
    # Las dos opciones decodifican sólo una vez por cámara.
    WAYS = ('copia', 'chip')
    PATH = os.environ.get('TQ_RECUADRO') or '/run/tq-recuadro/entrada'
    START = {'on': False, 'k': None, 'tam': 30, 'esq': 'ad', 'x': 0, 'y': 0, 'forma': 'original', 'redondo': True, 'borde': True}
    LOOK = ('tam', 'esq', 'x', 'y', 'forma', 'redondo', 'borde')

    def __init__(self, studio):
        self.studio, self.conf, self.link, self.live = studio, dict(self.START), None, False
        self.virtual = direct_mode()
        self.slots, self.gen, self.fails, self.delay = {}, 0, 0, 65
        self.again = self.needed = self.hidden = self.retry_small = self.drawn = float('-inf')
        self.wrong = self.avc = self.owed = None
        self.width = self.height = self.way = self.good = 0
        self.opening = self.awake = self.plain = False
        self.confirmed = self.pending_since = None
        self.state, self.tries = {}, {}

    @staticmethod
    def check(m):
        """Lo que mandó el teléfono, ya revisado."""
        good = {k: m[k] for k in ('on', 'redondo', 'borde') if isinstance(m.get(k), bool)}
        good.update({k: m[k] for k, top in (('tam', 100), ('x', 1000), ('y', 1000)) if type(m.get(k)) is int and 0 <= m[k] <= top})
        if 'tam' in good:
            good['tam'] = max(good['tam'], 15)
        if m.get('forma') in ('original', 'cuadrado', 'circulo'):
            good['forma'] = m['forma']
        if 'esq' in m and m['esq'] in (None, 'ai', 'ad', 'bi', 'bd'):
            good['esq'] = m['esq']
        return good

    # --- Quién va dónde ---

    def partner(self, now):
        """La cámara que va en chiquito, si está mandando. Si tuvo que entrar en grande, en su lugar regresa la que se fue."""
        if now < self.retry_small:
            return None
        s, key = self.studio, self.conf['k']
        if s.air and s.air.key == key:
            key = s.chosen if s.chosen != key else None
        c = s.cameras.get(key)
        # En chiquito se le tiene más paciencia que en grande: un atorón corto solo deja quieta su imagen.
        return c if c and c.there() and c.still and not c.wrong and now - max(c.video, c.hold) < self.GONE and key not in s.off else None

    def ready(self, camera):
        slot = camera and self.slots.get(camera.key)
        return bool(slot and slot.gen in self.state.get('listos', ()))

    def tick(self, now):
        """Regresa True cuando hay que abrir el mezclador."""
        s, partner = self.studio, self.partner(now) if self.conf['on'] else None
        on = (self.virtual or self.conf['on']) and s.out and s.out.on
        if on and (partner or self.virtual):
            self.needed = now
        if not on or now - self.needed > self.GIVE_UP:
            if self.link:
                self.close(True)
            if not self.conf['on']:
                self.fails, self.wrong, self.again, self.way, self.tries = 0, None, float('-inf'), self.good, {}
            return False
        if not self.link:
            return now >= self.again and not self.opening
        if not self.awake:
            # Mientras carga no lee nada. Mandarle video ahí lo dejaba atrasado antes de empezar, y parecía que la Box no alcanzaba.
            # No se pierde: cada cámara guarda lo que lleva desde su último cuadro completo y se le da en cuanto avisa.
            if now - self.since > self.BOOT:
                self.fail('no arrancó')
            return False
        self.assign(now, partner)
        if self.live:
            best = s.want(now)
            if best and best is not s.air and self.ready(best):
                log('Al aire: %s' % best.key.split('-', 1)[-1])
                if self.virtual and s.air and now - max(s.air.video, s.air.hold) >= s.EARLY:
                    s.air.good = None     # no volver a la elegida hasta que vuelva a ir pareja
                s.air = best
                self.pending_since = None
                partner = self.partner(now) if self.conf['on'] else None
            if s.air and s.air.key == s.chosen:
                s.picked = False
            if not s.air:
                self.leave()
        self.arrange(now, partner)
        # La entrega de cuadros repetidos también mantiene vivo el reloj del codificador.
        # Si la principal nueva está sana pero no aparece, volver a la directa.
        if self.live and s.air and s.air.alive(now) and self.ready(s.air) and not self.main_ready():
            if self.pending_since is None:
                self.pending_since = now
            elif now - self.pending_since > 1500:
                self.fail('imagen principal detenida')
                return False
        else:
            self.pending_since = None
        # Al acomodar el búfer o tras un tropiezo, una cámara vuelve a entrar y por un momento se ve su última imagen. Eso no es una falla:
        # el plazo cuenta desde la última vez que se dibujaron las dos.
        if self.live and self.painted():
            self.drawn = now
        # Solo cuenta si le llegó a tiempo algo de la grande y no lo devuelve: cuando es la cámara la que se calla, no es culpa suya.
        if self.virtual and not self.live and now - self.beat > 6000 and s.air and s.air.alive(now):
            self.fail('la salida directa no entrega imágenes')
        elif self.live and (self.owed and now - self.owed > self.delay + 650 or now - self.beat > 3000):
            self.fail('se detuvo')
        elif partner and now - max(self.since, self.waiting, self.drawn) > 12000 and s.air and s.air.alive(now) and (not self.live or not self.painted()):
            # El mezclador puede devolver video sin llegar a dibujar la chica.
            # Esos cuadros solían renovar el plazo de arranque indefinidamente.
            if now - self.beat > 12000 or self.goal() > 10:
                self.fail('sin imagen secundaria' if self.ready(s.air) and not self.painted() else 'no arrancó')
        elif self.link.transport.get_write_buffer_size() > 8 << 20:
            self.fail('no alcanza')
        elif self.live and now - self.entered > 60000:      # ya demostró que puede: lo que falle después es otra cosa y no cuesta un minuto sin recuadro
            self.fails = 0
        return False

    def assign(self, now, partner):
        s, wanted = self.studio, []
        # En reposo solo dos. Se prepara una tercera durante el cambio a otra toma.
        # Las demás siguen llegando a Studio, con su último grupo de cuadros comprimido.
        for c in (s.air, s.want(now), partner):
            if c and c.avc and c not in wanted:
                wanted.append(c)
        for key in list(self.slots):
            if s.cameras.get(key) not in wanted:
                slot = self.slots.pop(key)
                self.link.send(b'X', slot.i, 0, b'')
        for c in wanted:
            if c.key not in self.slots:
                self.slots[c.key] = Slot(min(set(range(self.SLOTS)) - {x.i for x in self.slots.values()}))
                for at, body in list(c.gop or ()):
                    self.feed(c, at, body, body[0] >> 4 == 1, b'G')

    def discontinuity(self, camera):
        slot = self.slots.get(camera.key)
        if slot:
            slot.lost, slot.gen = True, -1

    def feed(self, camera, at, body, key, kind=b'V'):
        slot = self.slots.get(camera.key)
        if not slot or not self.link:
            return
        if slot.lost or slot.avc != camera.avc or camera.gop is None:
            slot.lost = True
            if not key:
                return
            self.gen += 1
            slot.lost, slot.avc, slot.gen = False, camera.avc, self.gen
            self.link.send(b'C', slot.i, self.gen, camera.avc[5:])
        self.link.send(kind, slot.i, at, body)
        if camera is self.studio.air and ms() - at < 300:
            self.owed = self.owed or ms()

    def arrange(self, now, partner):
        s = self.studio
        if not self.link or not s.air or s.air.key not in self.slots:
            return
        # Si se corta se quita, y regresa cuando ya lleva un segundo pareja: así no parpadea.
        if not partner and (self.seen or now - self.hidden < 1500):
            self.hidden = now
        shown = partner and self.ready(partner) and now - self.hidden > 1000
        self.seen = bool(shown)
        m = {'main': self.slots[s.air.key].i, 'inset': self.slots[partner.key].i if shown else -1,
             'listos': sorted(x.i for x in self.slots.values()), **{k: self.conf[k] for k in self.LOOK}}
        if m != self.laid:
            self.laid, self.since = m, now
            self.link.send(b'J', 0, 0, json.dumps(m).encode())

    # --- El mezclador ---

    async def open(self):
        self.opening = True
        try:
            _, link = await asyncio.wait_for(asyncio.get_running_loop().create_unix_connection(lambda: Pipe(self), self.PATH), 3)
        except (OSError, asyncio.TimeoutError) as e:
            return self.fail('no está instalado' if isinstance(e, FileNotFoundError) else 'no abre')
        finally:
            self.opening = False
        self.start(link)

    def start(self, link):
        # Una tercera cámara o la del recuadro no deben subir la resolución
        # del programa. El segundo intento reduce la mezcla a 720p.
        main = self.studio.air
        self.width, self.height = (1920, 1080) if self.virtual or main and main.width > 1280 and not self.way else (1280, 720)
        self.link, self.slots, self.state, self.laid, self.avc, self.seen, self.awake = link, {}, {}, None, None, False, False
        self.beat = self.since = self.waiting = ms()
        self.confirmed = self.pending_since = None
        self.rates = collections.deque(maxlen=5)
        self.behind = self.stopped = self.blank = 0
        self.motion = collections.deque(maxlen=3)
        self.owed = None
        link.send(b'J', 0, 0, json.dumps({'lienzo': [self.width, self.height], 'latencia': self.delay,
                                          'modo': self.WAYS[self.way], 'virtual': self.virtual,
                                          'rga': not self.plain, 'tapado': bool(self.studio.hidden)}).encode())

    def cover(self):
        """Con la salida directa las imágenes ya no pasan por aquí: tapa el relevo."""
        if self.virtual and self.link:
            self.link.send(b'T', int(bool(self.studio.hidden)), 0, b'')

    def main_ready(self):
        # El mezclador anterior solo confirmaba la pequeña.
        if 'grande' not in self.state:
            return True
        air = self.studio.air
        slot = air and self.slots.get(air.key)
        return bool(slot and slot.gen > 0 and slot.gen == self.state['grande'])

    def painted(self):
        if not self.seen or not self.laid or not self.main_ready():
            return False
        # También se entiende el proceso anterior si la actualización fue en caliente.
        if 'pintado' not in self.state:
            return True
        return any(x.i == self.laid['inset'] and x.gen == self.state['pintado'] and x.gen > 0
                   for x in self.slots.values())

    def hear(self, kind, at, body):
        s, now = self.studio, ms()
        if kind == b'P' and self.virtual:
            main, small = struct.unpack('!II', body)
            self.state.update(grande=main, pintado=small)
            self.beat, self.owed = now, None
            if not self.live:
                self.live, self.entered, self.wrong, self.good = True, now, None, self.way
                log('Salida directa preparada por ' + self.virtual)
            if s.air and self.main_ready():
                self.confirmed, self.pending_since = s.air.key, None
        elif kind == b'C':
            self.avc = b'\x17\0\0\0\0' + body
        elif kind == b'J':
            self.news(json.loads(body), now)
        elif self.avc:
            self.beat, self.owed, key = now, None, kind == b'V'
            if not self.live:
                # Entra en un cuadro completo, cuando ya trae a las dos y lleva un rato parejo.
                if not (key and s.out and s.out.on and s.air and not s.cut and self.painted() and self.ready(s.air)
                        and now - self.since > self.delay + 250 and self.steady() and self.behind == 0):
                    return
                self.live, self.entered, self.wrong, self.good = True, now, None, self.way
                log('Recuadro al aire · ' + self.numbers())
            s.show(self, at, (b'\x17' if key else b'\x27') + b'\1\0\0\0' + body)
            if s.air and self.main_ready():
                self.confirmed = s.air.key
                self.pending_since = None

    def goal(self):
        """Los cuadros por segundo que tendría que dar: los que manda la cámara grande, hasta 30."""
        return min(self.state.get('pide', 30), 30)

    @staticmethod
    def totals(periods):
        # El codificador puede entregar al segundo siguiente lo que ya se dibujó.
        # Sumar primero para no descontar dos veces esos cuadros.
        made, sent, asked = (sum(col) for col in zip(*periods))
        return min(made, sent), asked

    def steady(self):
        periods = list(self.rates)[-2:]
        if not periods:
            return False
        done, asked = self.totals(periods)
        if self.motion:
            # El reloj puede mantener 30 fps repitiendo una foto. No entrar al
            # aire sin movimiento de las dos fuentes y salida codificada.
            fresh, small = self.motion[-1]
            return fresh > 10 and small > 0 and done >= 24 * len(periods)
        return done > max(0.9 * asked, 10 * len(periods))

    def numbers(self):
        """Cómo va por dentro, en un renglón. Sale en el registro y en la app: con eso se sabe qué parte es la lenta."""
        s = self.state
        if 'fps' not in s or s.get('nota'):
            return self.WAYS[self.way] + (' · ' + s['nota'] if s.get('nota') else '')
        if 'nuevos' in s:
            return ('%s · %dp · entrada %d · nueva %d · chica %d · salida %d fps'
                    ' · decodifica %d ms · mezcla %s ms · achica %s ms%s%s%s') % (
                self.WAYS[self.way], self.height, round(s['pide']), round(s['nuevos']), s['pequena'],
                round(s['sale']), s['atraso'], round(s['junta'] + s.get('copia', 0), 1), s.get('achica', '?'),
                ' con el chip' if s.get('rga') else '', ' · entrada tardía %d ms' % max(s['llega']) if max(s['llega']) >= 100 else '',
                ' · %d °C' % s['calor'] if s.get('calor') else '')
        late = [(name, s['llega'][self.laid[k]]) for name, k in (('grande', 'main'), ('chica', 'inset')) if self.laid and s.get('llega') and self.laid[k] >= 0]
        return '%s · %d de %d cuadros · junta %s ms · achica %s ms · decodifica %s ms · %dp%s%s%s%s' % (
            self.WAYS[self.way], round(s['fps']), round(self.goal()), s.get('junta', '?'), s.get('achica', '?'), s.get('atraso', '?'),
            self.height, '' if s.get('directo', True) else ' copiando', ' · %d °C' % s['calor'] if s.get('calor') else '',
            ' · salida %d fps' % round(s['sale']) if 'sale' in s else '',
            ' · retraso de entrada ' + ', '.join('%s %d ms' % x for x in late if x[1] >= 100)
            if any(v >= 100 for _, v in late) else '')

    def news(self, m, now):
        if 'suceso' in m:
            return log('Mezclador: %s' % str(m['suceso'])[:160])
        if m.get('listo') and self.virtual != m.get('virtual'):
            return self.fail('perfiles distintos')
        self.state.update(m)
        if m.get('error'):
            return self.fail(m['error'])
        if not self.awake:          # lo primero que dice, lo dice cuando ya cargó (también el de la versión anterior)
            self.awake = True
            self.beat = self.since = self.waiting = now
        if 'fps' not in m:
            return
        self.state['muestraPip'] = int(now)
        if not self.avc and not self.virtual:
            return
        # No comparar segundos sueltos: una ráfaga al final de uno sale al principio del siguiente.
        # Contar también la salida del codificador, que puede ir más lento que el dibujo.
        self.rates.append((m['fps'], m.get('sale', m['fps']), self.goal()))
        if 'nuevos' in m:
            self.motion.append((m['nuevos'], m['pequena']))
            # Un corte de la cámara no es un atasco del mezclador. Comprobar
            # que hay entrada antes de contar un segundo sin avance.
            self.stopped = self.stopped + 1 if self.goal() >= 15 and m['nuevos'] < 8 else 0
            small = self.laid['inset'] if self.laid else -1
            frozen = small >= 0 and m['leidos'][small] >= 10 and m['pequena'] == 0
            self.blank = self.blank + 1 if frozen else 0
            # En modo virtual darle tiempo al vigilante para cambiar el decodificador y esperar un cuadro clave.
            if self.stopped >= (7 if self.virtual else 3):
                return self.fail('imagen principal detenida')
            if self.blank >= 3:
                return self.fail('sin imagen secundaria')
        if self.goal() <= 10 and now - self.beat < 2000:
            # Si la entrada mejora después de mucho tiempo a pocos cuadros,
            # todavía hace falta esperar el próximo cuadro completo.
            self.waiting = now
        self.behind = self.behind + 1 if m['atraso'] > 1000 else 0
        n = 3 if self.live else 5
        window = list(self.rates)[-n:]
        done, asked = self.totals(window)
        slow = all(min(made, sent) < 0.8 * target for made, sent, target in window[-2:])
        if self.behind > 3 or (len(window) == n and done < 0.8 * asked and slow):
            self.fail('no alcanza')

    def leave(self):
        """De regreso a la cámara directa, desde su último cuadro completo: no hay que esperar al siguiente."""
        s = self.studio
        if not self.live:
            return
        self.live = False
        if self.virtual:
            self.confirmed = None
            return
        if not (s.out and s.out.on):
            return
        log('Recuadro fuera: sigue la cámara directa')
        s.cut = True
        if s.air and not s.hidden:
            s.frozen = None if s.air.old else s.air.still
            if s.air.gop and s.air.avc:
                group = s.air.gop
                # Si el último cuadro completo acaba de llegar, hay un hueco
                # entre la mezcla (con latencia) y el inicio de la directa.
                # Repartirlo entre los cuadros disponibles y recuperar su hora.
                gap = max(0, group[0][0] - s.epoch - s.shown - 34)
                for i, (at, body) in enumerate(group):
                    advance = gap * (len(group) - 1 - i) / max(1, len(group) - 1)
                    s.show(s.air, at - advance, body)
                s.cut = False

    def close(self, done=False):
        self.leave()
        link, self.link, self.slots = self.link, None, {}
        if link and done and self.virtual:
            link.send(b'Z', 0, 0, b'')      # fue a propósito: que el relevo no sostenga la última imagen
            link.close(True)
        elif link:
            link.close()

    def fail(self, why):
        if self.virtual and self.live and why == 'sin imagen secundaria' and self.main_ready():
            # Un reinicio completo rompería las dos conexiones de belacoder. Desocupar solo el recuadro.
            log('Salida directa: se vuelve a preparar solo el recuadro')
            self.blank, self.retry_small = 0, ms() + 2000
            self.arrange(ms(), None)
            return
        way, live, tried = self.way, self.live, self.link and not why.startswith('faltan')
        # Un fallo al abrir el socket no pertenece al último modo que sí alcanzó a medir.
        measured = self.numbers() if self.link else self.WAYS[way]
        self.tries[self.WAYS[way]] = '%s (%s)' % (measured, why)
        log('Recuadro: %s · %s' % (why, measured))
        if tried and (why in ('no alcanza', 'imagen principal detenida', 'sin imagen secundaria')
                      or why.startswith('decodificador detenido') or not live or self.fails):
            self.way = (way + 1) % len(self.WAYS)       # la siguiente vez, de la otra manera
        self.close()
        self.plain = True       # después de cualquier falla se sigue sin el achicador del chip, hasta reiniciar TQ Link
        if self.way > way and not live:      # todavía no es una falla: falta probar la otra
            self.again = ms() + (300 if self.virtual else 1000)
            return
        self.wrong = why
        self.fails += 1
        # En la salida directa no hay cámara de respaldo. Esperar un minuto ahí es un minuto sin imagen.
        pause = (300, 1000, 2000) if self.virtual else (2000, 10000, 60000)
        self.again = ms() + (600000 if why.startswith('faltan') else pause[min(self.fails, 3) - 1])

    def report(self, now):
        how = ('apagado' if not self.conf['on'] else 'va' if self.live and self.painted() else 'espera' if not self.partner(now)
               else 'falla' if self.wrong and not self.link else 'prepara')
        weak = (how == 'prepara' and self.link is not None and len(self.rates) >= 3
                and max(y for _, _, y in list(self.rates)[-3:]) <= 10)
        return {**self.conf, 'estado': how, 'mal': self.wrong if how == 'falla' else None,
                **({'virtual': self.virtual, 'errorVirtual': self.wrong,
                    'lectores': self.state.get('lectores') if self.link else None} if self.virtual else {}),
                'muestraPip': self.state.get('muestraPip') if self.link else None,
                'pausaGrandeMs': self.state.get('pausaGrandeMs') if self.link else None,
                'pausaChicaMs': self.state.get('pausaChicaMs') if self.link else None,
                'entradaChica': self.state.get('entradaChica') if self.link else None,
                'leidosChica': self.state.get('leidosChica') if self.link else None,
                'protege': self.state.get('protege') if self.link else None,
                'modo': self.WAYS[self.way] if self.link else None,
                'rga': self.state.get('rga') if self.link else None,
                'entrada': self.state.get('pide') if self.link else None,
                'mezcla': round(self.state['junta'] + self.state.get('copia', 0), 1) if self.link and 'junta' in self.state else None,
                'achica': self.state.get('achica') if self.link else None,
                'pocaEntrada': weak, 'prueba': self.numbers() if self.link and 'fps' in self.state and how != 'apagado'
                else '\n'.join(self.tries.values()) or None, 'fps': self.state.get('sale', self.state.get('fps')) if self.link else None,
                'atraso': self.state.get('atraso') if self.link else None, 'calor': self.state.get('calor') if self.link else None,
                'alto': self.height if self.link else None, 'nuevos': self.state.get('nuevos') if self.link else None,
                'pequena': self.state.get('pequena') if self.link else None,
                'intentos': list(self.tries.values()) if self.conf['on'] else []}


def microphones(root='/sys/class/sound'):
    """Los micrófonos USB conectados: [(tarjeta, entrada, conexión, nombre)], primero los de DJI.
    Una cámara o una capturadora también traen audio por USB, pero no son un micrófono: se dejan en paz."""
    def read(*path):
        try:
            with open(os.path.join(*path), encoding='utf-8', errors='replace') as f:
                return f.read().strip()
        except OSError:
            return ''
    found = []
    try:
        names = sorted(os.listdir(root))
    except OSError:
        return []
    for name in names:
        m = re.fullmatch(r'pcmC(\d+)D(\d+)c', name)
        part = m and os.path.realpath(os.path.join(root, 'card' + m[1], 'device'))
        home = part and os.path.dirname(part)
        vendor = home and read(home, 'idVendor')
        if not vendor or any(f[0] == int(m[1]) for f in found):
            continue
        try:
            kinds = {read(home, d, 'bInterfaceClass') for d in os.listdir(home) if ':' in d}
        except OSError:
            continue
        if '0e' in kinds:
            continue
        title = re.sub(r'[^\w .,()+-]', ' ', read(home, 'product')).strip()[:30] or 'Micrófono USB'
        found.append((int(m[1]), int(m[2]), '%s/%s' % (os.path.basename(home), read(home, 'devnum')), title, vendor != '2ca3'))
    return [f[:4] for f in sorted(found, key=lambda f: (f[4], f[0]))]


SOUND = struct.Struct('>cdH')        # tipo, hora en que se grabó y cuánto mide


class Encoder:
    """PCM a AAC con la biblioteca que ya usa BELABOX para su audio."""
    ASKED = 0x42211040               # VO_PID_AAC_ENCPARAM

    def __init__(self, rate=48000, bits=128000):
        import ctypes as c
        P, U = c.c_void_p, c.c_uint32

        class Api(c.Structure):
            _fields_ = [('init', c.CFUNCTYPE(U, c.POINTER(P), c.c_int, P)), ('put', c.CFUNCTYPE(U, P, P)), ('get', c.CFUNCTYPE(U, P, P, P)),
                        ('set', c.CFUNCTYPE(U, P, c.c_int32, P)), ('ask', c.CFUNCTYPE(U, P, c.c_int32, P)), ('end', c.CFUNCTYPE(U, P))]

        class Piece(c.Structure):
            _fields_ = [('data', P), ('size', U), ('time', c.c_int64)]

        class User(c.Structure):
            _fields_ = [('flag', c.c_int), ('memory', P), ('more', U * 2)]

        class Wish(c.Structure):
            _fields_ = [('rate', c.c_int), ('bits', c.c_int), ('channels', c.c_short), ('adts', c.c_short)]
        self.c, self.Piece = c, Piece
        lib = c.CDLL('libvo-aacenc.so.0')
        lib.voGetAACEncAPI.argtypes, lib.voGetAACEncAPI.restype = [P], c.c_int32
        self.api, self.box = Api(), P()
        # Pide que le digan con qué tomar y soltar memoria: con lo que ella misma trae, igual que GStreamer.
        self.memory = (P * 7)(*(c.cast(getattr(lib, 'cmnMem' + n), P).value for n in ('Alloc', 'Free', 'Set', 'Copy', 'Check')))
        user = User(0, c.addressof(self.memory))
        wish = Wish(rate, bits, 2, 0)
        if (lib.voGetAACEncAPI(c.byref(self.api)) or self.api.init(c.byref(self.box), 0, c.byref(user))
                or self.api.set(self.box, self.ASKED, c.byref(wish))):
            raise OSError('no se pudo preparar el sonido')
        self.room, self.told = c.create_string_buffer(8192), c.create_string_buffer(64)

    def __call__(self, pcm):
        c = self.c
        entry = c.create_string_buffer(pcm, len(pcm))
        given = self.Piece(c.addressof(entry), len(pcm), 0)
        self.api.put(self.box, c.byref(given))
        made = self.Piece(c.addressof(self.room), len(self.room), 0)
        return self.room.raw[:made.size] if self.api.get(self.box, c.byref(made), self.told) == 0 else b''


def both(pcm):
    """Con un solo transmisor en estéreo, su voz viene de un lado y el otro va vacío: que se oiga en los dos."""
    a = array.array('h', pcm)
    left, right = a[0::2], a[1::2]
    if any(left) == any(right):
        return pcm
    a[0::2] = a[1::2] = left if any(left) else right
    return a.tobytes()


def hearing(device):
    """El proceso que escucha el receptor USB. Va aparte: si el aparato o su controlador fallan, el directo no se entera."""
    import ctypes as c
    import errno
    out = sys.stdout.buffer

    def say(kind, at, body):
        out.write(SOUND.pack(kind, at, len(body)) + body)
        out.flush()
    try:
        with open('/proc/self/oom_score_adj', 'w', encoding='ascii') as f:
            f.write('1000')          # si falta memoria, que se vaya este y no el video
    except OSError:
        pass
    try:
        lib, encode = c.CDLL('libasound.so.2'), Encoder()
        for name, back, *args in (('snd_pcm_open', c.c_int, c.POINTER(c.c_void_p), c.c_char_p, c.c_int, c.c_int),
                                  ('snd_pcm_set_params', c.c_int, c.c_void_p, c.c_int, c.c_int, c.c_uint, c.c_uint, c.c_int, c.c_uint),
                                  ('snd_pcm_readi', c.c_long, c.c_void_p, c.c_void_p, c.c_ulong),
                                  ('snd_pcm_start', c.c_int, c.c_void_p), ('snd_pcm_recover', c.c_int, c.c_void_p, c.c_int, c.c_int)):
            f = getattr(lib, name)
            f.restype, f.argtypes = back, args
    except (OSError, AttributeError) as e:
        say(b'E', 0, ('piezas %s' % e).encode()[:200])
        return 1

    def wrong(code):
        kind = {errno.EBUSY: 'ocupado', errno.EACCES: 'permiso', errno.EPERM: 'permiso', errno.ENOENT: 'fuera', errno.ENODEV: 'fuera'}.get(-code, 'falla')
        say(b'E', 0, ('%s código %d' % (kind, code)).encode())
        return 1
    pcm, frames = c.c_void_p(), 1024
    code = lib.snd_pcm_open(c.byref(pcm), device.encode(), 1, 1)       # grabar, y sin esperar a que otro programa lo suelte
    if code < 0:
        return wrong(code)
    lib.snd_pcm_nonblock.argtypes = [c.c_void_p, c.c_int]
    lib.snd_pcm_nonblock(pcm, 0)
    # S16_LE, intercalado, dos canales, 48000, que ALSA convierta lo que el receptor mande de otro modo, y 200 ms de reserva
    code = lib.snd_pcm_set_params(pcm, 2, 3, 2, 48000, 1, 200000)
    if code < 0:
        return wrong(code)
    room, have, start, count, last = c.create_string_buffer(frames * 4), 0, None, 0, 0.0
    lib.snd_pcm_start(pcm)
    failures = 0
    while True:
        got = lib.snd_pcm_readi(pcm, c.byref(room, have * 4), frames - have)
        if got <= 0:
            failures += 1
            code = lib.snd_pcm_recover(pcm, int(got), 1) if got else 0
            if code < 0 or failures > 20:
                return wrong(int(code or got))
            lib.snd_pcm_start(pcm)
            have, start = 0, None    # lo que se perdió queda como hueco, no recorre la voz
            continue
        have += got
        if have < frames:
            continue
        have = failures = 0
        if start is None:
            start, count = max(ms() - frames / 48, last + frames / 48), 0
        last = start + count * frames / 48
        count += 1
        made = encode(both(room.raw))
        if made:
            say(b'A', last, made)


def lag(mine, other, most=3000):
    """Cuánto después aparece en `other` lo que sonó en `mine`, en ms, o None si no se parecen lo suficiente. Son renglones (hora, volumen).
    Compara cómo sube y baja el volumen: dos micrófonos que oyen lo mismo suben y bajan juntos aunque suenen distinto."""
    def grid(row, since, step, n):
        cells = [None] * n
        for at, level in row:
            i = int((at - since) // step)
            if 0 <= i < n:
                cells[i] = level if cells[i] is None else max(cells[i], level)
        for i in range(1, n):
            cells[i] = cells[i - 1] if cells[i] is None else cells[i]
        return [(b or 0) - (a or 0) for a, b in zip(cells, cells[1:])]

    def score(a, b, shift):
        pairs = [(a[i], b[i + shift]) for i in range(max(0, -shift), min(len(a), len(b) - shift))]
        top = sum(x * y for x, y in pairs)
        size = math.sqrt(sum(x * x for x, _ in pairs) * sum(y * y for _, y in pairs))
        return top / size if size else 0
    if not mine or not other:
        return None
    since, until = max(mine[0][0], other[0][0] - most), min(mine[-1][0], other[-1][0])
    if until - since < 8000:
        return None
    n = int((until - since) // 40)
    a, b = grid(mine, since, 40, n), grid(other, since, 40, n)
    if sum(1 for x in a if abs(x) > 3) < 15:     # casi no hablaste
        return None
    row = {k: score(a, b, k) for k in range(-1500 // 40, most // 40 + 1)}
    best = max(row, key=row.get)
    rest = max((v for k, v in row.items() if abs(k - best) > 3), default=0)
    if row[best] < 0.35 or rest > row[best] * 0.7:
        return None
    a, b = grid(mine, since, 20, 2 * n), grid(other, since, 20, 2 * n)
    return 20 * max(range(2 * best - 3, 2 * best + 4), key=lambda k: score(a, b, k))


class Wire:
    """La conexión del receptor, con lo mismo que tiene la de una cámara."""
    def __init__(self, ear):
        self.camera, self.transport, self.reason = ear.camera, self, None
        self.abort = ear.abort


class Ear:
    """El receptor de tus micrófonos, conectado por USB a la Box. Para lo demás es una voz más: con su fila, su búfer y su respaldo.
    Solo se abre si lo elegiste."""
    KEY, START, MOST = 'usb', 500, 3000
    LEAST = 60                           # lo mínimo que espera la voz: un tropiezo del USB no se oye
    PATIENCE = 4                         # segundos sin que llegue nada para darlo por pasmado

    def __init__(self, studio):
        self.studio, self.camera = studio, Camera('x-' + self.KEY, 'usb')
        self.camera.key = self.KEY
        self.heard = float('-inf')
        self.adjust = self.START         # cuánto tarda la imagen de una DJI en llegar aquí: eso se espera a la voz
        self.base = 0                    # el búfer de tus cámaras. Con un ajuste negativo la voz sale antes que él: así la imagen es la que se atrasa
        self.cord = 0                    # lo mismo cuando solo hay cámaras por cable, que llegan casi al instante
        self.found, self.child, self.state, self.fault, self.why = None, None, 'no', None, None
        self.mine, self.theirs, self.whose = collections.deque(maxlen=1200), collections.deque(maxlen=1200), None
        self.measured, self.checked, self.lower = None, 0.0, None

    def wanted(self):
        return self.studio.voice == self.KEY

    def abort(self):
        if self.child and self.child.returncode is None:
            try:
                self.child.kill()
            except ProcessLookupError:
                pass

    def condition(self, now):
        """no está, listo, abre, va, mudo, o por qué no se pudo usar."""
        if not self.found:
            return 'no'
        if not self.wanted():
            return 'listo'
        if self.camera.link and now - self.heard < 1500:
            return 'mudo' if self.camera.blank and now - self.camera.blank > 3000 else 'va'
        return self.fault or 'abre'

    def wired(self):
        """¿Solo hay cámaras por cable? Una inalámbrica prendida que no está conectada no cuenta."""
        s = self.studio
        kinds = [c.kind for c in s.cameras.values() if c.link] or [s.kind(k) for k in s.kinds if k not in s.off]
        return bool(kinds) and all(kind in Cable.NAMES for kind in kinds)

    def asked(self):
        return self.cord if self.wired() else self.adjust

    def reach(self, grown=True):
        """El mayor búfer de las cámaras que cuentan. `grown`: con lo que hayan crecido solas."""
        s, wired = self.studio, self.wired()
        rows = [(s.waits.get(k, 0), s.cameras.get(k), s.kind(k)) for k in s.kinds if k not in s.off] or [(c.wait - s.lead, c, c.kind) for c in s.cameras.values()]
        return max((wait + (c.extra if c and grown else 0) for wait, c, kind in rows if (kind in Cable.NAMES) == wired and (not wired or c and c.link)), default=0)

    def tick(self, now):
        """El búfer que le toca: el mayor de tus cámaras prendidas más tu ajuste. Así la voz no brinca al cambiar de cámara.
        Con una inalámbrica mandan las inalámbricas: las de cable ya van a la par de ellas. Tu ajuste siempre se suma, sea cual sea."""
        s = self.studio
        base = self.base = self.reach() + s.lead
        goal = max(base + self.asked(), min(base, self.LEAST))
        if goal >= self.camera.wait:
            self.lower = None            # y si lo acabas de bajar tú, sin esperar
        elif self.lower is None:
            self.lower = now
        # Hacia abajo se salta voz: solo si ya se quedó así.
        if goal > self.camera.wait or self.lower is not None and now - self.lower > 5000:
            s.stretch(self.camera, goal)
            self.lower = None
        state = self.condition(now)
        if state != self.state:
            before, self.state = self.state, state
            text = {'no': 'se desconectó', 'listo': 'conectado, sin usar', 'va': 'ya se oye', 'mudo': 'llega en silencio total', 'ocupado': 'lo está usando otro programa',
                    'permiso': 'no hay permiso para usarlo', 'piezas': 'falta una pieza de audio', 'falla': 'falló'}.get(state)
            if text and (before, state) != ('mudo', 'va'):
                log('Receptor USB (%s): %s%s' % (self.found[3] if self.found else 'ninguno', text, ' (%s)' % self.why if self.why and state == self.fault else ''))
        air = s.air
        if air is not self.whose:
            self.whose, self.measured = air, None
            self.theirs.clear()
        if state == 'va' and air and now - self.checked > 10000:
            self.checked = now
            mine, theirs = list(self.mine), list(self.theirs)

            def measure():
                got = lag(mine, theirs)
                if got is not None and self.whose is air:
                    self.measured = got
            threading.Thread(target=measure, daemon=True).start()

    def note(self, camera, own):
        """Para medir cuánto tarda la imagen: lo fuerte que sonó cada pedazo y cuándo, sin contar búferes."""
        level = camera.habits.gains[-1] if camera.habits.gains else None
        if own and level is not None:
            if camera is self.camera:
                self.mine.append((own[0] + own[1][0], level))
            elif camera is self.whose and self.wanted():
                self.theirs.append((own[0] + own[1][0], level))

    def report(self, now, talker):
        c = self.camera
        return {'n': self.found[3] if self.found else None, 'estado': self.condition(now), 'oye': c is talker, 'ajuste': self.asked(), 'cable': self.wired(),
                'tope': -min(self.MOST, max(0, round(self.base + self.studio.spareroom() - self.studio.lead - self.LEAST))),
                'espera': round(c.wait), 'medido': self.measured, 'mic': c.habits.report(now - c.sound < 1500) if self.wanted() else None}

    async def run(self, look=None, every=1.0):
        look = look or (lambda: self.studio.seats.mics)
        while True:
            try:
                row = look()
                self.found = row[0] if row else None
                if self.found and self.wanted():
                    await self.listen('plughw:%d,%d' % self.found[:2])
            except Exception as e:       # pase lo que pase con el receptor, lo demás sigue
                self.fault, self.why = 'falla', '%s: %s' % (type(e).__name__, e)
            await asyncio.sleep(every)

    async def listen(self, device):
        c = self.camera
        p = self.child = await asyncio.create_subprocess_exec(sys.executable, '-I', '-B', os.path.abspath(__file__), 'oido', device,
                                                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        try:
            while self.wanted():
                kind, at, size = SOUND.unpack(await asyncio.wait_for(p.stdout.readexactly(SOUND.size), self.PATIENCE))
                body = await asyncio.wait_for(p.stdout.readexactly(size), self.PATIENCE)
                if kind == b'E':
                    self.fault, _, self.why = body.decode('utf-8', 'replace').partition(' ')
                    if self.fault == 'fuera':
                        self.fault = self.found = None
                    return
                if not c.link:
                    c.link, self.fault, self.why = Wire(self), None, None
                    c.since, c.blank, c.woke = ms(), None, float('-inf')      # lo callado de antes no cuenta contra esta conexión
                    self.studio.take(c, 8, 0, b'\xaf\0' + LISTENS)
                self.heard = ms()
                self.studio.take(c, 8, int(at), b'\xaf\x01' + body)
        except asyncio.IncompleteReadError:
            self.fault, self.why = 'falla', 'se cerró'
        except asyncio.TimeoutError:
            self.fault, self.why = 'falla', 'dejó de contestar'
        finally:
            c.link = None                # lo que ya está en su fila todavía se oye
            self.abort()
            await p.wait()


LISTENS = b'\x11\x90'                 # AAC-LC, 48000, dos canales


FEED = struct.Struct('>cdI')         # lo mismo para una cámara por cable: sus cuadros son más grandes


def speaks(data):
    """¿La cámara anuncia que manda H.264 por USB? True, False, o None si no se pudo saber. [data] son sus descriptores, tal como los guarda Linux."""
    at, video, shapes = 0, False, []
    while at + 2 <= len(data) and data[at] >= 2:
        row = data[at:at + data[at]]
        if row[1] == 4 and len(row) >= 9:                    # empieza una interfaz: ¿es de video, de las que mandan imagen?
            video = row[5] == 0x0e and row[6] == 2
        elif video and row[1] == 0x24 and len(row) > 3:
            if row[2] == 0x10 and len(row) >= 21:            # formato por cuadros, con su nombre
                shapes.append(row[5:9] == b'H264')
            elif row[2] in (0x13, 0x14):                     # el H.264 de UVC 1.5
                shapes.append(True)
            elif row[2] in (4, 6):                           # sin comprimir, o MJPEG
                shapes.append(False)
        at += data[at]
    return any(shapes) if shapes else None


def surges(device, root='/sys'):
    """Cuántas veces cortó la corriente esa entrada por pedirle de más, si la placa lo mide. Se puede leer aunque ya no haya nada conectado."""
    bus, _, path = device.partition('-')
    hub, _, port = device.rpartition('.')
    part, name = ('%s:1.0' % hub, '%s-port%s' % (hub, port)) if hub else ('%s-0:1.0' % bus, 'usb%s-port%s' % (bus, path))
    try:
        with open(os.path.join(root, 'bus/usb/devices', part, name, 'over_current_count'), encoding='ascii') as f:
            return int(f.read())
    except (OSError, ValueError):
        return None


def plugged(root='/sys'):
    """Lo que hay conectado por cable: {'usb': [(cómo está, nombre, dónde, quién es, más)…], 'hdmi': …}. Se lee sin abrir nada.
    En USB: listo · modo (es una DJI, pero no está en «Webcam»). En «más»: a qué velocidad quedó, si anuncia H.264 y qué conexión es."""
    def read(*path):
        try:
            with open(os.path.join(root, *path), encoding='utf-8', errors='replace') as f:
                return f.read().strip()
        except OSError:
            return ''

    def names(*path):
        try:
            return sorted(os.listdir(os.path.join(root, *path)))
        except OSError:
            return []
    base, found = 'bus/usb/devices', []
    for d in names(base):
        if ':' in d or not read(base, d, 'idVendor'):
            continue
        kinds = {read(base, d, x, 'bInterfaceClass') for x in names(base, d) if ':' in x}
        title = re.sub(r'[^\w .,()+-]', ' ', read(base, d, 'product')).strip()[:30]
        who = hashlib.sha256('|'.join(read(base, d, x) for x in ('idVendor', 'idProduct', 'product', 'serial')).encode()).hexdigest()[:10]
        if '0e' in kinds:
            speed, told = read(base, d, 'speed').partition('.')[0], None
            with contextlib.suppress(OSError), open(os.path.join(root, base, d, 'descriptors'), 'rb') as f:
                told = speaks(f.read(65536))
            found.append(('listo', title or 'Cámara USB', d, who, {'mb': int(speed) if speed.isdigit() else None, 'h264': told, 'n': read(base, d, 'devnum')}))
        elif read(base, d, 'idVendor') == '2ca3' and '01' not in kinds:
            found.append(('modo', title or 'Cámara DJI', d, who, {'n': read(base, d, 'devnum')}))
    found.sort(key=lambda x: x[0])       # primero las que ya se pueden usar
    video = next((v for v in names('class/video4linux') if 'hdmirx' in read('class/video4linux', v, 'name')), None)
    return {'usb': found, 'hdmi': ('listo', 'Cámara HDMI', video) if video else ('no', None, None)}


def aboard(root='/sys'):
    """Lo que da internet o WiFi por USB: {dónde: 'wifi' o 'red'}. Solo se mira: estos equipos no se abren ni se tocan nunca.
    Una DJI que no está en «Webcam» también se anuncia como red, y se quita al elegirlo: esa no le da internet a nadie."""
    out, base = {}, os.path.join(root, 'class/net')
    with contextlib.suppress(OSError):
        for name in os.listdir(base):
            part = os.path.basename(os.path.realpath(os.path.join(base, name, 'device')))      # 5-1.2:1.0
            if re.fullmatch(r'\d+-[\d.]+:\d+\.\d+', part):
                with contextlib.suppress(OSError), open(os.path.join(root, 'bus/usb/devices', part.partition(':')[0], 'idVendor'), encoding='ascii') as f:
                    if f.read().strip() == '2ca3':
                        continue
                radio = any(os.path.exists(os.path.join(base, name, x)) for x in ('phy80211', 'wireless'))
                out[part.partition(':')[0]] = 'wifi' if radio else 'red'
    return out


def held(device, root='/sys'):
    """¿Otro programa ya tiene abierta esa cámara USB? Pasa si en BELABOX quedó elegido un modo «libuvch264»."""
    base = os.path.join(root, 'bus/usb/devices', device)
    try:
        return any(os.path.basename(os.path.realpath(os.path.join(base, x, 'driver'))) == 'usbfs' for x in os.listdir(base) if ':' in x)
    except OSError:
        return False


def spot(device, root='/sys'):
    """Por dónde la abre el sistema: /dev/bus/usb/001/004."""
    at = []
    try:
        for x in ('busnum', 'devnum'):
            with open(os.path.join(root, 'bus/usb/devices', device, x), encoding='ascii') as f:
                at.append(int(f.read()))
    except (OSError, ValueError):
        return None
    return '/dev/bus/usb/%03d/%03d' % tuple(at)


def urbs(device, root='/sys'):
    """Cuántas veces le ha pedido algo la Box a ese equipo, según Linux. Sirve para saber si de verdad se le pidió el video."""
    try:
        with open(os.path.join(root, 'bus/usb/devices', device, 'urbnum'), encoding='ascii') as f:
            return int(f.read())
    except (OSError, ValueError):
        return None


def faces(data):
    """Las partes de video de una cámara: {número: por dónde manda la imagen}. [data] son sus descriptores, tal como los guarda Linux.
    La que solo recibe órdenes trae None; la que manda la imagen, sus salidas: [(cuál, si va en bloques)…]."""
    at, out, face = 0, {}, None
    while at + 2 <= len(data) and data[at] >= 2:
        row = data[at:at + data[at]]
        if row[1] == 4 and len(row) >= 9:
            face = row[2] if row[5] == 0x0e else None
            if face is not None and not out.get(face):
                out[face] = [] if row[6] == 2 else None
        elif row[1] == 5 and len(row) >= 7 and face is not None and out[face] is not None:
            out[face].append((row[2], row[3] & 3 == 2))
        at += data[at]
    return out


def let_go(device, root='/sys', mine='/proc/self/fd', ask=None):
    """Suelta una cámara USB cuando su controlador se quedó esperando: que deje de mandar, que quede libre y que Linux la vuelva a reconocer.
    Es lo mismo que él hace al cerrar bien. Solo toca lo que abrió ESTE proceso y solo sus partes de video: ni otro equipo, ni el puerto."""
    if ask is None:
        from fcntl import ioctl as ask
    path = spot(device, root)
    try:
        with open(os.path.join(root, 'bus/usb/devices', device, 'descriptors'), 'rb') as f:
            parts = faces(f.read(65536))
        doors = [int(x) for x in os.listdir(mine) if os.path.islink(os.path.join(mine, x)) and os.readlink(os.path.join(mine, x)) == path]
    except OSError:
        return                                                    # ya la desconectaron
    orders = []
    for n, ways in parts.items():
        if ways is not None:
            orders += [(0x80045515, struct.pack('I', x)) for x, block in ways if block]      # USBDEVFS_CLEAR_HALT: así se le avisa a las que mandan en bloques
            orders.append((0x80085504, struct.pack('II', n, 0)))                             # USBDEVFS_SETINTERFACE: y así a las demás
    orders += [(0x80045510, struct.pack('I', n)) for n in parts]                             # USBDEVFS_RELEASEINTERFACE
    orders += [(0xc0105512, struct.pack('iiP', n, 0x5517, 0)) for n in sorted(parts)]        # USBDEVFS_CONNECT: que la tome otra vez el sistema
    for door in doors:
        for what, data in orders:
            with contextlib.suppress(OSError):
                ask(door, what, data)


def listed():
    """Lo conectado por USB, en el orden en que lo cuenta libusb. El controlador de la cámara solo la acepta por su número en esa fila."""
    import ctypes as c
    usb = c.CDLL('libusb-1.0.so.0')
    box, rows = c.c_void_p(), c.POINTER(c.c_void_p)()
    usb.libusb_get_device_list.argtypes, usb.libusb_get_device_list.restype = [c.c_void_p, c.c_void_p], c.c_ssize_t
    usb.libusb_free_device_list.argtypes, usb.libusb_exit.argtypes = [c.c_void_p, c.c_int], [c.c_void_p]
    for f in (usb.libusb_get_bus_number, usb.libusb_get_device_address):
        f.argtypes, f.restype = [c.c_void_p], c.c_uint8
    if usb.libusb_init(c.byref(box)):
        raise OSError('libusb no abrió')
    try:
        n = usb.libusb_get_device_list(box, c.byref(rows))
        if n < 0:
            raise OSError('libusb no contestó')
        out = ['/dev/bus/usb/%03d/%03d' % (usb.libusb_get_bus_number(rows[i]), usb.libusb_get_device_address(rows[i])) for i in range(n)]
        usb.libusb_free_device_list(rows, 1)
        return out
    finally:
        usb.libusb_exit(box)


def its_sound(source, device, root='/sys/class/sound'):
    """Por dónde suena esa cámara, como lo pide ALSA."""
    try:
        names = sorted(os.listdir(root))
    except OSError:
        return None
    for name in names:
        m = re.fullmatch(r'pcmC(\d+)D(\d+)c', name)
        if not m:
            continue
        card = os.path.join(root, 'card' + m[1])
        if source != 'hdmi' and os.path.basename(os.path.dirname(os.path.realpath(os.path.join(card, 'device')))) == device:
            return 'plughw:%s,%s' % m.groups()
        if source == 'hdmi':
            with contextlib.suppress(OSError), open(os.path.join(card, 'id'), encoding='ascii', errors='replace') as f:
                if 'hdmiin' in f.read():
                    return 'plughw:%s,%s' % m.groups()
    return None


class Reader:
    """`tq-link cable`: abre UNA cámara por cable y le pasa a TQ Link su video y su voz. Va en su propio proceso, que systemd abre cuando
    TQ Link lo pide (tq-cable.socket): si la cámara o su controlador truenan, el directo no se entera.
    Las DJI ya mandan H.264 por USB y así se queda. Lo del HDMI llega sin comprimir y lo comprime el chip."""
    FIRST, QUIET = 15, 4                 # segundos que se le esperan al primer cuadro, y a los demás
    ASKS = 60                            # su controlador pide el video 100 veces de entrada. Con menos que esto, la Box no lo dejó pedir

    def __init__(self, sock):
        self.sock, self.lock, self.line, self.child = sock, threading.Lock(), None, None
        self.device, self.fed, self.going = None, False, threading.Lock()        # cuál abrió, si ya dio imagen, y que solo uno la cierre

    def say(self, kind, at=0, body=b''):
        with self.lock:
            self.sock.sendall(FEED.pack(kind, at, len(body)) + body)

    def leave(self, why=None):
        """Suelta la cámara y se va. Avisa hasta que ya la soltó: si no, el siguiente intento la encontraba ocupada por este mismo."""
        if not self.going.acquire(blocking=False):
            threading.Event().wait()     # ya se está yendo por otro lado
        if self.child:
            with contextlib.suppress(OSError):
                self.child.kill()
        if self.line:
            t = threading.Thread(target=self.line._stop, daemon=True)
            t.start()
            t.join(2 if self.fed else .3)
            if t.is_alive() and self.device:       # su controlador espera el siguiente cuadro para cerrar, y si no llega nunca cierra
                t = threading.Thread(target=let_go, args=(self.device,), daemon=True)
                t.start()
                t.join(3)
        if why:
            with contextlib.suppress(OSError):
                self.say(b'E', 0, why.encode()[:300])
        os._exit(0)

    def watch(self):
        with contextlib.suppress(OSError):
            while self.sock.recv(64):
                pass
        self.leave()                     # TQ Link colgó

    def ways(self, g, source, index=0):
        """Las filas que se intentan, de la mejor a la que sea. La salida va a 30 cuadros: más solo calienta la cámara."""
        end = ' ! h264parse config-interval=0 ! video/x-h264,stream-format=avc,alignment=au ! appsink name=sale sync=false max-buffers=90 enable-last-sample=false'
        if os.environ.get('TQ_PC'):
            return ['videotestsrc is-live=true ! video/x-raw,width=640,height=360,framerate=30/1 ! x264enc speed-preset=ultrafast tune=zerolatency key-int-max=30' + end]
        if source == 'hdmi':
            return ['v4l2src device=/dev/hdmirx ! videorate ! video/x-raw,framerate=30/1 ! queue max-size-buffers=4 ! '
                    + g.knobs('mpph264enc', zero_copy_pkt=0, qp_max=40, gop=30, bps=10000000, width=1920, height=1080) + end]
        name = next((x for x in ('libuvch264src', 'libuvch26xsrc') if g.has(x)), None)
        size = 'video/x-h264,width=%d,height=%d'
        return [name + ' index=%d ! ' % index + caps + ' ! identity name=llega silent=false ! queue' + end for caps in (
            size % (1920, 1080) + ',framerate=[1/1,30/1]', size % (1920, 1080), size % (1280, 720) + ',framerate=[1/1,30/1]', 'video/x-h264')] if name else []

    def sound(self, source, device):
        """La voz la oye el mismo proceso aparte del receptor USB. Si falla, la imagen sigue y se vuelve a intentar."""
        told = None
        while True:
            where, why = its_sound(source, device), 'no trae sonido'
            if where:
                p = self.child = subprocess.Popen([sys.executable, '-I', '-B', os.path.abspath(__file__), 'oido', where],
                                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
                while True:
                    head = p.stdout.read(SOUND.size)
                    if len(head) < SOUND.size:
                        why = why if why != 'no trae sonido' else 'se cerró'
                        break
                    kind, at, size = SOUND.unpack(head)
                    body = p.stdout.read(size)
                    if kind == b'E':
                        why = body.decode('utf-8', 'replace')
                        break
                    try:
                        self.say(b'A', at, body)
                    except OSError:
                        self.leave()
                p.kill()
                p.wait()
            if why != told:
                told = why
                with contextlib.suppress(OSError):
                    self.say(b'N', 0, why.encode()[:200])
            time.sleep(5)

    def place(self, spots):
        """Con dos o más cámaras USB, qué número tiene la que se pidió (la primera de `spots`)."""
        if len(spots) < 2:
            return 0
        return [x for x in listed() if x in spots].index(spots[0])

    def astray(self, spots):
        """¿Se abrió otra? Pasa si conectaron o quitaron una justo en ese momento. Nunca se manda la imagen de una con el nombre de otra."""
        mine = set()
        for x in os.listdir('/proc/self/fd'):
            with contextlib.suppress(OSError):
                mine.add(os.readlink('/proc/self/fd/' + x))
        return bool(spots) and spots[0] not in mine and bool(mine & set(spots[1:]))

    def config(self, g, shot):
        text = g.g.gst_caps_to_string(g.g.gst_sample_get_caps(shot.sample))
        found = re.search(r'codec_data=\(buffer\)([0-9a-f]+)', g.c.string_at(text).decode())
        g.g.g_free(text)
        return bytes.fromhex(found[1]) if found else None

    def run(self):
        source, _, port = self.sock.recv(64).decode('ascii', 'replace').strip().partition(' ')
        if source not in Cable.NAMES:
            return self.leave()
        wired = source != 'hdmi'
        threading.Thread(target=self.watch, daemon=True).start()
        with contextlib.suppress(OSError), open('/proc/self/oom_score_adj', 'w', encoding='ascii') as f:
            f.write('800')               # si falta memoria, que se vaya esta cámara y no el directo
        pc = os.environ.get('TQ_PC')
        found, spots = plugged() if not pc else {}, []
        if pc:
            state, device = 'listo', ''
        elif wired:
            state, _, device, who = next((x[:4] for x in found['usb'] if x[2] == port), ('no', '', '', ''))
            spots = [spot(x[2]) for x in sorted(found['usb'], key=lambda x: x[2] != device) if x[0] == 'listo']
        else:
            state, _, device = found['hdmi']
        if state != 'listo':
            return self.leave('fuera' if state == 'no' else state)
        if wired and not pc:
            until = time.monotonic() + 5
            while held(device) and time.monotonic() < until:
                time.sleep(.2)           # la vez anterior todavía la está soltando
            if held(device):
                return self.leave('ocupado')
            self.device = device
            # Su controlador guarda en HOME cómo viene el video y lo separa por número, no por cámara: así no se cruzan.
            home = os.path.join(os.environ.get('HOME', '/tmp'), who)
            with contextlib.suppress(OSError):
                os.makedirs(home, exist_ok=True)
                os.environ['HOME'] = home
        try:
            g = Gst()
            lost = [x for x in ('h264parse', 'appsink', *(() if pc or wired else ('v4l2src', 'videorate', 'mpph264enc'))) if not g.has(x)]
            ways = [] if lost else self.ways(g, source, self.place(spots))
        except ValueError:
            return self.leave('falla la desconectaron')
        except (OSError, AttributeError) as e:
            return self.leave('piezas %s' % e)
        if not ways:
            return self.leave('piezas %s' % ', '.join(lost or ['libuvch264src']))
        why, shot, asked = '', None, urbs(device) if self.device else None
        for text in ways:
            try:
                self.line = Line(g, text)
            except RuntimeError as e:
                why = why or str(e)
                continue
            shot, why = self.wait(self.FIRST)
            if shot or not why:          # arrancó y no llegó nada: con otro tamaño sería igual
                break
            self.line._stop()
            self.line = None
        if not shot:
            busy = 'busy' in why.lower()
            if self.device and not why:
                return self.leave(self.silence(asked, next((x[4] for x in found['usb'] if x[2] == device and len(x) > 4), {})))
            return self.leave(('ocupado ' if busy else 'senal ' if source == 'hdmi' or not why else 'falla ') + why)
        if self.astray(spots):
            return self.leave('falla se abrió otra cámara')
        self.fed = True
        threading.Thread(target=self.sound, args=(source, device), daemon=True).start()
        # La hora de cada cuadro es la de cuando se grabó, en el mismo reloj que la voz: van juntas sin adivinar.
        start, told = g.g.gst_element_get_base_time(self.line.line) / 1e6, None
        while shot:
            data = g.read(shot.buffer)
            key = whole(data)
            if key:
                now = self.config(g, shot)
                if now and now != told:
                    told = now
                    self.say(b'C', 0, now)
            if told:
                self.say(b'K' if key else b'V', start + shot.at, data)
            shot, why = self.wait(self.QUIET)
        self.leave(('falla ' if why and wired else 'senal ') + why)

    def silence(self, before, more):
        """Abrió bien y no llegó imagen: de qué lado está la falla, medido. Su controlador no lo dice, ni cuando la Box no lo dejó pedir."""
        now, got = urbs(self.device), self.line.passed('llega')
        asked = now - before if None not in (now, before) else None
        facts = ['USB a %s' % more['mb']] if more.get('mb') else []
        if asked is not None:
            facts.append('%d pedidos' % asked)
        kind, text = 'callada', 'se le pidió el video y no llegó imagen'
        if got:
            kind, text = 'ilegible', 'llega video, pero no se entiende'
        elif asked is not None and asked < self.ASKS:
            kind, text = 'rechazo', 'la Box no le pudo pedir el video'
            with contextlib.suppress(OSError), open('/sys/module/usbcore/parameters/usbfs_memory_mb', encoding='ascii') as f:
                facts.append('límite de %s MB' % f.read().strip())
        return 'senal:%s %s' % (kind, '; '.join([text] + [', '.join(facts)] * bool(facts)))

    def wait(self, seconds):
        until = time.monotonic() + seconds
        while time.monotonic() < until:
            shot = self.line.pull(0.25)
            if shot:
                return shot, ''
            why = self.line.trouble()
            if why:
                return None, why
        return None, ''


def reader():
    sock = socket.socket(fileno=os.dup(0))
    sock.settimeout(None)
    # Solo el servicio de TQ Link puede ver tus cámaras.
    who = struct.unpack('3i', sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]
    allowed = {0}
    with contextlib.suppress(OSError):
        allowed.add(os.stat('/run/tq-link').st_uid)
    if who not in allowed:
        sys.exit('No es TQ Link')
    r = Reader(sock)
    try:
        r.run()
    except OSError:
        r.leave()
    except Exception as e:
        r.leave('falla %s: %s' % (type(e).__name__, e))


class Cord:
    """La conexión de una cámara por cable, con lo mismo que tiene la de una por WiFi."""
    def __init__(self, cable):
        self.camera, self.transport, self.reason, self.abort = None, self, 'cable', cable.abort

    def get_extra_info(self, name):
        return None


class Seats:
    """Cuál cámara USB va en cuál lugar. La que está prendida es dueña del suyo aunque se desconecte o cambie de puerto:
    si conectas otra, sale aparte y apagada. Nunca se prende una que no pediste."""
    SHAKY, WHILE, RECENT = 3, 300000, 60000   # tantas desconexiones en tanto rato ya no son casualidad, si daba imagen hace poco

    def __init__(self, studio):
        self.studio, self.at = studio, {}
        self.nets, self.gone = {}, {}         # lo que da WiFi o internet por USB, y lo que se cayó: {dónde: (qué es, desde cuándo)}
        # Lo último que se vio conectado. Lo mira un hilo aparte: con un cable flojo esa lectura puede tardar segundos y el video no la espera.
        self.now, self.mics, self.extra = None, [], 0
        self.here, self.drops, self.power = {}, {}, {}   # {quién: qué conexión}, {quién: cuándo se ha caído}, {entrada: cortes de corriente contados}
        self.surged, self.twins, self.shared = {}, set(), set()
        self.seen, self.stuck = None, False

    def keep(self, scan, tell, every=1.0):
        """El hilo que mira. [tell] lleva lo que encontró al hilo del video."""
        while True:
            try:
                got = scan()
            except Exception as e:               # una lectura rara no deja a la Box sin volver a mirar
                log('Cables: %s: %s' % (type(e).__name__, e), 'Cables: %s' % type(e).__name__)
                got = None
            try:
                if got:
                    tell(*got)
            except RuntimeError:                 # el programa ya se está cerrando
                return
            time.sleep(every)

    def scan(self):
        now = plugged()
        # También las entradas de las que ya se fue: al cortar la corriente la cámara desaparece.
        return now, aboard(), microphones(), {port: surges(port) for port in {x[2] for x in now['usb']} | set(list(self.power))}

    def saw(self, now, nets, mics, power=None):
        """Ya en el hilo del video."""
        self.mics, self.now, self.seen = mics, self.look(now, nets), ms()
        self.trace(now['usb'], power or {}, self.seen)

    def news(self, now):
        """Si algo conectado por USB tiene pasmado al sistema. Lo demás sigue, pero conviene que quede dicho."""
        stuck, before = self.seen is not None and now - self.seen > 10000, self.stuck
        self.stuck = stuck
        return 'Algo conectado por USB no contesta. Lo demás sigue igual' if stuck and not before else None

    def trace(self, usb, power, at):
        """Lo que solo se nota con el tiempo: desconexiones seguidas y entradas que cortan la corriente."""
        here = {(x[3], x[2]): x[4].get('n') for x in usb if len(x) > 4}
        # Solo si estaba dando imagen: si no daba y la desconectas tú para probar, el cable no tiene la culpa.
        giving = {c.shown[0] for c in self.studio.cables if at - c.shown[1] < self.RECENT}
        for spot, n in self.here.items():
            if here.get(spot) != n and spot[0] in giving:        # ya no está, o se volvió a conectar entre una mirada y otra
                self.drops.setdefault(spot[0], collections.deque(maxlen=20)).append(at)
        self.here = here
        for who in list(self.drops):
            while self.drops[who] and at - self.drops[who][0] > self.WHILE:
                self.drops[who].popleft()
            if not self.drops[who]:
                del self.drops[who]
        for port, n in power.items():
            if n is not None:
                if n > self.power.get(port, n):
                    self.surged[port] = at
                self.power[port] = n
        self.surged = {port: when for port, when in self.surged.items() if at - when < self.WHILE}
        names = collections.Counter(x[3] for x in usb)
        self.twins = {who for who, n in names.items() if n > 1}
        buses = collections.Counter(x[2].partition('-')[0] for x in usb if x[0] == 'listo')
        self.shared = {bus for bus, n in buses.items() if n > 1}

    def advice(self, found, fault=None, clue=None):
        """Lo que conviene decir de esa cámara, solo si se midió. Lo más grave primero."""
        if len(found) < 4 or not found[3]:
            return None
        state, _, port, who = found[:4]
        more = found[4] if len(found) > 4 else {}
        if port in self.surged:
            return 'corriente'
        if state == 'listo' and (more.get('mb') or 480) < 480:
            return 'lenta'
        if state == 'listo' and more.get('h264') is False:
            return 'formato'
        if fault == 'senal' and clue == 'rechazo':
            return 'rechazo'                     # no es la cámara: la Box no le pudo pedir el video
        if len(self.drops.get(who, ())) >= self.SHAKY:
            return 'floja'
        if fault in ('senal', 'falla') and port.partition('-')[0] in self.shared:
            return 'juntas'                      # dos cámaras en la misma entrada se reparten la velocidad
        return 'gemela' if who in self.twins else None

    def mind(self, nets, now):
        """Cuida lo demás que va por USB. Una cámara puede dejar sin corriente al adaptador WiFi, y con él se irían las inalámbricas."""
        if not any(c.wanted() for c in self.studio.cables if c.source != 'hdmi'):
            self.gone = {}
        else:
            for port, kind in self.nets.items():
                if port not in nets:
                    self.gone.setdefault(port, (kind, now))
                    log('Se desconectó de la Box %s, que va por USB' % ('el WiFi' if kind == 'wifi' else 'una red'))
        back = [kind for port, kind in nets.items() if port not in self.nets]       # volvió, aunque sea en otra entrada
        self.gone = {p: x for p, x in self.gone.items() if p not in nets and x[0] not in back and now - x[1] < 600000}
        self.nets = nets

    def lost(self, now):
        kinds = {kind for kind, since in self.gone.values() if now - since > 3000}
        return 'wifi' if 'wifi' in kinds else 'red' if kinds else None

    def beside(self, port):
        """¿Comparte entrada con el WiFi o con una red? En la misma se reparten la velocidad."""
        kinds = {kind for p, kind in self.nets.items() if port and p.partition('-')[0] == port.partition('-')[0]}
        return 'wifi' if 'wifi' in kinds else 'red' if kinds else None

    def look(self, now=None, nets=None):
        s, now = self.studio, now or plugged()
        self.mind(aboard() if nets is None else nets, ms())
        slots, free, taken = [c for c in s.cables if c.source != 'hdmi'], list(now['usb']) if s.token else [], {}
        owner = {c.source: s.owners.get(c.key) if c.wanted() else None for c in slots}

        def sit(match):
            for c in slots:
                x = next((x for x in free if c.source not in taken and match(c.source, x)), None)
                if x:
                    taken[c.source] = x
                    free.remove(x)
        sit(lambda f, x: owner[f] == [x[3], x[2]])
        sit(lambda f, x: not owner[f] and self.at.get(f) == (x[3], x[2]))
        sit(lambda f, x: owner[f] and owner[f][0] == x[3])
        sit(lambda f, x: owner[f] and owner[f][1] == x[2] and x[0] == 'modo')       # es la misma, que volvió a preguntar el modo
        sit(lambda f, x: not owner[f])
        self.at, self.extra = {f: (x[3], x[2]) for f, x in taken.items()}, len(free)
        return {'hdmi': now['hdmi'], **{c.source: taken.get(c.source, ('no', None, None, None)) for c in slots}}


class Cable:
    """Una cámara conectada por USB o HDMI. Para lo demás es una cámara más: al aire, recuadro, voz, respaldo y su búfer.
    Llega casi al instante y la inalámbrica no: si lo pides, espera lo mismo que ella para que vayan juntas."""
    NAMES = {'usb': 'Cámara USB', 'usb2': 'Cámara USB 2', 'hdmi': 'Cámara HDMI'}
    PATH = '/run/tq-cable/entrada'
    FIRST, PATIENCE = 40, 6              # segundos: la primera vez GStreamer revisa todas sus piezas
    REST = 10000                         # si tres veces seguidas no dio imagen, se intenta cada tanto: abrirla sin parar solo calienta la Box
    BUFFER, GUESS, CLOSE = 200, 500, 80  # búfer de fábrica, lo que suele tardar una DJI por WiFi, y qué diferencia ya no se nota

    def __init__(self, studio, source):
        self.studio, self.source = studio, source
        self.found, self.fault, self.why, self.mute = ('no', None, None), None, None, None
        self.clue, self.shown, self.let = None, (None, float('-inf')), False     # por qué no da imagen, quién la dio y cuándo, y si la apagaste tú
        self.writer, self.state = None, None
        self.equal, self.own, self.goal = True, self.BUFFER, None
        self.most = Studio.WAIT                                   # lo más que puede esperar: menos si manda más video del que cabe
        self.mate, self.mine, self.theirs = None, collections.deque(maxlen=1200), collections.deque(maxlen=1200)
        self.lags, self.last, self.checked = {}, None, 0.0        # {inalámbrica: cuánto después llega}, y la última medida sin confirmar
        self.tried, self.fails, self.again = None, 0, 0.0         # la que no abrió, cuántas veces seguidas y cuándo se le vuelve a intentar

    @property
    def key(self):
        return '%s-cable-%s' % (self.studio.token, self.source)

    @property
    def camera(self):
        return self.studio.cameras.get(self.key)

    def wanted(self):
        return self.key in self.studio.kinds and self.key not in self.studio.off

    def abort(self):
        if self.writer:
            self.writer.transport.abort()

    def stop(self):
        """La apagaste. También si apenas estaba abriendo: si no, ese intento seguía y le estorbaba al siguiente."""
        self.fault = self.why = self.clue = None
        self.fails, self.shown, self.let = 0, (None, float('-inf')), bool(self.writer)
        self.abort()

    def condition(self):
        c = self.camera
        if self.wanted() and c and c.link:
            return 'va'
        if self.found[0] != 'listo':
            return self.found[0]
        return 'listo' if not self.wanted() else self.fault or 'abre'

    # --- Ir a la par de la inalámbrica ---

    def pick(self, now):
        """Con cuál se compara: la inalámbrica que se ve, o la del recuadro, o la que haya."""
        s = self.studio
        ready = [c for c in s.cameras.values() if c.kind not in self.NAMES and c.link and c.alive(now)]
        return s.air if s.air in ready else self.mate if self.mate in ready else next((c for c in ready if c.key == s.inset.conf['k']), ready[0] if ready else None)

    def tick(self, now):
        c, state = self.camera, self.condition()
        if state != self.state:
            before, self.state = self.state, state
            text = {'no': 'desconectada', 'listo': 'conectada, sin usar', 'va': 'ya se ve', 'modo': 'falta elegir Webcam en la cámara',
                    'ocupado': 'la está usando otro programa', 'senal': 'no manda imagen', 'piezas': 'falta una pieza de video', 'viejo': 'falta instalar su servicio',
                    'falla': 'falló'}.get(state)
            if text and not (before is None and state in ('no', 'listo')):
                log('%s: %s%s' % (self.NAMES[self.source], text, ' (%s)' % self.why if self.why and state == self.fault else ''))
        if not c or not c.link:
            self.mate = None
            return
        if not self.equal:
            goal = self.own
        else:
            mate = self.pick(now)
            if mate is not self.mate:
                self.mate, self.last = mate, None
                self.theirs.clear()
            if not mate:
                if self.goal is not None:
                    return               # se fue la inalámbrica: no se da un brinco al aire por eso
                goal = self.own
            else:
                goal = min(max(mate.wait - self.studio.lead + mate.extra + self.lags.get(mate.key, self.GUESS), 0), Studio.WAIT)
                if now - self.checked > 8000:
                    self.checked = now
                    threading.Thread(target=self.measure, args=(list(self.mine), list(self.theirs), mate.key), daemon=True).start()
        goal = min(goal, self.most)
        if self.goal is None or abs(goal - self.goal) > (self.CLOSE if self.equal and self.mate else 0):
            self.goal = self.studio.waits[self.key] = round(goal)
            self.studio.stretch(c, self.goal + self.studio.lead)

    def measure(self, mine, theirs, key):
        """Se comparan los dos micrófonos. Una medida suelta puede ser casualidad: vale cuando sale igual dos veces seguidas."""
        got = lag(mine, theirs)
        if got is None:
            return
        if self.last and self.last[0] == key and abs(self.last[1] - got) <= self.CLOSE:
            self.lags[key] = max(0, (got + self.last[1]) // 2)
        self.last = key, got

    def note(self, camera, own):
        level = camera.habits.gains[-1] if camera.habits.gains else None
        if own and level is not None and self.equal and self.mate:
            if camera is self.camera:
                self.mine.append((own[0] + own[1][0], level))
            elif camera is self.mate:
                self.theirs.append((own[0] + own[1][0], level))

    def report(self):
        c = self.camera
        return {'f': self.source, 'k': self.key, 'n': self.found[1], 'quien': [self.found[3], self.found[2]] if self.found[3:] and self.found[3] else None, 'estado': self.condition(), 'igual': self.equal, 'propio': self.own,
                'espera': round(c.wait - self.studio.lead) if c and c.link else None, 'con': self.mate.key if self.equal and self.mate else None,
                'medido': self.lags.get(self.mate.key) if self.mate else None, 'sinVoz': self.mute if c and c.link else None,
                'junto': self.studio.seats.beside(self.found[2]) if self.source != 'hdmi' and self.found[0] in ('listo', 'modo') else None,
                'aviso': self.advice()}

    def advice(self):
        if self.source == 'hdmi':
            return None
        found = self.found
        if not found[3:] or not found[3]:        # se fue: lo que se sabe de la que estaba aquí
            who, port = self.studio.owners.get(self.key) or (None, None) if self.wanted() else (None, None)
            found = ('no', None, port, who)
        return self.studio.seats.advice(found, self.fault, self.clue)

    # --- Traerla ---

    async def run(self, look=None, every=1.5):
        look = look or (lambda: self.studio.seats.now or {})
        while True:
            try:
                self.found = look().get(self.source, self.found)
                if self.found != self.tried:
                    self.tried, self.fails, self.most = self.found, 0, Studio.WAIT       # es otra, o la volviste a conectar: sin esperar
                    self.fault = self.why = self.clue = None                             # ni culparla de lo de antes
                if self.wanted() and self.found[0] == 'listo':
                    if self.fails < 3 or ms() >= self.again:
                        self.fails += 1                          # listen() lo regresa a cero en cuanto da imagen
                        await self.listen()
                        self.again = ms() + self.REST
                elif not self.wanted():
                    self.fault, self.why, self.fails = None, None, 0
            except Exception as e:       # pase lo que pase con esta cámara, las demás siguen
                self.fault, self.why = 'falla', '%s: %s' % (type(e).__name__, e)
            await asyncio.sleep(every)

    async def listen(self):
        s, link, config, voiced = self.studio, Cord(self), None, False
        self.let = False
        try:
            reader, self.writer = await asyncio.open_unix_connection(os.environ.get('TQ_CABLE') or self.PATH)
        except OSError as e:
            self.fault, self.why = 'viejo', type(e).__name__
            return
        try:
            self.writer.write(('%s %s' % (self.source, self.found[2] or '')).strip().encode() + b'\n')
            while self.wanted():
                head = await asyncio.wait_for(reader.readexactly(FEED.size), self.PATIENCE if link.camera else self.FIRST)
                kind, at, size = FEED.unpack(head)
                if size > 8 << 20:
                    raise ValueError('mandó algo raro')
                body = await asyncio.wait_for(reader.readexactly(size), self.PATIENCE)
                if kind == b'E':
                    fault, _, self.why = body.decode('utf-8', 'replace').partition(' ')
                    self.fault, _, self.clue = fault.partition(':')
                    if self.fault == 'fuera':
                        self.fault = None
                    return
                if kind == b'N':
                    self.mute = body.decode('utf-8', 'replace')
                    log('%s, sonido: %s' % (self.NAMES[self.source], self.mute))
                elif kind == b'C':
                    config = b'\x17\0\0\0\0' + body
                    if link.camera:
                        s.take(link.camera, 9, 0, config)
                elif kind in (b'K', b'V'):
                    if not link.camera:
                        if kind == b'V' or not config or not self.wanted():
                            continue
                        self.goal = self.mute = None
                        s.waits[self.key] = self.own
                        self.mine.clear()
                        s.publish(link, self.key)
                        self.fault, self.why, self.clue, self.fails = None, None, None, 0
                        s.take(link.camera, 9, 0, config)
                    self.shown = self.found[3] if self.found[3:] else None, ms()
                    s.take(link.camera, 9, int(at), (b'\x17' if kind == b'K' else b'\x27') + b'\1\0\0\0' + body)
                elif kind == b'A' and link.camera:
                    if not voiced:
                        voiced, self.mute = True, None
                        s.take(link.camera, 8, 0, b'\xaf\0' + LISTENS)
                    s.take(link.camera, 8, int(at), b'\xaf\x01' + body)
        except (asyncio.IncompleteReadError, ConnectionError):
            if self.wanted() and not self.let:
                self.fault, self.why, self.clue = 'falla', 'se cerró', None
        except asyncio.TimeoutError:
            self.fault, self.why, self.clue = 'falla', 'dejó de contestar', None
        finally:
            s.silent(link, ordered=not self.wanted())
            self.abort()
            self.writer = None


class Studio:
    """Recibe a todas y saca una sola señal continua.
    · Cambia de cámara justo en un cuadro completo, así que no se ve ningún brinco.
    · Si la del aire se corta, deja fija su última imagen y, si hay otra, la pone. BELABOX no llega a notarlo.
    · Si después de HOLD segundos no volvió ninguna, suelta la señal para que en OBS entre tu pantalla de espera."""
    # Cuánto video comprimido puede estar en espera: cada inalámbrica, todas ellas juntas, y cada una por cable. Por USB una DJI manda unos
    # 40 Mbps y va a la par de la inalámbrica: con cinco segundos, lo más que se espera, son 25 MB. Aquí caben hasta 80 Mbps, y dentro de MemoryMax=320M.
    QUEUE_LIMIT, TOTAL_LIMIT, CABLE_LIMIT, FRAME_LIMIT = 20 << 20, 64 << 20, 48 << 20, 2048
    PORT, HOLD, FREEZE, MUTE, HUSH, BACK, WAIT = 1937, 20000, 1500, 1000, 300, 5000, 5000
    LOOSE = 45     # cuánto puede bailar la voz contra la imagen antes de acomodarla, en ms: menos de eso no se nota en los labios
    DUMB, WAKES = 3000, 2000       # cuánto silencio total se le aguanta a un micrófono si pediste cambiarlo, y cuánto debe sonar para volver
    EARLY, FRESH = 600, 200        # adelantar el respaldo solo con otra imagen en movimiento
    # Búfer automático: hasta cuánto crece, cuánto deja de sobra, y cuánto devuelve después de cuánto rato tranquilo.
    EXTRA, MARGIN, LESS, CALM = 2000, 150, 250, 180000
    JITTER = 15   # menos de medio cuadro a 30 fps no justifica añadir 150 ms de búfer

    def __init__(self, out=('127.0.0.1', 1935)):
        self.target, self.links, self.cameras = out, [], {}
        self.past = {}    # solo el contador y el motivo de las cámaras registradas que ya se retiraron
        self.token, self.kinds, self.off, self.waits, self.autos = None, {}, set(), {}, set()
        self.alarm = lambda at: None      # pide que se llame a flow() a esa hora
        self.registered = False
        self.chosen = self.voice = None
        self.spare = True
        self.only = False                 # con un micrófono fijo: si falla, silencio en vez de otro
        self.swaps = False                # si un micrófono llega en silencio total, que se oiga otro. Apagado: a lo mejor lo callaste a propósito
        self.refused = self.measured = float('-inf')
        self.out = self.air = self.talker = None
        self.wrong, self.again, self.picked = None, float('-inf'), False
        # Lo de la salida, por si llega una orden antes de que BELABOX la acepte por primera vez.
        self.cut, self.frozen, self.header, self.voiced, self.dimensions = True, None, None, None, None
        self.epoch = self.shown = self.heard = 0.0
        self.lips, self.lead = {}, 0    # {cámara: cuánto se le suma a su voz}, y cuánto se atrasó la imagen de todas para poder adelantarla
        self.jump = False               # acabas de cambiar el ajuste de la voz: lo que sigue va a su hora exacta
        self.cuts = self.longest = self.fixes = 0      # cuántas veces se cortó la voz al aire, la peor en ms, y pedazos acomodados
        self.beat = None                  # de qué reloj y de qué hora de cámara es el último pedazo de voz que salió
        self.clock = Clock()
        self.real = self.spoke = float('-inf')
        self.hidden = self.leaving = None         # la tapa, mientras el directo está tapado, y cuándo pediste quitarla
        self.clean, self.sure = float('-inf'), None      # nada grabado antes de esa hora se enseña, y desde cuándo el mezclador ya va limpio
        self.inset = Inset(self)
        self.searches = Searches()
        self.searches.busy = self.busy
        self.detours = Detours()
        self.detours.links = self.sending
        self.stops = Stops(self.searches, self.detours.during)
        self.ear = Ear(self)
        self.cables, self.seats, self.owners = [Cable(self, x) for x in Cable.NAMES], Seats(self), {}

    # --- Entradas ---

    def busy(self):
        """Las direcciones de la Box por las que está entrando video."""
        # Una búsqueda durante un atasco agrava la pausa. Proteger hasta
        # cerrar la publicación. Searches.linked permite recuperar una red caída.
        return {addr[0] for link in list(self.links) if link.camera
                for addr in [link.transport.get_extra_info('sockname')] if addr}

    def sending(self):
        """Las conexiones de las cámaras: [(cámara, dirección de la Box, la de la cámara, cuándo se oyó)]."""
        found = []
        for link in list(self.links):
            camera, own, peer = link.camera, link.transport.get_extra_info('sockname'), link.transport.get_extra_info('peername')
            if camera and own and peer and own[0] != peer[0]:
                found.append((camera.key.split('-', 1)[-1], own[0], peer[0], link.heard))
        return found

    def level(self, camera):
        """Con cuánta señal llega, si está en el WiFi que crea la Box."""
        peer = camera.link and camera.link.transport.get_extra_info('peername')
        level = self.detours.signal.get(peer[0], (None,))[-1] if peer else None
        return {'dbm': level} if level else {}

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

    def silent(self, link, ordered=False):
        """Dejó de mandar."""
        camera, link.camera = link.camera, None
        if camera and camera.link is link:
            camera.link = None
            camera.breaks += 1
            camera.reason = getattr(link, 'reason', 'desconexion')
            log('%s dejó de mandar video (%s)' % (camera.key.split('-', 1)[-1], 'apagada por orden' if ordered else camera.reason))

    def retire(self, camera):
        del self.cameras[camera.key]
        if camera.key in self.kinds and camera.breaks:
            self.past[camera.key] = camera.breaks, camera.reason

    def publish(self, link, key):
        camera = self.cameras.get(key) or self.cameras.setdefault(key, Camera(key, self.kind(key)))
        if key in self.past:
            camera.breaks, camera.reason = self.past.pop(key)
        if camera.link is link:
            return
        if link.camera:
            self.silent(link)
        # La misma llave otra vez: la cámara se reconectó y la conexión anterior se quedó colgada. Vale la nueva.
        old, still = camera.link, camera.still
        camera.reconnect()
        camera.kind, camera.link, link.camera, camera.wait = self.kind(key), link, camera, self.waits.get(key, 0) + self.lead
        camera.auto = key in self.autos
        if old:
            camera.breaks += 1
            camera.reason = 'reemplazo'
            old.camera = None
            old.transport.abort()
        if not camera.line:
            self.inset.discontinuity(camera)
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
        if kind == 9 and body[0] & 0x8F == 7 and body[1:2] == b'\1' and len(body) < 9:
            return          # no cabe ni la medida de un pedacito de imagen: es basura y BELABOX no tiene por qué recibirla
        now = ms()
        camera.count[1] += len(body)
        # Los encabezados no traen buena hora. Van detrás de lo último de su pista.
        timed = len(body) > 5 and body[0] & 0x8F == 7 and body[1] == 1 if kind == 9 else len(body) > 2 and body[0] >> 4 == 10 and body[1] != 0
        if timed:
            if kind == 9:
                if math.isfinite(camera.received):
                    self.stops.add(camera.key.split('-', 1)[-1], camera.received, now)
                if now - camera.received >= self.FRESH:
                    camera.arriving = now
                camera.received = now
                camera.arrivals.advance(now)
                if body[0] >> 4 == 1:
                    camera.keyframe = now
            at = camera.clock(ts, now, kind) + camera.wait + camera.extra
            if camera.auto and now - at > self.JITTER:
                at += self.grow(camera, now - at, now)
            if kind == 8:
                at += camera.lip
        else:
            at = next((due for due, track, _, _ in reversed(camera.line) if track in (0, kind)), now)
        own = (ts, camera.base, now) if timed else None
        if (own and kind == 8 and camera.resume and camera.resume[1] is camera.base
                and ts + camera.lip < camera.resume[0]):
            return  # la voz llegó por separado, antes del punto al que se saltó
        direct = self.inset.virtual and camera is not self.ear.camera
        if not camera.line and at - now < 1 and not (direct and timed):
            return self.play(camera, kind, at, body, own)
        if self.full(camera, len(body)):
            at -= self.squeeze(camera)
        if self.full(camera, len(body)):
            log('Búfer lleno: se reconecta solo la entrada afectada')
            if camera.link:
                link = camera.link
                link.reason = 'bufer'
                self.silent(link)
                link.transport.abort()
            return
        if camera.enqueue(at, kind, body, own):
            self.alarm(at)

    def full(self, camera, more):
        """¿Ya no cabe? Lo que esperan las de cable no le quita lugar a las inalámbricas."""
        if len(camera.line) >= self.FRAME_LIMIT:
            return True
        if camera.kind in Cable.NAMES:
            return camera.queued + more > self.CABLE_LIMIT
        return camera.queued + more > self.QUEUE_LIMIT or sum(c.queued for c in self.cameras.values() if c.kind not in Cable.NAMES) + more > self.TOTAL_LIMIT

    def squeeze(self, camera):
        """Una por cable que manda más de lo que cabe: espera menos y se adelanta a la inalámbrica, pero no se corta. Regresa cuánto se adelantó."""
        cable = next((x for x in self.cables if x.camera is camera), None)
        if not cable or camera.wait <= self.lead or not camera.line:
            return 0
        held = camera.wait - max(camera.line[0][0] - ms(), 0)       # cuánto tiempo de video es lo que ya no cabe
        before, cable.most = camera.wait, max(0, round(held * .9 - self.lead))
        cable.goal = self.waits[camera.key] = cable.most
        self.stretch(camera, cable.most + self.lead)
        log('%s manda más video del que cabe: espera %.1f s' % (cable.NAMES[cable.source], cable.most / 1000))
        return before - camera.wait

    def play(self, camera, kind, at, body, own=None):
        if kind == 0:   # aquí termina la parte guardada de la conexión anterior
            camera.pace = camera.resume = None
            camera.catching = False
            self.inset.discontinuity(camera)
            camera.playback = Pauses()
            camera.played, camera.moving = None, None
            camera.avc = camera.aac = camera.still = camera.wrong = camera.gop = None
            camera.video = camera.sound = float('-inf')
            if self.air is camera:
                self.cut = True
            return
        if own:
            camera.taken = own[0] + own[1][0]
            if camera.habits.base is not own[1]:
                camera.habits.fresh(own[1])
        if kind == 8:
            self.sound(camera, at, body, own)
        else:
            self.video(camera, at, body, own)

    def flow(self):
        """Saca de cada fila lo que ya le toca. Regresa a qué hora sale lo siguiente."""
        now, following = ms(), float('inf')
        for camera in [*self.cameras.values(), self.ear.camera]:
            try:
                while camera.line:
                    due = camera.line[0][0]
                    if self.inset.virtual and camera is not self.ear.camera and due - now < 1:
                        due = camera.recover(now)
                    if due - now >= 1:
                        following = min(following, due)
                        break
                    kind, _, body, own = self.next(camera)
                    self.play(camera, kind, due, body, own)
            except Exception as e:        # lo raro de una cámara no detiene a las demás: solo esa se conecta de nuevo
                log('%s: %s: %s' % (camera.key.split('-', 1)[-1], type(e).__name__, e), 'Entrada: %s' % type(e).__name__)
                if camera.link:
                    link, camera.link.reason = camera.link, 'bufer'
                    self.silent(link)
                    link.transport.abort()
                self.inset.discontinuity(camera)
                camera.start()
                self.cut = self.cut or camera is self.air
        return following

    @staticmethod
    def next(camera):
        at, kind, body, own = camera.line.popleft()
        camera.queued -= len(body)
        return kind, at, body, own

    def grow(self, camera, late, now):
        """Búfer automático. Llegó tarde y la imagen ya se detuvo ese tanto: en vez de saltarse lo que venía, se queda así de atrás,
        y el siguiente tirón igual de largo ya no se nota. Regresa cuánto creció."""
        if now - camera.since < 3000:
            return 0                  # recién conectada llega todo junto: eso no dice cómo está el WiFi
        much = max(min(late + self.MARGIN, self.EXTRA - camera.extra, self.WAIT - camera.wait - camera.extra), 0)
        camera.extra += much
        camera.busy = now
        camera.move(much)
        return much

    def relax(self, camera, now):
        """Lo que creció solo se devuelve de a poco, después de un rato sin necesitarlo."""
        if not camera.extra:
            return
        much = min(self.LESS, camera.extra) if camera.auto else camera.extra
        # El último escalón puede ser menor de 250 ms. No exigir una demora negativa
        # para volver a un búfer pequeño. Se tolera la misma variación que en take().
        remaining = camera.wait + camera.extra - much
        if camera.worst[-2] > max(self.JITTER, remaining - min(remaining / 2, self.MARGIN)):
            camera.busy = now
        if now - camera.busy > self.CALM or not camera.auto:
            camera.busy = now
            camera.extra -= much
            self.shift(camera, -much)

    # --- La voz con los labios ---

    def ahead(self):
        """Cuánto se atrasan todas las imágenes para que la voz pueda salir antes. Solo si sus búferes no alcanzan para lo que pediste."""
        ear, cams = self.ear, [c for c in self.cameras.values() if c.kind != 'fly']
        asked = [self.waits.get(c.key, 0) + self.lips[c.key] for c in cams if self.lips.get(c.key, 0) < 0 and (self.voice in (None, c.key) or c is self.talker)]
        if self.voice == Ear.KEY and ear.asked() < 0:
            asked.append(ear.reach(False) + ear.asked())
        return round(min(max([Ear.LEAST - x for x in asked] + [0]), self.spareroom()))

    def spareroom(self):
        return max(self.WAIT - max([self.waits.get(k, 0) for k in self.kinds if k not in self.off] + [self.waits.get(k, 0) for k in self.cameras] + [0]), 0)

    def lips_tick(self, now):
        lead = self.ahead()
        if lead != self.lead:
            self.lead = lead
            for c in self.cameras.values():
                self.stretch(c, self.waits.get(c.key, 0) + lead)
        for c in self.cameras.values():
            room = c.wait + c.extra
            lip = round(max(self.lips.get(c.key, 0), min(room, Ear.LEAST) - room))
            if lip == c.lip:
                continue
            for _ in c.tune(lip, now):
                pass                      # lo que ya no alcanzó a salir se salta: es el tanto que se adelantó
            if self.talker is c:
                self.beat, self.jump = None, True
            if c.line:
                self.alarm(c.line[0][0])

    def stretch(self, camera, wait):
        """Le cambia el búfer sin desconectarla. Más largo: se detiene ese tanto. Más corto: se salta ese tanto."""
        much, camera.wait = wait - camera.wait, wait
        # Lo que ya había crecido solo cuenta como parte del búfer nuevo.
        used = max(min(camera.extra, much), 0)
        camera.extra -= used
        self.shift(camera, much - used)

    def shift(self, camera, much):
        now = ms()
        if not much or not camera.there():
            return
        camera.move(much)
        if camera is self.ear.camera and self.talker is camera:
            self.beat, self.jump = None, True      # sin esto, un cambio chico se perdía en la tolerancia de abajo
        if much > 0:
            camera.hold = now + much      # no se cayó: la de respaldo no tiene por qué entrar
        else:
            skipped = []
            while camera.line and camera.line[0][0] <= now:
                skipped.append(self.next(camera))
            # De lo saltado se aprovecha desde el último cuadro completo: así la imagen brinca al presente sin quedarse quieta.
            start = max((i for i, (kind, _, body, _) in enumerate(skipped) if kind == 9 and len(body) > 5 and body[0] >> 4 == 1 and body[1] == 1), default=0)
            camera.lag = None
            for i, (kind, at, body, own) in enumerate(skipped):
                if kind == 0 or body[1:2] == b'\0':
                    self.play(camera, kind, at, body, own)
                elif kind == 9 and i >= start:
                    self.play(camera, kind, at, body, own)
                elif kind == 9:
                    self.inset.discontinuity(camera)
                    camera.gop = None
                    self.cut = self.cut or camera is self.air
        if camera.line:
            self.alarm(camera.line[0][0])

    def video(self, camera, at, body, own=None):
        now = ms()
        if body[0] & 0x80 or body[0] & 15 != 7:
            camera.wrong = 'h265' if body[0] & 15 == 12 or body[1:5] == b'hvc1' else 'formato'
            return
        if len(body) < 6 or body[1] > 1:
            return
        if body[1] == 0:
            if camera.avc != body:
                camera.still = camera.gop = None
                self.inset.discontinuity(camera)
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
        # La vigilancia solo corre una vez por segundo. Un corte de 1,6 s
        # puede activar el respaldo y terminar entre dos de esas revisiones.
        if now - max(camera.video, camera.hold) >= (self.EARLY if self.inset.virtual else self.FREEZE):
            camera.good = None
        if now - camera.video >= self.FRESH or camera.moving is None:
            camera.moving = now
        # Los máximos de entrada y salida de diez segundos pueden ser de dos
        # episodios distintos. Aquí se miden los mismos dos cuadros en ambos lados.
        prev = camera.played
        if (own and prev and prev[1] is own[1] and camera.hold <= camera.video
                and now - camera.video >= 500 and now - camera.noted >= 5000):
            camera.noted = now
            log('%s pausa tras el búfer de %.0f ms. Entre esos cuadros pasaron %d ms en el reloj RTMP y %.0f ms al recibirlos'
                % (camera.key.split('-', 1)[-1], now - camera.video, own[0] - prev[0], own[2] - prev[2]))
        camera.played = own
        camera.playback.advance(now)
        camera.video = now
        camera.count[0] += 1
        if own:
            camera.habits.video(own[0], key)
        if key:
            camera.still = body
        if camera.taken < self.clean:     # de cuando estaba tapado: eso ya no se enseña, aunque salga después del búfer
            return self.forget(camera)
        camera.old = camera.old and not key
        if not self.inset.virtual and self.inset.link and (self.inset.live or camera is not self.air):
            # La directa ya sabe ponerse al día cuando viene siempre atrasada. Con el recuadro nadie más lo haría, y se quedaría fija.
            much = camera.always(now - at, now)
            # A la grande se le mueven juntas imagen y voz en cuanto se nota: la mezcla sale siempre a su hora y su voz se adelantaría.
            if much > (200 if camera is self.air else 1000 if camera is self.talker else 300):
                if much > 1000:
                    log('%s viene %d ms tarde: se acomoda' % (camera.key.split('-', 1)[-1], much))
                camera.push(much)
                camera.half = float('-inf'), 0, float('inf')
                at += much
        if key:
            camera.gop, camera.heavy = [], 0
        if camera.gop is not None:
            camera.gop.append((at, body))
            camera.heavy += len(body)
        self.inset.feed(camera, at, body, key)
        if camera.gop and (len(camera.gop) > 600 or camera.heavy > 8 << 20):
            camera.gop = None
        if not (self.out and self.out.on):
            return
        if self.leaving is not None and self.clear(camera, key):
            self.uncover()
        if self.inset.live:               # lo que se ve ya viene del mezclador
            if camera is self.air:
                self.real = now
            return
        if self.hidden:                   # no sale, pero se sigue escogiendo cuál va: al destapar ya está puesta
            if camera is self.want(now):
                if self.air is not camera:
                    log('Al aire: %s' % camera.key.split('-', 1)[-1])
                if camera.key == self.chosen:
                    self.picked = False
                self.air, self.cut, self.real = camera, False, now
            return
        if camera is self.air and not self.cut:
            return self.show(camera, at, body)
        if camera is not self.want(now):
            return
        group = [(at, body)]
        if not key:
            # Con la imagen quieta, o si tú pediste el cambio, no se espera al próximo cuadro completo, que puede
            # tardar segundos: se sigue desde el último que ya llegó.
            if not (self.cut or self.picked and camera.key == self.chosen) or not camera.gop or at - self.epoch < self.shown - 250:
                return
            group = list(camera.gop)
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
        for at, body in group:
            self.show(camera, at, body)

    def metadata(self, camera, at):
        self.dimensions = camera.width, camera.height
        self.out.send(18, at, amf('@setDataFrame', 'onMetaData', {
            'width': camera.width, 'height': camera.height, 'framerate': 30, 'videocodecid': 7, 'audiocodecid': 10}))

    def show(self, camera, at, body):
        if self.hidden and camera is not self.hidden:
            return
        if camera.avc != self.header:
            if body[0] >> 4 != 1:
                return                    # al destapar, el mezclador va a media secuencia: se espera su próximo cuadro completo
            if self.dimensions != (camera.width, camera.height):
                self.metadata(camera, max(self.shown, 0))
            self.header = camera.avc
            self.out.send(9, max(self.shown, 0), camera.avc)
        self.shown = max(at - self.epoch, self.shown + 1)
        if camera is self.hidden:
            self.frozen = camera.still
        elif camera is not self.inset:
            self.real, self.frozen = ms(), camera.still
        self.out.send(9, self.shown, body)

    def hide(self, on):
        """Tapa el directo sin cortarlo: imagen negra y silencio, aunque no haya ninguna cámara. Lo de adentro sigue andando."""
        if not on:
            if self.hidden and self.leaving is None:
                # La quita video(), con la primera imagen de ahora. Lo del búfer, o lo último de una cámara que se cortó,
                # puede ser justo lo que estabas tapando.
                self.leaving = self.clean = ms()
                self.sure = None
                for c in self.cameras.values():
                    self.forget(c)
            return
        self.leaving = None
        if self.hidden:
            return
        log('Directo tapado')
        self.hidden = Cover(self.dimensions[1] if self.dimensions else 1080)
        self.inset.cover()
        if self.out and self.out.on:
            self.spoke = float('-inf')    # el silencio empieza ya, sin esperar a que falte la voz
            self.blacken(ms())

    def forget(self, camera):
        camera.old, camera.gop = True, None
        self.inset.discontinuity(camera)

    def clear(self, camera, key):
        """Mientras se destapa: ¿lo que se vería ya es de después de que lo pediste? video() solo deja pasar lo nuevo, pero
        el mezclador repite su última imagen mientras no le llega otra: que confirme que ya dibujó lo nuevo de las dos."""
        now, i = ms(), self.inset
        if camera is not self.want(now):
            return False
        if not i.live and not i.virtual:
            return key
        small = i.partner(now) if i.conf['on'] else None
        # A la chica se le espera un rato. Si no llega se destapa sin ella.
        drawn = i.live and camera is self.air and 'grande' in i.state and i.main_ready() and (
            i.painted() if i.seen else not small or now - self.leaving > 8000)
        self.sure = (self.sure or now) if drawn else None
        return bool(drawn and now - self.sure > i.delay + 100)

    def uncover(self):
        log('Directo destapado')
        self.hidden = self.leaving = self.frozen = None
        self.inset.cover()
        self.real = ms()
        self.cut = self.cut or not self.inset.live

    def blacken(self, now):
        """Los cuadros negros que ya tocan, a 30 por segundo."""
        if self.inset.virtual:
            return
        here = now - self.epoch
        if self.header != self.hidden.avc:
            return self.show(self.hidden, now, self.hidden.next())
        if here - self.shown > 1000:
            self.shown = here - 34
        while here - self.shown > 33:
            self.show(self.hidden, self.epoch + self.shown + 1000 / 30, self.hidden.next())

    def covered(self):
        """¿De verdad ya no se ve ni se oye nada? El relevo de la salida directa lo confirma aparte."""
        return bool(self.hidden) and (not (self.out and self.out.on) or not self.inset.virtual or bool(self.inset.link and self.inset.state.get('tapado')))

    def sound(self, camera, at, body, own=None):
        now = ms()
        if body[0] >> 4 != 10:
            camera.odd = now
            return
        if len(body) < 3:
            return
        if body[1] == 0:
            camera.aac = body if len(body) > 3 else None
            return
        if not camera.aac:
            return
        if self.inset.virtual and not quiet(camera.aac):
            camera.odd = now             # AAC, pero de un tipo que la salida directa no decodifica
            return
        camera.sound = now
        if blank(body[2:]):
            # Uno que suena un instante y se vuelve a callar sigue descompuesto: no se le espera otra vez desde cero.
            camera.blank = camera.blank or (now - self.DUMB if now - camera.woke < self.WAKES else now)
        elif camera.blank:
            camera.woke, camera.blank = now if now - camera.blank > self.DUMB else camera.woke, None
        said = own and camera.habits.sound(own[0], body[2:])
        self.ear.note(camera, own)
        for cable in self.cables:
            cable.note(camera, own)
        if said:
            log('%s: %s' % (camera.key.split('-', 1)[-1], said))
        if not (self.out and self.out.on) or self.hidden or camera.taken < self.clean or camera is not self.talks(now):
            return
        at -= self.epoch
        step, self.beat = own[0] - self.beat[1] if own and self.beat and self.beat[0] is own[1] else 0, own and (own[1], own[0])
        if 0 < step < 200:
            # Va pegada al pedazo anterior. La diferencia entre su reloj y el de aquí baila con el WiFi, y seguirla al pie de la letra
            # encimaba o separaba pedazos: se oye como un tronido. Si ya se alejó, se salta o se repite uno solo.
            off = at - self.heard - step
            self.fixes += self.LOOSE < abs(off) < self.LOOSE + 50
            if self.LOOSE < -off < self.LOOSE + 50:
                return
            if self.LOOSE < off < self.LOOSE + 50:
                self.heard += step
                self.out.send(8, self.heard, body)
            if abs(off) < self.LOOSE + 50:
                at = self.heard + step
        elif self.heard < at < self.heard + 10:
            return                       # otra voz encima del último pedazo de la anterior: empieza con el que sigue
        if at <= self.heard:
            # Lo que se quedó atorado en el WiFi llega de golpe y ya es viejo: se salta mientras vaya alcanzando el presente.
            # Si en un segundo no avanzó, es que siempre viene así de atrasada.
            behind = self.heard - at
            if not camera.late or behind < camera.late[1] - 100:
                camera.late = now, behind
            if now - camera.late[0] < 1000:
                return
            camera.push(self.heard + 1 - at)
            at = self.heard + 1
        camera.late = None
        self.talker = camera
        if not self.inset.virtual and at - self.heard > 50:
            self.hush(at - 10)           # el hueco que dejó la anterior, para que la hora del sonido no brinque
        self.tone(camera.aac)
        if 400 < now - self.spoke < float('inf'):
            self.cuts, self.longest = self.cuts + 1, max(self.longest, now - self.spoke)
        self.heard, self.spoke = at, now
        self.out.send(8, at, body)

    def hush(self, until):
        """Silencio, pedazo por pedazo, hasta esa hora."""
        made = quiet(self.voiced)
        if not made:
            self.tone(QUIET)
            made = quiet(QUIET)
        while self.heard + made[1] < until:
            self.heard += made[1]
            self.out.send(8, self.heard, made[0])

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
        # En la salida directa el mezclador confirma cada cambio. No esperar a
        # que se declare fija si otra ya tiene video, aunque el WiFi se haya
        # detenido en ambas. Cuenta el movimiento DESPUÉS de la espera elegida.
        if (self.inset.virtual and self.inset.live and self.air and self.spare and not self.picked and not self.hidden
                and now - max(self.air.video, self.air.hold) >= self.EARLY):
            # Al dosificar una ráfaga vieja puede haber movimiento aunque la
            # otra cámara haya vuelto a callar. Comprobar también la llegada.
            fresh = [c for c in ready if c.gop and not c.old and now - c.video < self.FRESH
                     and c.moving is not None and c.video - c.moving >= self.FRESH
                     and (not c.catching or c.arriving is not None and c.received - c.arriving >= self.FRESH
                          and now - c.received < self.FRESH)]
            if fresh:
                return mine if mine in fresh else self.following(fresh, self.chosen)
            if self.air in ready:
                return self.air
            # Al agotarse el plazo habitual también se admite una cámara de
            # pocos fps o que esté esperando el próximo cuadro completo.
            ready = [c for c in ready if now - c.video < self.EARLY and not c.old]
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
        """De quién se oye. Si lo pediste, uno que lleva rato en silencio total le deja el lugar a otro que sí suena, hasta que vuelva."""
        who = self.speaker(now)
        if not self.swaps or not who or self.voice and self.only or not self.dumb(who, now):
            return who
        row = [self.talker, self.air, *self.cameras.values()]
        return next((c for c in row if c and c.kind != 'fly' and c.there() and c.aac and not c.blank and now - max(c.sound, c.hold, c.quiet) < 1000 and c.key not in self.off), who)

    def dumb(self, camera, now):
        """Su micrófono no sirve en este momento. Al volver se le pide sonar un rato seguido, para no ir y venir."""
        return now - camera.blank > self.DUMB if camera.blank else self.talker is not camera and now - camera.woke < self.WAKES

    def speaker(self, now):
        """La que fijaste; si no, la del aire. El dron no trae tu voz, así que se queda la que ya hablaba."""
        def can(c):
            return c and c.there() and c.aac and now - max(c.sound, c.hold, c.quiet) < 1000 and c.key not in self.off
        fixed = self.ear.camera if self.voice == Ear.KEY else self.cameras.get(self.voice)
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
        if not camera or not camera.still or camera.old and not self.hidden:
            return out.close()
        if camera.key == self.chosen:
            self.picked = False
        self.epoch = now if self.inset.virtual else self.clock.resume(now)
        self.shown = self.heard = here = now - self.epoch
        if self.hidden:
            self.hidden = Cover(camera.height)
        first = self.hidden or camera
        self.air, self.cut, self.frozen, self.real, self.spoke = camera, True, first.still, now, now
        self.header, self.voiced, self.wrong, self.beat = first.avc, None, None, None
        self.metadata(first, here)
        out.send(9, here, first.avc)
        talker = self.talks(now)
        self.tone(talker.aac if talker else QUIET)
        out.send(9, here, first.still)
        log(('Preparando salida directa: %s' if self.inset.virtual else 'BELABOX ya recibe el video: %s') % camera.key.split('-', 1)[-1])

    def lost(self, out):
        if self.out is out:
            self.out, self.air = None, None
            self.inset.close(True)
            self.wrong, self.again = out.wrong, ms() + (2000 if out.wrong else 300)

    async def open(self):
        if self.inset.virtual:
            self.out = Local(self)
            self.begin(self.out)
            return
        try:
            _, self.out = await asyncio.wait_for(asyncio.get_running_loop().create_connection(lambda: Outgoing(self.begin, self.lost), *self.target), 3)
        except (OSError, asyncio.TimeoutError):
            self.wrong, self.again = 'sin', ms() + 2000

    def tick(self):
        """Diez veces por segundo: sostiene la imagen y el audio, y revisa a las cámaras."""
        now = ms()
        self.health(now)
        self.lips_tick(now)
        self.ear.tick(now)
        for cable in self.cables:
            cable.tick(now)
        if not self.out:
            if self.leaving is not None and now - self.leaving > 5000:
                self.uncover()            # no hay señal que destapar
            camera = self.want(now)
            return bool(now >= self.again and camera and (self.hidden or not camera.old))
        if not self.out.on:
            if now - self.out.since > 6000:
                self.out.transport.abort()
            return False
        if not self.inset.virtual and self.out.transport.get_write_buffer_size() > 8 << 20:
            self.out.transport.abort()   # BELABOX dejó de leer: se empieza de nuevo
            return False
        quiet_for = now - self.real
        if self.leaving is not None:
            quiet_for = min(quiet_for, now - self.leaving)
        if self.hidden and self.leaving is None:
            self.blacken(now)
        elif quiet_for > (2500 if self.air and self.air.key in self.off and not self.usable(now) else self.HOLD):
            log('Sin cámaras: se suelta la señal')
            self.hidden = self.leaving = None
            self.out.close()
            return False
        elif self.hidden:
            self.blacken(now)
        if not self.inset.virtual:
            self.clock.keep(self.epoch, now)
        here = now - self.epoch
        if self.frozen and not self.hidden and quiet_for > self.FREEZE and here - self.shown > 200 and not self.inset.live:
            self.cut = True
            self.shown = here
            self.out.send(9, here, self.frozen)
        # BELABOX junta imagen y voz por su hora: sin voz tampoco saca la imagen. Si esa sigue llegando, el silencio entra pronto.
        if not self.inset.virtual and now - self.spoke > (self.HUSH if self.shown - self.heard > self.HUSH else self.MUTE):
            self.hush(here - 100)
        return False

    def health(self, now):
        for link in list(self.links):
            c = link.camera
            if c and (link.chunks.buf or link.chunks.pending):
                link.ack()    # no esperar 1,25 MB si la cámara dejó de enviar a mitad de un trozo
            if now - link.heard > (60000 if c and c.kind != 'dji' else 15000):
                link.reason = 'silencio'
                link.transport.abort()   # al dron y a OBS hay que reiniciarlos a mano: se les espera más
        if now - self.measured < 1000:
            return
        passed, self.measured = min((now - self.measured) / 1000, 60), now
        for c in list(self.cameras.values()):
            if not c.there():
                # Para estadísticas basta con las medidas. La salida conserva
                # por separado la única imagen necesaria durante un corte.
                c.still = c.avc = c.aac = c.gop = None
                if now - max(c.video, c.since) >= 60000:
                    self.retire(c)
                    continue
            c.second(now, passed)
            self.relax(c, now)
            said, c.said = c.said, c.voice(now, self.DUMB if self.swaps else 10000)
            if c.said and c.said != said:
                log('%s: %s' % (c.key.split('-', 1)[-1], {'no': 'manda imagen sin sonido', 'mudo': 'su sonido llega en silencio total',
                                                          'formato': 'su sonido no es compatible'}[c.said]))
            portrait = c.habits.portrait(c)
            if portrait:
                log('%s %s' % (c.key.split('-', 1)[-1], portrait))
            if c.kind != 'dji' or not c.link or now - c.since < 8000:
                c.slow = 0
                continue
            # Solo la voz: no se corta un micrófono que sigue sonando.
            talking = c is self.talker and c is not self.air and now - c.sound < 1500
            # Un cuadro completo reciente y video avanzando valen más que la
            # media de fps. No provocar un reinicio por una racha de WiFi lento.
            progressing = now - c.received < self.FREEZE and now - c.keyframe < 5000
            c.slow = c.slow + 1 if c.fps < 10 and not talking and not progressing else 0
            if c.slow >= (10 if c.still else 37):
                c.link.reason = 'sin_avance'
                log('%s llegaba entrecortada (%d cuadros por segundo): que se conecte de nuevo' % (c.key.split('-', 1)[-1], c.fps))
                c.link.transport.abort()

    # --- Con el programa principal ---

    def notes(self, now):
        """Cada vez que falla el WiFi, lo que haga falta para saber por qué."""
        text = self.stops.look(now, sum(1 for c in self.cameras.values() if c.link and now - c.received < self.stops.LEAST))
        for line in [x for x in (text, self.seats.news(now)) if x] + self.searches.news(now) + list(self.detours.news()):
            log(line)

    def order(self, m):
        if 'token' in m:
            if self.token != m['token']:
                self.past.clear()
            self.token = m['token']
        if 'tipos' in m:
            self.kinds = dict(m['tipos'])
            self.past = {k: v for k, v in self.past.items() if k in self.kinds}
            self.registered = m.get('registrada', True)
        if 'apagadas' in m:
            self.off = set(m['apagadas'])
        if 'apagadas' in m or 'tipos' in m:
            for x in self.cables:
                if not x.wanted():
                    x.stop()
            for key, c in list(self.cameras.items()):
                if self.known(key):
                    continue
                # Apagar corta también lo que quedó en el búfer y cualquier
                # último cuadro que se pudiera volver a emitir en una pausa.
                if c.link:
                    link = c.link
                    self.silent(link, ordered=True)
                    link.transport.abort()
                c.start()
                self.retire(c)
                if self.talker is c:
                    self.talker = None
                if self.air is c:
                    self.air = self.frozen = None
                    self.cut = True
        if 'autos' in m:
            self.autos = set(m['autos'])
            for c in self.cameras.values():
                c.auto = c.key in self.autos
        if 'puestos' in m:
            self.owners = dict(m['puestos'])
        if 'iguales' in m:
            for cable in self.cables:
                if cable.equal != (cable.key in m['iguales'] or cable.key not in self.kinds):
                    cable.equal, cable.goal = not cable.equal, None
        if 'buferes' in m:
            self.waits = dict(m['buferes'])
            for cable in self.cables:
                cable.own = self.waits.get(cable.key, cable.own)
                if cable.equal and cable.goal is not None and cable.key in self.waits:
                    self.waits[cable.key] = cable.goal       # va a la par de la inalámbrica: eso manda
            for c in self.cameras.values():
                self.stretch(c, self.waits.get(c.key, 0) + self.lead)
        if 'labios' in m:
            self.lips = dict(m['labios'])
        if 'respaldo' in m:
            self.spare = bool(m['respaldo'])
        if 'voz' in m:
            self.voice = m['voz']
        if 'ajuste' in m:
            self.ear.adjust, self.ear.lower = m['ajuste'], float('-inf')
        if 'ajusteCable' in m:
            self.ear.cord, self.ear.lower = m['ajusteCable'], float('-inf')
        if 'solo' in m:
            self.only = bool(m['solo'])
        if 'mudo' in m:
            self.swaps = bool(m['mudo'])
        if 'despierto' in m:
            self.searches.avoid = self.detours.allowed = bool(m['despierto'])
        if 'tapado' in m:
            self.hide(bool(m['tapado']))
        if 'recuadro' in m:
            self.inset.conf.update(m['recuadro'])
        before = self.chosen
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
        if self.chosen and self.chosen == self.inset.conf['k'] and before != self.chosen and 'k' not in m.get('recuadro', {}):
            self.inset.conf['k'] = before    # pusiste en grande la del recuadro: se intercambian
        if 'apagadas' in m and self.out and self.out.on and not self.hidden and not self.air and not self.want(ms()):
            self.out.close()              # no queda nada que mostrar: tu pantalla de espera entra ya, no la última imagen
        if self.voice and self.registered and self.voice not in self.kinds and self.voice != Ear.KEY:
            self.voice = None
        if m.get('soltar') in self.cameras and self.cameras[m['soltar']].link:
            self.cameras[m['soltar']].link.transport.abort()
        self.inset.tick(ms())

    def showing(self, now):
        """(la cámara que se ve, cómo va la señal)."""
        if not (self.out and self.out.on):
            return None, self.wrong or 'espera'
        if self.inset.virtual:
            if not self.inset.live:
                # «averia» impediría que Android volviese a encender las cámaras por el 1937.
                return None, 'sin' if self.inset.wrong else 'espera'
            if now - self.inset.beat >= self.FREEZE:
                return None, 'fija'
        if not self.air or now - self.real >= self.FREEZE:
            return None, 'fija'
        # La orden cambia el destino enseguida. Al teléfono se le confirma cuando
        # se ha enviado la primera imagen nueva a BELABOX, nunca antes.
        key = self.inset.confirmed if self.inset.live else self.air.key
        return (key, 'va') if key in self.cameras and key not in self.off else (None, 'fija')

    def report(self):
        now = ms()
        talker = self.talks(now)
        shown, how = self.showing(now)
        recent = [c for c in self.cameras.values() if c.link or now - max(c.video, c.since) < 60000]
        # El conteo sobrevive al apagado sin guardar imágenes ni quitar sitio a las que están mandando.
        if len(recent) > 12:
            recent.sort(key=lambda c: not c.there())
        past = [{'k': k, 't': self.kinds[k], 'con': False, 'ok': False, 'oye': False, 'cortes': n, 'corte': reason}
                for k, (n, reason) in reversed(self.past.items())]
        airing = self.out and self.out.on and not self.hidden and math.isfinite(self.spoke)
        voice = {'sinMs': round(now - self.spoke) if airing else None, 'cortes': self.cuts, 'mayorMs': round(self.longest), 'ajustes': self.fixes,
                 **({'salida': self.inset.state.get('sonido')} if self.inset.virtual else {})}
        return {'muestra': int(now), 'sonido': voice, 'aire': shown, 'elegida': self.chosen, 'voz': self.voice, 'solo': self.only, 'mudo': self.swaps, 'respaldo': self.spare,
                'tapado': bool(self.hidden), 'negro': self.covered(), 'destapa': self.leaving is not None,
                'salida': how, 'libre': self.spareroom() - self.lead, 'rechazo': now - self.refused < 15000, 'bufer': True, 'autos': True, 'recuadro': self.inset.report(now),
                'busquedas': self.searches.total, 'relevos': self.detours.total, 'usb': self.ear.report(now, talker), 'cables': [c.report() for c in self.cables], 'usbCaido': self.seats.lost(now), 'usbDeMas': self.seats.extra,
                'entradas': [{'k': c.key, 't': c.kind, 'con': bool(c.link), 'ok': c.alive(now), 'kbps': round(c.kbps) if c.link else 0,
                              'ancho': c.width, 'alto': c.height, 'fps': round(c.fps) if c.link else 0, 'audio': now - c.sound < 1500, 'sonido': c.voice(now, self.DUMB if self.swaps else 10000), 'mic': c.habits.report(now - c.sound < 1500),
                              'iniciando': c.starting(now), 'cortes': c.breaks, 'corte': c.reason, **self.level(c),
                              'sinVideoMs': round(now - c.received) if math.isfinite(c.received) else None,
                              'pausaEntradaMs': c.arrivals.peak(now) if c.link else None,
                              'pausaBuferMs': c.playback.peak(now) if c.there() else None,
                              'omitidos': c.skipped,
                              'oye': c is talker, 'tarde': c.tardy(), 'espera': round(c.wait + c.extra), 'mal': c.wrong, **({'labio': c.lip} if c.lip else {})} for c in recent][:12]
                             + past[:max(0, 12 - len(recent))]}


async def studio(port=Studio.PORT):
    """El proceso de video: recibe órdenes por su entrada y cuenta cómo va por su salida, un renglón JSON a la vez."""
    # Lo que anota este proceso también llega a la bitácora, por donde cuenta cómo va.
    log.heard = lambda text: print(json.dumps({'suceso': text}), flush=True)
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
    listening = [asyncio.ensure_future(x.run()) for x in (s.ear, *s.cables)]
    listener = await loop.create_server(lambda: Incoming(s), '0.0.0.0', port)
    threading.Thread(target=s.searches.listen, daemon=True).start()
    threading.Thread(target=s.detours.run, daemon=True).start()
    threading.Thread(target=s.seats.keep, args=(s.seats.scan, functools.partial(loop.call_soon_threadsafe, s.seats.saw)), daemon=True).start()
    for height in (1080, 720):
        loop.run_in_executor(None, Cover, height)       # que ya esté hecha cuando la pidas

    async def tick():
        said, seen, fails = float('-inf'), None, 0
        while True:
            try:
                if s.tick():
                    await s.open()
                if s.inset.tick(ms()):
                    asyncio.ensure_future(s.inset.open())
                s.notes(ms())
                now = (s.showing(ms()), s.inset.live and s.inset.painted(), s.covered(), s.leaving)
                if ms() - said > 1000 or now != seen:
                    said, seen = ms(), now
                    print(json.dumps(s.report()), flush=True)
                fails = 0
            except BrokenPipeError:
                raise
            except Exception as e:          # un tropiezo suelto no corta el directo. Si no se le quita en 3 s, se empieza de nuevo
                fails += 1
                if fails == 1:
                    log('Reloj: %s: %s' % (type(e).__name__, e), 'Reloj: %s' % type(e).__name__)
                if fails > 30:
                    raise
            await asyncio.sleep(0.1)
    ticking = asyncio.ensure_future(tick())
    ticking.add_done_callback(lambda _: orders.feed_eof())
    while True:
        line = await orders.readline()
        if not line:
            break   # se cerró el programa principal (o falló el reloj): systemd o él lo vuelven a abrir
        try:
            s.order(json.loads(line))
        except Exception as e:
            log('Orden: %s: %s' % (type(e).__name__, e), 'Orden: %s' % type(e).__name__)
        print(json.dumps({**s.report(), 'orden': True}), flush=True)
    listener.close()
    for x in listening:
        x.cancel()
    for x in (s.ear, *s.cables):
        x.abort()
    if ticking.done():
        ticking.result()


class Video:
    """El proceso de video visto desde el programa principal, y lo que decidiste desde el teléfono sobre tus cámaras."""
    def __init__(self, folder):
        self.file = os.path.join(folder, 'camaras.json')
        # Sin este principio en la llave no entra nadie: así otro equipo de tu WiFi no puede meterse a tu directo.
        self.saved = recall(self.file, self.good)
        if not self.saved:
            self.saved = {'token': ''.join(secrets.choice('abcdefghjkmnpqrstuvwxyz23456789') for _ in range(5)), 'lista': {}}
            self.keep()
        self.state, self.input, self.boot = None, None, this_boot()
        self.broken, self.told, self.heard = False, lambda: None, lambda text: None
        self.stale = False

    @staticmethod
    def good(saved):
        """Lo que se entiende de lo guardado. Sin la llave no sirve nada; lo demás que venga raro se quita y vuelve a como sale de fábrica."""
        if not isinstance(saved, dict) or not re.fullmatch('[a-z2-9]{5}', str(saved.get('token'))):
            return None
        cards = saved.get('lista')
        out = {**saved, 'lista': {k: {**c, 'n': str(c.get('n') or 'Cámara'), 'on': c.get('on') is not False, 'b': c['b'] if type(c.get('b')) is int else 0}
                                  for k, c in (cards.items() if isinstance(cards, dict) else ()) if isinstance(c, dict) and isinstance(c.get('t'), str)}}
        kinds = {'aire': str, 'voz': str, 'ajuste': int, 'ajusteCable': int, 'recuadro': dict, 'labios': dict}
        for name, kind in kinds.items():
            if out.get(name) is not None and (not isinstance(out[name], kind) or isinstance(out[name], bool)):
                del out[name]
        if 'labios' in out:
            out['labios'] = {k: v for k, v in (out['labios'] or {}).items() if type(v) is int}
        for name in ('ajuste', 'ajusteCable', 'recuadro'):
            if name in out and out[name] is None:
                del out[name]
        if 'recuadro' in out:
            k = out['recuadro'].get('k')
            out['recuadro'] = {**Inset.check(out['recuadro']), **({'k': k if isinstance(k, str) else None} if 'k' in out['recuadro'] else {})}
        return out

    def save(self):
        store(self.file, self.saved)

    def keep(self):
        """Guarda, y si no se puede (memoria llena o dañada) sigue con lo que ya sabe: un ajuste sin guardar no vale un corte."""
        try:
            self.save()
        except OSError as e:
            log('No se pudieron guardar tus cámaras: %s' % e, 'No se pudieron guardar tus cámaras')

    def setup(self):
        cards = self.saved['lista']
        return {'token': self.saved['token'], 'registrada': self.saved.get('registrada', any(c['t'] not in Cable.NAMES for c in cards.values())),
                'tipos': {k: c['t'] for k, c in cards.items()},
                'apagadas': [k for k, c in cards.items() if not c['on']], 'buferes': {k: c.get('b', 0) for k, c in cards.items()},
                'autos': [k for k, c in cards.items() if c.get('a')], 'iguales': [k for k, c in cards.items() if c.get('ig')],
                'puestos': {k: c['quien'] for k, c in cards.items() if c.get('quien')},
                'aire': self.saved.get('aire'), 'voz': self.saved.get('voz'), 'ajuste': self.saved.get('ajuste', Ear.START), 'ajusteCable': self.saved.get('ajusteCable', 0),
                'labios': {k: v for k, v in self.saved.get('labios', {}).items() if k in cards},
                'solo': self.saved.get('solo', False), 'mudo': self.saved.get('mudo', False), 'respaldo': self.saved.get('respaldo', True), 'despierto': self.awake(),
                # Si algo se reinicia sigue tapado. Al apagar la Belabox se olvida: no hay que buscar por qué amaneció en negro.
                'tapado': self.saved.get('tapado') == self.boot,
                'recuadro': {**Inset.START, **self.saved.get('recuadro', {})}}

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
                                  'on': c.get('on') is not False, 'b': wait if type(wait) is int and 0 <= wait <= Studio.WAIT else 0,
                                  'a': c.get('ba') is True, 'de': phone}
            self.saved['registrada'] = True
            wired = {k: c for k, c in cards.items() if c['t'] in Cable.NAMES}
            self.saved['lista'] = {**wired, **dict([x for x in cards.items() if x[0] not in wired][-24:])}
            order = {k: v for k, v in self.setup().items() if k in ('tipos', 'apagadas', 'buferes', 'autos', 'registrada')}
        for name in ('aire', 'voz'):
            if name in m:
                self.saved[name] = order[name] = Ear.KEY if name == 'voz' and m[name] == Ear.KEY else self.mine(m[name])
        if type(m.get('ajuste')) is int:
            # Se guarda aparte el de las cámaras por cable: el de las inalámbricas no les queda.
            name = 'ajusteCable' if ((self.state or {}).get('usb') or {}).get('cable') else 'ajuste'
            self.saved[name] = order[name] = min(max(m['ajuste'], -Ear.MOST), Ear.MOST)
        if isinstance(m.get('labio'), list) and len(m['labio']) == 2 and type(m['labio'][1]) is int and self.mine(m['labio'][0]) in self.saved['lista']:
            key, much = m['labio']
            lips = {**self.setup()['labios'], key: min(max(much, -Ear.MOST), Ear.MOST)}
            order['labios'] = self.saved['labios'] = {k: v for k, v in lips.items() if v}
        for name in ('respaldo', 'solo', 'mudo', 'despierto'):
            if isinstance(m.get(name), bool):
                self.saved[name] = order[name] = m[name]
        if isinstance(m.get('pais'), str) and re.fullmatch('[A-Z]{2}', m['pais']) and m['pais'] != self.saved.get('pais'):
            self.saved['pais'] = m['pais']
            self.keep()
        if isinstance(m.get('tapado'), bool):
            order['tapado'], self.saved['tapado'] = m['tapado'], self.boot if m['tapado'] else None
        if isinstance(m.get('recuadro'), dict):
            order['recuadro'] = Inset.check(m['recuadro'])
            if 'k' in m['recuadro']:
                order['recuadro']['k'] = self.mine(m['recuadro']['k'])
            self.saved['recuadro'] = {**self.saved.get('recuadro', {}), **order['recuadro']}
        if self.mine(m.get('soltar')):
            order['soltar'] = m['soltar']
        if isinstance(m.get('cable'), dict) and m['cable'].get('f') in list(Cable.NAMES):
            self.wire(m['cable'], 'El teléfono')
        if order:
            self.tell(order)
            self.keep()

    def cable(self, source, new):
        """Prender, apagar o ajustar una cámara por cable. Es de la Box, no de un teléfono: ninguna app la borra de la lista."""
        key = '%s-cable-%s' % (self.saved['token'], source)
        card = self.saved['lista'].setdefault(key, {'n': Cable.NAMES[source], 't': source, 'on': False, 'b': Cable.BUFFER, 'ig': True, 'de': 'cable'})
        card.update(new)
        self.tell({k: v for k, v in self.setup().items() if k in ('tipos', 'apagadas', 'buferes', 'iguales', 'puestos', 'registrada')})
        self.keep()

    def wire(self, d, who='Kick Feed'):
        """Una orden para una cámara por cable: f cuál, on prenderla, b su búfer, ig a la par de la inalámbrica. (bien, qué decir)"""
        f, on = d['f'], d.get('on')
        plug, row = {'usb2': 'USB 2'}.get(f, f.upper()), next((x for x in (self.state or {}).get('cables', []) if x['f'] == f), {})
        new = {'ig': d['ig']} if isinstance(d.get('ig'), bool) else {}
        if new.get('ig') is False and type(row.get('espera')) is int:
            new['b'] = row['espera']      # se queda como iba: sin brinco
        if type(d.get('b')) is int:
            new.update(b=min(max(d['b'], 0), Studio.WAIT), ig=False)      # la pusiste tú: ya no se acomoda sola
        if isinstance(on, bool):
            if on and row.get('estado') == 'no':
                return False, 'No hay ninguna cámara conectada por %s' % plug
            if on and row.get('estado') == 'modo':
                return False, 'En la pantalla de la cámara elige Webcam'
            new.update(on=on, **({'n': line(row['n'], 30), 'quien': row.get('quien')} if on and row.get('n') else {}))
        if not new:
            return False, 'No entendí qué cambiar de la cámara por cable'
        self.cable(f, new)
        if isinstance(on, bool):
            log('%s %s la cámara por %s' % (who, 'prendió' if on else 'apagó', plug))
            return True, 'Prendiendo la cámara por %s' % plug if on else 'La cámara por %s ya no se usa' % plug
        return True, 'Listo'

    def awake(self):
        """Pediste que el WiFi de la Box no ahorre energía."""
        return self.saved.get('despierto') is True

    def country(self):
        """En qué país está la Box, si se lo dijiste para que pueda crear WiFi de 5 GHz."""
        place = self.saved.get('pais')
        return place if isinstance(place, str) and re.fullmatch('[A-Z]{2}', place) else None

    def hear(self, state):
        if state['elegida'] != self.saved.get('aire'):
            self.saved['aire'] = state['elegida']
            self.keep()
        if state['recuadro']['k'] != self.saved.get('recuadro', {}).get('k'):
            self.saved.setdefault('recuadro', {})['k'] = state['recuadro']['k']
            self.keep()
        before, self.state = self.state or {}, state
        # El teléfono acaba de pedir algo, o cambió lo que se ve: se le dice luego luego.
        recovered, self.stale = self.stale, False
        if (state.pop('orden', False) or recovered or any(state.get(k) != before.get(k) for k in ('aire', 'salida', 'negro', 'tapado', 'destapa'))
                or state['recuadro']['estado'] != before.get('recuadro', {}).get('estado')):
            self.told()

    def message(self):
        """Lo que se le agrega a la orden «cameras». Mientras arranca, espera. Si falla, avisa sin cambiar de puerto."""
        # El proceso de video y su supervisor usan el mismo reloj monotónico.
        # Durante la doble espera del vigilante, no reutilizar fps ni cortes antiguos.
        age = max(0, int(ms()) - self.state['muestra']) if self.state and 'muestra' in self.state else 0
        self.stale = age > 3500
        if not self.state or self.stale:
            if not self.broken and not self.stale:
                return None
            # Un fallo del receptor no convierte esta Box en una de una sola cámara.
            return {'llave': self.saved['token'], 'puerto': Studio.PORT, 'ruta': 'live/' + self.saved['token'] + '-cam',
                    'entradas': [], 'salida': 'averia', 'bufer': True, 'autos': True,
                    **({'sinInformeMs': age} if self.stale else {})}
        old = self.saved['token'] + '-cam'   # la llave para una app anterior, que solo maneja una cámara
        mine = next((e for e in self.state['entradas'] if e['k'] == old), {})
        names = self.saved['lista']
        return {**self.state, 'llave': self.saved['token'], 'puerto': Studio.PORT, 'ruta': 'live/' + old,
                **{k: mine.get(k, 0) for k in ('kbps', 'ancho', 'alto', 'fps')}, 'despierto': self.awake(), **({'pais': self.country()} if self.country() else {}),
                # De quién es cada una no le sirve al teléfono, y lo vacío solo ocupa lugar.
                'cables': [{**{a: b for a, b in x.items() if b is not None and a != 'quien'}, 'on': names.get(x['k'], {}).get('on') is True}
                           for x in self.state.get('cables', [])],
                'entradas': [{**e, 'n': names.get(e['k'], {}).get('n')} for e in self.state['entradas']]}

    HEARTBEAT = 8  # el hijo habla cada segundo, incluso sin cámaras

    WORKED = 10     # segundos: si alcanzó a trabajar, se abre luego luego aunque ya se haya caído antes

    @staticmethod
    def rest(fails):
        """Lo que se espera para volver a abrirlo. Solo crece si se cae nada más abrir: cada segundo es uno sin cámaras."""
        return min(5, 2 ** max(0, fails - 3))

    async def run(self):
        fails = 0
        while True:
            began, p = time.monotonic(), None
            try:
                p = await asyncio.create_subprocess_exec(sys.executable, '-I', '-B', os.path.abspath(__file__), 'video',
                                                         stdin=subprocess.PIPE, stdout=subprocess.PIPE)
                self.input = p.stdin
                self.tell(self.setup())
                late, deadline = False, time.monotonic() + self.HEARTBEAT
                while True:
                    try:
                        left = deadline - time.monotonic()
                        if left <= 0:
                            raise asyncio.TimeoutError
                        line = await asyncio.wait_for(p.stdout.readline(), left)
                    except asyncio.TimeoutError:
                        if late:
                            raise
                        late = True         # pudo ser este programa el que se atoró: se le pregunta otra vez antes de cortar
                        deadline = time.monotonic() + self.HEARTBEAT / 2
                        continue
                    if not line:
                        break
                    try:
                        m = json.loads(line)
                        if 'suceso' in m:
                            self.heard(m['suceso'])
                            continue
                        # Un suceso de la bitácora o un informe viejo no confirma que el video siga avanzando.
                        # Avisar al teléfono puede fallar aun cuando el informe sea bueno.
                        if (type(m.get('muestra')) is not int or not isinstance(m.get('entradas'), list)
                                or not isinstance(m.get('recuadro'), dict) or 'estado' not in m['recuadro']
                                or 'k' not in m['recuadro'] or not all(k in m for k in ('salida', 'aire', 'elegida'))):
                            raise ValueError('informe incompleto')
                        age = ms() - m['muestra']
                        if not 0 <= age <= self.HEARTBEAT * 1000:
                            continue
                        late, deadline = False, time.monotonic() + self.HEARTBEAT - age / 1000
                        self.broken = False
                        self.hear(m)
                    except Exception as e:  # contarlo al teléfono o guardarlo puede fallar. El video no tiene la culpa
                        log('Video: %s: %s' % (type(e).__name__, e), 'Video: %s' % type(e).__name__)
            except asyncio.TimeoutError:
                log('Video: el receptor dejó de responder, reiniciando')
            except Exception as e:
                log('Video: %s: %s' % (type(e).__name__, e), 'Video: %s' % type(e).__name__)
            finally:
                self.input = self.state = None
                if p:
                    if p.returncode is None:
                        try:
                            p.kill()
                        except ProcessLookupError:
                            pass
                    await p.wait()
            fails = 1 if time.monotonic() - began > self.WORKED else fails + 1
            self.broken = True
            log('El proceso de video se cerró. Se vuelve a abrir.')
            try:
                self.told()
            except Exception as e:
                log('Video: %s: %s' % (type(e).__name__, e), 'Video: %s' % type(e).__name__)
            await asyncio.sleep(self.rest(fails))


async def watch(server, cameras):
    loop, wrong = asyncio.get_running_loop(), None
    while True:
        try:
            # Con la entrada propia ya no hace falta preguntarle al servidor de BELABOX cuánto le llega.
            server.cameras = await loop.run_in_executor(None, cameras.read, time.monotonic(), server.video is None)
            wrong = None
        except Exception as e:
            server.cameras = {'redes': cameras.nets} if server.video and server.video.state else None   # sin datos, la app se guía solo por el Bluetooth
            if wrong != type(e):
                wrong = type(e)
                log('Cámaras: %s' % type(e).__name__)
        await asyncio.sleep(1.5 if any(p.wants for p in server.phones.values()) else 5)


# ---------- Kick Feed ----------

class Exits:
    """Por cuál de tus internets se habla con Kick Feed. Normalmente, por el que elige el sistema. Si ese no contesta, se prueba por los demás
    (otro módem, el cable) y se queda el que sí. No mueve ni una ruta: solo dice por dónde salir en sus propias conexiones."""
    PROBE = 5           # cada cuánto se toca la puerta mientras no hay internet

    def __init__(self, routes=routes, sign=None):
        self.routes, self.lock, self.sign = routes, threading.Lock(), sign or self.trace
        self.ways, self.at, self.shape, self.signed = [None], 0, None, None
        self.known, self.live = {}, []          # {servidor: sus direcciones de la última vez}, y las conexiones abiertas

    @staticmethod
    def trace():
        """Algo barato que cambia cuando cambian las rutas o la dirección de la Box. Así no se corre un programa cada tres segundos."""
        rows, own = [], None
        with contextlib.suppress(OSError), open('/proc/net/route', encoding='ascii') as f:
            rows = [tuple(x.split()[:3]) for x in f]
        with contextlib.suppress(OSError), socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(('192.0.2.1', 9))         # no manda nada: solo pregunta por dónde saldría
            own = s.getsockname()[0]
        return rows, own

    def look(self):
        """Vuelve a ver qué internets hay. Dice si cambiaron: lo que estaba abierto por el anterior ya no sirve."""
        signed = self.sign()
        if signed == self.signed:
            return False
        table, self.signed = self.routes(), signed
        devs = sorted({r['dev'] for r in table if r.get('dst') == 'default' and r.get('dev') and not re.match(r'lo$|mob\d+|docker|l4tbr', r['dev'])})
        own = {}
        for r in table:
            if r.get('type') == 'local' and r.get('dev') in devs and not str(r.get('dst')).startswith('127.'):
                own.setdefault(r['dev'], r['dst'])
        shape = tuple((d, own[d]) for d in devs if d in own)
        before, self.shape = self.shape, shape
        if shape == before:
            return False
        with self.lock:
            self.ways, self.at = [None, *(shape if len(shape) > 1 else ())], 0
        return before is not None

    def next(self):
        """Por aquí no se pudo: el que sigue."""
        with self.lock:
            self.at = (self.at + 1) % len(self.ways)

    def connect(self, address, timeout=5, source_address=None):
        """Como socket.create_connection, pero por el internet que toca y sin quedarse a medias si falla el que traduce los nombres."""
        host, port = address
        with self.lock:
            turn = self.at if self.at < len(self.ways) else 0
            way = self.ways[turn]
        try:
            spots = [x[4][0] for x in socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM)]
            self.known[host] = spots
        except OSError:
            spots = self.known.get(host)
            if not spots:
                self.next()
                raise
        wrong, until = OSError('sin dirección'), time.monotonic() + (timeout or 5)
        for spot in spots[:3]:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            try:
                if way:
                    with contextlib.suppress(OSError):          # si el sistema no deja, basta con la dirección
                        s.setsockopt(socket.SOL_SOCKET, 25, way[0].encode() + b'\0')         # SO_BINDTODEVICE
                    s.bind((way[1], 0))
                s.settimeout(max(0.5, until - time.monotonic()))
                s.connect((spot, port))
                s.settimeout(timeout)
                return s
            except OSError as e:
                wrong = e
                s.close()
            if time.monotonic() >= until:
                break
        with self.lock:
            if self.at == turn:             # otro hilo pudo haberlo cambiado ya
                self.at = (turn + 1) % len(self.ways)
        raise wrong

    def keep(self, sock):
        """Se apunta una conexión que se queda abierta, para poder soltarla si cambia el internet."""
        with self.lock:
            self.live = [x for x in self.live if x.fileno() >= 0][-7:] + [sock]

    def drop(self):
        """Suelta lo que se quedó abierto por un internet que ya no está. Sin esto se tarda medio minuto en notarlo."""
        with self.lock:
            live, self.live = self.live, []
        for s in live:
            with contextlib.suppress(OSError, ValueError):
                socket.socket.shutdown(s, socket.SHUT_RDWR)

    def there(self, url=KICKFEED, timeout=2):
        """¿Ya hay internet? Solo toca la puerta, sin mandar nada."""
        place = urllib.parse.urlsplit(url)
        try:
            self.connect((place.hostname, place.port or 443), timeout).close()
            return True
        except OSError:
            return False


exits = Exits()


class Secure(http.client.HTTPSConnection):
    def connect(self):
        self._create_connection = exits.connect
        super().connect()


class Secured(urllib.request.HTTPSHandler):
    safe = staticmethod(functools.lru_cache(maxsize=1)(ssl.create_default_context))      # leer los certificados una sola vez, no en cada aviso

    def https_open(self, request):
        opened = []

        def make(*a, **k):
            opened.append(Secure(*a, **k))
            return opened[-1]
        answer = self.do_open(make, request, context=self.safe())
        answer.sock = opened[-1].sock or getattr(getattr(answer.fp, 'raw', None), '_sock', None)
        return answer


opener = urllib.request.build_opener(Secured)


def post(url, message, auth=None, timeout=5):
    """(código, respuesta). Código 0 si no hubo conexión."""
    head = {'Content-Type': 'application/json', 'User-Agent': 'tq-link/' + VERSION}
    if auth:
        head['Authorization'] = 'Bearer ' + b64(auth.encode())
    try:
        with opener.open(urllib.request.Request(url, json.dumps(message).encode(), head), timeout=timeout) as r:
            return r.status, json.loads(r.read(65536) or b'null')
    except urllib.error.HTTPError as e:
        e.close()
        return e.code, None
    except (OSError, ValueError):
        return 0, None


def summary(report, nets=(), live=False):
    """Lo mismo que el reporte, con nombres cortos: es lo que sale a internet."""
    video = report.get('video')
    return {'v': report['version'], 'ct': 2, **({'up': report['renueva']} if 'renueva' in report else {}), 'x': report.get('escena'), 'live': report['transmitiendo'] or live, 'r': list(nets), 'vin': report.get('vincular', 0),
            'vi': {'k': video['kbps'], 'h': video['alto'], 'f': video['fps']} if video else None, 'p': [
        {'i': t.get('id'), 'off': t.get('apagado', False), 'cams': t.get('camaras'), 'n': t['nombre'], 'on': t['conectado'], 'sc': t.get('soloCamaras', False), 'g': t.get('hotspot', False), 's': t['sumando'], 'm': t['mbps'], 'd': t['datos'] // 1000000,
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
        # Lo usan dos hilos: el que cuenta y el que escucha. Nunca se habla por internet con él tomado: con mala señal,
        # contar cómo va la Box tarda segundos y una orden tuya no puede esperar a eso.
        self.lock, self.asking = threading.RLock(), threading.Lock()
        self.hears = False              # ¿las órdenes sí tienen por dónde llegar?
        self.cut = False                # lo último que falló, ¿fue por no tener internet?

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
            x = message.get('x') or {}
            shape = [message['live'], message.get('vin', 0) > 0, message.get('oy'), ((message.get('up') or {}).get('va') or {}).get('e')] + [x.get(k) for k in ('sal', 'a', 'e', 'vz', 'tapa')] + [
                (c['i'], c['on'], c['v']) for c in x.get('c', ())] + [(r['n'], r['u']) for r in message['r']] + [
                (p['n'], p['on'], p['s'], p.get('off'), [(c['i'], c['on'], c['s']) for c in p.get('cams') or []]) for p in message['p']]
            if not self.hurry and now - self.last < min(2 if watched else 1800, 3 if shape != self.shape else self.pace(message)):
                return
            hurried, self.hurry = self.hurry, False      # si mientras se manda llega otra orden, se vuelve a contar
        if not self.permit(now):
            self.hurry = self.hurry or hurried
            return
        if self.publish('st', message):
            self.last, self.shape, self.fails = now, shape, 0
        else:
            self.hurry = self.hurry or hurried
            self.fail(now)

    def permit(self, now):
        """Con el token de la Box se pide un permiso de 1 h para contar cómo va y para oír las órdenes."""
        with self.asking:               # uno a la vez: el otro aprovecha el mismo permiso
            with self.lock:
                if self.token and now <= self.expires:
                    return True
                if not self.load() or now < self.wait:
                    return False
                key = self.key
            code, r = self.post(KICKFEED, {'bx': key, 'a': 'rt', 'v': VERSION})
            with self.lock:
                if self.load() != key:
                    return False        # lo cambiaste o lo quitaste mientras contestaba
                if code == 403:
                    log('Kick Feed no reconoce este token. Cópialo de nuevo.')
                    self.key = None   # no se insiste hasta que lo cambien
                    return False
                self.cut = code == 0
                if code != 200 or not r:
                    self.fail(now)
                    return False
                self.token, self.channel, self.orders = r['token'], r['c'], r.get('o')
                self.expires = now + max(60, (r['exp'] - r['now']) / 1000 - 120)
                self.ahead = r['now'] / 1000 - now   # la hora de Kick Feed: el reloj de la Box puede estar mal
                return True

    def publish(self, name, message):
        with self.lock:
            token, channel = self.token, self.channel
        for host in ABLY if token else ():
            code, _ = self.post('%s/channels/%s/messages' % (host, channel), {'name': name, 'data': json.dumps(message, ensure_ascii=False)}, token)
            self.cut = code == 0
            if 200 <= code < 300:
                return True
            if code in (401, 403):
                with self.lock:
                    if self.token == token:
                        self.token = None
            if 400 <= code < 500:
                break
        return False

    def retry(self):
        """Volvió el internet: no hay por qué terminar de esperar."""
        with self.lock:
            self.fails, self.wait, self.last = 0, float('-inf'), float('-inf')

    def fail(self, now):
        self.fails += 1
        self.wait = now + min(120, 3 * 2 ** min(self.fails, 6))


def stream(url):
    """Renglones que llegan por una conexión que se queda abierta. Ably dice «sigo aquí» cada 15 s."""
    request = urllib.request.Request(url, headers={'Accept': 'text/event-stream', 'User-Agent': 'tq-link/' + VERSION})
    with opener.open(request, timeout=35) as r:
        if getattr(r, 'sock', None):
            exits.keep(r.sock)
        for text in r:
            yield text.decode('utf-8', 'replace').rstrip('\r\n')


class Orders:
    """Lo que pides en Kick Feed → TQ Link. Solo tu servidor de Kick Feed puede publicar en ese canal, con tu clave.
    Corre en su propio hilo: [act] hace la orden en el hilo del video y regresa (bien, texto)."""
    FRESH = 60

    def __init__(self, feed, act, stream=stream):
        self.feed, self.act, self.stream = feed, act, stream
        self.done, self.fails, self.host, self.cut = {}, 0, 0, False
        self.wake, self.lock = threading.Event(), threading.Lock()

    def run(self):
        while True:
            self.wake.wait(self.turn())
            self.wake.clear()

    def retry(self):
        """Volvió el internet, o cambió: se conecta de nuevo ya."""
        self.fails = 0
        self.wake.set()

    def turn(self):
        """Una conexión completa. Regresa cuántos segundos esperar para la siguiente."""
        self.cut = False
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
            self.cut = isinstance(e, OSError)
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
        for text in self.watched(url):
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

    def watched(self, url):
        """Mientras esto entrega renglones, las órdenes sí tienen por dónde llegar."""
        try:
            for text in self.stream(url):
                if not self.feed.hears:
                    self.feed.hears = self.feed.hurry = True
                yield text
        finally:
            self.feed.hears = False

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
        # Lo que hace un teléfono puede tardar en contestar: aparte, para que «Tapar» no haga fila detrás.
        if d.get('c') == 'cam':
            threading.Thread(target=self.do, args=(d,), daemon=True).start()
        else:
            self.do(d)

    def do(self, d):
        id, first = d['id'], False
        with self.lock:
            if id not in self.done:
                first, self.done[id] = True, None
                for old in list(self.done)[:-40]:
                    del self.done[old]
        if first:
            try:
                self.done[id] = self.act(d)
            except Exception as e:           # contestar que no se pudo es mejor que no contestar
                log('Orden de Kick Feed: %s: %s' % (type(e).__name__, e), 'Orden de Kick Feed: %s' % type(e).__name__)
                self.done[id] = False, 'Tu BELABOX no pudo hacerlo. Inténtalo de nuevo'
        # Kick Feed repite la orden si no le llegó la respuesta: no se hace dos veces, solo se le contesta otra vez.
        result = self.done.get(id)
        if not result:
            return                           # la primera todavía se está haciendo: ella contesta
        if d.get('c') != 'mon':
            self.feed.publish('ack', {'id': id, 'ok': result[0], 't': result[1]})
        self.feed.hurry = True


class Return:
    """Se da cuenta de que volvió el internet, o de que cambió, para que Kick Feed te responda ya y no cuando se acabe la espera."""
    def __init__(self, feed, orders, exits=exits):
        self.feed, self.orders, self.exits = feed, orders, exits
        self.looked = self.probed = float('-inf')
        self.gap = exits.PROBE

    def step(self, now):
        if now - self.looked >= 3:
            self.looked = now
            try:
                if self.exits.look():
                    self.exits.drop()
                    return self.go()
            except (OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError):
                pass            # sin saber las rutas se sigue como siempre
        lost = self.feed.fails and self.feed.cut or self.orders.fails and self.orders.cut
        if not lost:                # si fue el servidor quien dijo que no, se respeta su espera
            if not self.feed.fails and not self.orders.fails:
                self.gap = self.exits.PROBE
            return
        if now - self.probed < self.gap:
            return
        self.probed = now
        if self.exits.there():
            self.gap = min(30, self.gap * 2)        # si abre la puerta y aun así no se puede, cada vez con más calma
            self.go()

    def go(self):
        self.feed.retry()
        self.orders.retry()

    def run(self):
        while True:
            try:
                if self.feed.load():
                    self.step(time.monotonic())
            except Exception as e:
                log('Internet: %s' % type(e).__name__)
            time.sleep(1)


async def tell(server, feed):
    loop, nets = asyncio.get_running_loop(), Nets()

    def beat(report, carried, now):
        try:
            nets.read(now, carried)
            # También para el diagnóstico: así se distingue un tirón del recuadro de una bajada de tu internet.
            rates = [(x['ti'], x['m']) for x in nets.list] + [
                ('telefono', t['mbps']) for t in report['telefonos'] if t['sumando']]
            server.upload = (now, rates) if nets.live else None
        except (OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError) as e:
            # Si falla una lectura tampoco se puede repetir la anterior durante los 15 segundos de espera.
            nets.next, nets.list, nets.live, nets.before, server.upload = now + 15, [], False, {}, None
            log('Redes: %s' % type(e).__name__)
        if not feed.load():
            return
        feed.step({**summary(report, nets.list, nets.live), 'q': heat(), 'oy': feed.hears}, now, report['viendo'])
    while True:
        try:
            await loop.run_in_executor(None, beat, server.report(), server.carried(), time.monotonic())
        except Exception as e:
            log('Kick Feed: %s' % type(e).__name__)
            feed.fail(time.monotonic())
        await asyncio.sleep(1)


# ---------- Actualizar con un botón ----------

OFFICIAL = 'https://raw.githubusercontent.com/MariioTQ/tq-link/%s/install.sh'
# La mitad pública de la llave con la que se firma cada versión. Con esta solo se comprueba; para firmar hace falta la otra, que no está aquí.
SIGNER = int('CF1D7B58331425277E712659019ED5B16121295D00FBEF300126BD1FC7CD0F260B8A10EB9222BB839AA75AAF8FD2F3E538E0FE22F16FF7444F7A83AFC7635F95'
             '40C2E1B1AD1E07C4ED113C4B6DDCFC866D17E9C9BE6647594FA2D2F0018A22F06115F8A70FA84AEDF654D3C724A827EA55D3DA10840E7B502DEC00DF084F1B87'
             '1A5F09F5EAFD19D32AEE33281DF80B8041A675797E12934087E1E4F98390D88A975B916E7A43F09FB2929B473F8F3517A37F7640767039690B8B79F789918921'
             'D95C20232AC331EC612C530524F6EB3CE0F4FEEC04D38DAFE4E31FEAC8D7C31AC315D3078104BCAE8C468E6D0414513A6C123C145242B16AF52D980C8EA1B4E7', 16)
LIVE = 'Estás transmitiendo. Detén el directo en BELABOX y vuelve a intentarlo'


def official(script):
    """Qué versión trae un instalador, solo si lo firmó quien hace TQ Link y llegó completo. Si no, ValueError."""
    body, mark, seal = script.rpartition(b'\n# TQ-FIRMA:')
    body += b'\n'
    want = b'\x00\x01' + b'\xff' * 202 + b'\x00' + bytes.fromhex('3031300d060960864801650304020105000420') + \
        hashlib.sha256(b'tq-link install.sh\n' + body).digest()
    found = re.search(rb"(?m)^VERSION = '(\d{1,3}\.\d{1,3}\.\d{1,3})'$", body)
    if not mark or not found or pow(int.from_bytes(base64.b64decode(seal.strip(), validate=True), 'big'), 65537, SIGNER) != int.from_bytes(want, 'big'):
        raise ValueError('sin firma')
    return found[1].decode()


def numbers(version):
    return tuple(map(int, version.split('.')))


def fetch(url, step, most=4 << 20, tries=3, rest=2):
    """Baja un archivo completo o falla. Si por un internet no se puede, prueba por los demás."""
    for left in reversed(range(tries)):
        try:
            with opener.open(urllib.request.Request(url, headers={'User-Agent': 'tq-link/' + VERSION}), timeout=10) as r:
                size, got = int(r.headers.get('Content-Length') or 0), bytearray()
                while len(got) < most:
                    part = r.read(16384)
                    if not part:
                        break
                    got += part
                    if size:
                        step(min(99, len(got) * 100 // size))
                if got and len(got) >= size:
                    return bytes(got)
                raise OSError('incompleto')
        except urllib.error.HTTPError as e:
            e.close()
            if e.code == 404 or not left:
                raise
        except (OSError, http.client.HTTPException) as e:
            if not left:
                raise OSError(str(e))
            exits.next()
        time.sleep(rest)


class Update:
    """Poner otra versión sin SSH. Aquí se baja y se revisa. Ponerla pide ser root: eso lo hace un proceso aparte (ver renew), que sigue
    aunque TQ Link se reinicie a la mitad. Nunca se dice que quedó hasta que el instalador vio abrir la nueva."""
    DOOR, NEWS, SAVED = '/run/tq-actualizar/entrada', '/run/tq-actualizar/estado.json', '/usr/local/lib/tq-link'
    LONG = 240      # segundos: si en tanto no terminó, ya no va a terminar

    def __init__(self, told=lambda: None, fetch=fetch, live=lambda: running('belacoder')):
        self.told, self.fetch, self.live = told, fetch, live
        self.mine, self.last, self.lock = None, self.news(), threading.Lock()

    def previous(self):
        """A cuál se puede regresar: la que el instalador dejó guardada."""
        with contextlib.suppress(OSError, ValueError), open(os.path.join(self.SAVED, 'bin'), encoding='utf-8') as f:
            for text in itertools.islice(f, 200):
                found = re.fullmatch(r"VERSION = '([\d.]{5,11})'\n", text)
                if found:
                    return found[1] if found[1] != VERSION else None
        return None

    def news(self):
        """Cómo va lo último que se pidió, o cómo quedó: e (baja, pone, bien, mal), v versión, r si es regresar, p de 0 a 100, t qué pasó."""
        now, last, mine = time.monotonic(), None, getattr(self, 'mine', None)
        with contextlib.suppress(OSError, ValueError, KeyError, TypeError), open(self.NEWS, encoding='utf-8') as f:
            x = json.load(f)
            if x['e'] in ('pone', 'bien', 'mal') and now >= x['at']:
                last = {'e': x['e'], 'v': str(x['v']), 'r': x['r'] is True, 'p': 100, 't': line(x['t'], 200), 'at': x['at']}
                if x['e'] == 'pone' and now - x['at'] > self.LONG:
                    last.update(e='mal', t='La instalación no terminó. Reinicia la Belabox y revisa qué versión quedó')
        newest = mine if mine and not (last and last['at'] > mine['at']) else last
        return newest and {**{k: newest[k] for k in ('e', 'v', 'r', 'p', 't')}, 'h': int(now - newest['at'])}

    def about(self):
        """Lo que se le cuenta a la app y a Kick Feed. Vacío si esta Box no tiene el botón."""
        if not os.path.exists(self.DOOR):
            return {}
        return {'renueva': {k: v for k, v in {'antes': self.previous(), 'va': self.news()}.items() if v}}

    def set(self, e, v, r=False, p=0, t=''):
        self.mine = {'e': e, 'v': v, 'r': r, 'p': p, 't': t, 'at': time.monotonic()}

    def look(self):
        """Cada segundo: si cambió algo, se cuenta luego luego."""
        now, last = self.news(), self.last
        pick = lambda x: x and [x[k] for k in ('e', 'v', 'p', 't')]
        if pick(now) != pick(last):
            self.last = now
            if now and now['e'] in ('bien', 'mal') and last and last['e'] in ('baja', 'pone'):
                log('%s a la %s: %s' % ('Regresar' if now['r'] else 'Actualizar', now['v'], 'quedó' if now['e'] == 'bien' else now['t']))
            self.told()

    def ask(self, d):
        """{v: cuál, k: en qué commit está} la pone. {v: cuál, r: true} regresa a la guardada. (bien, qué decir)"""
        v, k, back = str(d.get('v')), str(d.get('k')), d.get('r') is True
        with self.lock:
            now = self.news()
            if now and now['e'] in ('baja', 'pone'):
                return True, 'Tu BELABOX ya se está actualizando'
            wrong = ('Esta BELABOX todavía no tiene el botón para actualizarse' if not os.path.exists(self.DOOR) else
                     'No entendí qué versión poner' if not re.fullmatch(r'\d{1,3}(\.\d{1,3}){2}', v) or not back and not re.fullmatch('[0-9a-f]{40}', k) else
                     'Tu BELABOX ya tiene la %s' % v if v == VERSION else
                     'Tu BELABOX ya no tiene guardada la %s' % v if back and v != self.previous() else
                     'Tu BELABOX ya tiene una versión más nueva' if not back and numbers(v) < numbers(VERSION) else
                     LIVE if self.live() else None)
            if wrong:
                self.set('mal', line(v, 11), back, t=wrong)
                return False, wrong
            self.set('baja', v, back)
        log('%s la %s' % ('Regresando a' if back else 'Bajando', v))
        threading.Thread(target=self.run, args=(v, None if back else k), daemon=True).start()
        return True, 'Regresando a la %s' % v if back else 'Bajando la %s' % v

    def run(self, v, k):
        back, wrong, script = k is None, None, b''
        try:
            if k:
                script = self.fetch(OFFICIAL % k, lambda p: self.set('baja', v, p=p))
                if official(script) != v:
                    raise ValueError('otra versión')
            wrong = LIVE if self.live() else self.give({'v': v, 'r': back}, script)
        except urllib.error.HTTPError as e:
            wrong = 'La página de donde se baja contestó con un error (%d). Inténtalo más tarde' % e.code
        except ValueError:
            wrong = 'Lo que se bajó no es un instalador original de TQ Link, o llegó dañado. No se cambió nada'
        except ConnectionError:
            wrong = 'El botón para actualizar no contestó. Reinicia la Belabox y vuelve a intentarlo'
        except OSError:
            wrong = 'No se pudo bajar. Revisa que tu Belabox tenga internet y vuelve a intentarlo'
        except Exception as e:
            wrong = 'Algo falló antes de empezar (%s). No se cambió nada' % type(e).__name__
        if wrong:
            self.set('mal', v, back, t=wrong)

    def give(self, head, script):
        """Se lo entrega al que puede ponerlo. Regresa por qué no quiso, o nada si ya empezó: desde ahí él cuenta cómo va."""
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(20)
            try:
                s.connect(self.DOOR)
                s.sendall(json.dumps(head).encode() + b'\n' + script)
                s.shutdown(socket.SHUT_WR)
                return json.loads(s.makefile('rb').readline(4096))['t']
            except (OSError, ValueError, KeyError, TypeError) as e:
                raise ConnectionError(str(e))


def renew(folder=os.path.dirname(Update.DOOR), saved=Update.SAVED, shell='/bin/sh'):
    """El que sí es root. Solo lo abre systemd cuando TQ Link lo pide, corre el mismo instalador que usarías tú y se cierra.
    No confía en quien le habla: vuelve a revisar la firma de lo que va a correr."""
    sock = socket.socket(fileno=os.dup(0))
    sock.settimeout(20)
    who = struct.unpack('3i', sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]
    allowed = {0}
    with contextlib.suppress(OSError):
        allowed.add(os.stat('/run/tq-link').st_uid)
    if who not in allowed:
        return 'No es TQ Link'

    def tell(text):
        with contextlib.suppress(OSError):
            sock.sendall(json.dumps({'t': text}).encode() + b'\n')
        sock.close()
        return 1 if text else 0

    def news(e, text=''):
        with open(temp, 'w', encoding='utf-8') as f:
            json.dump({'e': e, 'v': v, 'r': back, 't': text, 'at': time.monotonic()}, f, ensure_ascii=False)
        os.chmod(temp, 0o644)
        os.replace(temp, os.path.join(folder, 'estado.json'))
    path, temp = os.path.join(folder, 'install.sh'), os.path.join(folder, 'estado.tmp')
    try:
        with sock.makefile('rb') as f:
            head, script = json.loads(f.readline(1024)), f.read(4 << 20)
        v, back = str(head['v']), head['r'] is True
        if back:
            with open(os.path.join(saved, 'instalador'), 'rb') as f:
                script = f.read()
        inside = official(script)
        if not back and inside != v:
            raise ValueError('otra versión')
    except FileNotFoundError:
        return tell('La Belabox no guardó el instalador. Regresa con la forma manual')
    except (OSError, ValueError, KeyError, TypeError):
        return tell('El instalador no es original de TQ Link, o llegó dañado. No se cambió nada')
    try:
        with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), 'wb') as f:
            f.write(script)
        news('pone')
    except OSError as e:
        return tell('La Belabox no pudo preparar la instalación (%s). Reiníciala y vuelve a intentarlo' % type(e).__name__)
    tell('')
    try:
        r = subprocess.run([shell, path] + (['regresar'] if back else []), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        said = [x.strip() for x in r.stdout.decode('utf-8', 'replace').splitlines() if x.strip()]
        print('\n'.join(said), flush=True)
        # El instalador explica al final por qué no se pudo y qué versión quedó. Si se pudo, solo importan sus advertencias.
        if r.returncode:
            text = said[-1] if said else 'El instalador se cerró sin decir por qué'
            news('mal', text.replace('Listo: quedó', 'La nueva no abrió bien: quedó').replace(' La nueva no se instaló.', ''))
        else:
            news('bien', ' '.join(x for x in said if x.startswith('OJO')))
        return r.returncode
    finally:
        with contextlib.suppress(OSError):
            os.remove(path)


# ---------- Prueba en la placa ----------

class Trial:
    """`sudo tq-link medir`: dos cámaras de mentira contra el mezclador de verdad, con el chip de verdad y sin tocar tu directo.
    Compara lo que cuesta achicar con el procesador y con el achicador del chip."""
    SECONDS, SETTLE = 10, 4

    def __init__(self):
        self.gst, self.pc = Gst(), os.environ.get('TQ_PC')
        lost = [x for x in ('videotestsrc', 'h264parse', 'appsink', 'x264enc' if self.pc else 'mpph264enc') if not self.gst.has(x)]
        if lost:
            raise RuntimeError('faltan ' + ', '.join(lost))

    def film(self, w, h):
        """Tres segundos de video de prueba, hechos con el codificador de la propia Belabox."""
        enco = 'x264enc speed-preset=ultrafast tune=zerolatency key-int-max=30 bitrate=8000' if self.pc else \
            self.gst.knobs('mpph264enc', bps=8000000, gop=30)
        line = Line(self.gst, 'videotestsrc num-buffers=90 pattern=smpte horizontal-speed=6 ! video/x-raw,format=NV12,width=%d,height=%d,framerate=30/1 ! '
                              '%s ! h264parse config-interval=0 ! video/x-h264,stream-format=avc,alignment=au ! appsink name=sale sync=false max-buffers=200' % (w, h, enco))
        config, frames = None, []
        for _ in range(90):
            shot = line.pull(5)
            if not shot:
                raise RuntimeError(line.trouble() or 'el codificador no entregó el video de prueba')
            text = self.gst.g.gst_caps_to_string(self.gst.g.gst_sample_get_caps(shot.sample))
            found = re.search(r'codec_data=\(buffer\)([0-9a-f]+)', self.gst.c.string_at(text).decode())
            self.gst.g.g_free(text)
            config = config or found and bytes.fromhex(found[1])
            data = self.gst.read(shot.buffer)
            frames.append((b'\x17' if whole(data) else b'\x27') + b'\1\0\0\0' + data)
        line.close()
        if not config or frames[0][0] != 0x17:
            raise RuntimeError('el video de prueba salió incompleto')
        return config, frames

    def cover(self, film):
        """Tapa y destapa delante del decodificador de esta placa, como pasa en BELABOX. Regresa si todo se vio como debe."""
        (config, frames), cover, seen = film, Cover(1080), []
        line = Line(self.gst, 'appsrc name=entra is-live=true format=time block=true max-bytes=50000000 ! h264parse ! %s ! videoconvert ! videoscale ! '
                              'video/x-raw,format=GRAY8,width=160,height=90 ! appsink name=sale sync=false max-buffers=200' % ('avdec_h264' if self.pc else 'mppvideodec'))
        try:
            for n in range(120):
                if n % 40 == 0:
                    line.caps('video/x-h264,stream-format=avc,alignment=au,codec_data=(buffer)' + (cover.avc[5:] if n == 40 else config).hex())
                data = cover.next() if 40 <= n < 80 else frames[n % 40]
                line.push(self.gst.stamp(self.gst.buffer(data[5:]), int(n * 1e9 / 30)))
            while len(seen) < 120:
                shot = line.pull(2)
                if not shot:
                    break
                seen.append(max(self.gst.read(shot.buffer)) < 45)
            wrong = line.trouble()
        finally:
            line.close()
        # El decodificador puede quedarse con los últimos cuadros, pero nunca revolverlos.
        turns = [n for n in range(1, len(seen)) if seen[n] != seen[n - 1]]
        return not wrong and len(seen) > 100 and not seen[0] and len(turns) == 2 and turns[0] >= 38 and 38 <= turns[1] - turns[0] <= 42

    @staticmethod
    def used():
        """Segundos de procesador que lleva gastados el mezclador, sumando todos los núcleos."""
        try:
            pid = subprocess.run(['systemctl', 'show', '-p', 'MainPID', '--value', 'tq-recuadro.service'],
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=2).stdout.decode().strip()
            with open('/proc/%d/stat' % int(pid)) as f:
                return sum(map(int, f.read().rsplit(')', 1)[1].split()[11:13])) / os.sysconf('SC_CLK_TCK')
        except (OSError, ValueError, subprocess.SubprocessError):
            return None

    def run(self, films, rga):
        """Regresa lo que midió el mezclador ya parejo, y lo que dijo."""
        mode, limit = installed_mode(), ms() + 15000
        while mode and not os.path.exists(os.path.join(PROGRAM, 'entrada')) and ms() < limit:
            time.sleep(.2)          # el relevo se vuelve a abrir después de cada vuelta
        sock, lock, said, told, wrong = socket.socket(socket.AF_UNIX), threading.Lock(), [], [], []
        sock.settimeout(15)
        sock.connect(Inset.PATH)

        def send(kind, slot, at, body):
            with lock:
                sock.sendall(PIECE.pack(kind, slot, at, len(body)) + body)

        def hear(n):
            data = b''
            while len(data) < n:
                more = sock.recv(n - len(data))
                if not more:
                    raise ConnectionError('el mezclador se cerró')
                data += more
            return data
        awake, done = threading.Event(), threading.Event()

        def listen():
            try:
                while True:
                    kind, _, _, n = PIECE.unpack(hear(PIECE.size))
                    body = hear(n)
                    if kind == b'J':
                        m = json.loads(body)
                        if 'suceso' in m:
                            told.append(m['suceso'])
                        if m.get('error'):
                            raise RuntimeError(m['error'])
                        if m.get('listo'):
                            awake.set()
                        if 'fps' in m:
                            said.append((ms(), m))
            except (OSError, RuntimeError) as e:
                if not done.is_set():
                    wrong.append(str(e) or type(e).__name__)
                awake.set()
        threading.Thread(target=listen, daemon=True).start()
        try:
            send(b'J', 0, 0, json.dumps({'lienzo': [1920, 1080], 'latencia': 65, 'modo': 'copia', 'virtual': mode,
                                         'rga': 'prueba' if rga else False}).encode())
            if not awake.wait(12):
                raise RuntimeError('el mezclador no abre')
            for i, (config, _) in enumerate(films):
                send(b'C', i, i + 1, config)
            send(b'J', 0, 0, json.dumps({**Inset.START, 'main': 0, 'inset': 1, 'listos': [0, 1]}).encode())
            began, before = ms(), None
            for n in range(30 * self.SECONDS):
                time.sleep(max(began + n * 1000 / 30 - ms(), 0) / 1000)
                if wrong:
                    raise RuntimeError(wrong[0])
                if n == 30 * self.SETTLE:
                    before = ms(), self.used()
                for i, (_, frames) in enumerate(films):
                    send(b'V', i, ms(), frames[n % len(frames)])
            spent, now = self.used(), ms()
            done.set()
            send(b'Z', 0, 0, b'')
        except OSError as e:
            raise RuntimeError(wrong[0] if wrong else str(e))
        finally:
            done.set()
            sock.close()
        steady = [m for at, m in said if at > before[0] + 1000]
        if not steady:
            raise RuntimeError('el mezclador no dio medidas')
        mean = {k: sum(m.get(k) or 0 for m in steady) / len(steady) for k in ('nuevos', 'pequena', 'sale', 'junta', 'copia', 'achica', 'calor')}
        mean['cpu'] = 100 * (spent - before[1]) * 1000 / (now - before[0]) / os.cpu_count() if None not in (spent, before[1]) else None
        mean['chip'] = any(m.get('rga') for m in steady[-1:]) and any('con el chip' in x for x in told)
        return mean, [x for x in told if 'chip' in x or ' ms' in x]


def whole(data):
    """¿Es un cuadro completo (IDR)? Las piezas vienen con su tamaño adelante."""
    at = 0
    while at + 4 < len(data):
        if data[at + 4] & 31 == 5:
            return True
        at += 4 + int.from_bytes(data[at:at + 4], 'big')
    return False


def installed_mode():
    """La salida elegida al instalar. Esta orden corre fuera del servicio y no hereda su configuración."""
    try:
        with open('/etc/systemd/system/tq-recuadro.service.d/70-tq-virtual.conf') as f:
            return (re.findall(r'^Environment=TQ_VIRTUAL=(memoria|v4l2)$', f.read(), re.M) or [None])[0]
    except OSError:
        return direct_mode()


def running(name):
    for pid in os.listdir('/proc'):
        with contextlib.suppress(OSError):
            if pid.isdigit():
                with open('/proc/%s/comm' % pid) as f:
                    if f.read().strip() == name:
                        return True
    return False


def busy():
    try:
        return subprocess.run(['systemctl', 'is-active', '--quiet', 'tq-recuadro.service']).returncode == 0
    except OSError:
        return False        # sin systemd, como al ensayar


def measure():
    if os.geteuid():
        return 'Falta sudo. Usa: sudo tq-link medir'
    if running('belacoder'):
        return 'Estás transmitiendo. Detén el directo en BELABOX y vuelve a intentarlo.'
    print('Prueba de TQ Link %s. Tarda poco más de un minuto.' % VERSION, flush=True)
    limit, told = ms() + 30000, False
    while busy():       # al apagar las cámaras, el mezclador las espera 20 s antes de cerrarse
        if ms() > limit:
            return 'El mezclador está ocupado. Apaga el recuadro o tus cámaras y vuelve a intentarlo.'
        if not told:
            print('Esperando a que el mezclador se desocupe...', flush=True)
        told = True
        time.sleep(1)
    try:
        trial, results, notes = Trial(), [], []
        try:
            covers = trial.cover(trial.film(1920, 1080))
        except RuntimeError as e:
            covers = False
            notes.append('tapar: %s' % e)
        print('\nTapar el directo: %s' % ('funciona en esta placa.' if covers else 'NO funciona en esta placa. No lo uses y mándame una foto.'), flush=True)
        for name, size in (('Dos cámaras en 1080p', (1920, 1080)), ('Dos cámaras en 720p', (1280, 720))):
            print('\n' + name, flush=True)
            films = [trial.film(*size)] * 2
            pair = []
            for rga in (False, True):
                label = 'chip' if rga else 'procesador'
                try:
                    m, told = trial.run(films, rga)
                except (OSError, RuntimeError) as e:
                    print('  Con el %s: falló (%s)' % (label, e), flush=True)
                    pair.append(None)
                    time.sleep(3)
                    continue
                notes += [x for x in told if x not in notes]
                pair.append(m if not rga or m['chip'] else None)
                if rga and not m['chip']:
                    print('  Con el chip: no se pudo, siguió el procesador', flush=True)
                else:
                    print('  Con el %s: grande %.0f, chica %.0f cuadros, %.1f ms%s%s' % (
                        label, m['nuevos'], m['pequena'], m['junta'] + m['copia'] + m['achica'],
                        ', ocupa %.1f %% del procesador' % m['cpu'] if m['cpu'] is not None else '', ', %.0f °C' % m['calor'] if m['calor'] else ''), flush=True)
                time.sleep(2)
            results.append(pair)
    except (OSError, RuntimeError) as e:
        return 'No se pudo hacer la prueba: %s' % e
    print('\nDetalles:')
    with contextlib.suppress(OSError, ValueError):
        with open('/sys/devices/system/cpu/cpu%d/cpufreq/scaling_governor' % max(os.sched_getaffinity(0))) as f:
            print('  procesador en modo ' + f.read().strip())
    for x in notes[-12:]:
        print('  ' + x)

    def smooth(m):
        return bool(m and m['nuevos'] > 28.5 and m['pequena'] >= 28.5)

    def cost(m):
        return m['cpu'] if m['cpu'] is not None else m['junta'] + m['copia'] + m['achica']
    plain, chip = zip(*results)
    print('\nResultado:')
    if all(map(smooth, chip)) and all(not smooth(a) or cost(b) < 0.95 * cost(a) for a, b in results):
        print('El chip funciona bien y le quita trabajo al procesador.')
        print('Ya está activado.' if os.path.exists(Rga.MARK) else 'Para activarlo: sudo tq-link chip')
    elif all(map(smooth, plain)):
        print('El procesador alcanza bien. No hace falta activar el chip.')
    elif all(map(smooth, results[1])):
        print('En 720p va fluido. En 1080p todavía no alcanza.')
    else:
        print('No va fluido. Mándame una foto de esta pantalla.')
    return 0


def switch(value):
    """sudo tq-link chip: pide el achicador del chip. sudo tq-link chip no: lo quita."""
    if value not in (None, 'si', 'sí', 'no'):
        return 'Usa: sudo tq-link chip, o sudo tq-link chip no'
    try:
        if value == 'no':
            with contextlib.suppress(FileNotFoundError):
                os.remove(Rga.MARK)
            print('Listo. El recuadro se achica con el procesador, como siempre.')
        else:
            os.makedirs(os.path.dirname(Rga.MARK), exist_ok=True)
            with open(Rga.MARK, 'w'):
                pass
            print('Listo. El recuadro se achica con el chip. Si algo falla, regresa solo al procesador.')
            print('Para quitarlo: sudo tq-link chip no')
    except PermissionError:
        return 'Falta sudo. Usa: sudo tq-link chip'
    print('Cuenta desde la próxima vez que prendas el recuadro.')
    return 0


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
    server.diary = Diary(server.folder)
    log.heard = server.diary.add
    stop = asyncio.Event()
    import signal
    for s in (signal.SIGTERM, signal.SIGINT):
        asyncio.get_running_loop().add_signal_handler(s, stop.set)
    listener = await asyncio.start_server(server.serve, '0.0.0.0', a.puerto, limit=16384)
    log('TQ Link %s en el puerto %d' % (VERSION, a.puerto))
    clock = asyncio.ensure_future(server.clock())
    clock.add_done_callback(lambda _: stop.set())
    server.video = Video(server.folder)
    server.video.told, server.video.heard = server.tell_cameras, server.diary.add
    video = asyncio.ensure_future(server.video.run())
    cameras = asyncio.ensure_future(watch(server, Cameras(awake=server.video.awake, places=places, nets=nets, creates=creates, country=server.video.country)))
    kickfeed, loop = KickFeed(os.path.join(server.folder, 'kickfeed')), asyncio.get_running_loop()
    feed = asyncio.ensure_future(tell(server, kickfeed))
    orders = Orders(kickfeed, lambda d: asyncio.run_coroutine_threadsafe(server.order(d), loop).result(10))
    threading.Thread(target=orders.run, daemon=True).start()
    threading.Thread(target=Return(kickfeed, orders).run, daemon=True).start()
    alive = asyncio.ensure_future(pulse(server.diary))
    try:
        await stop.wait()
    finally:
        server.diary.add(Diary.BYE)
        alive.cancel()
        server.diary.flush(finish=True)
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
    p.add_argument('orden', nargs='?', choices=['kickfeed', 'medir', 'chip', 'video', 'recuadro', 'salida', 'perfil', 'limpiar-virtual', 'oido', 'cable', 'actualizar'],
                   help='kickfeed <token>: ver tus redes en Kick Feed; kickfeed quitar: dejar de mandarlos; medir: probar el recuadro sin transmitir; '
                        'chip: achicar con el chip; chip no: dejar de hacerlo; las demás opciones son de uso interno')
    p.add_argument('token', nargs='?')
    p.add_argument('--puerto', type=int, default=PORT)
    p.add_argument('--auto', type=float, default=10, help='minutos en que acepta teléfonos nuevos; -1 siempre, 0 nunca')
    p.add_argument('--version', action='version', version=VERSION)
    args = p.parse_args()
    faulthandler.enable()       # si truena por dentro o systemd lo da por pasmado, que el registro diga dónde
    if args.orden == 'video':
        sys.exit(asyncio.run(studio()))
    if args.orden == 'recuadro':
        sys.exit(mixer())
    if args.orden == 'salida':
        sys.exit(keeper())
    if args.orden == 'cable':
        sys.exit(reader())
    if args.orden == 'actualizar':
        sys.exit(renew())
    if args.orden == 'oido':
        try:
            sys.exit(hearing(args.token or ''))
        except BrokenPipeError:
            os._exit(0)
    if args.orden == 'medir':
        sys.exit(measure())
    if args.orden == 'chip':
        sys.exit(switch(args.token))
    if args.orden == 'limpiar-virtual':
        cleanup_program()
        sys.exit(0)
    if args.orden == 'perfil':
        if args.token not in ('memoria', 'v4l2'):
            sys.exit('Modo desconocido')
        try:
            os.environ.pop('TQ_PC', None)
            direct_plugins(Gst(), args.token, chip=True)
            space = os.statvfs('/dev/shm')
            if space.f_bavail * space.f_frsize < ((24 if args.token == 'memoria' else 1) << 20):
                raise RuntimeError('falta espacio en /dev/shm')
            print(direct_profile(args.token))
        except (OSError, RuntimeError, AttributeError) as e:
            sys.exit('Salida directa no disponible. %s. No se cambió nada.' % e)
        sys.exit(0)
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
# Sin esperar a que haya internet: si prendes la Belabox antes que el hotspot, TQ Link ya está listo cuando aparezca.
After=network.target
StartLimitIntervalSec=0

[Service]
ExecStartPre=-+/sbin/modprobe tun
ExecStart=/usr/bin/python3 -I -B /usr/local/bin/tq-link --auto 10
Restart=always
RestartSec=1
# Si se queda pasmado un minuto entero, se vuelve a abrir solo.
WatchdogSec=60
# Un usuario propio con un solo permiso: crear redes y sus rutas.
DynamicUser=yes
StateDirectory=tq-link
StateDirectoryMode=0700
RuntimeDirectory=tq-link
AmbientCapabilities=CAP_NET_ADMIN
CapabilityBoundingSet=CAP_NET_ADMIN
DevicePolicy=closed
DeviceAllow=/dev/net/tun rw
# Solo para oír el receptor USB de tus micrófonos, si lo eliges.
DeviceAllow=char-alsa rw
SupplementaryGroups=audio
ProtectHome=yes
MemoryMax=320M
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
cat > "$tmp/inset" <<'FIN_DEL_RECUADRO'
[Unit]
Description=TQ Link: recuadro
StartLimitIntervalSec=0

[Service]
# Solo existe mientras hay recuadro: systemd lo abre cuando TQ Link toca su entrada, y se cierra solo.
ExecStart=/usr/bin/python3 -I -B /usr/local/bin/tq-link recuadro
Environment=GST_REGISTRY=/var/cache/tq-recuadro/piezas
CacheDirectory=tq-recuadro
# El chip de video solo lo puede abrir root. Por eso va aparte y encerrado: sin red, sin permisos de más,
# sin poder escribir en el sistema y sin ver otros aparatos.
CapabilityBoundingSet=
NoNewPrivileges=yes
PrivateNetwork=yes
RestrictAddressFamilies=AF_UNIX
ProtectSystem=strict
ProtectHome=yes
ReadOnlyPaths=/dev
PrivateTmp=yes
DevicePolicy=closed
DeviceAllow=/dev/mpp_service rw
DeviceAllow=/dev/rga rw
DeviceAllow=char-dma_heap rw
DeviceAllow=char-drm rw
MemoryMax=700M
# Si se traba completo, se cierra y se abre otro. Mientras tanto sigue la cámara directa.
WatchdogSec=20
WatchdogSignal=SIGKILL
NotifyAccess=main
TasksMax=200
TimeoutStopSec=2
Nice=-5
FIN_DEL_RECUADRO
cat > "$tmp/door" <<'FIN_DE_LA_ENTRADA'
[Unit]
Description=TQ Link: entrada del recuadro

[Socket]
ListenStream=/run/tq-recuadro/entrada
SocketMode=0666
DirectoryMode=0755
RemoveOnStop=yes
TriggerLimitIntervalSec=0

[Install]
WantedBy=sockets.target
FIN_DE_LA_ENTRADA
cat > "$tmp/cable" <<'FIN_DEL_CABLE'
[Unit]
Description=TQ Link: cámara por cable
CollectMode=inactive-or-failed
StartLimitIntervalSec=0

[Service]
# Solo existe mientras usas una cámara por USB o HDMI: systemd lo abre cuando TQ Link lo pide, y se cierra solo.
ExecStart=/usr/bin/python3 -I -B /usr/local/bin/tq-link cable
StandardInput=socket
StandardOutput=journal
StandardError=journal
Environment=GST_REGISTRY=/var/cache/tq-cable/piezas HOME=/var/cache/tq-cable
CacheDirectory=tq-cable
# Abrir la cámara pide ser root. Por eso va aparte y encerrado: sin red, sin permisos de más y viendo solo cámaras, sonido y el chip de video.
CapabilityBoundingSet=
NoNewPrivileges=yes
PrivateNetwork=yes
# NETLINK es como la biblioteca de USB pregunta qué hay conectado.
RestrictAddressFamilies=AF_UNIX AF_NETLINK
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
DevicePolicy=closed
DeviceAllow=char-usb_device rw
DeviceAllow=char-video4linux rw
DeviceAllow=char-alsa rw
DeviceAllow=/dev/mpp_service rw
DeviceAllow=/dev/rga rw
DeviceAllow=char-dma_heap rw
DeviceAllow=char-drm rw
MemoryMax=300M
TasksMax=100
TimeoutStopSec=3
Nice=-5
FIN_DEL_CABLE
cat > "$tmp/plug" <<'FIN_DEL_ENCHUFE'
[Unit]
Description=TQ Link: entrada de las cámaras por cable

[Socket]
ListenStream=/run/tq-cable/entrada
# Un proceso por cámara: si una truena, la otra sigue.
Accept=yes
MaxConnections=8
SocketMode=0666
DirectoryMode=0755
RemoveOnStop=yes
TriggerLimitIntervalSec=0

[Install]
WantedBy=sockets.target
FIN_DEL_ENCHUFE
cat > "$tmp/shop" <<'FIN_DEL_TALLER'
[Unit]
Description=TQ Link: actualizar
CollectMode=inactive-or-failed
StartLimitIntervalSec=0

[Service]
# Solo existe mientras se actualiza: systemd lo abre cuando tocas el botón, y se cierra solo.
# Instalar pide ser root. Por eso va aparte, solo le contesta a TQ Link y solo corre instaladores firmados (ver official en el programa).
ExecStart=/usr/bin/python3 -I -B /usr/local/bin/tq-link actualizar
StandardInput=socket
StandardOutput=journal
StandardError=journal
Environment=HOME=/tmp GST_REGISTRY=/tmp/piezas PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
NoNewPrivileges=yes
ProtectHome=yes
PrivateTmp=yes
MemoryMax=400M
TasksMax=100
FIN_DEL_TALLER
cat > "$tmp/bell" <<'FIN_DEL_BOTON'
[Unit]
Description=TQ Link: entrada para actualizar con un botón

[Socket]
ListenStream=/run/tq-actualizar/entrada
# Uno a la vez. Va con Accept para que siga abierto aunque la instalación cambie esta misma entrada.
Accept=yes
MaxConnections=1
SocketMode=0666
DirectoryMode=0755
RemoveOnStop=yes
TriggerLimitIntervalSec=0

[Install]
WantedBy=sockets.target
FIN_DEL_BOTON
cat > "$tmp/keeper" <<'FIN_DE_LA_SALIDA'
[Unit]
Description=TQ Link: salida directa
StartLimitIntervalSec=0

[Service]
# El relevo: BELABOX lee de aquí. Solo se instala con la salida directa. Sostiene la última imagen y silencio
# mientras el mezclador se repara, y no toca el chip.
ExecStart=/usr/bin/python3 -I -B /usr/local/bin/tq-link salida
ExecStopPost=/usr/bin/python3 -I -B /usr/local/bin/tq-link limpiar-virtual
Restart=always
RestartSec=1
RestartPreventExitStatus=2
WatchdogSec=15
WatchdogSignal=SIGKILL
NotifyAccess=main
RuntimeDirectory=tq-programa
RuntimeDirectoryMode=0700
Environment=GST_REGISTRY=/var/cache/tq-salida/piezas
CacheDirectory=tq-salida
CapabilityBoundingSet=
NoNewPrivileges=yes
PrivateNetwork=yes
RestrictAddressFamilies=AF_UNIX
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=/dev/shm
PrivateTmp=yes
DevicePolicy=closed
UMask=0077
MemoryMax=300M
TasksMax=100
TimeoutStopSec=3
Nice=-5

[Install]
WantedBy=multi-user.target
FIN_DE_LA_SALIDA
# Un grupo que no existe impediría abrir TQ Link.
getent group audio > /dev/null || sed -i '/^SupplementaryGroups=audio$/d' "$tmp/unit"
[ -z "$back" ] || cp "$saved/bin" "$saved/unit" "$saved/mdns" "$saved/inset" "$saved/door" "$tmp/"
if [ -n "$back" ]; then   # antes de la 1.10.0 no había cámaras por cable, y antes de la 1.15.0 no había botón
  rm -f "$tmp/cable" "$tmp/plug" "$tmp/shop" "$tmp/bell"
  if [ -s "$saved/cable" ] && [ -s "$saved/plug" ]; then cp "$saved/cable" "$saved/plug" "$tmp/"; fi
  if [ -s "$saved/shop" ] && [ -s "$saved/bell" ]; then cp "$saved/shop" "$saved/bell" "$tmp/"; fi
fi
python3 -I -B "$tmp/bin" --version > /dev/null

# No pisar una versión más reciente con un instalador guardado en el teléfono.
if [ -f "$bin" ] && [ -z "$back" ]; then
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
if [ -n "$mode" ]; then
  for item in "$mainconf" "$mixconf"; do
    if [ -e "$item" ] && ! grep -qx '# TQ Link virtual' "$item"; then
      echo "Ya existe otra configuración en $item. No se cambió nada."
      exit 1
    fi
  done
  if [ -e "$profile" ] && ! grep -qF 'socket-path=/run/tq-programa/audio ' "$profile"; then
    echo "Ya existe otro perfil con ese nombre. No se cambió nada."
    exit 1
  fi
  python3 -I -B "$tmp/bin" perfil "$mode" > "$tmp/perfil"
  grep -qF 'socket-path=/run/tq-programa/audio ' "$tmp/perfil" || exit 1
  printf '# TQ Link virtual\n[Service]\nEnvironment=TQ_VIRTUAL=%s\n' "$mode" > "$tmp/mainconf"
  cp "$tmp/mainconf" "$tmp/mixconf"
  sed -i "s/^\[Service\]\$/[Service]\nEnvironment=TQ_VIRTUAL=$mode/" "$tmp/keeper"
  if [ "$mode" = v4l2 ]; then sed -i 's/^DevicePolicy=closed$/DevicePolicy=closed\nDeviceAllow=\/dev\/video42 rw/' "$tmp/keeper"; fi
  grep -qx "Environment=TQ_VIRTUAL=$mode" "$tmp/keeper" || exit 1
fi
# Se guarda la que está puesta. Si se vuelve a instalar la misma, la guardada no se toca.
guardar() {
  mkdir -p "$tmp/old" && cp "$bin" "$tmp/old/bin" && cp "$unit" "$tmp/old/unit" && cp "$mdns" "$tmp/old/mdns" &&
    cp "$inset" "$tmp/old/inset" && cp "$door" "$tmp/old/door" && mkdir -p "$saved" && rm -f "$saved/bin" "$saved/cable" "$saved/plug" "$saved/shop" "$saved/bell" &&
    { [ ! -f "$cable" ] || [ ! -f "$plug" ] || { cp "$cable" "$saved/cable" && cp "$plug" "$saved/plug"; }; } &&
    { [ ! -f "$shop" ] || [ ! -f "$bell" ] || { cp "$shop" "$saved/shop" && cp "$bell" "$saved/bell"; }; } &&
    cp "$tmp/old/unit" "$tmp/old/mdns" "$tmp/old/inset" "$tmp/old/door" "$saved/" && cp "$tmp/old/bin" "$saved/bin"
}
salida() {
  [ -n "$back" ] || [ ! -s "$saved/bin" ] || echo "Para volver a la versión que tenías: sudo sh $me regresar"
}
# Desde aquí se termina aunque se corte la conexión: ni la despedida de la terminal ni no poder escribir en ella lo detienen.
trap '' HUP PIPE
echo() { command echo "$@" 2>/dev/null || :; }
# Cada archivo se cambia de un solo golpe: si se va la luz queda el de antes o el nuevo, nunca uno a la mitad.
poner() {
  install -m "$1" "$2" "$3.nuevo" && mv -f "$3.nuevo" "$3"
}
poner_todo() {
  poner 755 "$1/bin" "$bin" && poner 644 "$1/unit" "$unit" && mkdir -p "${mdns%/*}" && poner 644 "$1/mdns" "$mdns" &&
    poner 644 "$1/inset" "$inset" && poner 644 "$1/door" "$door" || return 1
  if [ -s "$1/plug" ]; then
    poner 644 "$1/cable" "$cable" && poner 644 "$1/plug" "$plug" || return 1
  elif [ -f "$plug" ]; then
    systemctl disable --now tq-cable.socket 2>/dev/null || true
    rm -f "$cable" "$plug"
  fi
  if [ -s "$1/bell" ]; then
    poner 644 "$1/shop" "$shop" && poner 644 "$1/bell" "$bell" || return 1
  elif [ -f "$bell" ]; then
    systemctl disable --now tq-actualizar.socket 2>/dev/null || true
    rm -f "$shop" "$bell"
  fi
  sync 2>/dev/null || true
  systemctl daemon-reload
}
if [ -f "$bin" ] && ! cmp -s "$bin" "$tmp/bin"; then
  guardar 2>/dev/null || echo "OJO: no se pudo guardar la versión anterior."
fi
if [ -n "$mode" ] || [ -f "$mixconf" ] || [ -f "$mainconf" ] || [ -f "$keeper" ]; then   # aunque una instalación haya quedado a medias
  # El servicio anterior debe soltar la memoria con su propia versión y sus propios permisos.
  systemctl stop tq-link tq-recuadro.socket tq-recuadro.service 2>/dev/null || true
  retirar_perfil
fi
if [ -n "$mode" ]; then
  mkdir -p "$unit.d" "$inset.d" "$profiles"
  poner 644 "$tmp/perfil" "$profile"
  poner 644 "$tmp/mainconf" "$mainconf"
  poner 644 "$tmp/mixconf" "$mixconf"
  poner 644 "$tmp/keeper" "$keeper"
fi
poner_todo "$tmp"
# Las cámaras por cable van aparte: si no se puede, las inalámbricas funcionan igual.
if [ -f "$plug" ]; then
  systemctl enable tq-cable.socket 2>/dev/null || true
  systemctl restart tq-cable.socket || echo "OJO: las cámaras por cable no quedaron disponibles. Las demás funcionan igual."
fi
# Lo mismo con el botón: sin él se sigue pudiendo actualizar como siempre.
if [ -f "$bell" ]; then
  # Regresar con el botón usa este mismo archivo, sin internet.
  [ -n "$back" ] || [ ! -f "$0" ] || ! grep -q '^# TQ-FIRMA:' "$0" || { mkdir -p "$saved" && poner 644 "$0" "$saved/instalador"; } 2>/dev/null || echo "OJO: no se pudo guardar este instalador en la Belabox."
  systemctl enable tq-actualizar.socket 2>/dev/null || true
  systemctl restart tq-actualizar.socket || echo "OJO: el botón para actualizar no quedó disponible. Lo demás funciona igual."
fi
systemctl enable tq-link 2>/dev/null
# El recuadro va aparte: si no se puede, lo demás funciona igual.
systemctl stop tq-recuadro.service 2>/dev/null || true
systemctl enable tq-recuadro.socket 2>/dev/null || true
sostener() {
  [ -n "$mode" ] || return 0
  systemctl enable tq-salida.service 2>/dev/null
  systemctl restart tq-salida.service || return 1
  n=0
  until [ -S /run/tq-programa/entrada ]; do
    [ "$n" -lt 20 ] || { journalctl -u tq-salida -n 8 --no-pager -o cat || true; return 1; }
    n=$((n + 1))
    sleep 1
  done
}
fallo=
if [ -n "$mode" ] && { ! systemctl restart tq-recuadro.socket || ! sostener; }; then
  # Que una prueba fallida nunca deje la Belabox sin TQ Link.
  echo "Falló la salida directa. Se vuelve sola a la de siempre."
  systemctl stop tq-recuadro.socket tq-recuadro.service 2>/dev/null || true
  retirar_perfil
  systemctl daemon-reload
  fallo=1
  mode=
fi
if [ -z "$mode" ] && ! systemctl restart tq-recuadro.socket; then
  echo "OJO: el recuadro no quedó disponible. Tus cámaras funcionan igual."
fi
# Si la nueva no abre, se deja sola la que tenías: la Belabox nunca se queda sin TQ Link por actualizar.
rescatar() {
  [ -z "$back$mode" ] && [ -s "$saved/bin" ] && ! cmp -s "$saved/bin" "$tmp/bin" || return 0
  echo "Se vuelve a poner la versión que tenías..."
  poner_todo "$saved" || { echo "No se pudo. Inténtalo con: sudo sh $me regresar"; return 0; }
  [ ! -f "$plug" ] || systemctl restart tq-cable.socket 2>/dev/null || true
  [ ! -f "$bell" ] || systemctl restart tq-actualizar.socket 2>/dev/null || true
  systemctl stop tq-recuadro.service 2>/dev/null || true
  systemctl restart tq-recuadro.socket 2>/dev/null || true
  systemctl restart tq-link || true
  sleep 4
  if systemctl is-active --quiet tq-link; then
    echo "Listo: quedó la TQ Link $("$bin" --version) que ya tenías, con tus mismos ajustes. La nueva no se instaló."
  else
    echo "Tampoco abrió. Reinicia la Belabox y, si sigue igual: sudo sh $me regresar"
  fi
}
systemctl restart tq-link || true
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
    if [ "$n" -ge 20 ]; then
      echo "OJO: TQ Link no confirmó la entrada de varias cámaras en el puerto 1937."
      journalctl -u tq-link -n 15 --no-pager -o cat || true
      salida
      rescatar
      exit 1
    fi
    n=$((n + 1))
    sleep 1
  done
  echo "TQ Link $("$bin" --version) está listo. Ya recibe varias cámaras a la vez."
  if [ -n "$fallo" ]; then
    echo "La salida directa NO quedó. En BELABOX elige h265_rtmp_localhost_publish_live_30fps."
    exit 1
  elif [ -n "$mode" ]; then
    echo "Prueba por $mode. Enciende primero las cámaras y elige TQ Link directo 1080p30 en BELABOX."
    echo "Para volver al RTMP usa este archivo con la opción normal y el perfil h265_rtmp_localhost_publish_live_30fps."
  elif [ $# != 0 ]; then
    echo "En BELABOX elige h265_rtmp_localhost_publish_live_30fps."
  fi
  echo "En los próximos 10 minutos abre TQ Link en tu teléfono y toca Buscar mi BELABOX."
else
  echo "TQ Link no arrancó. Esto dice:"
  journalctl -u tq-link -n 15 --no-pager -o cat || true
  salida
  rescatar
  exit 1
fi
# TQ-FIRMA: KWO1DiqFS5Xmb1f65gKbEDNveI0nCBBsfRE2IM44jHUaIyMWc79pRZ/I6QEcd5t2LwolwecAeQHGKWkqitDQdqv23csaZbAbRpc0jYuOiBJrODuaIT1zmIhHM97Si5zlxDaHNUaHiQGFmGGVXYfNZspxDerQXi4IEbtaHMruhSjZhOJ7DxHrwt/QdV7IUVaXzPZTcp1FtHwtH/FSfnrFgSML12wePNpgHiXMPwX1p6Jl/6qjquEldh5/90Fea7+fylaU4AQAhGuiquhQlJOl47CWevWlhnhjGDTAWDOxmLmuQRjadvjlgDbbUI81iNHbDAisQodr7CwrBQdoXlUQtg==
