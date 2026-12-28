/* Builds the component gallery next to the console it belongs to, as
   <dist>/gallery/index.html. It is for tests and for looking at; it is not part
   of the console. run-ui-tests.mjs and screenshots.mjs call this by themselves.
   To work on a component: npx vite --config uitest/gallery/vite.config.mjs */
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { build } from 'vite';

export async function buildGallery(dist) {
  await build({
    configFile: fileURLToPath(new URL('./vite.config.mjs', import.meta.url)),
    logLevel: 'error',
    build: { outDir: resolve(dist, 'gallery'), emptyOutDir: true },
  });
}
