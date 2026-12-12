// =============================================================================
// test_ossie_measures.mjs — compile & execute every DAX measure in an Apache Ossie
// semantic model locally against a DuckDB database (e.g. `ci.duckdb` right after
// `dbt build --target ci`) using dax-sql — no Power BI Desktop or Fabric compute needed.
// =============================================================================
//   node semantic_model/scripts/test_ossie_measures.mjs --db ci.duckdb
//   node semantic_model/scripts/test_ossie_measures.mjs --db ci.duckdb --measure "Generation MWh" --show-sql
//   node semantic_model/scripts/test_ossie_measures.mjs --db ci.duckdb --dax 'EVALUATE SUMMARIZECOLUMNS(dim_region[Region], "mwh", [Generation MWh])' --show-sql
// =============================================================================

import { readFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { parse as parseYaml } from 'yaml';
import { createCompiler } from 'dax-sql';
import { ossieToModel, ossieToTmsl } from 'dax-sql/formats/ossie.js';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const parityRequire = createRequire(path.join(REPO, 'front_end/parity/package.json'));
const { DuckDBInstance } = parityRequire('@duckdb/node-api');

function parseArgs(argv) {
  const opts = {
    db: null,
    ossie: path.join(REPO, 'semantic_model/ossie.yaml'),
    measure: null,
    dax: null,
    showSql: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--db') opts.db = argv[++i];
    else if (a === '--ossie') opts.ossie = path.resolve(argv[++i]);
    else if (a === '--measure') opts.measure = argv[++i];
    else if (a === '--dax') opts.dax = argv[++i];
    else if (a === '--show-sql') opts.showSql = true;
    else if (a === '-h' || a === '--help') {
      console.log('usage: node semantic_model/scripts/test_ossie_measures.mjs --db <file.duckdb> [--ossie <ossie.yaml>] [--measure <name>] [--dax <query>] [--show-sql]');
      process.exit(0);
    }
  }
  if (!opts.db) {
    console.error('error: --db <file.duckdb> is required');
    process.exit(2);
  }
  return opts;
}

const fmtVal = v => (typeof v === 'bigint' ? Number(v) : v instanceof Date ? v.toISOString().slice(0, 10) : v);

async function runSql(con, sql) {
  const reader = await con.runAndReadAll(sql);
  return reader.getRowObjectsJS().map(r => Object.fromEntries(Object.entries(r).map(([k, v]) => [k, fmtVal(v)])));
}

const opts = parseArgs(process.argv.slice(2));
const doc = parseYaml(await readFile(opts.ossie, 'utf8'));
const bim = ossieToTmsl(doc);
const model = ossieToModel(doc);
const compiler = createCompiler(model, { tableSource: t => `v_${t.name}`, assumeIntegrity: true });

const instance = await DuckDBInstance.create(':memory:');
const con = await instance.connect();
const dbPath = path.resolve(opts.db).replace(/\\/g, '/').replace(/'/g, "''");
await con.run(`ATTACH '${dbPath}' AS src (READ_ONLY)`);

// Create v_<table> views for every table named in the Ossie model from attached schemas.
const existing = await runSql(con, `
  SELECT table_schema, table_name
  FROM information_schema.tables
  WHERE table_catalog = 'src'
`);
const byName = new Map();
for (const r of existing) {
  // Prefer `mart` schema when a table name exists in multiple schemas.
  if (!byName.has(r.table_name) || r.table_schema === 'mart') {
    byName.set(r.table_name, r.table_schema);
  }
}

const missing = [];
for (const ds of doc.datasets ?? []) {
  const srcParts = String(ds.source ?? ds.name).split('.');
  const tbl = srcParts.at(-1);
  const preferredSchema = srcParts.length > 1 ? srcParts[0] : null;
  const schema = existing.some(r => r.table_schema === preferredSchema && r.table_name === tbl)
    ? preferredSchema
    : byName.get(tbl);
  if (!schema) {
    missing.push(`${ds.name} (${ds.source})`);
    continue;
  }
  await con.run(`CREATE OR REPLACE VIEW v_${ds.name} AS SELECT * FROM src."${schema}"."${tbl}"`);
}
if (missing.length) {
  console.error(`Missing tables in ${opts.db}: ${missing.join(', ')}`);
  process.exit(1);
}

// Single custom DAX query mode.
if (opts.dax) {
  const { sql } = compiler.compile(opts.dax);
  if (opts.showSql) console.log(`--- Compiled SQL ---\n${sql}\n`);
  const rows = await runSql(con, sql);
  console.table(rows.slice(0, 30));
  console.log(`(${rows.length} row(s))`);
  process.exit(0);
}

// Measure suite mode: test one measure or every measure in the model across core filter contexts.
const allMeasures = bim.model.tables.flatMap(t => (t.measures ?? []).map(m => m.name));
const targetMeasures = opts.measure ? allMeasures.filter(m => m === opts.measure) : allMeasures;
if (!targetMeasures.length) {
  console.error(`Measure not found in ${opts.ossie}: ${opts.measure}`);
  process.exit(1);
}

// Pick contexts supported by this model's tables.
const tableSet = new Set((doc.datasets ?? []).map(d => d.name));
const contexts = [
  ['grand_total', m => `EVALUATE ROW("v", [${m}])`],
];
if (tableSet.has('dim_region')) {
  contexts.push(['by_region', m => `EVALUATE SUMMARIZECOLUMNS(dim_region[Region], "v", [${m}])`]);
}
if (tableSet.has('dim_calendar')) {
  contexts.push(['by_date', m => `EVALUATE SUMMARIZECOLUMNS(dim_calendar[date], "v", [${m}])`]);
  contexts.push(['empty_filter', m => `EVALUATE CALCULATETABLE(ROW("v", [${m}]), dim_calendar[date] < dt"1900-01-01")`]);
}

let passed = 0;
const failures = [];
for (const m of targetMeasures) {
  for (const [ctxName, buildDax] of contexts) {
    const dax = buildDax(m);
    try {
      const { sql } = compiler.compile(dax);
      if (opts.showSql) console.log(`\n=== [${m}] (${ctxName}) ===\n${sql}`);
      const rows = await runSql(con, sql);
      if (opts.measure) console.log(`[${m}] (${ctxName}): ${rows.length} row(s)`, rows.slice(0, 5));
      passed++;
    } catch (err) {
      failures.push(`[${m}] (${ctxName}): ${err.message}`);
    }
  }
}

console.log(`dax-sql over ${opts.db}: ${passed} passed, ${failures.length} failed (${targetMeasures.length} measure(s) x ${contexts.length} context(s))`);
if (failures.length) {
  for (const f of failures) console.error(`  FAIL ${f}`);
  process.exit(1);
}
