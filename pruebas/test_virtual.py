"""La salida directa es opcional. Estos ensayos no requieren el chip ni GStreamer."""
import contextlib
import ctypes
import io
import json
import os
from pathlib import Path
import socket
import struct
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, Mock, patch

from test_video import A, B, tq


CLOCK = tq.ms


class Direct(unittest.TestCase):
    def setUp(self):
        tq.ms = CLOCK                  # las de video dejan puesto su reloj de mentiras

    def test_profile(self):
        for mode in ('v4l2', 'memoria'):
            profile = tq.direct_profile(mode)
            self.assertIn('socket-path=/run/tq-programa/audio ', profile)
            self.assertIn(tq.CANVAS, profile)
            self.assertIn(tq.PCM, profile)
            for name in ('v_delay', 'a_delay', 'venc_bps', 'overlay', 'mux', 'appsink'):
                self.assertEqual(profile.count('name=' + name), 1)
            self.assertNotIn('rtmp', profile)
            self.assertNotIn('/dev/video10', profile)
            self.assertEqual('/dev/video42' in profile, mode == 'v4l2')
            self.assertEqual('/run/tq-programa/video' in profile, mode == 'memoria')

    def test_local_mode_only(self):
        for invalid in ('', 'algo', '/dev/video1'):
            with patch.dict(os.environ, TQ_VIRTUAL=invalid):
                s = tq.Studio()
                s.order({'virtual': 'memoria'})
                self.assertIsNone(s.inset.virtual)
                with self.assertRaisesRegex(RuntimeError, 'perfiles distintos'):
                    tq.Mixer(None).build(dict(lienzo=[1920, 1080], latencia=65, virtual='memoria'))
        with patch.dict(os.environ, TQ_VIRTUAL='memoria'):
            with self.assertRaisesRegex(RuntimeError, 'perfiles distintos'):
                tq.Mixer(None).build(dict(lienzo=[1280, 720], latencia=65, virtual='memoria'))
            # El relevo no puede abrir el chip: ahí esas piezas no existen y no debe pedirlas
            sees = SimpleNamespace(has=lambda n: not n.startswith('mpp'), c=SimpleNamespace(CDLL=Mock(side_effect=KeyError)))
            with self.assertRaises(KeyError):           # pasó la revisión
                tq.direct_plugins(sees, 'memoria')
            with self.assertRaisesRegex(RuntimeError, 'faltan mppvideodec, mpph265enc$'):
                tq.direct_plugins(sees, 'memoria', chip=True)
            with self.assertRaisesRegex(RuntimeError, 'faltan .*shmsink.*decodificador AAC'):
                tq.direct_plugins(SimpleNamespace(has=lambda n: False), 'memoria')

    def test_adts(self):
        for config, index, channels in ((b'\x11\x90', 3, 2), (b'\x12\x08', 4, 1)):
            raw = tq.quiet(b'\xaf\0' + config)[0][2:]
            frame = tq.adts(config, raw)
            self.assertEqual((frame[:2], frame[7:]), (b'\xff\xf1', raw))
            self.assertEqual((frame[2] >> 2 & 15, frame[3] >> 6), (index, channels))
            self.assertEqual((int.from_bytes(frame[3:6], 'big') >> 5) & 8191, len(frame))
        for config, raw in ((b'', b'a'), (b'\0\0', b'a'), (tq.QUIET[2:], b''), (tq.QUIET[2:], bytes(8185))):
            self.assertIsNone(tq.adts(config, raw))

    @unittest.skipUnless(hasattr(os, 'geteuid'), 'Linux')
    def test_cleanup_only_its_own_files(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            (path/'pid').write_text('42')
            own = path/'shmpipe.   42.    1'
            own.touch()
            (path/'shmpipe.  142.    1').touch()
            (path/'shmpipe.   42.    1.old').touch()
            (path/'shmpipe.   42.    2').symlink_to(path/'pid')
            tq.cleanup_program(folder, folder)
            self.assertFalse(own.exists())
            self.assertEqual(len(list(path.iterdir())), 4)

    @patch.dict(os.environ, TQ_VIRTUAL='memoria')
    def test_confirms_only_the_delivered_camera_and_keeps_the_output(self):
        s = tq.Studio()
        i = s.inset
        s.out = tq.Local(s)
        s.air = s.cameras[A] = SimpleNamespace(key=A, width=1280)
        s.real = now = tq.ms()
        self.assertTrue(i.tick(now))  # una sola cámara, PiP apagado
        link = Mock()
        i.start(link)
        self.assertEqual(json.loads(link.send.call_args.args[-1])['lienzo'], [1920, 1080])
        i.hear(b'J', 0, b'{"listo":true,"virtual":"memoria"}')
        i.slots = {A: tq.Slot(0), B: tq.Slot(1)}
        i.slots[A].gen, i.slots[B].gen = 2, 3
        self.assertEqual(s.showing(now), (None, 'espera'))
        i.hear(b'P', now, struct.pack('!II', 1, 0))
        self.assertIsNone(s.showing(now)[0])
        i.hear(b'P', now, struct.pack('!II', 2, 0))
        self.assertEqual(s.showing(now), (A, 'va'))
        i.conf.update(on=True, k=B)
        i.fail('sin imagen secundaria')
        self.assertTrue(i.live)
        self.assertFalse(link.close.called)
        self.assertEqual(s.showing(now), (A, 'va'))
        i.beat = now - s.FREEZE
        self.assertEqual(s.showing(now), (None, 'fija'))
        i.fail('se detuvo')
        self.assertEqual(s.showing(now), (None, 'sin'))


    @patch.dict(os.environ, TQ_VIRTUAL='memoria')
    def test_never_waits_a_minute_without_a_picture(self):
        i, waits = tq.Inset(tq.Studio()), []
        quiet = patch.object(tq, 'log', lambda text: None)
        quiet.start()
        self.addCleanup(quiet.stop)
        for _ in range(4):
            i.link, i.live, i.fails = Mock(), True, len(waits)
            i.fail('se cerró')
            waits.append(i.again - tq.ms())
        self.assertLess(max(waits), 2001)
        self.assertTrue(i.plain)            # y ya sin el achicador del chip
        link = i.link = Mock()
        i.close(True)                       # a propósito: que el relevo no sostenga la última imagen
        link.send.assert_called_with(b'Z', 0, 0, b'')
        link = i.link = Mock()
        i.close()
        self.assertFalse(link.send.called)

    def speak(self, delay, seconds=120, ppm=0, late=lambda t: 0, lost=()):
        """La voz de la salida directa con un reloj de mentiras: [número de pedazo, o None si fue silencio], la clase y cuánto se separó de la imagen."""
        p = tq.Program.__new__(tq.Program)
        p.owner, p.frames = SimpleNamespace(covered=False, delay=0), tq.collections.deque(maxlen=64)
        p.last, p.missed, p.slips, p.holes = None, 2, 0, 0
        line = tq.collections.deque((n * 64 / 3 * (1 + ppm / 1e6), n) for n in range(int(seconds * 46.875)) if n not in lost)
        out, off, due = [], [], 0.0
        while due < seconds * 1000 - 500:
            p.owner.delay = delay(due)
            while line and line[0][0] + late(line[0][0]) <= due:
                at, n = line.popleft()
                p.frames.append((at, b'\x11\x90', n))
            got = p.pick(due - p.owner.delay)
            out.append(got and got[2])
            if got:
                off.append(got[0] - (due - p.owner.delay))
            due += 64 / 3
        return out, p, off

    def test_voice_has_no_holes_while_the_picture_drifts(self):
        """Una cámara de 29.97 cuadros corre la hora de la imagen 33 ms de ida y vuelta cada medio minuto. La voz no la persigue."""
        out, p, off = self.speak(lambda t: 65 + t / 1000 % 33.3, 300)
        first = next(i for i, n in enumerate(out) if n is not None)
        self.assertLess(first, 10)
        self.assertLessEqual(p.slips, 1)
        self.assertEqual(p.holes, 0)
        self.assertNotIn(None, out[first:])
        self.assertLessEqual(max(map(abs, off)), 82)

    def test_voice_follows_a_clock_that_runs_differently(self):
        for ppm in (-100, 100):
            out, p, off = self.speak(lambda t: 65, 1200, ppm)
            # 100 partes por millón en 20 minutos son 120 ms: se salta o se repite un pedazo unas pocas veces y nunca hay silencio.
            self.assertTrue(2 <= p.slips <= 6, p.slips)
            self.assertEqual((p.holes, out[10:].count(None)), (0, 0))
            self.assertLessEqual(max(map(abs, off)), 82)

    def test_voice_after_a_hole(self):
        out, p, off = self.speak(lambda t: 65, 20, lost=range(200, 260))
        gone = [i for i, n in enumerate(out) if n is None and i > 10]
        self.assertTrue(56 <= len(gone) <= 60, len(gone))
        self.assertEqual(gone, list(range(gone[0], gone[0] + len(gone))))       # un solo hueco, sin tartamudeo
        self.assertEqual((p.holes, p.slips), (1, 1))
        after = [n for n in out[gone[-1] + 1:]]
        self.assertEqual(after, list(range(after[0], after[0] + len(after))))
        self.assertLess(max(map(abs, off[-50:])), 25)                           # y regresa a tiempo con la imagen
        # Un solo pedazo que se atora un momento no deja silencio.
        out, p, off = self.speak(lambda t: 65, 20, late=lambda t: 90 if 9000 < t < 9100 else 0)
        self.assertEqual((p.holes, out[10:].count(None)), (0, 0))

    def test_voice_covered(self):
        p = tq.Program.__new__(tq.Program)
        p.owner, p.frames = SimpleNamespace(covered=True, delay=0), tq.collections.deque([(0, b'', 1), (21, b'', 2)])
        p.last, p.missed, p.slips, p.holes = (0, b'', 0), 0, 0, 0
        self.assertIsNone(p.pick(0))
        p.owner.covered = False
        self.assertIsNone(p.pick(21))        # lo que se dijo tapado no sale después
        self.assertEqual((p.slips, p.holes), (0, 0))

    def keeper(self):
        if not hasattr(os, 'memfd_create'):
            self.skipTest('este Python no trae memfd_create')
        """El relevo con un GStreamer de mentira: solo apunta qué y cuándo le mandan a BELABOX."""
        out, freed = [], []
        g = SimpleNamespace(gst_buffer_new_allocate=lambda *a: [None], gst_mini_object_unref=freed.append,
                            gst_buffer_fill=lambda b, at, data, n: b.__setitem__(0, ctypes.cast(data, ctypes.POINTER(ctypes.c_ubyte))[0]),
                            gst_buffer_copy_region=lambda b, *a: b[0])
        k = tq.Keeper(SimpleNamespace(c=ctypes, g=g, stamp=lambda b, at: (tq.ms(), b, at), buffer=lambda data: ['oscuro' if 16 <= min(data[:2073600:997]) and max(data[::997]) == 128 else 'otra cosa']), 'memoria')
        k.HOLD, k.freed, k.left = 700, freed, threading.Event()
        heard = []

        def program():
            k.program = SimpleNamespace(video=SimpleNamespace(push=out.append, trouble=lambda: None), receive=lambda at, body, fresh: heard.append(body + b'!' * fresh))
        k.open = program
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        door = socket.socket(socket.AF_UNIX)
        self.addCleanup(door.close)
        door.bind(os.path.join(folder.name, 'entrada'))
        door.listen(2)

        class Gone(BaseException):
            pass

        def leave(code):
            k.left.code = code
            k.left.set()
            raise Gone

        def run():
            with contextlib.suppress(Gone):
                k.run(door)
        quit = patch.object(tq.os, '_exit', leave)
        quit.start()
        self.addCleanup(quit.stop)

        def careful(job, *args):
            with contextlib.suppress(Gone, OSError):
                job(*args)
        k.guard = careful
        quiet = contextlib.redirect_stderr(io.StringIO())
        quiet.__enter__()
        self.addCleanup(quiet.__exit__, None, None, None)
        line = threading.Thread(target=run, daemon=True)
        line.start()

        def end():
            # Sin imágenes se despide sola. Si se le deja a medias, lo haría ya sin este _exit de mentira y cerraría todas las pruebas.
            k.covered = False
            if k.last:
                line.join(3)
        self.addCleanup(end)
        return k, folder.name, out, heard

    @staticmethod
    def wait(ready, most=2):
        until = time.monotonic() + most
        while not ready() and time.monotonic() < until:
            time.sleep(.005)

    def relay(self, folder):
        m = SimpleNamespace(gst=SimpleNamespace(c=ctypes, g=SimpleNamespace(
            gst_buffer_extract=lambda b, a, to, n: ctypes.memset(to, b, 1), gst_mini_object_unref=lambda b: None)),
            turn=threading.Condition(), submitted=tq.collections.deque(), wait=65, drift=0)
        with patch.object(tq, 'PROGRAM', folder):
            r = tq.Relay(m)
        self.addCleanup(r.sock.close)
        return r

    def test_keeper_holds_the_picture_while_the_mixer_returns(self):
        k, folder, out, heard = self.keeper()
        first = self.relay(folder)
        for n in range(1, 4):
            first.push(n)
        time.sleep(.03)
        first.receive(5, b'voz')
        first.receive(6, b'voz', True)      # el pedazo que sigue a un cambio del ajuste
        time.sleep(.05)
        self.assertEqual(([b for _, b, _ in out], heard), ([1, 2, 3], [b'voz', b'voz!']))
        first.sock.shutdown(socket.SHUT_RDWR)       # truena
        time.sleep(.45)
        held = [b for _, b, _ in out][3:]
        self.assertEqual(set(held), {3})
        self.assertTrue(6 <= len(held) <= 14, len(held))
        second = self.relay(folder)
        second.push(9)
        time.sleep(.05)
        self.assertEqual(out[-1][1], 9)
        times = [at for *_, at in out]
        self.assertEqual(times, sorted(times))
        self.assertLess(max(b - a for a, b in zip(times, times[1:])), 250e6)
        self.assertFalse(k.left.is_set())
        self.assertTrue(k.left.wait(2))             # nadie más llega: suelta la señal
        self.assertEqual((k.left.code, len(k.freed)), (0, 3))

    def test_keeper_covers_even_without_a_mixer(self):
        """Tapado no sale nada más que la tapa, aunque truene el mezclador, y no se suelta la señal aunque no regrese."""
        k, folder, out, _ = self.keeper()
        first = self.relay(folder)
        first.push(1)
        time.sleep(.05)
        first.cover(True)
        time.sleep(.02)
        since = len(out)
        first.push(2)
        self.wait(lambda: k.shaded)
        self.assertTrue(k.shaded)
        first.sock.shutdown(socket.SHUT_RDWR)
        time.sleep(1.2)                             # más de lo que aguanta sin tapar (0.7 s en esta prueba)
        self.assertFalse(k.left.is_set())
        second = self.relay(folder)
        second.cover(True)
        second.push(3)
        time.sleep(.05)
        self.assertEqual({b for _, b, _ in out[since:]}, {'oscuro'})
        since = len(out)
        second.cover(False)
        time.sleep(.2)                              # mientras no llega la nueva sigue la tapa
        self.assertEqual({b for _, b, _ in out[since:]}, {'oscuro'})
        second.push(4)
        self.wait(lambda: out[-1][1] == 4 and not k.shaded)
        self.assertEqual((out[-1][1], k.shaded), (4, False))
        self.assertEqual({b for _, b, _ in out[since:]}, {'oscuro', 4})       # nunca una que ya estaba guardada: ni la 1 ni la 3
        self.assertTrue(k.left.wait(2))                          # destapado y sin mezclador: otra vez suelta la señal

    def test_the_mixer_starts_covered(self):
        s = SimpleNamespace(air=None, hidden=object())
        i, link = tq.Inset(s), MagicMock()
        i.virtual = 'memoria'
        i.start(link)
        self.assertIs(json.loads(link.send.call_args.args[-1])['tapado'], True)
        s.hidden = None
        i.cover()
        link.send.assert_called_with(b'T', 0, 0, b'')

    def test_keeper_leaves_at_once_when_it_is_on_purpose(self):
        k, folder, out, _ = self.keeper()
        r = self.relay(folder)
        r.push(1)
        r.finish()
        self.assertTrue(k.left.wait(1))
        self.assertEqual(k.left.code, 0)

    def test_keeper_ignores_whoever_does_not_bring_its_memory(self):
        k, folder, out, _ = self.keeper()
        for piece in (b'x' * tq.PIECE.size, b'\xff\xff\xff\xff'):
            with socket.socket(socket.AF_UNIX) as s:
                s.connect(os.path.join(folder, 'entrada'))
                s.sendall(piece)
                s.shutdown(socket.SHUT_WR)
                self.assertEqual(s.recv(1), b'')
        r = self.relay(folder)
        r.push(7)
        time.sleep(.05)
        self.assertEqual([b for _, b, _ in out][:1], [7])


if __name__ == '__main__':
    unittest.main()
