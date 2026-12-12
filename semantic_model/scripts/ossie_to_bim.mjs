// Power BI's model.bim, written from the model (semantic_model/ossie.yaml) with dax-sql's
// reader (dax-sql/formats/ossie.js): the TMSL the Ossie model stands for, every property of
// it (what Ossie has no place for is in its POWER_BI extensions). deploy_model.py runs it
// into its copy of semantic_model/, the Fabric item; the repo holds no model.bim.
//   node semantic_model/scripts/ossie_to_bim.mjs <out.bim>
// (dax-sql, yaml: `npm ci` at repo root)
import { readFile, writeFile } from 'node:fs/promises';
import { parse } from 'yaml';
import { ossieToTmsl } from 'dax-sql/formats/ossie.js';

const [out] = process.argv.slice(2);
if (!out) { console.error('usage: node semantic_model/scripts/ossie_to_bim.mjs <out.bim>'); process.exit(2); }
const doc = parse(await readFile(new URL('../ossie.yaml', import.meta.url), 'utf8'));
await writeFile(out, `${JSON.stringify(ossieToTmsl(doc), null, 2)}\n`);
