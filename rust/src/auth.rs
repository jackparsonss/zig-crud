//! Argon2id password hashing, interchangeable with the Zig and Go servers.
//!
//! The parameters are OWASP's recommendation (19 MiB, 2 passes, 1 lane), the
//! same as Zig's `.owasp_2id`. Salt and hash lengths match Zig's defaults, and
//! hashes are stored as PHC strings, so any of the servers can verify a
//! password that another one hashed.

use argon2::{
    Algorithm, Argon2, Params, PasswordHash, PasswordHasher, PasswordVerifier, Version,
};

const MEMORY_KIB: u32 = 19 * 1024;
const PASSES: u32 = 2;
const LANES: u32 = 1;
const SALT_LEN: usize = 32;
const HASH_LEN: usize = 32;

type Error = Box<dyn std::error::Error + Send + Sync>;

fn argon2() -> Argon2<'static> {
    let params =
        Params::new(MEMORY_KIB, PASSES, LANES, Some(HASH_LEN)).expect("valid Argon2 parameters");
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
}

pub fn hash_password(password: &str) -> Result<String, Error> {
    let mut salt = [0u8; SALT_LEN];
    getrandom::fill(&mut salt)?;
    let hash = argon2()
        .hash_password_with_salt(password.as_bytes(), &salt)
        .map_err(|err| err.to_string())?;
    Ok(hash.to_string())
}

/// Checks `password` using the parameters stored in the PHC string.
pub fn verify_password(password_hash: &str, password: &str) -> bool {
    let Ok(parsed) = PasswordHash::new(password_hash) else {
        return false;
    };
    argon2()
        .verify_password(password.as_bytes(), &parsed)
        .is_ok()
}
