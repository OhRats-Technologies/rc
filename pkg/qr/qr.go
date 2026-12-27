package qr

import "errors"

// ErrTooLong is returned when input exceeds version 10 byte-mode capacity at ECC Level M.
var ErrTooLong = errors.New("QR payload exceeds maximum length")

// Code holds a finalized QR symbol matrix.
type Code struct {
	Version int
	Size    int
	modules []bool // row-major, true = dark
}

// Encode builds a QR Code in byte mode with ECC Level M and optimal mask selection.
func Encode(content string) (*Code, error) {
	data := []byte(content)
	spec, ok := selectVersion(len(data))
	if !ok {
		return nil, ErrTooLong
	}
	codewords := buildCodewords(spec, data)
	base := newMatrix(spec.size)
	placeFunctionPatterns(base, spec)
	placeDataBits(base, spec, codewords)

	bestMask := 0
	bestPenalty := -1
	var best *Code
	for mask := 0; mask < 8; mask++ {
		candidate := applyMask(base, mask)
		writeFormatInfo(candidate, mask)
		if spec.version >= 7 {
			writeVersionInfo(candidate, spec.version)
		}
		penalty := scoreMask(candidate)
		if bestPenalty < 0 || penalty < bestPenalty {
			bestPenalty = penalty
			bestMask = mask
			best = candidate
		}
	}
	_ = bestMask
	best.Version = spec.version
	return best, nil
}

// At reports whether module (x, y) is dark. Coordinates outside the matrix are light.
func (c *Code) At(x, y int) bool {
	if x < 0 || y < 0 || x >= c.Size || y >= c.Size {
		return false
	}
	return c.modules[y*c.Size+x]
}

type bitMatrix struct {
	size     int
	modules  []bool
	reserved []bool
}

func newMatrix(size int) *bitMatrix {
	return &bitMatrix{
		size:     size,
		modules:  make([]bool, size*size),
		reserved: make([]bool, size*size),
	}
}

func (m *bitMatrix) set(x, y int, dark, reserve bool) {
	if x < 0 || y < 0 || x >= m.size || y >= m.size {
		return
	}
	idx := y*m.size + x
	m.modules[idx] = dark
	if reserve {
		m.reserved[idx] = true
	}
}

func placeFunctionPatterns(m *bitMatrix, spec versionSpec) {
	placeFinder(m, 0, 0)
	placeFinder(m, spec.size-7, 0)
	placeFinder(m, 0, spec.size-7)
	for i := 8; i < spec.size-8; i++ {
		dark := i%2 == 0
		m.set(i, 6, dark, true)
		m.set(6, i, dark, true)
	}
	for _, cy := range spec.alignCenters {
		for _, cx := range spec.alignCenters {
			// Skip only the three alignment centers that sit inside finder patterns.
			if (cx < 9 && cy < 9) || (cx < 9 && cy >= spec.size-8) || (cx >= spec.size-8 && cy < 9) {
				continue
			}
			placeAlignment(m, cx, cy)
		}
	}
	// Reserve format info strips and dark module.
	for i := 0; i < 9; i++ {
		if i != 6 {
			m.set(8, i, false, true)
			m.set(i, 8, false, true)
		}
	}
	for i := 0; i < 8; i++ {
		m.set(spec.size-1-i, 8, false, true)
		m.set(8, spec.size-1-i, false, true)
	}
	m.set(8, spec.size-8, true, true)
	if spec.version >= 7 {
		for i := 0; i < 6; i++ {
			for j := 0; j < 3; j++ {
				m.set(i, spec.size-11+j, false, true)
				m.set(spec.size-11+j, i, false, true)
			}
		}
	}
}

func placeFinder(m *bitMatrix, ox, oy int) {
	for dy := -1; dy <= 7; dy++ {
		for dx := -1; dx <= 7; dx++ {
			x, y := ox+dx, oy+dy
			if x < 0 || y < 0 || x >= m.size || y >= m.size {
				continue
			}
			inSquare := dx >= 0 && dx <= 6 && dy >= 0 && dy <= 6
			outer := dx == 0 || dx == 6 || dy == 0 || dy == 6
			inner := dx >= 2 && dx <= 4 && dy >= 2 && dy <= 4
			m.set(x, y, inSquare && (outer || inner), true)
		}
	}
}

func placeAlignment(m *bitMatrix, cx, cy int) {
	for dy := -2; dy <= 2; dy++ {
		for dx := -2; dx <= 2; dx++ {
			dark := max(abs(dx), abs(dy)) != 1
			m.set(cx+dx, cy+dy, dark, true)
		}
	}
}

func buildCodewords(spec versionSpec, data []byte) []byte {
	countBits := 8
	if spec.version >= 10 {
		countBits = 16
	}
	bits := make([]byte, 0, spec.dataCodewords)
	var cur byte
	bitLen := 0
	appendBits := func(val, n int) {
		for i := n - 1; i >= 0; i-- {
			cur = (cur << 1) | byte((val>>i)&1)
			bitLen++
			if bitLen == 8 {
				bits = append(bits, cur)
				cur, bitLen = 0, 0
			}
		}
	}
	appendBits(0b0100, 4) // byte mode
	appendBits(len(data), countBits)
	for _, b := range data {
		appendBits(int(b), 8)
	}
	rem := spec.dataCodewords*8 - (len(bits)*8 + bitLen)
	if rem > 4 {
		rem = 4
	}
	appendBits(0, rem)
	if bitLen > 0 {
		appendBits(0, 8-bitLen)
	}
	for i := 0; len(bits) < spec.dataCodewords; i++ {
		if i%2 == 0 {
			bits = append(bits, 0xec)
		} else {
			bits = append(bits, 0x11)
		}
	}
	return interleaveBlocks(spec, bits)
}

func interleaveBlocks(spec versionSpec, data []byte) []byte {
	totalBlocks := spec.g1Blocks + spec.g2Blocks
	dataBlocks := make([][]byte, totalBlocks)
	ecBlocks := make([][]byte, totalBlocks)
	offset := 0
	maxData := 0
	for i := 0; i < totalBlocks; i++ {
		size := spec.g1Data
		if i >= spec.g1Blocks {
			size = spec.g2Data
		}
		if size > maxData {
			maxData = size
		}
		dataBlocks[i] = data[offset : offset+size]
		ecBlocks[i] = rsCompute(dataBlocks[i], spec.ecPerBlock)
		offset += size
	}
	out := make([]byte, 0, spec.totalCodeword)
	for i := 0; i < maxData; i++ {
		for _, blk := range dataBlocks {
			if i < len(blk) {
				out = append(out, blk[i])
			}
		}
	}
	for i := 0; i < spec.ecPerBlock; i++ {
		for _, blk := range ecBlocks {
			out = append(out, blk[i])
		}
	}
	return out
}

func placeDataBits(m *bitMatrix, spec versionSpec, codewords []byte) {
	totalBits := len(codewords) * 8
	bitIdx := 0
	up := true
	for x := spec.size - 1; x >= 1; x -= 2 {
		if x == 6 {
			x--
		}
		for i := 0; i < spec.size; i++ {
			y := spec.size - 1 - i
			if !up {
				y = i
			}
			for dx := 0; dx < 2; dx++ {
				cx := x - dx
				if m.reserved[y*spec.size+cx] {
					continue
				}
				dark := false
				if bitIdx < totalBits {
					dark = (codewords[bitIdx/8]>>(7-bitIdx%8))&1 != 0
					bitIdx++
				}
				m.modules[y*spec.size+cx] = dark
			}
		}
		up = !up
	}
}

func abs(v int) int {
	if v < 0 {
		return -v
	}
	return v
}
