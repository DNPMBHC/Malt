// SPDX-License-Identifier: GPL-3.0-or-later
package main

import (
	"bytes"
	"encoding/binary"
	"testing"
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
