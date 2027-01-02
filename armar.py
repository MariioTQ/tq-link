"""Junta el programa, el servicio y el anuncio en un solo install.sh.

Sale sin firma. Para que la Belabox lo acepte desde el botón hay que firmarlo: la llave está en el repositorio privado de la app
(java herramientas/FirmarBox.java ../tq-link/install.sh). Por SSH se instala con o sin firma."""
import os

here = os.path.dirname(os.path.abspath(__file__))


def text(name):
    with open(os.path.join(here, name), encoding='utf-8') as f:
        return f.read()


out = text('instalador.sh')
for mark, name, end in (('@@PROGRAMA@@', 'tq-link.py', 'FIN_DEL_PROGRAMA'), ('@@SERVICIO@@', 'tq-link.service', 'FIN_DEL_SERVICIO'),
                        ('@@ANUNCIO@@', 'tq-link.avahi', 'FIN_DEL_ANUNCIO'), ('@@RECUADRO@@', 'tq-recuadro.service', 'FIN_DEL_RECUADRO'),
                        ('@@ENTRADA@@', 'tq-recuadro.socket', 'FIN_DE_LA_ENTRADA'), ('@@SALIDA@@', 'tq-salida.service', 'FIN_DE_LA_SALIDA'),
                        ('@@CABLE@@', 'tq-cable@.service', 'FIN_DEL_CABLE'), ('@@ENCHUFE@@', 'tq-cable.socket', 'FIN_DEL_ENCHUFE'),
                        ('@@TALLER@@', 'tq-actualizar@.service', 'FIN_DEL_TALLER'), ('@@BOTON@@', 'tq-actualizar.socket', 'FIN_DEL_BOTON')):
    body = text(name)
    assert body.endswith('\n') and end not in body and '@@' not in body and out.count(mark) == 1, name
    out = out.replace(mark, body)
path, mark = os.path.join(here, 'install.sh'), '\n# TQ-FIRMA:'
if os.path.exists(path):
    with open(path, encoding='utf-8') as f:
        before, sign, seal = f.read().rpartition(mark)
    if before + '\n' == out:      # no cambió nada: su firma sigue sirviendo
        out += sign[1:] + seal
with open(path, 'w', encoding='utf-8', newline='\n') as f:
    f.write(out)
print('install.sh', len(out.encode()), 'bytes', '(firmado)' if mark in out else '(FALTA FIRMARLO)')
