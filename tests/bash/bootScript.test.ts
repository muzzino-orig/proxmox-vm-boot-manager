import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';

const HARNESS = path.join(path.dirname(fileURLToPath(import.meta.url)), 'harness.sh');

interface CaseResult {
  status: number;
  output: string;
}

function runCase(caseName: string): CaseResult {
  try {
    const output = execFileSync('bash', [HARNESS, caseName], { encoding: 'utf8' });
    return { status: 0, output };
  } catch (err: unknown) {
    const e = err as { status?: number; stdout?: string; message?: string };
    return { status: e.status ?? 1, output: e.stdout ?? e.message ?? '' };
  }
}

/**
 * A1/A3 bash-unit coverage: the harness extracts the real functions from
 * `proxmox/vm-boot-menu.sh` and exercises them with stubbed curl/sleep, so
 * report dispatch, payload sanitization and the State-Pull retry budget are
 * verified without a live Web App or root privileges.
 */
describe('vm-boot-menu.sh bash units (A1/A3)', () => {
  it('skips the boot report when webapp_host is not configured', () => {
    const { status, output } = runCase('report-no-host');
    expect(status).toBe(0);
    expect(output).toContain('PASS: report-no-host');
  });

  it('skips the boot report when the sync token is missing', () => {
    const { status, output } = runCase('report-no-token');
    expect(status).toBe(0);
    expect(output).toContain('PASS: report-no-token');
  });

  it('posts a well-formed report with Bearer auth', () => {
    const { status, output } = runCase('report-ok');
    expect(status).toBe(0);
    expect(output).toContain('PASS: report-ok');
  });

  it('sanitizes unsafe characters out of profile ids', () => {
    const { status, output } = runCase('report-sanitize');
    expect(status).toBe(0);
    expect(output).toContain('PASS: report-sanitize');
  });

  it('never fails the boot flow when the report cannot be delivered', () => {
    const { status, output } = runCase('report-curl-fail');
    expect(status).toBe(0);
    expect(output).toContain('PASS: report-curl-fail');
  });

  it('falls back to the local menu when the Web App is not configured', () => {
    const { status, output } = runCase('pull-no-host');
    expect(status).toBe(0);
    expect(output).toContain('PASS: pull-no-host');
  });

  it('continues with the local menu when no profile is staged', () => {
    const { status, output } = runCase('pull-empty-body');
    expect(status).toBe(0);
    expect(output).toContain('PASS: pull-empty-body');
  });

  it('retries the State-Pull up to 4 attempts before giving up (A1)', () => {
    const { status, output } = runCase('pull-retry-exhausted');
    expect(status).toBe(0);
    expect(output).toContain('PASS: pull-retry-exhausted');
  });

  it('executes and reports a remote profile, then stays in the interactive menu', () => {
    const { status, output } = runCase('pull-remote-profile');
    expect(status).toBe(0);
    expect(output).toContain('EXECUTE: 3');
    expect(output).toContain('REPORT: 3 executed remote');
    expect(output).toContain('PASS: pull-remote-profile');
  });

  it('exits 0 after executing a remote host_shell profile so getty@tty1 can start', () => {
    const { status, output } = runCase('pull-remote-host-shell');
    expect(status).toBe(0);
    expect(output).toContain('EXECUTE: 7');
    expect(output).toContain('REPORT: 7 executed remote');
  });

  it('falls back to the local menu when the Web App returns invalid JSON', () => {
    const { status, output } = runCase('pull-invalid-json');
    expect(status).toBe(0);
    expect(output).toContain('PASS: pull-invalid-json');
  });

  it('falls back to the local menu when the staged profile id is unknown', () => {
    const { status, output } = runCase('pull-profile-unknown');
    expect(status).toBe(0);
    expect(output).toContain('PASS: pull-profile-unknown');
  });

  it('reports a failed remote execution and keeps the boot flow alive', () => {
    const { status, output } = runCase('pull-execute-fail');
    expect(status).toBe(0);
    expect(output).toContain('PASS: pull-execute-fail');
    expect(output).toContain('REPORT: 3 failed remote');
  });

  it('retries the State-Pull when the Web App answers HTTP 500', () => {
    const { status, output } = runCase('pull-http-500-retry');
    expect(status).toBe(0);
    expect(output).toContain('PASS: pull-http-500-retry');
  });

  it('posts a well-formed live command completion report with Bearer auth', () => {
    const { status, output } = runCase('live-report-ok');
    expect(status).toBe(0);
    expect(output).toContain('PASS: live-report-ok');
  });

  it('claims and executes apply_profile from the live long-poll channel', () => {
    const { status, output } = runCase('live-poll-apply-profile-ok');
    expect(status).toBe(0);
    expect(output).toContain('PASS: live-poll-apply-profile-ok');
  });

  it('captures and reports error details when a live profile switch fails', () => {
    const { status, output } = runCase('live-poll-apply-profile-fail');
    expect(status).toBe(0);
    expect(output).toContain('PASS: live-poll-apply-profile-fail');
  });

  it('claims and executes start_vm from the live long-poll channel', () => {
    const { status, output } = runCase('live-poll-start-vm-ok');
    expect(status).toBe(0);
    expect(output).toContain('PASS: live-poll-start-vm-ok');
  });

  it('blocks single-VM start when another running VM already holds PCIe/GPU passthrough', () => {
    const { status, output } = runCase('single-vm-gpu-conflict-vm');
    expect(status).toBe(0);
    expect(output).toContain('PASS: single-vm-gpu-conflict-vm');
  });

  it('blocks single-VM start when CPU affinity overlaps with a running VM', () => {
    const { status, output } = runCase('single-vm-affinity-conflict');
    expect(status).toBe(0);
    expect(output).toContain('PASS: single-vm-affinity-conflict');
  });

  it('starts a single stopped VM when hardware pre-checks pass cleanly', () => {
    const { status, output } = runCase('single-vm-start-ok');
    expect(status).toBe(0);
    expect(output).toContain('PASS: single-vm-start-ok');
  });

  it('does not leak the flock FD to long-lived descendant processes', () => {
    const { status, output } = runCase('lock-no-fd-leak');
    expect(status).toBe(0);
    expect(output).toContain('PASS: lock-no-fd-leak');
  });

  it('fails fast with E-ENV-06 when another mutating command holds the lock', () => {
    const { status, output } = runCase('lock-contention-cli');
    expect(status).toBe(0);
    expect(output).toContain('PASS: lock-contention-cli');
  });

  it('opens manual menu immediately without holding the lock and supports q exit', () => {
    const { status, output } = runCase('manual-menu-no-lock-and-quit');
    expect(status).toBe(0);
    expect(output).toContain('PASS: manual-menu-no-lock-and-quit');
  });

  it('keeps the manual interactive menu open after E-ENV-06 lock contention', () => {
    const { status, output } = runCase('manual-menu-lock-contention-stays-alive');
    expect(status).toBe(0);
    expect(output).toContain('PASS: manual-menu-lock-contention-stays-alive');
  });

  it('hides q exit in --boot mode and stays in the menu after default countdown', () => {
    const { status, output } = runCase('boot-mode-no-q-and-stays-after-timeout');
    expect(status).toBe(0);
    expect(output).toContain('PASS: boot-mode-no-q-and-stays-after-timeout');
  });
});