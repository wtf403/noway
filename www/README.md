# noway.video

Static landing page and the Open Graph page for clip links.

| File | Served for |
| --- | --- |
| `index.html` | `https://noway.video/` |
| `share.html` | `https://noway.video/<code>` (template, filled per clip) |
| `assets/style.css` | shared styles |
| `assets/icon.png` | favicon and fallback OG image |

`share.html` is a template: `{{TITLE}}`, `{{IMAGE_URL}}`, `{{VIDEO_URL}}`,
`{{APP_URL}}` and friends are escaped and filled by `backend/app/share_page.py`.
The backend serves this folder (`NOWAY_WEB_ROOT`, default `www/`), so a link
like `https://noway.video/2OXBi9kP5` renders per-clip OG tags for messengers
while the app itself opens through `noway://share/2OXBi9kP5`.
