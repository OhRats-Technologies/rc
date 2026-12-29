package cli

import (
	"context"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/OhRats-Technologies/rc/pkg/node"
	"github.com/OhRats-Technologies/rc/pkg/qr"
)

// splitEnrollToken extracts the enrollment token before flag parsing so a
// base64url token that begins with "-" is never mistaken for a flag.
func splitEnrollToken(args []string) (string, []string) {
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			if i+1 < len(args) {
				return args[i+1], append(append([]string{}, args[:i]...), args[i+2:]...)
			}
			return "", args
		}
		if !strings.HasPrefix(arg, "-") {
			return arg, append(append([]string{}, args[:i]...), args[i+1:]...)
		}
		name := strings.TrimLeft(arg, "-")
		if eq := strings.IndexByte(name, '='); eq >= 0 {
			continue
		}
		switch name {
		case "url", "name", "state-dir":
			i++
		case "h", "help", "qr":
		default:
			// Unknown flag-like arguments are the token. Enrollment tokens are
			// generated from the URL-safe base64 alphabet and may start with '-'.
			return arg, append(append([]string{}, args[:i]...), args[i+1:]...)
		}
	}
	return "", args
}

func runEnroll(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("enroll", flag.ContinueOnError)
	server := fs.String("url", "https://rc.ohrats.party", "RC server URL")
	name := fs.String("name", "", "Device display name")
	stateDir := fs.String("state-dir", "", "Override state directory")
	useQR := fs.Bool("qr", false, "Enroll by scanning a QR code with a signed-in phone")
	token, args := splitEnrollToken(args)
	if err := fs.Parse(reorderArgs(fs, args)); err != nil {
		return err
	}
	if token == "" {
		token = fs.Arg(0)
	}

	dir, err := node.ResolveStateDir(*stateDir)
	if err != nil {
		return err
	}

	if *useQR {
		if token != "" {
			return fmt.Errorf("cannot combine an enrollment token with --qr")
		}
		return runEnrollQR(ctx, *server, *name, dir)
	}
	if token == "" {
		return fmt.Errorf("enrollment token required (or run 'rc enroll --qr' to approve from a phone)")
	}

	st, err := node.Enroll(ctx, *server, token, *name, Version)
	if err != nil {
		return fmt.Errorf("enrollment failed: %w", err)
	}

	return finishEnroll(dir, *server, *name, st)
}

func runEnrollQR(ctx context.Context, server, name, dir string) error {
	pending, err := node.StartQREnrollment(ctx, server, name, Version)
	if err != nil {
		return fmt.Errorf("could not start QR enrollment: %w", err)
	}
	code, err := qr.Encode(pending.ApproveURL)
	if err != nil {
		return fmt.Errorf("could not render QR code: %w", err)
	}
	fmt.Println("Scan this QR code with a signed-in phone to enroll this machine:")
	fmt.Println()
	useANSI := os.Getenv("NO_COLOR") == "" && isTerminal(os.Stdout)
	fmt.Print(code.RenderTerminal(useANSI))
	fmt.Println()
	fmt.Printf("Code: %s\n", pending.Code)
	fmt.Printf("URL:  %s\n", pending.ApproveURL)
	fmt.Println("Waiting for approval (Ctrl+C to cancel)...")

	ticker := time.NewTicker(1500 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return fmt.Errorf("enrollment cancelled")
		case <-ticker.C:
			if time.Now().After(pending.ExpiresAt) {
				return fmt.Errorf("QR enrollment expired; run 'rc enroll --qr' again")
			}
			res, err := pending.Poll(ctx, server)
			if err != nil {
				return fmt.Errorf("enrollment poll failed: %w", err)
			}
			switch res.Status {
			case "pending":
				continue
			case "denied":
				return fmt.Errorf("QR enrollment was denied")
			case "expired", "not_found":
				return fmt.Errorf("QR enrollment expired; run 'rc enroll --qr' again")
			case "approved":
				st, err := pending.Finalize(res.DeviceID)
				if err != nil {
					return err
				}
				return finishEnroll(dir, server, name, st)
			default:
				return fmt.Errorf("unexpected QR enrollment status: %s", res.Status)
			}
		}
	}
}

func finishEnroll(dir, server, name string, st *node.NodeState) error {
	_ = os.Remove(node.LockPath(dir))
	if err := node.SaveState(dir, st); err != nil {
		return fmt.Errorf("failed to save state: %w", err)
	}
	cfg := &node.NodeConfig{Server: server, Name: name}
	_ = node.SaveConfig(dir, cfg)
	fmt.Printf("Successfully enrolled device %s (state saved to %s)\n", st.DeviceID, dir)
	fmt.Println("Run 'rc service install' to start the background Node.")
	return nil
}

func isTerminal(f *os.File) bool {
	info, err := f.Stat()
	if err != nil {
		return false
	}
	return info.Mode()&os.ModeCharDevice != 0
}
