package main

import (
	"errors"
	"testing"
)

func TestVerifyReturnsTheClaimsOfAnIssuedToken(t *testing.T) {
	token, err := issueToken([]byte("secret"), "alice", 1000)
	if err != nil {
		t.Fatal(err)
	}
	claims, err := verifyToken([]byte("secret"), token, 1001)
	if err != nil {
		t.Fatal(err)
	}
	if claims.Sub != "alice" || claims.Iat != 1000 || claims.Exp != 1000+tokenLifetimeSeconds {
		t.Fatalf("got %+v", claims)
	}
}

func TestVerifyRejectsAWrongSecretAndAnExpiredToken(t *testing.T) {
	token, err := issueToken([]byte("secret"), "alice", 1000)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := verifyToken([]byte("other"), token, 1001); !errors.Is(err, errInvalidToken) {
		t.Fatalf("wrong secret: got %v", err)
	}
	if _, err := verifyToken([]byte("secret"), token, 1000+tokenLifetimeSeconds); !errors.Is(err, errExpiredToken) {
		t.Fatalf("expired: got %v", err)
	}
}
