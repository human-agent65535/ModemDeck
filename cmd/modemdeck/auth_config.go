package main

import (
	"fmt"
	"os"
	"strings"

	"github.com/human-agent65535/modemdeck/internal/auth"
)

// loadSetupCode loads the first administrator setup code. An empty path leaves
// the code unconfigured; first setup is then refused, while an install that
// already has an administrator does not need the code.
func loadSetupCode(path string) (auth.SetupCode, error) {
	if strings.TrimSpace(path) == "" {
		return auth.SetupCode{}, nil
	}
	return auth.LoadSetupCodeFile(path)
}

func environmentBool(name string, fallback bool) (bool, error) {
	value := strings.TrimSpace(strings.ToLower(os.Getenv(name)))
	if value == "" {
		return fallback, nil
	}
	switch value {
	case "1", "true", "yes", "on":
		return true, nil
	case "0", "false", "no", "off":
		return false, nil
	default:
		return false, fmt.Errorf("%s must be true or false", name)
	}
}
