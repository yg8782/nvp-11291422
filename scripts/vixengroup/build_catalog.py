import json, re, datetime, difflib, collections

NAMES={"vixen":"Vixen","deeper":"Deeper","tushy":"Tushy","blacked":"Blacked",
       "milfy":"Milfy","wifey":"Wifey","blackedraw":"Blacked Raw","tushyraw":"Tushy Raw"}
off=json.load(open('/tmp/vg/official.json'))

def norm(s): return re.sub(r'[^a-z0-9]','',(s or '').lower())
def toks(s): return [norm(w) for w in re.split(r'[^A-Za-z0-9]+',s or '') if len(norm(w))>2]

scenes=[]
for key,rows in off.items():
    for r in rows:
        scenes.append({"id":r["id"],"series":NAMES[key],"date":r["date"],"title":r["title"],
                       "models":r.get("models") or [],"cover":r.get("cover") or "",
                       "slug":r.get("slug") or "","v":r.get("videoId") or "",
                       "up":bool(r.get("upcoming"))})
scenes.sort(key=lambda x:(x["series"],x["date"]), reverse=True)
cat={"group":"Vixen Group","updated":datetime.date.today().isoformat(),
     "series":list(NAMES.values()),"count":len(scenes),"scenes":scenes}
json.dump(cat,open('/tmp/vg/nv-vixengroup.json','w'),ensure_ascii=False,separators=(',',':'))
print("catalog",len(scenes))
print(collections.Counter(s["series"] for s in scenes))
print("size",len(open('/tmp/vg/nv-vixengroup.json','rb').read()))
