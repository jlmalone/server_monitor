// The shared supervisor needs no other CLI commands or dependencies.
import { ideasCommand } from './commands/ideas.js';
try {
  await ideasCommand('collect');
} catch (error) {
  console.error('Ideas collection unavailable:', error.code || 'check local history format');
  process.exitCode = 1;
}
