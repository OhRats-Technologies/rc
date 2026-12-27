package qr

import (
	"fmt"
	"strings"
)

// RenderSVG returns a crisp monochrome SVG with a 4-module quiet zone.
func (c *Code) RenderSVG(scale int) string {
	if scale < 1 {
		scale = 4
	}
	quiet := 4
	total := (c.Size + quiet*2) * scale
	var path strings.Builder
	for y := 0; y < c.Size; y++ {
		for x := 0; x < c.Size; x++ {
			if !c.At(x, y) {
				continue
			}
			px := (x + quiet) * scale
			py := (y + quiet) * scale
			fmt.Fprintf(&path, "M%d,%dh%dv%dh-%dz", px, py, scale, scale, scale)
		}
	}
	return fmt.Sprintf(
		`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" shape-rendering="crispEdges" role="img" aria-label="QR code">`+
			`<rect width="%d" height="%d" fill="#ffffff"/>`+
			`<path d="%s" fill="#000000"/></svg>`,
		total, total, total, total, path.String(),
	)
}

// RenderTerminal returns a compact Unicode half-block QR code with a quiet zone.
// When ansi is true, explicit black-on-white SGR codes ensure reliable scanning
// on both light and dark terminal themes.
func (c *Code) RenderTerminal(ansi bool) string {
	quiet := 2
	total := c.Size + quiet*2
	var out strings.Builder
	for y := -quiet; y < c.Size+quiet; y += 2 {
		if ansi {
			out.WriteString("\x1b[30;47m")
		}
		for x := -quiet; x < total-quiet; x++ {
			top := c.At(x, y)
			bottom := false
			if y+1 < c.Size+quiet {
				bottom = c.At(x, y+1)
			}
			out.WriteString(halfBlock(top, bottom, ansi))
		}
		if ansi {
			out.WriteString("\x1b[0m")
		}
		out.WriteByte('\n')
	}
	return out.String()
}

func halfBlock(top, bottom, ansi bool) string {
	if !ansi {
		// Without ANSI, invert so dark terminals still get a bright quiet zone.
		top, bottom = !top, !bottom
	}
	switch {
	case top && bottom:
		return "█"
	case top && !bottom:
		return "▀"
	case !top && bottom:
		return "▄"
	default:
		return " "
	}
}
