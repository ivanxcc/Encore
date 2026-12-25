package main

import (
	"crypto/hmac"
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"encoding/hex"
	"mime"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// The door. This server is for the people its owner shares it with, so a device that hasn't been let
// in gets a plain page that says only that the server is private: not the app, not the API. A device
// is let in by an invitation link, by the relay code, or by having been signed in here before, and
// keeps a cookie that says so.
//
// The door is not the sign-in. Behind it, everything still needs an account the owner has let in.

const (
	doorCookie = "encore_door"
	doorLife   = 180 * 24 * time.Hour
)

//go:embed door.html
var doorPage []byte

// The page runs exactly the script and style it was built with.
var doorPolicy = "default-src 'none'; connect-src 'self'; script-src " + inlineHash(doorPage, "script") +
	"; style-src " + inlineHash(doorPage, "style") + "; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

func inlineHash(page []byte, tag string) string {
	_, rest, _ := strings.Cut(string(page), "<"+tag+">")
	body, _, _ := strings.Cut(rest, "</"+tag+">")
	sum := sha256.Sum256([]byte(body))
	return "'sha256-" + base64.StdEncoding.EncodeToString(sum[:]) + "'"
}

// Door passes are signed with their own key, so one can never be used as an access token.
func (r *Relay) doorKey() string { return r.cfg.Secret + "|door" }

// codeTag stands for the relay code in a pass: a new code closes the door on passes made with the old.
func (r *Relay) codeTag() string {
	mac := hmac.New(sha256.New, []byte(r.doorKey()))
	mac.Write([]byte(cleanCode(r.cfg.LabCode)))
	return hex.EncodeToString(mac.Sum(nil)[:8])
}

func (r *Relay) guarded(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		h := w.Header()
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("X-Robots-Tag", "noindex, nofollow")
		h.Set("Referrer-Policy", "no-referrer")
		path := req.URL.Path
		switch {
		case path == "/healthz", isMedia(path):
			next.ServeHTTP(w, req)
		case path == "/v1/door" && req.Method == http.MethodPost:
			r.handleDoor(w, req)
		case r.letIn(req):
			next.ServeHTTP(w, req)
		case strings.HasPrefix(path, "/v1/"):
			writeJSON(w, http.StatusForbidden, map[string]any{"error": "This server is private. Open the link you were given.", "door": true})
		case (req.Method == http.MethodGet || req.Method == http.MethodHead) && (path == "/" || strings.Contains(req.Header.Get("Accept"), "text/html")):
			h.Set("Content-Type", "text/html; charset=utf-8")
			h.Set("Cache-Control", "no-store")
			h.Set("Content-Security-Policy", doorPolicy)
			w.WriteHeader(http.StatusForbidden)
			w.Write(doorPage)
		default:
			http.NotFound(w, req)
		}
	})
}

// isMedia: a stream's own addresses. They are reached by an unguessable id that only someone signed in
// is given, and players that fetch them (an Apple TV over AirPlay) have no cookie to show.
func isMedia(path string) bool {
	return strings.HasPrefix(path, "/v1/s/") || strings.HasPrefix(path, "/v1/p/")
}

func (r *Relay) letIn(req *http.Request) bool {
	if c, err := req.Cookie(doorCookie); err == nil && verifyToken(r.doorKey(), c.Value, time.Now()) && r.passHolds(tokenSubject(c.Value)) {
		return true
	}
	return r.knownToken(strings.TrimPrefix(req.Header.Get("Authorization"), "Bearer "))
}

// passHolds says whether what let a device in still would: removing someone, withdrawing an
// invitation, or changing the relay code shuts the door again.
func (r *Relay) passHolds(sub string) bool {
	kind, what, _ := strings.Cut(sub, ":")
	switch kind {
	case "member":
		return !r.removed(what)
	case "code":
		return hmac.Equal([]byte(what), []byte(r.codeTag()))
	case "invite":
		r.mu.Lock()
		defer r.mu.Unlock()
		return r.inviteHoldsLocked(what)
	}
	return false
}

// inviteHoldsLocked: an invitation opens the door while it can be used, and after that for as long as
// the person who used it is welcome, so the same link lets their next device in. (It still links only
// the one account.) Called with the lock held.
func (r *Relay) inviteHoldsLocked(id string) bool {
	inv := r.invites[id]
	switch {
	case inv == nil || inv.Revoked:
		return false
	case inv.UsedBy != "":
		_, welcome := r.owners[inv.UsedBy]
		return welcome
	}
	return time.Now().Unix() < inv.Expires
}

// knownToken: an access token this relay made, for the door only. One that has run out still shows the
// device was signed in here; whether its account is still welcome is what counts.
func (r *Relay) knownToken(token string) bool {
	sub := tokenSubject(token)
	if strings.Contains(sub, "@") {
		return verifyToken(r.cfg.Secret, token, time.Unix(0, 0)) && !r.removed(sub)
	}
	return verifyToken(r.cfg.Secret, token, time.Now())
}

// handleDoor lets a device in: {invite}, {code}, or {token} from an earlier sign-in.
func (r *Relay) handleDoor(w http.ResponseWriter, req *http.Request) {
	var body struct {
		Invite string `json:"invite"`
		Code   string `json:"code"`
		Token  string `json:"token"`
	}
	if readJSON(w, req, &body) != nil {
		return
	}
	sub, msg := "", "That didn't open this server. Ask its owner for a new link."
	switch {
	case body.Token != "":
		if who := tokenSubject(body.Token); strings.Contains(who, "@") && r.knownToken(body.Token) {
			sub = "member:" + who
		}
	case body.Invite != "":
		if id, ok := r.inviteID(body.Invite); ok && r.passHolds("invite:"+id) {
			sub = "invite:" + id
		} else {
			msg = "This link has expired or was withdrawn. Ask for a new one."
		}
	case body.Code != "":
		if r.limited(req) {
			writeJSON(w, http.StatusTooManyRequests, map[string]string{"error": "Too many tries. Wait ten minutes."})
			return
		}
		if r.codeMatches(body.Code) {
			sub = "code:" + r.codeTag()
		}
	}
	if sub == "" {
		writeJSON(w, http.StatusForbidden, map[string]string{"error": msg})
		return
	}
	r.givePass(w, req, sub)
	writeJSON(w, 200, map[string]any{"ok": true})
}

func (r *Relay) givePass(w http.ResponseWriter, req *http.Request, sub string) {
	http.SetCookie(w, &http.Cookie{
		Name: doorCookie, Value: signToken(r.doorKey(), sub, time.Now().Add(doorLife)), Path: "/",
		MaxAge: int(doorLife.Seconds()), HttpOnly: true, Secure: overHTTPS(req),
		SameSite: http.SameSiteLaxMode, // Lax: a link opened from a message still brings it
	})
}

func overHTTPS(req *http.Request) bool {
	return req.TLS != nil || strings.EqualFold(req.Header.Get("X-Forwarded-Proto"), "https")
}

// caller is the address a request came from. Behind a proxy that is what the proxy added, the last
// entry: the ones before it are whatever the caller wrote there.
func caller(req *http.Request) string {
	host, _, err := net.SplitHostPort(req.RemoteAddr)
	if err != nil {
		host = req.RemoteAddr
	}
	ip := net.ParseIP(host)
	if ip == nil || !(ip.IsLoopback() || ip.IsPrivate()) {
		return host // reached directly: the header would be the caller's own
	}
	all := strings.Split(strings.Join(req.Header.Values("X-Forwarded-For"), ","), ",")
	if last := strings.TrimSpace(all[len(all)-1]); last != "" {
		return last
	}
	return host
}

// mediaType is the type a passed-on file is served as. Only a video's own: a source that calls its
// file a web page must not get to run one on this server's address.
func mediaType(from string) string {
	if t, _, err := mime.ParseMediaType(from); err == nil && (strings.HasPrefix(t, "video/") || strings.HasPrefix(t, "audio/")) {
		return t
	}
	return "video/mp4" // only MP4s are passed on
}

// inviteFrom accepts an invitation or the whole link it came in.
func inviteFrom(s string) string {
	if _, after, ok := strings.Cut(s, "#"); ok {
		s = after
	}
	if plain, err := url.PathUnescape(s); err == nil {
		s = plain
	}
	return strings.TrimSpace(s)
}

// inviteID reads an invitation this relay signed, also one past its date (see inviteHoldsLocked).
func (r *Relay) inviteID(invite string) (string, bool) {
	invite = inviteFrom(invite)
	if !verifyToken(r.inviteKey(), invite, time.Unix(0, 0)) {
		return "", false
	}
	parts := strings.SplitN(tokenSubject(invite), ":", 3) // invite:id:from
	if len(parts) != 3 || parts[0] != "invite" {
		return "", false
	}
	return parts[1], true
}
