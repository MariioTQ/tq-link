"""Pruebas de que la Belabox vuelve sola: cortes de luz a media escritura, ajustes dañados y piezas que tardan."""
import contextlib
import importlib.util
import json
import os
import sys
import tempfile
import unittest
import unittest.mock

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location('tq_link_recupera', os.path.join(HERE, '..', 'tq-link.py'))
tq = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tq)
T = 'k7m2p'
CAMS = {'token': T, 'registrada': True, 'aire': T + '-daaaaaa', 'voz': 'usb', 'ajuste': 420, 'labios': {T + '-daaaaaa': 90},
        'recuadro': {'on': True, 'k': T + '-dbbbbbb', 'tam': 40, 'esq': 'bi'},
        'lista': {T + '-daaaaaa': {'n': 'Nano', 't': 'dji', 'on': True, 'b': 900, 'a': True, 'de': 'aa'},
                  T + '-dbbbbbb': {'n': 'Action', 't': 'dji', 'on': False, 'b': 0, 'a': False, 'de': 'aa'}}}
DAMAGED = (b'', b'\0' * 400, b'{"token": "k7m2p", "lis', b'[]', b'null', b'7', b'{}', b'\xff\xfe\x00raro', b'[' * 100000)


class Settings(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        quiet = contextlib.redirect_stderr(open(os.devnull, 'w'))
        quiet.__enter__()
        self.addCleanup(quiet.__exit__, None, None, None)
        self.addCleanup(quiet._new_target.close)

    def at(self, name):
        return os.path.join(self.dir.name, name)

    def put(self, name, data):
        with open(self.at(name), 'wb') as f:
            f.write(data if isinstance(data, bytes) else json.dumps(data).encode())

    def read(self, name):
        with open(self.at(name), encoding='utf-8') as f:
            return json.load(f)

    def test_damaged_cameras_come_back_from_their_copy(self):
        for bad in DAMAGED:
            with self.subTest(bad=bad[:30]):
                for name in os.listdir(self.dir.name):
                    os.remove(self.at(name))
                self.put('camaras.json', CAMS)
                before = tq.Video(self.dir.name).setup()
                self.assertEqual(before['token'], T)
                self.put('camaras.json', bad)
                self.assertEqual(tq.Video(self.dir.name).setup(), before)         # nada se perdió
                self.assertEqual(self.read('camaras.json')['token'], T)           # y el original quedó arreglado
                with open(self.at('camaras.json.malo'), 'rb') as f:
                    self.assertEqual(f.read(), bad)                                # el dañado se aparta, no se borra

    def test_with_both_damaged_it_still_opens(self):
        for bad in DAMAGED:
            with self.subTest(bad=bad[:30]):
                self.put('camaras.json', bad)
                self.put('camaras.json.bak', bad)
                v = tq.Video(self.dir.name)
                self.assertRegex(v.setup()['token'], '^[a-z2-9]{5}$')
                self.assertEqual(tq.Video(self.dir.name).setup()['token'], v.setup()['token'])    # la llave nueva se queda

    def test_one_odd_value_does_not_take_the_rest(self):
        odd = {**CAMS, 'ajuste': 'mucho', 'labios': [1], 'recuadro': {'on': 'x', 'k': 9, 'tam': 'grande', 'esq': 'bi'}, 'aire': 5,
               'lista': {**CAMS['lista'], T + '-dcccccc': 'rota', T + '-ddddddd': {'n': 'sin tipo'}, T + '-deeeeee': {'t': 'dji', 'b': 'x'}}}
        self.put('camaras.json', odd)
        s = tq.Video(self.dir.name).setup()
        self.assertEqual(set(s['tipos']), {T + '-daaaaaa', T + '-dbbbbbb', T + '-deeeeee'})
        self.assertEqual((s['buferes'][T + '-daaaaaa'], s['buferes'][T + '-deeeeee'], s['apagadas']), (900, 0, [T + '-dbbbbbb']))
        self.assertEqual((s['ajuste'], s['labios'], s['aire']), (tq.Ear.START, {}, None))
        self.assertEqual(s['recuadro'], {**tq.Inset.START, 'esq': 'bi'})
        # El proceso de video tampoco truena con eso.
        studio = tq.Studio()
        studio.order(s)
        json.dumps(studio.report())

    def test_settings_from_the_previous_version_stay_the_same(self):
        """Lo que ya tenía guardado la 1.13.0 se lee igual y de una vez queda con su copia."""
        self.put('camaras.json', CAMS)
        v = tq.Video(self.dir.name)
        self.assertEqual(v.saved, CAMS)
        self.assertEqual(self.read('camaras.json'), CAMS)
        self.assertEqual(self.read('camaras.json.bak'), CAMS)
        self.put('telefonos.json', {'aa': {'nombre': 'POCO', 'clave': 'ab' * 32}})
        self.assertEqual(tq.Book(self.dir.name).phones, {'aa': {'nombre': 'POCO', 'clave': 'ab' * 32}})
        self.assertEqual(self.read('telefonos.json.bak'), {'aa': {'nombre': 'POCO', 'clave': 'ab' * 32}})

    def test_damaged_phones_do_not_stop_the_service(self):
        for bad in DAMAGED:
            with self.subTest(bad=bad[:30]):
                for name in os.listdir(self.dir.name):
                    os.remove(self.at(name))
                book = tq.Book(self.dir.name)
                book.add('aa', 'POCO', 'ab' * 32)
                saved = dict(book.phones)
                self.put('telefonos.json', bad)
                again = tq.Book(self.dir.name)
                # Un archivo vacío pero sano ({}) quiere decir que no hay teléfonos: eso no es un daño.
                self.assertEqual(again.phones, {} if bad == b'{}' else saved)
                again.add('bb', 'Otro', 'cd' * 32)
                self.assertIn('bb', tq.Book(self.dir.name).phones)
        self.put('telefonos.json', {'aa': {'nombre': 'POCO', 'clave': 'ab' * 32}, 'bb': None, 'cc': {'nombre': 'x'}})
        self.assertEqual(list(tq.Book(self.dir.name).phones), ['aa'])

    def test_a_full_card_keeps_going(self):
        v = tq.Video(self.dir.name)
        with unittest.mock.patch.object(tq.os, 'replace', side_effect=OSError(28, 'sin espacio')):
            v.ask('aa', {'respaldo': False})
        self.assertFalse(v.setup()['respaldo'])

    def test_a_forgotten_phone_is_also_gone_from_the_copy(self):
        book = tq.Book(self.dir.name)
        book.add('aa', 'POCO', 'ab' * 32)
        book.forget('aa')
        self.assertEqual(self.read('telefonos.json.bak'), {})


if __name__ == '__main__':
    unittest.main()
