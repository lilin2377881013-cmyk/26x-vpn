package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"
)

func TestRegistrationGrantsOneFixedTrial(t *testing.T) {
	dsn := os.Getenv("DEVICE_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("DEVICE_TEST_DATABASE_URL must point to an empty test database")
	}
	db, err := sql.Open("pgx", dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if err := applyMigrations(context.Background(), db, "../../migrations"); err != nil {
		t.Fatal(err)
	}
	var endpoint string
	err = db.QueryRow(`WITH node AS (
		INSERT INTO nodes(code,name,region_code,status) VALUES('trial-fixture','Trial fixture','HK','online') RETURNING id
	)
	INSERT INTO node_endpoints(node_id,protocol,host,port,transport)
	SELECT id,'vless_reality','fixture.invalid',8443,'tcp' FROM node RETURNING id::text`).Scan(&endpoint)
	if err != nil {
		t.Fatal(err)
	}
	s := newServer(db, config{}, slog.New(slog.NewTextHandler(io.Discard, nil)))
	mux := s.routes()
	call := func(method, path, body string, cookies []*http.Cookie, want int) map[string]any {
		t.Helper()
		r := httptest.NewRequest(method, path, strings.NewReader(body))
		r.Header.Set("Content-Type", "application/json")
		for _, c := range cookies {
			r.AddCookie(c)
			if c.Name == csrfCookie {
				r.Header.Set("X-CSRF-Token", c.Value)
			}
		}
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, r)
		if w.Code != want {
			t.Fatalf("%s %s: want %d got %d %s", method, path, want, w.Code, w.Body)
		}
		var data map[string]any
		if err := json.Unmarshal(w.Body.Bytes(), &data); err != nil {
			t.Fatal(err)
		}
		data["cookies"] = w.Result().Cookies()
		return data
	}
	details := `{"email":"registered-trial@example.test","password":"a-valid-test-password"}`
	for _, body := range []string{`{"identifyOnly":true}`, `{}`} {
		retired := call("POST", "/api/v1/auth/trial", body, nil, 403)
		if len(retired["cookies"].([]*http.Cookie)) != 0 {
			t.Fatal("anonymous session issued")
		}
	}
	call("GET", "/api/v1/nodes?deviceId=00000000-0000-0000-0000-000000000001", "", nil, 401)
	reg := call("POST", "/api/v1/auth/register", details, nil, 201)
	cookies := reg["cookies"].([]*http.Cookie)
	me := call("GET", "/api/v1/me", "", cookies, 200)
	if me["planCode"] != "trial-15m" || me["email"] != "registered-trial@example.test" {
		t.Fatal(me["planCode"], me["email"])
	}
	if _, ok := me["trialCode"]; ok {
		t.Fatal("guest identity exposed")
	}
	expiry, err := time.Parse(time.RFC3339, me["subscriptionEndsAt"].(string))
	if err != nil || time.Until(expiry) < 14*time.Minute || time.Until(expiry) > 15*time.Minute {
		t.Fatal("bad deadline", expiry)
	}
	enroll := func(c []*http.Cookie, sequence int) string {
		return call("POST", "/api/v1/me/devices", fmt.Sprintf(`{"platform":"macos","label":"test","installationToken":"%032d"}`, sequence), c, 201)["id"].(string)
	}
	device := enroll(cookies, 1)
	if _, err := db.Exec(`UPDATE users SET monthly_quota_bytes=1, bandwidth_mbps=7 WHERE id=$1`, me["id"]); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`INSERT INTO usage_daily(user_id,device_id,usage_day,bytes_down)
		VALUES($1,$2,(now() AT TIME ZONE 'UTC')::date,1048576)`, me["id"], device); err != nil {
		t.Fatal(err)
	}
	leasePath := "/api/v1/me/devices/" + device + "/connection-lease"
	call("PUT", leasePath, `{"region":"JP"}`, cookies, 403)
	l := call("PUT", leasePath, `{}`, cookies, 200)
	if l["endpointId"] != endpoint {
		t.Fatal("wrong regional trial assignment")
	}
	renewBody := fmt.Sprintf(`{"region":"HK","token":%q}`, l["token"])
	call("PUT", leasePath, renewBody, cookies, 200)
	nodes := call("GET", "/api/v1/nodes?deviceId="+device, "", cookies, 200)
	if len(nodes["items"].([]any)) == 0 {
		t.Fatal("missing trial node")
	}
	for _, n := range nodes["items"].([]any) {
		if n.(map[string]any)["region"] != "HK" {
			t.Fatal("trial has non-HK endpoint")
		}
	}
	var japan string
	if err := db.QueryRow(`WITH jp AS (INSERT INTO nodes(code,name,region_code,status)
		VALUES('jp-trial-fixture','Japan fixture','JP','online') RETURNING id)
		INSERT INTO node_endpoints(node_id,protocol,host,port,transport)
		SELECT id,'vless_reality','jp-fixture.invalid',8443,'tcp' FROM jp RETURNING id`).Scan(&japan); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`INSERT INTO trial_endpoint_health VALUES($1,2,now())`, endpoint); err != nil {
		t.Fatal(err)
	}
	available := call("GET", "/api/v1/nodes?deviceId="+device, "", cookies, 200)["items"].([]any)
	if len(available) != 1 || available[0].(map[string]any)["region"] != "JP" {
		t.Fatal("Japanese fallback must expose its actual region")
	}
	call("PUT", leasePath, renewBody, cookies, 409)
	jpLease := call("PUT", leasePath, `{"region":"HK"}`, cookies, 200)
	if jpLease["endpointId"] != japan {
		t.Fatal("an installed client's HK request did not fail over")
	}
	if _, err := db.Exec(`UPDATE trial_endpoint_health SET consecutive_failures=0 WHERE endpoint_id=$1`, endpoint); err != nil {
		t.Fatal(err)
	}
	renewed := call("PUT", leasePath, fmt.Sprintf(`{"token":%q}`, jpLease["token"]), cookies, 200)
	if renewed["endpointId"] != japan || call("PUT", leasePath, "{}", cookies, 200)["endpointId"] != endpoint {
		t.Fatal("expected existing JP session to stay on JP and new session to prefer HK")
	}
	if _, err := db.Exec(`UPDATE nodes SET monthly_quota_bytes=1 WHERE code='trial-fixture';
		INSERT INTO node_usage_daily(node_id,usage_day,bytes_up,bytes_down)
		SELECT id,(now() AT TIME ZONE 'UTC')::date,0,2 FROM nodes WHERE code='trial-fixture'`); err != nil {
		t.Fatal(err)
	}
	if call("PUT", leasePath, "{}", cookies, 200)["endpointId"] != japan {
		t.Fatal("expected a quota-exhausted HK node to fail over to JP")
	}
	if _, err := db.Exec(`INSERT INTO trial_endpoint_health VALUES($1,2,now())`, japan); err != nil {
		t.Fatal(err)
	}
	call("PUT", leasePath, "{}", cookies, 409)
	if _, err := db.Exec(`UPDATE trial_endpoint_health SET consecutive_failures=0 WHERE endpoint_id=$1`, japan); err != nil {
		t.Fatal(err)
	}
	call("POST", "/api/v1/auth/register", details, nil, 409)
	second := call("POST", "/api/v1/auth/session", details, nil, 201)["cookies"].([]*http.Cookie)
	other := enroll(second, 2)
	if device == other {
		t.Fatal("test requires distinct installations")
	}
	again := call("GET", "/api/v1/me", "", second, 200)
	if again["subscriptionEndsAt"] != me["subscriptionEndsAt"] {
		t.Fatal("new login extended trial")
	}
	var count int
	if err := db.QueryRow("SELECT count(*) FROM subscriptions WHERE user_id=$1", me["id"]).Scan(&count); err != nil || count != 1 {
		t.Fatal("trial count", count, err)
	}
	if _, err := db.Exec(`INSERT INTO device_node_credentials(device_id,endpoint_id,credential_ciphertext,key_version,status,managed)
		VALUES($1,$2,'test','v1','pending',true)`, device, endpoint); err != nil {
		t.Fatal(err)
	}
	source, err := os.ReadFile("../../../deploy/node/bandwidth-config.sql")
	if err != nil {
		t.Fatal(err)
	}
	checkBandwidth := func(want int) {
		t.Helper()
		var rate int
		query := strings.TrimSuffix(strings.TrimSpace(strings.ReplaceAll(string(source), ":'node'", "'trial-fixture'")), ";")
		err := db.QueryRow("SELECT (cfg->'users'->$1::text->>'mbps')::int FROM ("+query+") AS policy(cfg)", "26x-device-"+device).Scan(&rate)
		if err != nil || rate != want {
			t.Fatalf("device bandwidth = %d, want %d: %v", rate, want, err)
		}
	}
	checkBandwidth(-1)
	if _, err := db.Exec(`UPDATE device_node_credentials SET status='active' WHERE device_id=$1`, device); err != nil {
		t.Fatal(err)
	}
	checkBandwidth(-1)
	var paidID string
	if err := db.QueryRow(`INSERT INTO subscriptions(user_id,plan_id,status,starts_at,ends_at)
		SELECT $1,id,'active',now(),now()+interval '30 days' FROM plans WHERE code='standard-30d' RETURNING id`, me["id"]).Scan(&paidID); err != nil {
		t.Fatal(err)
	}
	checkBandwidth(7)
	if result := call("PUT", "/api/v1/me/devices/"+other+"/connection-lease", "{}", second, 403); result["error"].(map[string]any)["code"] != "traffic_quota_exceeded" {
		t.Fatal("expected the paid account quota to apply", result["error"])
	}
	if _, err := db.Exec(`UPDATE users SET monthly_quota_bytes=NULL WHERE id=$1`, me["id"]); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`DELETE FROM connection_leases WHERE device_id=$1`, device); err != nil {
		t.Fatal(err)
	}
	paidLeasePath := "/api/v1/me/devices/" + other + "/connection-lease"
	fallback := call("PUT", paidLeasePath, `{"region":"HK"}`, second, 200)
	if fallback["endpointId"] != japan || fallback["assignedRegion"] != "JP" {
		t.Fatal("HK over quota did not assign the paid member a Japanese endpoint")
	}
	if _, err := db.Exec(`INSERT INTO device_node_credentials(device_id,endpoint_id,credential_ciphertext,key_version,status,managed)
		VALUES($1,$2,'test','v1','active',true),($1,$3,'test','v1','active',true)`, other, japan, endpoint); err != nil {
		t.Fatal(err)
	}
	if call("PUT", paidLeasePath, `{"region":"JP"}`, second, 200)["endpointId"] != japan {
		t.Fatal("a direct Japan request should retain its region")
	}
	if _, err := db.Exec(`UPDATE nodes SET monthly_quota_bytes=NULL WHERE code='trial-fixture'`); err != nil {
		t.Fatal(err)
	}
	if call("PUT", paidLeasePath, `{"region":"HK"}`, second, 200)["endpointId"] != endpoint {
		t.Fatal("expected healthy HK to take new member connections again")
	}
	if _, err := db.Exec(`DELETE FROM subscriptions WHERE id=$1`, paidID); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`UPDATE subscriptions SET starts_at=now()-interval '16 minutes',ends_at=now()-interval '1 minute' WHERE user_id=$1`, me["id"]); err != nil {
		t.Fatal(err)
	}
	call("PUT", "/api/v1/me/devices/"+other+"/connection-lease", `{}`, second, 403)
	if call("GET", "/api/v1/me", "", second, 200)["planCode"] != nil {
		t.Fatal("expired trial still active")
	}
	third := call("POST", "/api/v1/auth/session", details, nil, 201)["cookies"].([]*http.Cookie)
	if call("GET", "/api/v1/me", "", third, 200)["planCode"] != nil {
		t.Fatal("login restarted expired trial")
	}
}
