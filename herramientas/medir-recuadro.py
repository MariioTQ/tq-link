#!/usr/bin/env python3
"""¿Aguanta esta BELABOX dos imágenes a la vez, una grande y otra en un recuadro?

Solo mide. No instala, no cambia permisos, no toca BELABOX ni TQ Link, y borra sus videos de prueba al terminar.
    sudo python3 medir-recuadro.py          cerca de un minuto, fuera del directo
Usa la misma biblioteca de video que BELABOX (GStreamer) sin gst-launch ni gst-inspect, que en la Box no vienen.
"""
import ctypes as c
import glob
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

PC = os.environ.get('TQ_PC')     # para ensayar este archivo en una PC sin piezas de Rockchip: ahí sus números no dicen nada
DECO = 'avdec_h264' if PC else 'mppvideodec'
H265 = 'videoconvert ! x265enc speed-preset=ultrafast' if PC else 'mpph265enc zero-copy-pkt=0 qp-max=51 gop=60'
CUADROS = 300 if PC else 750      # 25 s de video: basta para saber si alcanza. El calor de un directo largo se mide aparte
PIEZAS = [DECO, H265.split(' ! ')[-1].split()[0], 'compositor', 'rtmpsrc', 'flvdemux', 'flvmux', 'h264parse', 'h265parse', 'videotestsrc', 'videorate', 'textoverlay']


class Gst:
    """Lo mínimo de GStreamer, llamado directo a su biblioteca."""
    def __init__(self):
        P, S = c.c_void_p, c.c_char_p
        self.g, self.o = c.CDLL('libgstreamer-1.0.so.0'), c.CDLL('libgobject-2.0.so.0')
        for name, back, *args in (
                ('gst_init', None, P, P), ('gst_version_string', S), ('gst_element_factory_find', P, S), ('gst_element_factory_make', P, S, S),
                ('gst_parse_launch', P, S, P), ('gst_element_set_state', c.c_int, P, c.c_int), ('gst_element_get_bus', P, P),
                ('gst_bus_timed_pop_filtered', P, P, c.c_uint64, c.c_int), ('gst_message_get_structure', P, P),
                ('gst_message_parse_error', None, P, P, P)):
            f = getattr(self.g, name)
            f.restype, f.argtypes = back, args
        self.o.g_object_class_find_property.restype, self.o.g_object_class_find_property.argtypes = P, (P, S)
        self.g.gst_init(None, None)

    def hay(self, name):
        return bool(self.g.gst_element_factory_find(name.encode()))

    def perilla(self, element, name):
        e = self.g.gst_element_factory_make(element.encode(), None)
        return bool(e and self.o.g_object_class_find_property(c.cast(e, c.POINTER(c.c_void_p))[0], name.encode()))

    def correr(self, text, limit):
        """Segundos que tardó en procesar todo. Si algo falla, lanza el motivo."""
        class Error(c.Structure):
            _fields_ = [('domain', c.c_uint32), ('code', c.c_int), ('text', c.c_char_p)]
        e = c.POINTER(Error)()
        p = self.g.gst_parse_launch(text.encode(), c.byref(e))
        if e or not p:
            raise RuntimeError(e.contents.text.decode() if e else 'no se pudo armar')
        began = time.monotonic()
        self.g.gst_element_set_state(p, 4)
        m = self.g.gst_bus_timed_pop_filtered(self.g.gst_element_get_bus(p), int(limit * 1e9), 1 | 2)   # terminó o error
        took = time.monotonic() - began
        if not m:
            raise RuntimeError('se quedó atorado')
        if self.g.gst_message_get_structure(m):
            self.g.gst_message_parse_error(m, c.byref(e), None)
            raise RuntimeError(e.contents.text.decode() if e else 'error')
        self.g.gst_element_set_state(p, 1)
        return took


def hijo(what, *args):
    """Cada medida va en su propio proceso: si una pieza de video se cae, no se lleva a las demás."""
    if what == 'piezas':
        g = Gst()
        print(json.dumps({'version': g.g.gst_version_string().decode(), 'hay': {x: g.hay(x) for x in PIEZAS + ['mpph264enc', 'x264enc', 'openh264enc', 'rgaconvert', 'appsrc']},
                          'ocultar': g.perilla('compositor', 'ignore-inactive-pads'), 'achicar': g.perilla(DECO, 'width')}))
    else:
        try:
            print(json.dumps({'s': Gst().correr(args[0], float(args[1]))}))
        except RuntimeError as e:
            print(json.dumps({'error': str(e)[:150]}))
    sys.stdout.flush()
    os._exit(0)                  # sin esperar a que cada pieza se despida


def pedir(env, *args, limit=100):
    try:
        r = subprocess.run([sys.executable, '-I', '-B', os.path.abspath(__file__), 'hijo', *map(str, args)], env=env, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=limit + 20)
        return json.loads(r.stdout.decode().strip().splitlines()[-1])
    except (subprocess.TimeoutExpired, IndexError, ValueError):
        return {'error': 'se cayó'}


def lee(path, default=''):
    try:
        with open(path, 'rb') as f:
            return f.read().decode('utf-8', 'replace').strip('\0\n ')
    except OSError:
        return default


def calor():
    t = [int(x) for x in map(lee, glob.glob('/sys/class/thermal/thermal_zone*/temp')) if x.lstrip('-').isdigit()]
    return max(t) // 1000 if t else 0


def cpu():
    n = [int(x) for x in lee('/proc/stat', 'cpu 0 0 0 0 0').splitlines()[0].split()[1:]]
    return sum(n), n[3] + (n[4] if len(n) > 4 else 0)


def main():
    if os.geteuid():
        sys.exit('Falta sudo. Usa: sudo python3 ' + os.path.basename(__file__))
    if subprocess.run(['pgrep', '-x', 'belacoder'], stdout=subprocess.DEVNULL).returncode == 0:
        sys.exit('Estás transmitiendo. Detén el directo y vuelve a correrlo.')
    folder = tempfile.mkdtemp(prefix='recuadro-')
    if shutil.disk_usage(folder).free < 300 << 20:
        os.rmdir(folder)
        sys.exit('Hay menos de 300 MB libres. Así no se puede medir.')
    # Un registro propio: el de siempre pudo guardar «no hay» de una vez que se buscó sin permiso.
    env = {**os.environ, 'GST_REGISTRY': os.path.join(folder, 'registro'), 'GST_DEBUG': '0'}
    try:
        medir(folder, env)
    finally:
        shutil.rmtree(folder, ignore_errors=True)


def medir(folder, env):
    print('RECUADRO v1 · mide, no cambia nada')
    print(lee('/proc/device-tree/model', 'Equipo desconocido'))
    x = pedir(env, 'piezas')
    if 'error' in x:
        sys.exit('RESULTADO: no pude abrir GStreamer (%s).' % x['error'])
    hay = x['hay']
    print(x['version'], '· memoria libre %d MB' % (int(lee('/proc/meminfo').split('MemAvailable:')[1].split()[0]) // 1024))
    print('Piezas que faltan:', ', '.join(k for k in PIEZAS if not hay[k]) or 'ninguna')
    print('Ocultar recuadro: %s · achicar con RGA: %s · /dev/rga: %s' % tuple('sí' if v else 'no' for v in (x['ocultar'], x['achicar'], os.path.exists('/dev/rga'))))
    box = lee('/opt/belaUI/setup.json')
    if box:
        s = json.loads(box)
        where = s['belacoder_path'].rstrip('/') + '/pipeline' if s.get('belacoder_path') else '/usr/share/belacoder/pipelines'
        print('Perfiles: %s (%s, %d) · propios: %s' % (where, s.get('hw'), len(glob.glob('%s/%s/*' % (where, s.get('hw')))), 'sí' if os.path.isdir(where + '/custom') else 'no'))
    maker = next((v for k, v in (('mpph264enc', 'mpph264enc'), ('x264enc', 'x264enc speed-preset=ultrafast'), ('openh264enc', 'openh264enc')) if hay[k]), None)
    if not maker or not all(hay[k] for k in PIEZAS if k not in ('rtmpsrc', 'textoverlay')):
        sys.exit('RESULTADO: falta una pieza para medir.')

    print('Haciendo dos videos de prueba…', flush=True)
    for name, w, h, look in (('a', 1920, 1080, 'ball'), ('b', 1280, 720, 'smpte')):
        r = pedir(env, 'correr', 'videotestsrc num-buffers=%d pattern=%s ! video/x-raw,format=%s,width=%d,height=%d,framerate=30/1 ! %s ! h264parse ! flvmux ! filesink location=%s/%s.flv'
                  % (CUADROS, look, 'I420' if maker[0] in 'ox' else 'NV12', w, h, maker, folder, name), 100)
        if 'error' in r:
            sys.exit('RESULTADO: no pude hacer los videos de prueba (%s).' % r['error'])

    def entra(name, extra=''):
        return 'filesrc location=%s/%s.flv ! flvdemux ! h264parse ! %s%s ! queue max-size-buffers=3 max-size-bytes=0 max-size-time=0' % (folder, name, DECO, extra)

    def mezcla(sync, extra=''):
        return ('compositor name=m background=black sink_1::xpos=1248 sink_1::ypos=48 sink_1::width=640 sink_1::height=360 ! '
                'video/x-raw,format=NV12,width=1920,height=1080,framerate=30/1 ! queue max-size-buffers=3 max-size-bytes=0 max-size-time=0 ! '
                '%s ! h265parse ! fakesink sync=%s %s ! m.sink_0 %s ! m.sink_1' % (H265, sync, entra('a'), entra('b', extra)))

    def prueba(title, text):
        r = pedir(env, 'correr', text, 100)
        speed = 0 if 'error' in r else int(CUADROS / r['s'])
        print('%s: %s' % (title, r['error'] if 'error' in r else '%d cuadros por segundo' % speed), flush=True)
        return speed

    print('Midiendo. Temperatura: %d °C' % calor(), flush=True)
    prueba('1 Como ahora', '%s ! %s ! h265parse ! fakesink sync=false' % (entra('a'), H265))
    prueba('2 Abrir dos cámaras', '%s ! fakesink sync=false %s ! fakesink sync=false' % (entra('a'), entra('b')))
    plain = prueba('3 Con recuadro', mezcla('false'))
    small = ' width=640 height=360'
    rga = prueba('4 Con recuadro y RGA', mezcla('false', small)) if x['achicar'] and not PC else 0
    best = max(plain, rga)
    if not best:
        sys.exit('RESULTADO: no pudo mezclar.')
    before = cpu()
    r = pedir(env, 'correr', mezcla('true', small if rga > plain else ''), CUADROS // 30 + 40)
    after = cpu()
    busy = 100 - 100 * (after[1] - before[1]) / max(after[0] - before[0], 1)
    late = 0 if 'error' in r else r['s'] - CUADROS / 30
    print('5 A velocidad real, %d s: %s · procesador %d %%' % (CUADROS // 30, r.get('error') or ('parejo' if late < 2 else '%.0f s de retraso' % late), busy))
    print('Temperatura al terminar: %d °C' % calor())
    good = 'error' not in r and late < 2
    print('RESULTADO:', 'alcanza bien.' if best >= 60 and good else 'alcanza justo.' if best >= 38 and good else 'así no alcanza.')


if __name__ == '__main__':
    if sys.argv[1:2] == ['hijo']:
        hijo(*sys.argv[2:])
    main()
