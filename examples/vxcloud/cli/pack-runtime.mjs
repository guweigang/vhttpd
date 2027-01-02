import fs from 'node:fs';
// Keep npm independent while running from source always uses the live runtime.
fs.cpSync(new URL('../lib/cloud/',import.meta.url),new URL('./bundled/',import.meta.url),{recursive:true});
fs.copyFileSync(new URL('../console/alerts.mjs',import.meta.url),new URL('./bundled/alerts.mjs',import.meta.url));
