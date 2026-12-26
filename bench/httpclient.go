package main

import (
	"bufio"
	"bytes"
	"errors"
	"io"
	"net"
	"strconv"
	"time"
)

// httpConn is a minimal HTTP/1.1 client over one keep-alive connection. It
// writes prebuilt request bytes and reads just enough of the response to get
// the status and skip the body. net/http's client allocates and locks per
// request, which at tens of thousands of requests a second would make the
// load generator, not the server, the bottleneck.
type httpConn struct {
	addr string
	conn net.Conn
	r    *bufio.Reader
}

var errMalformed = errors.New("malformed response")

// roundTrip sends req and returns the response status. Any error closes the
// connection; the next call reconnects.
func (c *httpConn) roundTrip(req []byte, deadline time.Time) (int, error) {
	if c.conn == nil {
		dialer := net.Dialer{Deadline: deadline}
		conn, err := dialer.Dial("tcp", c.addr)
		if err != nil {
			return 0, &connectError{err}
		}
		c.conn = conn
		if c.r == nil {
			c.r = bufio.NewReaderSize(conn, 16<<10)
		} else {
			c.r.Reset(conn)
		}
	}

	if err := c.conn.SetDeadline(deadline); err != nil {
		c.close()
		return 0, err
	}
	if _, err := c.conn.Write(req); err != nil {
		c.close()
		return 0, err
	}
	status, keepAlive, err := readResponse(c.r)
	if err != nil {
		c.close()
		return 0, err
	}
	if !keepAlive {
		c.close()
	}
	return status, nil
}

func (c *httpConn) close() {
	if c.conn != nil {
		c.conn.Close()
		c.conn = nil
	}
}

type connectError struct{ err error }

func (e *connectError) Error() string { return "connect: " + e.err.Error() }
func (e *connectError) Unwrap() error { return e.err }

func readResponse(r *bufio.Reader) (status int, keepAlive bool, err error) {
	line, err := r.ReadSlice('\n')
	if err != nil {
		return 0, false, err
	}
	// "HTTP/1.1 200 OK\r\n"
	if len(line) < 12 || !bytes.HasPrefix(line, []byte("HTTP/1.")) {
		return 0, false, errMalformed
	}
	status, err = strconv.Atoi(string(line[9:12]))
	if err != nil {
		return 0, false, errMalformed
	}
	keepAlive = line[7] == '1'

	contentLength := -1
	chunked := false
	for {
		line, err = r.ReadSlice('\n')
		if err != nil {
			return 0, false, err
		}
		if len(line) <= 2 {
			break
		}
		name, value, ok := bytes.Cut(line, []byte(":"))
		if !ok {
			return 0, false, errMalformed
		}
		value = bytes.TrimSpace(value)
		switch {
		case bytes.EqualFold(name, []byte("content-length")):
			contentLength, err = strconv.Atoi(string(value))
			if err != nil {
				return 0, false, errMalformed
			}
		case bytes.EqualFold(name, []byte("transfer-encoding")):
			chunked = bytes.EqualFold(value, []byte("chunked"))
		case bytes.EqualFold(name, []byte("connection")):
			if bytes.EqualFold(value, []byte("close")) {
				keepAlive = false
			} else if bytes.EqualFold(value, []byte("keep-alive")) {
				keepAlive = true
			}
		}
	}

	switch {
	case chunked:
		err = discardChunked(r)
	case contentLength >= 0:
		_, err = r.Discard(contentLength)
	default:
		_, err = io.Copy(io.Discard, r)
		keepAlive = false
	}
	return status, keepAlive, err
}

func discardChunked(r *bufio.Reader) error {
	for {
		line, err := r.ReadSlice('\n')
		if err != nil {
			return err
		}
		sizeText, _, _ := bytes.Cut(bytes.TrimSpace(line), []byte(";"))
		size, err := strconv.ParseInt(string(sizeText), 16, 64)
		if err != nil {
			return errMalformed
		}
		if size == 0 {
			// Trailers, then the blank line that ends the message.
			for {
				line, err := r.ReadSlice('\n')
				if err != nil {
					return err
				}
				if len(line) <= 2 {
					return nil
				}
			}
		}
		if _, err := r.Discard(int(size) + 2); err != nil {
			return err
		}
	}
}
