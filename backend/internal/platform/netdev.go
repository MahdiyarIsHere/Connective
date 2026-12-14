package platform

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
)

// RequireWintun fails fast with an actionable error when the Windows
// TUN driver is not bundled next to the core binary. sing-box loads
// wintun.dll from its own directory; without it, TUN connects die
// deep inside the core with an obscure log line. No-op off Windows.
func RequireWintun(corePath string) error {
	if runtime.GOOS != "windows" {
		return nil
	}
	dll := filepath.Join(filepath.Dir(corePath), "wintun.dll")
	if _, err := os.Stat(dll); err != nil {
		return fmt.Errorf("TUN needs %q next to sing-box.exe (reinstall Connective or place wintun.dll alongside the core)", dll)
	}
	return nil
}
