//! A small HS256 JWT, step for step the same as the Zig server's jwt.zig, so
//! the servers accept each other's tokens.

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use hmac::{Hmac, KeyInit, Mac};
use serde::{Deserialize, Serialize};
use sha2::Sha256;

pub const TOKEN_LIFETIME_SECONDS: i64 = 60 * 60;

const JWT_HEADER: &str = r#"{"alg":"HS256","typ":"JWT"}"#;
const SIGNATURE_LEN: usize = 32;

type HmacSha256 = Hmac<Sha256>;

#[derive(Serialize, Deserialize)]
pub struct Claims {
    pub sub: String,
    pub iat: i64,
    pub exp: i64,
}

#[derive(Deserialize)]
struct Header<'a> {
    alg: &'a str,
    typ: &'a str,
}

#[derive(Debug, PartialEq, Eq)]
pub enum TokenError {
    Invalid,
    Expired,
}

pub fn issue_token(
    secret: &[u8],
    username: &str,
    now: i64,
) -> Result<String, serde_json::Error> {
    let payload = serde_json::to_vec(&Claims {
        sub: username.to_owned(),
        iat: now,
        exp: now + TOKEN_LIFETIME_SECONDS,
    })?;

    let mut token = URL_SAFE_NO_PAD.encode(JWT_HEADER);
    token.push('.');
    URL_SAFE_NO_PAD.encode_string(payload, &mut token);

    let signature = mac(secret, token.as_bytes()).finalize().into_bytes();
    token.push('.');
    URL_SAFE_NO_PAD.encode_string(signature, &mut token);
    Ok(token)
}

/// Checks the token's signature, header and expiry and returns its claims.
pub fn verify_token(secret: &[u8], token: &str, now: i64) -> Result<Claims, TokenError> {
    use TokenError::{Expired, Invalid};

    let (signing_input, encoded_signature) = token.rsplit_once('.').ok_or(Invalid)?;
    let (encoded_header, encoded_payload) = signing_input.split_once('.').ok_or(Invalid)?;
    if encoded_payload.contains('.')
        || encoded_header.is_empty()
        || encoded_payload.is_empty()
        || encoded_signature.is_empty()
    {
        return Err(Invalid);
    }

    let mut signature = [0u8; SIGNATURE_LEN];
    let signature_len = URL_SAFE_NO_PAD
        .decode_slice(encoded_signature, &mut signature)
        .map_err(|_| Invalid)?;
    if signature_len != SIGNATURE_LEN {
        return Err(Invalid);
    }
    // verify_slice compares in constant time.
    mac(secret, signing_input.as_bytes())
        .verify_slice(&signature)
        .map_err(|_| Invalid)?;

    let header_json = URL_SAFE_NO_PAD.decode(encoded_header).map_err(|_| Invalid)?;
    let header: Header = serde_json::from_slice(&header_json).map_err(|_| Invalid)?;
    if header.alg != "HS256" || header.typ != "JWT" {
        return Err(Invalid);
    }

    let payload_json = URL_SAFE_NO_PAD.decode(encoded_payload).map_err(|_| Invalid)?;
    let claims: Claims = serde_json::from_slice(&payload_json).map_err(|_| Invalid)?;
    if claims.sub.is_empty() || claims.iat < 0 || claims.exp < claims.iat {
        return Err(Invalid);
    }
    if claims.exp <= now {
        return Err(Expired);
    }
    Ok(claims)
}

fn mac(secret: &[u8], data: &[u8]) -> HmacSha256 {
    let mut mac = HmacSha256::new_from_slice(secret).expect("HMAC takes a key of any length");
    mac.update(data);
    mac
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn verify_returns_the_claims_of_an_issued_token() {
        let token = issue_token(b"secret", "alice", 1000).unwrap();
        let claims = verify_token(b"secret", &token, 1001).unwrap();
        assert_eq!(claims.sub, "alice");
        assert_eq!(claims.iat, 1000);
        assert_eq!(claims.exp, 1000 + TOKEN_LIFETIME_SECONDS);
    }

    #[test]
    fn verify_rejects_a_wrong_secret_and_an_expired_token() {
        let token = issue_token(b"secret", "alice", 1000).unwrap();
        assert_eq!(
            verify_token(b"other", &token, 1001).err(),
            Some(TokenError::Invalid)
        );
        assert_eq!(
            verify_token(b"secret", &token, 1000 + TOKEN_LIFETIME_SECONDS).err(),
            Some(TokenError::Expired)
        );
    }
}
