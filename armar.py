"""Junta el programa, el servicio y el anuncio en un solo install.sh."""
import os

here = os.path.dirname(os.path.abspath(__file__))


def text(name):
    with open(os.path.join(here, name), encoding='utf-8') as f:
        return f.read()


out = text('instalador.sh')
for mark, name, end in (('@@PROGRAMA@@', 'tq-link.py', 'FIN_DEL_PROGRAMA'), ('@@SERVICIO@@', 'tq-link.service', 'FIN_DEL_SERVICIO'),
                        ('@@ANUNCIO@@', 'tq-link.avahi', 'FIN_DEL_ANUNCIO'), ('@@RECUADRO@@', 'tq-recuadro.service', 'FIN_DEL_RECUADRO'),
                        ('@@ENTRADA@@', 'tq-recuadro.socket', 'FIN_DE_LA_ENTRADA'), ('@@SALIDA@@', 'tq-salida.service', 'FIN_DE_LA_SALIDA'),
                        ('@@CABLE@@', 'tq-cable@.service', 'FIN_DEL_CABLE'), ('@@ENCHUFE@@', 'tq-cable.socket', 'FIN_DEL_ENCHUFE')):
    body = text(name)
    assert body.endswith('\n') and end not in body and '@@' not in body and out.count(mark) == 1, name
    out = out.replace(mark, body)
with open(os.path.join(here, 'install.sh'), 'w', encoding='utf-8', newline='\n') as f:
    f.write(out)
print('install.sh', len(out.encode()), 'bytes')
