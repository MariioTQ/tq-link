"""La salida directa es opcional. Estos ensayos no requieren el chip ni GStreamer."""
import json
import os
from pathlib import Path
import struct
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from test_video import A, B, tq


class Direct(unittest.TestCase):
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


if __name__ == '__main__':
    unittest.main()
