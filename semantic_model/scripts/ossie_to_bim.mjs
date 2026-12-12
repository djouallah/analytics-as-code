// Power BI's model.bim, written from an Apache Ossie model (default: semantic_model/ossie.yaml)
// with dax-sql's reader (dax-sql/formats/ossie.js): the TMSL the Ossie model stands for, every
// property of it (what Ossie has no place for is in its POWER_BI extensions). deploy_model.py
// runs it into its Fabric item folder; the repo holds no model.bim.
//   node semantic_model/scripts/ossie_to_bim.mjs <out.bim> [ossie.yaml]
// (dax-sql, yaml: `npm ci` at repo root)
import { readFile, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { parse } from 'yaml';
import { ossieToTmsl } from 'dax-sql/formats/ossie.js';

const [out, ossiePath] = process.argv.slice(2);
if (!out) { console.error('usage: node semantic_model/scripts/ossie_to_bim.mjs <out.bim> [ossie.yaml]'); process.exit(2); }
const src = ossiePath ? resolve(ossiePath) : new URL('../ossie.yaml', import.meta.url);
const doc = parse(await readFile(src, 'utf8'));
await writeFile(out, `${JSON.stringify(ossieToTmsl(doc), null, 2)}\n`);
