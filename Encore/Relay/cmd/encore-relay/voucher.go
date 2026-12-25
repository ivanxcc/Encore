package main

import (
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"time"
)

// Vouchers: one invitation, web and apps. The relay signs a short note saying it let someone in; their
// web app hands it to Encore Cloud, which approves the same Stremio account for syncing and the apps.
// Encore Cloud trusts the relay because its owner's web app told it the public key.

const voucherLife = 10 * time.Minute

// The key is made from the relay's secret, so there is nothing more to keep; it signs nothing else.
func (r *Relay) voucherKey() ed25519.PrivateKey {
	mac := hmac.New(sha256.New, []byte(r.cfg.Secret))
	mac.Write([]byte("encore cloud vouchers"))
	return ed25519.NewKeyFromSeed(mac.Sum(nil))
}

func (r *Relay) handleVoucherKey(w http.ResponseWriter, _ *http.Request) {
	public := r.voucherKey().Public().(ed25519.PublicKey)
	writeJSON(w, 200, map[string]string{"publicKey": base64.RawURLEncoding.EncodeToString(public)})
}

func (r *Relay) handleVoucher(w http.ResponseWriter, req *http.Request) {
	who := tokenSubject(strings.TrimPrefix(req.Header.Get("Authorization"), "Bearer "))
	r.mu.Lock()
	p, ok := r.owners[who]
	r.mu.Unlock()
	if !ok || p.Paused || !strings.Contains(who, "@") {
		writeJSON(w, http.StatusForbidden, map[string]string{"error": "This account doesn't use this server."})
		return
	}
	claims, _ := json.Marshal(map[string]any{"email": who, "name": p.Name, "since": p.Since, "exp": time.Now().Add(voucherLife).Unix()})
	payload := base64.RawURLEncoding.EncodeToString(claims)
	signature := ed25519.Sign(r.voucherKey(), []byte(payload))
	writeJSON(w, 200, map[string]string{"voucher": payload + "." + base64.RawURLEncoding.EncodeToString(signature)})
}
