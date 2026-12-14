package platform

import (
	"fmt"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

type windowsAdapter struct {
	index             uint32
	name, description string
}

// IP Helper returns numeric state and UTF-16 names in every Windows locale.
// Copy the fields we need before releasing the native table.
func activeWindowsAdapters() ([]windowsAdapter, error) {
	var table *windows.MibIfTable2
	if err := windows.GetIfTable2Ex(windows.MibIfTableNormal, &table); err != nil {
		return nil, fmt.Errorf("GetIfTable2Ex: %w", err)
	}
	defer windows.FreeMibTable(unsafe.Pointer(table))
	return activeAdapters(unsafe.Slice(&table.Table[0], table.NumEntries)), nil
}

func activeAdapters(rows []windows.MibIfRow2) []windowsAdapter {
	const adminUp = 1 // NET_IF_ADMIN_STATUS_UP
	var adapters []windowsAdapter
	for i := range rows {
		r := &rows[i]
		if r.AdminStatus != adminUp || r.OperStatus != windows.IfOperStatusUp || r.Type == windows.IF_TYPE_SOFTWARE_LOOPBACK {
			continue
		}
		name := windows.UTF16ToString(r.Alias[:])
		if name != "" && r.InterfaceIndex != 0 {
			adapters = append(adapters, windowsAdapter{r.InterfaceIndex, name, windows.UTF16ToString(r.Description[:])})
		}
	}
	return adapters
}

// TunExists requires the exact adapter to be enabled and operational.
func TunExists(name string) (bool, error) {
	index, err := ActiveTunIndex(name)
	return index != 0, err
}

// ActiveTunIndex returns zero if the exact adapter is absent or down.
func ActiveTunIndex(name string) (uint32, error) {
	adapters, err := activeWindowsAdapters()
	if err != nil {
		return 0, err
	}
	return adapterIndex(adapters, name), nil
}

func adapterIndex(adapters []windowsAdapter, name string) uint32 {
	for _, a := range adapters {
		if strings.EqualFold(a.name, name) {
			return a.index
		}
	}
	return 0
}

// OtherTunInterfaces is advisory. An enumeration failure gives no warning.
func OtherTunInterfaces() []string {
	adapters, _ := activeWindowsAdapters()
	return foreignTunNames(adapters)
}

func foreignTunNames(adapters []windowsAdapter) []string {
	var found []string
	for _, a := range adapters {
		name, desc := strings.ToLower(a.name), strings.ToLower(a.description)
		if strings.EqualFold(a.name, OwnTunName) || isWindowsVirtualNoise(name) || isWindowsVirtualNoise(desc) {
			continue
		}
		// Wintun aliases are user-defined. The driver description still
		// identifies the device when the alias is just a profile name.
		if looksLikeTunnelName(name) || strings.Contains(name, "wireguard") ||
			strings.Contains(desc, "wintun") || strings.Contains(desc, "wireguard") ||
			strings.Contains(desc, "sing-tun") || strings.Contains(desc, "tap-windows") {
			found = append(found, a.name)
		}
	}
	return found
}

// isWindowsVirtualNoise excludes Hyper-V/container/virtual plumbing
// that must never block a connect.
func isWindowsVirtualNoise(lower string) bool {
	for _, p := range []string{
		"loopback", "bluetooth", "vethernet", "hyper-v", "wsl",
		"container", "br-", "npcap",
	} {
		if strings.Contains(lower, p) {
			return true
		}
	}
	return false
}
