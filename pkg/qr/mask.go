package qr

func applyMask(base *bitMatrix, mask int) *Code {
	code := &Code{
		Size:    base.size,
		modules: make([]bool, len(base.modules)),
	}
	for y := 0; y < base.size; y++ {
		for x := 0; x < base.size; x++ {
			idx := y*base.size + x
			dark := base.modules[idx]
			if !base.reserved[idx] && maskBit(mask, x, y) {
				dark = !dark
			}
			code.modules[idx] = dark
		}
	}
	return code
}

func maskBit(mask, x, y int) bool {
	switch mask {
	case 0:
		return (y+x)%2 == 0
	case 1:
		return y%2 == 0
	case 2:
		return x%3 == 0
	case 3:
		return (y+x)%3 == 0
	case 4:
		return (y/2+x/3)%2 == 0
	case 5:
		return (y*x)%2+(y*x)%3 == 0
	case 6:
		return ((y*x)%2+(y*x)%3)%2 == 0
	default:
		return ((y+x)%2+(y*x)%3)%2 == 0
	}
}

func writeFormatInfo(code *Code, mask int) {
	bits := bchFormatInfo(mask)
	for i := 0; i <= 5; i++ {
		code.set(8, i, (bits>>i)&1 != 0)
	}
	code.set(8, 7, (bits>>6)&1 != 0)
	code.set(8, 8, (bits>>7)&1 != 0)
	code.set(7, 8, (bits>>8)&1 != 0)
	for i := 9; i < 15; i++ {
		code.set(14-i, 8, (bits>>i)&1 != 0)
	}
	for i := 0; i < 8; i++ {
		code.set(code.Size-1-i, 8, (bits>>i)&1 != 0)
	}
	for i := 8; i < 15; i++ {
		code.set(8, code.Size-15+i, (bits>>i)&1 != 0)
	}
	code.set(8, code.Size-8, true)
}

func writeVersionInfo(code *Code, version int) {
	bits := bchVersionInfo(version)
	for i := 0; i < 18; i++ {
		dark := (bits>>i)&1 != 0
		a := code.Size - 11 + i%3
		b := i / 3
		code.set(a, b, dark)
		code.set(b, a, dark)
	}
}

func (c *Code) set(x, y int, dark bool) {
	c.modules[y*c.Size+x] = dark
}

func scoreMask(c *Code) int {
	score := 0
	darkCount := 0
	// Rule 1: runs of 5+ identical modules in rows and columns.
	for i := 0; i < c.Size; i++ {
		runR, runC := 1, 1
		for j := 1; j < c.Size; j++ {
			if c.At(j, i) == c.At(j-1, i) {
				runR++
			} else {
				if runR >= 5 {
					score += 3 + (runR - 5)
				}
				runR = 1
			}
			if c.At(i, j) == c.At(i, j-1) {
				runC++
			} else {
				if runC >= 5 {
					score += 3 + (runC - 5)
				}
				runC = 1
			}
		}
		if runR >= 5 {
			score += 3 + (runR - 5)
		}
		if runC >= 5 {
			score += 3 + (runC - 5)
		}
	}
	// Rule 2: 2x2 blocks of same color, and count dark modules for Rule 4.
	for y := 0; y < c.Size; y++ {
		for x := 0; x < c.Size; x++ {
			v := c.At(x, y)
			if v {
				darkCount++
			}
			if x+1 < c.Size && y+1 < c.Size &&
				v == c.At(x+1, y) && v == c.At(x, y+1) && v == c.At(x+1, y+1) {
				score += 3
			}
		}
	}
	// Rule 4: deviation from 50% dark modules.
	total := c.Size * c.Size
	pct := darkCount * 100 / total
	dev := pct - 50
	if dev < 0 {
		dev = -dev
	}
	score += (dev / 5) * 10
	return score
}
