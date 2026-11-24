import json, re, datetime, collections, sys

CAT=json.load(open('/tmp/vg/nv-vixengroup.json'))
SCENES=CAT['scenes']
ALIAS={'blackedraw':'Blacked Raw','tushyraw':'Tushy Raw','blacked':'Blacked','tushy':'Tushy',
       'vixen':'Vixen','deeper':'Deeper','milfy':'Milfy','wifey':'Wifey','vixenplus':'Vixen'}

def norm(s): return re.sub(r'[^a-z0-9]','',(s or '').lower())
def lead(t):
    p=re.split(r'[ ._\-—–·\[\]()【】/\\|,;:]',(t or '').strip())
    return p[0].lower() if p else ''
def pdate(t):
    m=re.search(r'(?<!\d)(20\d{2})[ ._\-](\d{2})[ ._\-](\d{2})',t)
    if m:
        try: return datetime.date(int(m.group(1)),int(m.group(2)),int(m.group(3)))
        except: return None
    m=re.search(r'(?<!\d)(\d{2})[ ._\-](\d{2})[ ._\-](\d{2})(?!\d)',t)
    if m:
        y=int(m.group(1))
        if 10<=y<=35:
            try: return datetime.date(2000+y,int(m.group(2)),int(m.group(3)))
            except: return None
    return None

BY_S=collections.defaultdict(list); BY_SD=collections.defaultdict(list)
for s in SCENES:
    BY_S[s['series']].append(s); BY_SD[(s['series'],s['date'])].append(s)

def score(c,nt,tt,d):
    sc=hit=0
    for m in c['models']:
        nm=norm(m)
        if len(nm)>=4 and nm in nt: sc+=5
    st=set(w for w in re.split(r'[^a-z0-9]+',c['title'].lower()) if len(w)>3)
    hit=sum(1 for w in st if w in tt)
    sc+=hit
    if d and c['date']==str(d): sc+=3
    return sc,hit

def match(title):
    ser=ALIAS.get(lead(title))
    if not ser: return None
    d=pdate(title); nt=norm(title); tt=set(re.split(r'[^a-z0-9]+',title.lower()))
    cands=[]
    if d:
        for k in range(-3,4): cands+=BY_SD.get((ser,str(d+datetime.timedelta(days=k))),[])
    sc=sorted(((score(c,nt,tt,d),c) for c in cands), key=lambda x:-x[0][0])
    if sc and sc[0][0][0]>=4: return sc[0][1]
    sc=sorted(((score(c,nt,tt,d),c) for c in BY_S[ser]), key=lambda x:-x[0][0])
    if sc:
        (s0,h0),c=sc[0]
        second=sc[1][0][0] if len(sc)>1 else -1
        if s0>=5 and h0>=1 and s0>second: return c
    return None

rows=json.load(open(sys.argv[1] if len(sys.argv)>1 else '/tmp/nv-live.json'))
out=[]; stat=collections.Counter(); samples=[]
for r in rows:
    m=match(r.get('title',''))
    if m:
        r['site_poster']=r.get('poster','')
        r['series']=m['series']; r['vg']=m['id']
        r['date']=m['date']; r['vgtitle']=m['title']
        r['poster']=m['cover'] or r.get('poster','')
        stat[m['series']]+=1
        if len(samples)<5: samples.append((r['title'],m['series'],m['date'],m['title']))
    out.append(r)
json.dump(out,open('/tmp/vg/nv-xxxclub.json','w'),ensure_ascii=False,separators=(',',':'))
print('items',len(out),'| matched',sum(stat.values()))
for k,v in sorted(stat.items(),key=lambda x:-x[1]): print(f'  {k}: {v}')
for s in samples: print('  e.g.',s)
