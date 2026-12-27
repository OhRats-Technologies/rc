package qr

import (
	"strings"
	"testing"
)

func TestVersionDataCapacityMatchesMatrix(t *testing.T) {
	for _, spec := range versionSpecs {
		m := newMatrix(spec.size)
		placeFunctionPatterns(m, spec)
		free := 0
		for _, r := range m.reserved {
			if !r {
				free++
			}
		}
		want := spec.totalCodeword*8 + spec.remainderBits
		if free != want {
			t.Fatalf("version %d: free modules = %d, want %d", spec.version, free, want)
		}
	}
}

func TestBCHFormatAndVersionInfo(t *testing.T) {
	// ISO/IEC 18004 Annex C: ECC Level M, mask 0 -> 0b101010000010010 (0x5412).
	if got := bchFormatInfo(0); got != 0x5412 {
		t.Fatalf("format(M,0) = 0x%x, want 0x5412", got)
	}
	// ISO/IEC 18004 Annex D: version 7 -> 0x07c94.
	if got := bchVersionInfo(7); got != 0x07c94 {
		t.Fatalf("version(7) = 0x%x, want 0x07c94", got)
	}
}

func TestReedSolomonZeroSyndrome(t *testing.T) {
	data := []byte("https://rc.ohrats.party/qr/enroll/abc123")
	ec := rsCompute(data, 18)
	full := append(append([]byte{}, data...), ec...)
	for i := 0; i < 18; i++ {
		root := gfExp[i]
		acc := byte(0)
		for _, b := range full {
			acc = gfMul(acc, root) ^ b
		}
		if acc != 0 {
			t.Fatalf("non-zero syndrome at root %d: %d", i, acc)
		}
	}
}

func TestEncodeAndRender(t *testing.T) {
	url := "https://rc.ohrats.party/qr/enroll/0123456789abcdef012345"
	code, err := Encode(url)
	if err != nil {
		t.Fatalf("encode: %v", err)
	}
	if code.Version != 4 || code.Size != 33 {
		t.Fatalf("version=%d size=%d, want 4/33", code.Version, code.Size)
	}
	// Verify all three 7x7 finder outer corners are dark and dark module is set.
	for _, pt := range [][2]int{{0, 0}, {6, 0}, {0, 6}, {3, 3}, {code.Size - 1, 0}, {0, code.Size - 1}, {8, code.Size - 8}} {
		if !code.At(pt[0], pt[1]) {
			t.Fatalf("expected dark module at %v", pt)
		}
	}
	svg := code.RenderSVG(4)
	if !strings.HasPrefix(svg, "<svg ") || !strings.Contains(svg, "<path d=\"M") || !strings.HasSuffix(svg, "</svg>") {
		t.Fatalf("unexpected SVG output: %.120s", svg)
	}
	term := code.RenderTerminal(false)
	if strings.Count(term, "\n") != (code.Size+4+1)/2 {
		t.Fatalf("unexpected terminal line count: %d", strings.Count(term, "\n"))
	}
	ansi := code.RenderTerminal(true)
	if !strings.Contains(ansi, "\x1b[30;47m") || !strings.Contains(ansi, "\x1b[0m") {
		t.Fatal("ANSI output missing color codes")
	}
	// Version 7+ (exercises version info strip).
	longURL := "https://rc.ohrats.party/qr/enroll/" + strings.Repeat("x", 100)
	longCode, err := Encode(longURL)
	if err != nil {
		t.Fatalf("encode long: %v", err)
	}
	if longCode.Version < 7 {
		t.Fatalf("expected version >= 7, got %d", longCode.Version)
	}
	if _, err := Encode(strings.Repeat("x", 300)); err != ErrTooLong {
		t.Fatalf("expected ErrTooLong, got %v", err)
	}
}

func TestRoundTripDecodeAllVersions(t *testing.T) {
	lengths := []int{10, 20, 35, 55, 75, 95, 115, 140, 170, 200}
	for i, n := range lengths {
		want := strings.Repeat("a", n)
		wantVer := i + 1
		code, err := Encode(want)
		if err != nil {
			t.Fatalf("v%d encode len %d: %v", wantVer, n, err)
		}
		if code.Version != wantVer {
			t.Fatalf("len %d got v%d, want v%d", n, code.Version, wantVer)
		}
		spec := versionSpecs[code.Version-1]
		// Read format info from top-left copy and verify ECC M + BCH match.
		fmtBits := 0
		for j := 0; j <= 5; j++ {
			if code.At(8, j) {
				fmtBits |= 1 << j
			}
		}
		if code.At(8, 7) {
			fmtBits |= 1 << 6
		}
		if code.At(8, 8) {
			fmtBits |= 1 << 7
		}
		if code.At(7, 8) {
			fmtBits |= 1 << 8
		}
		for j := 9; j < 15; j++ {
			if code.At(14-j, 8) {
				fmtBits |= 1 << j
			}
		}
		mask := -1
		for m := 0; m < 8; m++ {
			if bchFormatInfo(m) == fmtBits {
				mask = m
				break
			}
		}
		if mask < 0 {
			t.Fatalf("v%d: invalid format info 0x%x", wantVer, fmtBits)
		}
		// Verify second format info copy matches identically.
		fmtBits2 := 0
		for j := 0; j < 8; j++ {
			if code.At(code.Size-1-j, 8) {
				fmtBits2 |= 1 << j
			}
		}
		for j := 8; j < 15; j++ {
			if code.At(8, code.Size-15+j) {
				fmtBits2 |= 1 << j
			}
		}
		if fmtBits2 != fmtBits {
			t.Fatalf("v%d: format info copies differ: 0x%x vs 0x%x", wantVer, fmtBits, fmtBits2)
		}
		// Rebuild reserved mask and extract raw codewords in zigzag order.
		m := newMatrix(spec.size)
		placeFunctionPatterns(m, spec)
		totalBits := spec.totalCodeword * 8
		cw := make([]byte, spec.totalCodeword)
		bitIdx := 0
		up := true
		for x := spec.size - 1; x >= 1; x -= 2 {
			if x == 6 {
				x--
			}
			for k := 0; k < spec.size; k++ {
				y := spec.size - 1 - k
				if !up {
					y = k
				}
				for dx := 0; dx < 2; dx++ {
					cx := x - dx
					if m.reserved[y*spec.size+cx] || bitIdx >= totalBits {
						continue
					}
					bit := code.At(cx, y)
					if maskBit(mask, cx, y) {
						bit = !bit
					}
					if bit {
						cw[bitIdx/8] |= 1 << (7 - bitIdx%8)
					}
					bitIdx++
				}
			}
			up = !up
		}
		// De-interleave data and EC blocks and verify zero RS syndrome on every block.
		totalBlocks := spec.g1Blocks + spec.g2Blocks
		dataBlocks := make([][]byte, totalBlocks)
		ecBlocks := make([][]byte, totalBlocks)
		maxData := spec.g1Data
		if spec.g2Data > maxData {
			maxData = spec.g2Data
		}
		for b := 0; b < totalBlocks; b++ {
			sz := spec.g1Data
			if b >= spec.g1Blocks {
				sz = spec.g2Data
			}
			dataBlocks[b] = make([]byte, 0, sz)
			ecBlocks[b] = make([]byte, 0, spec.ecPerBlock)
		}
		pos := 0
		for col := 0; col < maxData; col++ {
			for b := 0; b < totalBlocks; b++ {
				sz := spec.g1Data
				if b >= spec.g1Blocks {
					sz = spec.g2Data
				}
				if col < sz {
					dataBlocks[b] = append(dataBlocks[b], cw[pos])
					pos++
				}
			}
		}
		for col := 0; col < spec.ecPerBlock; col++ {
			for b := 0; b < totalBlocks; b++ {
				ecBlocks[b] = append(ecBlocks[b], cw[pos])
				pos++
			}
		}
		var stream []byte
		for b := 0; b < totalBlocks; b++ {
			full := append(append([]byte{}, dataBlocks[b]...), ecBlocks[b]...)
			for r := 0; r < spec.ecPerBlock; r++ {
				root := gfExp[r]
				acc := byte(0)
				for _, bt := range full {
					acc = gfMul(acc, root) ^ bt
				}
				if acc != 0 {
					t.Fatalf("v%d block %d root %d: non-zero RS syndrome %d", wantVer, b, r, acc)
				}
			}
			stream = append(stream, dataBlocks[b]...)
		}
		// Decode byte-mode header and payload.
		readBits := func(offset, count int) int {
			val := 0
			for b := 0; b < count; b++ {
				idx := offset + b
				val = (val << 1) | int((stream[idx/8]>>(7-idx%8))&1)
			}
			return val
		}
		if mode := readBits(0, 4); mode != 0b0100 {
			t.Fatalf("v%d: mode = %04b, want 0100", wantVer, mode)
		}
		countBits := 8
		if wantVer >= 10 {
			countBits = 16
		}
		gotLen := readBits(4, countBits)
		if gotLen != len(want) {
			t.Fatalf("v%d: decoded len = %d, want %d", wantVer, gotLen, len(want))
		}
		got := make([]byte, gotLen)
		for b := 0; b < gotLen; b++ {
			got[b] = byte(readBits(4+countBits+b*8, 8))
		}
		if string(got) != want {
			t.Fatalf("v%d: decoded payload mismatch", wantVer)
		}
	}
}
