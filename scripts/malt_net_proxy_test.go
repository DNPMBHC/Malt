// SPDX-License-Identifier: GPL-3.0-or-later
package main

import (
	"bytes"
	"encoding/binary"
	"sync"
	"testing"
	"time"
)

func TestParseTCPWScale(t *testing.T) {
	// MSS (4B) + NOP (1B) + WScale=8 (3B)
	opts := []byte{2, 4, 0x05, 0xb4, 1, 3, 3, 8}
	shift, ok := parseTCPWScale(opts)
	if !ok || shift != 8 {
		t.Fatalf("expected (8, true), got (%d, %v)", shift, ok)
	}

	// Shift > 14 must clamp to RFC 7323 maximum (14)
	clampOpts := []byte{3, 3, 20}
	shift, ok = parseTCPWScale(clampOpts)
	if !ok || shift != 14 {
		t.Fatalf("expected clamped (14, true), got (%d, %v)", shift, ok)
	}

	// Absent WScale option
	noWS := []byte{2, 4, 0x05, 0xb4, 1, 1, 4, 2}
	if _, ok := parseTCPWScale(noWS); ok {
		t.Fatalf("expected ok=false when WScale option absent")
	}

	// Truncated / malformed option must not panic
	if _, ok := parseTCPWScale([]byte{3, 3, 7}[:2]); ok {
		t.Fatalf("expected ok=false on truncated option")
	}
}

func TestBuildSynAckOptionsAlignment(t *testing.T) {
	withWS := buildSynAckOptions(true)
	if len(withWS)%4 != 0 {
		t.Fatalf("SYN-ACK options with WScale must be 4-byte aligned, got len=%d", len(withWS))
	}
	shift, ok := parseTCPWScale(withWS)
	if !ok || shift != tcpLocalWScale {
		t.Fatalf("round-trip WScale failed: got (%d, %v), want (%d, true)", shift, ok, tcpLocalWScale)
	}

	withoutWS := buildSynAckOptions(false)
	if len(withoutWS) != 4 {
		t.Fatalf("expected 4-byte MSS-only options, got len=%d", len(withoutWS))
	}
	if _, ok := parseTCPWScale(withoutWS); ok {
		t.Fatalf("unexpected WScale when disabled")
	}
}

func TestBuildTCPEtherFrameWithOptions(t *testing.T) {
	st := &proxyState{txCh: make(chan []byte, 4)}
	dstMAC := [6]byte{0x52, 0x54, 0x08, 0x29, 0x21, 0x86}
	opts := buildSynAckOptions(true)
	frame := st.buildTCPEtherFrame(dstMAC, gwIP, guestIP, 5201, 50000, 100, 200, tcpFlagSYN|tcpFlagACK, 65535, opts, nil)

	expectedLen := 14 + 20 + 20 + len(opts)
	if len(frame) != expectedLen {
		t.Fatalf("unexpected frame length: got %d, want %d", len(frame), expectedLen)
	}
	if !bytes.Equal(frame[0:6], dstMAC[:]) {
		t.Fatalf("destination MAC mismatch")
	}
	tcpHdr := frame[34:]
	dataOffsetBytes := int((tcpHdr[12] >> 4) * 4)
	if dataOffsetBytes != 20+len(opts) {
		t.Fatalf("TCP data offset mismatch: got %d, want %d", dataOffsetBytes, 20+len(opts))
	}
	if binary.BigEndian.Uint16(tcpHdr[14:16]) != 65535 {
		t.Fatalf("advertised window mismatch")
	}
	// Verify L4 checksum validates to 0
	if csum := l4Checksum(gwIP, guestIP, 6, tcpHdr); csum != 0 {
		t.Fatalf("TCP checksum invalid: got 0x%04x, want 0", csum)
	}
}

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.buf.Write(p)
}

func (s *syncBuffer) Len() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.buf.Len()
}

func (s *syncBuffer) Bytes() []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	cp := make([]byte, s.buf.Len())
	copy(cp, s.buf.Bytes())
	return cp
}

func TestPriorityLanePreemptsBulkTCP(t *testing.T) {
	st := &proxyState{
		hiTxCh: make(chan []byte, 16),
		txCh:   make(chan []byte, 16),
		doneCh: make(chan struct{}),
	}

	bulkFrame := bytes.Repeat([]byte{0xBB}, 120)
	prioFrame := bytes.Repeat([]byte{0xAA}, 64)
	for i := 0; i < 4; i++ {
		st.enqueue(bulkFrame)
	}
	for i := 0; i < 3; i++ {
		st.enqueuePriority(prioFrame)
	}

	var out syncBuffer
	done := make(chan struct{})
	go func() {
		runTxWriter(st, &out)
		close(done)
	}()

	expectedBytes := 3*(4+len(prioFrame)) + 4*(4+len(bulkFrame))
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && out.Len() < expectedBytes {
		time.Sleep(time.Millisecond)
	}
	close(st.doneCh)
	<-done

	raw := out.Bytes()
	var markers []byte
	for off := 0; off+4 <= len(raw); {
		n := int(binary.BigEndian.Uint32(raw[off : off+4]))
		off += 4
		if off+n > len(raw) {
			t.Fatalf("truncated framed packet: off=%d n=%d total=%d", off, n, len(raw))
		}
		markers = append(markers, raw[off])
		off += n
	}
	if len(markers) != 7 {
		t.Fatalf("expected 7 total frames flushed, got %d", len(markers))
	}
	for i := 0; i < 3; i++ {
		if markers[i] != 0xAA {
			t.Fatalf("expected priority frame 0xAA at index %d before bulk TCP, got 0x%02x (order=%x)", i, markers[i], markers)
		}
	}
}

func TestEnqueueIgnoresFramesAfterClosed(t *testing.T) {
	st := &proxyState{
		hiTxCh: make(chan []byte, 4),
		txCh:   make(chan []byte, 4),
		doneCh: make(chan struct{}),
		closed: 1,
	}
	st.enqueuePriority(make([]byte, 64))
	st.enqueue(make([]byte, 64))
	if len(st.hiTxCh) != 0 || len(st.txCh) != 0 {
		t.Fatalf("closed proxyState must drop frames without blocking")
	}
}
