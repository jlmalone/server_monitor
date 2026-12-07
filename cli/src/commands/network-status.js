import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const run = promisify(execFile);
const helper = fileURLToPath(new URL('../lib/network-status.swift', import.meta.url));

export async function networkStatusCommand() {
  try {
    if (process.platform !== 'darwin') throw new Error('Requires macOS');
    await run('/usr/bin/xcode-select', ['-p'], { timeout: 1000 });
    const { stdout } = await run('/usr/bin/swift', [helper], {
      timeout: 15000,
      killSignal: 'SIGKILL',
    });
    process.stdout.write(stdout);
  } catch {
    console.log(JSON.stringify({ status: 'unknown', expensive: null, constrained: null, lowData: null }));
    process.exitCode = 1;
  }
}
