//go:build !windows

package platform

import (
	"context"
	"errors"
	"os/exec"
)

// DetachConsole is a no-op on non-Windows platforms.
func DetachConsole() {}

// ConfigureBackgroundCommand is a no-op on non-Windows platforms.
func ConfigureBackgroundCommand(_ *exec.Cmd) {}

func installWindowsService(_ string, _ []string, _ string) error {
	return errors.New("windows service installation is only supported on Windows")
}

func windowsServiceStatus(_ context.Context) (bool, bool, string) {
	return false, false, "unsupported platform"
}

func windowsServiceRestart(_ context.Context) error {
	return nil
}
