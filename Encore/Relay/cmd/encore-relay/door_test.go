package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// visitor is a browser: it keeps the cookies it is given.
type visitor struct {
	t       *testing.T
	h       http.Handler
	cookies map[string]*http.Cookie
}

func (v *visitor) do(method, path string, body any, header ...string) *httptest.ResponseRecorder {
	v.t.Helper()
	raw, _ := json.Marshal(body)
	req := httptest.NewRequest(method, path, bytes.NewReader(raw))
	req.Header.Set("Accept", "text/html")
	for i := 0; i+1 < len(header); i += 2 {
		req.Header.Set(header[i], header[i+1])
	}
	for _, c := range v.cookies {
		req.AddCookie(c)
	}
	rec := httptest.NewRecorder()
	v.h.ServeHTTP(rec, req)
	for _, c := range rec.Result().Cookies() {
		v.cookies[c.Name] = c
	}
	return rec
}

func (v *visitor) inside() bool { return v.do("GET", "/config.json", nil).Code == 200 }

func doorRelay(t *testing.T) (*Relay, func() *visitor) {
	stremio := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct{ AuthKey string }
		json.NewDecoder(r.Body).Decode(&body)
		json.NewEncoder(w).Encode(map[string]any{"result": map[string]string{"email": body.AuthKey + "@example.com"}})
	}))
	t.Cleanup(stremio.Close)
	r := NewRelay(Config{Secret: secret, LabCode: "K7QM-2XPD", CacheDir: t.TempDir(), DataDir: t.TempDir(), StremioAPI: stremio.URL, FFmpeg: "ffmpeg", CloudURL: "https://cloud.example"})
	t.Cleanup(r.Close)
	h := r.Handler()
	return r, func() *visitor { return &visitor{t, h, map[string]*http.Cookie{}} }
}

func field(rec *httptest.ResponseRecorder, name string) string {
	var out map[string]any
	json.Unmarshal(rec.Body.Bytes(), &out)
	s, _ := out[name].(string)
	return s
}

func TestStrangersGetNothing(t *testing.T) {
	_, visit := doorRelay(t)
	v := visit()
	for _, path := range []string{"/", "/lab", "/join", "/admin", "/title/series/tt1", "/index.html", "/config.json", "/manifest.webmanifest", "/sw.js",
		"/icon.svg", "/lab/hls.min.js", "/assets/x.js", "/v1/stats", "/v1/people", "/v1/starter", "//", "/v1/../config.json", "/healthz/../lab", "/v1/s/../../config.json", "/v1/p/..%2f..%2flab"} {
		rec := v.do("GET", path, nil)
		page := strings.ToLower(rec.Body.String())
		// A path that needs tidying may be answered with a redirect to the tidy one, which is then refused.
		if rec.Code == 200 || strings.Contains(page, "cloud.example") || strings.Contains(page, "stremio") || strings.Contains(page, "<title>encore") {
			t.Errorf("%s: %d %.80s", path, rec.Code, page)
		}
	}
	for _, path := range []string{"/v1/auth", "/v1/lab/token", "/v1/session", "/v1/invite", "/v1/report"} {
		if rec := v.do("POST", path, map[string]string{"authKey": "ivan", "code": "K7QM-2XPD"}); rec.Code != 403 || !strings.Contains(rec.Body.String(), `"door":true`) {
			t.Errorf("POST %s: %d %s", path, rec.Code, rec.Body)
		}
	}
	if rec := v.do("OPTIONS", "/v1/auth", nil); rec.Code == 204 || rec.Header().Get("Access-Control-Allow-Origin") != "" {
		t.Errorf("another site may ask about the API: %d", rec.Code)
	}
	if rec := v.do("GET", "/", nil); rec.Code != 403 || !strings.Contains(rec.Header().Get("Content-Security-Policy"), "script-src 'sha256-") {
		t.Errorf("the door's page: %d %s", rec.Code, rec.Header().Get("Content-Security-Policy"))
	}
	if v.do("GET", "/healthz", nil).Code != 200 {
		t.Error("the health check must work without a pass")
	}
	// Forged and borrowed passes.
	for _, value := range []string{"x", signToken(secret, "member:a@b.c", time.Now().Add(time.Hour)), signToken("wrong|door", "code:1", time.Now().Add(time.Hour))} {
		v.cookies[doorCookie] = &http.Cookie{Name: doorCookie, Value: value}
		if v.inside() {
			t.Errorf("a forged pass opened the door: %s", value)
		}
	}
}

func TestLinksOpenTheDoor(t *testing.T) {
	r, visit := doorRelay(t)
	owner := visit()
	if owner.do("POST", "/v1/door", map[string]string{"code": "nope"}).Code != 403 || owner.inside() {
		t.Fatal("a wrong code opened the door")
	}
	rec := owner.do("POST", "/v1/door", map[string]string{"code": "k7qm 2xpd"}, "X-Forwarded-Proto", "https")
	if c := owner.cookies[doorCookie]; rec.Code != 200 || c == nil || !c.HttpOnly || !c.Secure || c.SameSite != http.SameSiteLaxMode {
		t.Fatalf("the code: %d %+v", rec.Code, c)
	}
	if !owner.inside() {
		t.Fatal("the code didn't open the door")
	}
	token := field(owner.do("POST", "/v1/auth", map[string]string{"authKey": "ivan", "code": "K7QM-2XPD"}), "token")
	if token == "" {
		t.Fatal("the owner couldn't link")
	}
	invite := func() (string, string) {
		rec := owner.do("POST", "/v1/invite", map[string]string{"label": "Friend"}, "Authorization", "Bearer "+token)
		return field(rec, "invite"), field(rec, "id")
	}

	// A shared link lets its holder in, to the door and then with their account.
	link, id := invite()
	friend := visit()
	if friend.do("POST", "/v1/door", map[string]string{"invite": "https://tv.example/join#" + link}).Code != 200 || !friend.inside() {
		t.Fatal("a shared link didn't open the door")
	}
	if friend.do("GET", "/v1/starter", nil).Code != 401 {
		t.Fatal("the door alone gave access to the API")
	}
	friendToken := field(friend.do("POST", "/v1/auth", map[string]string{"authKey": "friend", "invite": link}), "token")
	if friendToken == "" {
		t.Fatal("the friend couldn't join")
	}
	// Used and past its date, the link still opens their next device, but links no one else.
	r.mu.Lock()
	r.invites[id].Expires = 1
	r.invites[id].UsedAt = 1
	r.saveOwners()
	r.mu.Unlock()
	tv := visit()
	if tv.do("POST", "/v1/door", map[string]string{"invite": link}).Code != 200 {
		t.Fatal("the link didn't open their second device")
	}
	if tv.do("POST", "/v1/auth", map[string]string{"authKey": "stranger", "invite": link}).Code != 403 {
		t.Fatal("a used link let another account join")
	}
	if tv.do("POST", "/v1/auth", map[string]string{"authKey": "friend"}).Code != 200 {
		t.Fatal("their second device couldn't sign in")
	}
	// A device signed in before the door existed gets in with its token, also one that has run out.
	old := signToken(secret, "friend@example.com", time.Now().Add(-time.Hour))
	phone := visit()
	if phone.do("POST", "/v1/door", map[string]string{"token": old}).Code != 200 || !phone.inside() {
		t.Fatal("a device signed in before wasn't let in")
	}
	if phone.do("GET", "/v1/starter", nil, "Authorization", "Bearer "+old).Code != 401 {
		t.Fatal("a token that has run out was accepted by the API")
	}
	// Removed: every device of theirs is outside again, and the link is dead.
	if owner.do("DELETE", "/v1/people/friend@example.com", nil, "Authorization", "Bearer "+token).Code != 200 {
		t.Fatal("removing")
	}
	for name, v := range map[string]*visitor{"browser": friend, "tv": tv, "phone": phone} {
		if v.inside() {
			t.Errorf("%s is still let in after being removed", name)
		}
	}
	if visit().do("POST", "/v1/door", map[string]string{"invite": link}).Code != 403 || visit().do("POST", "/v1/door", map[string]string{"token": friendToken}).Code != 403 {
		t.Error("a removed person's link or token still opens the door")
	}
	// Withdrawn: the door shuts for whoever had only come that far.
	link, id = invite()
	guest := visit()
	guest.do("POST", "/v1/door", map[string]string{"invite": link})
	if !guest.inside() {
		t.Fatal("the second link")
	}
	owner.do("DELETE", "/v1/invites/"+id, nil, "Authorization", "Bearer "+token)
	if guest.inside() {
		t.Error("a withdrawn link still holds the door open")
	}
	if !owner.inside() {
		t.Error("the owner was shut out")
	}
}

func TestGuessesRunOutWhateverTheHeaderSays(t *testing.T) {
	_, visit := doorRelay(t)
	v := visit()
	last := 0
	for i := 0; i < 9; i++ {
		req := httptest.NewRequest("POST", "/v1/door", strings.NewReader(`{"code":"nope"}`))
		req.RemoteAddr = "127.0.0.1:1000" // the proxy
		req.Header.Set("X-Forwarded-For", strings.Repeat("9", i+1)+", 203.0.113.7")
		rec := httptest.NewRecorder()
		v.h.ServeHTTP(rec, req)
		last = rec.Code
	}
	if last != 429 {
		t.Fatalf("made-up addresses got more guesses: %d", last)
	}
	req := httptest.NewRequest("GET", "/", nil)
	req.RemoteAddr = "198.51.100.4:1"
	req.Header.Set("X-Forwarded-For", "1.2.3.4")
	if caller(req) != "198.51.100.4" {
		t.Fatal("a direct caller chose its own address")
	}
}

func TestPassedOnFilesAreNeverPages(t *testing.T) {
	evil := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		w.Write([]byte("<script>alert(1)</script>"))
	}))
	defer evil.Close()
	r := NewRelay(Config{Secret: secret, CacheDir: t.TempDir(), AllowPrivate: true, FFmpeg: "ffmpeg"})
	defer r.Close()
	id := r.addPassthrough(evil.URL, nil, "cli")
	rec := httptest.NewRecorder()
	r.Handler().ServeHTTP(rec, httptest.NewRequest("GET", "/v1/p/"+id, nil))
	if rec.Code != 200 || rec.Header().Get("Content-Type") != "video/mp4" || !strings.HasPrefix(rec.Header().Get("Content-Security-Policy"), "sandbox") {
		t.Fatalf("%d %v", rec.Code, rec.Header())
	}
	if got := mediaType("video/webm; charset=x"); got != "video/webm" {
		t.Fatal(got)
	}
}
