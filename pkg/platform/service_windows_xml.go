package platform

import (
	"encoding/csv"
	"fmt"
	"strings"
)

// windowsTaskXML renders a Task Scheduler 1.2 XML definition for the per-user
// Windows background service. It binds both the principal and logon trigger to
// userSID so non-administrators can register the task, allows running on
// battery without a 72-hour timeout, hides the task, and restarts on failure.
func windowsTaskXML(userSID, executable string, args []string) string {
	var triggerUser string
	var principalUser string
	if userSID != "" {
		escapedSID := xmlEscape(userSID)
		triggerUser = fmt.Sprintf("\n      <UserId>%s</UserId>", escapedSID)
		principalUser = fmt.Sprintf("\n      <UserId>%s</UserId>", escapedSID)
	}
	var argumentsXML string
	if formatted := formatWindowsArgs(args); formatted != "" {
		argumentsXML = fmt.Sprintf("\n      <Arguments>%s</Arguments>", xmlEscape(formatted))
	}
	return fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>RC Node</Description>
  </RegistrationInfo>
  <Triggers>
    <LogonTrigger>
      <Enabled>true</Enabled>%s
    </LogonTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">%s
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>7</Priority>
    <RestartOnFailure>
      <Interval>PT1M</Interval>
      <Count>999</Count>
    </RestartOnFailure>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>%s</Command>%s
    </Exec>
  </Actions>
</Task>
`, triggerUser, principalUser, xmlEscape(executable), argumentsXML)
}

// formatWindowsArgs formats arguments using Windows CommandLineToArgvW quoting rules.
func formatWindowsArgs(args []string) string {
	quoted := make([]string, 0, len(args))
	for _, arg := range args {
		quoted = append(quoted, quoteWindowsArg(arg))
	}
	return strings.Join(quoted, " ")
}

func quoteWindowsArg(arg string) string {
	if arg == "" {
		return `""`
	}
	needsQuote := false
	for i := 0; i < len(arg); i++ {
		if arg[i] == ' ' || arg[i] == '\t' || arg[i] == '"' {
			needsQuote = true
			break
		}
	}
	if !needsQuote {
		return arg
	}
	var b strings.Builder
	b.WriteByte('"')
	backslashes := 0
	for i := 0; i < len(arg); i++ {
		switch arg[i] {
		case '\\':
			backslashes++
		case '"':
			for j := 0; j < backslashes*2+1; j++ {
				b.WriteByte('\\')
			}
			b.WriteByte('"')
			backslashes = 0
		default:
			for j := 0; j < backslashes; j++ {
				b.WriteByte('\\')
			}
			backslashes = 0
			b.WriteByte(arg[i])
		}
	}
	for j := 0; j < backslashes*2; j++ {
		b.WriteByte('\\')
	}
	b.WriteByte('"')
	return b.String()
}

// parseWindowsTaskCSV extracts the task status from `schtasks.exe /Query /FO CSV /NH`.
// known is false when the Windows display language reports an unrecognized state string.
func parseWindowsTaskCSV(output string) (detail string, running bool, known bool) {
	trimmed := strings.TrimSpace(strings.TrimPrefix(output, "\ufeff"))
	if trimmed == "" {
		return "unknown", false, false
	}
	reader := csv.NewReader(strings.NewReader(trimmed))
	record, err := reader.Read()
	if err != nil || len(record) < 3 {
		return "unknown", false, false
	}
	status := strings.TrimSpace(record[2])
	if status == "" {
		return "unknown", false, false
	}
	switch strings.ToLower(status) {
	case "running", "em execução", "em execucao", "en ejecución", "en ejecucion", "en cours d'exécution", "en cours d'execution", "wird ausgeführt", "wird ausgefuehrt", "実行中":
		return status, true, true
	case "ready", "disabled", "queued", "pronto", "desabilitado", "na fila", "listo", "deshabilitado", "prêt", "pret", "désactivé", "desactive", "bereit", "deaktiviert":
		return status, false, true
	default:
		return status, false, false
	}
}
