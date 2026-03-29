package config

import (
	"os"
	"path/filepath"
)

const DefaultDBRelPath = ".local/mcp-stack/state/token-tracking/usage.db"

type Config struct {
	DBPath string
}

func Load() Config {
	if v := os.Getenv("TOKEN_TRACKING_DB"); v != "" {
		return Config{DBPath: v}
	}
	home, err := os.UserHomeDir()
	if err != nil {
		home = "."
	}
	return Config{DBPath: filepath.Join(home, DefaultDBRelPath)}
}
