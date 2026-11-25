import sys, json, math, time, os
sys.path.insert(0,'/tmp/vg')
from fetch import dom, nextdata
import concurrent.futures as cf

SITES=["vixen","deeper","tushy","blacked","milfy","wifey","blackedraw","tushyraw"]
OUT="/tmp/vg/official.json"

def page(site, n):
    pp=nextdata(dom(f"https://www.{site}.com/videos?page={n}"))
    return pp

def crawl(site):
    pp=page(site,1)
    if not pp: return site,[]
    total=pp.get('totalCount') or 0
    pages=math.ceil(total/12)+1
    out=[]; seen=set()
    def add(pp):
        for e in (pp.get('edges') or []):
            n=e['node']
            if n['id'] in seen: continue
            seen.add(n['id'])
            imgs=n.get('images',{}).get('listing') or []
            cover=""
            if imgs:
                cover=(imgs[0].get('highdpi') or {}).get('double') or imgs[0].get('src') or ""
            out.append({
                "id":n["id"],"series":n.get("site") or site,"videoId":n.get("videoId"),
                "title":n.get("title"),"slug":n.get("slug"),
                # 官网日期按美国时间；直接截前 10 位就是官网自己那一天
                "date":(n.get("releaseDate") or "")[:10],
                "models":[m.get('name') for m in (n.get('modelsSlugged') or [])],
                "cover":cover,
                "upcoming":bool(n.get("isUpcoming")),
            })
    add(pp)
    for n in range(2,pages+1):
        pp=page(site,n)
        if not pp: break
        before=len(out); add(pp)
        if len(out)==before: break
    print(site, total, "→", len(out), flush=True)
    return site,out

res={}
with cf.ThreadPoolExecutor(max_workers=2) as ex:
    for site,rows in ex.map(crawl, SITES):
        res[site]=rows
        json.dump(res, open(OUT,"w"), ensure_ascii=False)
print("TOTAL", sum(len(v) for v in res.values()))
