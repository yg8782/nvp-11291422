# Vixen Group 官方总账（服务端脚本）

这八个名字是 **一家厂商（Vixen Group）旗下的八个系列**，不是八家厂商：

| 系列 | 站点 |
|---|---|
| Vixen | vixen.com |
| Deeper | deeper.com |
| Tushy | tushy.com |
| Tushy Raw | tushyraw.com |
| Blacked | blacked.com |
| Blacked Raw | blackedraw.com |
| Milfy | milfy.com |
| Wifey | wifey.com |

## 三步

```bash
# 1. 抓官网全量场景（每站 /videos 翻页，读 __NEXT_DATA__）
python3 crawl_official.py            # → official.json（3910 场）

# 2. 整理成客户端吃的那份
python3 build_catalog.py             # → nv-vixengroup.json

# 3. 拿官网总账把 xxxclub 索引核一遍（加 series / vg / 官方封面 / 官网发片日期）
python3 enrich_index.py nv-xxxclub.raw.json   # → nv-xxxclub.json
```

发布：

```bash
scp -O nv-vixengroup.json nv-xxxclub.json root@<部署机>:/var/www/magnet-vault/
```

## 判据

- 一条片只有对得上官网**某一场真实场景**（系列 + 发片日期 + 演员/片名）才算这个系列的，
  片区才收它。对不上的一律不进片区 —— 宁可少一部，也不让别家的片挂在某个系列下面。
- 发片日期、封面都取官网的。站上那个日期是「收录日期」，不是发片日期。

## 注意

官网八站都有 Cloudflare 人机验证，`curl` 直连会 403。脚本走无头 Chromium（`--no-proxy-server`），
每页约 2 秒，全量约 8 分钟。抓完的页面会缓存在 `/tmp/vg/cache_*.html`。
