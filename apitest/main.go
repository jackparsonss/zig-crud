// Command apitest checks that a notes server follows the API contract in the
// README: status codes, JSON bodies and headers. Every server in this
// repository should pass it unchanged:
//
//	go -C apitest run . -url http://127.0.0.1:8080
//
// It registers a fresh user each run and deletes the notes it creates. With
// -secret set to the server's JWT_SECRET (the default reads JWT_SECRET), it
// also checks tokens it signs itself, which proves the token format matches.
package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"reflect"
	"strings"
	"time"
)

type response struct {
	status int
	header http.Header
	body   []byte
	err    error
}

type tester struct {
	base   string
	client *http.Client
	failed int
	passed int
}

func main() {
	base := flag.String("url", "http://127.0.0.1:8080", "server base URL")
	secret := flag.String("secret", os.Getenv("JWT_SECRET"), "the server's JWT_SECRET, to check self-signed tokens (skipped if empty)")
	flag.Parse()

	t := &tester{base: strings.TrimRight(*base, "/"), client: &http.Client{Timeout: 10 * time.Second}}
	t.run(*secret)

	fmt.Printf("\n%d passed, %d failed\n", t.passed, t.failed)
	if t.failed > 0 {
		os.Exit(1)
	}
}

func (t *tester) run(secret string) {
	user := fmt.Sprintf("apitest-%d", time.Now().UnixNano())
	creds := fmt.Sprintf(`{"username":%q,"password":"apitest-password"}`, user)
	tooLarge := strings.Repeat("x", 1025)
	maxSize := strings.Repeat("y", 1024)

	fmt.Println("users")
	t.expect("register", t.do("POST", "/user", "", creds), 201, fmt.Sprintf(`{"username":%q}`, user))
	t.expect("register a taken username", t.do("POST", "/user", "", creds), 409, `{"error":"username already exists"}`)
	t.expect("register with unknown fields", t.do("POST", "/user", "",
		fmt.Sprintf(`{"username":%q,"password":"pw","extra":true}`, user+"-extra")), 201,
		fmt.Sprintf(`{"username":%q}`, user+"-extra"))
	t.expect("register with invalid JSON", t.do("POST", "/user", "", `{"username":`), 400, `{"error":"invalid credentials payload"}`)
	t.expect("register without a password", t.do("POST", "/user", "", `{"username":"x"}`), 400, `{"error":"invalid credentials payload"}`)
	t.expect("register with a number username", t.do("POST", "/user", "", `{"username":1,"password":"x"}`), 400, `{"error":"invalid credentials payload"}`)
	t.expect("register with null", t.do("POST", "/user", "", `null`), 400, `{"error":"invalid credentials payload"}`)
	t.expect("register with an empty password", t.do("POST", "/user", "", `{"username":"x","password":""}`), 400, `{"error":"username and password are required"}`)
	t.expect("register with a 1025-byte body", t.do("POST", "/user", "", tooLarge), 413, `{"error":"request body is too large"}`)
	t.expect("GET /user", t.do("GET", "/user", "", ""), 405, `{"error":"method not allowed"}`)
	t.expect("GET /user?x=1 (query ignored)", t.do("GET", "/user?x=1", "", ""), 405, `{"error":"method not allowed"}`)

	fmt.Println("login")
	t.expect("wrong password", t.do("POST", "/login", "", fmt.Sprintf(`{"username":%q,"password":"nope"}`, user)), 401, `{"error":"invalid username or password"}`)
	t.expect("unknown user", t.do("POST", "/login", "", `{"username":"apitest-nobody","password":"x"}`), 401, `{"error":"invalid username or password"}`)
	t.expect("login with invalid JSON", t.do("POST", "/login", "", `[]`), 400, `{"error":"invalid credentials payload"}`)
	t.expect("GET /login", t.do("GET", "/login", "", ""), 405, `{"error":"method not allowed"}`)
	resp := t.do("POST", "/login", "", creds)
	var login struct {
		Token     string `json:"token"`
		TokenType string `json:"token_type"`
		ExpiresIn int    `json:"expires_in"`
	}
	t.expectShape("login", resp, 200, &login, []string{"token", "token_type", "expires_in"}, func() string {
		if login.Token == "" || login.TokenType != "Bearer" || login.ExpiresIn != 3600 {
			return fmt.Sprintf("want a token, token_type Bearer and expires_in 3600, got %s", resp.body)
		}
		return ""
	})
	if login.Token == "" {
		fmt.Println("no token; skipping the authenticated checks")
		return
	}
	token := login.Token

	fmt.Println("authentication")
	t.expectUnauthorized("no Authorization header", t.do("GET", "/whoami", "", ""))
	t.expectUnauthorized("Basic scheme", t.doHeaders("GET", "/whoami", "", http.Header{"Authorization": {"Basic " + token}}))
	t.expectUnauthorized("empty bearer token", t.doHeaders("GET", "/whoami", "", http.Header{"Authorization": {"Bearer "}}))
	t.expectUnauthorized("garbage token", t.do("GET", "/whoami", "not.a.jwt", ""))
	t.expectUnauthorized("tampered signature", t.do("GET", "/whoami", tamper(token), ""))
	t.expectUnauthorized("two Authorization headers", t.doHeaders("GET", "/whoami", "", http.Header{"Authorization": {"Bearer " + token, "Bearer " + token}}))
	t.expectUnauthorized("token signed with another secret", t.do("GET", "/whoami", sign("not-the-secret", user, time.Now().Unix()), ""))
	t.expectUnauthorized("unknown path without a token", t.do("GET", "/nope", "", ""))
	t.expect("lowercase bearer scheme", t.doHeaders("GET", "/whoami", "", http.Header{"Authorization": {"bearer " + token}}), 200, "")
	if secret != "" {
		now := time.Now().Unix()
		t.expectUnauthorized("expired token", t.do("GET", "/whoami", sign(secret, user, now-2*3600), ""))
		t.expect("token signed by apitest", t.do("GET", "/whoami", sign(secret, user, now), ""), 200,
			fmt.Sprintf(`{"username":%q,"issued_at":%d,"expires_at":%d}`, user, now, now+3600))
	} else {
		fmt.Println("  (no -secret: skipping the expired and self-signed token checks)")
	}

	fmt.Println("whoami")
	resp = t.do("GET", "/whoami", token, "")
	var who struct {
		Username  string `json:"username"`
		IssuedAt  int64  `json:"issued_at"`
		ExpiresAt int64  `json:"expires_at"`
	}
	t.expectShape("GET /whoami", resp, 200, &who, []string{"username", "issued_at", "expires_at"}, func() string {
		if who.Username != user || who.ExpiresAt-who.IssuedAt != 3600 {
			return fmt.Sprintf("want username %q and a one-hour lifetime, got %s", user, resp.body)
		}
		return ""
	})
	t.expect("GET /whoami?x=1 (query ignored)", t.do("GET", "/whoami?x=1", token, ""), 200, "")
	t.expect("POST /whoami", t.do("POST", "/whoami", token, ""), 405, `{"error":"method not allowed"}`)
	t.expect("unknown path", t.do("GET", "/nope", token, ""), 404, `{"error":"not found"}`)

	fmt.Println("notes")
	var note struct {
		ID   int    `json:"id"`
		Text string `json:"text"`
	}
	resp = t.do("POST", "/notes", token, "hello")
	t.expectShape("create", resp, 201, &note, []string{"id", "text"}, func() string {
		if note.Text != "hello" {
			return fmt.Sprintf("want text hello, got %s", resp.body)
		}
		return ""
	})
	id := note.ID
	notePath := fmt.Sprintf("/notes/%d", id)

	special := "quote \" backslash \\ <tag> & newline \n tab \t unicode é 🚀"
	t.expectNote("create with characters JSON escapes", t.do("POST", "/notes", token, special), token, special)
	t.expectNote("create with a 1024-byte body", t.do("POST", "/notes", token, maxSize), token, maxSize)
	t.expectNote("create with a chunked body", t.doChunked("POST", "/notes", token, "chunked"), token, "chunked")
	t.expect("create with an empty body", t.do("POST", "/notes", token, ""), 400, `{"error":"request body is empty"}`)
	t.expect("create with a 1025-byte body", t.do("POST", "/notes", token, tooLarge), 413, `{"error":"request body is too large"}`)
	t.expect("create with a 2000-byte chunked body", t.doChunked("POST", "/notes", token, strings.Repeat("z", 2000)), 413, `{"error":"request body is too large"}`)
	t.expect("create without a token", t.do("POST", "/notes", "", "hello"), 401, `{"error":"authentication required"}`)

	t.expect("get", t.do("GET", notePath, token, ""), 200, fmt.Sprintf(`{"id":%d,"text":"hello"}`, id))
	t.expect("get a missing note", t.do("GET", "/notes/2147483647", token, ""), 404, `{"error":"note not found"}`)
	for _, bad := range []string{"abc", "-1", "+1", "1_0", "1.5", "2147483648", ""} {
		t.expect(fmt.Sprintf("get /notes/%s", bad), t.do("GET", "/notes/"+bad, token, ""), 400, `{"error":"invalid note id"}`)
	}
	t.expect("PATCH an invalid id (id checked first)", t.do("PATCH", "/notes/abc", token, ""), 400, `{"error":"invalid note id"}`)

	t.expect("update", t.do("PUT", notePath, token, "updated"), 200, fmt.Sprintf(`{"id":%d,"text":"updated"}`, id))
	t.expect("update with an empty body", t.do("PUT", notePath, token, ""), 400, `{"error":"request body is empty"}`)
	t.expect("update with a 1025-byte body", t.do("PUT", notePath, token, tooLarge), 413, `{"error":"request body is too large"}`)
	t.expect("update a missing note", t.do("PUT", "/notes/2147483647", token, "x"), 404, `{"error":"note not found"}`)
	t.expect("get after update", t.do("GET", notePath, token, ""), 200, fmt.Sprintf(`{"id":%d,"text":"updated"}`, id))

	t.expect("PATCH /notes/:id", t.do("PATCH", notePath, token, "x"), 405, `{"error":"method not allowed"}`)
	t.expect("PUT /notes", t.do("PUT", "/notes", token, "x"), 405, `{"error":"method not allowed"}`)
	t.expect("DELETE /notes", t.do("DELETE", "/notes", token, ""), 405, `{"error":"method not allowed"}`)

	resp = t.do("GET", "/notes", token, "")
	var notes []map[string]any
	t.expectShape("list", resp, 200, &notes, nil, func() string {
		if notes == nil {
			return fmt.Sprintf("want a JSON array, got %s", resp.body)
		}
		if len(notes) > 100 {
			return fmt.Sprintf("want at most 100 notes, got %d", len(notes))
		}
		last := -1.0
		for _, n := range notes {
			id, ok := n["id"].(float64)
			_, hasText := n["text"].(string)
			if !ok || !hasText || len(n) != 2 {
				return fmt.Sprintf("want only id and text in each note, got %v", n)
			}
			if id <= last {
				return "want notes in ascending id order"
			}
			last = id
		}
		return ""
	})

	t.expect("delete", t.do("DELETE", notePath, token, ""), 200, `{"deleted":true}`)
	t.expect("delete again", t.do("DELETE", notePath, token, ""), 404, `{"error":"note not found"}`)
	t.expect("get after delete", t.do("GET", notePath, token, ""), 404, `{"error":"note not found"}`)
}

func (t *tester) do(method, path, token, body string) response {
	header := http.Header{}
	if token != "" {
		header.Set("Authorization", "Bearer "+token)
	}
	return t.doHeaders(method, path, body, header)
}

func (t *tester) doHeaders(method, path, body string, header http.Header) response {
	req, err := http.NewRequest(method, t.base+path, strings.NewReader(body))
	if err != nil {
		return response{err: err}
	}
	if body == "" {
		req.Body, req.ContentLength = nil, 0
	}
	for name, values := range header {
		req.Header[name] = values
	}
	return t.send(req)
}

// doChunked sends body with Transfer-Encoding: chunked, so the server can't
// rely on a Content-Length.
func (t *tester) doChunked(method, path, token, body string) response {
	req, err := http.NewRequest(method, t.base+path, io.NopCloser(strings.NewReader(body)))
	if err != nil {
		return response{err: err}
	}
	req.ContentLength = -1
	req.Header.Set("Authorization", "Bearer "+token)
	return t.send(req)
}

func (t *tester) send(req *http.Request) response {
	resp, err := t.client.Do(req)
	if err != nil {
		return response{err: err}
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	return response{status: resp.StatusCode, header: resp.Header, body: body, err: err}
}

// expect checks the status, the content type and, unless wantJSON is empty,
// that the body is the same JSON value as wantJSON.
func (t *tester) expect(name string, resp response, status int, wantJSON string) {
	t.report(name, t.problem(resp, status, wantJSON))
}

func (t *tester) expectUnauthorized(name string, resp response) {
	problem := t.problem(resp, 401, `{"error":"authentication required"}`)
	if problem == "" && resp.header.Get("Www-Authenticate") != "Bearer" {
		problem = fmt.Sprintf("want WWW-Authenticate: Bearer, got %q", resp.header.Get("Www-Authenticate"))
	}
	t.report(name, problem)
}

// expectShape decodes the body into out, checks it has exactly the given
// top-level keys (if any), then runs check, which returns a problem or "".
func (t *tester) expectShape(name string, resp response, status int, out any, keys []string, check func() string) {
	problem := t.problem(resp, status, "")
	if problem == "" {
		if err := json.Unmarshal(resp.body, out); err != nil {
			problem = fmt.Sprintf("invalid JSON %q: %v", resp.body, err)
		}
	}
	if problem == "" && keys != nil {
		var fields map[string]any
		_ = json.Unmarshal(resp.body, &fields)
		if len(fields) != len(keys) {
			problem = fmt.Sprintf("want keys %v, got %s", keys, resp.body)
		}
		for _, key := range keys {
			if _, ok := fields[key]; !ok && problem == "" {
				problem = fmt.Sprintf("want keys %v, got %s", keys, resp.body)
			}
		}
	}
	if problem == "" {
		problem = check()
	}
	t.report(name, problem)
}

// expectNote checks that a note was created with the given text, then
// deletes it.
func (t *tester) expectNote(name string, resp response, token, text string) {
	var note struct {
		ID   int    `json:"id"`
		Text string `json:"text"`
	}
	t.expectShape(name, resp, 201, &note, []string{"id", "text"}, func() string {
		if note.Text != text {
			return fmt.Sprintf("want text %q, got %q", text, note.Text)
		}
		return ""
	})
	if note.ID != 0 {
		t.do("DELETE", fmt.Sprintf("/notes/%d", note.ID), token, "")
	}
}

func (t *tester) problem(resp response, status int, wantJSON string) string {
	if resp.err != nil {
		return resp.err.Error()
	}
	if resp.status != status {
		return fmt.Sprintf("want status %d, got %d: %s", status, resp.status, resp.body)
	}
	if ct := resp.header.Get("Content-Type"); ct != "application/json" {
		return fmt.Sprintf("want Content-Type application/json, got %q", ct)
	}
	if wantJSON == "" {
		return ""
	}
	var got, want any
	if err := json.Unmarshal(resp.body, &got); err != nil {
		return fmt.Sprintf("invalid JSON %q: %v", resp.body, err)
	}
	if err := json.Unmarshal([]byte(wantJSON), &want); err != nil {
		panic(err)
	}
	if !reflect.DeepEqual(got, want) {
		return fmt.Sprintf("want body %s, got %s", wantJSON, resp.body)
	}
	return ""
}

func (t *tester) report(name, problem string) {
	if problem == "" {
		t.passed++
		fmt.Printf("  ok    %s\n", name)
		return
	}
	t.failed++
	fmt.Printf("  FAIL  %s: %s\n", name, problem)
}

// tamper flips one character of the token's signature.
func tamper(token string) string {
	b := []byte(token)
	i := len(b) - 5
	if b[i] == 'A' {
		b[i] = 'B'
	} else {
		b[i] = 'A'
	}
	return string(b)
}

// sign builds an HS256 token the way the servers do, issued at iat.
func sign(secret, user string, iat int64) string {
	enc := base64.RawURLEncoding
	payload, _ := json.Marshal(struct {
		Sub string `json:"sub"`
		Iat int64  `json:"iat"`
		Exp int64  `json:"exp"`
	}{user, iat, iat + 3600})
	input := enc.EncodeToString([]byte(`{"alg":"HS256","typ":"JWT"}`)) + "." + enc.EncodeToString(payload)
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(input))
	return input + "." + enc.EncodeToString(mac.Sum(nil))
}
