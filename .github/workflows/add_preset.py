import json, os, re, unicodedata
out = open(os.environ.get('GITHUB_OUTPUT', '/dev/null'), 'a')
def done(ok, why=''):
    out.write('ok=%s\nwhy=%s\n' % ('yes' if ok else 'no', why.replace('\n', ' '))); raise SystemExit(0)
def clean(s, n):
    s = ''.join(ch for ch in str(s or '') if unicodedata.category(ch)[0] not in 'C')
    s = re.sub(r'\s+', ' ', s).strip()
    return s[:n]
body = os.environ.get('BODY') or ''
m = re.search(r'```(?:json)?\s*(\{.*?\})\s*```', body, re.S) or re.search(r'(\{.*\})', body, re.S)
if not m: done(False, 'no preset data found')
try: p = json.loads(m.group(1))
except Exception: done(False, 'the preset data was not valid')
try:
    gains = [round(max(-12.0, min(12.0, float(g))), 1) for g in p.get('gains', [])]
    preamp = round(max(0.0, min(12.0, float(p.get('preamp', 0)))), 1)
except Exception: done(False, 'the EQ values were not numbers')
if len(gains) != 10: done(False, 'a preset needs exactly 10 bands')
name = clean(p.get('name'), 32)
if not name: done(False, 'the preset needs a name')
author = clean(p.get('author'), 24) or os.environ.get('LOGIN', '')
note = clean(p.get('note'), 120)
path = 'community/presets.json'
try: data = json.load(open(path, encoding='utf-8'))
except Exception: data = []
num = int(os.environ.get('NUM', '0'))
if any(d.get('id') == num for d in data): done(False, 'already added')
data.insert(0, {'id': num, 'name': name, 'author': author, 'username': re.sub(r'[^A-Za-z0-9_]', '', str(p.get('username') or ''))[:24], 'github': os.environ.get('LOGIN', ''), 'note': note,
                'gains': gains, 'preamp': preamp, 'bass': bool(p.get('bass')), 'made': (os.environ.get('CREATED') or '')[:10]})
data = data[:500]
json.dump(data, open(path, 'w', encoding='utf-8'), ensure_ascii=False, indent=1)
done(True)
