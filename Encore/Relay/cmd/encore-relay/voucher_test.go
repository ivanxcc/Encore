package main

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestVouchersAreForPeopleTheRelayLetIn(t *testing.T) {
	r, _ := doorRelay(t)
	v := &visitor{t, r.routes(), nil}
	bearer := func(sub string) string {
		return "Bearer " + signToken(secret, sub, time.Now().Add(time.Hour))
	}
	r.owners["owner@example.com"] = person{Admin: true, Since: 5}
	r.owners["sis@example.com"] = person{Name: "Sis", Since: 7}
	r.owners["late@example.com"] = person{Paused: true}

	if c := v.do("GET", "/v1/voucher/key", nil, "Authorization", bearer("sis@example.com")).Code; c != 403 {
		t.Fatalf("someone who doesn't manage the relay read the key: %d", c)
	}
	public, _ := base64.RawURLEncoding.DecodeString(field(v.do("GET", "/v1/voucher/key", nil, "Authorization", bearer("owner@example.com")), "publicKey"))
	payload, sig, _ := strings.Cut(field(v.do("POST", "/v1/voucher", nil, "Authorization", bearer("sis@example.com")), "voucher"), ".")
	signature, _ := base64.RawURLEncoding.DecodeString(sig)
	if len(public) != ed25519.PublicKeySize || !ed25519.Verify(public, []byte(payload), signature) {
		t.Fatal("the voucher isn't signed with the relay's key")
	}
	raw, _ := base64.RawURLEncoding.DecodeString(payload)
	var claims struct {
		Email, Name string
		Since, Exp  int64
	}
	json.Unmarshal(raw, &claims)
	if claims.Email != "sis@example.com" || claims.Name != "Sis" || claims.Since != 7 || claims.Exp <= time.Now().Unix() || claims.Exp > time.Now().Add(voucherLife+time.Second).Unix() {
		t.Fatalf("claims: %+v", claims)
	}
	for _, sub := range []string{"late@example.com", "gone@example.com", "lab"} {
		if rec := v.do("POST", "/v1/voucher", nil, "Authorization", bearer(sub)); rec.Code == 200 {
			t.Fatalf("%s got a voucher", sub)
		}
	}
	if rec := v.do("POST", "/v1/voucher", nil); rec.Code != 401 {
		t.Fatalf("no token: %d", rec.Code)
	}
}
