"""Извлечение файлов с именами длиннее лимита ext4 (255 байт).

7z извлекает такие файлы с ошибкой errno=36, поэтому 02-extract.sh
вызывает этот помощник как fallback: он достаёт только проблемные
записи и укорачивает basename, сохраняя расширение. Соответствие
оригинального и нового имени пишется в файл, переданный последним
аргументом.
"""

import os
import shutil
import sys
import time
import zipfile

arch, root, meta, mapout = sys.argv[1:5]
LIMIT = 240


def fit(name):
    base, ext = os.path.splitext(name)
    ext_b = ext.encode('utf-8')
    limit = LIMIT - len(ext_b)
    if limit < 20:
        limit = 20
    b = base.encode('utf-8')
    if len(b) > limit:
        b = b[:limit]
        while b:
            try:
                b.decode('utf-8')
                break
            except UnicodeDecodeError:
                b = b[:-1]
        base = b.decode('utf-8', 'ignore')
    return base + ext


def unique(path):
    if not os.path.exists(path):
        return path
    base, ext = os.path.splitext(path)
    i = 1
    while True:
        cand = '%s-%d%s' % (base, i, ext)
        if not os.path.exists(cand):
            return cand
        i += 1


n = 0
errors = 0
with zipfile.ZipFile(arch) as z:
    for info in z.infolist():
        if info.is_dir():
            continue
        rel = info.filename.replace('\\', '/')
        parts = rel.split('/')
        if len(parts[-1].encode('utf-8')) <= 255:
            continue
        if os.path.exists(os.path.join(root, rel)):
            continue
        try:
            new_name = fit(parts[-1])
            dst = unique(os.path.join(root, *parts[:-1], new_name))
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            with z.open(info) as src, open(dst, 'wb') as out:
                shutil.copyfileobj(src, out)
            try:
                ts = time.mktime(info.date_time + (0, 0, -1))
                os.utime(dst, (ts, ts))
            except Exception:
                pass
            new_rel = os.path.relpath(dst, root)
            with open(mapout, 'a', encoding='utf-8') as f:
                f.write(rel + '\t' + new_rel + '\n')
            # Если у файла был сайдкар, кладём его копию под новым именем,
            # чтобы встраивание метаданных всё равно его нашло.
            for suf in ('.json', '.supplemental-metadata.json'):
                src_side = os.path.join(meta, rel + suf)
                dst_side = os.path.join(meta, new_rel + suf)
                if os.path.isfile(src_side) and not os.path.exists(dst_side):
                    os.makedirs(os.path.dirname(dst_side), exist_ok=True)
                    shutil.copy2(src_side, dst_side)
            n += 1
        except Exception as e:
            print('  !! длинное имя не извлеклось: %s: %s' % (rel, e))
            errors += 1

print('  длинных имён извлечено: %d' % n)
if errors:
    sys.exit(1)
