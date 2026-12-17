# Adds or updates a creator profile from a "[profile]" issue. A profile belongs to the GitHub account that posted it:
# only that account can change it, and a username already taken by someone else is refused.
import json, os, re, unicodedata
out = open(os.environ.get('GITHUB_OUTPUT', '/dev/null'), 'a')
def done(ok, why=''):
    out.write('ok=%s\nwhy=%s\n' % ('yes' if ok else 'no', why.replace('\n', ' '))); raise SystemExit(0)
def clean(s, n):
    s = ''.join(ch for ch in str(s or '') if unicodedata.category(ch)[0] not in 'C')
    return re.sub(r'\s+', ' ', s).strip()[:n]
body = os.environ.get('BODY') or ''
m = re.search(r'```(?:json)?\s*(\{.*?\})\s*```', body, re.S) or re.search(r'(\{.*\})', body, re.S)
if not m: done(False, 'no profile data found')
try: p = json.loads(m.group(1))
except Exception: done(False, 'the profile data was not valid')
login = os.environ.get('LOGIN', '')
user = re.sub(r'[^A-Za-z0-9_]', '', str(p.get('username') or ''))[:24]
if not user: done(False, 'the profile needs a username')
link = clean(p.get('link'), 120)
if link and not re.match(r'^https://[^\s<>"]+$', link): link = ''
avatar = clean(p.get('avatar'), 300)
if avatar and not re.match(r'^https://[^\s<>"]+\.(png|jpe?g|gif|webp)(\?[^\s<>"]*)?$', avatar, re.I): avatar = ''
color = str(p.get('color') or '')
if not re.match(r'^#[0-9A-Fa-f]{6}$', color): color = '#8F6BFF'
path = 'community/profiles.json'
try: data = json.load(open(path, encoding='utf-8'))
except Exception: data = []
for d in data:
    if d.get('username', '').lower() == user.lower() and d.get('github', '').lower() != login.lower():
        done(False, 'the username "%s" is already taken' % user)
old = next((d for d in data if d.get('github', '').lower() == login.lower()), None)
rec = {'github': login, 'username': user, 'display': clean(p.get('display'), 32) or user, 'bio': clean(p.get('bio'), 160),
       'artist': clean(p.get('artist'), 40), 'link': link, 'color': color, 'avatar': avatar,
       'joined': (old or {}).get('joined') or (os.environ.get('CREATED') or '')[:10]}
data = [d for d in data if d.get('github', '').lower() != login.lower()] + [rec]
json.dump(data, open(path, 'w', encoding='utf-8'), ensure_ascii=False, indent=1)
done(True)
