import { spawn } from 'node:child_process';

// The Port's stdin is the native effect's ownership channel. EOF must stop an
// in-flight navigation even when the effect is killed before its timeout.
const [executable, timeout, maxBytes, url] = process.argv.slice(2);
const child = spawn(executable, [
  'fetch', '--dump', 'html', '--json', '--fail-on-http-error',
  '--http-timeout', timeout, '--terminate-ms', timeout,
  '--http-max-response-size', maxBytes, '--dump-max-bytes', String(Number(maxBytes) + 1), url,
], { stdio: ['ignore', 'pipe', 'ignore'] });

let timedOut = false;
const stop = () => child.kill('SIGKILL');
const timer = setTimeout(() => { timedOut = true; stop(); }, Number(timeout));
process.stdin.once('end', stop);
process.stdin.once('error', stop);
process.stdin.resume();
process.stdout.once('error', stop);
child.stdout.pipe(process.stdout);
child.once('error', () => { process.exitCode = 1; });
child.once('close', (code) => {
  clearTimeout(timer);
  process.stdin.destroy();
  process.exitCode = timedOut ? 124 : (code ?? 1);
});
