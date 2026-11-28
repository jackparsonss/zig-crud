package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
)

// A dependency-free HS256 JWT, step for step the same as the Zig server's
// jwt.zig, so the servers accept each other's tokens.

const tokenLifetimeSeconds int64 = 60 * 60

const jwtHeader = `{"alg":"HS256","typ":"JWT"}`

var base64URL = base64.RawURLEncoding

var (
	errInvalidToken = errors.New("invalid token")
	errExpiredToken = errors.New("expired token")
)

type Claims struct {
	Sub string `json:"sub"`
	Iat int64  `json:"iat"`
	Exp int64  `json:"exp"`
}

type jwtHeaderFields struct {
	Alg string `json:"alg"`
	Typ string `json:"typ"`
}

func issueToken(secret []byte, username string, now int64) (string, error) {
	payload, err := json.Marshal(Claims{Sub: username, Iat: now, Exp: now + tokenLifetimeSeconds})
	if err != nil {
		return "", err
	}

	signingInput := base64URL.EncodeToString([]byte(jwtHeader)) + "." + base64URL.EncodeToString(payload)
	mac := hmac.New(sha256.New, secret)
	mac.Write([]byte(signingInput))
	return signingInput + "." + base64URL.EncodeToString(mac.Sum(nil)), nil
}

// verifyToken checks token's signature, header and expiry and returns its
// claims.
func verifyToken(secret []byte, token string, now int64) (Claims, error) {
	encodedHeader, rest, ok := strings.Cut(token, ".")
	if !ok {
		return Claims{}, errInvalidToken
	}
	encodedPayload, encodedSignature, ok := strings.Cut(rest, ".")
	if !ok || strings.Contains(encodedSignature, ".") {
		return Claims{}, errInvalidToken
	}
	if encodedHeader == "" || encodedPayload == "" || encodedSignature == "" {
		return Claims{}, errInvalidToken
	}

	if base64URL.DecodedLen(len(encodedSignature)) != sha256.Size {
		return Claims{}, errInvalidToken
	}
	signature, err := base64URL.DecodeString(encodedSignature)
	if err != nil {
		return Claims{}, errInvalidToken
	}

	mac := hmac.New(sha256.New, secret)
	mac.Write([]byte(token[:len(encodedHeader)+1+len(encodedPayload)]))
	if !hmac.Equal(mac.Sum(nil), signature) {
		return Claims{}, errInvalidToken
	}

	headerJSON, err := base64URL.DecodeString(encodedHeader)
	if err != nil {
		return Claims{}, errInvalidToken
	}
	var header jwtHeaderFields
	if err := json.Unmarshal(headerJSON, &header); err != nil {
		return Claims{}, errInvalidToken
	}
	if header.Alg != "HS256" || header.Typ != "JWT" {
		return Claims{}, errInvalidToken
	}

	payloadJSON, err := base64URL.DecodeString(encodedPayload)
	if err != nil {
		return Claims{}, errInvalidToken
	}
	var claims Claims
	if err := json.Unmarshal(payloadJSON, &claims); err != nil {
		return Claims{}, errInvalidToken
	}
	if claims.Sub == "" || claims.Iat < 0 || claims.Exp < claims.Iat {
		return Claims{}, errInvalidToken
	}
	if claims.Exp <= now {
		return Claims{}, errExpiredToken
	}
	return claims, nil
}
