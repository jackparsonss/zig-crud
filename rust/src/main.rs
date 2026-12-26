//! The notes API with the same endpoints, status codes and JSON bodies as the
//! Zig and Go servers in this repository.

mod auth;
mod jwt;

use std::{
    convert::Infallible,
    env,
    net::SocketAddr,
    sync::Arc,
    time::{SystemTime, UNIX_EPOCH},
};

use bytes::Bytes;
use deadpool_postgres::{Manager, ManagerConfig, Pool, RecyclingMethod};
use http_body_util::{BodyExt, Full, LengthLimitError, Limited};
use hyper::{
    HeaderMap, Method, Request, Response, StatusCode,
    body::{Body as _, Incoming},
    header::{self, HeaderValue},
    server::conn::http1,
    service::service_fn,
};
use hyper_util::rt::TokioIo;
use serde::{Deserialize, Serialize};
use tokio::net::TcpListener;
use tokio_postgres::types::ToSql;

/// The largest request body any endpoint accepts.
const MAX_BODY_LEN: usize = 1024;

const CREATE_NOTES_TABLE: &str = "CREATE TABLE IF NOT EXISTS notes (
  id SERIAL PRIMARY KEY,
  text text NOT NULL
)";
const CREATE_USERS_TABLE: &str = "CREATE TABLE IF NOT EXISTS users (
  username text PRIMARY KEY,
  password text NOT NULL
)";
const CREATE_USER: &str = "INSERT INTO users (username, password) VALUES ($1, $2)
ON CONFLICT (username) DO NOTHING";
const GET_USER: &str = "SELECT password FROM users WHERE username = $1";
const LIST_NOTES: &str = "SELECT id, text FROM notes ORDER BY id LIMIT 100";
const GET_NOTE: &str = "SELECT id, text FROM notes WHERE id = $1";
const CREATE_NOTE: &str = "INSERT INTO notes (text) VALUES ($1) RETURNING id, text";
const UPDATE_NOTE: &str = "UPDATE notes SET text = $1 WHERE id = $2 RETURNING id, text";
const DELETE_NOTE: &str = "DELETE FROM notes WHERE id = $1";

type Error = Box<dyn std::error::Error + Send + Sync>;
type Res = Response<Full<Bytes>>;

#[derive(Serialize)]
struct Note {
    id: i32,
    text: String,
}

#[derive(Deserialize)]
struct Credentials {
    username: String,
    password: String,
}

struct App {
    pool: Pool,
    jwt_secret: Vec<u8>,
}

#[tokio::main]
async fn main() -> Result<(), Error> {
    let jwt_secret = env::var("JWT_SECRET").unwrap_or_default();
    if jwt_secret.is_empty() {
        return Err("JWT_SECRET env variable is required".into());
    }
    let host = env::var("HOST").unwrap_or_else(|_| "127.0.0.1".into());
    let port: u16 = env_parse("PORT", 8080)?;
    let db_host = env::var("DB_HOST").unwrap_or_else(|_| "127.0.0.1".into());
    let db_port: u16 = env_parse("DB_PORT", 5432)?;
    let pool_size: usize = env_parse("DB_POOL_SIZE", 64)?;

    let mut pg = tokio_postgres::Config::new();
    pg.host(&db_host)
        .port(db_port)
        .user("postgres")
        .password("postgres")
        .dbname("notes");
    let manager = Manager::from_config(
        pg,
        tokio_postgres::NoTls,
        // Fast only checks that the connection is open when it's handed out
        // again. Verified would run a query each time.
        ManagerConfig {
            recycling_method: RecyclingMethod::Fast,
        },
    );
    let pool = Pool::builder(manager).max_size(pool_size).build()?;

    // Open every pooled connection up front, as pg.zig does, so early requests
    // don't pay for connecting.
    let mut clients = Vec::with_capacity(pool_size);
    for _ in 0..pool_size {
        clients.push(pool.get().await?);
    }
    clients[0].batch_execute(CREATE_NOTES_TABLE).await?;
    clients[0].batch_execute(CREATE_USERS_TABLE).await?;
    drop(clients);

    let app = Arc::new(App {
        pool,
        jwt_secret: jwt_secret.into_bytes(),
    });

    let addr: SocketAddr = format!("{host}:{port}").parse()?;
    let listener = TcpListener::bind(addr).await?;
    println!("Listening on http://{addr}");

    loop {
        let (stream, _) = match listener.accept().await {
            Ok(connection) => connection,
            Err(err) => {
                // For example, out of file descriptors. Back off rather than
                // spinning on the error.
                eprintln!("failed to accept a connection: {err}");
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                continue;
            }
        };
        if let Err(err) = stream.set_nodelay(true) {
            eprintln!("failed to set TCP_NODELAY: {err}");
            continue;
        }

        let app = app.clone();
        tokio::spawn(async move {
            let service = service_fn(move |request| {
                let app = app.clone();
                async move { Ok::<_, Infallible>(handle(&app, request).await) }
            });
            // Errors here are clients going away mid-request; nothing to do.
            let _ = http1::Builder::new()
                .serve_connection(TokioIo::new(stream), service)
                .await;
        });
    }
}

fn env_parse<T: std::str::FromStr>(name: &str, default: T) -> Result<T, Error> {
    match env::var(name) {
        Ok(text) => text
            .parse()
            .map_err(|_| format!("{name} must be a number, got {text:?}").into()),
        Err(_) => Ok(default),
    }
}

async fn handle(app: &App, request: Request<Incoming>) -> Res {
    let method = request.method().clone();
    match route(app, request).await {
        Ok(response) => response,
        Err(err) => {
            eprintln!("failed to serve {method} request: {err}");
            json(
                StatusCode::INTERNAL_SERVER_ERROR,
                r#"{"error":"internal server error"}"#,
            )
        }
    }
}

async fn route(app: &App, request: Request<Incoming>) -> Result<Res, Error> {
    let (parts, body) = request.into_parts();
    // The raw path, without the query string.
    let path = parts.uri.path();

    match path {
        "/user" => {
            return match parts.method {
                Method::POST => create_user(app, body).await,
                _ => Ok(method_not_allowed()),
            };
        }
        "/login" => {
            return match parts.method {
                Method::POST => login(app, body).await,
                _ => Ok(method_not_allowed()),
            };
        }
        _ => {}
    }

    let Some(claims) = authenticate(app, &parts.headers) else {
        return Ok(unauthorized());
    };

    if path == "/whoami" {
        return match parts.method {
            Method::GET => whoami(&claims),
            _ => Ok(method_not_allowed()),
        };
    }

    if path == "/notes" {
        return match parts.method {
            Method::GET => list_notes(app).await,
            Method::POST => create_note(app, body).await,
            _ => Ok(method_not_allowed()),
        };
    }

    if let Some(id_text) = path.strip_prefix("/notes/") {
        let Some(id) = parse_note_id(id_text) else {
            return Ok(json(
                StatusCode::BAD_REQUEST,
                r#"{"error":"invalid note id"}"#,
            ));
        };
        return match parts.method {
            Method::GET => get_note(app, id).await,
            Method::PUT => update_note(app, id, body).await,
            Method::DELETE => delete_note(app, id).await,
            _ => Ok(method_not_allowed()),
        };
    }

    Ok(json(StatusCode::NOT_FOUND, r#"{"error":"not found"}"#))
}

/// Note ids are plain decimal digits that fit the integer column. `parse`
/// alone would also accept a sign.
fn parse_note_id(text: &str) -> Option<i32> {
    if text.is_empty() || !text.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    text.parse().ok()
}

async fn create_user(app: &App, body: Incoming) -> Result<Res, Error> {
    let credentials = match read_credentials(body).await? {
        Ok(credentials) => credentials,
        Err(response) => return Ok(response),
    };

    // Argon2id takes tens of milliseconds of CPU, so it runs on tokio's
    // blocking pool rather than holding up an async worker thread.
    let password = credentials.password;
    let password_hash = tokio::task::spawn_blocking(move || auth::hash_password(&password)).await??;

    let client = app.pool.get().await?;
    let statement = client.prepare_cached(CREATE_USER).await?;
    let inserted = client
        .execute(&statement, &[&credentials.username, &password_hash])
        .await?;
    drop(client);

    if inserted == 0 {
        return Ok(json(
            StatusCode::CONFLICT,
            r#"{"error":"username already exists"}"#,
        ));
    }

    #[derive(Serialize)]
    struct Created<'a> {
        username: &'a str,
    }
    respond_value(
        StatusCode::CREATED,
        &Created {
            username: &credentials.username,
        },
    )
}

async fn login(app: &App, body: Incoming) -> Result<Res, Error> {
    let credentials = match read_credentials(body).await? {
        Ok(credentials) => credentials,
        Err(response) => return Ok(response),
    };

    let password_hash: Option<String> = {
        let client = app.pool.get().await?;
        let statement = client.prepare_cached(GET_USER).await?;
        client
            .query_opt(&statement, &[&credentials.username])
            .await?
            .map(|row| row.get(0))
    };
    let Some(password_hash) = password_hash else {
        return Ok(invalid_user());
    };

    // The database connection is already back in the pool, and the hash runs
    // on the blocking pool.
    let password = credentials.password;
    let valid =
        tokio::task::spawn_blocking(move || auth::verify_password(&password_hash, &password))
            .await?;
    if !valid {
        return Ok(invalid_user());
    }

    let token = jwt::issue_token(&app.jwt_secret, &credentials.username, unix_now())?;

    #[derive(Serialize)]
    struct LoggedIn<'a> {
        token: &'a str,
        token_type: &'a str,
        expires_in: i64,
    }
    respond_value(
        StatusCode::OK,
        &LoggedIn {
            token: &token,
            token_type: "Bearer",
            expires_in: jwt::TOKEN_LIFETIME_SECONDS,
        },
    )
}

/// Reads a `{"username": ..., "password": ...}` body. The inner `Err` is the
/// error response to send when the body is invalid.
async fn read_credentials(body: Incoming) -> Result<Result<Credentials, Res>, Error> {
    let Some(body) = read_body(body).await? else {
        return Ok(Err(too_large()));
    };
    let Ok(credentials) = serde_json::from_slice::<Credentials>(&body) else {
        return Ok(Err(json(
            StatusCode::BAD_REQUEST,
            r#"{"error":"invalid credentials payload"}"#,
        )));
    };
    if credentials.username.is_empty() || credentials.password.is_empty() {
        return Ok(Err(json(
            StatusCode::BAD_REQUEST,
            r#"{"error":"username and password are required"}"#,
        )));
    }
    Ok(Ok(credentials))
}

/// Returns the claims of the caller's token. Needs no database.
fn whoami(claims: &jwt::Claims) -> Result<Res, Error> {
    #[derive(Serialize)]
    struct WhoAmI<'a> {
        username: &'a str,
        issued_at: i64,
        expires_at: i64,
    }
    respond_value(
        StatusCode::OK,
        &WhoAmI {
            username: &claims.sub,
            issued_at: claims.iat,
            expires_at: claims.exp,
        },
    )
}

/// Checks for exactly one `Authorization: Bearer <token>` header holding a
/// valid token.
fn authenticate(app: &App, headers: &HeaderMap) -> Option<jwt::Claims> {
    let mut values = headers.get_all(header::AUTHORIZATION).iter();
    let value = values.next()?;
    if values.next().is_some() {
        return None;
    }

    const PREFIX: &str = "Bearer ";
    let value = value.to_str().ok()?;
    let scheme = value.get(..PREFIX.len())?;
    if !scheme.eq_ignore_ascii_case(PREFIX) || value.len() == PREFIX.len() {
        return None;
    }
    jwt::verify_token(&app.jwt_secret, &value[PREFIX.len()..], unix_now()).ok()
}

async fn list_notes(app: &App) -> Result<Res, Error> {
    let notes: Vec<Note> = {
        let client = app.pool.get().await?;
        let statement = client.prepare_cached(LIST_NOTES).await?;
        client
            .query(&statement, &[])
            .await?
            .iter()
            .map(|row| Note {
                id: row.get(0),
                text: row.get(1),
            })
            .collect()
    };
    respond_value(StatusCode::OK, &notes)
}

async fn get_note(app: &App, id: i32) -> Result<Res, Error> {
    match query_note(app, GET_NOTE, &[&id]).await? {
        Some(note) => respond_value(StatusCode::OK, &note),
        None => Ok(note_not_found()),
    }
}

async fn create_note(app: &App, body: Incoming) -> Result<Res, Error> {
    let text = match read_note_text(body).await? {
        Ok(text) => text,
        Err(response) => return Ok(response),
    };
    let note = query_note(app, CREATE_NOTE, &[&text])
        .await?
        .ok_or("insert returned no row")?;
    respond_value(StatusCode::CREATED, &note)
}

async fn update_note(app: &App, id: i32, body: Incoming) -> Result<Res, Error> {
    let text = match read_note_text(body).await? {
        Ok(text) => text,
        Err(response) => return Ok(response),
    };
    match query_note(app, UPDATE_NOTE, &[&text, &id]).await? {
        Some(note) => respond_value(StatusCode::OK, &note),
        None => Ok(note_not_found()),
    }
}

async fn delete_note(app: &App, id: i32) -> Result<Res, Error> {
    let deleted = {
        let client = app.pool.get().await?;
        let statement = client.prepare_cached(DELETE_NOTE).await?;
        client.execute(&statement, &[&id]).await?
    };
    if deleted == 0 {
        return Ok(note_not_found());
    }
    Ok(json(StatusCode::OK, r#"{"deleted":true}"#))
}

/// Runs a query that returns at most one `id, text` row. The connection goes
/// back to the pool before the response is built.
async fn query_note(
    app: &App,
    sql: &str,
    params: &[&(dyn ToSql + Sync)],
) -> Result<Option<Note>, Error> {
    let client = app.pool.get().await?;
    let statement = client.prepare_cached(sql).await?;
    let row = client.query_opt(&statement, params).await?;
    Ok(row.map(|row| Note {
        id: row.get(0),
        text: row.get(1),
    }))
}

/// Reads a note's raw text body. The inner `Err` is the error response to
/// send when it's empty or too large.
async fn read_note_text(body: Incoming) -> Result<Result<String, Res>, Error> {
    let Some(body) = read_body(body).await? else {
        return Ok(Err(too_large()));
    };
    if body.is_empty() {
        return Ok(Err(json(
            StatusCode::BAD_REQUEST,
            r#"{"error":"request body is empty"}"#,
        )));
    }
    // Postgres rejects text that isn't UTF-8, which is a 500 in the Zig and
    // Go servers. This is the same error, found before the query.
    Ok(Ok(String::from_utf8(body.to_vec())?))
}

/// Returns `None` if the body is larger than `MAX_BODY_LEN`.
async fn read_body(body: Incoming) -> Result<Option<Bytes>, Error> {
    // The lower bound is the Content-Length, when there is one.
    if body.size_hint().lower() > MAX_BODY_LEN as u64 {
        return Ok(None);
    }
    match Limited::new(body, MAX_BODY_LEN).collect().await {
        Ok(collected) => Ok(Some(collected.to_bytes())),
        Err(err) if err.is::<LengthLimitError>() => Ok(None),
        Err(err) => Err(err),
    }
}

fn unix_now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_secs() as i64)
}

fn method_not_allowed() -> Res {
    json(
        StatusCode::METHOD_NOT_ALLOWED,
        r#"{"error":"method not allowed"}"#,
    )
}

fn unauthorized() -> Res {
    let mut response = json(
        StatusCode::UNAUTHORIZED,
        r#"{"error":"authentication required"}"#,
    );
    response
        .headers_mut()
        .insert(header::WWW_AUTHENTICATE, HeaderValue::from_static("Bearer"));
    response
}

fn invalid_user() -> Res {
    json(
        StatusCode::UNAUTHORIZED,
        r#"{"error":"invalid username or password"}"#,
    )
}

fn note_not_found() -> Res {
    json(StatusCode::NOT_FOUND, r#"{"error":"note not found"}"#)
}

fn too_large() -> Res {
    json(
        StatusCode::PAYLOAD_TOO_LARGE,
        r#"{"error":"request body is too large"}"#,
    )
}

/// A response with a fixed JSON body.
fn json(status: StatusCode, body: &'static str) -> Res {
    with_body(status, Bytes::from_static(body.as_bytes()))
}

/// A response with `value` serialized as the JSON body.
fn respond_value<T: Serialize>(status: StatusCode, value: &T) -> Result<Res, Error> {
    Ok(with_body(status, serde_json::to_vec(value)?.into()))
}

fn with_body(status: StatusCode, body: Bytes) -> Res {
    let mut response = Response::new(Full::new(body));
    *response.status_mut() = status;
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json"),
    );
    response
}
