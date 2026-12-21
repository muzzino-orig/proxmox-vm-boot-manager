import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const HARNESS = path.join(HERE, 'installHarness.sh');
const INSTALL_SH = path.join(HERE, '..', '..', 'proxmox', 'install.sh');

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
 * Runs the real install.sh with the given argv and captures stdout+stderr.
 * Only used for argument-parsing paths that exit before any mutation.
 */
function runScript(args: string[]): CaseResult {
  try {
    const output = execFileSync('bash', [INSTALL_SH, ...args], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    return { status: 0, output };
  } catch (err: unknown) {
    const e = err as { status?: number; stdout?: string; stderr?: string; message?: string };
    return { status: e.status ?? 1, output: `${e.stdout ?? ''}${e.stderr ?? ''}` };
  }
}

/**
 * C1 bash-unit coverage: the harness extracts the real functions from
 * `proxmox/install.sh` and exercises them with stubbed install/systemctl/rm/id/jq,
 * so idempotency, config preservation, unit-enable logic and hookscript
 * resolution are verified without root privileges or a live Proxmox host.
 */
describe('install.sh bash units (C1)', () => {
  it('dry-run prints the plan without performing any mutation', () => {
    const { status, output } = runCase('dry-run-no-mutations');
    expect(status).toBe(0);
    expect(output).toContain('PASS: dry-run-no-mutations');
  });

  it('preflight fails when a source asset is missing', () => {
    const { status, output } = runCase('preflight-missing-source');
    expect(status).toBe(0);
    expect(output).toContain('PASS: preflight-missing-source');
  });

  it('never overwrites an existing production config', () => {
    const { status, output } = runCase('config-not-overwritten');
    expect(status).toBe(0);
    expect(output).toContain('PASS: config-not-overwritten');
  });

  it('creates the config from the template only when absent', () => {
    const { status, output } = runCase('config-created-when-absent');
    expect(status).toBe(0);
    expect(output).toContain('PASS: config-created-when-absent');
  });

  it('enables only the sync timer by default (boot menu stays disabled)', () => {
    const { status, output } = runCase('units-default-enable');
    expect(status).toBe(0);
    expect(output).toContain('PASS: units-default-enable');
  });

  it('enables the boot menu unit and records getty@tty1 state with --enable-menu', () => {
    const { status, output } = runCase('units-enable-menu');
    expect(status).toBe(0);
    expect(output).toContain('PASS: units-enable-menu');
  });

  it('honours an explicit --snippets-dir', () => {
    const { status, output } = runCase('snippets-explicit-dir');
    expect(status).toBe(0);
    expect(output).toContain('PASS: snippets-explicit-dir');
  });

  it('resolves the snippet dir from settings.hookscript via storage.cfg', () => {
    const { status, output } = runCase('snippets-from-storage-cfg');
    expect(status).toBe(0);
    expect(output).toContain('PASS: snippets-from-storage-cfg');
  });

  it('returns failure when the snippet dir cannot be determined', () => {
    const { status, output } = runCase('snippets-undeterminable');
    expect(status).toBe(0);
    expect(output).toContain('PASS: snippets-undeterminable');
  });

  it('skips the SMT hookscript with --no-smt', () => {
    const { status, output } = runCase('hookscript-skipped-no-smt');
    expect(status).toBe(0);
    expect(output).toContain('PASS: hookscript-skipped-no-smt');
  });

  it('installs the SMT hookscript into the resolved snippet dir', () => {
    const { status, output } = runCase('hookscript-installed');
    expect(status).toBe(0);
    expect(output).toContain('PASS: hookscript-installed');
  });

  it('skips the hookscript gracefully when the snippet dir is undeterminable', () => {
    const { status, output } = runCase('hookscript-undeterminable-skips');
    expect(status).toBe(0);
    expect(output).toContain('PASS: hookscript-undeterminable-skips');
  });

  it('uninstall preserves the JSON config by default', () => {
    const { status, output } = runCase('uninstall-preserves-config');
    expect(status).toBe(0);
    expect(output).toContain('PASS: uninstall-preserves-config');
  });

  it('uninstall removes the config only with --purge-config', () => {
    const { status, output } = runCase('uninstall-purge-config');
    expect(status).toBe(0);
    expect(output).toContain('PASS: uninstall-purge-config');
  });

  it('runs the full install sequence and enables the sync timer', () => {
    const { status, output } = runCase('full-install-sequence');
    expect(status).toBe(0);
    expect(output).toContain('PASS: full-install-sequence');
  });

  it('is idempotent: a re-run never touches the existing config', () => {
    const { status, output } = runCase('install-idempotent-config');
    expect(status).toBe(0);
    expect(output).toContain('PASS: install-idempotent-config');
  });

  it('performs the initial Push-Sync when --no-sync is not given', () => {
    const { status, output } = runCase('sync-attempted');
    expect(status).toBe(0);
    expect(output).toContain('PASS: sync-attempted');
  });
});

describe('install.sh getty state management', () => {
  it('reads a previously saved getty state without overwriting', () => {
    const { status, output } = runCase('getty-save-read-existing');
    expect(status).toBe(0);
    expect(output).toContain('PASS: getty-save-read-existing');
  });

  it('creates the getty state file when absent', () => {
    const { status, output } = runCase('getty-save-creates-when-absent');
    expect(status).toBe(0);
    expect(output).toContain('PASS: getty-save-creates-when-absent');
  });

  it('restores getty@tty1 to enabled and clears the state file', () => {
    const { status, output } = runCase('getty-restore-enabled');
    expect(status).toBe(0);
    expect(output).toContain('PASS: getty-restore-enabled');
  });

  it('restores getty@tty1 to masked', () => {
    const { status, output } = runCase('getty-restore-masked');
    expect(status).toBe(0);
    expect(output).toContain('PASS: getty-restore-masked');
  });

  it('leaves getty untouched when no prior state was recorded', () => {
    const { status, output } = runCase('getty-restore-no-state');
    expect(status).toBe(0);
    expect(output).toContain('PASS: getty-restore-no-state');
  });

  it('--disable-menu disables the menu unit and restores getty', () => {
    const { status, output } = runCase('disable-menu-restores-getty');
    expect(status).toBe(0);
    expect(output).toContain('PASS: disable-menu-restores-getty');
  });
});

describe('install.sh legacy tty1 hook cleanup', () => {
  it('clean_profile_file removes the legacy hook and preserves other commands', () => {
    const { status, output } = runCase('clean-profile-removes-legacy-hook');
    expect(status).toBe(0);
    expect(output).toContain('PASS: clean-profile-removes-legacy-hook');
  });

  it('--clean-legacy removes drop-ins and profile hooks end-to-end', () => {
    const { status, output } = runCase('clean-legacy-end-to-end');
    expect(status).toBe(0);
    expect(output).toContain('PASS: clean-legacy-end-to-end');
  });

  it('refuses --enable-menu when legacy hooks exist without --clean-legacy', () => {
    const { status, output } = runCase('legacy-detected-enable-menu-guard');
    expect(status).toBe(0);
    expect(output).toContain('PASS: legacy-detected-enable-menu-guard');
  });
});

describe('install.sh argument parsing', () => {
  it('--help exits 0 and prints usage', () => {
    const { status, output } = runScript(['--help']);
    expect(status).toBe(0);
    expect(output).toContain('Uso:');
  });

  it('rejects an unknown flag with exit 1', () => {
    const { status } = runScript(['--definitely-not-a-flag']);
    expect(status).toBe(1);
  });

  it('rejects --config without a value with exit 1', () => {
    const { status, output } = runScript(['--config']);
    expect(status).toBe(1);
    expect(output).toContain('ERRORE');
  });

  it('restarts vm-boot-agent.service and vm-boot-sync.timer on upgrade re-runs while preserving config', () => {
    const { status, output } = runCase('upgrade-restarts-agent-and-timer');
    expect(status).toBe(0);
    expect(output).toContain('PASS: upgrade-restarts-agent-and-timer');
  });

  it('--disable-agent disables vm-boot-agent.service while keeping sync timer active', () => {
    const { status, output } = runCase('units-disable-agent');
    expect(status).toBe(0);
    expect(output).toContain('PASS: units-disable-agent');
  });

  it('rejects --uninstall combined with --disable-agent', () => {
    const { status, output } = runScript(['--uninstall', '--disable-agent']);
    expect(status).toBe(1);
    expect(output).toContain('Opzioni incompatibili');
  });
});