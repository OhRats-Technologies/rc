// Package qr encodes short byte-mode QR codes (ISO/IEC 18004, ECC Level M,
// versions 1-10) for terminal and SVG rendering without external dependencies.
package qr

type versionSpec struct {
	version       int
	size          int
	totalCodeword int
	dataCodewords int
	ecPerBlock    int
	g1Blocks      int
	g1Data        int
	g2Blocks      int
	g2Data        int
	remainderBits int
	alignCenters  []int
}

// versionSpecs holds ISO/IEC 18004 Table 9 and Annex E parameters for ECC Level M.
var versionSpecs = []versionSpec{
	{1, 21, 26, 16, 10, 1, 16, 0, 0, 0, nil},
	{2, 25, 44, 28, 16, 1, 28, 0, 0, 7, []int{6, 18}},
	{3, 29, 70, 44, 26, 1, 44, 0, 0, 7, []int{6, 22}},
	{4, 33, 100, 64, 18, 2, 32, 0, 0, 7, []int{6, 26}},
	{5, 37, 134, 86, 24, 2, 43, 0, 0, 7, []int{6, 30}},
	{6, 41, 172, 108, 16, 4, 27, 0, 0, 7, []int{6, 34}},
	{7, 45, 196, 124, 18, 4, 31, 0, 0, 0, []int{6, 22, 38}},
	{8, 49, 242, 154, 22, 2, 38, 2, 39, 0, []int{6, 24, 42}},
	{9, 53, 292, 182, 22, 3, 36, 2, 37, 0, []int{6, 26, 46}},
	{10, 57, 346, 216, 26, 4, 43, 1, 44, 0, []int{6, 28, 50}},
}

func selectVersion(dataLen int) (versionSpec, bool) {
	for _, spec := range versionSpecs {
		countBits := 8
		if spec.version >= 10 {
			countBits = 16
		}
		headerBits := 4 + countBits
		if headerBits+dataLen*8 <= spec.dataCodewords*8 {
			return spec, true
		}
	}
	return versionSpec{}, false
}

// GF(256) tables with QR primitive polynomial x^8 + x^4 + x^3 + x^2 + 1 (0x11d).
var (
	gfExp [512]byte
	gfLog [256]byte
)

func init() {
	val := 1
	for i := 0; i < 255; i++ {
		gfExp[i] = byte(val)
		gfLog[val] = byte(i)
		val <<= 1
		if val&0x100 != 0 {
			val ^= 0x11d
		}
	}
	for i := 255; i < 512; i++ {
		gfExp[i] = gfExp[i-255]
	}
}

func gfMul(a, b byte) byte {
	if a == 0 || b == 0 {
		return 0
	}
	return gfExp[int(gfLog[a])+int(gfLog[b])]
}

func rsGenerator(degree int) []byte {
	poly := []byte{1}
	for i := 0; i < degree; i++ {
		next := make([]byte, len(poly)+1)
		root := gfExp[i]
		for j, coef := range poly {
			next[j] ^= coef
			next[j+1] ^= gfMul(coef, root)
		}
		poly = next
	}
	return poly
}

func rsCompute(data []byte, ecLen int) []byte {
	gen := rsGenerator(ecLen)
	rem := make([]byte, ecLen)
	for _, b := range data {
		factor := b ^ rem[0]
		copy(rem, rem[1:])
		rem[ecLen-1] = 0
		for j := 0; j < ecLen; j++ {
			rem[j] ^= gfMul(gen[j+1], factor)
		}
	}
	return rem
}

func bchFormatInfo(mask int) int {
	// ECC Level M indicator is 00 (2 bits), followed by 3-bit mask.
	data := mask & 0x7
	rem := data << 10
	for i := 14; i >= 10; i-- {
		if (rem>>i)&1 != 0 {
			rem ^= 0x537 << (i - 10)
		}
	}
	return ((data << 10) | rem) ^ 0x5412
}

func bchVersionInfo(version int) int {
	rem := version << 12
	for i := 17; i >= 12; i-- {
		if (rem>>i)&1 != 0 {
			rem ^= 0x1f25 << (i - 12)
		}
	}
	return (version << 12) | rem
}
