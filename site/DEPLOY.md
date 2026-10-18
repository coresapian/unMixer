# MVDemixer site — deploy notes

Static site, no build step. Files: `index.html`, `privacy.html`, `terms.html`,
`support.html`, `404.html`, `style.css`. All links are relative; the whole
thing works from any directory or domain as-is.

## Hosting

Suggested: `mvdemixer.coresapian.com` on the existing nginx box (same pattern
as the other coresapian.com sites). Minimal nginx snippet:

```nginx
server {
    listen 80;
    server_name mvdemixer.coresapian.com;
    root /var/www/mvdemixer;
    index index.html;
    error_page 404 /404.html;
    location = /404.html { internal; }
}
```

Put the Cloudflare tunnel route in front of it like the other sites, then it's
`https://mvdemixer.coresapian.com/...`. Any static host works too — the only
requirement is that `/404.html` serves on 404s.

## App Store Connect fields (when submitting MVDemixer)

| Field              | Value                                            |
|--------------------|--------------------------------------------------|
| Privacy Policy URL | `https://mvdemixer.coresapian.com/privacy.html`  |
| Support URL        | `https://mvdemixer.coresapian.com/support.html`  |
| Marketing URL      | `https://mvdemixer.coresapian.com/`               |

Apple requires the Privacy Policy URL at submission; the Support URL is shown
on the App Store page. Both pages above are written for those slots.

## Notes

- The "Free on the Mac App Store / Coming soon" badge on `index.html` has no
  store link yet — swap it for the real App Store URL when the listing is live.
- Contact address used across the site: `info@vision-vend.com`.
- Legal docs are dated October 2026 and are plain-HTML, no legal advice —
  David should give them a read before submission.
