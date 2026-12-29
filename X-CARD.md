# X Player Card — unMixer

This site is set up to play inside an X post as a Player Card.

## URLs

- Share page: `https://unmixer.coresapian.com/play`
- Player (embed): `https://unmixer.coresapian.com/embed`
- Poster: `https://unmixer.coresapian.com/poster-x.jpg`
- Full app: `https://unmixer.coresapian.com/`

## How it works

- The share page (`play.html`, served at `/play`) is a static file with the
  Player Card tags in the served HTML, because the X crawler does not run
  client-side JavaScript: `twitter:card=player`, `twitter:site=@coresapian`,
  `twitter:player=https://unmixer.coresapian.com/embed`, player width and height 480,
  and `twitter:image=https://unmixer.coresapian.com/poster-x.jpg`, with matching
  Open Graph tags. There is no `twitter:player:stream` tag (that is only
  for raw media files) and no `summary_large_image` card tag.
- The poster is a square 480 by 480 JPEG, under 5 MB.
- The embed is served at `/embed`. Framing is allowed only on that path,
  only for X, with this response header and no `X-Frame-Options` header
  there:

```text
Content-Security-Policy: frame-ancestors https://x.com https://*.x.com https://twitter.com https://*.twitter.com
```

- Every other path keeps framing blocked (`frame-ancestors 'none'` and
  `X-Frame-Options: DENY`).

## nginx approach

```nginx
location = /play {
    try_files /play.html =404;
}
location = /poster-x.jpg {
    try_files /poster-x.jpg =404;
    add_header Cache-Control "public, max-age=86400" always;
}
location = /embed {
    try_files /index.html =404;
    add_header Content-Security-Policy "frame-ancestors https://x.com https://*.x.com https://twitter.com https://*.twitter.com;" always;
    add_header Cache-Control "no-cache" always;
}
```

The embed serves the web UI `index.html` itself (the static site). The site makes no API calls: every link and asset path in it is relative, so it works unchanged under `/embed`. Audio and processing in the full product happen in the Mac app, not in this page; any audio playback in a browser needs a user gesture, which the play click provides.

## Verify after a deploy

```bash
curl -s https://unmixer.coresapian.com/play | grep -i "twitter:"
curl -I https://unmixer.coresapian.com/embed
curl -I https://unmixer.coresapian.com/poster-x.jpg
```

The embed response must show the `frame-ancestors` policy above and no
`x-frame-options` header; the share page response must show the opposite.

## Licence

All rights reserved unless a licence file in this repository says otherwise.
