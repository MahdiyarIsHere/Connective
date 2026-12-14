package platform

import (
	"context"
	"errors"
	"strconv"
	"strings"
	"syscall"
)

// Anything surviving Stop needs the elevated helper.
var errUnreachable = errors.New("process alive but not signalable")

// ErrUnreachable reports whether ProcessGone found a live process.
func ErrUnreachable(err error) bool { return err == errUnreachable }

// ProcessStartTime identifies a process across PID reuse. Zero means unknown.
func ProcessStartTime(pid int) int64 {
	const queryLimitedInformation = 0x1000
	h, err := syscall.OpenProcess(queryLimitedInformation, false, uint32(pid))
	if err != nil {
		return 0
	}
	defer syscall.CloseHandle(h)
	var created, exited, kernel, user syscall.Filetime
	if syscall.GetProcessTimes(h, &created, &exited, &kernel, &user) != nil {
		return 0
	}
	return created.Nanoseconds()
}

// An exited process can still have open handles. Its signaled state
// distinguishes it from a live process without spawning tasklist.
func ProcessGone(pid int) error {
	h, err := syscall.OpenProcess(syscall.SYNCHRONIZE, false, uint32(pid))
	if err == syscall.Errno(87) { // ERROR_INVALID_PARAMETER: no such PID
		return nil
	}
	if err == nil {
		defer syscall.CloseHandle(h)
		if state, err := syscall.WaitForSingleObject(h, 0); err == nil && state == syscall.WAIT_OBJECT_0 {
			return nil
		}
		return errUnreachable
	}
	// An elevated process may deny SYNCHRONIZE to the daemon.
	out, err := DefaultRunner.Run(context.Background(),
		"tasklist", "/FI", "PID eq "+strconv.Itoa(pid), "/FO", "CSV", "/NH")
	if err != nil {
		// tasklist itself failing must not read as "gone": fail safe.
		return errUnreachable
	}
	alive, sawRow := tasklistCSVHasPID(out, pid)
	if sawRow {
		if alive {
			return errUnreachable
		}
		return nil
	}
	// No CSV rows at all: tasklist prints only its localized
	// "no matching tasks" info line — the process is gone in every
	// locale. (An error above already failed safe.)
	return nil
}

// tasklistCSVHasPID reports whether CSV output contains a data row
// whose PID field equals pid; sawRow reports any data row presence.
func tasklistCSVHasPID(out string, pid int) (alive, sawRow bool) {
	want := strconv.Itoa(pid)
	for _, line := range strings.Split(out, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "\"") {
			continue
		}
		sawRow = true
		fields := strings.Split(line, "\",\"")
		if len(fields) >= 2 && strings.Trim(fields[1], "\"") == want {
			return true, true
		}
	}
	return false, sawRow
}
