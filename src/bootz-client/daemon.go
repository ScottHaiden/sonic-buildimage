// Copyright (c) 2026 Arista Networks, Inc.  All rights reserved.
// Arista Networks, Inc. Confidential and Proprietary.

package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	pidFile              = bootzRuntimeDir + "/bootz-client.pid"
	defaultDaemonLogFile = "/var/log/bootz-client.log"
	daemonEnvKey         = "_BOOTZ_DAEMONIZED"
)

// isDaemonized returns true when running as the re-exec'd background child.
func isDaemonized() bool {
	return os.Getenv(daemonEnvKey) == "1"
}

// daemonize re-executes the current binary in the background with the same
// arguments (minus --daemon/-D), redirecting stdout/stderr to logPath.
// The parent process prints the child PID and exits.
func daemonize(logPath string) error {
	exe, err := os.Executable()
	if err != nil {
		return fmt.Errorf("cannot determine executable path: %w", err)
	}

	// Rebuild args, filtering out --daemon / -D and handling combined
	// short flags (e.g. -vD → -v) to prevent an infinite re-exec loop.
	var args []string
	for _, arg := range os.Args[1:] {
		if arg == "--daemon" || arg == "-D" {
			continue
		}
		if strings.HasPrefix(arg, "-") && !strings.HasPrefix(arg, "--") &&
			strings.ContainsRune(arg, 'D') {
			stripped := strings.ReplaceAll(arg, "D", "")
			if stripped != "-" {
				args = append(args, stripped)
			}
			continue
		}
		args = append(args, arg)
	}

	logFile, err := os.OpenFile(logPath,
		os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0644)
	if err != nil {
		return fmt.Errorf("cannot open log file %s: %w", logPath, err)
	}

	cmd := exec.Command(exe, args...)
	cmd.Dir = "/"
	cmd.Stdin = nil
	cmd.Stdout = logFile
	cmd.Stderr = logFile
	cmd.Env = append(os.Environ(), daemonEnvKey+"=1")
	// Detach from the parent's process group so the child survives
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}

	if err := cmd.Start(); err != nil {
		logFile.Close()
		return fmt.Errorf("failed to start daemon: %w", err)
	}
	logFile.Close()

	// Wait briefly to catch immediate startup failures (e.g. permission
	// errors writing the PID file) before telling the user it started.
	exitCh := make(chan error, 1)
	go func() { exitCh <- cmd.Wait() }()

	select {
	case err := <-exitCh:
		return fmt.Errorf("daemon exited immediately (check %s for details): %v",
			logPath, err)
	case <-time.After(1 * time.Second):
		// still running after 1s — startup succeeded
	}

	fmt.Fprintf(os.Stderr, "bootz-client started in background (pid %d)\n", cmd.Process.Pid)
	fmt.Fprintf(os.Stderr, "  log: %s\n", logPath)
	fmt.Fprintf(os.Stderr, "  pid: %s\n", pidFile)
	return nil
}

// stopDaemon reads the PID file, sends SIGTERM, and waits for the process
// to exit cleanly (up to 10 seconds).
func stopDaemon() error {
	data, err := os.ReadFile(pidFile)
	if err != nil {
		return fmt.Errorf("cannot read PID file %s: %w", pidFile, err)
	}

	pid, err := strconv.Atoi(strings.TrimSpace(string(data)))
	if err != nil {
		return fmt.Errorf("invalid PID in %s: %w", pidFile, err)
	}

	proc, err := os.FindProcess(pid)
	if err != nil {
		return fmt.Errorf("cannot find process %d: %w", pid, err)
	}

	// Check if the process is actually running (signal 0 probe).
	// EPERM means the process exists but we lack permission to signal it
	// (e.g. daemon started with sudo, stop attempted without sudo).
	if err := proc.Signal(syscall.Signal(0)); err != nil {
		if errors.Is(err, syscall.EPERM) {
			return fmt.Errorf("process %d is running but owned by another user (try sudo)", pid)
		}
		os.Remove(pidFile)
		return fmt.Errorf("process %d is not running (stale PID file removed): %w", pid, err)
	}

	// Guard against PID reuse: verify the process is the same binary.
	// Use /proc/<pid>/exe instead of /proc/<pid>/comm to avoid name truncation
	// and renamed binaries.
	targetExe, err := os.Readlink(fmt.Sprintf("/proc/%d/exe", pid))
	if err == nil {
		targetExe = strings.TrimSuffix(targetExe, " (deleted)")
		ourExe, err := os.Executable()
		if err == nil && filepath.Base(targetExe) != filepath.Base(ourExe) {
			os.Remove(pidFile)
			return fmt.Errorf("pid %d is %q, not %q (stale PID file removed)",
				pid, filepath.Base(targetExe), filepath.Base(ourExe))
		}
	}

	fmt.Fprintf(os.Stderr, "sending SIGTERM to bootz-client (pid %d)\n", pid)
	if err := proc.Signal(syscall.SIGTERM); err != nil {
		return fmt.Errorf("failed to send SIGTERM to pid %d: %w", pid, err)
	}

	// Poll for process exit
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if err := proc.Signal(syscall.Signal(0)); err != nil {
			os.Remove(pidFile)
			fmt.Fprintf(os.Stderr, "bootz-client (pid %d) stopped\n", pid)
			return nil
		}
		time.Sleep(250 * time.Millisecond)
	}

	// SIGTERM didn't work — escalate to SIGKILL
	fmt.Fprintf(os.Stderr, "process %d did not exit within 10 seconds, sending SIGKILL\n", pid)
	if err := proc.Signal(syscall.SIGKILL); err != nil {
		return fmt.Errorf("failed to send SIGKILL to pid %d: %w", pid, err)
	}
	os.Remove(pidFile)
	fmt.Fprintf(os.Stderr, "bootz-client (pid %d) killed\n", pid)
	return nil
}

// writePIDFile writes the current process ID to the PID file,
// creating the parent directory if it does not exist.
func writePIDFile() error {
	if err := ensureParentDir(pidFile); err != nil {
		return err
	}
	return os.WriteFile(pidFile, []byte(strconv.Itoa(os.Getpid())+"\n"), 0644)
}

// removePIDFile removes the PID file if it exists.
func removePIDFile() {
	if err := os.Remove(pidFile); err != nil && !os.IsNotExist(err) {
		slog.Warn("failed to remove PID file", "path", pidFile, "err", err)
	}
}

// signalContext returns a context that is cancelled on SIGTERM or SIGINT,
// using signal.NotifyContext per Arista Go guidelines.
func signalContext() (context.Context, context.CancelFunc) {
	return signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
}
