package platform

import (
	"encoding/xml"
	"strings"
	"testing"
)

func TestWindowsTaskXML(t *testing.T) {
	sid := "S-1-5-21-100-200-300-1001"
	exe := `C:\Users\Maisa Silva\AppData\Local\OhRats\RC\bin\rc.exe`
	args := []string{"run", "--state-dir", `C:\Users\Maisa Silva\AppData\Local\OhRats\RC\state`, "--background"}

	rendered := windowsTaskXML(sid, exe, args)

	var doc any
	if err := xml.Unmarshal([]byte(rendered), &doc); err != nil {
		t.Fatalf("generated task XML is invalid: %v\n%s", err, rendered)
	}

	required := []string{
		`<UserId>S-1-5-21-100-200-300-1001</UserId>`,
		`<LogonType>InteractiveToken</LogonType>`,
		`<RunLevel>LeastPrivilege</RunLevel>`,
		`<DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>`,
		`<StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>`,
		`<ExecutionTimeLimit>PT0S</ExecutionTimeLimit>`,
		`<Hidden>true</Hidden>`,
		`<MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>`,
		`<Interval>PT1M</Interval>`,
		`<Command>C:\Users\Maisa Silva\AppData\Local\OhRats\RC\bin\rc.exe</Command>`,
		`<Arguments>run --state-dir &quot;C:\Users\Maisa Silva\AppData\Local\OhRats\RC\state&quot; --background</Arguments>`,
	}
	for _, needle := range required {
		if !strings.Contains(rendered, needle) {
			t.Errorf("expected task XML to contain %q\nfull XML:\n%s", needle, rendered)
		}
	}
	if count := strings.Count(rendered, `<UserId>`+sid+`</UserId>`); count != 2 {
		t.Errorf("expected UserId in both LogonTrigger and Principal (2 times), got %d", count)
	}
}

func TestFormatWindowsArgs(t *testing.T) {
	cases := []struct {
		name string
		args []string
		want string
	}{
		{
			name: "plain",
			args: []string{"run", "--state-dir", `C:\RC\state`},
			want: `run --state-dir C:\RC\state`,
		},
		{
			name: "spaces",
			args: []string{"run", "--state-dir", `C:\Users\Maisa Silva\RC\state`},
			want: `run --state-dir "C:\Users\Maisa Silva\RC\state"`,
		},
		{
			name: "trailing backslash with space",
			args: []string{`C:\My Dir\`},
			want: `"C:\My Dir\\"`,
		},
		{
			name: "embedded quote",
			args: []string{`a"b`},
			want: `"a\"b"`,
		},
		{
			name: "empty",
			args: []string{""},
			want: `""`,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := formatWindowsArgs(tc.args); got != tc.want {
				t.Fatalf("formatWindowsArgs(%q) = %q, want %q", tc.args, got, tc.want)
			}
		})
	}
}

func TestParseWindowsTaskCSV(t *testing.T) {
	cases := []struct {
		name        string
		input       string
		wantDetail  string
		wantRunning bool
		wantKnown   bool
	}{
		{
			name:        "english running",
			input:       "\"\\OhRats RC Node\",\"N/A\",\"Running\"\r\n",
			wantDetail:  "Running",
			wantRunning: true,
			wantKnown:   true,
		},
		{
			name:        "english ready",
			input:       "\"\\OhRats RC Node\",\"N/A\",\"Ready\"\r\n",
			wantDetail:  "Ready",
			wantRunning: false,
			wantKnown:   true,
		},
		{
			name:        "portuguese running with bom",
			input:       "\ufeff\"\\OhRats RC Node\",\"N/A\",\"Em execução\"\r\n",
			wantDetail:  "Em execução",
			wantRunning: true,
			wantKnown:   true,
		},
		{
			name:        "portuguese ready",
			input:       "\"\\OhRats RC Node\",\"N/A\",\"Pronto\"\r\n",
			wantDetail:  "Pronto",
			wantRunning: false,
			wantKnown:   true,
		},
		{
			name:        "unknown locale",
			input:       "\"\\OhRats RC Node\",\"N/A\",\"CustomState\"\r\n",
			wantDetail:  "CustomState",
			wantRunning: false,
			wantKnown:   false,
		},
		{
			name:        "empty",
			input:       "",
			wantDetail:  "unknown",
			wantRunning: false,
			wantKnown:   false,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			detail, running, known := parseWindowsTaskCSV(tc.input)
			if detail != tc.wantDetail || running != tc.wantRunning || known != tc.wantKnown {
				t.Fatalf("parseWindowsTaskCSV(%q) = (%q, %t, %t), want (%q, %t, %t)",
					tc.input, detail, running, known, tc.wantDetail, tc.wantRunning, tc.wantKnown)
			}
		})
	}
}
