package core

import (
	"os"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

// terminatedSignal is the graceful-shutdown signal. Windows has no
// POSIX signals: Process.Signal(SIGTERM) is unsupported, so the
// manager falls back to Kill after ShutdownTimeout (see Stop). The
// disconnect path still runs full cleanup (helper stop-core,
// route/DNS/firewall restore), so termination is always supervised.
// os.Kill here documents that Windows shutdown is immediate.
func terminatedSignal() os.Signal { return os.Kill }

func deathSignal() *syscall.SysProcAttr { return nil }

// A direct child has no elevated helper or core.pid. Give the daemon the
// only job handle so Windows closes the proxy port even on a daemon crash.
// Elevated cores use their own graceful Wintun shutdown path instead.
func superviseDirectChild(child *os.Process) (func(), error) {
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return nil, err
	}
	release := func() { _ = windows.CloseHandle(job) }
	var limits windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION
	limits.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	_, err = windows.SetInformationJobObject(job, windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&limits)), uint32(unsafe.Sizeof(limits)))
	if err == nil {
		var assignErr error
		err = child.WithHandle(func(h uintptr) {
			assignErr = windows.AssignProcessToJobObject(job, windows.Handle(h))
		})
		if err == nil {
			err = assignErr
		}
	}
	if err != nil {
		release()
		return nil, err
	}
	return release, nil
}
