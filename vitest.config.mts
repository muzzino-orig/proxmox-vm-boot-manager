import { defineConfig } from 'vitest/config';

/**
 * Vitest configuration for the dual-plane test suite.
 *
 * Tests run in a plain Node environment (server-side route handlers, lib
 * modules and bash harnesses only — no React rendering), with the `@/*`
 * alias mirroring tsconfig.json. `tests/setup.ts` forces simulation parity
 * (Directive 6) and provides a deterministic sync token.
 */
export default defineConfig({
  resolve: {
    alias: {
      '@': import.meta.dirname,
    },
  },
  test: {
    environment: 'node',
    setupFiles: ['./tests/setup.ts'],
  },
});