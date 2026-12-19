# Deployment notes

The static site consists of `index.html`, `privacy.html`, `terms.html`, `support.html`, `404.html`, and `style.css`. The site has no build step. All links are relative, and the site operates from any directory or domain. For the documentation index, see [the repository readme](./README.md).

## Hosting

The site is hosted at `unmixer.coresapian.com`. A minimal nginx configuration is:

```nginx
server {
    listen 80;
    server_name unmixer.coresapian.com;
    root /var/www/mvdemixer;
    index index.html;
    error_page 404 /404.html;
    location = /404.html { internal; }
}
```

Any static host is suitable; the host must serve `/404.html` for not-found responses.

## App Store Connect fields

| Field | Value |
| --- | --- |
| Privacy Policy URL | `https://unmixer.coresapian.com/privacy.html` |
| Support URL | `https://unmixer.coresapian.com/support.html` |
| Marketing URL | `https://unmixer.coresapian.com/` |

The Privacy Policy URL is required at submission. The Support URL appears on the App Store page.

## Notes

- The contact address used across the site is `info@coresapian.com`.
- The legal pages are plain HTML documents.
