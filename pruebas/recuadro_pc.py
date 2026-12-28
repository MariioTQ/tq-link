"""Prueba de imagen del mezclador, sin abrir puertos ni necesitar la Orange Pi.

Desde la raíz: python3 -B pruebas/recuadro_pc.py
Necesita Linux, FFmpeg con libx264 y GStreamer con x264enc y avdec_h264 u openh264dec.
"""
import asyncio
import json
import os
import socket
import subprocess
import sys
import time
import weakref

from test_video import tq

FF = ['ffmpeg', '-nostdin', '-loglevel', 'error']


def raw_picture():
    """El chip suele dar NV12 con líneas extra al final. Comprobar la reducción,
    el color, el recorte y los bordes usando el mismo conversor que en la Box."""
    m = tq.Mixer(None)
    g = m.gst = tq.Gst()

    class Sample:
        def image(self):
            src = tq.Image(g, 'NV12', 1920, 1080)
            src.offsets[1] = 1920 * 1088
            return src

    shot = Sample()
    shot.buffer = g.buffer((bytes([48]) * 320 + bytes([160]) * 1280 + bytes([220]) * 320) * 1088
                           + bytes([85, 170]) * 960 * 544)
    kit = {}
    try:
        for form, w, h in [('original', 576, 324), ('circulo', 346, 346), ('cuadrado', 324, 324),
                           ('original', 866, 486), ('original', 1920, 1080)]:
            shape = (form, True, False, w, h)
            pic = m.shrink(m.eyes[0], shot, shape, kit)
            def point(x, y):
                i = (y * w + x) * 4
                return list(pic.room[i:i + 4])
            assert point(w // 2, h // 2) == [255, 160, 85, 170], (shape, point(w // 2, h // 2))
            assert point(0, 0)[0] == 0
            edge = [point(x, h // 2)[1] for x in (w // 10, 9 * w // 10)]
            assert edge == ([48, 220] if form == 'original' else [160, 160]), (shape, edge)
            assert (kit['mid'] is not None) == (w < 1920)
    finally:
        g.g.gst_mini_object_unref(shot.buffer)
        for mine in m.tools.values():
            for tool in mine.values():
                g.v.gst_video_converter_free(tool)
    print('NV12 OK, color, recorte, esquinas y cambios de tamaño')


def source(color, size):
    """Extrae la configuración AVC y los cuadros de una señal RTMP de un solo color."""
    video = subprocess.check_output(FF + ['-f', 'lavfi', '-i', 'color=%s:s=%s:r=30' % (color, size),
                                           '-c:v', 'libx264', '-preset', 'ultrafast', '-tune', 'zerolatency',
                                           '-threads', '2', '-g', '30', '-t', '1', '-f', 'flv', '-'])
    frames, i = [], 13
    while i < len(video):
        n = int.from_bytes(video[i + 1:i + 4], 'big')
        if video[i] == 9:
            body = video[i + 11:i + 11 + n]
            if body[1] == 0:
                config = body[5:]
            elif body[1] == 1:
                frames.append(body)
        i += n + 15
    return config, frames


def verify(config, frame, main, inset=None):
    """Decodifica un cuadro completo y comprueba los colores dentro y fuera del recuadro."""
    data = bytearray(b'FLV\x01\x01\0\0\0\x09' + bytes(4))
    for i, body in enumerate((config, frame)):
        body = bytes((23, i, 0, 0, 0)) + body
        data += b'\x09' + len(body).to_bytes(3, 'big') + bytes(7) + body + (11 + len(body)).to_bytes(4, 'big')
    rgb = subprocess.check_output(FF + ['-f', 'flv', '-i', '-', '-vf', 'scale=160:90', '-pix_fmt', 'rgb24',
                                         '-frames:v', '1', '-f', 'rawvideo', '-'], input=data)
    for x, y, channel in ((80, 45, main), (130, 18, 2 - main if inset is None else inset)):
        start = (160 * y + x) * 3
        if rgb[start + channel] < 180 or max(rgb[start + c] for c in range(3) if c != channel) > 70:
            raise AssertionError('Color equivocado en %d,%d: %r' % (x, y, rgb[start:start + 3]))


class LimitedMixer(tq.Mixer):
    """Imita un decodificador que no entrega otro cuadro hasta recuperar uno de los tres prestados."""
    def shrink(self, *args):
        start = time.monotonic()
        picture = super().shrink(*args)
        cost = float(os.environ.get('TQ_TEST_ACHICA_MS', 0)) / 1000
        if cost:
            time.sleep(max(0, cost - (time.monotonic() - start)))
        return picture

    def decoder(self, *args):
        line = super().decoder(*args)
        pull, in_use = line.pull, weakref.WeakSet()

        def read(timeout):
            if len(in_use) >= 3:
                time.sleep(0.002)
                return None
            frame = pull(timeout)
            if frame:
                in_use.add(frame)
            return frame
        line.pull = read
        return line

    def open(self, eye, gen, config, fresh=False):
        super().open(eye, gen, config, fresh)
        if os.environ.get('TQ_TEST_ATORA') and eye.i == 1 and not fresh:
            pull, until = eye.line.pull, time.monotonic() + 2       # la chica deja de entregar cuadros a los dos segundos

            def stop(timeout):
                if time.monotonic() < until:
                    return pull(timeout)
                time.sleep(timeout)
            eye.line.pull = stop
            if os.environ['TQ_TEST_ATORA'] == 'push':
                # Se llenó appsrc. Ni siquiera se puede leer la petición de reparación hasta liberar el decodificador.
                line, push = eye.line, eye.line.push
                def blocked(buffer):
                    while line.on and eye.pending >= 15 and time.monotonic() > until:
                        time.sleep(.01)
                    push(buffer)
                line.push = blocked


async def stuck(cameras, where):
    """El decodificador de la chica se atora: se cambia solo el suyo y la grande no se entera."""
    parent, child = socket.socketpair()
    proc = await asyncio.create_subprocess_exec(sys.executable, '-B', __file__, str(child.fileno()), pass_fds=(child.fileno(),),
                                                env=dict(os.environ, TQ_PC='1', TQ_TEST_ATORA=where, TQ_TEST_ACHICA_MS='0'), stderr=subprocess.PIPE)
    child.close()
    reader, writer = await asyncio.open_connection(sock=parent)

    def send(kind, i, at, body):
        writer.write(tq.PIECE.pack(kind, i, at, len(body)) + body)

    async def feed():
        send(b'J', 0, 0, json.dumps({'lienzo': [1280, 720], 'latencia': 65, 'modo': 'copia'}).encode())
        for i, (config, _) in enumerate(cameras):
            send(b'C', i, i + 1, config)
        send(b'J', 0, 0, json.dumps({**tq.Inset.START, 'main': 0, 'inset': 1}).encode())
        start = time.monotonic()
        for n in range(300):
            await asyncio.sleep(max(0, start + n / 30 - time.monotonic()))
            for i, (_, frames) in enumerate(cameras):
                send(b'V', i, 1000 * (start + n / 30), frames[n % len(frames)])
            await writer.drain()

    seen = []

    async def receive():
        while True:
            kind, _, _, n = tq.PIECE.unpack(await reader.readexactly(tq.PIECE.size))
            body = await reader.readexactly(n)
            if kind == b'J':
                info = json.loads(body)
                assert 'error' not in info, info
                if 'sale' in info:
                    seen.append((info['listos'][1], info['pequena'], info['nuevos'], info['sale']))

    hearing, feeding = asyncio.ensure_future(receive()), asyncio.ensure_future(feed())
    try:
        done, _ = await asyncio.wait({hearing, feeding}, timeout=12, return_when=asyncio.FIRST_COMPLETED)
        assert done, 'se detuvo el ensayo'
        for task in done:
            task.result()
    finally:
        hearing.cancel()
        feeding.cancel()
        await asyncio.gather(hearing, feeding, return_exceptions=True)
        writer.close()
        if proc.returncode is None:
            proc.terminate()
        notes = (await proc.communicate())[1].decode()
    still = [i for i, x in enumerate(seen) if x[1] == 0 and i > 1]
    assert still and max(still) - min(still) < 5 and seen[-1][0] == 2 and seen[-1][1] >= 24, (seen, notes)
    assert min(min(x[2:]) for x in seen[1:]) >= 24, (seen, notes)
    assert notes.count(': se cambia su decodificador') == 1, notes
    print('decodificador atorado en', where, 'OK, la chica volvió sola:', [x[1] for x in seen])


async def trial(mode, cameras, returning):
    # Par privado en lugar del socket de systemd. El proceso real no cambia sus permisos.
    parent, child = socket.socketpair()
    proc = await asyncio.create_subprocess_exec(sys.executable, '-B', __file__, str(child.fileno()),
                                                pass_fds=(child.fileno(),), env=dict(os.environ, TQ_PC='1'))
    child.close()
    reader, writer = await asyncio.open_connection(sock=parent)

    def send(kind, i, at, body):
        writer.write(tq.PIECE.pack(kind, i, at, len(body)) + body)

    def order(**values):
        send(b'J', 0, 0, json.dumps(values).encode())

    ready = asyncio.Event()

    async def feed():
        order(lienzo=[1280, 720], latencia=65, modo=mode)
        # Como la app, iniciar el reloj de la señal tras cargar las piezas. De otro modo
        # una PC ocupada consume parte de la pausa de dos segundos durante el arranque.
        await ready.wait()
        for i, (config, _) in enumerate(cameras):
            send(b'C', i, i + 1, config)
        start = time.monotonic()
        for n in range(255):
            await asyncio.sleep(max(0, start + n / 30 - time.monotonic()))
            if n in (0, 120):
                order(**{**tq.Inset.START, 'main': n // 120, 'inset': 1 - n // 120})
            if n == 165:
                send(b'X', 0, 0, b'')
            if n == 180:
                # La misma configuración, ahora con otra imagen. Detecta cuadros viejos marcados como nuevos.
                assert returning[0] == cameras[0][0]
                send(b'C', 0, 3, returning[0])
            for i, (_, frames) in enumerate(cameras):
                if i == 0:
                    if 30 <= n < 90 or 165 <= n < 180:
                        continue
                    if n >= 180:
                        frames = returning[1]
                send(b'V', i, 1000 * (start + n / 30), frames[n % len(frames)])
            await writer.drain()

    async def receive():
        config, painted, examples = None, 0, {}
        samples = []
        last = -1
        while len(examples) < 3:
            kind, _, at, n = tq.PIECE.unpack(await reader.readexactly(tq.PIECE.size))
            body = await reader.readexactly(n)
            if kind == b'J':
                info = json.loads(body)
                if 'error' in info:
                    raise RuntimeError(info)
                if info.get('listo'):
                    ready.set()
                painted = info.get('pintado', painted)
                if 'grande' in info and painted:
                    assert (info['grande'], painted) in ((1, 2), (2, 1), (2, 3)), info
                if 'sale' in info:
                    samples.append(info)
            elif kind == b'C':
                config = body
            elif kind in (b'V', b'v'):
                assert at > last, (last, at)
                last = at
                if kind == b'V' and painted:
                    examples[painted] = config, body
        # Con 55 ms por reducción caben unas 18 por segundo. Esperar el doble
        # de lo necesario dejaba solo 7 u 8. Con 26 ms aún caben las 30.
        minimum = 14 if int(os.environ.get('TQ_TEST_ACHICA_MS', 0)) == 55 else 24
        if not any(m['nuevos'] < 6 and m['pequena'] >= minimum and m['sale'] >= 23 for m in samples):
            raise AssertionError('La pausa de la grande detuvo la salida o el recuadro: %r' % samples)
        assert max(m['pausaGrandeMs'] for m in samples) >= 1500, samples
        assert max(m['pausaChicaMs'] for m in samples) == 0, samples
        return examples

    try:
        frames, _ = await asyncio.wait_for(asyncio.gather(receive(), feed()), 12)
        verify(*frames[2], 0)
        verify(*frames[1], 2)
        verify(*frames[3], 2, 1)
        print(mode, 'OK, intercambio rojo/azul y reconexión en verde sobre azul')
    finally:
        writer.close()
        await writer.wait_closed()
        if proc.returncode is None:
            proc.terminate()
        await proc.wait()


if __name__ == '__main__':
    if len(sys.argv) == 2:
        LimitedMixer(socket.socket(fileno=int(sys.argv[1]))).run()
    else:
        raw_picture()
        signals = source('red', '1920x1080'), source('blue', '1280x720')
        returning = source('lime', '1920x1080')
        for way in tq.Inset.WAYS:
            asyncio.run(trial(way, signals, returning))
        for where in ('pull', 'push'):
            asyncio.run(stuck(signals, where))
