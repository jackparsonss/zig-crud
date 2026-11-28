// Command go_rest serves the notes API with the same endpoints, status codes
// and JSON bodies as the Zig and Rust servers in this repository.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// maxBodyLen is the largest request body any endpoint accepts.
const maxBodyLen = 1024

const (
	createNotesTableSQL = `CREATE TABLE IF NOT EXISTS notes (
  id SERIAL PRIMARY KEY,
  text text NOT NULL
)`
	createUsersTableSQL = `CREATE TABLE IF NOT EXISTS users (
  username text PRIMARY KEY,
  password text NOT NULL
)`
	createUserSQL = `INSERT INTO users (username, password) VALUES ($1, $2)
ON CONFLICT (username) DO NOTHING`
	getUserSQL    = `SELECT password FROM users WHERE username = $1`
	listNotesSQL  = `SELECT id, text FROM notes ORDER BY id LIMIT 100`
	getNoteSQL    = `SELECT id, text FROM notes WHERE id = $1`
	createNoteSQL = `INSERT INTO notes (text) VALUES ($1) RETURNING id, text`
	updateNoteSQL = `UPDATE notes SET text = $1 WHERE id = $2 RETURNING id, text`
	deleteNoteSQL = `DELETE FROM notes WHERE id = $1`
)

type Note struct {
	ID   int32  `json:"id"`
	Text string `json:"text"`
}

type App struct {
	pool      *pgxpool.Pool
	jwtSecret []byte
}

// Queries run with this context rather than r.Context(). As in the Zig and
// Rust servers, a query finishes even if the client hangs up: pgx closes a
// connection whose query is canceled, and reopening it costs more than
// finishing the query.
var queryContext = context.Background()

// Header values are assigned to the header map directly, which skips
// canonicalizing the key and allocating a new slice on every response.
var (
	jsonContentType = []string{"application/json"}
	bearerChallenge = []string{"Bearer"}
)

func main() {
	jwtSecret := os.Getenv("JWT_SECRET")
	if jwtSecret == "" {
		log.Fatal("JWT_SECRET env variable is required")
	}
	host := envOr("HOST", "127.0.0.1")
	port := envInt("PORT", 8080)
	dbHost := envOr("DB_HOST", "127.0.0.1")
	dbPort := envInt("DB_PORT", 5432)
	poolSize := envInt("DB_POOL_SIZE", 64)

	ctx := context.Background()
	config, err := pgxpool.ParseConfig(fmt.Sprintf(
		"postgres://postgres:postgres@%s/notes?sslmode=disable",
		net.JoinHostPort(dbHost, strconv.Itoa(dbPort)),
	))
	if err != nil {
		log.Fatal(err)
	}
	// pgx prepares each statement once per connection and reuses it, like the
	// Zig server's cache_name option.
	config.MaxConns = int32(poolSize)
	config.MinConns = int32(poolSize)
	pool, err := pgxpool.NewWithConfig(ctx, config)
	if err != nil {
		log.Fatal(err)
	}
	defer pool.Close()
	if err := openAll(ctx, pool, poolSize); err != nil {
		log.Fatal(err)
	}

	if _, err := pool.Exec(ctx, createNotesTableSQL); err != nil {
		log.Fatal(err)
	}
	if _, err := pool.Exec(ctx, createUsersTableSQL); err != nil {
		log.Fatal(err)
	}

	app := &App{pool: pool, jwtSecret: []byte(jwtSecret)}
	addr := net.JoinHostPort(host, strconv.Itoa(port))
	log.Printf("Listening on http://%s", addr)
	log.Fatal(http.ListenAndServe(addr, app))
}

// openAll opens every pooled connection up front, as pg.zig does, so early
// requests don't pay for connecting.
func openAll(ctx context.Context, pool *pgxpool.Pool, n int) error {
	conns := make([]*pgxpool.Conn, 0, n)
	defer func() {
		for _, conn := range conns {
			conn.Release()
		}
	}()
	for range n {
		conn, err := pool.Acquire(ctx)
		if err != nil {
			return err
		}
		conns = append(conns, conn)
	}
	return nil
}

func envOr(name, fallback string) string {
	if value := os.Getenv(name); value != "" {
		return value
	}
	return fallback
}

func envInt(name string, fallback int) int {
	text := os.Getenv(name)
	if text == "" {
		return fallback
	}
	value, err := strconv.Atoi(text)
	if err != nil {
		log.Fatalf("%s must be a number, got %q", name, text)
	}
	return value
}

func (app *App) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if err := app.route(w, r); err != nil {
		log.Printf("failed to serve %s request: %v", r.Method, err)
		respondJSON(w, http.StatusInternalServerError, `{"error":"internal server error"}`)
	}
}

func (app *App) route(w http.ResponseWriter, r *http.Request) error {
	// The raw path without the query string: the bytes the Zig and Rust
	// servers match on. r.URL.Path would also percent-decode it.
	path, _, _ := strings.Cut(r.RequestURI, "?")

	switch path {
	case "/user":
		if r.Method != http.MethodPost {
			return methodNotAllowed(w)
		}
		return app.createUser(w, r)
	case "/login":
		if r.Method != http.MethodPost {
			return methodNotAllowed(w)
		}
		return app.login(w, r)
	}

	claims, ok := app.authenticate(r)
	if !ok {
		return respondUnauthorized(w)
	}

	if path == "/whoami" {
		if r.Method != http.MethodGet {
			return methodNotAllowed(w)
		}
		return whoami(w, claims)
	}

	if path == "/notes" {
		switch r.Method {
		case http.MethodGet:
			return app.listNotes(w)
		case http.MethodPost:
			return app.createNote(w, r)
		}
		return methodNotAllowed(w)
	}

	if idText, ok := strings.CutPrefix(path, "/notes/"); ok {
		id, ok := parseNoteID(idText)
		if !ok {
			return respondJSON(w, http.StatusBadRequest, `{"error":"invalid note id"}`)
		}
		switch r.Method {
		case http.MethodGet:
			return app.getNote(w, id)
		case http.MethodPut:
			return app.updateNote(w, r, id)
		case http.MethodDelete:
			return app.deleteNote(w, id)
		}
		return methodNotAllowed(w)
	}

	return respondJSON(w, http.StatusNotFound, `{"error":"not found"}`)
}

// parseNoteID accepts plain decimal digits that fit the integer column.
// strconv.ParseInt alone would also accept a sign.
func parseNoteID(text string) (int32, bool) {
	if text == "" {
		return 0, false
	}
	for i := 0; i < len(text); i++ {
		if text[i] < '0' || text[i] > '9' {
			return 0, false
		}
	}
	id, err := strconv.ParseInt(text, 10, 32)
	return int32(id), err == nil
}

func (app *App) createUser(w http.ResponseWriter, r *http.Request) error {
	username, password, ok, err := readCredentials(w, r)
	if !ok || err != nil {
		return err
	}

	passwordHash, err := hashPassword(password)
	if err != nil {
		return err
	}

	tag, err := app.pool.Exec(queryContext, createUserSQL, username, passwordHash)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return respondJSON(w, http.StatusConflict, `{"error":"username already exists"}`)
	}

	return respondValue(w, http.StatusCreated, struct {
		Username string `json:"username"`
	}{username})
}

func (app *App) login(w http.ResponseWriter, r *http.Request) error {
	username, password, ok, err := readCredentials(w, r)
	if !ok || err != nil {
		return err
	}

	var passwordHash string
	err = app.pool.QueryRow(queryContext, getUserSQL, username).Scan(&passwordHash)
	if errors.Is(err, pgx.ErrNoRows) {
		return respondInvalidUser(w)
	}
	if err != nil {
		return err
	}

	// The database connection is already back in the pool: Argon2id takes
	// tens of milliseconds and doesn't need it.
	if !verifyPassword(passwordHash, password) {
		return respondInvalidUser(w)
	}

	token, err := issueToken(app.jwtSecret, username, time.Now().Unix())
	if err != nil {
		return err
	}
	return respondValue(w, http.StatusOK, struct {
		Token     string `json:"token"`
		TokenType string `json:"token_type"`
		ExpiresIn int64  `json:"expires_in"`
	}{token, "Bearer", tokenLifetimeSeconds})
}

type credentials struct {
	// Pointers tell a missing field from an empty one.
	Username *string `json:"username"`
	Password *string `json:"password"`
}

// readCredentials reads a {"username": ..., "password": ...} body. If it's
// invalid, it sends the error response and returns ok == false.
func readCredentials(w http.ResponseWriter, r *http.Request) (username, password string, ok bool, err error) {
	body, err := readBody(r)
	if errors.Is(err, errBodyTooLarge) {
		return "", "", false, respondTooLarge(w)
	}
	if err != nil {
		return "", "", false, err
	}

	var c credentials
	if err := json.Unmarshal(body, &c); err != nil || c.Username == nil || c.Password == nil {
		return "", "", false, respondJSON(w, http.StatusBadRequest, `{"error":"invalid credentials payload"}`)
	}
	if *c.Username == "" || *c.Password == "" {
		return "", "", false, respondJSON(w, http.StatusBadRequest, `{"error":"username and password are required"}`)
	}
	return *c.Username, *c.Password, true, nil
}

// whoami returns the claims of the caller's token. It needs no database.
func whoami(w http.ResponseWriter, claims Claims) error {
	return respondValue(w, http.StatusOK, struct {
		Username  string `json:"username"`
		IssuedAt  int64  `json:"issued_at"`
		ExpiresAt int64  `json:"expires_at"`
	}{claims.Sub, claims.Iat, claims.Exp})
}

// authenticate checks for exactly one "Authorization: Bearer <token>" header
// holding a valid token.
func (app *App) authenticate(r *http.Request) (Claims, bool) {
	// The server canonicalizes header names, so the map can be read directly.
	values := r.Header["Authorization"]
	if len(values) != 1 {
		return Claims{}, false
	}
	const prefix = "Bearer "
	value := values[0]
	if len(value) <= len(prefix) || !strings.EqualFold(value[:len(prefix)], prefix) {
		return Claims{}, false
	}
	claims, err := verifyToken(app.jwtSecret, value[len(prefix):], time.Now().Unix())
	return claims, err == nil
}

func (app *App) listNotes(w http.ResponseWriter) error {
	rows, err := app.pool.Query(queryContext, listNotesSQL)
	if err != nil {
		return err
	}
	// Non-nil, so an empty table encodes as [] rather than null.
	notes := make([]Note, 0, 100)
	for rows.Next() {
		var note Note
		if err := rows.Scan(&note.ID, &note.Text); err != nil {
			rows.Close()
			return err
		}
		notes = append(notes, note)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	return respondValue(w, http.StatusOK, notes)
}

func (app *App) getNote(w http.ResponseWriter, id int32) error {
	note, found, err := app.queryNote(getNoteSQL, id)
	if err != nil {
		return err
	}
	if !found {
		return respondNoteNotFound(w)
	}
	return respondValue(w, http.StatusOK, note)
}

func (app *App) createNote(w http.ResponseWriter, r *http.Request) error {
	text, ok, err := readNoteText(w, r)
	if !ok || err != nil {
		return err
	}

	note, found, err := app.queryNote(createNoteSQL, text)
	if err != nil {
		return err
	}
	if !found {
		return errors.New("insert returned no row")
	}
	return respondValue(w, http.StatusCreated, note)
}

func (app *App) updateNote(w http.ResponseWriter, r *http.Request, id int32) error {
	text, ok, err := readNoteText(w, r)
	if !ok || err != nil {
		return err
	}

	note, found, err := app.queryNote(updateNoteSQL, text, id)
	if err != nil {
		return err
	}
	if !found {
		return respondNoteNotFound(w)
	}
	return respondValue(w, http.StatusOK, note)
}

func (app *App) deleteNote(w http.ResponseWriter, id int32) error {
	tag, err := app.pool.Exec(queryContext, deleteNoteSQL, id)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return respondNoteNotFound(w)
	}
	return respondJSON(w, http.StatusOK, `{"deleted":true}`)
}

// queryNote runs a query that returns at most one id, text row. Scan returns
// the connection to the pool before the response is written.
func (app *App) queryNote(sql string, args ...any) (Note, bool, error) {
	var note Note
	err := app.pool.QueryRow(queryContext, sql, args...).Scan(&note.ID, &note.Text)
	if errors.Is(err, pgx.ErrNoRows) {
		return Note{}, false, nil
	}
	return note, err == nil, err
}

// readNoteText reads a note's raw text body. If it's empty or too large, it
// sends the error response and returns ok == false.
func readNoteText(w http.ResponseWriter, r *http.Request) (text string, ok bool, err error) {
	body, err := readBody(r)
	if errors.Is(err, errBodyTooLarge) {
		return "", false, respondTooLarge(w)
	}
	if err != nil {
		return "", false, err
	}
	if len(body) == 0 {
		return "", false, respondJSON(w, http.StatusBadRequest, `{"error":"request body is empty"}`)
	}
	return string(body), true, nil
}

var errBodyTooLarge = errors.New("request body is too large")

func readBody(r *http.Request) ([]byte, error) {
	if r.ContentLength > maxBodyLen {
		return nil, errBodyTooLarge
	}
	// One byte more than allowed, to tell a full body from a too-large one.
	body := make([]byte, maxBodyLen+1)
	n, err := io.ReadFull(r.Body, body)
	switch {
	case err == nil:
		return nil, errBodyTooLarge
	case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF):
		return body[:n], nil
	}
	return nil, err
}

func methodNotAllowed(w http.ResponseWriter) error {
	return respondJSON(w, http.StatusMethodNotAllowed, `{"error":"method not allowed"}`)
}

func respondInvalidUser(w http.ResponseWriter) error {
	return respondJSON(w, http.StatusUnauthorized, `{"error":"invalid username or password"}`)
}

func respondUnauthorized(w http.ResponseWriter) error {
	w.Header()["Www-Authenticate"] = bearerChallenge
	return respondJSON(w, http.StatusUnauthorized, `{"error":"authentication required"}`)
}

func respondNoteNotFound(w http.ResponseWriter) error {
	return respondJSON(w, http.StatusNotFound, `{"error":"note not found"}`)
}

func respondTooLarge(w http.ResponseWriter) error {
	return respondJSON(w, http.StatusRequestEntityTooLarge, `{"error":"request body is too large"}`)
}

// The respond functions return an error only so handlers can end with
// "return respond...". Write errors are dropped: they mean the client went
// away, and once the status line is out a 500 can't be sent anyway.

// respondJSON sends a fixed JSON body. net/http adds Content-Length itself
// for bodies this small.
func respondJSON(w http.ResponseWriter, status int, body string) error {
	w.Header()["Content-Type"] = jsonContentType
	w.WriteHeader(status)
	io.WriteString(w, body)
	return nil
}

var bufferPool = sync.Pool{New: func() any { return new(bytes.Buffer) }}

// respondValue sends value as the JSON body.
func respondValue(w http.ResponseWriter, status int, value any) error {
	buf := bufferPool.Get().(*bytes.Buffer)
	defer func() {
		buf.Reset()
		bufferPool.Put(buf)
	}()

	encoder := json.NewEncoder(buf)
	// The Zig and Rust servers don't escape <, > and &, so neither does this one.
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(value); err != nil {
		return err
	}
	body := bytes.TrimSuffix(buf.Bytes(), []byte("\n")) // Encode adds a newline

	h := w.Header()
	h["Content-Type"] = jsonContentType
	h["Content-Length"] = []string{strconv.Itoa(len(body))}
	w.WriteHeader(status)
	w.Write(body)
	return nil
}
