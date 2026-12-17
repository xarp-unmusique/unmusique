# Builds "Unmusique Setup.zip" (one Unmusique Setup.exe inside) from app/ and setup/installer.ps1.
# The exe is a tiny launcher (stub.c) that writes the installer script, with the app zipped and embedded, to %TEMP%
# and runs it. Needs mingw-w64 (x86_64-w64-mingw32-gcc / windres). publish.py runs this for every release.
import base64, io, os, re, subprocess, sys, tempfile, zipfile
here = os.path.dirname(os.path.abspath(__file__)); root = os.path.dirname(here); app = os.path.join(root, 'app')
ver = re.search(r"\$AppVersion = '([\d.]+)'", open(os.path.join(app, 'Unmusique.ps1'), encoding='utf-8-sig').read()).group(1)
buf = io.BytesIO()
with zipfile.ZipFile(buf, 'w', zipfile.ZIP_DEFLATED) as z:
    for f in sorted(os.listdir(app)):
        z.write(os.path.join(app, f), f)
inst = open(os.path.join(here, 'installer.ps1'), encoding='utf-8-sig').read().replace('\r\n', '\n').replace('\n', '\r\n')
script = 'param([string]$SetupPath)\r\n\r\n$Payload = \'' + base64.b64encode(buf.getvalue()).decode() + '\'\r\n' + inst
data = b'\xef\xbb\xbf' + script.encode('utf-8')
tmp = tempfile.mkdtemp()
with open(os.path.join(tmp, 'payload.c'), 'w') as f:
    f.write('const unsigned int payload_len = %d;\nconst unsigned char payload[] = {\n' % len(data))
    for i in range(0, len(data), 24): f.write(','.join(str(b) for b in data[i:i + 24]) + ',\n')
    f.write('};\n')
v4 = (ver.split('.') + ['0', '0', '0'])[:4]
rc = open(os.path.join(here, 'res.rc.in')).read().replace('@V4@', ','.join(v4)).replace('@VER@', ver)
open(os.path.join(tmp, 'res.rc'), 'w').write(rc)
for f in ('app.manifest',): open(os.path.join(tmp, f), 'wb').write(open(os.path.join(here, f), 'rb').read())
open(os.path.join(tmp, 'Unmusique.ico'), 'wb').write(open(os.path.join(app, 'Unmusique.ico'), 'rb').read())
subprocess.run(['x86_64-w64-mingw32-windres', 'res.rc', '-O', 'coff', '-o', 'res.o'], cwd=tmp, check=True)
exe = os.path.join(tmp, 'Unmusique Setup.exe')
subprocess.run(['x86_64-w64-mingw32-gcc', '-O2', '-s', '-mwindows', os.path.join(here, 'stub.c'), 'payload.c', 'res.o', '-o', exe], cwd=tmp, check=True)
out = os.path.join(root, 'Unmusique Setup.zip')
with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as z:
    zi = zipfile.ZipInfo('Unmusique Setup.exe', date_time=(2026, 1, 1, 0, 0, 0)); zi.compress_type = zipfile.ZIP_DEFLATED; zi.external_attr = 0o755 << 16
    z.writestr(zi, open(exe, 'rb').read())
print('setup', ver, os.path.getsize(out), 'bytes')
