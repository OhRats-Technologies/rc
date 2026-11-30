//go:build windows

package platform

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"syscall"

	"golang.org/x/sys/windows"
)

var (
	kernel32DLL     = windows.NewLazySystemDLL("kernel32.dll")
	freeConsoleProc = kernel32DLL.NewProc("FreeConsole")
)

// DetachConsole detaches the process from its attached console window on Windows
// so background service runs do not leave a visible conhost window on the desktop.
func DetachConsole() {
	_, _, _ = freeConsoleProc.Call()
}

// ConfigureBackgroundCommand prevents child processes launched by a detached
// Windows background service from spawning visible console windows.
func ConfigureBackgroundCommand(cmd *exec.Cmd) {
	if cmd == nil {
		return
	}
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.HideWindow = true
}

func windowsCurrentUserSIDString() (string, error) {
	sid, err := currentUserSID()
	if err != nil {
		return "", err
	}
	return sid.String(), nil
}

func appendBackgroundArg(args []string) []string {
	for _, arg := range args {
		if arg == "--background" || arg == "-background" {
			return args
		}
	}
	out := make([]string, 0, len(args)+1)
	out = append(out, args...)
	out = append(out, "--background")
	return out
}

func installWindowsService(executable string, args []string, _ string) error {
	if _, err := exec.LookPath("schtasks.exe"); err != nil {
		return errors.New("schtasks.exe is unavailable")
	}
	userSID, err := windowsCurrentUserSIDString()
	if err != nil {
		return fmt.Errorf("resolve current Windows user SID: %w", err)
	}
	xmlBody := windowsTaskXML(userSID, executable, appendBackgroundArg(args))
	tmp, err := os.CreateTemp("", "rc-task-*.xml")
	if err != nil {
		return fmt.Errorf("create temporary task XML: %w", err)
	}
	tmpPath := tmp.Name()
	defer os.Remove(tmpPath)
	if _, err := tmp.WriteString(xmlBody); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temporary task XML: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temporary task XML: %w", err)
	}

	_ = exec.Command("schtasks.exe", "/End", "/TN", windowsTaskName).Run()
	_ = exec.Command("schtasks.exe", "/Delete", "/F", "/TN", windowsTaskName).Run()

	create := exec.Command("schtasks.exe", "/Create", "/F", "/TN", windowsTaskName, "/XML", tmpPath)
	if output, err := create.CombinedOutput(); err != nil {
		detail := strings.TrimSpace(string(output))
		if detail != "" {
			return fmt.Errorf("register scheduled task: %w: %s", err, detail)
		}
		return fmt.Errorf("register scheduled task: %w", err)
	}

	run := exec.Command("schtasks.exe", "/Run", "/TN", windowsTaskName)
	if output, err := run.CombinedOutput(); err != nil {
		detail := strings.TrimSpace(string(output))
		if detail != "" {
			return fmt.Errorf("start scheduled task: %w: %s", err, detail)
		}
		return fmt.Errorf("start scheduled task: %w", err)
	}
	return nil
}

func windowsServiceStatus(ctx context.Context) (installed bool, running bool, detail string) {
	if _, err := exec.LookPath("schtasks.exe"); err != nil {
		return false, false, "schtasks unavailable"
	}
	output, err := exec.CommandContext(ctx, "schtasks.exe", "/Query", "/TN", windowsTaskName, "/FO", "CSV", "/NH").Output()
	if err != nil {
		return false, false, "scheduled task missing"
	}
	state, isRunning, known := parseWindowsTaskCSV(string(output))
	if known {
		return true, isRunning, state
	}
	if isWindowsNodeLockHeld() {
		return true, true, state
	}
	return true, false, state
}

func windowsServiceRestart(ctx context.Context) error {
	if _, err := exec.LookPath("schtasks.exe"); err != nil {
		return nil
	}
	_ = exec.CommandContext(ctx, "schtasks.exe", "/End", "/TN", windowsTaskName).Run()
	run := exec.CommandContext(ctx, "schtasks.exe", "/Run", "/TN", windowsTaskName)
	if output, err := run.CombinedOutput(); err != nil {
		detail := strings.TrimSpace(string(output))
		if detail != "" {
			return fmt.Errorf("start scheduled task: %w: %s", err, detail)
		}
		return fmt.Errorf("start scheduled task: %w", err)
	}
	return nil
}

// isWindowsNodeLockHeld checks whether node.lock in the default state directory
// is currently locked by a running rc node process without creating the file.
func isWindowsNodeLockHeld() bool {
	dir, err := StateDir()
	if err != nil {
		return false
	}
	path := NodeLockPath(dir)
	pathPtr, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return false
	}
	handle, err := windows.CreateFile(
		pathPtr,
		windows.GENERIC_READ|windows.GENERIC_WRITE,
		0,
		nil,
		windows.OPEN_EXISTING,
		windows.FILE_ATTRIBUTE_NORMAL,
		0,
	)
	if err != nil {
		return errors.Is(err, windows.ERROR_SHARING_VIOLATION) || errors.Is(err, windows.ERROR_LOCK_VIOLATION)
	}
	_ = windows.CloseHandle(handle)
	return false
}
