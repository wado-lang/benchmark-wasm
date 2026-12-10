// Transpiles a Wado component to JS with jco, whose WASI shim serves its
// imports: `node transpile.mjs <component.wasm> <output-dir>`.
import { transpile } from "@bytecodealliance/jco";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { basename, dirname, join } from "node:path";

const [wasmPath, outDir] = process.argv.slice(2);
const name = basename(wasmPath, ".wasm");
const { files } = await transpile(await readFile(wasmPath), { name });
for (const [file, bytes] of Object.entries(files)) {
  const path = join(outDir, file);
  await mkdir(dirname(path), { recursive: true });
  await writeFile(path, bytes);
}
