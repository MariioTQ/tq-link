"""Corre install.sh en una carpeta de ensayo, con systemctl y compañía simulados. TQ_SH indica dónde está sh."""
import ast
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
SH = os.environ.get('TQ_SH') or shutil.which('sh')


def read(*path):
    with open(os.path.join(*path), 'rb') as f:
        return f.read()


@unittest.skipUnless(SH, 'necesita sh')
class Installer(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir)
        self.root = self.dir.replace('\\', '/')
        for d in ('bin', 'usr/bin', 'usr/sbin', 'usr/local/bin', 'etc/systemd/system', 'etc/avahi/services', 'var/lib/private/tq-link'):
            os.makedirs(os.path.join(self.dir, d))
        self.stub('systemctl', 'echo "$*" >> "%s/log"\n[ "$1" != is-active ] || exit ${ACTIVE:-0}\n'
                  'if [ "$*" = "restart tq-salida.service" ] && [ -z "$KEEPER" ]; then rm -f "%s/entrada"; "%s" -c "import socket, sys; '
                  'socket.socket(socket.AF_UNIX).bind(sys.argv[1])" "%s/entrada"; fi' % (self.root, self.root, sys.executable, self.root))
        self.stub('id', 'echo ${WHO:-0}')
        self.stub('sleep', ':')
        self.stub('pgrep', 'exit ${STREAM:-1}')
        self.stub('journalctl', 'echo motivo')
        self.stub('python3', 'case "$*" in *create_connection*) exit ${ENTRY:-0};; '
                  '*" perfil "*) echo "shmsrc socket-path=/run/tq-programa/audio is-live=true"; exit ${PROFILE:-0};; '
                  'esac\nexec "%s" "$@"' % sys.executable.replace('\\', '/'))
        if not shutil.which('install', path=os.path.dirname(SH)):   # el sh de Git para Windows no lo trae
            self.stub('install', 'while [ $# -gt 2 ]; do shift; done\ncp "$1" "$2"')
        for x in ('usr/bin/ip', 'usr/sbin/avahi-daemon'):
            self.stub('../' + x, ':')
        script = read(ROOT, 'install.sh').decode()
        # Solo se cambian las rutas del instalador, no las del programa que lleva dentro.
        head, rest = script.split("cat > \"$tmp/bin\"", 1)
        end = rest.index('\npython3 -I -B "$tmp/bin"')
        move = lambda s: re.sub(r'(?<![\w$}/"])/(usr|etc|var)/', self.root + r'/\1/', s)
        tail = rest[end:].replace('$("$bin" --version)', '$(python3 -I -B "$bin" --version)')
        tail = tail.replace('/run/tq-programa/entrada', self.root + '/entrada')
        if os.name == 'nt':   # aquí no existe fcntl
            tail = tail.replace('python3 -I -B "$tmp/bin" --version > /dev/null', ':').replace('$(python3 -I -B "$bin" --version)', 'listo')
        with open(os.path.join(self.dir, 'install.sh'), 'w', encoding='utf-8', newline='\n') as f:
            f.write(move(head) + 'cat > "$tmp/bin"' + rest[:end] + tail)

    def stub(self, name, body):
        path = os.path.join(self.dir, 'bin', name)
        with open(path, 'w', newline='\n') as f:
            f.write('#!/bin/sh\n%s\n' % body)
        os.chmod(path, 0o755)

    def sh(self, *args, **env):
        # Por la entrada estándar, igual que con «wget … | sudo sh».
        env = {**os.environ, 'PATH': os.pathsep.join([os.path.join(self.dir, 'bin'), os.path.dirname(SH), os.environ['PATH']]), **env}
        r = subprocess.run([SH, '-s', '--', *args], input=read(self.dir, 'install.sh'), env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        return r.returncode, r.stdout.decode('utf-8', 'replace')

    def files(self):
        return [os.path.join(self.dir, *p.split('/')) for p in
                ('usr/local/bin/tq-link', 'etc/systemd/system/tq-link.service', 'etc/avahi/services/tq-link.service',
                 'etc/systemd/system/tq-recuadro.service', 'etc/systemd/system/tq-recuadro.socket')]

    def test_install_update_remove(self):
        for _ in range(2):
            code, out = self.sh()
            self.assertEqual(code, 0, out)
            self.assertIn('listo', out)
            self.assertIn('Ya recibe varias', out)
            for f, name in zip(self.files(), ('tq-link.py', 'tq-link.service', 'tq-link.avahi', 'tq-recuadro.service', 'tq-recuadro.socket')):
                self.assertEqual(read(f), read(ROOT, name).replace(b'\r\n', b'\n'))
        self.assertTrue(os.path.exists(os.path.join(self.dir, 'var/lib/private/tq-link')))   # actualizar no olvida teléfonos
        self.assertIn(b'enable tq-link\nstop tq-recuadro.service\nenable tq-recuadro.socket\nrestart tq-recuadro.socket\nrestart tq-link\n', read(self.dir, 'log'))
        code, out = self.sh('quitar')
        self.assertEqual(code, 0, out)
        self.assertFalse(any(map(os.path.exists, self.files())))
        self.assertFalse(os.path.exists(os.path.join(self.dir, 'var/lib/private/tq-link')))

    def test_wired_cameras_come_and_go(self):
        units = [os.path.join(self.dir, 'etc/systemd/system', x) for x in ('tq-cable@.service', 'tq-cable.socket')]
        saved = os.path.join(self.dir, 'usr/local/lib/tq-link')
        self.assertEqual(self.sh()[0], 0)
        for f, name in zip(units, ('tq-cable@.service', 'tq-cable.socket')):
            self.assertEqual(read(f), read(ROOT, name).replace(b'\r\n', b'\n'))
        self.assertIn(b'restart tq-cable.socket\n', read(self.dir, 'log'))
        # La que tenías antes no las conocía: al regresar se quitan, y al volver a instalar vuelven.
        for f in units:
            os.remove(f)
        with open(self.files()[0], 'ab') as dest:
            dest.write(b'# anterior\n')
        self.assertEqual(self.sh()[0], 0)
        self.assertTrue(all(map(os.path.exists, units)))
        self.assertFalse(os.path.exists(os.path.join(saved, 'plug')))
        code, out = self.sh('regresar')
        self.assertEqual(code, 0, out)
        self.assertTrue(read(self.files()[0]).endswith(b'# anterior\n'))
        self.assertFalse(any(map(os.path.exists, units)))
        code, out = self.sh('regresar')                 # y de regreso a la que sí las tiene
        self.assertEqual(self.sh()[0], 0)
        self.assertTrue(all(map(os.path.exists, units)))
        self.assertEqual(self.sh('quitar')[0], 0)
        self.assertFalse(any(map(os.path.exists, units)))

    def test_the_button_comes_and_goes(self):
        units = [os.path.join(self.dir, 'etc/systemd/system', x) for x in ('tq-actualizar@.service', 'tq-actualizar.socket')]
        saved = os.path.join(self.dir, 'usr/local/lib/tq-link')
        file = os.path.join(self.dir, 'install.sh')

        def real(*args):        # con el archivo guardado, como se instala por SSH
            env = {**os.environ, 'PATH': os.pathsep.join([os.path.join(self.dir, 'bin'), os.path.dirname(SH), os.environ['PATH']])}
            r = subprocess.run([SH, file, *args], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            self.assertEqual(r.returncode, 0, r.stdout.decode('utf-8', 'replace'))
            return r.stdout.decode('utf-8', 'replace')
        self.assertEqual(self.sh()[0], 0)               # por la entrada estándar no hay archivo que guardar, y no pasa nada
        self.assertFalse(os.path.exists(os.path.join(saved, 'instalador')))
        self.assertNotIn('OJO', real())
        self.assertEqual(read(saved, 'instalador'), read(file))
        for f, name in zip(units, ('tq-actualizar@.service', 'tq-actualizar.socket')):
            self.assertEqual(read(f), read(ROOT, name).replace(b'\r\n', b'\n'))
        self.assertIn(b'enable tq-actualizar.socket\nrestart tq-actualizar.socket\n', read(self.dir, 'log'))
        # La que tenías antes no traía el botón: al regresar se quita, y al volver a instalar vuelve.
        for f in units:
            os.remove(f)
        with open(self.files()[0], 'ab') as dest:
            dest.write(b'# anterior\n')
        real()
        self.assertTrue(all(map(os.path.exists, units)))
        self.assertFalse(os.path.exists(os.path.join(saved, 'bell')))
        real('regresar')
        self.assertTrue(read(self.files()[0]).endswith(b'# anterior\n'))
        self.assertFalse(any(map(os.path.exists, units)))
        self.assertTrue(read(self.dir, 'log').endswith(b'restart tq-link\nis-active --quiet tq-link\nshow -p MainPID --value tq-link\n'), read(self.dir, 'log')[-200:])
        self.assertIn(b'disable --now tq-actualizar.socket\n', read(self.dir, 'log'))
        # Entre dos que sí lo traen, regresar lo conserva.
        real()
        with open(self.files()[0], 'ab') as dest:
            dest.write(b'# otra\n')
        real()
        self.assertTrue(os.path.exists(os.path.join(saved, 'bell')))
        real('regresar')
        self.assertTrue(read(self.files()[0]).endswith(b'# otra\n'))
        self.assertTrue(all(map(os.path.exists, units)))
        real('quitar')
        self.assertFalse(any(map(os.path.exists, units)) or os.path.exists(saved))

    def test_virtual_preflight_and_restore(self):
        main = self.files()[1] + '.d/70-tq-virtual.conf'
        mix = self.files()[3] + '.d/70-tq-virtual.conf'
        profile = os.path.join(self.dir, 'usr/share/belacoder/pipelines/custom/TQ Link directo 1080p30')
        keeper = os.path.join(os.path.dirname(self.files()[3]), 'tq-salida.service')
        for option in (dict(PROFILE='1'), dict(STREAM='0')):
            self.assertNotEqual(self.sh('virtual', **option)[0], 0)
            self.assertFalse(any(map(os.path.exists, [main, mix, keeper, profile] + self.files())))
        code, out = self.sh('virtual', KEEPER='1')      # el relevo no abre: decirlo, no dar por buena la salida
        self.assertNotEqual(code, 0)
        self.assertIn('Falló la salida directa', out)
        self.assertIn('está listo', out)                # y TQ Link sigue prendido, con la salida de siempre
        self.assertIn('h265_rtmp_localhost_publish_live_30fps', out)
        self.assertIn(b'restart tq-link\n', read(self.dir, 'log'))
        self.assertFalse(any(map(os.path.exists, (main, mix, keeper, profile))))
        self.assertEqual(self.sh('normal')[0], 0)
        self.assertFalse(any(map(os.path.exists, (main, mix, keeper, profile))))
        for mode in ('virtual', 'v4l2'):
            code, out = self.sh(mode)
            self.assertEqual(code, 0, out)
            self.assertIn('TQ Link directo', out)
            self.assertIn(b'TQ_VIRTUAL=' + (b'memoria' if mode == 'virtual' else b'v4l2'), read(main))
            self.assertEqual(read(main), read(mix))
            self.assertNotIn(b'DeviceAllow', read(main))
            self.assertIn(b'\nEnvironment=TQ_VIRTUAL=' + (b'memoria' if mode == 'virtual' else b'v4l2') + b'\n', read(keeper))
            self.assertEqual(b'\nDeviceAllow=/dev/video42 rw\n' in read(keeper), mode == 'v4l2')
            self.assertIn(b'limpiar-virtual', read(keeper))
            self.assertIn(b'RuntimeDirectoryMode=0700', read(keeper))
            self.assertTrue(os.path.isfile(profile))
            before = [read(x) for x in (main, mix, keeper, profile)]
            code, out = self.sh()           # el botón de la app no lleva opciones: actualizar conserva la salida elegida
            self.assertEqual(code, 0, out)
            self.assertIn('Se conserva la salida directa', out)
            self.assertEqual(before, [read(x) for x in (main, mix, keeper, profile)])
        with open(mix, 'w') as dest:
            dest.write('[Service]\n')
        self.assertNotEqual(self.sh()[0], 0)
        os.remove(mix)
        self.assertEqual(self.sh('normal')[0], 0)
        self.assertFalse(any(map(os.path.exists, (main, mix, keeper, profile))))
        self.assertEqual(self.sh('virtual')[0], 0)
        self.assertEqual(self.sh('quitar')[0], 0)
        self.assertFalse(any(map(os.path.exists, (main, mix, keeper, profile))))

    def test_leaves_other_profiles_alone(self):
        profiles = os.path.join(self.dir, 'usr/share/belacoder/pipelines/custom')
        os.makedirs(profiles)
        profile = os.path.join(profiles, 'TQ Link directo 1080p30')
        with open(profile, 'wb') as dest:
            dest.write(b'ajeno')
        self.assertNotEqual(self.sh('virtual')[0], 0)
        self.assertEqual(self.sh('normal')[0], 0)
        self.assertEqual(self.sh('quitar')[0], 0)
        self.assertEqual(read(profile), b'ajeno')

    def test_says_if_the_cameras_have_no_way_in(self):
        code, out = self.sh(ENTRY='1')
        self.assertNotEqual(code, 0, out)
        self.assertNotIn("está listo", out)
        self.assertIn('OJO', out)
        self.assertIn('motivo', out)
        self.assertNotIn('Ya recibe varias', out)

    def test_does_not_downgrade(self):
        bin = self.files()[0]
        newer = b"VERSION = '9.0.0'\n"
        with open(bin, 'wb') as f:
            f.write(newer)
        code, out = self.sh()
        self.assertNotEqual(code, 0)
        self.assertIn('más reciente', out)
        self.assertEqual(read(bin), newer)

    def test_goes_back_to_the_previous_one(self):
        names = 'bin', 'unit', 'mdns', 'inset', 'door'
        code, out = self.sh('regresar')
        self.assertEqual((code, any(map(os.path.exists, self.files()))), (1, False))
        self.assertIn('No hay una versión anterior', out)
        self.assertEqual(self.sh()[0], 0)
        new = [read(f) for f in self.files()]
        old = [b"VERSION = '1.0.0'\nprint(1)\n", *(b'# de antes: %s\n' % n.encode() for n in names[1:])]
        for f, body in zip(self.files(), old):
            with open(f, 'wb') as g:
                g.write(body)
        for _ in range(2):              # instalar dos veces la misma no pierde la anterior
            self.assertEqual(self.sh()[0], 0)
            self.assertEqual([read(f) for f in self.files()], new)
        code, out = self.sh(ACTIVE='3')
        self.assertEqual(code, 1)
        self.assertIn('regresar', out)
        ajustes = os.path.join(self.dir, 'var/lib/private/tq-link/camaras.json')
        with open(ajustes, 'w') as g:
            g.write('mis ajustes')
        code, out = self.sh('regresar')
        self.assertEqual(code, 0, out)
        self.assertEqual([read(f) for f in self.files()], old)
        self.assertEqual(read(ajustes), b'mis ajustes')
        self.assertEqual(self.sh()[0], 0)           # y otra vez para adelante
        self.assertEqual([read(f) for f in self.files()], new)
        self.assertEqual(self.sh('quitar')[0], 0)
        self.assertFalse(os.path.exists(os.path.join(self.dir, 'usr/local/lib/tq-link')))

    def previous(self):
        """Deja puesta una versión anterior completa. Regresa lo que trae cada archivo."""
        self.assertEqual(self.sh()[0], 0)
        new = [read(f) for f in self.files()]
        old = [b"VERSION = '1.0.0'\nprint(1)\n", *(b'# de antes: %d\n' % n for n in range(4))]
        for f, body in zip(self.files(), old):
            with open(f, 'wb') as g:
                g.write(body)
        shutil.rmtree(os.path.join(self.dir, 'usr/local/lib/tq-link'), ignore_errors=True)
        return old, new

    def test_a_version_that_does_not_open_is_undone(self):
        """La nueva no abre: queda sola la que tenías, con tus ajustes."""
        old, new = self.previous()
        ajustes = os.path.join(self.dir, 'var/lib/private/tq-link/camaras.json')
        with open(ajustes, 'w') as g:
            g.write('mis ajustes')
        self.stub('systemctl', 'echo "$*" >> "%s/log"\n[ "$1" != is-active ] || head -n 1 "%s" | grep -q VERSION' % (self.root, self.files()[0]))
        code, out = self.sh()
        self.assertEqual(code, 1, out)
        self.assertIn('que ya tenías, con tus mismos ajustes', out)
        self.assertEqual([read(f) for f in self.files()], old)
        self.assertEqual(read(ajustes), b'mis ajustes')
        self.assertTrue(read(self.dir, 'log').endswith(b'restart tq-link\nis-active --quiet tq-link\n'))
        # Tampoco sirve si abre pero no puede recibir cámaras.
        self.stub('systemctl', 'echo "$*" >> "%s/log"' % self.root)
        code, out = self.sh(ENTRY='1')
        self.assertEqual((code, [read(f) for f in self.files()]), (1, old), out)
        code, out = self.sh()                       # y cuando sí abre, entra
        self.assertEqual((code, [read(f) for f in self.files()]), (0, new), out)

    def test_never_during_a_stream(self):
        self.assertEqual(self.sh(STREAM='0')[0], 0)     # la primera vez no hay nada que cortar
        before = [read(f) for f in self.files()]
        log = read(self.dir, 'log')
        for args in ((), ('regresar',), ('normal',)):
            code, out = self.sh(*args, STREAM='0')
            self.assertEqual(code, 1, out)
            self.assertIn('Detén el directo', out)
        self.assertEqual([read(f) for f in self.files()], before)
        self.assertNotIn(b'restart', read(self.dir, 'log')[len(log):])
        self.assertIn('Detén', self.sh(STREAM='0')[1])
        self.stub('systemctl', '[ "$1" != is-active ] || [ -f "%s/ya" ] || { touch "%s/ya"; exit 3; }' % (self.root, self.root))
        self.assertEqual(self.sh(STREAM='0')[0], 0)     # si TQ Link ya no andaba, sí se puede reparar

    def test_finishes_even_if_the_terminal_hangs_up(self):
        """Se cae la conexión a media instalación: la terminal se despide y ya no hay dónde escribir."""
        old, new = self.previous()
        self.stub('sleep', 'kill -HUP $PPID')
        env = {**os.environ, 'PATH': os.pathsep.join([os.path.join(self.dir, 'bin'), os.path.dirname(SH), os.environ['PATH']])}
        out, into = os.pipe()
        os.close(out)
        r = subprocess.run([SH, os.path.join(self.dir, 'install.sh')], env=env, stdout=into, stderr=into, stdin=subprocess.DEVNULL)
        os.close(into)
        self.assertEqual(r.returncode, 0)
        self.assertEqual([read(f) for f in self.files()], new)
        self.assertIn(b'restart tq-link\n', read(self.dir, 'log'))

    def test_a_power_cut_leaves_every_file_whole(self):
        """Se va la luz en cualquier punto: cada archivo es el de antes o el nuevo, y volver a instalar lo arregla."""
        old, new = self.previous()
        real = shutil.which('mv')
        for step in range(1, 16):
            for f, body in zip(self.files(), old):
                with open(f, 'wb') as g:
                    g.write(body)
            with open(os.path.join(self.dir, 'paso'), 'w') as g:
                g.write('0')
            self.stub('mv', 'n=$(($(cat "%s/paso") + 1)); echo $n > "%s/paso"\n[ $n != %d ] || { kill -9 $PPID; exit 1; }\nexec %s "$@"' % (self.root, self.root, step, real))
            code, _ = self.sh()
            for f, a, b in zip(self.files(), old, new):
                self.assertIn(read(f), (a, b))
            if code == 0:
                break
        self.assertGreater(step, 5)
        self.assertEqual(code, 0)
        self.assertEqual([read(f) for f in self.files()], new)

    def test_refuses_before_touching(self):
        self.assertEqual(self.sh(WHO='1000')[0], 1)
        self.assertEqual(self.sh('otra')[0], 1)
        os.remove(os.path.join(self.dir, 'usr/sbin/avahi-daemon'))
        self.assertEqual(self.sh()[0], 1)
        self.assertFalse(any(map(os.path.exists, self.files())))

    def test_reports_failure(self):
        code, out = self.sh(ACTIVE='3')
        self.assertEqual(code, 1)
        self.assertIn('motivo', out)


class Source(unittest.TestCase):
    def test_runs_on_belabox_python(self):
        ast.parse(read(ROOT, 'tq-link.py'), feature_version=(3, 8))

    def test_same_port_everywhere(self):
        self.assertIn(b'\nPORT = 7778\n', read(ROOT, 'tq-link.py').replace(b'\r\n', b'\n'))
        self.assertIn(b'<port>7778</port>', read(ROOT, 'tq-link.avahi'))


if __name__ == '__main__':
    unittest.main()
