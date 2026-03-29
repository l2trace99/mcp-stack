package resolver

import (
	"crypto/sha256"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Project returns (id, name) for the current invocation.
// Priority: CLAUDE_PROJECT env → git top-level basename → cwd basename.
func Project() (id, name string) {
	if v := os.Getenv("CLAUDE_PROJECT"); v != "" {
		return v, v
	}
	if top, err := gitTopLevel(); err == nil {
		name = filepath.Base(top)
		return name, name
	}
	cwd, _ := os.Getwd()
	name = filepath.Base(cwd)
	return name, name
}

// Machine returns a stable 8-hex-char identifier derived from hostname.
func Machine() string {
	host, _ := os.Hostname()
	sum := sha256.Sum256([]byte(host))
	return fmt.Sprintf("%x", sum[:4])
}

// MachineAlias returns the raw hostname for human display.
func MachineAlias() string {
	host, _ := os.Hostname()
	return strings.TrimSpace(host)
}

func gitTopLevel() (string, error) {
	out, err := exec.Command("git", "rev-parse", "--show-toplevel").Output()
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(out)), nil
}
