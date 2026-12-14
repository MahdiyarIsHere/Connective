package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"syscall"

	"connective/backend/internal/firewall"
	"connective/backend/internal/platform"
)

// Windows privilege model: this binary performs only the actions below
// and is launched elevated through a UAC prompt (Start-Process -Verb
// RunAs) for the exact validated argv. No generic command execution.
//
//	connective-helper.exe run-core -- <sing-box.exe> <args...>
//	connective-helper.exe killswitch-on --tun connective0 --allow 1.2.3.4:443 [--allow ...] --state <file>
//	connective-helper.exe killswitch-off --state <file>
//	connective-helper.exe tun-cleanup --if connective0
//	connective-helper.exe stop-core --pid 1234
//
// Every subcommand is idempotent. Timeouts are bounded per external
// tool call (platform runner, 20s default).

var winRunner platform.Runner = platform.OsRunner{}

// runCore launches the core binary with inherited stdio and BLOCKS
// until it exits, forwarding its exit code. (Linux uses syscall.Exec
// so the PID survives end-to-end; Windows has no equivalent in
// stdlib, so this helper stays as the core's parent for the whole
// session and reports the real core PID through --pidfile.)
//
// Why blocking matters: the daemon supervises the PowerShell wrapper
// around this helper. If the helper detached and returned at once,
// PowerShell would exit while sing-box kept running: the daemon
// would track a dead PID, could never stop-core the real core, and
// disconnect would orphan an elevated sing-box holding the TUN.
// With the helper waiting, every ancestor stays alive exactly as
// long as the core, and stop-core (by pidfile PID, cmdline-verified
// by this same helper) ends the session cleanly: core dies → Wait
// returns → helper exits → PowerShell's -Wait returns its code.
func runCore(args []string) error {
	// --pidfile <path> (before "--") receives the core PID so the
	// daemon can stop-core the real core process, not the wrappers.
	var pidfile string
	rest := args
	for i := 0; i+1 < len(rest); i++ {
		if rest[i] == "--pidfile" {
			pidfile = rest[i+1]
			rest = append(append([]string{}, rest[:i]...), rest[i+2:]...)
			break
		}
	}
	dash := -1
	for i, a := range rest {
		if a == "--" {
			dash = i
			break
		}
	}
	argv := rest
	if dash >= 0 {
		argv = rest[dash+1:]
	}
	if len(argv) == 0 {
		return fmt.Errorf("run-core: no core binary given")
	}
	if err := platform.TrustedBinary(argv[0]); err != nil {
		return fmt.Errorf("run-core: %w", err)
	}
	cmd := exec.Command(argv[0], argv[1:]...)
	// The core is a console-subsystem binary: without CREATE_NO_WINDOW
	// it opens a visible terminal for the whole session (observed
	// live in the VM after update). Stdio still pipes to ours.
	platform.ApplyHideWindow(cmd)
	// Give this core a private process group. A targeted Ctrl+Break lets
	// sing-box close its Wintun adapter before another session starts.
	cmd.SysProcAttr.CreationFlags |= syscall.CREATE_NEW_PROCESS_GROUP
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("run-core: %w", err)
	}
	if pidfile != "" {
		identity := fmt.Sprintf("%d\n%d\n", cmd.Process.Pid, platform.ProcessStartTime(cmd.Process.Pid))
		if err := os.WriteFile(pidfile, []byte(identity), 0o600); err != nil {
			// A wrapper PID alone cannot stop an elevated child.
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
			return fmt.Errorf("run-core: write pidfile %s: %w", pidfile, err)
		}
	}
	if err := cmd.Wait(); err != nil {
		if pidfile != "" {
			os.Remove(pidfile)
		}
		return fmt.Errorf("run-core: core exited: %w", err)
	}
	if pidfile != "" {
		os.Remove(pidfile)
	}
	return nil
}

// killswitch delegates to the firewall package (single source of truth
// for the owned rule model). CLI parsing stays here so the helper's
// auditable surface is explicit: --tun kept for parity with Linux,
// --state snapshots/restores the previous policy.
func killswitch(on bool, args []string) error {
	var tun, state string
	var allows []string
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--tun":
			if i+1 >= len(args) {
				return fmt.Errorf("killswitch-on: --tun needs a value")
			}
			i++
			tun = args[i]
		case "--allow":
			if i+1 >= len(args) {
				return fmt.Errorf("killswitch-on: --allow needs ip:port")
			}
			i++
			allows = append(allows, args[i])
		case "--state":
			if i+1 >= len(args) {
				return fmt.Errorf("killswitch: --state needs a file")
			}
			i++
			state = args[i]
		default:
			return fmt.Errorf("killswitch: unknown flag %q", args[i])
		}
	}
	mgr := &firewall.NetshManager{Runner: winRunner, Allows: allows}
	if on && tun != "" {
		// TUN-egress allow: without a localip-scoped allow sourced
		// from the TUN addresses, blockoutbound stops every tunnel-
		// bound internet packet (remoteip allows cover only
		// loopback/LAN/server endpoints). Resolve the live adapter
		// addresses now (the core has created the device before
		// killswitch-on runs) and fail closed if none resolve —
		// silently applying a lockdown that black-holes the tunnel
		// it protects is worse than refusing to apply it.
		ips, err := tunLocalIPs(tun)
		if err != nil {
			return fmt.Errorf("killswitch-on: %w", err)
		}
		if len(ips) == 0 {
			return fmt.Errorf("killswitch-on: TUN %q has no addresses to allow", tun)
		}
		mgr.TunLocalIPs = ips
	}
	if !on {
		return killswitchOff(mgr, state)
	}
	if state == "" {
		return fmt.Errorf("killswitch-on: --state is required")
	}
	// Preserve an existing snapshot: it exists only when a previous
	// ON was never OFFed (reconnect re-apply, crash). The current
	// policy then is OUR blocked policy, and overwriting the
	// snapshot with it made a later OFF "restore" blockoutbound
	// forever. killswitchOff deletes the file after a successful
	// restore, so a fresh ON after a clean OFF snapshots anew.
	if raw, err := os.ReadFile(state); err == nil && strings.TrimSpace(string(raw)) != "" {
		// Snapshot already held from the still-active lockdown.
	} else {
		pols, err := firewall.ReadPolicies(winRunner)
		if err != nil {
			return fmt.Errorf("killswitch on: read policy: %w", err)
		}
		// Snapshot format: one "<profile>=<policy>" line per profile.
		// killswitchOff also accepts the legacy single-value format.
		var snap strings.Builder
		for _, p := range []string{"domain", "private", "public"} {
			v := pols[p]
			if v == "" {
				v = pols["domain"]
			}
			fmt.Fprintf(&snap, "%s=%s\n", p, v)
		}
		if err := os.WriteFile(state, []byte(snap.String()), 0o600); err != nil {
			return fmt.Errorf("killswitch on: snapshot policy: %w", err)
		}
	}
	if err := mgr.Enable(); err != nil {
		return fmt.Errorf("killswitch on: %w", err)
	}
	return nil
}

func killswitchOff(mgr *firewall.NetshManager, state string) error {
	if state != "" {
		if raw, err := os.ReadFile(state); err == nil {
			content := strings.TrimSpace(string(raw))
			pols := map[string]string{}
			legacy := ""
			for _, line := range strings.Split(content, "\n") {
				line = strings.TrimSpace(line)
				if line == "" {
					continue
				}
				if i := strings.Index(line, "="); i > 0 {
					k := strings.ToLower(strings.TrimSpace(line[:i]))
					v := strings.TrimSpace(line[i+1:])
					if (k == "domain" || k == "private" || k == "public") && v != "" {
						pols[k] = v
						continue
					}
				}
				legacy = line
			}
			if len(pols) > 0 {
				mgr.RestorePolicies = pols
			} else if legacy != "" {
				// Legacy single-value snapshot (pre per-profile):
				// applied to all profiles on restore.
				mgr.RestorePolicy = legacy
			}
		}
	}
	// Absent/foreign state still converges: owned rules delete first;
	// report policy errors but do not wedge callers.
	if err := mgr.Disable(); err != nil {
		return fmt.Errorf("killswitch off: %w", err)
	}
	// A successful restore consumes the snapshot: the next ON must
	// snapshot the then-current policy, not resurrect this one (and
	// an ON re-applied without an OFF in between must preserve it —
	// see killswitch).
	if state != "" {
		_ = os.Remove(state)
	}
	return nil
}

// tunLocalIPs resolves the IPv4/IPv6 addresses currently assigned to
// the named adapter via netsh (the "IP Address:" lines; the label is
// localized, the value is the last field and parses as an IP).
// When the adapter does not exist yet (killswitch applied BEFORE
// core start, so no fail-open window), fall back to the addresses
// configgen always assigns to connective0 — keep in sync with
// backend/internal/configgen (tun inbound address list).
func tunLocalIPs(name string) ([]string, error) {
	out, err := winRunner.Run(context.Background(),
		"netsh", "interface", "ip", "show", "addresses", "name="+name)
	if err != nil {
		return []string{"172.19.0.1", "fdfe:dcba:9876::1"}, nil
	}
	var ips []string
	for _, line := range strings.Split(out, "\n") {
		if !strings.Contains(line, "IP Address") {
			continue
		}
		f := strings.Fields(line)
		if len(f) == 0 {
			continue
		}
		if ip := net.ParseIP(f[len(f)-1]); ip != nil {
			ips = append(ips, ip.String())
		}
	}
	if len(ips) == 0 {
		return []string{"172.19.0.1", "fdfe:dcba:9876::1"}, nil
	}
	return ips, nil
}

// tunCleanup verifies Connective's own interface state and removes
// Connective-owned stale routes. SAFETY: only OurTunName may be named;
// anything else is refused. wintun interfaces live and die with the
// core process (driver unloads on last handle close), so unlike Linux
// there is usually nothing to delete: a present-but-unowned interface
// is disabled, never force-removed, and foreign state is untouched.
func tunCleanup(args []string) error {
	var name string
	for i := 0; i < len(args); i++ {
		if args[i] == "--if" && i+1 < len(args) {
			name = args[i+1]
			i++
		}
	}
	if name == "" {
		return fmt.Errorf("tun-cleanup: --if is required")
	}
	if !strings.EqualFold(name, platform.OwnTunName) {
		return fmt.Errorf("tun-cleanup: refusing to touch foreign interface %q (only %s is managed)", name, platform.OwnTunName)
	}
	ctx := context.Background()
	out, err := winRunner.Run(ctx, "netsh", "interface", "show", "interface", "name="+name)
	if err != nil || strings.Contains(out, "There is no such interface") ||
		strings.Contains(out, "The following command was not found") {
		return nil // already gone: success
	}
	// Present: remove the interface definition. wintun adapters die
	// with the core's last handle, but a stale leftover must converge
	// to a state that cannot swallow traffic: deleted, or DISABLED.
	// The previous fallback re-ENABLED the stale adapter and reported
	// cleanup success — an enabled adapter with routes but no core
	// behind it black-holes (or misroutes) all traffic, and later
	// existence checks instantly "verify" the dead adapter.
	if _, err := winRunner.Run(ctx, "netsh", "interface", "delete", "interface", "name="+name); err == nil {
		return nil
	}
	if out2, err := winRunner.Run(ctx, "netsh", "interface", "set", "interface", "name="+name, "admin=disable"); err != nil {
		return fmt.Errorf("tun-cleanup: delete/disable %q: %s: %w", name, oneLine(out2), err)
	}
	return nil
}

// stopCore terminates an elevated core the unprivileged daemon cannot
// touch. Already-gone PID = success. SAFETY mirrors Linux: only a
// process whose image/cmdline still looks like our sing-box core may
// be killed (CIM/wmic verification before termination), PID
// reuse must never hit an innocent process, and the helper itself is
// never a target.
func stopCore(args []string) error {
	var pidStr string
	for i := 0; i < len(args); i++ {
		if args[i] == "--pid" && i+1 < len(args) {
			pidStr = args[i+1]
			i++
		}
	}
	if pidStr == "" {
		return fmt.Errorf("stop-core: --pid is required")
	}
	var pid int
	if _, err := fmt.Sscanf(pidStr, "%d", &pid); err != nil || pid <= 4 || int(uint32(pid)) != pid || fmt.Sprint(pid) != pidStr {
		return fmt.Errorf("stop-core: bad --pid %q", pidStr)
	}
	if pid == os.Getpid() {
		return fmt.Errorf("stop-core: refusing to kill the helper itself")
	}
	// Hold the same process handle across verification, termination and
	// waiting. A headless core has no window to receive taskkill's WM_CLOSE.
	h, err := syscall.OpenProcess(syscall.PROCESS_TERMINATE|syscall.SYNCHRONIZE, false, uint32(pid))
	if err != nil {
		if gone(pid) {
			return nil
		}
		return fmt.Errorf("stop-core: open pid %d: %w", pid, err)
	}
	defer syscall.CloseHandle(h)
	if state, err := syscall.WaitForSingleObject(h, 0); err == nil && state == syscall.WAIT_OBJECT_0 {
		return nil
	}
	ok, err := looksLikeCore(pid)
	if err != nil {
		if gone(pid) {
			return nil
		}
		return fmt.Errorf("stop-core: verify pid %d: %w", pid, err)
	}
	if !ok {
		if gone(pid) {
			return nil
		}
		return fmt.Errorf("stop-core: pid %d does not look like a connective core, refusing", pid)
	}
	if interruptCore(pid) {
		if state, err := syscall.WaitForSingleObject(h, 5000); err == nil && state == syscall.WAIT_OBJECT_0 {
			return nil
		}
	}
	killErr := syscall.TerminateProcess(h, 1)
	state, err := syscall.WaitForSingleObject(h, 3000)
	if err != nil {
		return fmt.Errorf("stop-core: wait for pid %d: %w", pid, err)
	}
	if state == syscall.WAIT_OBJECT_0 {
		return nil
	}
	if killErr != nil {
		return fmt.Errorf("stop-core: terminate pid %d: %w", pid, killErr)
	}
	return fmt.Errorf("stop-core: pid %d would not die", pid)
}

// stop-core runs in its own short-lived helper process. Attach only to
// the verified core's console and signal its group, never broadcast to
// the caller's console. Older cores may require the termination fallback.
func interruptCore(pid int) bool {
	kernel := syscall.NewLazyDLL("kernel32.dll")
	free := kernel.NewProc("FreeConsole")
	free.Call()
	if ok, _, _ := kernel.NewProc("AttachConsole").Call(uintptr(pid)); ok == 0 {
		return false
	}
	defer free.Call()
	ok, _, _ := kernel.NewProc("GenerateConsoleCtrlEvent").Call(syscall.CTRL_BREAK_EVENT, uintptr(pid))
	return ok != 0
}

// Match the exact argv shape produced by elevatedCoreCommand, including
// custom core paths. Merely mentioning Connective or core.json also
// matches editors and the PowerShell wrapper.
var coreCommand = regexp.MustCompile(`(?i)^(?:"[^"\r\n]+\.exe"|[^\s"]+\.exe) run -c (?:"[^"\r\n]+[\\/]core\.json"|[^\s"]+[\\/]core\.json)$`)

// CIM first, since wmic is optional on Windows 11.
func looksLikeCore(pid int) (bool, error) {
	ctx := context.Background()
	id := fmt.Sprint(pid)
	out, err := winRunner.Run(ctx, "powershell", "-NoProfile", "-Command",
		"(Get-CimInstance Win32_Process -Filter 'ProcessId="+id+"' -ErrorAction Stop).CommandLine")
	if err == nil {
		return coreCommand.MatchString(strings.TrimSpace(out)), nil
	}
	out, err = winRunner.Run(ctx, "wmic", "process", "where", "ProcessId="+id, "get", "CommandLine", "/value")
	if err != nil {
		return false, fmt.Errorf("identify pid %d: %w", pid, err)
	}
	return coreCommand.MatchString(strings.TrimPrefix(strings.TrimSpace(out), "CommandLine=")), nil
}

func oneLine(s string) string {
	s = strings.TrimSpace(s)
	if i := strings.Index(s, "\n"); i >= 0 {
		s = s[:i]
	}
	if len(s) > 300 {
		s = s[:300] + "…"
	}
	return s
}
