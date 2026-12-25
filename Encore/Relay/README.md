# Encore Relay

Prepares remote video files for web browsers, for [Encore Web](../Web/README.md). It never re-encodes
video. For each file a browser wants to play, it answers one of:

| Answer | When | What plays |
| --- | --- | --- |
| `direct` | MP4 whose codecs the browser decodes (read from its movie box in a few ranged reads) | The browser streams the source itself; the relay is not involved |
| `remux` | Matroska with H.264 | An HLS stream from the relay: video copied untouched, audio converted to AAC only if the browser can't decode it |
| `unsupported` | HEVC, AV1, HDR, 10-bit, no keyframe index | Nothing: the player picks another source (most titles have an H.264 release) |

## Why seeking is instant

A typical media server runs one long conversion and restarts it when you seek past what it has made.
The relay instead reads the file's keyframe index (Matroska Cues, a few hundred kilobytes fetched by
range) and lays out the whole stream before reading any media: every segment starts on a known
keyframe at a known byte offset. Any segment can then be made on its own:

1. Fetch the file from that segment's cluster offset, over one ranged connection. (Debrid hosts seen
   so far give one connection 45–70 Mbps to a datacenter and slow down sharply when a file is read
   over several. For a host that caps each connection instead, `RELAY_CONNECTIONS=6` reads over
   several in parallel; `/v1/speed` measures both.)
2. Pipe a small synthesized header plus those bytes through `ffmpeg -c:v copy`.
3. Cut ffmpeg's transport stream at the planned keyframes into segments.

A seek is one segment made from one ranged read. The run keeps going ahead of the viewer (up to about
100 seconds, then it is held back by backpressure), so normal playback never waits. Timestamps come
from the file, so segments made by different runs are identical and interchangeable; the tests check
this frame by frame.

## API

```
GET    /                      the web app (Encore/Web), built into the relay
GET    /config.json           where the web app finds Encore Cloud
POST   /v1/door               {invite | code | token}  -> a cookie that lets this device in (see The door)
POST   /v1/auth               {authKey, code? | invite?}  -> a 7-day token for a signed-in Stremio account.
                              An account is linked once, with the relay code or an invitation
POST   /v1/invite             -> a link that lets one more account in, once, within 7 days
GET    /v1/people             who can use the relay, their limits, last seen, watching now (owners only)
PATCH  /v1/people/{email}     {paused?, streams?, convert?}: pause someone (their streams end at once) or
                              change their limits (owners only)
DELETE /v1/people/{email}     take someone off the relay; their tokens stop working at once (owners only)
GET    /v1/admin/overview     watching now, the machine (load, memory, data), traffic, problems (owners only)
GET    /v1/admin/people/{e}   one person: limits, profiles, devices, plays, summary, months (owners only)
DELETE /v1/admin/plays/{id}   stop a stream someone is watching (owners only)
GET    /v1/invites            invitations made, open or used or withdrawn; DELETE /v1/invites/{id} withdraws
GET    /v1/starter            add-ons the owner offers people who join (PUT to set: owners only)
POST   /v1/report             a player's report about its own play (started, progress, left) or its profiles
GET    /v1/p/{id}             a file played as it is, passed on through the relay
POST   /v1/session            {url, headers?, start?, audio?, language?, convert?, preview?,
                               caps: {video: [...], audio: [...], stream?: [...]}}
                              Authorization: Bearer <token>     -> a decision (see above), with the playlist path
GET    /v1/s/{id}/index.m3u8  the complete VOD playlist
GET    /v1/s/{id}/seg/{n}.ts  a segment, sent while it is being made (Server-Timing says how long the
                              first bytes took)
GET    /v1/s/{id}/subs/{n}    a text subtitle track's cues found so far (?after=count for the new ones)
GET    /v1/s/{id}/thumb?t=    a picture of the keyframe near t seconds, for the scrub bar
GET    /v1/subtitle?url=      an add-on's subtitle file (SRT or WebVTT, any encoding) as cues
DELETE /v1/s/{id}             close a stream early (idle streams close after 15 minutes)
POST   /v1/speed              {url, headers?}  -> the relay's own link to that source: first byte time,
                              one connection's throughput, and six connections'
GET    /v1/stats              counters (token required)
GET    /lab                   the lab page: time real titles on any device
```

**Converting.** Video a browser can't decode (HEVC, AV1, 10-bit, HDR) is reported `convertible`; asked
again with `convert: true`, the relay re-encodes it as H.264 with keyframes on the same segment
boundaries, so seeking works the same way. It's a last resort: the web app tries every source that plays
as it is first. One converted stream runs at a time, at 720p (1080p on machines with 8 or more cores),
using all but one core; HDR is tone-mapped when ffmpeg has `zscale`. `RELAY_CONVERT=off|720|1080` in
`relay.env` changes that.

**The door.** The server is for the people its owner shares it with. A device that hasn't been let in
gets a plain page that says only that the server is private: no app, no API, no name. An invitation link
lets a device in, and so does the relay code, or having been signed in here before. The device keeps a
cookie (180 days, renewed at sign-in). A used invitation link still links only the one account, but goes
on opening the door for that person's other devices. Removing someone, withdrawing an invitation, or
changing `RELAY_LAB_CODE` shuts the door again at once. The door comes on top of the sign-in, never
instead of it. Open without it: `/healthz`, and streams by their unguessable ids (AirPlay has no cookie).

**Who may do what.** The first account linked with the relay code owns the relay: it invites people,
sees and manages them, reads `/v1/stats`, and opens `/lab` (from a browser signed in to Encore Web).
After that the code links no one new (`RELAY_CODE_SIGNUP=on` in `relay.env` reopens it); people come by
invitation. Invited people watch, up to 2 streams at once by default, without converting; the owner can
change both, or pause them.

**The apps.** `POST /v1/voucher` gives someone who was let in a signed note that Encore Cloud accepts as
approval for the apps (`GET /v1/voucher/key`: the public key, owners only). See Encore/README.md.

**Activity.** Players report their own plays (title, profile, device, time to the first frame, time
watched, stalls, errors); the relay keeps them in `RELAY_DATA/activity` only, a file of events a month.
After 90 days a play's detail is folded into monthly totals per person. Removing someone deletes their
activity. People who were invited are told in Settings that the owner can see this. For them, files a
browser plays as they are pass through the relay (`/v1/p/`), so sources only ever see the server.

**Preview.** A session asked for with `preview: true` (a title page has been open a moment) makes only
two segments, then lets go of the source; the first segment a player asks for lifts the limit. The web
app readies only sources marked ready now, one title at a time, and closes the last one when another
is readied.

**Subtitles** in the file (SRT, ASS, WebVTT) come out of the same ffmpeg pass that makes the stream, so
they cost no extra reading and follow every seek. Picture subtitles (PGS, VobSub) can't be shown.

`caps.audio` is what the browser plays from a file; `caps.stream` is what it plays inside HLS, when
that is narrower (a script-driven player takes only AAC).

Access is by signed, expiring tokens (`encore-relay token`, or `/v1/auth`); stream ids are unguessable.
Linked accounts and file indexes are remembered in `RELAY_DATA` (the installer sets it up), so a title
played before skips the index read. The relay
refuses to fetch private, loopback, and link-local addresses, checked at connection time so redirects
and DNS tricks are covered. It keeps no logs of what is played.

## Install on a server

On Ubuntu or Debian (Oracle Cloud free tier works, x86 or Arm):

```sh
curl -fsSL https://github.com/ivanxcc/Encore/releases/download/relay-latest/install.sh | sudo bash
```

The first time, give it your Encore Cloud's address so Encore Web can use QR sign-in and the apps'
profiles: `curl … | sudo ENCORE_CLOUD_URL=https://<your worker> bash`. Updates keep the address already
set.

It fits in beside what the server already runs, and keeps everything in `/opt/encore-relay`:

| The server has | The relay installs as |
| --- | --- |
| Docker and Pangolin | A container on Pangolin's network with no ports of its own. Publish it as a Pangolin resource (target `encore-relay`, port `8089`, authentication off: the relay checks its own tokens). |
| Docker and another proxy on 80/443 | A container on `127.0.0.1:8089` for that proxy. |
| Nothing on 80/443 | A service plus Caddy for HTTPS on a free `sslip.io` name. |

It prints the next steps and a short lab code. Run the same command to update; add `-s status` or
`-s uninstall` after `bash` to check on it or remove it (uninstalling touches nothing else).

The reverse proxy in front must set `X-Forwarded-For` and `X-Forwarded-Proto` (Caddy and Pangolin do):
the limit on guesses and the cookie's HTTPS-only mark depend on them.

Open the lab page on the device you want to test (a Tesla, a TV browser), enter the code, sign in with
Encore pairing, play something from Continue Watching, run the seek test, and copy the report.

To time a file from the server itself, with no browser:

```sh
docker exec encore-relay encore-relay bench -url 'https://…/file.mkv'
```

## Develop

```sh
(cd ../Web && npm ci && npm run build && cp -r dist/. ../Relay/cmd/encore-relay/web/)   # the web app
go test ./...                       # needs ffmpeg; makes its own sample files
RELAY_SECRET=$(openssl rand -hex 24) RELAY_LAB_CODE=TEST-CODE RELAY_ALLOW_PRIVATE=1 go run ./cmd/encore-relay serve
```

`cmd/encore-relay/hls.min.js` is [hls.js](https://github.com/video-dev/hls.js) 1.5.17, Apache-2.0
(see `hls.LICENSE`).

## Not yet

- Hardware encoders (VAAPI, Quick Sync) for converting, on a home server that has one.
- HEVC and Dolby audio passed through untouched to Safari (needs fMP4 segments).
- Picture subtitles (PGS, VobSub).
