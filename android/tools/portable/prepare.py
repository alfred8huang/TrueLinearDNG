"""Prepare compile-only system interfaces from upstream source packages."""
from pathlib import Path
import os
import re
import shutil

root = Path(os.environ['TL_RUNTIME'])
abi = os.environ['TL_ABI']
arch = {'arm64-v8a': 'arm64', 'x86_64': 'x86_64'}[abi]
for directory in ('config','jni',abi):
    (root / directory).mkdir(parents=True, exist_ok=True)
shutil.copyfile(root / 'libcxx/vendor/llvm/default_assertion_handler.in',root / 'config/__assertion_handler')
shutil.copyfile(root.parent / 'cache/jni.h',root / 'jni/jni.h')
(root / 'config/__config_site').write_text("""#pragma once
#define _LIBCPP_ABI_VERSION 1
#define _LIBCPP_ABI_NAMESPACE __tl1
#define _LIBCPP_HAS_NO_VENDOR_AVAILABILITY_ANNOTATIONS
#define _LIBCPP_HAS_NO_TIME_ZONE_DATABASE
#define _LIBCPP_PSTL_CPU_BACKEND_SERIAL
#define _LIBCPP_HARDENING_MODE_DEFAULT _LIBCPP_HARDENING_MODE_FAST
""")

def allowed(tags):
    tokens=tags.split()
    if 'platform-only' in tokens or 'apex' in tokens or 'llndk' in tokens:
        return False
    if set(tokens) & {'arm','arm64','x86','x86_64','riscv64'} and arch not in tokens:
        return False
    by_api=dict(t.split('=',1) for t in tokens if '=' in t)
    level=by_api.get('introduced-'+arch,by_api.get('introduced','21'))
    return int(level)<=29 if level.isdigit() else level in ('L','M','N','O','P','Q')

for lib in ('libc','libm','libdl'):
    source=root / 'bionic' / lib / (lib+'.map.txt')
    definitions={}
    enabled=False
    for row in source.read_text().splitlines():
        part,_,flags=row.partition('#')
        part=part.strip()
        if part.endswith('{'):
            enabled=allowed(flags) and not any(x in part for x in ('PRIVATE','PLATFORM','DEPRECATED'))
        elif part.startswith('}'):
            enabled=False
        elif enabled and re.fullmatch(r'\w+;',part) and allowed(flags):
            definitions[part[:-1]]='object' if 'var' in flags else 'function'
    # Never copy these link interfaces into the package.
    lines=[]
    for symbol,kind in definitions.items():
        lines.extend(['.data' if kind=='object' else '.text','.globl '+symbol,
                      '.type '+symbol+', %'+kind,symbol+':','.zero 8'])
    (root/abi/(lib+'.S')).write_text('\n'.join(lines)+'\n')
