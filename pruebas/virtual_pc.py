"""Prueba con FFmpeg y GStreamer en Linux. No toca los servicios ni los perfiles instalados."""
import asyncio
import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import time

from test_video import tq, A, B, DRON


def reader(g, folder, name, caps):
    return tq.Line(g, 'shmsrc name=entra socket-path=%s/%s is-live=true do-timestamp=true ! %s ! '
                   'appsink name=sale max-buffers=2 drop=true sync=false async=false enable-last-sample=false' %
                   (folder, name, caps))


def encoder(g, folder):
    # Sustituir solo las piezas que faltan en la PC y recoger los paquetes MPEG-TS.
    profile = tq.direct_profile('memoria', folder)
    profile = profile.replace('shmsrc ', 'shmsrc name=entra ', 1)
    profile = profile.replace('textoverlay name=overlay text="" valignment=top halignment=right font-desc="Monospace, 5"', 'identity')
    profile = profile.replace('mpph265enc name=venc_bps gop=60 zero-copy-pkt=0 qp-max=51',
                              'videoconvert ! video/x-raw,format=I420 ! x265enc speed-preset=ultrafast tune=zerolatency '
                              'option-string=pools=none:frame-threads=2 key-int-max=30')
    return tq.Line(g, profile.replace('appsink name=appsink', 'appsink name=sale sync=false async=false'))


async def test(folder):
    g = tq.Gst()
    loop = asyncio.get_running_loop()
    s = tq.Studio()
    s.order(dict(token='k7m2p', tipos={A: 'dji', B: 'dji', DRON: 'fly'}, buferes={A: 400, B: 600, DRON: 400},
                 aire=A, recuadro={'on': True, 'k': B}))
    server = await loop.create_server(lambda: tq.Incoming(s), '127.0.0.1', 0)
    host, port = server.sockets[0].getsockname()
    cams, readers = [], []
    keeper = subprocess.Popen([sys.executable, '-B', __file__, 'salida', folder])
    while not os.path.exists(os.path.join(folder, 'entrada')):
        assert keeper.poll() is None
        await asyncio.sleep(.05)
    parent, child = socket.socketpair()
    worker = subprocess.Popen([sys.executable, '-B', __file__, str(child.fileno()), folder], pass_fds=(child.fileno(),))
    child.close()

    def camera(key, color, size='1920x1080'):
        args = ['ffmpeg', '-loglevel', 'error', '-nostdin', '-re', '-f', 'lavfi', '-i',
                'color=%s:s=%s:r=30' % (color, size), '-f', 'lavfi', '-i', 'sine=frequency=600:sample_rate=48000',
                '-ac', '2', '-c:a', 'aac', '-c:v', 'libx264', '-preset', 'ultrafast', '-tune', 'zerolatency',
                '-threads', '2', '-g', '30', '-f', 'flv', 'rtmp://%s:%d/live/%s' % (host, port, key)]
        cams.append(subprocess.Popen(args))

    start, ready = time.monotonic(), None
    last = tick = -1
    seen, audible, counts = set(), set(), {}
    mux, packets = None, bytearray()
    try:
        camera(A, 'red')
        camera(B, 'blue')
        camera(DRON, 'yellow', '1280x720')
        while ready is None or time.monotonic() - ready < 26:
            elapsed = time.monotonic() - start
            if ready is None and s.inset.live:
                ready = time.monotonic()
            assert ready or elapsed < 10, s.inset.tries
            second = int(time.monotonic() - ready) if ready else -1
            s.flow()
            if elapsed >= tick:
                tick = elapsed + .075
                if s.tick():
                    await s.open()
                if s.inset.tick(tq.ms()):
                    assert parent.fileno() >= 0 and not s.inset.fails, s.inset.tries
                    _, link = await loop.create_connection(lambda: tq.Pipe(s.inset), sock=parent)
                    s.inset.start(link)
            assert worker.poll() is None and keeper.poll() is None and not s.inset.wrong, s.inset.tries
            if second != last:
                last = second
                m = s.report()
                print(second, m['salida'], m['aire'], m['recuadro']['estado'], m['recuadro']['fps'], flush=True)
                if second in (1, 4, 7, 9, 11, 12, 17):
                    connected = second not in (1, 11)
                    assert m['recuadro']['lectores'] == dict(video=connected, audio=connected), m['recuadro']
                if second in (1, 11):
                    assert s.inset.live, s.inset.tries
                    readers.extend((reader(g, folder, 'video', tq.CANVAS), reader(g, folder, 'audio', tq.PCM)))
                if second == 5:
                    s.order({'aire': B})
                if second == 6:
                    mux = encoder(g, folder)
                if second == 8:
                    s.order({'recuadro': {'on': False}})
                if second == 10:
                    mux.close()
                    mux = None
                    for r in readers:
                        r.close()
                    readers.clear()
                if second == 13:
                    s.order({'aire': DRON, 'recuadro': {'on': True, 'k': B}})
                if second == 15:
                    cams[1].terminate()
                if second == 18:
                    # La conexión sigue abierta, pero su RTMP deja de avanzar.
                    cams[2].send_signal(signal.SIGSTOP)
                if second == 20:
                    assert m['aire'] == A and s.cameras[DRON].link and not s.cameras[DRON].breaks
                    cams[2].send_signal(signal.SIGCONT)
                if second == 21:
                    assert m['aire'] == A     # la ráfaga de vuelta aún no basta para regresar
                    s.order({'tapado': True})
                if second == 22:
                    cams[0].terminate()
                    cams[2].terminate()         # tapado y sin ninguna cámara
                if second in (22, 25):
                    assert m['tapado'] and m['negro'] and m['salida'] == ('va' if second == 22 else 'fija'), m
            if readers:
                video, audio = readers
                shot = video.pull(0)
                if shot:
                    data = g.read(shot.buffer)
                    assert len(data) == 3110400
                    seen.add((second, data[540*1920+960], data[210*1920+1560]))
                    counts[second] = counts.get(second, 0) + 1
                    del shot
                sample = audio.pull(0)
                if sample:
                    pcm = g.read(sample.buffer)
                    if max(memoryview(pcm).cast('h')) > 100:
                        audible.add(second)
                    del sample
                for r in readers:
                    error = r.trouble()
                    assert not error, error
            if mux:
                error = mux.trouble()
                assert not error, error
                for _ in range(100):
                    packet = mux.pull(0)
                    if not packet:
                        break
                    packets.extend(g.read(packet.buffer))
                    del packet
            await asyncio.sleep(.003)
        # Tolerar redondeo de color. La salida tiene que coincidir de verdad, incluso al volver a abrirla.
        for t, big, small in [(4, 81, 41), (7, 41, 81), (9, 41, 41), (12, 41, 41), (14, 210, 41), (17, 210, 210), (20, 81, 81)]:
            assert counts.get(t, 0) >= 20, counts
            assert any(x == t and abs(y-big) < 4 and abs(z-small) < 4 for x, y, z in seen), (t, sorted(seen))
            assert t in audible, audible
        for t in (22, 23, 24, 25):
            assert counts.get(t, 0) >= 20 and max(y for x, *both in seen if x == t for y in both) <= 28, (counts, sorted(seen))
            assert t not in audible, audible
        probe = subprocess.check_output(['ffprobe', '-v', 'error', '-show_streams', '-of', 'json', '-'], input=packets)
        streams = {s['codec_name']: s for s in json.loads(probe)['streams']}
        assert (streams['hevc']['width'], streams['hevc']['height']) == (1920, 1080)
        assert (streams['aac']['sample_rate'], streams['aac']['channels']) == ('48000', 2)
        print('OK. HEVC y AAC, intercambio, PiP apagado, reapertura, dron, pérdida de la secundaria, respaldo y tapado sin cámaras.', counts)
    finally:
        if mux:
            mux.close()
        for r in readers:
            r.close()
        for p in cams:
            p.send_signal(signal.SIGCONT)
            p.terminate()
        for _ in range(100):
            if all(p.poll() is not None for p in cams):
                break
            await asyncio.sleep(.02)
        s.inset.close()
        if s.out:
            s.out.close()
        server.close()
        for link in list(s.links):
            link.transport.close()
        await asyncio.sleep(.15)
        await server.wait_closed()
        keeper.terminate()
        for p in cams + [worker, keeper]:
            try:
                p.wait(2)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
        tq.cleanup_program(folder)


if __name__ == '__main__':
    os.environ.update(TQ_PC='1', TQ_VIRTUAL='memoria')
    if len(sys.argv) > 1:
        tq.PROGRAM = sys.argv[2]
        if sys.argv[1] == 'salida':
            sys.exit(tq.keeper())
        tq.Mixer(socket.socket(fileno=int(sys.argv[1]))).run()
    else:
        with tempfile.TemporaryDirectory() as path:
            asyncio.run(test(path))
