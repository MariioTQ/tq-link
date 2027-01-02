"""Todo prendido a la vez: dos DJI, el dron, dos por USB, HDMI, recuadro, receptor de micrófono y tapar, con salida normal y con salida directa."""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from horas import HDMI, RATES, USB, USB2, Long                            # noqa: E402
from test_video import A, B, DRON                                  # noqa: E402

ALL = [A, B, DRON, USB, USB2, HDMI]


class Everything(unittest.TestCase):
    def go(self, direct, buffer=500, rates=None):
        work = Long(ALL, True, True, buffer, rates)
        r, s = work.rig, work.rig.s
        s.inset.virtual = direct
        r.run(20)

        def fine(what, air, small=None, covered=False, seconds=6):
            """Después de cada cosa: se ve la que toca, con la chica que toca, se oye el receptor y nunca se cortó la señal."""
            r.run(seconds)
            m = s.report()
            usb = next((u for u in [m.get('usb')] if u), {})
            self.assertEqual((m['aire'], m['salida'], bool(m.get('tapado')), r.closed), (air, 'va', covered, 0), what)
            self.assertTrue(usb.get('oye') or covered, what + ': ' + str(usb))
            if small:
                self.assertEqual((m['recuadro']['estado'], m['recuadro']['k']), ('va', small), what)
        fine('al empezar', A, B)
        s.order({'aire': USB})
        fine('una por USB en grande', USB)
        s.order({'aire': A, 'recuadro': {'k': USB2}})
        fine('una por USB en el recuadro', A)
        # Se desconecta la que va en el recuadro: la grande ni se entera.
        gone = r.cams[USB2]
        gone.on = False
        s.leave(gone.link)
        fine('se zafa el cable de la chica', A)
        r.cam(USB2, mbps=(rates or {}).get(USB2, 0))
        fine('vuelve', A)
        # Se desconecta la que va al aire: entra otra, y al volver regresa.
        s.order({'aire': HDMI})
        fine('HDMI en grande', HDMI)
        gone = r.cams[HDMI]
        gone.on = False
        s.leave(gone.link)
        r.run(6)
        self.assertNotIn(s.report()['aire'], (None, HDMI))
        self.assertEqual(r.closed, 0)
        r.cam(HDMI, mbps=(rates or {}).get(HDMI, 0))
        fine('vuelve HDMI', HDMI, seconds=12)
        s.order({'tapado': True})
        fine('tapado', HDMI, covered=True, seconds=3)
        self.assertTrue(s.report()['negro'])
        s.order({'aire': B})
        r.run(5)
        self.assertTrue(s.report()['negro'], 'cambiar de cámara no destapa')
        s.order({'tapado': False})
        fine('destapado', B, seconds=8)
        self.assertFalse(s.report()['negro'])
        # Truena el mezclador con todo prendido.
        r.mixers[-1].on = False
        s.inset.fail('se cerró')
        fine('truena el mezclador', B, seconds=10)
        # Un corte del hotspot se lleva las tres inalámbricas: quedan las de cable.
        for k in (A, B, DRON):
            r.cams[k].on = False
            s.leave(r.cams[k].link)
        r.run(6)
        self.assertIn(s.report()['aire'], (USB, USB2, HDMI))
        for k in (A, B, DRON):
            r.cam(k)
        fine('vuelve el hotspot', B, seconds=14)
        self.assertEqual({k: s.cameras[k].breaks for k in (USB, USB2, HDMI)}, {USB: 0, USB2: 1, HDMI: 1}, 'solo las que se desconectaron a propósito')

    def test_usual_output(self):
        self.go(None)

    def test_direct_output(self):
        self.go('memoria')

    def test_with_what_they_really_send(self):
        """Cuatro segundos de búfer y los Mbps de verdad: nada se corta solo."""
        self.go('memoria', 4000, RATES)


if __name__ == '__main__':
    unittest.main()
