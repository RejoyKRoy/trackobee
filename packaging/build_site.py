#!/usr/bin/env python3
"""Post-process the assembled Pages site (run by .github/workflows/deploy.yml).

  python3 packaging/build_site.py <site_dir> <site_url> <docs.md>

* renders the documentation Markdown into <site_dir>/docs.html (server-side, so search engines can index it)
* rewrites the default canonical address in every page to <site_url> (needed for custom domains)
* writes robots.txt and sitemap.xml
"""
import datetime, pathlib, re, sys

DEFAULT = "https://rejoykroy.github.io/trackobee"
site, url, md = pathlib.Path(sys.argv[1]), sys.argv[2].rstrip("/"), pathlib.Path(sys.argv[3])
_m = re.match(r"(https?://[^/]+)(.*)$", url)
if _m: url = _m.group(1).lower() + _m.group(2)          # host names are case-insensitive: keep the canonical address lower-case

try:
    import markdown
    html = markdown.markdown(md.read_text(encoding="utf-8"), extensions=["tables", "fenced_code", "toc", "sane_lists"])
    d = site / "docs.html"
    page = d.read_text(encoding="utf-8")
    page = page.replace("<!--DOCS_HTML-->Loading…", html)
    d.write_text(page, encoding="utf-8")
    print("docs.html rendered,", len(html), "bytes")
except ImportError:
    print("python-markdown missing: docs.html keeps its client-side loader")

if url != DEFAULT:
    for f in list(site.glob("*.html")) + list(site.glob("*.txt")):
        t = f.read_text(encoding="utf-8")
        if DEFAULT in t:
            f.write_text(t.replace(DEFAULT, url), encoding="utf-8")
    print("canonical address set to", url)

today = datetime.date.today().isoformat()
pages = [("", "1.0", "weekly"), ("signup.html", "0.6", "monthly"), ("docs.html", "0.8", "weekly")]
(site / "sitemap.xml").write_text(
    '<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
    + "".join(f"  <url><loc>{url}/{p}</loc><lastmod>{today}</lastmod><changefreq>{c}</changefreq><priority>{pr}</priority></url>\n" for p, pr, c in pages)
    + "</urlset>\n", encoding="utf-8")
(site / "robots.txt").write_text(
    "User-agent: *\nAllow: /\nDisallow: /app.html\nDisallow: /owner.html\nDisallow: /login.html\n\nSitemap: " + url + "/sitemap.xml\n", encoding="utf-8")
print("sitemap.xml and robots.txt written")
